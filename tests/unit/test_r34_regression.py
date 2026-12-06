# SPDX-License-Identifier: Apache-2.0
"""r34: regression tests for Round 34 review (kv 24ff1de).
See the T1 table: contract, visible errors, C budget, per-T2 disk reads,
reasoning fallback, model id, sizing, chunk gate, sliding window, unsent
abort, C failure resilience, report fields.
"""
from __future__ import annotations
import json
import re
import subprocess
import time
from pathlib import Path
ROOT = Path(__file__).resolve().parents[2]


def _h():
    import sys
    sys.path.insert(0, str(Path(__file__).parent))
    return __import__("test_r32_pr_report")


def _journal(stub: Path) -> list[dict]:
    f = stub / "requests.jsonl"
    return [json.loads(x) for x in f.read_text().splitlines()] if f.exists() else []


# ============================================================
# R1: no top_logprobs without logprobs=true in ANY POST
# ============================================================
def test_r1_request_contract(tmp_path):
    """> R1: the run completes; the journal shows NO POST with top_logprobs
    set without logprobs=true (the pinned vLLM 400 bug -- the whole round)."""
    h = _h()
    srv, port = h._start_api(tmp_path)
    try:
        p, stub = h._run_pr(tmp_path, port, rounds=1, abort_ms=100)
    finally:
        srv.shutdown()
    out = p.stdout + p.stderr
    jr = _journal(stub)
    assert jr, "the request journal must exist"
    bad = [r for r in jr if r.get("top_logprobs") is not None and r.get("logprobs") is not True]
    assert not bad, (
        "every POST with top_logprobs must ALSO have logprobs=true:\n" + str(bad))
    assert "result:" in out, "the run must reach the report:\n" + out[-800:]


# ============================================================
# R2: an HTTP request failure is VISIBLE (status + body excerpt)
# ============================================================
def test_r2_http_error_is_shown(tmp_path):
    """> R2: a 400 with a marker on the first warmup request -> rc 5; the output
    shows "HTTP 400" and the marker; the .err file exists; the API key never
    appears anywhere."""
    h = _h()
    srv, port = h._start_api(tmp_path)
    h._Stub.fail_phase = "warmup"; h._Stub.fail_code = 400
    h._Stub.fail_marker = "boom-400"
    try:
        p, stub = h._run_pr(tmp_path, port, rounds=1, abort_ms=100)
    finally:
        srv.shutdown()
    out = p.stdout + p.stderr
    assert p.returncode == 5, out[-800:]
    assert "HTTP 400" in out, out[-800:]
    assert "boom-400" in out, out[-800:]
    assert "chat[warmup]:" in out, (
        "the chat() stderr line must be printed live (not silently eaten by "
        "2>/dev/null):\n" + out[-800:])
    errs = list((tmp_path / "live").glob("pr-checks-*/w-probe.json.err"))
    assert errs, (
        "the error must be saved next to the answer file in OUTDIR:\n" + out[-800:])
    err_body = errs[-1].read_text()
    assert "HTTP 400" in err_body and "boom-400" in err_body, err_body
    assert "stub-key" not in out and "stub-key" not in err_body, (
        "the API key must NEVER leak into output or .err")


# ============================================================
# R3: "before"/"after" use the SAME budget (64 tokens, logprobs)
# ============================================================
def test_r3_c_after_same_budget(tmp_path):
    """> R3: the warm-up prefix 1 and the C-after request carry the SAME
    max_tokens and logprobs=true in the journal."""
    h = _h()
    srv, port = h._start_api(tmp_path)
    try:
        p, stub = h._run_pr(tmp_path, port, rounds=1, abort_ms=100)
    finally:
        srv.shutdown()
    jr = _journal(stub)
    warm = [r for r in jr if r["phase"] == "warmup" and r["max_tokens"] == 64
            and r.get("logprobs") is True]
    after = [r for r in jr if r["phase"] == "cafter"]
    assert warm, "warm-up requests must use max_tokens=64 + logprobs=true"
    assert after, "a cafter request must exist"
    assert after[0]["max_tokens"] == 64, (
        f"cafter max_tokens must equal the warm-up budget: {after[0]}")
    assert after[0]["logprobs"] is True, f"cafter must ask for logprobs: {after[0]}"


def test_r3_changed_answer_fails(tmp_path):
    """> R3: turn_changed (words AND tokens) after the aborts -> rc 1 and the
    report says 'the plain answer CHANGED' (C = FAIL), never a false PASS.
    Two runs: (a) logprobs token compare, (b) llprobs=False word-level
    fallback on reasoning+text (M3b must die HERE too)."""
    h = _h()
    srv, port = h._start_api(tmp_path)
    h._Stub.turn_changed = True
    try:
        p, _ = h._run_pr(tmp_path, port, rounds=1, abort_ms=100)
    finally:
        srv.shutdown()
    out = p.stdout + p.stderr
    assert p.returncode == 1, out[-800:]
    assert "the plain answer CHANGED" in out, out[-800:]
    # word-level fallback must see the changed answer as well (M3b): run with
    # --reasoning-parser mimo (text lives in `reasoning`, `content` empty) and
    # no logprobs -> ONLY the reasoning+text fallback can see the change.
    # r34.2: without logprobs a changed answer cannot be told from an engine
    # fork (hardware forks at token 7-23 with no disk), so it is INCONCLUSIVE
    # (rc 5) -- NEVER PASS, and never 'nothing to compare' (that would mean
    # the fallback ignored `reasoning`).
    srv2, port2 = h._start_api(tmp_path)
    h._Stub.turn_changed = True
    h._Stub.llprobs = False
    h._Stub.reasoning_mode = True
    try:
        p2, _ = h._run_pr(tmp_path, port2, rounds=1, abort_ms=100)
    finally:
        srv2.shutdown()
    out2 = p2.stdout + p2.stderr
    assert p2.returncode == 5, out2[-800:]
    assert "C result: INCONCLUSIVE" in out2, out2[-800:]
    assert "no logprobs and the answers differ" in out2, (
        "the word fallback must SEE the changed answer:\n" + out2[-800:])
    assert "nothing to compare" not in out2, out2[-800:]


# ============================================================
# R4: D's disk evidence is measured PER T2 (never from C)
# ============================================================
def test_r4_d_reads_from_c_do_not_count(tmp_path):
    """> R4: no read events for phase d2 -> every T2 proves nothing from disk
    -> D INCONCLUSIVE, not PASS."""
    h = _h()
    srv, port = h._start_api(tmp_path)
    h._Stub.no_read_phases = "d2"
    try:
        p, _ = h._run_pr(tmp_path, port, rounds=1, abort_ms=100,
                         extra_env={"PR_CHECKS_READ_WAIT": "1"})
    finally:
        srv.shutdown()
    out = p.stdout + p.stderr
    assert p.returncode == 5, out[-800:]
    assert "zero L2 prefetch-load events for its T2" in out, out[-800:]


# ============================================================
# R5: reasoning + content is the compared text; empty -> INCONCLUSIVE
# ============================================================
def test_r5_reasoning_word_fallback(tmp_path):
    """> R5: reasoning_mode (content empty), logprobs False -> the word-level
    fallback MUST compare the reasoning text. (a) no drift -> D PASS with
    'same words' (a fallback that ignored `reasoning` would see nothing);
    (b) drift at word 3 of T2 -> the change is SEEN: without logprobs it
    cannot be sized, so D is INCONCLUSIVE (rc 5), never PASS (r34.2)."""
    h = _h()
    srv, port = h._start_api(tmp_path)
    h._Stub.reasoning_mode = True
    h._Stub.llprobs = False
    try:
        p, _ = h._run_pr(tmp_path, port, rounds=1, abort_ms=100)
    finally:
        srv.shutdown()
    out = p.stdout + p.stderr
    assert "D result: PASS" in out and "same words as a reference" in out, out[-1200:]
    srv2, port2 = h._start_api(tmp_path)
    h._Stub.reasoning_mode = True
    h._Stub.llprobs = False
    h._Stub.drift = 3
    try:
        p2, _ = h._run_pr(tmp_path, port2, rounds=1, abort_ms=100)
    finally:
        srv2.shutdown()
    out2 = p2.stdout + p2.stderr
    assert p2.returncode == 5, out2[-800:]
    m = re.search(r"^\| prompt-1 \|[^\n]*\| INCONCLUSIVE \|$", out2, re.M)
    assert m, "prompt-1 must show INCONCLUSIVE in the verdict column:\n" + out2[-1200:]
    assert "prompt-1: no logprobs and the answers differ" in out2, out2[-1200:]

def test_r5_empty_answers_inconclusive(tmp_path):
    """> R5b: empty reasoning AND content, no logprobs -> the compare says
    'nothing to compare', never PASS/FAIL on nothing."""
    h = _h()
    srv, port = h._start_api(tmp_path)
    h._Stub.reasoning_mode = True
    h._Stub.empty_answers = True
    h._Stub.llprobs = False
    try:
        p, _ = h._run_pr(tmp_path, port, rounds=1, abort_ms=100,
                         extra_env={"PR_CHECKS_READ_WAIT": "1"})
    finally:
        srv.shutdown()
    out = p.stdout + p.stderr
    assert "nothing to compare" in out, out[-800:]
    assert "identical" not in out, "empty answers must NEVER be 'identical'"


# ============================================================
# R6: the model id comes from /v1/models (no mimo-pro default)
# ============================================================
def test_r6_model_from_v1_models(tmp_path):
    """> R6: served_ids=['my-deploy'] -> every POST carries my-deploy; and a
    wrong SERVED_MODEL_NAME=foo -> exit 1 with 'is not served' (no silent 404)."""
    h = _h()
    srv, port = h._start_api(tmp_path)
    h._Stub.served_ids = ["my-deploy"]
    try:
        p, stub = h._run_pr(tmp_path, port, rounds=1, abort_ms=100)
    finally:
        srv.shutdown()
    jr = _journal(stub)
    assert jr, (p.stdout + p.stderr)[-600:]
    assert all(r["model"] == "my-deploy" for r in jr), (
        "every POST must use the served model id: %s" % [r["model"] for r in jr[:5]])
    # negative: an exported SERVED_MODEL_NAME outside the list -> exit 1 + reason
    srv2, port2 = h._start_api(tmp_path)
    h._Stub.served_ids = ["my-deploy"]
    try:
        p2, _ = h._run_pr(tmp_path, port2, rounds=1, abort_ms=100,
                          extra_env={"SERVED_MODEL_NAME": "foo"})
    finally:
        srv2.shutdown()
    out2 = p2.stdout + p2.stderr
    assert p2.returncode == 1, out2[-600:]
    assert "is not served" in out2, out2[-600:]
    assert "my-deploy" in out2, "the error must list the served ids: " + out2[-600:]


# ============================================================
# R7: the FIRST sizing attempt already meets the target (labels checked)
# ============================================================
def test_r7_first_attempt_is_sized(tmp_path):
    """> R7: char-based sizing with the float (milli) rate at 2.7 and 3.5
    chars/token, chunk 256 (target 1024): NO 'undersized' lines and every
    D prompt's prompt_tokens >= 1024."""
    for div in (2.7, 3.5):
        h = _h()
        srv, port = h._start_api(tmp_path)
        h._Stub.len_token_divisor = div
        h._Stub.delay_first_byte = 1.0
        try:
            p, _ = h._run_pr(tmp_path, port, rounds=1, abort_ms=100,
                             extra_env={"LMCACHE_CHUNK_SIZE": "256"})
        finally:
            srv.shutdown()
        out = p.stdout + p.stderr
        assert "rebuilding once" not in out and "is undersized after a rebuild" not in out, (
            f"first sizing must already match the target at {div} "
            f"chars/token (no rebuild message):\n" + out[-800:])
        pts = [int(x) for x in re.findall(r"\| prompt-\d+ \| (\d+) \|", out)]
        assert pts, "the D verdict table must list prompt tokens:\n" + out[-800:]
        assert all(x >= 1024 for x in pts), (
            f"every D prompt must be >= 1024 tokens, got {pts}")


# ============================================================
# R8: the warm-up gate counts STORED CHUNKS, not events/probe
# ============================================================
def test_r8_gate_counts_chunks(tmp_path):
    """> R8: a sub-chunk probe stores NOTHING (0 keys) -- the gate must pass on
    the summed floor((pt-1)/chunk) of the final prompts. With chunk 256 and
    prompts >= 1024 tokens the gate is easily met."""
    h = _h()
    srv, port = h._start_api(tmp_path)
    h._Stub.len_token_divisor = 2.7
    h._Stub.delay_first_byte = 1.0
    try:
        p, _ = h._run_pr(tmp_path, port, rounds=1, abort_ms=100,
                         extra_env={"LMCACHE_CHUNK_SIZE": "256"})
    finally:
        srv.shutdown()
    out = p.stdout + p.stderr
    m = re.search(r"L2 chunks stored after warm-up: (\d+) \(minimum (\d+)\)", out)
    assert m, "the chunk-gate progress line must be printed:\n" + out[-800:]
    assert int(m.group(2)) > 0, "the minimum must be > 0 (sub-chunk probe aside)"
    assert "warmup is INCOMPLETE" not in out, out[-800:]


def test_r8_gate_shortfall_is_inconclusive(tmp_path):
    """> R8b: stores_limit cuts the stores early -> the chunk gate CANNOT be met
    -> INCONCLUSIVE with 'expected chunks', never PASS."""
    h = _h()
    srv, port = h._start_api(tmp_path)
    h._Stub.len_token_divisor = 2.7
    h._Stub.delay_first_byte = 1.0
    h._Stub.stores_limit = 1
    try:
        p, _ = h._run_pr(tmp_path, port, rounds=1, abort_ms=100,
                         extra_env={"LMCACHE_CHUNK_SIZE": "256",
                                    "PR_CHECKS_READ_WAIT": "1"})
    finally:
        srv.shutdown()
    out = p.stdout + p.stderr
    assert p.returncode == 5, out[-800:]
    assert "expected chunks were stored" in out, out[-800:]


def test_r8_subchunk_probe_does_not_block_gate(tmp_path):
    """> R8 killer (reviewer fix): a SUB-chunk probe stores NOTHING (0 keys)
    + T1 repeats that store NOTHING (real LMCache never re-stores a cached
    prefix). Old event counting (C_ROUNDS+4 lines INCLUDING the probe) sees
    4 lines < 5 -> INCONCLUSIVE; the r34 chunk sum (16 keys >= 16) passes.
    This is the real semantic difference M8 must die on."""
    h = _h()
    srv, port = h._start_api(tmp_path)
    h._Stub.len_token_divisor = 8.0      # probe 2000 chars -> 250 tokens < 256 chunk
    h._Stub.no_store_phases = "d1"       # T1 is a cache hit: no new store line
    h._Stub.delay_first_byte = 1.0
    try:
        p, _ = h._run_pr(tmp_path, port, rounds=1, abort_ms=100,
                         extra_env={"LMCACHE_CHUNK_SIZE": "256",
                                    "PR_CHECKS_READ_WAIT": "1"})
    finally:
        srv.shutdown()
    out = p.stdout + p.stderr
    m = re.search(r"calibration: (\d+) prompt_tokens", out)
    assert m and int(m.group(1)) < 256, (
        "probe must be sub-chunk for this scenario to be meaningful:\n" + out[-600:])
    assert "warmup is INCOMPLETE" not in out, (
        "the r34 chunk-summing gate must PASS here (the probe and the T1\n"
        "repeat are not required to store anything new):\n" + out[-800:])
    assert "C result:" in out, out[-800:]


# ============================================================
# R9: D token target = max(2 x sliding_window, 4 x chunk), config via
#     _kvp_resolve_model_dir (find in live/'configs' never saw the HF config)
# ============================================================
def _mk_model(tmp_path: Path, name: str, cfg: dict) -> Path:
    md = tmp_path / name
    md.mkdir(exist_ok=True)
    (md / "config.json").write_text(json.dumps(cfg))
    return md


def test_r9_sliding_window_target(tmp_path):
    """> R9a: MODEL_DIR with config.json {"sliding_window": 1024}, chunk 32 ->
    D token target 2048 ('2 x sliding_window (1024')."""
    h = _h()
    md = _mk_model(tmp_path, "model-a", {"sliding_window": 1024})
    srv, port = h._start_api(tmp_path)
    try:
        p, _ = h._run_pr(tmp_path, port, rounds=1, abort_ms=100,
                         extra_env={"LMCACHE_CHUNK_SIZE": "32",
                                    "PR_CHECKS_READ_WAIT": "1",
                                    "MODEL_DIR": str(md)})
    finally:
        srv.shutdown()
    out = p.stdout + p.stderr
    assert "D token target: 2048 tokens (2 x sliding_window (1024" in out, out[-800:]


def test_r9_sliding_window_small_falls_back_to_chunk(tmp_path):
    """> R9b: sliding_window 8 x2 = 16 < 4 x chunk (32) -> target 128
    ('4 x lmc_chunk (32'), the smaller window noted."""
    h = _h()
    md = _mk_model(tmp_path, "model-b", {"sliding_window": 8})
    srv, port = h._start_api(tmp_path)
    try:
        p, _ = h._run_pr(tmp_path, port, rounds=1, abort_ms=100,
                         extra_env={"LMCACHE_CHUNK_SIZE": "32",
                                    "PR_CHECKS_READ_WAIT": "1",
                                    "MODEL_DIR": str(md)})
    finally:
        srv.shutdown()
    out = p.stdout + p.stderr
    assert "D token target: 128 tokens (4 x lmc_chunk (32" in out, out[-800:]


# ============================================================
# R10: an abort that never SENT the request is not an early abort
# ============================================================
def test_r10_unsent_abort_not_early(tmp_path):
    """> R10: a stalled connect (saturated local accept queue, r32.2's black
    box): sent=0, before_first_byte=0, late=0, close at the deadline."""
    import select, socket, sys
    sys.path.insert(0, str(Path(__file__).parent))
    r322 = __import__("test_r322_regression")
    h = _h()
    srv_listen = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv_listen.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv_listen.bind(("127.0.0.1", 0))
    srv_listen.listen(1)
    host, port = srv_listen.getsockname()
    held = r322._fill_accept_queue(srv_listen)
    probe = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    probe.setblocking(False)
    try:
        probe.connect((host, port))
    except BlockingIOError:
        pass
    _, w, _ = select.select([], [probe], [], 0.2)
    probe.close()
    if w and not held:
        srv_listen.close()
        import pytest
        pytest.skip("cannot saturate the accept queue on this kernel")
    try:
        d = r322._abort_once(tmp_path, host, port, 300)
    finally:
        for s in held:
            try:
                s.close()
            except Exception:
                pass
        srv_listen.close()
    assert d.get("sent") == "0", d
    assert d.get("before_first_byte") == "0", (
        "an unsent request must NOT count as an early abort: " + str(d))
    assert d.get("late") == "0", d


# ============================================================
# R11: a post-C scenario request failure does NOT abort the run
# ============================================================
def test_r11_c_after_failure_still_reports(tmp_path):
    """> R11: a 500 on the cafter phase -> rc 1 (C=FAIL), the report IS written,
    the Scenario D section exists, the cause is in the C notes."""
    h = _h()
    srv, port = h._start_api(tmp_path)
    h._Stub.delay_first_byte = 1.0
    h._Stub.fail_phase = "cafter"; h._Stub.fail_code = 500
    h._Stub.fail_marker = "cafter-down"
    try:
        p, stub = h._run_pr(tmp_path, port, rounds=1, abort_ms=100)
    finally:
        srv.shutdown()
    out = p.stdout + p.stderr
    assert p.returncode == 1, out[-800:]
    assert "Scenario D" in out, (
        "scenario D must still run after a failed c-after:\n" + out[-800:])
    assert "HTTP 500" in out and "cafter-down" in out, out[-800:]
    reps = sorted((tmp_path / "live").glob("pr-checks-report-*.md"))
    assert reps, "the report must be written even after a scenario-internal failure"
    body = reps[-1].read_text()
    assert "Scenario D" in body, body[-800:]


# ============================================================
# R12: the report says exactly WHAT was measured
# ============================================================
def test_r12_report_fields(tmp_path):
    """> R12: a healthy run's report/console carries the new evidence lines:
    served model, calibration, L2 chunks stored, aborts never sent,
    before/after (prefix 1)."""
    h = _h()
    srv, port = h._start_api(tmp_path)
    h._Stub.delay_first_byte = 1.0
    h._Stub.len_token_divisor = 2.7
    try:
        p, _ = h._run_pr(tmp_path, port, rounds=1, abort_ms=100,
                         extra_env={"LMCACHE_CHUNK_SIZE": "256"})
    finally:
        srv.shutdown()
    out = p.stdout + p.stderr
    for field in ("served model:", "calibration:", "L2 chunks stored",
                  "aborts never sent", "before/after (prefix 1)"):
        assert field in out, f"the report must show '{field}':\n" + out[-1200:]
    # the API key must never leak: not in stdout/err, not in reports,
    # not in .err files, not in argv logs
    reps = sorted((tmp_path / "live").glob("pr-checks-report-*.md"))
    assert reps, out[-1200:]
    blobs = out + reps[-1].read_text()
    for ef in (tmp_path / "live").glob("pr-checks-*/**/*.err"):
        blobs += ef.read_text()
    pyargv = _Stub_root_arg(tmp_path)
    assert pyargv is None or "stub-key" not in pyargv, (
        "the API key must never appear in argv:\n" + (pyargv or "")[-400:])
    assert "stub-key" not in blobs, (
        "the API key must never appear in the output/report/.err:\n" + blobs[-800:])


def _Stub_root_arg(tmp_path: Path):
    """Return pyargv.log contents if the harness logged argv, else None."""
    import glob
    hits = glob.glob(str(tmp_path / "**/pyargv.log"), recursive=True)
    return Path(hits[0]).read_text() if hits else None
