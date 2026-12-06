#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""kvp_judge -- logprob-based answer comparison for test-pr-checks.sh (r34.2).

Why not "first divergent token": a greedy answer is a chain of argmax
decisions. Two runs whose logits differ by bf16 noise (a different prefill
split, a prefix-cache path, an expert-routing flip) FORK at the first near-tie
and share nothing afterwards. On hardware (2026-12-06) the engine forked from
ITSELF at token 7-23 with no disk involved (T0 vs T1), so a positional window
called every prompt "corrupt". The position of a fork says nothing; its SIZE
does.

What is measured for a pair of answers X, Y (each with per-position chosen
token, its logprob and the top-k alternatives):

  drift  = max |lp_X(tok) - lp_Y(tok)| over the tokens present in BOTH top-k
           lists, at every position BEFORE the first fork (the prefixes are
           identical there, so the two distributions are directly comparable).
           A token in one list only is bounded by the other run's k-th
           logprob (its logprob there is at most that): lp - k-th, a LOWER
           bound, so a token that jumped from the tail to the head counts.
           Tokens below LP_CUTOFF (-6 nats, p < 0.25%) in BOTH runs are skipped:
           bf16 logits near 20-30 have a 0.125 step, so the far tail of a top-5
           list is quantization noise that says nothing about the KV.
  flip   = at the first fork, where X chose a and Y chose b:
           (lp_X(a) - lp_X(b)) + (lp_Y(b) - lp_Y(a))
           = how much the logit gap a-b moved between the runs. A token missing
           from the other run's top-k is taken at that run's k-th logprob, so
           the value is then a LOWER BOUND (marked '>=').
  P(X,Y) = max(drift, flip)                                   [nats]

Judging one answer under test against REFERENCES (runs that did not touch the
path under test, e.g. no disk):

  N      = noise floor = the largest P among all reference pairs of all items
  Q      = min over references of P(ref, test)
  PASS   Q <= max(PASS_ABS, 2 N)
  FAIL   Q >  max(FAIL_ABS, 4 N)
  WARN   otherwise (between the limits -- printed for review)
  INCONCLUSIVE when N > FAIL_ABS (the engine disagrees with itself more than
  the fail limit: the check cannot discriminate), when logprobs are missing and
  the answers differ (a fork cannot be told from corruption without them),
  when every answer is empty, or when the answer under test is missing.
  An answer that only STOPS at a different length than its closest references
  (a strict prefix, no fork) is never a PASS: the stop decision has no
  logprob to size it, so a small Q becomes WARN.
  Without logprobs, every answer of an item is compared in ONE unit: tokens
  when all have them, else the words of reasoning + text.

Usage: kvp_judge.py <spec.json>
  spec = {"pass_abs": 1.0, "fail_abs": 4.0,
          "items": [{"tag": "prompt-1", "pt": 1391,
                     "refs": {"T0": "d-1-t0.json", "T1": "d-1-t1.json"},
                     "test": ["T2", "d-1-t2.json"]}, ...]}
Prints one markdown row per item, then ONE summary line:
  JUDGE verdict=<V> noise=<N|none> pass_limit=<x> fail_limit=<y>
and writes <spec>.result.json with every number.
"""
from __future__ import annotations

import itertools
import json
import math
import sys
from pathlib import Path

LP_FLOOR = -50.0      # vLLM reports -inf as a huge negative number; clamp it
LP_CUTOFF = -6.0      # drift ignores tokens below this in BOTH runs (tail noise)


def _f(v) -> float:
    try:
        x = float(v)
    except (TypeError, ValueError):
        return LP_FLOOR
    if math.isnan(x) or x < LP_FLOOR:
        return LP_FLOOR
    return x


def load(path: str | None) -> dict | None:
    if not path:
        return None
    try:
        return json.loads(Path(path).read_text())
    except (OSError, ValueError):
        return None


def has_lp(ans: dict | None) -> bool:
    return bool(ans and ans.get("tokens") and ans.get("lps")
                and len(ans["lps"]) == len(ans["tokens"]))


def words(ans: dict | None, use_tokens: bool = True) -> list[str]:
    """The answer as a list of units: output tokens when asked for and present,
    else the words of reasoning + text (--reasoning-parser mimo puts the
    thinking in `reasoning` and leaves `content` empty for a short answer)."""
    if not ans:
        return []
    if use_tokens and ans.get("tokens"):
        return list(ans["tokens"])
    return ((ans.get("reasoning") or "") + " " + (ans.get("text") or "")).split()


def _dist(ans: dict, j: int) -> tuple[dict[str, float], set[str], float | None]:
    """token -> logprob at position j (the top-k list plus the chosen token),
    and the set of AMBIGUOUS strings: two different token ids can decode to
    the same text (partial UTF-8 bytes all print as U+FFFD), so a string seen
    twice in one top-k list cannot be matched to the other run -- it is left
    out of the drift and counts as missing at a fork (lower bound).
    Third value: the k-th (lowest) logprob of the listed top-k, None without
    a list -- a token absent from the list has a logprob at most this."""
    d: dict[str, float] = {}
    seen: dict[str, int] = {}
    tops = ans.get("top") or []
    if j < len(tops):
        for pair in tops[j] or []:
            if isinstance(pair, (list, tuple)) and len(pair) == 2:
                key = str(pair[0])
                seen[key] = seen.get(key, 0) + 1
                d.setdefault(key, _f(pair[1]))
    kmin = min(d.values()) if d else None
    d[ans["tokens"][j]] = _f(ans["lps"][j])
    return d, {k for k, n in seen.items() if n > 1}, kmin


def pair(x: dict, y: dict, cutoff: float = LP_CUTOFF) -> dict:
    """The P(X,Y) measurement (see the module doc). Both must have logprobs."""
    tx, ty = x["tokens"], y["tokens"]
    n = min(len(tx), len(ty))
    k = next((j for j in range(n) if tx[j] != ty[j]), None)
    ended = k is None and len(tx) != len(ty)
    if ended:
        # One answer is a strict prefix of the other: it STOPPED where the
        # other went on. The stop decision has no logprob in the shorter run,
        # so it cannot be sized: P covers only the shared part, and the pair
        # is marked 'ended' (judge() never PASSes on such a pair alone).
        k = n
    drift, compared, drift_lb = 0.0, 0, False
    for j in range(k if k is not None else n):
        (dx, ax, mx), (dy, ay_, my) = _dist(x, j), _dist(y, j)
        for tok in (dx.keys() & dy.keys()) - ax - ay_:
            if dx[tok] < cutoff and dy[tok] < cutoff:
                continue
            if abs(dx[tok] - dy[tok]) > drift:
                drift, drift_lb = abs(dx[tok] - dy[tok]), False
            compared += 1
        # a token in ONE run's top-k but not in the other's: its logprob there
        # is at most that run's k-th logprob -> a lower bound on the change
        # (tiny for a token at the edge of the list, large for one that jumped
        # from the tail to the head)
        for d1, a1, d2, a2, m2 in ((dx, ax, dy, ay_, my), (dy, ay_, dx, ax, mx)):
            if m2 is None:
                continue
            for tok in d1.keys() - d2.keys() - a1 - a2:
                if d1[tok] >= cutoff and d1[tok] - m2 > drift:
                    drift, drift_lb = d1[tok] - m2, True
    flip, lower_bound = None, False
    if k is not None and k < n:
        (dx, ax, _mx), (dy, ay_, _my) = _dist(x, k), _dist(y, k)
        a, b = tx[k], ty[k]
        bx = None if b in ax else dx.get(b)
        ay = None if a in ay_ else dy.get(a)
        if bx is None:
            bx, lower_bound = min(dx.values()), True
        if ay is None:
            ay, lower_bound = min(dy.values()), True
        flip = max(0.0, dx[a] - bx) + max(0.0, dy[b] - ay)
    p = max(drift, flip if flip is not None else 0.0)
    if drift_lb and drift >= (flip if flip is not None else 0.0):
        lower_bound = True                      # P itself came from a bound
    return {"k": k, "drift": round(drift, 4), "flip": None if flip is None else round(flip, 4),
            "P": round(p, 4), "lower_bound": lower_bound, "ended": ended,
            "compared": compared, "len": [len(tx), len(ty)]}


def fmt(m: dict | None) -> str:
    if m is None:
        return "n/a"
    if m["k"] is None:
        where = "no fork"
    elif m.get("ended"):
        where = f"ends at {m['k']} (len {m['len'][0]}/{m['len'][1]})"
    else:
        where = f"k={m['k']}"
    rel = ">=" if m["lower_bound"] else "="
    return f"{where} P{rel}{m['P']:.2f}"


def judge(spec: dict) -> dict:
    pass_abs = float(spec.get("pass_abs", 1.0))
    fail_abs = float(spec.get("fail_abs", 4.0))
    cutoff = float(spec.get("lp_cutoff", LP_CUTOFF))
    items = []
    for it in spec.get("items", []):
        refs = {name: load(p) for name, p in (it.get("refs") or {}).items()}
        refs = {name: a for name, a in refs.items() if a is not None}
        tname, tpath = (it.get("test") or [None, None])
        test = load(tpath)
        items.append({"tag": it.get("tag"), "pt": it.get("pt"), "refs": refs,
                      "tname": tname, "test": test})
    # ---- noise floor: every reference pair of every item (logprobs required)
    noise_pairs = []
    for it in items:
        lp_refs = {n: a for n, a in it["refs"].items() if has_lp(a)}
        it["noise"] = {}
        for (n1, a1), (n2, a2) in itertools.combinations(sorted(lp_refs.items()), 2):
            m = pair(a1, a2, cutoff)
            it["noise"][f"{n1}~{n2}"] = m
            noise_pairs.append(m["P"])
    noise = max(noise_pairs) if noise_pairs else None
    pass_limit = max(pass_abs, 2 * noise) if noise is not None else pass_abs
    fail_limit = max(fail_abs, 4 * noise) if noise is not None else fail_abs
    # ---- every item
    for it in items:
        test, refs = it["test"], it["refs"]
        it["vs"] = {}
        if test is None:
            it["verdict"], it["why"] = "INCONCLUSIVE", "the answer under test is missing"
            continue
        everyone = list(refs.values()) + [test]
        if all(not words(a, False) and not words(a) for a in everyone):
            it["verdict"], it["why"] = "INCONCLUSIVE", "nothing to compare (empty answers, no logprobs)"
            continue
        if not refs:
            it["verdict"], it["why"] = "INCONCLUSIVE", "no reference answer"
            continue
        if not has_lp(test) or not all(has_lp(a) for a in refs.values()):
            # ONE unit for everyone: tokens only when every answer has them,
            # else words of reasoning+text for all (never tokens of one run
            # against words of another).
            use_tok = all(a.get("tokens") for a in everyone)
            unit = "tokens" if use_tok else "words"
            same = any(words(a, use_tok) == words(test, use_tok) for a in refs.values())
            if same:
                it["verdict"], it["why"] = "PASS", f"the same {unit} as a reference (no logprobs -- magnitude not measured)"
            else:
                it["verdict"], it["why"] = ("INCONCLUSIVE", "no logprobs and the answers differ -- a fork "
                                            "cannot be told from corruption without them")
            continue
        for n, a in sorted(refs.items()):
            it["vs"][f"{n}~{it['tname']}"] = pair(a, test, cutoff)
        q = min(m["P"] for m in it["vs"].values())
        it["Q"] = q
        # the closest references only END at a different length: the stop
        # decision is unmeasured, so a small Q must not become a PASS
        only_ended = all(m["ended"] for m in it["vs"].values() if m["P"] == q)
        if noise is not None and noise > fail_abs:
            it["verdict"] = "INCONCLUSIVE"
            it["why"] = (f"the references disagree by {noise:.2f} nats (> fail limit {fail_abs:.2f}) -- "
                         f"engine noise is too large to judge this answer")
        elif q <= pass_limit and only_ended:
            it["verdict"] = "WARN"
            it["why"] = (f"Q={q:.2f} <= pass limit {pass_limit:.2f} over the shared tokens, but the answer "
                         f"stops at a different length than every closest reference (the stop decision "
                         f"has no logprob)")
        elif q <= pass_limit:
            it["verdict"], it["why"] = "PASS", f"Q={q:.2f} <= pass limit {pass_limit:.2f}"
        elif q > fail_limit:
            it["verdict"] = "FAIL"
            it["why"] = (f"Q={q:.2f} > fail limit {fail_limit:.2f}: the next-token distributions differ "
                         f"from EVERY reference far beyond the engine's own noise")
        else:
            it["verdict"] = "WARN"
            it["why"] = f"Q={q:.2f} between pass limit {pass_limit:.2f} and fail limit {fail_limit:.2f}"
    order = {"FAIL": 3, "INCONCLUSIVE": 2, "WARN": 1, "PASS": 0}
    overall = max((it["verdict"] for it in items), key=lambda v: order[v], default="INCONCLUSIVE")
    return {"verdict": overall, "noise": noise, "pass_limit": pass_limit, "fail_limit": fail_limit,
            "pass_abs": pass_abs, "fail_abs": fail_abs, "lp_cutoff": cutoff, "items": [
                {k: v for k, v in it.items() if k not in ("refs", "test")} for it in items]}


def rows(res: dict) -> list[str]:
    out = []
    for it in res["items"]:
        noise = "; ".join(f"{k} {fmt(m)}" for k, m in it.get("noise", {}).items()) or "n/a"
        vs = "; ".join(f"{k} {fmt(m)}" for k, m in it.get("vs", {}).items()) or "n/a"
        q = f"{it['Q']:.2f}" if "Q" in it else "n/a"
        out.append(f"| {it['tag']} | {it['pt']} | {noise} | {vs} | {q} | {it['verdict']} |")
    return out


def main(argv: list[str]) -> int:
    if len(argv) != 2:
        sys.stderr.write("usage: kvp_judge.py <spec.json>\n")
        return 2
    spec_path = Path(argv[1])
    res = judge(json.loads(spec_path.read_text()))
    Path(str(spec_path) + ".result.json").write_text(json.dumps(res, indent=1))
    for line in rows(res):
        print(line)
    n = "none" if res["noise"] is None else f"{res['noise']:.2f}"
    print(f"JUDGE verdict={res['verdict']} noise={n} "
          f"pass_limit={res['pass_limit']:.2f} fail_limit={res['fail_limit']:.2f}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
