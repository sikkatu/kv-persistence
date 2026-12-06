# SPDX-License-Identifier: Apache-2.0
"""r34.1: regression tests from the first hardware run of r34 (ff1875f,
2026-12-06).

1. restart-lib.sh died under `set -u` with "KVP_ROOT: unbound variable" between
   the cache restart and the engine start (KVP_ROOT is defined nowhere; the
   harness always set KVP_LIVE_DIR, so no test ever reached that line).
2. The warm-up INCONCLUSIVE named no cause: the scanner block went to
   /dev/null, and the real cause (L1 allocation failure for the serde temp
   buffer) is logged one line BEFORE the line the scanner starts at.
3. An L1 (RAM) allocation failure is infrastructure: C/D become INCONCLUSIVE,
   not FAIL (never PASS while persistence writes fail).
4. A pre-round-28 cache.env.local still carrying KVP_EVICT_TRIGGER_WATERMARK=0.9
   silently beat LMCACHE_EVICTION_TRIGGER_WATERMARK=0.75 from
   lmcache-server.env.local -- the conflict must be printed.
5. configs/generic/cache.env.ru / .zh had 7 (zh: 8) KVP_* aliases ACTIVE that
   the English reference keeps commented; the locale test ignored the '#'.
"""
from __future__ import annotations

import os
import re
import shutil
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]

# verbatim shape of the hardware log (lmcache-server.log, 2026-12-06 11:12:23)
ALLOC_LINES = [
    "[2026-12-06 11:12:23,056] LMCache WARNING: Failed to batched allocate 6 memory blocks "
    "of size 9834496 because no enough memory is available (short by 5 blocks) "
    "(memory_management.py:1781:lmcache.v1.memory_management)",
    "[2026-12-06 11:12:23,056] LMCache WARNING: Serde wrapper: temp alloc failed for store "
    "task 10912 (serde_wrapper.py:193:lmcache.v1.distributed.l2_adapters.serde_wrapper)",
    "[2026-12-06 11:12:23,059] LMCache WARNING: Store task 10912 to adapter 0 failed for keys: "
    "[ObjectKey(identity=ObjectKeyIdentity(chunk_hash=b'\\xa7wp', kv_rank=0))]",
    "[2026-12-06 11:12:23,062] LMCache DEBUG: L2 store completed: adapter 0, 0 succeeded, "
    "6 failed (l2.py:37:lmcache.v1.mp_observability.subscribers.logging.l2)",
]
OTHER_FAIL_LINES = ALLOC_LINES[2:]      # a store failure WITHOUT an alloc cause


def _h():
    import sys
    sys.path.insert(0, str(Path(__file__).parent))
    return __import__("test_r32_pr_report")


# ============================================================
# 1. restart-lib.sh under set -u: no KVP_ROOT, no bare KVP_SKIP_IPC_TEST
# ============================================================
def _restart_env(tmp_path: Path) -> dict:
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir(exist_ok=True)
    (bin_dir / "docker").write_text(
        '#!/usr/bin/env bash\n'
        'case "$*" in *Config.User*) echo "1000:1000" ;; *) echo "false" ;; esac\n')
    (bin_dir / "id").write_text(
        '#!/usr/bin/env bash\ncase "$1" in -u) echo 1000;; -g) echo 1000;; *) echo t;; esac\n')
    for f in ("docker", "id"):
        (bin_dir / f).chmod(0o755)
    env = {k: v for k, v in os.environ.items()
           if k not in ("KVP_LIVE_DIR", "KVP_ROOT", "IMAGE", "KVP_SKIP_IPC_TEST",
                        "KVP_SCRIPTS_DIR")}
    env["PATH"] = f"{bin_dir}:{os.environ.get('PATH', '')}"
    env["KVP_CACHE_ROOT"] = str(tmp_path / "l2")
    return env


def _run_ipc(tmp_path: Path, with_ipc_test: bool):
    repo = tmp_path / "repo"
    sd = repo / "scripts"
    sd.mkdir(parents=True, exist_ok=True)
    (repo / "live").mkdir(exist_ok=True)
    (repo / "live" / "image").write_text("sha256:abc123\n")
    if with_ipc_test:
        (sd / "ipc-test.sh").write_text(
            '#!/usr/bin/env bash\necho "IMAGE=$IMAGE" > "$IPC_LOG"\nexit 0\n')
        (sd / "ipc-test.sh").chmod(0o755)
    env = _restart_env(tmp_path)
    env["IPC_LOG"] = str(tmp_path / "ipc.log")
    script = (
        'set -euo pipefail\n'
        f'. "{ROOT}/scripts/env.sh"\n'
        f'. "{ROOT}/scripts/restart-lib.sh"\n'
        'rc=0\n'
        f'kvp_restart_ipc "{sd}" mock-eng || rc=$?\n'
        'echo "RC=$rc"\n')
    return subprocess.run(["bash", "-c", script], env=env, capture_output=True,
                          text=True, timeout=60)


def test_r341_restart_ipc_without_kvp_root(tmp_path):
    """> 1: KVP_LIVE_DIR, KVP_ROOT and IMAGE unset, set -u: kvp_restart_ipc
    resolves IMAGE from <scripts>/../live/image and returns 0 -- no
    'unbound variable' (the hardware death of 2026-12-06)."""
    p = _run_ipc(tmp_path, with_ipc_test=True)
    out = p.stdout + p.stderr
    assert "unbound variable" not in out, out
    assert "RC=0" in out, out
    assert (tmp_path / "ipc.log").read_text().strip() == "IMAGE=sha256:abc123", out


def test_r341_ipc_skip_note_under_set_u(tmp_path):
    """> 1b: ipc-test.sh missing and KVP_SKIP_IPC_TEST unset -> the skip note
    must not die on a bare $KVP_SKIP_IPC_TEST."""
    p = _run_ipc(tmp_path, with_ipc_test=False)
    out = p.stdout + p.stderr
    assert "unbound variable" not in out, out
    assert "RC=0" in out, out
    assert "IPC pre-flight skipped (KVP_SKIP_IPC_TEST=0" in out, out


def test_r341_pr_checks_exports_live_dir_before_restart():
    """> 1c: test-pr-checks.sh exports ONE live dir before kvp_full_restart, so
    restart-lib.sh and start-cache.sh never compute their own."""
    s = (ROOT / "scripts" / "test-pr-checks.sh").read_text()
    i_exp = s.find('export KVP_LIVE_DIR="$LIVE_DIR"')
    i_rst = s.find('kvp_full_restart "')
    assert i_exp != -1, "export KVP_LIVE_DIR=\"$LIVE_DIR\" is missing"
    assert i_rst != -1 and i_exp < i_rst, "the export must come BEFORE kvp_full_restart"


# ============================================================
# 2. warm-up failure evidence: the CAUSE is shown, the block is kept
# ============================================================
def _run(tmp_path, inject, **kw):
    h = _h()
    srv, port = h._start_api(tmp_path)
    h._Stub.inject_log = inject
    try:
        p, stub = h._run_pr(tmp_path, port, rounds=1, abort_ms=100,
                            extra_env={"PR_CHECKS_READ_WAIT": "1"}, **kw)
    finally:
        srv.shutdown()
    return p, p.stdout + p.stderr


def test_r341_warmup_alloc_failure_names_the_cause(tmp_path):
    """> 2: the hardware chain (Failed to batched allocate -> temp alloc failed
    -> Store task failed) during the warm-up -> rc 5, the message says L1
    allocation, quotes the cause line, and the summary file is kept."""
    p, out = _run(tmp_path, {"warmup": ALLOC_LINES})
    assert p.returncode == 5, out[-1200:]
    assert "L1 (RAM) allocation failures" in out, out[-1200:]
    assert "NOT the PRs" in out, out[-1200:]
    assert "Failed to batched allocate" in out or "temp alloc failed" in out, (
        "the CAUSE line must be quoted, not only the key list:\n" + out[-1200:])
    sums = list((tmp_path / "live").glob("pr-checks-*/l2-failures-*.summary.txt"))
    assert sums, "the evidence summary must be kept in OUTDIR:\n" + out[-800:]
    body = sums[-1].read_text()
    assert "failed L2 store/serde tasks: 1; L1 allocation failures: 2" in body, body
    assert "kvp_scan_l2_failures block:" in body and "Store task 10912" in body, body


def test_r341_warmup_other_failure_stays_generic(tmp_path):
    """> 2b: a store failure WITHOUT an allocation cause keeps the generic
    'disk path is broken' INCONCLUSIVE (with evidence), never the L1 text."""
    p, out = _run(tmp_path, {"warmup": OTHER_FAIL_LINES})
    assert p.returncode == 5, out[-1200:]
    assert "the disk path is broken" in out, out[-1200:]
    assert "L1 (RAM) allocation failures" not in out, out[-1200:]
    assert "evidence:" in out, out[-1200:]


# ============================================================
# 3. C/D: an L1 allocation failure is INCONCLUSIVE, not FAIL
# ============================================================
def test_r341_c_alloc_failure_is_inconclusive(tmp_path):
    """> 3: the alloc chain lands on the first post-restart request (inside
    the C window) -> C INCONCLUSIVE with 'not attributed to #4136', rc 5."""
    p, out = _run(tmp_path, {"@post_restart": ALLOC_LINES})
    assert "C result: INCONCLUSIVE" in out, out[-1500:]
    assert "not attributed to #4136" in out, out[-1500:]
    assert p.returncode == 5, out[-800:]


def test_r341_d_alloc_failure_is_inconclusive(tmp_path):
    """> 3b: the alloc chain inside the D window -> D INCONCLUSIVE, rc 5."""
    p, out = _run(tmp_path, {"d2": ALLOC_LINES})
    assert "D result: INCONCLUSIVE" in out, out[-1500:]
    assert "not attributed to #5972" in out, out[-1500:]
    assert p.returncode == 5, out[-800:]


def test_r341_d_other_failure_stays_fail(tmp_path):
    """> 3c: a non-allocation store failure in D is still FAIL (rc 1)."""
    p, out = _run(tmp_path, {"d2": OTHER_FAIL_LINES})
    assert "D result: FAIL" in out, out[-1500:]
    assert p.returncode == 1, out[-800:]


# ============================================================
# 4. KVP_* alias vs a .local LMCACHE_* edit: the conflict is printed
# ============================================================
def _load_env(tmp_path: Path, cache_local: str | None, lm_local: str | None):
    root = tmp_path / "kvroot"
    if root.exists():
        shutil.rmtree(root)
    shutil.copytree(ROOT / "configs", root / "configs")
    if (ROOT / "implementation").is_dir():
        shutil.copytree(ROOT / "implementation", root / "implementation")
    for name, body in (("cache.env.local", cache_local),
                       ("lmcache-server.env.local", lm_local)):
        f = root / "configs" / "generic" / name
        if f.exists():
            f.unlink()
        if body is not None:
            f.write_text(body)
    env = {k: v for k, v in os.environ.items()
           if not k.startswith(("LMCACHE_", "KVP_"))}
    script = (f'. "{ROOT}/scripts/env.sh"; _kvp_load_env "{root}"; '
              'echo "WM=$LMCACHE_EVICTION_TRIGGER_WATERMARK L1=$LMCACHE_L1_SIZE_GB"')
    p = subprocess.run(["bash", "-c", script], env=env, capture_output=True,
                       text=True, timeout=120)
    return p.stdout + p.stderr


def test_r341_alias_conflict_is_printed(tmp_path):
    """> 4: the hardware layout -- KVP_EVICT_TRIGGER_WATERMARK=0.9 in
    cache.env.local, LMCACHE_EVICTION_TRIGGER_WATERMARK=0.75 in
    lmcache-server.env.local -> CONFIG WARNING naming both values; the
    precedence itself is unchanged (effective 0.9)."""
    out = _load_env(tmp_path, "KVP_EVICT_TRIGGER_WATERMARK=0.9\n",
                    "LMCACHE_EVICTION_TRIGGER_WATERMARK=0.75\n")
    assert "CONFIG WARNING: KVP_EVICT_TRIGGER_WATERMARK=0.9 OVERRIDES " \
           "LMCACHE_EVICTION_TRIGGER_WATERMARK=0.75" in out, out
    assert "WM=0.9" in out, out


def test_r341_alias_over_shipped_default_is_silent(tmp_path):
    """> 4b: a KVP_* alias over a SHIPPED default (no .local LMCACHE_* edit)
    is what the alias is for -- no warning, the alias wins."""
    out = _load_env(tmp_path, "KVP_L1_SIZE_GB=32\n", None)
    assert "OVERRIDES" not in out, out
    assert "L1=32" in out, out


def test_r341_local_lmcache_edit_alone_applies(tmp_path):
    """> 4c: only LMCACHE_EVICTION_TRIGGER_WATERMARK=0.75 in .local -> 0.75,
    no warning."""
    out = _load_env(tmp_path, None, "LMCACHE_EVICTION_TRIGGER_WATERMARK=0.75\n")
    assert "OVERRIDES" not in out, out
    assert "WM=0.75" in out, out


# ============================================================
# 5. locales: the same knobs are ACTIVE / commented in every language
# ============================================================
_ASSIGN = re.compile(r"^(#?)\s*([A-Z][A-Z0-9_]*)=")


def _active_seq(path: Path):
    return [(m.group(2), m.group(1) == "")
            for line in path.read_text().splitlines()
            if (m := _ASSIGN.match(line))]


def test_r341_locales_same_active_knobs():
    """> 5: a knob commented in English must be commented in .ru/.zh too -- a
    copied .ru cache.env.local used to activate 7 KVP_* aliases that silently
    override LMCACHE_* edits (port, L1 size, chunk size, eviction)."""
    cfg = ROOT / "configs"
    for ref in (cfg / "generic" / "cache.env", cfg / "generic" / "lmcache-server.env",
                cfg / "mimo-v2.6-pro" / "identity.env"):
        want = _active_seq(ref)
        for ext in (".ru", ".zh"):
            loc = Path(str(ref) + ext)
            got = _active_seq(loc)
            diff = [(a, b) for a, b in zip(want, got) if a != b]
            assert not diff and len(want) == len(got), (
                f"{loc.name}: active/commented state differs from {ref.name}: {diff}")
