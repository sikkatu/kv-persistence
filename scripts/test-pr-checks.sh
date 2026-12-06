#!/usr/bin/env bash
# test-pr-checks.sh -- hardware checks proving the downstream PRs do THEIR
# jobs: #4136 (retrieve/abort race) and #5972 (incomplete-object recovery).
# r32 rewrite: same contract as test-recovery.sh (strict mode, key from the
# canonical file, container from live/engine_container), ONE shared restart
# from scripts/restart-lib.sh, disk-backed retrieve actually proven, honest
# verdicts (INCONCLUSIVE=5 where evidence is missing).
#
# Order:
#   warmup: N long unique prefixes + the D prompts (T0/T1), each once;
#           wait for L2 store events;
#   one FULL restart (engine first -- round 46; IPC pre-flight -- round 79);
#   C (#4136): round k aborts 4 streams over prefix k at random 0..X ms,
#           ENGINE-log checks + L2 checks + stuck requests + the plain
#           answer after the series judged against the warm-up answer and a
#           salted cold control (kvp_judge.py), and disk evidence: L2
#           prefetch-load events must be > 0 or the scenario is INCONCLUSIVE
#           (no L2 reads = the retrieve never hit disk = nothing was proven);
#   D (#5972): T2 over the SAME prompts after the restart, judged by
#           kvp_judge.py (logprob distance in nats against the noise floor of
#           T0/T1 and a salted cold T3 -- r34.2; the position of a fork alone
#           means nothing on this engine); zero L2 reads or cached_tokens=0
#           -> INCONCLUSIVE; L2 store failures -> FAIL (INCONCLUSIVE when
#           caused by L1 allocation -- r34.1).
#
# Verdicts: FAIL=1, INCONCLUSIVE=5, PASS/WARN=0. Report: a timestamped file
# PLUS live/pr-checks-report.md as the latest copy (old reports kept).
# Key never reaches argv (env/file only). Root never used.
set -Eeuo pipefail
PA(){ echo "FAIL(${1:-?}): ${*:2}"; exit 1; }
INCONC(){ echo "INCONCLUSIVE: ${*}"; exit 5; }
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
. "$HERE/env.sh"
_kvp_load_env "$ROOT"
. "$HERE/restart-lib.sh"          # r32 R1: the ONE shared restart routine
# ---- r32.1 R7/R1: TEST MODE flags are computed and PRINTED FIRST (before the
# API key check and any docker call) -- the banner is literally the first line
# of the run and of the report whenever any test mode applies. A missing or
# skipped IPC pre-flight is TEST MODE too (a bypassed CUDA-IPC boundary is
# not a hardware proof; see the same rule in restart-lib.sh).
TEST_MODE_VARS=""
for _v in PR_CHECKS_SKIP_RESTART PR_CHECKS_ROUNDS PR_CHECKS_SETTLE \
          PR_CHECKS_ABORT_MAX_MS PR_CHECKS_ABORT_MIN_MS PR_CHECKS_MIN_EARLY_ABORT_PCT \
          PR_CHECKS_JUDGE_PASS_ABS PR_CHECKS_JUDGE_FAIL_ABS; do
  if [ -n "${!_v:-}" ]; then
    TEST_MODE_VARS="$TEST_MODE_VARS $_v"
  fi
done
if [ "${KVP_SKIP_IPC_TEST:-0}" = "1" ]; then
  TEST_MODE_VARS="$TEST_MODE_VARS IPC_PRE_FLIGHT_SKIPPED(KVP_SKIP_IPC_TEST=1)"
fi
if [ ! -x "${KVP_SCRIPTS_DIR:-$HERE}/ipc-test.sh" ]; then
  TEST_MODE_VARS="$TEST_MODE_VARS IPC_PRE_FLIGHT_MISSING(no ipc-test.sh)"
fi
if [ -n "$TEST_MODE_VARS" ]; then
  echo "TEST MODE:$(for _v in $TEST_MODE_VARS; do printf ' %s' "$_v"; done) set — this run is NOT a hardware proof"
fi
# ---- API key: env wins, then ~/.., then live mirror; key in env file only --
KEY="${API_KEY:-}"
if [ -z "$KEY" ] && [ -f "$HOME/.config/kvp/api_key" ]; then
  KEY="$(head -n1 "$HOME/.config/kvp/api_key" | tr -d '[:space:]')"
fi
if [ -z "$KEY" ] && [ -f "$ROOT/live/api_key" ]; then
  KEY="$(head -n1 "$ROOT/live/api_key" | tr -d '[:space:]')"
fi
if [ -z "$KEY" ]; then
  echo "ERROR: no API key found." >&2
  echo "Run the stack once first (it writes the key):" >&2
  echo "  bash scripts/start-all.sh" >&2
  exit 1
fi
# r32 R5: the key travels ONLY via the environment of the child python
# (KVP_KEY), never as an argv element (argv is world-readable in ps). The
# prompts travel via files/stdin for the same reason (argv is capped).
export KVP_KEY="$KEY"
unset KEY
CONTAINER="${CONTAINER:-}"
if [ -z "$CONTAINER" ] && [ -f "$ROOT/live/engine_container" ]; then
  CONTAINER="$(head -n1 "$ROOT/live/engine_container" | tr -d '[:space:]' || true)"
fi
CONTAINER="${CONTAINER:-mimo-pro-tp4-kvp}"
if ! docker inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null | grep -q true; then
  echo "ERROR: the engine container '$CONTAINER' is not running." >&2
  echo "Start the stack and wait until it is ready:" >&2
  echo "  bash scripts/start-all.sh" >&2
  exit 1
fi
API="${API_BASE:-http://127.0.0.1:30007}"
# both API and KVP_KEY are read inside the exported api_ok() probe (the
# shared restart routine waits for the engine in a `bash -c`) -- export both
export API
# ---- r32 R7: TEST MODE flags are computed and printed at the TOP of this
# script (literally the first lines of the run and of the report). SKIP_RESTART
# additionally makes the D scenario SKIPPED (mem-hit T2 would be a fake
# proof), never PASS.
C_ROUNDS="${PR_CHECKS_ROUNDS:-30}"
C_SETTLE="${PR_CHECKS_SETTLE:-60}"
C_ABORT_MAX_MS="${PR_CHECKS_ABORT_MAX_MS:-400}"
C_ABORT_MIN_MS="${PR_CHECKS_ABORT_MIN_MS:-20}"   # r34 R10: no 0-ms "aborts" that never reach the server
[ "$C_ABORT_MIN_MS" -le "$C_ABORT_MAX_MS" ] || C_ABORT_MIN_MS="$C_ABORT_MAX_MS"
MIN_EARLY_PCT="${PR_CHECKS_MIN_EARLY_ABORT_PCT:-50}"
# ---- paths: OUTDIR for evidence, timestamped report + latest copy (R8) -----
OUTDIR="${PR_CHECKS_OUTDIR:-${KVP_LIVE_DIR:-$ROOT/live}/pr-checks-$(date -u +%Y%m%dT%H%M%SZ)}"
mkdir -p "$OUTDIR"
LIVE_DIR="${KVP_LIVE_DIR:-$ROOT/live}"
# r34.1: ONE live dir for this script AND everything it calls (restart-lib.sh,
# start-cache.sh) -- the restart used to compute its own and died under set -u.
export KVP_LIVE_DIR="$LIVE_DIR"
# r32.1 R8: collision-safe report name -- two runs inside the same UTC second
# must NOT overwrite each other (the old fixed <ts>.md could be clobbered).
REPORT_TS_BASE="$LIVE_DIR/pr-checks-report-$(date -u +%Y%m%dT%H%M%SZ)"
REPORT_TS="$REPORT_TS_BASE.md"
_r321_n=1
# r32.2 R8: atomic filename reservation -- O_EXCL create (via noclobber)
# proves uniqueness in the kernel, so two concurrent runs in the same UTC
# second can NEVER pick the same timestamped report name.
while :; do
  if ( set -C; : > "$REPORT_TS" ) 2>/dev/null; then
    break                     # reserved (file created empty, will be filled later)
  fi
  REPORT_TS="${REPORT_TS_BASE}-${_r321_n}.md"
  _r321_n=$((_r321_n + 1))
done
REPORT_LATEST="$LIVE_DIR/pr-checks-report.md"
REPORT="$REPORT_TS"     # everything writes here; at the end cp -> latest
# r33 R5: an early exit (INCONC before the report block) must NOT leave the
# empty reserved file behind -- clean it up on EXIT when it is still 0 bytes.
_kvp_clean_report(){
  if [ -f "$REPORT_TS" ] && [ ! -s "$REPORT_TS" ]; then
    rm -f "$REPORT_TS"
  fi
}
trap _kvp_clean_report EXIT
# ---- evidence marks -------------------------------------------------------
LOG="${KVP_CACHE_ROOT:-/var/lib/kv-persistence/l2}/lmcache-server.log"
if [ -f "$LOG" ]; then M0="$(wc -c < "$LOG")"; else M0=0; fi
D_MARK=0
ENG_SINCE=""
eng_since_now(){ ENG_SINCE="$(date -u +%Y-%m-%dT%H:%M:%SZ)"; }
log_since(){ docker logs --since "$ENG_SINCE" "$CONTAINER" 2>&1 || true; }
srv_since(){ tail -c +"$(( $1 + 1 ))" "$LOG" 2>/dev/null || true; }
# ---- tiny API helpers: the key comes from $KVP_KEY (env), prompts from files
api_ok(){
  KVP_URL="$API" python3 - <<'PYEOF'
import os,sys,urllib.request
req=urllib.request.Request(os.environ["KVP_URL"]+"/v1/models",
    headers={"Authorization":"Bearer "+os.environ["KVP_KEY"]})
try:
    with urllib.request.urlopen(req,timeout=10) as r:
        sys.exit(0 if r.status==200 else 1)
except Exception:
    sys.exit(1)
PYEOF
}
api_ok || { echo "ERROR: the engine API at $API did not answer /v1/models." >&2
  echo "Wait until the stack is ready, then rerun:" >&2
  echo "  bash scripts/test-pr-checks.sh" >&2
  exit 1; }
# r34 R6: the model id comes from the RUNNING engine (/v1/models). An exported
# SERVED_MODEL_NAME must be one of the served ids; without it exactly one id
# must be served. A blind "mimo-pro" default produced 404s on renamed deployments.
MODEL_ID="$(KVP_URL="$API" KVP_WANT="${SERVED_MODEL_NAME:-}" python3 - <<'PYEOF'
import json,os,sys,urllib.request
req=urllib.request.Request(os.environ["KVP_URL"]+"/v1/models",
    headers={"Authorization":"Bearer "+os.environ["KVP_KEY"]})
with urllib.request.urlopen(req,timeout=10) as r:
    ids=[m.get("id") for m in (json.loads(r.read()).get("data") or [])]
want=os.environ.get("KVP_WANT","")
if want:
    if want in ids:
        print(want); sys.exit(0)
    sys.stderr.write("SERVED_MODEL_NAME=%s is not served; /v1/models lists: %s\n" % (want, ", ".join(map(str,ids))))
    sys.exit(3)
if len(ids)==1:
    print(ids[0]); sys.exit(0)
sys.stderr.write("/v1/models lists %d ids (%s) -- export SERVED_MODEL_NAME to pick one\n" % (len(ids), ", ".join(map(str,ids))))
sys.exit(4)
PYEOF
)" || { echo "ERROR: cannot resolve the served model name (see the line above)." >&2; exit 1; }
SERVED_MODEL_NAME="$MODEL_ID"
export SERVED_MODEL_NAME
echo "  served model: $SERVED_MODEL_NAME"
# chat(): non-stream single-turn probe. The prompt travels via FILE (argv is
# capped at 128 KiB and world-readable); answer + usage land in <path>.json.
chat(){ # chat <out.json> <prompt-file> <phase> [max_tokens] [logprobs] [cache_salt]
  # r34.2: an optional cache_salt makes the request a GUARANTEED cold compute
  # (vLLM mixes it into the prefix-cache block hashes, LMCache MP into its
  # object keys: tracker.cache_salt = request.cache_salt) -- the cold control.
  local out="$1" pfile="$2" phase="$3" mt="${4:-64}" lp="${5:-false}" salt="${6:-}"
  KVP_URL="$API" KVP_PFILE="$pfile" KVP_OUT="$out" KVP_PHASE="$phase" \
  KVP_MT="$mt" KVP_LP="$lp" KVP_SALT="$salt" python3 - <<'PYEOF'
import json,os,sys,urllib.request,urllib.error
api=os.environ["KVP_URL"]
prompt=open(os.environ["KVP_PFILE"]).read()
phase=os.environ.get("KVP_PHASE","")
errf=os.environ["KVP_OUT"]+".err"
try:
    os.remove(errf)
except OSError:
    pass
req_obj={
  "model":os.environ["SERVED_MODEL_NAME"],
  "messages":[{"role":"user","content":prompt}],
  "max_tokens":int(os.environ["KVP_MT"]),
  "temperature":0,"seed":0,"stream":False,
  "metadata":{"phase": phase},
}
# r34 R1: vLLM (pinned 8e2beaa3) REJECTS top_logprobs>0 without logprobs=true
# with HTTP 400 ("when using `top_logprobs`, `logprobs` must be set to true.")
# -- send the pair only together, never top_logprobs alone.
# r34.2: top_logprobs=5 -- kvp_judge.py measures HOW FAR two next-token
# distributions are apart (the size of a fork), not where the first one is.
if os.environ["KVP_LP"]=="true":
    req_obj["logprobs"]=True
    req_obj["top_logprobs"]=5
if os.environ.get("KVP_SALT"):
    req_obj["cache_salt"]=os.environ["KVP_SALT"]
body=json.dumps(req_obj).encode()
req=urllib.request.Request(api+"/v1/chat/completions",data=body,
  headers={"Authorization":"Bearer "+os.environ["KVP_KEY"],
           "Content-Type":"application/json"})
def _fail(msg):
    # r34 R2: the cause is never hidden -- saved next to the answer file and
    # printed on stderr (no key: the request headers are never printed).
    open(errf,"w").write(msg+"\n")
    sys.stderr.write("chat[%s]: %s\n" % (phase, msg))
    sys.exit(1)
try:
    with urllib.request.urlopen(req,timeout=3600) as r:
        o=json.loads(r.read())
    ch=o.get("choices",[{}])[0]
    msg=ch.get("message") or {}
    txt=msg.get("content") or ""
    # r34 R5: --reasoning-parser mimo moves the thinking into `reasoning`
    # (older builds: reasoning_content); with a short max_tokens `content`
    # is often EMPTY -- keep both so word-level fallbacks see real text.
    rsn=msg.get("reasoning") or msg.get("reasoning_content") or ""
    toks=[]; lps=[]; top=[]
    lp=ch.get("logprobs")
    if isinstance(lp,dict):
        for c in (lp.get("content") or []):
            toks.append(c.get("token") or "")
            lps.append(c.get("logprob"))
            top.append([[t.get("token") or "", t.get("logprob")]
                        for t in (c.get("top_logprobs") or [])])
    if any(v is None for v in lps):
        lps=[]; top=[]
    usage=o.get("usage") or {}
    open(os.environ["KVP_OUT"],"w").write(json.dumps({
        "text":txt,"reasoning":rsn,"tokens":toks,"lps":lps,"top":top,
        "finish_reason":ch.get("finish_reason"),
        "cache_salt":req_obj.get("cache_salt"),
        "completion_tokens":usage.get("completion_tokens"),
        "prompt_tokens":usage.get("prompt_tokens"),
        "cached_tokens":(usage.get("prompt_tokens_details") or {}).get("cached_tokens"),
    }))
    print(txt)
except urllib.error.HTTPError as e:
    try:
        detail=e.read(4000).decode("utf-8","replace")
    except Exception:
        detail=""
    _fail("HTTP %s %s: %s" % (e.code, e.reason, " ".join(detail.split())[:600]))
except Exception as e:
    _fail("%s: %s" % (type(e).__name__, e))
PYEOF
}
chat_err(){ head -c 600 "$1.err" 2>/dev/null | tr '\n' ' ' || true; }
json_get(){ python3 -c 'import json,sys;v=json.load(open(sys.argv[1])).get(sys.argv[2]);print(v if v is not None else 0)' "$1" "$2"; }
log_size(){ if [ -f "$LOG" ]; then wc -c < "$LOG"; else echo 0; fi; }
# abort_stream(): ONE streaming request, CLIENT aborts at a real DEADLINE
# (r32.1 R3): the abort is deadline-driven and independent of the response
# -- it fires even if the server has sent NO headers yet (the old
# `conn.getresponse()` blocked until the headers and the "abort" happened
# after them). Everything is read from ONE raw socket (no http.client /
# file-object buffering anywhere, so no buffered bytes are ever bypassed).
# One line per abort:
#   ABRT before_first_byte=0|1 ms=<real time-to-close> body_bytes=<bytes after headers>
# A python crash prints NOTHING and the abort counts as lost (R3).
abort_stream(){ # abort_stream <prompt-file> <ms> <abort-log>
  local pfile="$1" ms="$2" af="$3"
  KVP_URL="$API" KVP_PFILE="$pfile" KVP_MS="$ms" KVP_AF="$af" python3 - <<'PYEOF'
import json,os,select,socket,sys,time,urllib.parse
api=os.environ["KVP_URL"]; u=urllib.parse.urlparse(api)
prompt=open(os.environ["KVP_PFILE"]).read()
body=json.dumps({"model":os.environ.get("SERVED_MODEL_NAME","mimo-pro"),
  "messages":[{"role":"user","content":prompt}],
  "max_tokens":256,"temperature":0,"seed":0,"stream":True}).encode()
hdr=(f"POST /v1/chat/completions HTTP/1.1\r\nHost: {u.hostname}\r\n"
     f"Authorization: Bearer {os.environ['KVP_KEY']}\r\n"
     "Content-Type: application/json\r\nConnection: close\r\n"
     f"Content-Length: {len(body)}\r\n\r\n").encode()
win=int(os.environ["KVP_MS"])/1000.0
tol=float(os.environ.get("KVP_ABORT_TOL_MS","250"))/1000.0
t0=time.monotonic()                      # r32.2 R3: monotic, never wall clock
deadline=t0+win                          # ONE absolute deadline for everything
sock=socket.socket(socket.AF_INET,socket.SOCK_STREAM)
sock.setblocking(False)                  # r32.2: neither connect nor send may
                                         # exceed the deadline by blocking
phase="connect"
got=0; buf=b""; hdr_end=-1; sent=0   # r32.2: defined up front -- any phase may exit early
try:
    try:
        sock.connect((u.hostname,u.port))
    except BlockingIOError:
        pass
    while True:                          # connect completion, deadline-bounded
        left=deadline-time.monotonic()
        if left<=0:
            raise TimeoutError("connect")
        _,w,_=select.select([], [sock], [], left)
        if w:
            err=sock.getsockopt(socket.SOL_SOCKET,socket.SO_ERROR)
            if err!=0:
                raise OSError(err,"connect")
            break
    phase="send"
    out=hdr+body                          # request transmission, also bounded
    while out:
        left=deadline-time.monotonic()
        if left<=0:
            raise TimeoutError("send")
        _,w,_=select.select([], [sock], [], left)
        if w:
            n=sock.send(out[:65536])
            out=out[n:]
    sent=1                                # r34 R10: the WHOLE request reached the socket
    phase="read"
    while True:
        left=deadline-time.monotonic()
        if left<=0:
            break
        readable,_,_=select.select([sock],[],[],left)
        if not readable:
            break
        try:
            chunk=sock.recv(4096)
        except Exception:
            break
        if not chunk:
            break
        buf+=chunk
        if hdr_end<0:
            k=buf.find(b"\r\n\r\n")
            if k>=0:
                hdr_end=k+4
        if hdr_end>=0:
            got=len(buf)-hdr_end
except TimeoutError:
    pass            # the deadline said stop -- whatever phase we were in
except OSError:
    pass            # connection reset / refused while we were timing it
closed=time.monotonic()
try:
    sock.close()
except Exception:
    pass
headers_seen=1 if hdr_end>=0 else 0
# r33 R2: "before the first byte" means the first BODY byte (the first SSE /
# token chunk) -- Starlette sends `http.response.start` headers before the
# first chunk, so headers alone prove nothing about the retrieve. An abort is
# early ONLY when zero body bytes arrived before the close.
early=1 if (got<=0 and sent) else 0     # r34 R10: never-sent requests are not early aborts
ms_close=(closed-t0)*1000.0
over=ms_close-win*1000.0
# r32.2 R3: an abort that closed LATER than its window plus tolerance is
# recorded "late=1" and NEVER counts as a successful early abort -- a false
# timing proof (delayed connect or stalled send) must not produce before_first_byte=1
late=1 if over > tol*1000.0 else 0
if late:
    early=0
with open(os.environ["KVP_AF"],"a") as fh:
    fh.write("ABRT before_first_byte=%d ms=%.0f body_bytes=%d sent=%d late=%d headers_seen=%d\n"
             % (early,ms_close,got,sent,late,headers_seen))
print("ABRT early=%d late=%d headers_seen=%d" % (early,late,headers_seen))
PYEOF
}
# ---------------------------------------------------------------------------
# shared checks (engine log, server log, metrics, text compare)
# ---------------------------------------------------------------------------
engine_alive(){ docker inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null | grep -q true; }
traceback_count(){ log_since | grep -ac 'Traceback (most recent call last)' || true; }
# r32 R4: the allow-list is a FILE of FIXED substrings (grep -Fv), no BRE
# asterisks -- an "ERROR ... client disconnected by peer" line must really be
# allowed. Kept explicit on purpose.
C_ALLOWED="$OUTDIR/allowed-errors.txt"
cat > "$C_ALLOWED" <<'ALLEOF'
client disconnected
Client disconnected
connection reset
broken pipe
AbortError
Request aborted
request aborted
aborted by client
disconnected by peer
ALLEOF
engine_errors(){ log_since | grep -aE '(^|[^A-Za-z])ERROR([^A-Za-z]|$)' | grep -Fv -f "$C_ALLOWED" | grep -v '^$' || true; }
l2_failures(){ # L2 store-failure scanner over the cache-server log since a mark
  # r34.1: the scanner's evidence block (first failing line + its traceback)
  # is KEPT in $OUTDIR/l2-failures-<mark>.txt -- it used to go to /dev/null,
  # so the hardware INCONCLUSIVE named no cause (found later by hand: serde
  # temp alloc failed in a fragmented L1). Prints 1/0 as before.
  local _r=0 _f="$OUTDIR/l2-failures-$1.txt"
  kvp_scan_l2_failures "$LOG" "$1" >"$_f" 2>&1 || _r=$?
  if [ "$_r" -eq 1 ]; then echo 1; else rm -f "$_f"; echo 0; fi
}
# r34.1: the scanner block starts AT the first "Store task N ... failed" line --
# the CAUSE is logged one line EARLIER ("Serde wrapper: temp alloc failed",
# "Failed to batched allocate ... no enough memory"), so the block alone shows
# only a huge key list. The summary greps the cause lines explicitly.
L2_ALLOC_RE='Serde wrapper: temp alloc failed|Failed to batched allocate'
L2_TASKFAIL_RE='Store task [0-9]+ to adapter [0-9]+ failed|Serde task [0-9]+ \((SERIALIZE|DESERIALIZE)\) failed'
l2_failure_is_alloc(){ # 1 when L1 (RAM) allocation failures were logged since the mark
  local _a
  _a="$(srv_since "$1" | grep -acE "$L2_ALLOC_RE" || true)"
  if [ "${_a:-0}" -gt 0 ]; then echo 1; else echo 0; fi
}
l2_failure_evidence(){ # one line for a message; full summary -> $OUTDIR/l2-failures-<mark>.summary.txt
  local _m="$1" _s="$OUTDIR/l2-failures-$1.summary.txt" _n _a
  _n="$(srv_since "$_m" | grep -acE "$L2_TASKFAIL_RE" || true)"
  _a="$(srv_since "$_m" | grep -acE "$L2_ALLOC_RE" || true)"
  {
    echo "failed L2 store/serde tasks: ${_n:-0}; L1 allocation failures: ${_a:-0}"
    srv_since "$_m" | grep -aE "$L2_ALLOC_RE|$L2_TASKFAIL_RE" | head -n 6 | cut -c1-240 || true
    if [ -s "$OUTDIR/l2-failures-$_m.txt" ]; then
      echo "--- kvp_scan_l2_failures block:"
      cat "$OUTDIR/l2-failures-$_m.txt"
    fi
  } > "$_s"
  printf '%s -- evidence: %s' "$(head -n 4 "$_s" | cut -c1-200 | tr '\n' ' ' | tr -s ' ')" "$_s"
}
l2_stores_ok(){ # L2 store success events since a mark (warmup proof)
  srv_since "$1" | grep -ac 'L2 store completed: adapter [0-9]*, [1-9][0-9]* succeeded, 0 failed' || true
}
l2_reads(){ # L2 (disk -> memory) read events since a mark
  srv_since "$1" | grep -ac 'L2 prefetch load completed: request [0-9]*, [1-9][0-9]* loaded' || true
}
stuck_requests(){ KVP_URL="$API" python3 - <<'PYEOF'
import os,sys,urllib.request
req=urllib.request.Request(os.environ["KVP_URL"]+"/metrics",
    headers={"Authorization":"Bearer "+os.environ["KVP_KEY"]})
try:
    with urllib.request.urlopen(req,timeout=15) as r:
        m=r.read().decode()
    run=wait=0
    for line in m.splitlines():
        if line.startswith("vllm:num_requests_running{"):
            run=float(line.rsplit(" ",1)[1])
        elif line.startswith("vllm:num_requests_waiting{"):
            wait=float(line.rsplit(" ",1)[1])
    print(f"{int(run)} {int(wait)}")
except Exception:
    print("NA NA")
PYEOF
}
# ---------------------------------------------------------------------------
# r34.2: answers are judged by scripts/kvp_judge.py -- the SIZE of the
# difference between next-token distributions (nats), against a noise floor
# measured on reference runs that did not touch the path under test. The old
# d_compare ("first divergent token inside 32 tokens = FAIL") called every
# hardware prompt corrupt: the engine forks from ITSELF at a near-tie (T0 vs T1,
# no disk, diverged at token 7-23 on 2026-12-06). See kvp_judge.py's doc.
# ---------------------------------------------------------------------------
JUDGE_PASS_ABS="${PR_CHECKS_JUDGE_PASS_ABS:-1.0}"
JUDGE_FAIL_ABS="${PR_CHECKS_JUDGE_FAIL_ABS:-4.0}"
# one random salt per run; every cold control gets its own suffix
CTRL_SALT="kvpctrl-$(od -An -N6 -tx1 /dev/urandom | tr -d ' \n')"
json_raw(){ # like json_get, but prints "null" for a missing/None field
  python3 -c 'import json,sys;v=json.load(open(sys.argv[1])).get(sys.argv[2]);print("null" if v is None else v)' "$1" "$2" 2>/dev/null || echo null
}
judge_run(){ # judge_run <spec.json> <items-file>  (items: tag|pt|NAME=path|REF=path,REF=path)
  python3 - "$2" "$1" "$JUDGE_PASS_ABS" "$JUDGE_FAIL_ABS" <<'PYEOF'
import json,sys
items=[]
for l in open(sys.argv[1]).read().splitlines():
    if not l.strip():
        continue
    tag,pt,test,refs=l.split("|",3)
    tn,tp=test.split("=",1)
    rd={}
    for r in refs.split(","):
        if r:
            n,p=r.split("=",1); rd[n]=p
    items.append({"tag":tag,"pt":int(pt) if pt.isdigit() else pt,"refs":rd,"test":[tn,tp]})
json.dump({"pass_abs":float(sys.argv[3]),"fail_abs":float(sys.argv[4]),"items":items},
          open(sys.argv[2],"w"))
PYEOF
  python3 "$HERE/kvp_judge.py" "$1"
}
judge_items(){ # judge_items <spec.json> -> "tag|VERDICT|why" per item
  python3 -c 'import json,sys
r=json.load(open(sys.argv[1]+".result.json"))
for it in r["items"]:
    print("%s|%s|%s" % (it["tag"], it["verdict"], it.get("why","")))' "$1"
}
# ---------------------------------------------------------------------------
# r34 R7/R8/R9: token targets and prompt sizing.
#  * LMC_CHUNK is ALWAYS required (the warm-up gate counts stored chunks).
#  * D target = max(2 x sliding_window, 4 x chunk); the model config comes from
#    the shared _kvp_resolve_model_dir (the old find in live/ + configs/ never
#    found the HF config.json).
#  * Prompts are sized in CHARACTERS from a float chars/token rate (milli-chars
#    per token, no integer truncation), sent ONCE, verified against the real
#    usage.prompt_tokens and rebuilt ONCE scaled by the measured rate.
# ---------------------------------------------------------------------------
LMC_CHUNK="${LMCACHE_CHUNK_SIZE:-}"
[ -z "$LMC_CHUNK" ] && LMC_CHUNK="$(grep -h '^LMCACHE_CHUNK_SIZE=' "$ROOT/live"/*.env "$ROOT/configs"/*/*.env 2>/dev/null | head -1 | sed 's/.*=//' | tr -d '[:space:]' || true)"
if [ -z "$LMC_CHUNK" ] || ! [ "$LMC_CHUNK" -gt 0 ] 2>/dev/null; then
  INCONC "cannot determine the LMCache chunk size (LMCACHE_CHUNK_SIZE not set, not found in live/*.env or configs/*/*.env) -- the D token target and the warm-up gate are unknown, recovery cannot be validated"
fi
D_TOKEN_TARGET=$(( LMC_CHUNK * 4 ))
D_TARGET_SRC="4 x lmc_chunk ($LMC_CHUNK)"
MODEL_CFG=""
_md="$(_kvp_resolve_model_dir "$ROOT" 2>/dev/null || true)"
[ -n "$_md" ] && [ -f "$_md/config.json" ] && MODEL_CFG="$_md/config.json"
D_SW=""
if [ -n "$MODEL_CFG" ]; then
  D_SW="$(python3 - "$MODEL_CFG" <<'PYEOF' || true
import json,sys
c=json.load(open(sys.argv[1]))
tc=c.get("text_config") or {}
for k in ("sliding_window","sliding_window_size"):
    v=c.get(k, tc.get(k))
    if isinstance(v,int) and v>0:
        print(v); break
PYEOF
)"
fi
if [ -n "$D_SW" ] && [ $(( D_SW * 2 )) -gt "$D_TOKEN_TARGET" ]; then
  D_TOKEN_TARGET=$(( D_SW * 2 ))
  D_TARGET_SRC="2 x sliding_window ($D_SW from $MODEL_CFG)"
elif [ -n "$D_SW" ]; then
  D_TARGET_SRC="$D_TARGET_SRC (> 2 x sliding_window $D_SW from $MODEL_CFG)"
else
  D_TARGET_SRC="$D_TARGET_SRC (model config.json: ${MODEL_CFG:-not found via _kvp_resolve_model_dir}, no sliding_window)"
fi
echo "  D token target: $D_TOKEN_TARGET tokens ($D_TARGET_SRC, from prompt_tokens)"
echo "== WARMUP: $C_ROUNDS unique prefixes + D prompts (T0/T1) =="
eng_since_now
W_MARK="$(log_size)"
mk_prefix(){ # mk_prefix <idx> <target-chars> <outfile>  (unique marker at the START)
  # r34.2: the body is NO LONGER one phrase repeated hundreds of times. With
  # identical chunks a misplaced/swapped/stale chunk restored from disk changes
  # almost nothing in the answer, so D could not see the bugs #5972 is about.
  # Every line now differs (numbers, word pairs), and an access code in the
  # FIRST chunk is asked for in the question, so the answer depends on KV that
  # sits far inside the restored region. The calibration probe uses the same
  # generator, so the chars/token rate still matches.
  KVP_IDX="$1" KVP_CHARS="$2" KVP_OUT="$3" python3 - <<'PYEOF'
import hashlib,os
idx=os.environ["KVP_IDX"]; target=int(os.environ["KVP_CHARS"])
tag=os.urandom(4).hex()
w=["amber","birch","cobalt","delta","ember","fjord","garnet","harbor","indigo",
   "juniper","kestrel","lumen","marble","nectar","onyx","pewter","quartz","raven",
   "saffron","tundra","umber","velvet","willow","xenon","yarrow","zephyr"]
h=int(hashlib.sha256((idx+tag).encode()).hexdigest(),16)
code="%s-%d-%s" % (w[h%26].upper(), 1000+h%9000, w[(h//26)%26].upper())
head=f"RUN{idx}-{tag} tag-unique-start. Access code for {idx}: {code}. Task background: "
tail=f"\nRemember this text.\nQ: what is the access code for {idx}? Then write a short note {idx}."
# Never EXCEED the target (a sub-chunk probe must stay sub-chunk): stop
# before the line that would overshoot; at least one line is always written.
body=[]; size=len(head)+len(tail); n=0
while True:
    n+=1
    line=("Line %d: item %s.%d sits in rack %d next to the %s %s crate. "
          % (n, idx, n, (n*37+h)%997, w[(h+n*7)%26], w[(h+n*11)%26]))
    if body and size+len(line) > target:
        break
    body.append(line); size+=len(line)
open(os.environ["KVP_OUT"],"w").write(head+"".join(body)+tail)
PYEOF
}
# calibration probe: measures the chars/token rate. Its prompt is unique, so
# LMCache stores its full chunks like any warm-up prompt -- the warm-up gate
# below counts them on BOTH sides (expected minimum and stored sum).
PROBE="$OUTDIR/w-probe.txt"
mk_prefix 0 2000 "$PROBE"
chat "$OUTDIR/w-probe.json" "$PROBE" warmup 16 >/dev/null \
  || INCONC "the warm-up probe request failed: $(chat_err "$OUTDIR/w-probe.json")"
PT="$(json_get "$OUTDIR/w-probe.json" prompt_tokens)"
[ "${PT:-0}" -gt 0 ] || INCONC "usage.prompt_tokens is missing from the engine answer -- cannot calibrate prompt length in tokens at all (R6a)"
BYTES="$(wc -c < "$PROBE")"
CPT_M=$(( BYTES * 1000 / PT ))          # milli-chars per token (2.7 chars/token -> 2700)
[ "$CPT_M" -ge 500 ] || CPT_M=500
echo "  calibration: $PT prompt_tokens for $BYTES chars -> $(( CPT_M / 1000 )).$(printf '%03d' $(( CPT_M % 1000 ))) chars/token"
SP_PT=0; SP_REBUILDS=0
size_prompt(){ # size_prompt <idx> <target-tokens> <prompt-file> <out.json> <phase> <label>
  # Result in the GLOBAL SP_PT (no $(...): INCONC must exit the MAIN shell).
  local idx="$1" tgt="$2" pf="$3" out="$4" phase="$5" label="$6" chars attempt=0 pt
  chars=$(( tgt * CPT_M * 125 / 100 / 1000 ))
  while :; do
    attempt=$(( attempt + 1 ))
    mk_prefix "$idx-$attempt" "$chars" "$pf"
    chat "$out" "$pf" "$phase" 64 true >/dev/null \
      || INCONC "$label request failed: $(chat_err "$out")"
    pt="$(json_get "$out" prompt_tokens)"
    if [ "${pt:-0}" -ge "$tgt" ]; then SP_PT="$pt"; return 0; fi
    if [ "$attempt" -ge 2 ]; then
      INCONC "$label is undersized after a rebuild: got ${pt} prompt_tokens, target $tgt ($D_TARGET_SRC) -- the prompt is NOT longer than the window (recovery is not exercised), D cannot be validated"
    fi
    echo "  $label undersized (got ${pt}, target $tgt) -- rebuilding once"
    SP_REBUILDS=$(( SP_REBUILDS + 1 ))
    [ "${pt:-0}" -gt 0 ] || pt=1
    chars=$(( chars * tgt * 12 / 10 / pt ))
  done
}
# WARMUP-C: each prefix is sent exactly ONCE at its final size, with logprobs
# (the round-1 answer is the token-level "before" for the post-C comparison).
C_PTS=""
for k in $(seq 1 "$C_ROUNDS"); do
  size_prompt "$k" "$D_TOKEN_TARGET" "$OUTDIR/c-prefix-$k.txt" "$OUTDIR/w-c-$k.json" warmup "C prefix $k"
  C_PTS="$C_PTS $SP_PT"
done
# WARMUP-D: T0 (cold, unique marker at the START) + T1 (same prompt)
D_PTS=""
for i in 1 2 3; do
  size_prompt "D$i" "$D_TOKEN_TARGET" "$OUTDIR/d-$i-prompt.txt" "$OUTDIR/d-$i-t0.json" d0 "D prompt $i"
  _pt="$SP_PT"
  chat "$OUTDIR/d-$i-t1.json" "$OUTDIR/d-$i-prompt.txt" d1 64 true >/dev/null \
    || INCONC "D T1 request $i failed: $(chat_err "$OUTDIR/d-$i-t1.json")"
  D_PTS="$D_PTS $_pt"
done
# r34 R8: the gate counts STORED CHUNKS (sum of "N succeeded"), not events.
# Lower bound = sum over the FINAL C/D prompts of floor((prompt_tokens-1)/chunk);
# the probe and the undersized first attempts are not required (they may or may
# not store -- a sub-chunk probe stores nothing at all).
l2_stored_keys(){ # sum of succeeded keys in "L2 store completed" lines since a mark
  srv_since "$1" | grep -aoE 'L2 store completed: adapter [0-9]+, [0-9]+ succeeded, 0 failed' \
    | awk '{ s += $6 } END { print s + 0 }' || true
}
# r34.2: the stored sum starts at W_MARK, BEFORE the probe, so the probe's own
# chunks are in it; they must be in the minimum too, or they pad the sum and a
# warm-up missing up to that many chunks still passes (seen once the probe
# stopped being one phrase repeated: its chunks alone covered the deficit).
WARMUP_KEYS_MIN=$(( (PT - 1) / LMC_CHUNK ))
for _p in $C_PTS $D_PTS; do
  WARMUP_KEYS_MIN=$(( WARMUP_KEYS_MIN + (_p - 1) / LMC_CHUNK ))
done
echo "  warm-up done; waiting for >= $WARMUP_KEYS_MIN stored chunks in L2 (up to 120s)..."
STORED=0
for w in $(seq 1 24); do
  STORED="$(l2_stored_keys "$W_MARK")"
  [ "${STORED:-0}" -ge "$WARMUP_KEYS_MIN" ] && break
  sleep 5
done
echo "  L2 chunks stored after warm-up: $STORED (minimum $WARMUP_KEYS_MIN)"
if [ "$(l2_failures "$W_MARK")" != "0" ]; then
  if [ "$(l2_failure_is_alloc "$W_MARK")" = "1" ]; then
    INCONC "L2 store FAILURES during the warm-up (kvp_scan_l2_failures), caused by L1 (RAM) allocation failures in the cache server -- an infrastructure limit, NOT the PRs: $(l2_failure_evidence "$W_MARK"). Fix: give L1 headroom (lower LMCACHE_EVICTION_TRIGGER_WATERMARK, e.g. 0.75; check that no KVP_EVICT_TRIGGER_WATERMARK in configs/generic/cache.env.local overrides it), restart the stack (bash scripts/kvp down && bash scripts/kvp up), rerun"
  fi
  INCONC "L2 store FAILURES during the warm-up (kvp_scan_l2_failures) -- the disk path is broken before the PR checks even start: $(l2_failure_evidence "$W_MARK"). Fix L2 first (bash scripts/kvp status)"
fi
[ "${STORED:-0}" -ge "$WARMUP_KEYS_MIN" ] || INCONC "only $STORED of >= $WARMUP_KEYS_MIN expected chunks were stored to L2 after the warm-up -- the warmup is INCOMPLETE, disk retrieve cannot be proven later (note: if LMCACHE_LOG_LEVEL is not DEBUG the store-completion lines may not appear in the log at all -- check that first)"
# ---- ONE full restart (R1) -- after it the prefixes live on DISK only -----
echo "== FULL RESTART (engine first, then cache -- round 46 order) =="
if [ "${PR_CHECKS_SKIP_RESTART:-0}" = "1" ]; then
  echo "TEST MODE: PR_CHECKS_SKIP_RESTART=1 set -- the restart is SKIPPED, D cannot be proven"
  D_SKIPPED=1
else
  D_SKIPPED=0
  # r32: the restart routine is shared (restart-lib.sh); SCRIPTS_DIR lets the
  # machine-free tests swap in stub stop-cache/start-cache/ipc-test scripts,
  # and api_ok is exported as a function so the lib's `bash -c` probe sees it.
  SCRIPTS_DIR="${KVP_SCRIPTS_DIR:-$HERE}"
  export -f api_ok
  kvp_full_restart "$SCRIPTS_DIR" "$CONTAINER" "api_ok" || exit $?
fi
if [ -f "$LOG" ]; then M0="$(wc -c < "$LOG")"; else M0=0; fi
# ---------------------------------------------------------------------------
# SCENARIO C (#4136): abort a stream request DURING a disk-backed retrieve.
# Round k aborts 4 streams over prefix k at random 0..C_ABORT_MAX_MS; after
# the restart the prefix is only on DISK, so the aborts land inside the
# retrieve window. Disk proof (R2): > 0 L2 prefetch-load events during C or
# the scenario is INCONCLUSIVE -- without them nothing about the retrieve was
# proven. Early-abort proof (R3): >= MIN_EARLY_PCT% of the abort lines say
# before_first_byte=1 and every abort printed its line.
# ---------------------------------------------------------------------------
echo "== SCENARIO C (#4136): abort during retrieve over $C_ROUNDS disk prefixes =="
eng_since_now
C_MARK="$M0"
AF="$OUTDIR/c-aborts.txt"
: > "$AF"
C_LAUNCHED=0            # r32.1 R7: REAL abort launches, counted per spawn
for round in $(seq 1 "$C_ROUNDS"); do
  pids=()
  for k in 1 2 3 4; do
    ms=$(( C_ABORT_MIN_MS + $(od -An -N2 -tu2 /dev/urandom | tr -d ' ') % (C_ABORT_MAX_MS - C_ABORT_MIN_MS + 1) ))
    abort_stream "$OUTDIR/c-prefix-$round.txt" "$ms" "$AF" >/dev/null 2>/dev/null &
    pids+=("$!")
    C_LAUNCHED=$((C_LAUNCHED + 1))   # r32.1 R7: count REAL launches, not just the plan
  done
  wait "${pids[@]}" 2>/dev/null || true
  if [ $(( round % 5 )) -eq 0 ] || [ "$round" = 1 ]; then
    printf '[C] round %d/%s done, lines so far: %s\n' "$round" "$C_ROUNDS" \
      "$(wc -l < "$AF" 2>/dev/null | tr -d ' ')"
  fi
done
C_TOTAL=$(( C_ROUNDS * 4 ))
C_LINES="$(wc -l < "$AF" 2>/dev/null | tr -d ' ')"
# r32.2 R3: an abort is EARLY only when it closed BEFORE the first byte AND
# within its deadline tolerance -- `late=1` lines are stripped from the count.
C_EARLY="$(grep '^ABRT before_first_byte=1 ' "$AF" 2>/dev/null | grep -c ' late=0 ' || true)"
C_EARLY="${C_EARLY:-0}"
C_LATE="$(grep -c ' late=1 ' "$AF" 2>/dev/null || true)"
C_LATE="${C_LATE:-0}"
# r33 R2: both shares are reported -- "early" counts aborts with ZERO body
# bytes before close; "headers seen" counts aborts whose response headers
# arrived (headers alone say nothing -- Starlette sends them before the first
# SSE chunk).
C_HDRSEEN="$(grep -c ' headers_seen=1$' "$AF" 2>/dev/null || true)"
C_NOTSENT="$(grep -c ' sent=0 ' "$AF" 2>/dev/null || true)"     # r34 R10
C_NOTSENT="${C_NOTSENT:-0}"
C_HDRSEEN="${C_HDRSEEN:-0}"
C_DIST=0
[ "$C_TOTAL" -gt 0 ] && C_DIST=$(( C_EARLY * 100 / C_TOTAL ))
echo "  abort lines: $C_LINES/$C_TOTAL, early (no body byte yet): $C_EARLY ($C_DIST%), headers seen: $C_HDRSEEN, late (missed deadline): $C_LATE"
C_READS="$(l2_reads "$C_MARK")"
echo "  L2 disk-read events during C: $C_READS"
echo "  waiting ${C_SETTLE}s for any stuck request to settle..."
sleep "$C_SETTLE"
C_VERDICT="PASS"; C_NOTES=""
# (R3) lost aborts / early-share gate
if [ "${C_LINES:-0}" -lt "$C_TOTAL" ]; then
  C_VERDICT="INCONCLUSIVE"; C_NOTES="$C_NOTES
- $((C_TOTAL - C_LINES)) of $C_TOTAL aborts printed no line (lost -- python crash or early socket death)"
fi
if [ "$C_DIST" -lt "$MIN_EARLY_PCT" ]; then
  C_VERDICT="INCONCLUSIVE"; C_NOTES="$C_NOTES
- only $C_DIST% of the aborts landed before the first response byte (threshold $MIN_EARLY_PCT%) -- the retrieve window was not engaged"
fi
# (r32.2 R3) a late abort is INVALID timing evidence: a stream that connected
# or transmitted past its window proves nothing about the retrieve, so any
# late abort invalidates the whole early-abort proof -> INCONCLUSIVE.
if [ "${C_NOTSENT:-0}" -gt 0 ]; then
  C_NOTES="$C_NOTES
- $C_NOTSENT of $C_TOTAL aborts closed BEFORE the request was fully sent (never reached the server) -- counted as NOT early"
fi
if [ "${C_LATE:-0}" -gt 0 ]; then
  C_VERDICT="INCONCLUSIVE"; C_NOTES="$C_NOTES
- $C_LATE of $C_TOTAL aborts closed AFTER their deadline tolerance (delayed connect or stalled transmission) -- their timing is invalid, the early-abort proof cannot stand"
fi
# (R2) disk proof
if [ "${C_READS:-0}" -le 0 ]; then
  C_VERDICT="INCONCLUSIVE"; C_NOTES="$C_NOTES
- zero L2 prefetch-load events during C -- the retrieve did NOT come from disk, nothing was proven"
fi
# engine-log + request checks (r32 R10: exact strings, S3/S5/S6/S8/S9)
if ! engine_alive; then
  C_VERDICT="FAIL"; C_NOTES="$C_NOTES
- the engine container '$CONTAINER' is DEAD after the abort series"
fi
C_TB="$(traceback_count)"
if [ "${C_TB:-0}" -gt 0 ]; then
  C_VERDICT="FAIL"; C_NOTES="$C_NOTES
- $C_TB 'Traceback' occurrences in the engine log since scenario C started"
fi
C_ERRS="$(engine_errors)"
if [ -n "$C_ERRS" ]; then
  C_VERDICT="FAIL"; C_NOTES="$C_NOTES
- engine log ERROR lines outside the allow-list:
$(printf '%s\n' "$C_ERRS" | head -5 | sed 's/^/    /')"
fi
C_L2FAIL="$(l2_failures "$C_MARK")"
if [ "$C_L2FAIL" != "0" ]; then
  # r34.1: an L1 (RAM) allocation failure is an infrastructure limit of the
  # cache server, not evidence against #4136 -- INCONCLUSIVE (never PASS while
  # persistence writes fail), not FAIL. Any other store failure stays FAIL.
  if [ "$(l2_failure_is_alloc "$C_MARK")" = "1" ]; then
    [ "$C_VERDICT" = "FAIL" ] || C_VERDICT="INCONCLUSIVE"; C_NOTES="$C_NOTES
- kvp_scan_l2_failures reports an L2 store failure during scenario C, caused by L1 (RAM) allocation failures -- infrastructure, not attributed to #4136: $(l2_failure_evidence "$C_MARK")"
  else
    C_VERDICT="FAIL"; C_NOTES="$C_NOTES
- kvp_scan_l2_failures reports an L2 store failure during scenario C: $(l2_failure_evidence "$C_MARK")"
  fi
fi
read -r C_RUN C_WAIT <<<"$(stuck_requests)"
if [ "$C_RUN" = "NA" ]; then
  C_VERDICT="FAIL"; C_NOTES="$C_NOTES
- /metrics did not answer (cannot prove no stuck requests)"
elif [ "$C_RUN" != "0" ] || [ "$C_WAIT" != "0" ]; then
  C_VERDICT="FAIL"; C_NOTES="$C_NOTES
- stuck requests ${C_SETTLE}s after the aborts: running=$C_RUN waiting=$C_WAIT (must be 0 0)"
fi
# r34.2: "after" (post-restart, after the abort series) is judged by
# kvp_judge.py against TWO references that never saw the aborts: the
# pre-restart warm-up answer (w-c-1, cold) and a post-restart COLD control
# (fresh cache_salt -> no prefix-cache and no LMCache hit). Same max_tokens 64
# + logprobs everywhere (R3). Keeps "the plain answer CHANGED" for the FAIL.
C_CMP=""; C_JLINE=""
if chat "$OUTDIR/c-after.json" "$OUTDIR/c-prefix-1.txt" cafter 64 true >/dev/null; then
  C_REFS="before=$OUTDIR/w-c-1.json"
  if chat "$OUTDIR/c-cold.json" "$OUTDIR/c-prefix-1.txt" ccold 64 true "$CTRL_SALT-c1" >/dev/null; then
    _cc="$(json_raw "$OUTDIR/c-cold.json" cached_tokens)"
    if [ "$_cc" = "0" ] || [ "$_cc" = "null" ]; then
      C_REFS="$C_REFS,cold=$OUTDIR/c-cold.json"
    else
      C_NOTES="$C_NOTES
- the salted cold control reports cached_tokens=$_cc (it hit a cache) -- excluded from the references"
    fi
  else
    C_NOTES="$C_NOTES
- the salted cold control failed: $(chat_err "$OUTDIR/c-cold.json") -- judged against the warm-up answer only"
  fi
  printf 'c-prefix-1|%s|after=%s|%s\n' "$(json_get "$OUTDIR/w-c-1.json" prompt_tokens)" \
    "$OUTDIR/c-after.json" "$C_REFS" > "$OUTDIR/c-judge.items"
  C_JUDGE="$(judge_run "$OUTDIR/c-judge.json" "$OUTDIR/c-judge.items" 2>&1 || true)"
  C_CMP="$(printf '%s\n' "$C_JUDGE" | grep '^| ' | head -n 1 || true)"
  C_JLINE="$(printf '%s\n' "$C_JUDGE" | grep '^JUDGE ' | head -n 1 || true)"
  C_JV="$(printf '%s\n' "$C_JLINE" | sed -n 's/^JUDGE verdict=\([A-Z]*\).*/\1/p')"
  C_WHY="$(judge_items "$OUTDIR/c-judge.json" 2>/dev/null | head -n 1 | cut -d'|' -f3-)"
  case "$C_JV" in
    PASS) case "$C_WHY" in *"no logprobs"*) C_NOTES="$C_NOTES
- before/after: $C_WHY" ;; esac ;;
    FAIL) C_VERDICT="FAIL"; C_NOTES="$C_NOTES
- the plain answer CHANGED after the abort series beyond the engine's own noise: $C_WHY" ;;
    WARN) C_NOTES="$C_NOTES
- before/after differ between the pass and the fail limit (review the numbers): $C_WHY" ;;
    INCONCLUSIVE) [ "$C_VERDICT" = "FAIL" ] || C_VERDICT="INCONCLUSIVE"; C_NOTES="$C_NOTES
- before/after cannot be judged: $C_WHY" ;;
    *) [ "$C_VERDICT" = "FAIL" ] || C_VERDICT="INCONCLUSIVE"; C_NOTES="$C_NOTES
- kvp_judge.py produced no verdict: $(printf '%s' "$C_JUDGE" | tail -n 3 | tr '\n' ' ')" ;;
  esac
else
  C_VERDICT="FAIL"; C_NOTES="$C_NOTES
- the post-scenario plain request failed: $(chat_err "$OUTDIR/c-after.json")"
fi
[ -n "$C_JLINE" ] && echo "  before/after $C_JLINE" || true
echo "  C result: $C_VERDICT (aborts $C_LINES/$C_TOTAL, early $C_EARLY/$C_TOTAL after-byte $((C_TOTAL-C_EARLY)), disk reads $C_READS)"
[ -n "$C_NOTES" ] && printf '%s\n' "$C_NOTES" | sed 's/^/  /' || true
# ---------------------------------------------------------------------------
# SCENARIO D (#5972): T2 (disk-backed) must answer like the runs that never
# touched the disk. T0 (cold) / T1 (prefix cache) were captured in the warm-up
# before the restart; T3 is a salted cold control after it; T2 uses the SAME
# prompts through LMCache L2. Length proof (R6a): each prompt's prompt_tokens
# must reach the D token target; shorter prompts -> INCONCLUSIVE. Disk proof
# (R6d): > 0 L2 reads per T2 -> else INCONCLUSIVE. Divergence (r34.2):
# kvp_judge.py measures the size of the difference in nats against the noise
# floor of T0/T1/T3 (a fork position alone means nothing on this engine).
# L2 store failures during D (R6e) -> FAIL (INCONCLUSIVE when caused by L1
# allocation). SKIP_RESTART -> SKIPPED (never PASS).
# ---------------------------------------------------------------------------
echo "== SCENARIO D (#5972): incomplete-object recovery (T2 disk-backed) =="
eng_since_now
# r34 R4: D's disk evidence is measured PER T2 request from a mark taken right
# before it -- the old D_MARK=$M0 (the post-restart mark) counted scenario C's
# reads as D's and gave a false PASS when T2 read nothing from disk.
D_MARK="$(log_size)"
D_READS=0
D_VERDICT="PASS"; D_NOTES=""; D_LINES=""; D_JLINE=""
: > "$OUTDIR/d-judge.items"
D_PTS_ARR=($D_PTS)
idx=0
for i in 1 2 3; do
  idx=$(( idx + 1 ))
  pt="${D_PTS_ARR[$((idx-1))]:-0}"
  if [ "${pt:-0}" -lt "$D_TOKEN_TARGET" ]; then
    D_VERDICT="INCONCLUSIVE"; D_NOTES="$D_NOTES
- prompt $i: only $pt prompt_tokens (target $D_TOKEN_TARGET) -- the prompt is NOT longer than the window, recovery is not exercised"
  fi
  _m="$(log_size)"
  if ! chat "$OUTDIR/d-$i-t2.json" "$OUTDIR/d-$i-prompt.txt" d2 64 true >/dev/null; then
    D_VERDICT="FAIL"; D_NOTES="$D_NOTES
- prompt $i: T2 (disk-backed) request failed: $(chat_err "$OUTDIR/d-$i-t2.json")"
    continue
  fi
  _r=0
  if [ "$D_SKIPPED" != "1" ]; then
    for _s in $(seq 1 "${PR_CHECKS_READ_WAIT:-10}"); do
      _r="$(l2_reads "$_m")"; [ "${_r:-0}" -gt 0 ] && break; sleep 1
    done
    if [ "${_r:-0}" -le 0 ]; then
      [ "$D_VERDICT" = "FAIL" ] || D_VERDICT="INCONCLUSIVE"; D_NOTES="$D_NOTES
- prompt $i: zero L2 prefetch-load events for its T2 -- this T2 did NOT come from disk, nothing was proven for it"
    fi
  fi
  D_READS=$(( D_READS + ${_r:-0} ))
  # r34.2: usage.prompt_tokens_details.cached_tokens is the ENGINE's own word
  # on how much of T2 came from a cache -- 0 means nothing was restored.
  _c2="$(json_raw "$OUTDIR/d-$i-t2.json" cached_tokens)"
  if [ "$_c2" = "0" ] && [ "$D_SKIPPED" != "1" ]; then
    [ "$D_VERDICT" = "FAIL" ] || D_VERDICT="INCONCLUSIVE"; D_NOTES="$D_NOTES
- prompt $i: T2 reports cached_tokens=0 -- the engine restored NOTHING for it, recovery was not exercised"
  fi
  # r34.2: T3 = the SAME prompt on the SAME (restarted) engine, COLD: a fresh
  # cache_salt misses both the prefix cache and LMCache. T2 vs T3 differ only
  # in where the prefix KV came from (disk vs compute) -- the cleanest control.
  _refs="T0=$OUTDIR/d-$i-t0.json,T1=$OUTDIR/d-$i-t1.json"
  if chat "$OUTDIR/d-$i-t3.json" "$OUTDIR/d-$i-prompt.txt" d3 64 true "$CTRL_SALT-d$i" >/dev/null; then
    _c3="$(json_raw "$OUTDIR/d-$i-t3.json" cached_tokens)"
    if [ "$_c3" = "0" ] || [ "$_c3" = "null" ]; then
      _refs="$_refs,T3=$OUTDIR/d-$i-t3.json"
    else
      D_NOTES="$D_NOTES
- prompt $i: the salted cold control T3 reports cached_tokens=$_c3 (it hit a cache) -- excluded from the references"
    fi
  else
    D_NOTES="$D_NOTES
- prompt $i: the salted cold control T3 failed: $(chat_err "$OUTDIR/d-$i-t3.json") -- judged against T0/T1 only"
  fi
  printf 'prompt-%s|%s|T2=%s|%s\n' "$i" "$pt" "$OUTDIR/d-$i-t2.json" "$_refs" >> "$OUTDIR/d-judge.items"
done
# r34.2: ONE judge call for all prompts -- the noise floor is the largest
# reference-pair distance over ALL prompts (T0~T1, T0~T3, T1~T3).
if [ -s "$OUTDIR/d-judge.items" ]; then
  D_JUDGE="$(judge_run "$OUTDIR/d-judge.json" "$OUTDIR/d-judge.items" 2>&1 || true)"
  D_LINES="$(printf '%s\n' "$D_JUDGE" | grep '^| ' || true)"
  D_JLINE="$(printf '%s\n' "$D_JUDGE" | grep '^JUDGE ' | head -n 1 || true)"
  if [ -z "$D_JLINE" ]; then
    [ "$D_VERDICT" = "FAIL" ] || D_VERDICT="INCONCLUSIVE"; D_NOTES="$D_NOTES
- kvp_judge.py produced no verdict: $(printf '%s' "$D_JUDGE" | tail -n 3 | tr '\n' ' ')"
  else
    while IFS='|' read -r _tag _v _why; do
      case "$_v" in
        PASS) case "$_why" in *"no logprobs"*) D_NOTES="$D_NOTES
- $_tag: $_why" ;; esac ;;
        FAIL) D_VERDICT="FAIL"; D_NOTES="$D_NOTES
- $_tag: $_why (corrupt recovery)" ;;
        INCONCLUSIVE) [ "$D_VERDICT" = "FAIL" ] || D_VERDICT="INCONCLUSIVE"; D_NOTES="$D_NOTES
- $_tag: $_why" ;;
        WARN) [ "$D_VERDICT" = "PASS" ] && D_VERDICT="WARN"; D_NOTES="$D_NOTES
- $_tag: $_why -- review the numbers" ;;
      esac
    done < <(judge_items "$OUTDIR/d-judge.json" 2>/dev/null || true)
  fi
fi
D_CACHED="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("cached_tokens"))' "$OUTDIR/d-1-t2.json" 2>/dev/null || echo NA)"
echo "  L2 disk-read events during D: $D_READS, cached_tokens (T2 #1): $D_CACHED"
if [ "$D_SKIPPED" = "1" ]; then
  D_VERDICT="SKIPPED"; D_NOTES="$D_NOTES
- PR_CHECKS_SKIP_RESTART=1: the restart was skipped, T2 is a memory hit -- recovery of INCOMPLETE objects is NOT tested (this must never be a PASS)"
elif [ "${D_READS:-0}" -le 0 ]; then
  D_VERDICT="INCONCLUSIVE"; D_NOTES="$D_NOTES
- zero L2 prefetch-load events after the restart -- T2 did NOT come from disk, nothing was proven"
fi
D_L2FAIL="$(l2_failures "$D_MARK")"
if [ "$D_L2FAIL" != "0" ]; then
  # r34.1: an L1 (RAM) allocation failure is an infrastructure limit of the
  # cache server, not evidence against #5972 -- INCONCLUSIVE (never PASS while
  # persistence writes fail), not FAIL. Any other store failure stays FAIL.
  if [ "$(l2_failure_is_alloc "$D_MARK")" = "1" ]; then
    [ "$D_VERDICT" = "FAIL" ] || D_VERDICT="INCONCLUSIVE"; D_NOTES="$D_NOTES
- kvp_scan_l2_failures reports an L2 store failure during scenario D, caused by L1 (RAM) allocation failures -- infrastructure, not attributed to #5972: $(l2_failure_evidence "$D_MARK")"
  else
    D_VERDICT="FAIL"; D_NOTES="$D_NOTES
- kvp_scan_l2_failures reports an L2 store failure during scenario D: $(l2_failure_evidence "$D_MARK")"
  fi
fi
echo "  D result: $D_VERDICT (L2 disk reads: $D_READS)"
[ -n "$D_JLINE" ] && echo "  $D_JLINE" || true
[ -n "$D_NOTES" ] && printf '%s\n' "$D_NOTES" | sed 's/^/  /' || true
# ---------------------------------------------------------------------------
# REPORT (R8). Wheel = the lmcache version INSIDE the running engine
# container (the first vendor entry is a directory name, not a wheel);
# hardware = GPU names via nvidia-smi; PR heads come from SOURCES.md (never
# hardcoded). Timestamped file + latest copy, old reports kept. The control
# line is honest: the image identity gate refuses unpatched images, so this
# run claims only "no failure WITH the patches".
# ---------------------------------------------------------------------------
WHEEL="$(docker exec "$CONTAINER" python3 -c 'import importlib.metadata as m; print(m.version("lmcache"))' 2>/dev/null | head -1 || true)"
[ -n "$WHEEL" ] || WHEEL="unknown"
GPU_INFO="$(nvidia-smi --query-gpu=name --format=csv,noheader 2>/dev/null | sort | uniq -c | awk '{cnt=$1; $1=""; sub(/^ /,""); printf "%sx %s; ", cnt, $0}' | sed 's/; $//' || true)"
[ -n "$GPU_INFO" ] || GPU_INFO="unknown"
SHA_4136="$(grep -A 10 '## PR #4136' "$ROOT/vendor/patches/lmcache/SOURCES.md" 2>/dev/null | grep 'PR head' | grep -oE '\b[0-9a-f]{40}\b' | head -1 || true)"
SHA_5972="$(grep -A 10 '## PR #5972' "$ROOT/vendor/patches/lmcache/SOURCES.md" 2>/dev/null | grep 'PR head' | grep -oE '\b[0-9a-f]{40}\b' | head -1 || true)"
[ -n "$SHA_4136" ] || SHA_4136="unknown"
[ -n "$SHA_5972" ] || SHA_5972="unknown"
{
  # r32.1 R7: TEST MODE is the ACTUAL first line of the report (before the
  # title), so nobody can mistake a test run for a hardware proof at a glance.
  if [ -n "$TEST_MODE_VARS" ]; then
    echo "TEST MODE:$(for _v in $TEST_MODE_VARS; do printf ' %s' "$_v"; done) set — this run is NOT a hardware proof"
  fi
  echo "# PR #4136 / #5972 hardware checks"
  echo
  echo "- date: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "- wheel (lmcache version in $CONTAINER): $WHEEL"
  echo "- hardware: $GPU_INFO"
  echo "- PR #4136 head: $SHA_4136"
  echo "- PR #5972 head: $SHA_5972"
  echo "- image label org.kvp.lmc-patch-4136: $(docker inspect -f '{{index .Config.Labels "org.kvp.lmc-patch-4136"}}' "$CONTAINER" 2>/dev/null || echo '<absent>')"
  echo "- image label org.kvp.lmc-patch-5972: $(docker inspect -f '{{index .Config.Labels "org.kvp.lmc-patch-5972"}}' "$CONTAINER" 2>/dev/null || echo '<absent>')"
  echo "- engine container: $CONTAINER"
  echo "- requests: probe 1 + C warm-up $C_ROUNDS + D T0/T1 x6 + undersized rebuilds $SP_REBUILDS + D T2 x3 + D T3 (salted cold control) x3 + C abort streams expected $((C_ROUNDS * 4)) / launched $C_LAUNCHED / metric lines $C_LINES + C after 1 + C cold control 1"
  echo "- calibration: $PT prompt_tokens / $BYTES chars (${CPT_M} milli-chars per token); C prefix tokens:$C_PTS"
  echo "- L2 chunks stored in the warm-up: $STORED (minimum $WARMUP_KEYS_MIN incl. the calibration probe, chunk $LMC_CHUNK)"
  echo "- served model: $SERVED_MODEL_NAME"
  echo "- comparison: kvp_judge.py -- P = distance between next-token distributions in nats (max of the drift over the shared top-5 tokens above -6 nats before the first fork and the size of the fork itself); noise floor N = the largest P between reference runs that did not touch the path under test; PASS if Q <= max($JUDGE_PASS_ABS, 2N), FAIL if Q > max($JUDGE_FAIL_ABS, 4N), WARN between, INCONCLUSIVE if N > $JUDGE_FAIL_ABS. 'k=N' = the output token where two answers first fork ('no fork' = the same tokens throughout); a '>=' value is a lower bound."
  echo
  echo "## Scenario C (#4136, abort during a disk-backed retrieve)"
  echo
  echo "- result: **$C_VERDICT** (exit code: $([ "$C_VERDICT" = FAIL ] && echo 1 || { [ "$C_VERDICT" = INCONCLUSIVE ] && echo 5 || echo 0; }))"
  echo "- aborts: $C_LINES lines / $C_TOTAL sent, early (before first byte, on time): $C_EARLY ($C_DIST%), late (missed deadline): $C_LATE, after/into the body: $((C_TOTAL - C_EARLY - C_LATE))"
  echo "- L2 disk-read events during C: $C_READS; aborts never sent: $C_NOTSENT"
  if [ -n "$C_CMP" ]; then
    echo "- before/after (prefix 1): $C_JLINE (after = the plain request after the abort series; references: before = the warm-up answer before the restart, cold = salted post-restart control)"
    echo
    echo "| prefix | prompt tokens | noise: reference pairs | after vs each reference | Q | verdict |"
    echo "| --- | --- | --- | --- | --- | --- |"
    echo "$C_CMP"
    echo
  fi
  [ -n "$C_NOTES" ] && printf '%s\n' "$C_NOTES"
  echo
  echo "## Scenario D (#5972, incomplete-object recovery)"
  echo
  echo "- result: **$D_VERDICT** (exit code: $([ "$D_VERDICT" = FAIL ] && echo 1 || { { [ "$D_VERDICT" = INCONCLUSIVE ] || [ "$D_VERDICT" = SKIPPED ]; } && echo 5 || echo 0; }))"
  echo "- token target: $D_TOKEN_TARGET ($D_TARGET_SRC); prompt tokens: $D_PTS"
  echo "- L2 disk-read events during D: $D_READS, cached_tokens (T2 #1): $D_CACHED"
  echo
  echo "- judge: ${D_JLINE:-<none>} (T0 cold + T1 prefix-cache before the restart, T3 salted cold after it; T2 = disk-backed)"
  echo
  echo "| prompt | prompt tokens | noise: reference pairs | T2 vs each reference | Q | verdict |"
  echo "| --- | --- | --- | --- | --- | --- |"
  printf '%s\n' "$D_LINES" | grep '^|' || echo "| (none) | | | | | |"
  [ -n "$D_NOTES" ] && printf '%s\n' "$D_NOTES"
  echo
  echo "## Control"
  echo
  echo "- control: none -- the image identity gate refuses unpatched images; the result claims only 'no failure with the patches', not that the PRs fix anything"
} > "$REPORT_TS"
cp "$REPORT_TS" "$REPORT_LATEST"
echo
echo "== report written to $REPORT_TS (latest copy: $REPORT_LATEST) =="
cat "$REPORT_TS"
# ---- final exit: FAIL=1 beats everything, INCONCLUSIVE/SKIPPED=5, else 0 ---
rc=0
[ "$C_VERDICT" = "FAIL" ] && rc=1
[ "$D_VERDICT" = "FAIL" ] && rc=1
if [ "$rc" = "0" ]; then
  [ "$C_VERDICT" = "INCONCLUSIVE" ] && rc=5
  { [ "$D_VERDICT" = "INCONCLUSIVE" ] || [ "$D_VERDICT" = "SKIPPED" ]; } && rc=5
fi
exit "$rc"