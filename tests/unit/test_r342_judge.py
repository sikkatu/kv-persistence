# SPDX-License-Identifier: Apache-2.0
"""r34.2: the D/C answer comparison is a logprob DISTANCE with a measured noise
floor (scripts/kvp_judge.py), not "first divergent token inside 32 tokens".

Hardware 2026-12-06 (kv ff1875f): D = FAIL on all three prompts, but T0 vs T1
(same engine, prefix cache, NO disk) already forked at token 7/23/10; the
disk-backed T2 was IDENTICAL to T1 for 64 tokens on prompt 3. Every
"divergence" was a near-tie between two equally plausible phrasings. The old
window called that corruption; it also called a corrupted-but-same-argmax
answer "identical".
"""
from __future__ import annotations

import json
import os
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import kvp_judge as J  # noqa: E402


# ---------------------------------------------------------------- helpers
def ans(n=12, chosen=-0.05, alts=(-1.5, -2.5, -3.5, -4.5), tie_at=None, fork=False,
        tokens=None, jitter=0.0):
    """A vLLM-shaped answer: tokens, chosen logprobs, top-5 per position."""
    toks, lps, top = [], [], []
    for j in range(n):
        t = tokens[j] if tokens else f"t{j}"
        if tie_at is not None and j == tie_at:
            hi, lo = (f"a{j}", f"t{j}") if fork else (f"t{j}", f"a{j}")
            t = hi
            row = [[hi, -0.65 + jitter], [lo, -0.75 + jitter], [f"b{j}", -2.5 + jitter]]
            lp = -0.65 + jitter
        elif tie_at is not None and fork and j > tie_at:
            t = f"f{j}"
            row = [[t, chosen + jitter]] + [[f"x{j}{i}", a + jitter] for i, a in enumerate(alts)]
            lp = chosen + jitter
        else:
            row = [[t, chosen + jitter]] + [[f"a{j}" if i == 0 else f"{'bcd'[i-1]}{j}", a + jitter]
                                            for i, a in enumerate(alts)]
            lp = chosen + jitter
        toks.append(t); lps.append(lp); top.append(row)
    return {"tokens": toks, "lps": lps, "top": top, "text": "", "reasoning": " ".join(toks)}


def run(tmp_path, items, **spec):
    paths = {}
    for it in items:
        for name, a in list(it["refs"].items()) + [it["test"]]:
            f = tmp_path / f"{it['tag']}-{name}.json"
            if a is not None:
                f.write_text(json.dumps(a))
            paths[(it["tag"], name)] = str(f)
    sp = {"items": [{"tag": it["tag"], "pt": 100,
                     "refs": {n: paths[(it["tag"], n)] for n in it["refs"]},
                     "test": [it["test"][0], paths[(it["tag"], it["test"][0])]]} for it in items]}
    sp.update(spec)
    return J.judge(sp)


def one(tmp_path, refs, test, **spec):
    return run(tmp_path, [{"tag": "p", "refs": refs, "test": ("T2", test)}], **spec)


# ---------------------------------------------------------------- pair()
def test_identical_is_zero():
    m = J.pair(ans(), ans())
    assert m["k"] is None and m["P"] == 0.0 and m["flip"] is None


def test_near_tie_fork_is_small():
    """The hardware pattern: a fork at token 7 between two near-tied tokens
    (0.1 nats apart each way) -> P = 0.2, NOT a corruption signal."""
    m = J.pair(ans(tie_at=7), ans(tie_at=7, fork=True))
    assert m["k"] == 7 and abs(m["flip"] - 0.2) < 1e-6 and not m["lower_bound"], m


def test_confident_disagreement_is_large_lower_bound():
    """The other run's token is not even in the reference top-5 -> a lower
    bound far above any fork."""
    t = ans(); bad = ans(tokens=[f"t{j}" if j != 3 else "KWON" for j in range(12)])
    bad["top"][3] = [["KWON", -0.05], ["x1", -1.5], ["x2", -2.5], ["x3", -3.5], ["x4", -4.5]]
    m = J.pair(t, bad)
    assert m["k"] == 3 and m["lower_bound"] and m["P"] >= 8.0, m


def test_same_tokens_flattened_distribution_is_caught():
    """Corruption that keeps the argmax: a token compare says 'identical',
    the distance says 4.25 nats."""
    flat = ans(chosen=-4.3, alts=(-4.4, -4.5, -4.6, -4.7))
    m = J.pair(ans(), flat)
    assert m["k"] is None, "same tokens"
    assert m["P"] >= 4.0, m


def test_tail_below_cutoff_is_ignored_head_is_not():
    """Tokens below -6 nats in BOTH runs are quantization noise; a head token
    that falls to -8 in one run IS counted."""
    a = ans(alts=(-1.5, -9.0, -10.0, -11.0)); b = ans(alts=(-1.5, -12.0, -13.0, -14.0))
    assert J.pair(a, b)["P"] == 0.0, "tail-only differences must not count"
    c = ans(); d = ans(alts=(-8.0, -9.0, -10.0, -11.0))     # a_j: -1.5 -> -8.0
    assert J.pair(c, d)["P"] >= 6.0


def test_token_jumping_into_the_top5_is_bounded():
    """A token absent from one run's top-5 has a logprob at most that run's
    5th value there: one that jumps to -1.0 (5th = -4.5) is a >= 3.5 change;
    one that only edges in at -4.6 counts as nothing."""
    x, y = ans(n=4), ans(n=4)
    y["top"][2] = [["t2", -0.05], ["zz", -1.0], ["a2", -1.5], ["b2", -2.5], ["c2", -3.5]]
    m = J.pair(x, y)
    assert abs(m["P"] - 3.5) < 1e-6 and m["lower_bound"], m
    y["top"][2] = [["t2", -0.05], ["a2", -1.5], ["b2", -2.5], ["c2", -3.5], ["zz", -4.6]]
    assert J.pair(x, y)["P"] < 0.2, J.pair(x, y)


def test_ambiguous_token_strings_are_not_matched():
    """Two token ids that decode to the same text (U+FFFD for partial UTF-8
    bytes) can swap rank between runs; matching them by text would invent a
    2-nat drift. Such strings are left out (identical otherwise -> P=0)."""
    x, y = ans(n=4), ans(n=4)
    x["top"][2] = [["t2", -0.05], ["\ufffd", -2.0], ["\ufffd", -4.0]]
    y["top"][2] = [["t2", -0.05], ["\ufffd", -4.0], ["\ufffd", -2.0]]
    assert J.pair(x, y)["P"] == 0.0, J.pair(x, y)
    # a distinct string at the same position is still compared
    y["top"][2].append(["zz", -1.0]); x["top"][2].append(["zz", -3.5])
    assert abs(J.pair(x, y)["P"] - 2.5) < 1e-6, J.pair(x, y)


def test_unequal_length_prefix():
    """One answer is a strict prefix of the other: k = the shorter length
    (never -1), no fork value, and the pair is marked 'ended'."""
    m = J.pair(ans(n=12), ans(n=8))
    assert m["k"] == 8 and m["flip"] is None and m["P"] == 0.0, m
    assert m["ended"] is True and J.fmt(m) == "ends at 8 (len 12/8) P=0.00", J.fmt(m)
    assert J.pair(ans(n=12), ans(n=12))["ended"] is False


def test_early_stop_is_never_pass(tmp_path):
    """T2 stops at 8 tokens where every reference went on to 12: the shared
    part is clean, but the stop decision has no logprob -> WARN, not PASS.
    The same answer next to ONE full-length identical reference -> PASS."""
    r = one(tmp_path, {"T0": ans(n=12), "T1": ans(n=12)}, ans(n=8))
    assert r["verdict"] == "WARN" and "different length" in r["items"][0]["why"], r
    r2 = one(tmp_path, {"T0": ans(n=8), "T1": ans(n=12)}, ans(n=8))
    assert r2["verdict"] == "PASS", r2


def test_no_logprobs_one_unit_for_all(tmp_path):
    """r32.1 R6 kept: T0/T1 carry logprobs but T2 does not -> every answer is
    compared by WORDS of reasoning+text (never tokens of one run against the
    words of another); the reason names the unit."""
    a = ans(n=6)
    a["text"] = "w0 w1 w2"; a["reasoning"] = ""
    t2 = {"tokens": [], "lps": [], "top": [], "text": "w0 w1 w2", "reasoning": ""}
    r = one(tmp_path, {"T0": a, "T1": dict(a)}, t2)
    assert r["verdict"] == "PASS" and "same words" in r["items"][0]["why"], r
    r2 = one(tmp_path, {"T0": a, "T1": dict(a)}, dict(t2, text="w0 w1 X"))
    assert r2["verdict"] == "INCONCLUSIVE" and "cannot be told" in r2["items"][0]["why"], r2
    # reasoning-only answers (content empty, --reasoning-parser mimo): the
    # fallback must read `reasoning`, else everything is 'nothing to compare'
    rz = {"tokens": [], "lps": [], "top": [], "text": "", "reasoning": "think a b"}
    r3 = one(tmp_path, {"T0": rz, "T1": dict(rz)}, dict(rz))
    assert r3["verdict"] == "PASS" and "same words" in r3["items"][0]["why"], r3


# ---------------------------------------------------------------- judge()
def test_hardware_pattern_passes(tmp_path):
    """T1 forks from T0 at 7 (noise), T2 equals T0, T3 equals T0 -> PASS."""
    r = one(tmp_path, {"T0": ans(tie_at=7), "T1": ans(tie_at=7, fork=True),
                       "T3": ans(tie_at=7, jitter=0.02)}, ans(tie_at=7))
    assert r["verdict"] == "PASS", r
    assert abs(r["noise"] - 0.2) < 1e-6


def test_t2_forking_like_the_engine_passes(tmp_path):
    """T2 itself forks at the same near-tie -> still PASS (Q = min over refs)."""
    r = one(tmp_path, {"T0": ans(tie_at=7), "T1": ans(tie_at=7)}, ans(tie_at=7, fork=True))
    assert r["verdict"] == "PASS", r
    assert r["items"][0]["Q"] <= 0.2 + 1e-6


def test_flattened_t2_fails(tmp_path):
    r = one(tmp_path, {"T0": ans(), "T1": ans()}, ans(chosen=-4.3, alts=(-4.4, -4.5, -4.6, -4.7)))
    assert r["verdict"] == "FAIL", r


def test_warn_band(tmp_path):
    r = one(tmp_path, {"T0": ans(), "T1": ans()}, ans(chosen=-2.0, alts=(-2.1, -2.5, -3.5, -4.5)))
    assert r["verdict"] == "WARN", r


def test_limits_scale_with_the_noise_floor(tmp_path):
    """References 1.5 nats apart -> pass limit 3.0 / fail limit 6.0: a 2.5-nat
    T2 is PASS here (it would be WARN against the absolute 1.0)."""
    r = one(tmp_path, {"T0": ans(), "T1": ans(chosen=-1.55, alts=(-1.6, -2.5, -3.5, -4.5))},
            ans(chosen=-2.55, alts=(-2.6, -2.7, -3.5, -4.5)))
    assert abs(r["noise"] - 1.5) < 1e-6 and abs(r["pass_limit"] - 3.0) < 1e-6
    assert abs(r["fail_limit"] - 6.0) < 1e-6
    assert r["verdict"] == "PASS", r


def test_engine_noise_beyond_fail_limit_is_inconclusive(tmp_path):
    r = one(tmp_path, {"T0": ans(), "T1": ans(chosen=-5.0, alts=(-5.1, -5.2, -5.3, -5.4))}, ans())
    assert r["verdict"] == "INCONCLUSIVE", r
    assert "too large" in r["items"][0]["why"]


def test_no_logprobs(tmp_path):
    w = {"tokens": [], "lps": [], "top": [], "text": "a b c", "reasoning": ""}
    r = one(tmp_path, {"T0": w, "T1": w}, dict(w))
    assert r["verdict"] == "PASS" and "no logprobs" in r["items"][0]["why"], r
    r2 = one(tmp_path, {"T0": w, "T1": w}, dict(w, text="a b X"))
    assert r2["verdict"] == "INCONCLUSIVE" and "cannot be told" in r2["items"][0]["why"], r2


def test_empty_answers_are_inconclusive(tmp_path):
    e = {"tokens": [], "lps": [], "top": [], "text": "", "reasoning": ""}
    r = one(tmp_path, {"T0": e, "T1": e}, dict(e))
    assert r["verdict"] == "INCONCLUSIVE" and "nothing to compare" in r["items"][0]["why"]


def test_missing_test_answer_is_inconclusive(tmp_path):
    r = one(tmp_path, {"T0": ans(), "T1": ans()}, None)
    assert r["verdict"] == "INCONCLUSIVE" and "missing" in r["items"][0]["why"]


def test_noise_floor_is_global_over_items(tmp_path):
    """One noisy prompt raises the limits for all (conservative)."""
    items = [{"tag": "p1", "refs": {"T0": ans(), "T1": ans()}, "test": ("T2", ans())},
             {"tag": "p2", "refs": {"T0": ans(), "T1": ans(chosen=-1.05, alts=(-1.1, -2.5, -3.5, -4.5))},
              "test": ("T2", ans())}]
    r = run(tmp_path, items)
    assert abs(r["noise"] - 1.0) < 1e-6 and r["verdict"] == "PASS", r


def test_cli_prints_rows_and_summary(tmp_path):
    for n, a in (("t0", ans(tie_at=7)), ("t1", ans(tie_at=7, fork=True)), ("t2", ans(tie_at=7))):
        (tmp_path / f"{n}.json").write_text(json.dumps(a))
    spec = {"items": [{"tag": "prompt-1", "pt": 1391,
                       "refs": {"T0": str(tmp_path / "t0.json"), "T1": str(tmp_path / "t1.json")},
                       "test": ["T2", str(tmp_path / "t2.json")]}]}
    (tmp_path / "s.json").write_text(json.dumps(spec))
    p = subprocess.run([sys.executable, str(ROOT / "scripts" / "kvp_judge.py"), str(tmp_path / "s.json")],
                       capture_output=True, text=True)
    assert p.returncode == 0, p.stderr
    assert "| prompt-1 | 1391 |" in p.stdout and "T0~T1 k=7 P=0.20" in p.stdout, p.stdout
    assert "JUDGE verdict=PASS" in p.stdout, p.stdout
    assert (tmp_path / "s.json.result.json").exists()


# ---------------------------------------------------------------- script runs
def _h():
    sys.path.insert(0, str(Path(__file__).parent))
    return __import__("test_r32_pr_report")


def _run(tmp_path, **knobs):
    h = _h()
    srv, port = h._start_api(tmp_path)
    for k, v in knobs.items():
        setattr(h._Stub, k, v)
    h._Stub.delay_first_byte = 1.0
    try:
        p, stub = h._run_pr(tmp_path, port, rounds=1, abort_ms=100,
                            extra_env={"PR_CHECKS_READ_WAIT": "1"})
    finally:
        srv.shutdown()
    return p, p.stdout + p.stderr, stub


def test_script_hardware_fork_pattern_is_not_fail(tmp_path):
    """> The 2026-12-06 false FAIL: T1 forks at a near-tie at token 7 (no disk),
    small bf16-like jitter everywhere -> D PASS, rc 0."""
    p, out, _ = _run(tmp_path, tie_at=7, fork_phases="d1", lp_jitter=0.03)
    assert "D result: PASS" in out, out[-2000:]
    assert "T0~T1 k=7" in out, out[-2000:]
    assert p.returncode == 0, out[-800:]


def test_script_flattened_t2_fails(tmp_path):
    """> Same tokens, flattened T2 distribution (the old compare said
    'identical') -> D FAIL, rc 1."""
    p, out, _ = _run(tmp_path, flatten_phase="d2")
    assert "D result: FAIL" in out and "corrupt recovery" in out, out[-2000:]
    assert p.returncode == 1, out[-800:]


def test_script_cold_controls_are_salted(tmp_path):
    """> T3 (D) and the C cold control carry a run-unique cache_salt, one per
    prompt; they are judged as references (T3~T2 column)."""
    p, out, stub = _run(tmp_path)
    jr = [json.loads(x) for x in (stub / "requests.jsonl").read_text().splitlines()]
    salted = {r["phase"]: r["cache_salt"] for r in jr if r.get("cache_salt")}
    assert set(salted) == {"d3", "ccold"}, salted
    assert all(s.startswith("kvpctrl-") for s in salted.values()), salted
    d3 = [r["cache_salt"] for r in jr if r["phase"] == "d3"]
    assert len(d3) == 3 and len(set(d3)) == 3, d3
    assert all(not r.get("cache_salt") for r in jr if r["phase"] in ("d0", "d1", "d2", "cafter")), jr
    assert "T3~T2" in out and "before~cold" in out, out[-2000:]
    # the judge needs the top-5 alternatives at every position (a top-1 list
    # turns every fork into an unmeasurable lower bound)
    lp_req = [r for r in jr if r.get("logprobs") is True]
    assert lp_req and all(r.get("top_logprobs") == 5 for r in lp_req), lp_req[:3]


def test_script_salted_control_that_hits_a_cache_is_excluded(tmp_path):
    p, out, _ = _run(tmp_path, salt_hits_cache=True)
    assert "it hit a cache" in out and "excluded from the references" in out, out[-2000:]
    assert "T3~T2" not in out, out[-2000:]


def test_script_t2_without_cached_tokens_is_inconclusive(tmp_path):
    """> The engine says T2 restored nothing (cached_tokens=0) -> INCONCLUSIVE."""
    p, out, _ = _run(tmp_path, t2_cached_zero=True)
    assert "cached_tokens=0" in out and "D result: INCONCLUSIVE" in out, out[-2000:]
    assert p.returncode == 5


def test_script_prompts_are_not_repetitive_and_carry_a_code(tmp_path):
    """> The body lines all differ and the question asks for an access code
    that sits in the FIRST chunk."""
    _run(tmp_path)
    pf = sorted((tmp_path / "live").glob("pr-checks-*/d-1-prompt.txt"))[-1].read_text()
    assert pf.startswith("RUND1-") and "Access code for D1-" in pf[:120], pf[:200]
    body = [l for l in pf.split(". Line ") if l]
    assert len(body) > 5 and len(set(body)) == len(body), "no line may repeat"
    assert "what is the access code for D1-" in pf[-160:], pf[-200:]


def test_script_judge_thresholds_are_test_mode(tmp_path):
    h = _h()
    srv, port = h._start_api(tmp_path)
    h._Stub.delay_first_byte = 1.0
    try:
        p, _ = h._run_pr(tmp_path, port, rounds=1, abort_ms=100,
                         extra_env={"PR_CHECKS_READ_WAIT": "1", "PR_CHECKS_JUDGE_FAIL_ABS": "9"})
    finally:
        srv.shutdown()
    out = p.stdout + p.stderr
    assert out.lstrip().startswith("TEST MODE:") and "PR_CHECKS_JUDGE_FAIL_ABS" in out[:400], out[:400]
    assert "fail_limit=9.00" in out and "FAIL if Q > max(9" in out, out[-2000:]
