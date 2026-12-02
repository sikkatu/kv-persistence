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
#           ENGINE-log checks + L2 checks + stuck requests + same answer,
#           and disk evidence: L2 prefetch-load events must be > 0 or the
#           scenario is INCONCLUSIVE (no L2 reads = the retrieve never hit
#           disk = nothing was proven);
#   D (#5972): T2 over the SAME prompts after the restart, token-level
#           comparison (logprobs when available, words otherwise), FAIL when
#           the first divergence is inside 32 units, WARN later; zero L2
#           reads after the restart -> INCONCLUSIVE; L2 store failures -> FAIL.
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
          PR_CHECKS_ABORT_MAX_MS PR_CHECKS_ABORT_MIN_MS PR_CHECKS_MIN_EARLY_ABORT_PCT; do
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
chat(){ # chat <out.json> <prompt-file> <phase> [max_tokens] [logprobs]
  local out="$1" pfile="$2" phase="$3" mt="${4:-64}" lp="${5:-false}"
  KVP_URL="$API" KVP_PFILE="$pfile" KVP_OUT="$out" KVP_PHASE="$phase" \
  KVP_MT="$mt" KVP_LP="$lp" python3 - <<'PYEOF'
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
if os.environ["KVP_LP"]=="true":
    req_obj["logprobs"]=True
    req_obj["top_logprobs"]=1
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
    toks=[]
    lp=ch.get("logprobs")
    if isinstance(lp,dict):
        toks=[(c.get("token") or "") for c in (lp.get("content") or [])]
    usage=o.get("usage") or {}
    open(os.environ["KVP_OUT"],"w").write(json.dumps({
        "text":txt,"reasoning":rsn,"tokens":toks,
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
l2_failures(){ # kotlin-store scanner over the cache-server log since a mark
  local _r=0
  kvp_scan_l2_failures "$LOG" "$1" >/dev/null 2>&1 || _r=$?
  [ "$_r" -eq 1 ] && echo 1 || echo 0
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
# d_compare(): token-level comparison (R6c). Uses logprobs tokens when the
# server returned them, WORDS otherwise (threshold 24 units then). Unequal
# lengths with a matching common part: divergence index = length of the
# SHORTER answer (never -1). Prints a report line and a verdict word.
d_compare(){ # d_compare <tag> <t0.json> <t1.json> <t2.json> [<prompt-tokens>]
  local tag="$1" f0="$2" f1="$3" f2="$4" pt="${5:-?}"
  KVP_F0="$f0" KVP_F1="$f1" KVP_F2="$f2" KVP_TAG="$tag" KVP_PT="$pt" python3 - <<'PYEOF'
import json,os
def load(p):
    return json.load(open(p))
t0,t1,t2=load(os.environ["KVP_F0"]),load(os.environ["KVP_F1"]),load(os.environ["KVP_F2"])
tag,pt=os.environ["KVP_TAG"],os.environ["KVP_PT"]
def units(x):
    if x.get("tokens"):
        return x["tokens"], "token"
    return (x.get("text") or "").split(), "word"
# r32.1 R6: use token comparison ONLY when ALL THREE answers carry logprobs;
# if any of T0/T1/T2 lacks them, fall back to WORDS for all three (mixing
# token-level for some and word-level for others gives non-comparable indices).
_have=[bool(t.get("tokens")) for t in (t0,t1,t2)]
use_tokens=all(_have)
def maybe(x):
    if use_tokens:
        return x.get("tokens") or [], "token"
    return ((x.get("reasoning") or "")+" "+(x.get("text") or "")).split(), "word"
a,kind=maybe(t0); b,_=maybe(t1); c,_=maybe(t2)
THR=32 if kind=="token" else 24
if not a and not b and not c:
    print(f"| {tag} | {pt} | 0 {kind}s | nothing to compare (empty answers, no logprobs) | INCONCLUSIVE |")
    raise SystemExit(0)
def firstdiff(x,y):
    n=min(len(x),len(y))
    for i in range(n):
        if x[i]!=y[i]:
            return i
    return min(len(x),len(y))   # one answer is a prefix of the other
d_ab=firstdiff(a,b) if a!=b else None
d_ac=firstdiff(a,c) if a!=c else None
w=None
for d in (d_ab,d_ac):
    if d is None: continue
    if w is None or d<w: w=d
if w is None:
    print(f"| {tag} | {pt} | {len(a)} {kind}s | identical ({kind}) | PASS |")
else:
    verdict="FAIL" if w<THR else "WARN"
    print(f"| {tag} | {pt} | {len(a)} {kind}s | first diff {kind} {w} | {verdict} |")
PYEOF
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
  KVP_IDX="$1" KVP_CHARS="$2" KVP_OUT="$3" python3 - <<'PYEOF'
import os
idx=os.environ["KVP_IDX"]; target=int(os.environ["KVP_CHARS"])
head=f"RUN{idx}-{os.urandom(4).hex()} tag-unique-start. Task background: "
tail=f"Remember this text.\nQ: short note {idx}."
unit="sikkatu body %s. " % idx
reps=max(1,-(-(target-len(head)-len(tail))//len(unit)))
open(os.environ["KVP_OUT"],"w").write(head+unit*reps+tail)
PYEOF
}
# calibration probe (NOT counted by the warm-up gate -- it only measures the rate)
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
WARMUP_KEYS_MIN=0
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
  INCONC "L2 store FAILURES during the warm-up (kvp_scan_l2_failures) -- the disk path is broken before the PR checks even start; fix L2 first (bash scripts/kvp status)"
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
  C_VERDICT="FAIL"; C_NOTES="$C_NOTES
- kvp_scan_l2_failures reports an L2 store failure during scenario C"
fi
read -r C_RUN C_WAIT <<<"$(stuck_requests)"
if [ "$C_RUN" = "NA" ]; then
  C_VERDICT="FAIL"; C_NOTES="$C_NOTES
- /metrics did not answer (cannot prove no stuck requests)"
elif [ "$C_RUN" != "0" ] || [ "$C_WAIT" != "0" ]; then
  C_VERDICT="FAIL"; C_NOTES="$C_NOTES
- stuck requests ${C_SETTLE}s after the aborts: running=$C_RUN waiting=$C_WAIT (must be 0 0)"
fi
# r34 R3: the "after" request uses the SAME max_tokens (64) and logprobs as the
# warm-up "before" (w-c-1.json) and is compared token-level with the D window
# (FAIL inside 32 tokens, WARN later) -- the old 16-vs-64 string compare was a
# guaranteed false FAIL, and with --reasoning-parser both `content`s can be
# EMPTY (a guaranteed false PASS).
C_CMP=""
if chat "$OUTDIR/c-after.json" "$OUTDIR/c-prefix-1.txt" cafter 64 true >/dev/null; then
  C_CMP="$(d_compare "c-prefix-1" "$OUTDIR/w-c-1.json" "$OUTDIR/w-c-1.json" "$OUTDIR/c-after.json" "$(json_get "$OUTDIR/w-c-1.json" prompt_tokens)")"
  case "$C_CMP" in
    *"| FAIL |"*) C_VERDICT="FAIL"; C_NOTES="$C_NOTES
- the plain answer CHANGED after the abort series inside the fail window: $C_CMP" ;;
    *"| INCONCLUSIVE |"*) [ "$C_VERDICT" = "PASS" ] && C_VERDICT="INCONCLUSIVE"; C_NOTES="$C_NOTES
- before/after answers are both empty and carry no logprobs -- nothing to compare" ;;
    *"| WARN |"*) C_NOTES="$C_NOTES
- the answer diverged after the abort series LATE (possible numeric drift): $C_CMP" ;;
  esac
else
  C_VERDICT="FAIL"; C_NOTES="$C_NOTES
- the post-scenario plain request failed: $(chat_err "$OUTDIR/c-after.json")"
fi
echo "  C result: $C_VERDICT (aborts $C_LINES/$C_TOTAL, early $C_EARLY/$C_TOTAL after-byte $((C_TOTAL-C_EARLY)), disk reads $C_READS)"
[ -n "$C_NOTES" ] && printf '%s\n' "$C_NOTES" | sed 's/^/  /' || true
# ---------------------------------------------------------------------------
# SCENARIO D (#5972): T2 (disk-backed) must regenerate T0 exactly. T0/T1 were
# captured in the warm-up (before the restart); T2 uses the SAME prompts now.
# Length proof (R6a): each prompt's prompt_tokens must reach the D token
# target; shorter prompts -> INCONCLUSIVE. Disk proof (R6d): > 0 L2 reads
# after the restart -> else INCONCLUSIVE. Divergence (R6c): tokens (or words
# when logprobs are missing), FAIL inside 32/24 units, WARN later. L2 store
# failures during D (R6e) -> FAIL. SKIP_RESTART -> SKIPPED (never PASS).
# ---------------------------------------------------------------------------
echo "== SCENARIO D (#5972): incomplete-object recovery (T2 disk-backed) =="
eng_since_now
# r34 R4: D's disk evidence is measured PER T2 request from a mark taken right
# before it -- the old D_MARK=$M0 (the post-restart mark) counted scenario C's
# reads as D's and gave a false PASS when T2 read nothing from disk.
D_MARK="$(log_size)"
D_READS=0
D_VERDICT="PASS"; D_NOTES=""; D_LINES=""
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
  line="$(d_compare "prompt-$i" "$OUTDIR/d-$i-t0.json" "$OUTDIR/d-$i-t1.json" "$OUTDIR/d-$i-t2.json" "$pt")"
  D_LINES="$D_LINES
$line"
  case "$line" in
    *"| FAIL |"*) D_VERDICT="FAIL"; D_NOTES="$D_NOTES
- prompt $i: divergence inside the fail window (corrupt recovery)" ;;
    *"| INCONCLUSIVE |"*) [ "$D_VERDICT" = "FAIL" ] || D_VERDICT="INCONCLUSIVE"; D_NOTES="$D_NOTES
- prompt $i: answers empty and without logprobs -- nothing to compare" ;;
    *"| WARN |"*)
      [ "$D_VERDICT" = "PASS" ] && D_VERDICT="WARN"
      D_NOTES="$D_NOTES
- prompt $i: later divergence -- possible numeric drift" ;;
  esac
done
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
  D_VERDICT="FAIL"; D_NOTES="$D_NOTES
- kvp_scan_l2_failures reports an L2 store failure during scenario D"
fi
echo "  D result: $D_VERDICT (L2 disk reads: $D_READS)"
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
  echo "- requests: probe 1 + C warm-up $C_ROUNDS + D T0/T1 x6 + undersized rebuilds $SP_REBUILDS + D T2 x3 + C abort streams expected $((C_ROUNDS * 4)) / launched $C_LAUNCHED / metric lines $C_LINES + C after 1"
  echo "- calibration: $PT prompt_tokens / $BYTES chars (${CPT_M} milli-chars per token); C prefix tokens:$C_PTS"
  echo "- L2 chunks stored in the warm-up: $STORED (minimum $WARMUP_KEYS_MIN, chunk $LMC_CHUNK)"
  echo "- served model: $SERVED_MODEL_NAME"
  echo
  echo "## Scenario C (#4136, abort during a disk-backed retrieve)"
  echo
  echo "- result: **$C_VERDICT** (exit code: $([ "$C_VERDICT" = FAIL ] && echo 1 || { [ "$C_VERDICT" = INCONCLUSIVE ] && echo 5 || echo 0; }))"
  echo "- aborts: $C_LINES lines / $C_TOTAL sent, early (before first byte, on time): $C_EARLY ($C_DIST%), late (missed deadline): $C_LATE, after/into the body: $((C_TOTAL - C_EARLY - C_LATE))"
  echo "- L2 disk-read events during C: $C_READS; aborts never sent: $C_NOTSENT"
  [ -n "$C_CMP" ] && echo "- before/after (prefix 1): $C_CMP"
  [ -n "$C_NOTES" ] && printf '%s\n' "$C_NOTES"
  echo
  echo "## Scenario D (#5972, incomplete-object recovery)"
  echo
  echo "- result: **$D_VERDICT** (exit code: $([ "$D_VERDICT" = FAIL ] && echo 1 || { { [ "$D_VERDICT" = INCONCLUSIVE ] || [ "$D_VERDICT" = SKIPPED ]; } && echo 5 || echo 0; }))"
  echo "- token target: $D_TOKEN_TARGET ($D_TARGET_SRC); prompt tokens: $D_PTS"
  echo "- L2 disk-read events during D: $D_READS, cached_tokens (T2 #1): $D_CACHED"
  echo
  echo "| prompt | prompt tokens | answer | first divergence | verdict |"
  echo "| --- | --- | --- | --- | --- |"
  printf '%s\n' "$D_LINES" | grep '^|' || echo "| (none) | | | | |"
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