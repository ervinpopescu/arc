#!/usr/bin/env python3
"""Unit tests for scripts/minikube/cleanup-nodes.py."""

import contextlib, fcntl, importlib.util, io, json, os, shutil, stat, subprocess, sys, tempfile, time, unittest
from pathlib import Path
from unittest import mock

REPO = os.path.abspath(os.path.join(os.path.dirname(__file__), "../.."))
SDIR = os.path.join(REPO, "scripts/minikube")
SCRIPT = os.path.join(SDIR, "cleanup-nodes.py")
DEFAULTS = os.path.join(REPO, "runners/qtile/defaults.sh")
sys.path.insert(0, SDIR)
_spec = importlib.util.spec_from_file_location("cleanup_nodes", SCRIPT)
cn = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(cn)

MOCK_MK = r"""#!/bin/bash
set -euo pipefail
printf 'minikube-home:%s\n' "${MINIKUBE_HOME:-unset}" >> "$CLOG"
[[ "$1" == ssh ]] || printf 'minikube:%s\n' "$*" >> "$CLOG"
case "$1" in
  status)
    a=$(grep -c '^minikube:status ' "$CLOG")
    if [[ "${SLOW_STATUS:-0}" == 1 ]]; then echo '[{"Name":"prod","Host":"Running"},'; /bin/sleep 4; exit 0; fi
    [[ "$SCENARIO" == status-error || "$a" -le "${FAKE_STATUS_FAILURES:-0}" ]] && { echo '[{"Name":"prod","Host":"Stopped"}]'; exit 7; }
    [[ "$SCENARIO" == status-partial-row ]] && { echo '[{"Name":"prod","Host":"Running"},{"Name":"prod-m02"}]'; exit 0; }
    [[ "$SCENARIO" == status-unknown-node ]] && { echo '[{"Name":"prod","Host":"Running"},{"Name":"prod-m02","Host":"Unknown"}]'; exit 0; }
    [[ "$SCENARIO" == stopped ]] && echo '[{"Name":"prod","Host":"Stopped"}]' || echo '[{"Name":"prod","Host":"Running"},{"Name":"prod-m02","Host":"Running"}]' ;;
  node)
    [[ "${FAKE_NODE_LIST_FAIL:-0}" == 1 ]] && exit 1
    printf 'prod\t192.168.39.2\nprod-m02\t192.168.39.3\n' ;;
  ssh)
    node=""; cmd=""
    while (($#)); do [[ "$1" == -n ]] && { node="$2"; shift 2; } || { [[ "$1" == -- ]] && { shift; cmd="$*"; break; } || shift; }; done
    printf 'ssh:%s:%s\n' "$node" "$cmd" >> "$CLOG"
    [[ "$SCENARIO" == unreachable && "$node" == prod-m02 ]] && exit 1
    (
      [[ "$cmd" == true ]] && exit 0
      if [[ "$cmd" == *"sudo find "* ]]; then
        [[ "$node" != prod-m02 ]] && exit 0
        [[ -n "${FAKE_FIND_FAIL:-}" ]] && { echo 'permission denied' >&2; exit 1; }
        [[ -n "${FAKE_FIND_STDERR:-}" ]] && echo "$FAKE_FIND_STDERR" >&2
        if [[ -n "${FAKE_FIND_OUTPUT:-}" ]]; then
          [[ -n "${FAKE_FIND_TOUCH:-}" ]] && touch "$FAKE_FIND_TOUCH"
          printf '%b' "$FAKE_FIND_OUTPUT"; exit 0
        fi
        if [[ -n "${FAKE_FIND_TOUCH:-}" ]]; then
          out=$(bash -c "$cmd")
          touch "$FAKE_FIND_TOUCH"
          printf '%s\n' "$out"; exit 0
        fi
      fi
      [[ "$cmd" == *"rm -rf"* && -n "${FAKE_RM_DELAY:-}" ]] && sleep "$FAKE_RM_DELAY"
      [[ "$cmd" == *"rm -rf"* && -n "${FAKE_RM_FAIL:-}" ]] && exit 1
      bash -c "$cmd"
    ) | sed 's/$/\r/' ;;
  *) exit 1 ;;
esac
"""

MOCK_K8S = r"""#!/bin/bash
set -euo pipefail
printf 'kubectl:%s\n' "$*" >> "$CLOG"
[[ "$SCENARIO" == api-down ]] && exit 1
case "$*" in
  '--context prod get nodes -o json')
    [[ -n "${FAKE_NODES_FAIL:-}" ]] && exit 1
    [[ -n "${FAKE_NODE_NOT_READY:-}" ]] && cat "$FIX/nodes-nr.json" || cat "$FIX/nodes.json" ;;
  '--context prod get pv -o json')
    n=$(( $(cat "$CLOG.pvn" 2>/dev/null || echo 0) + 1 )); printf '%s' "$n" > "$CLOG.pvn"
    if [[ "$n" -ge 2 && -n "${FAKE_RACE_TOUCH:-}" ]]; then touch "$FAKE_RACE_TOUCH"; fi
    if [[ -n "${FAKE_PV_INVALID:-}" ]]; then printf '%s' "$FAKE_PV_INVALID"
    elif [[ "$n" -ge 2 && -n "${FAKE_PV_AFTER_INVALID:-}" ]]; then printf '%s' "$FAKE_PV_AFTER_INVALID"
    elif [[ "$n" -ge 2 && -n "${FAKE_PV_AFTER_FAIL:-}" ]]; then exit 1
    elif [[ "$n" -ge 2 && -f "$FIX/pv-after.json" ]]; then cat "$FIX/pv-after.json"
    else cat "$FIX/pv.json"; fi ;;
  '--context prod get pvc -A -o json') cat "$FIX/pvc.json" ;;
  '--context prod get pods -A -o json')
    [[ -n "${FAKE_POD_INVALID:-}" ]] && printf '%s' "$FAKE_POD_INVALID" || cat "$FIX/pods.json" ;;
  *) exit 1 ;;
esac
"""


class CleanupNodesTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        t = self.tmp.name
        self.bin, self.rt, self.fix = [os.path.join(t, x) for x in ("bin", "rt", "fix")]
        self.hp, self.dp, self.du_f, self.log = [os.path.join(t, x) for x in ("hp", "disk", "du", "log")]
        for d in (self.bin, self.rt, self.fix):
            os.makedirs(d)
        mocks = {
            "minikube": MOCK_MK, "kubectl": MOCK_K8S, "sudo": "#!/bin/bash\nexec \"$@\"\n",
            "df": "#!/bin/bash\nread -r p u < \"$DU_FILE\"; printf 'FS 1k U A C M\\nfake 1000000 %s 0 %s%% %s\\n' \"$u\" \"$p\" \"${@: -1}\"\n",
            "crictl": "#!/bin/bash\necho \"crictl:$*\" >> \"$CLOG\"; [[ -n \"${PRUNED_USAGE:-}\" ]] && echo \"$PRUNED_USAGE\" > \"$DU_FILE\" || true\n",
        }
        for n, b in mocks.items():
            p = Path(self.bin, n)
            p.write_text(b)
            os.chmod(p, os.stat(p).st_mode | stat.S_IXUSR)
        self._reset()

    def tearDown(self):
        self.tmp.cleanup()

    def _reset(self):
        t = self.tmp.name
        for p in (self.hp, self.dp, os.path.join(t, "outside-runner-z-work"), os.path.join(t, "x-runner-evil-work"), os.path.join(t, "pv-link")):
            if os.path.islink(p): os.unlink(p)
            else: shutil.rmtree(p, ignore_errors=True)
        for p in (os.path.join(self.hp, "qtile-runners"), os.path.join(self.hp, "base-runners"), self.dp, os.path.join(t, "outside-runner-z-work"), os.path.join(t, "x-runner-evil-work")):
            os.makedirs(p)
        old = time.time() - 7 * 3600
        self.d = {}
        for k, rel in (
            ("abc", "qtile-runners/arc-qtile-runner-abc-work"), ("def", "qtile-runners/arc-qtile-runner-def-work"),
            ("ghi", "qtile-runners/arc-qtile-runner-ghi-work"), ("jkl", "qtile-runners/arc-qtile-runner-jkl-work"),
            ("mno", "qtile-runners/arc-qtile-runner-mno-work"), ("fresh", "qtile-runners/arc-qtile-runner-fresh-work"),
            ("tc", "qtile-runners/tool-cache-runnerset"), ("other", "qtile-runners/other-dir"),
            ("ph", "base-runners/hostpath-volume-runner-x-work"),
        ):
            full = os.path.join(self.hp, rel)
            os.makedirs(full); Path(full, "file").write_text("cache\n")
            if k != "fresh": os.utime(full, (old, old))
            self.d[k] = full
        w = lambda n, o: Path(self.fix, n).write_text(json.dumps(o))
        w("nodes.json", {"items": [{"metadata": {"name": n}, "status": {"conditions": [{"type": "Ready", "status": "True"}]}} for n in ("prod", "prod-m02")]})
        w("nodes-nr.json", {"items": [{"metadata": {"name": "prod"}, "status": {"conditions": [{"type": "Ready", "status": "True"}]}}, {"metadata": {"name": "prod-m02"}, "status": {"conditions": [{"type": "Ready", "status": "False"}]}}]})
        w("pv.json", {"items": [
            {"metadata": {"name": "pv-ghi"}, "spec": {"persistentVolumeReclaimPolicy": "Retain", "hostPath": {"path": self.d["ghi"]}, "claimRef": {"namespace": "qtile-runners", "name": "live"}}, "status": {"phase": "Bound"}},
            {"metadata": {"name": "pv-jkl"}, "spec": {"persistentVolumeReclaimPolicy": "Delete", "hostPath": {"path": self.d["jkl"]}, "claimRef": {"namespace": "qtile-runners", "name": "old"}}, "status": {"phase": "Released"}},
        ]})
        w("pvc.json", {"items": [{"metadata": {"namespace": "qtile-runners", "name": "arc-qtile-runner-def-work"}}]})
        w("pods.json", {"items": [
            {"metadata": {"namespace": "qtile-runners", "name": "a"}, "spec": {"volumes": [{"name": "tmp", "emptyDir": {}}, {"name": "work", "persistentVolumeClaim": {"claimName": "arc-qtile-runner-mno-work"}}]}},
            {"metadata": {"namespace": "base-runners", "name": "b"}, "spec": {"volumes": [{"name": "hp", "hostPath": {"path": self.d["ph"]}}]}},
        ]})
        for p in (os.path.join(self.fix, "pv-after.json"), self.log + ".pvn"):
            if os.path.exists(p): os.remove(p)
        Path(self.du_f).write_text("60 1000\n"); Path(self.log).write_text("")

    def _run(self, scenario="healthy", extra_args=(), defaults=DEFAULTS, **kw):
        drop = ("DRY_RUN", "SLOW_STATUS", "FORCE_IMAGE_PRUNE", "MIN_AGE_MINUTES", "IMAGE_PRUNE_THRESHOLD_PERCENT", "DISK_HIGH_WATER_PERCENT", "FAKE_FIND_OUTPUT", "FAKE_FIND_FAIL", "FAKE_FIND_STDERR", "FAKE_FIND_TOUCH", "PRUNED_USAGE", "CLEANUP_BATCH_SIZE", "MAX_CLEANUP_BATCHES", "CLEANUP_TIME_BUDGET_SECONDS", "FAKE_RM_DELAY", "FAKE_RM_FAIL", "STATUS_ATTEMPTS", "STATUS_RETRY_DELAY_SECONDS", "FAKE_STATUS_FAILURES", "FAKE_NODES_FAIL", "FAKE_NODE_NOT_READY", "FAKE_NODE_LIST_FAIL", "FAKE_PV_INVALID", "FAKE_PV_AFTER_FAIL", "FAKE_PV_AFTER_INVALID", "FAKE_POD_INVALID", "FAKE_RACE_TOUCH")
        env = {k: v for k, v in os.environ.items() if k not in drop}
        env.update(PATH=self.bin + os.pathsep + env.get("PATH", ""), XDG_RUNTIME_DIR=self.rt, CLOG=self.log, FIX=self.fix, HOSTPATH_ROOT=self.hp, DISK_PATH=self.dp, DU_FILE=self.du_f, STATUS_RETRY_DELAY_SECONDS="0", SCENARIO=scenario)
        env.update(kw)
        out, err = io.StringIO(), io.StringIO()
        with mock.patch.dict(os.environ, env, clear=True), contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            rc = cn.main([defaults, *extra_args])
        return rc, out.getvalue(), err.getvalue(), Path(self.log).read_text().splitlines()

    def _add_batch(self):
        old, batch = time.time() - 7 * 3600, []
        for n in range(1, 6):
            p = os.path.join(self.hp, "qtile-runners", f"arc-qtile-runner-batch-{n}-work")
            os.makedirs(p); Path(p, "file").write_text("cache\n"); os.utime(p, (old, old))
            batch.append(p)
        return batch, "\\n".join([self.d["abc"], self.d["def"], batch[0], self.d["ghi"], batch[1], self.d["mno"], batch[2], self.d["jkl"], batch[3], self.d["ph"], batch[4]]) + "\\n"

    def test_defaults_comment_exit_false_unset_and_missing(self):
        df = Path(self.tmp.name, "defaults.sh")
        df.write_text("export DEFAULT_MINIKUBE_PROFILE=prod\nexport DRY_RUN=1 # test\n")
        rc, out, _, log = self._run(defaults=str(df))
        self.assertEqual(rc, 0); self.assertIn("DRY_RUN: would remove", out)
        self.assertTrue(os.path.isdir(self.d["abc"])); self.assertFalse(any("rm -rf" in x for x in log))
        for bad in ("exit 0\n", "false\nexport DRY_RUN=0\n"):
            self._reset(); df.write_text(bad)
            rc, _, _, log = self._run(defaults=str(df))
            self.assertEqual(rc, 1, bad); self.assertEqual(log, [], bad); self.assertTrue(os.path.isdir(self.d["abc"]))
        self._reset(); df.write_text("unset DRY_RUN\nexport DEFAULT_MINIKUBE_PROFILE=prod\n")
        rc, _, _, _ = self._run(defaults=str(df), DRY_RUN="1")
        self.assertEqual(rc, 0); self.assertFalse(os.path.exists(self.d["abc"]))
        df.write_text("unset PWD\nexport CR_VAL=$'a\\rb'\n")
        env = {"PATH": os.environ.get("PATH", ""), "PWD": self.tmp.name}
        self.assertTrue(cn.common.source_defaults(str(df), env))
        self.assertNotIn("PWD", env)
        self.assertEqual(env.get("CR_VAL"), "a\rb")
        self._reset()
        rc, _, _, log = self._run(defaults=str(df) + ".missing")
        self.assertEqual(rc, 1); self.assertEqual(log, [])

    def test_removes_only_orphan_crlf_sizes_unreachable_and_unknown_host_skip(self):
        rc, out, err, log = self._run()
        self.assertEqual(rc, 0, err); self.assertFalse(os.path.exists(self.d["abc"]))
        self.assertNotIn("(0 bytes)", out)
        for k in ("def", "ghi", "jkl", "mno", "ph", "fresh", "tc", "other"):
            self.assertTrue(os.path.isdir(self.d[k]), k)
        self.assertIn("WARNING: Released PV pv-jkl has reclaimPolicy Delete", out)
        self.assertEqual(log.count("kubectl:--context prod get pv -o json"), 2)
        self.assertFalse(any("tool-cache-runnerset" in x or "crictl" in x for x in log))
        for scen in ("unreachable", "status-unknown-node"):
            self._reset()
            rc, _, _, log = self._run(scen)
            self.assertEqual(rc, 0, scen); self.assertTrue(os.path.isdir(self.d["abc"]), scen)
            self.assertFalse(any(x.startswith("ssh:prod-m02:sudo") for x in log), scen)

    def test_ordered_batch_trace_cap_failure_and_budget(self):
        b, f = self._add_batch()
        rc, out, _, log = self._run(FAKE_FIND_OUTPUT=f, CLEANUP_BATCH_SIZE="2")
        self.assertEqual(rc, 0); self.assertIn("Batch 3 on prod-m02 removed 2", out)
        # Verify exact ordered call trace: find -> (measure -> get pv -> rm -> df) per batch in order.
        trace = []
        for x in log:
            if x.startswith("ssh:prod-m02:sudo find "): trace.append(("find",))
            elif x.startswith("ssh:prod-m02:") and "sudo du -sk" in x and "rm -rf" not in x: trace.append(("measure", x))
            elif x == "kubectl:--context prod get pv -o json": trace.append(("pv",))
            elif x.startswith("ssh:prod-m02:") and "rm -rf --one-file-system" in x: trace.append(("rm", x))
            elif x.startswith("ssh:prod-m02:df -P"): trace.append(("df",))
        i_find = next(i for i, e in enumerate(trace) if e[0] == "find")
        expected_batches = [(self.d["abc"], b[0]), (b[1], b[2]), (b[3], b[4])]
        pos = i_find + 1
        for p1, p2 in expected_batches:
            self.assertEqual(trace[pos][0], "measure", trace[pos:])
            self.assertIn(p1, trace[pos][1]); self.assertIn(p2, trace[pos][1])
            self.assertEqual(trace[pos + 1][0], "pv")
            self.assertEqual(trace[pos + 2][0], "rm")
            self.assertIn(p1, trace[pos + 2][1]); self.assertIn(p2, trace[pos + 2][1])
            self.assertEqual(trace[pos + 3][0], "df")
            pos += 4
        for k in ("def", "ghi", "jkl", "mno", "ph"):
            self.assertFalse(any(self.d[k] in x for x in log if "sudo du -sk" in x))
        self._reset(); b, f = self._add_batch()
        self.assertIn("Batch cap of 2 reached", self._run(FAKE_FIND_OUTPUT=f, CLEANUP_BATCH_SIZE="2", MAX_CLEANUP_BATCHES="2")[1])
        self._reset(); b, f = self._add_batch(); Path(self.du_f).write_text("80 1000\n")
        rc, _, err, log = self._run(FAKE_FIND_OUTPUT=f, CLEANUP_BATCH_SIZE="2", FAKE_RM_FAIL="1")
        self.assertEqual(rc, 0); self.assertIn("batch 1 on prod-m02 failed", err); self.assertEqual(log.count("crictl:rmi --prune"), 2)
        self._reset(); b, f = self._add_batch()
        rc, out, _, log = self._run(FAKE_FIND_OUTPUT=f, CLEANUP_BATCH_SIZE="2", CLEANUP_TIME_BUDGET_SECONDS="1", FAKE_RM_DELAY="1.1")
        self.assertEqual(rc, 0); self.assertEqual(sum("rm -rf" in x for x in log), 1); self.assertIn("Time budget of 1s reached", out)

    def test_tainted_find_and_escape_skip_delete_and_prune(self):
        for kw in ({"FAKE_FIND_FAIL": "1"}, {"FAKE_FIND_STDERR": "find: I/O error"}, {"FAKE_FIND_STDERR": "   "}):
            self._reset(); Path(self.du_f).write_text("80 1000\n")
            rc, out, _, log = self._run(**kw)
            self.assertEqual(rc, 1, kw); self.assertIn("Could not list runner work dirs on prod-m02", out)
            self.assertTrue(os.path.isdir(self.d["abc"]), kw)
            self.assertFalse(any("ssh:prod-m02:sudo crictl" in x or "rm -rf" in x for x in log), kw)
        self._reset()
        t = self.tmp.name
        bad = f"{self.hp}/../x-runner-evil-work\\n{t}/outside-runner-z-work\\n{self.d['tc']}\\n{self.d['other']}\\n"
        rc, _, err, log = self._run(FAKE_FIND_OUTPUT=bad)
        self.assertEqual(rc, 1); self.assertIn("refusing to touch", err); self.assertFalse(any("rm -rf" in x for x in log))

    def test_status_timeout_bad_specs_refresh_fail_symlink_and_race(self):
        rc, _, _, log = self._run(SLOW_STATUS="1", MINIKUBE_COMMAND_TIMEOUT="0.5s", STATUS_ATTEMPTS="1")
        self.assertEqual(rc, 0); self.assertFalse(any(x.startswith(("ssh:", "kubectl:")) for x in log))
        for kw in (
            {"FAKE_PV_INVALID": " "}, {"FAKE_PV_INVALID": "not-json"}, {"FAKE_PV_INVALID": "{}"},
            {"FAKE_PV_INVALID": '{"items":[{}]}'},
            {"FAKE_PV_INVALID": '{"items":[{"metadata":{"name":"pv1"},"spec":{}}]}'},
            {"FAKE_PV_INVALID": '{"items":[{"metadata":{"name":"pv1"},"spec":{"unknownSource":{"path":"/x"}}}]}'},
            {"FAKE_PV_INVALID": '{"items":[{"metadata":{"name":"pv1"},"spec":{"hostPath":{"path":"/a"},"nfs":{"server":"s","path":"/"}}}]}'},
            {"FAKE_POD_INVALID": '{"items":[{"metadata":{"namespace":"q","name":"p"},"spec":{"volumes":[{"name":"hp","hostPath":{}}]}}]}'},
            {"FAKE_POD_INVALID": '{"items":[{"metadata":{"namespace":"q","name":"p"},"spec":{"volumes":[{"name":"tmp","emptyDir":123}]}}]}'},
            {"FAKE_POD_INVALID": '{"items":[{"metadata":{"namespace":"q","name":"p"},"spec":{"volumes":[{"name":"x","unknownSource":{}}]}}]}'},
            {"FAKE_POD_INVALID": '{"items":[{"metadata":{"namespace":"q","name":"p"},"spec":{"volumes":[{"name":"x","emptyDir":{},"hostPath":{"path":"/a"}}]}}]}'},
        ):
            self._reset()
            rc, _, _, log = self._run(**kw)
            self.assertEqual(rc, 1, kw); self.assertFalse(any(x.startswith("ssh:") for x in log), kw)
        self._reset()
        rc, _, _, log = self._run("status-partial-row")
        self.assertEqual(rc, 1); self.assertFalse(any(x.startswith("ssh:") for x in log))
        # Pre-delete PV refresh failure or malformed records abort node (skip rm AND prune, exit 1).
        for kw in ({"FAKE_PV_AFTER_FAIL": "1"}, {"FAKE_PV_AFTER_INVALID": '{"items":[{}]}'}):
            self._reset(); Path(self.du_f).write_text("80 1000\n")
            rc, _, _, log = self._run(**kw)
            self.assertEqual(rc, 1, kw); self.assertTrue(os.path.isdir(self.d["abc"]), kw)
            self.assertFalse(any("rm -rf" in x or "ssh:prod-m02:sudo crictl" in x for x in log), kw)
        # Symlink PV path resolving to candidate dir or its parent protects candidate; sibling prefix does not.
        for target in (self.d["abc"], os.path.join(self.hp, "qtile-runners")):
            self._reset()
            link = os.path.join(self.tmp.name, "pv-link")
            os.symlink(target, link)
            Path(self.fix, "pv.json").write_text(json.dumps({"items": [{"metadata": {"name": "pv-link"}, "spec": {"hostPath": {"path": link}}, "status": {"phase": "Bound"}}]}))
            rc, _, err, _ = self._run()
            self.assertEqual(rc, 0, (target, err)); self.assertTrue(os.path.isdir(self.d["abc"]), target)
        self._reset()
        Path(self.fix, "pv.json").write_text(json.dumps({"items": [{"metadata": {"name": "pv-parent"}, "spec": {"hostPath": {"path": os.path.join(self.hp, "qtile-runners")}}, "status": {"phase": "Bound"}}]}))
        rc, _, err, _ = self._run()
        self.assertEqual(rc, 0, err); self.assertTrue(os.path.isdir(self.d["abc"]))
        self._reset()
        sib = os.path.join(self.hp, "qtile-runner")
        os.makedirs(sib, exist_ok=True)
        Path(self.fix, "pv.json").write_text(json.dumps({"items": [{"metadata": {"name": "pv-sib"}, "spec": {"hostPath": {"path": sib}}, "status": {"phase": "Bound"}}]}))
        rc, _, err, _ = self._run()
        self.assertEqual(rc, 0, err); self.assertFalse(os.path.exists(self.d["abc"]))
        # Race: directory modified between measure and delete is skipped fail-closed.
        self._reset()
        rc, _, err, _ = self._run(FAKE_RACE_TOUCH=self.d["abc"])
        self.assertEqual(rc, 0, err); self.assertTrue(os.path.isdir(self.d["abc"]))
        # Late PV appearing before delete batch prevents deletion.
        self._reset()
        Path(self.fix, "pv-after.json").write_text(json.dumps({"items": [{"metadata": {"name": "pv-late"}, "spec": {"hostPath": {"path": self.d["abc"]}}, "status": {"phase": "Bound"}}]}))
        self._run()
        self.assertTrue(os.path.isdir(self.d["abc"]))

    def test_status_fallback_inventory_prune_lock_and_config(self):
        self.assertIn("every node is Ready", self._run("status-error")[1])
        self._reset(); Path(self.du_f).write_text("80 1000\n")
        rc, out, _, log = self._run("status-error", FAKE_NODE_LIST_FAIL="1")
        self.assertEqual(rc, 0); self.assertIn("Could not list nodes", out)
        self.assertTrue(os.path.isdir(self.d["abc"]))
        self.assertFalse(any(x.startswith("ssh:") or "rm -rf" in x or "crictl" in x for x in log))
        self._reset()
        self.assertIn("not all Ready", self._run("status-error", FAKE_NODE_NOT_READY="1")[1])
        self._reset(); Path(self.du_f).write_text("75 1000\n")
        self.assertIn("75% -> 55% used (512000 bytes freed).", self._run(PRUNED_USAGE="55 500")[1])
        self._reset(); Path(self.du_f).write_text("95 1000\n")
        self.assertIn("above the 90% high-water mark.", self._run()[1])
        for kw in ({"HOSTPATH_ROOT": "/tmp/has space"}, {"CLEANUP_BATCH_SIZE": "0"}, {"STATUS_ATTEMPTS": "0"}):
            self._reset(); self.assertEqual(self._run(**kw)[0], 1)
        with open(os.path.join(self.rt, "minikube-cleanup-prod.lock"), "a+") as fh:
            fcntl.flock(fh.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            e = {**os.environ, "PATH": self.bin + os.pathsep + os.environ.get("PATH", ""), "XDG_RUNTIME_DIR": self.rt, "CLOG": self.log, "FIX": self.fix, "HOSTPATH_ROOT": self.hp, "DISK_PATH": self.dp, "DU_FILE": self.du_f}
            self.assertEqual(subprocess.run([sys.executable, SCRIPT, DEFAULTS], env=e, capture_output=True).returncode, 0)
            self.assertEqual(subprocess.run([sys.executable, SCRIPT, DEFAULTS, "--list-leaked-volumes"], env=e, capture_output=True).returncode, 1)

    def test_list_leaked_volumes_rules_aliases_symlink_and_tainted_find(self):
        rc, out, err, log = self._run(extra_args=["--list-leaked-volumes"])
        self.assertEqual(rc, 0, err)
        self.assertIn(f"LEAKED\tprod-m02\t{self.d['abc']}\t", out)
        self.assertIn("unreferenced at the time of the snapshot", out)
        self.assertIn(f"UNKNOWN\tprod-m02\t{self.d['fresh']}\t", out); self.assertIn("younger than 1h", out)
        self.assertIn(f"UNKNOWN\tprod-m02\t{self.d['def']}\t", out); self.assertIn("PVC or pod", out)
        self.assertNotIn(self.d["ghi"], out); self.assertNotIn(self.d["jkl"], out)
        self.assertEqual(log.count("kubectl:--context prod get pv -o json"), 2)
        # Tainted find stderr (including whitespace-only) with exit 0 must not emit any LEAKED lines.
        for fse in ("find: I/O error", "   "):
            self._reset()
            rc, out, _, _ = self._run(extra_args=["--list-leaked-volumes"], FAKE_FIND_STDERR=fse)
            self.assertEqual(rc, 0, fse); self.assertIn("find reported errors", out, fse); self.assertNotIn("LEAKED\t", out, fse)
        # Symlink PV path resolving to candidate or its parent protects candidate in leak report too.
        for target in (self.d["abc"], os.path.join(self.hp, "qtile-runners")):
            self._reset()
            link = os.path.join(self.tmp.name, "pv-link")
            os.symlink(target, link)
            Path(self.fix, "pv.json").write_text(json.dumps({"items": [{"metadata": {"name": "pv-link"}, "spec": {"hostPath": {"path": link}}, "status": {"phase": "Bound"}}]}))
            rc, out, _, _ = self._run(extra_args=["--list-leaked-volumes"])
            self.assertEqual(rc, 0, target); self.assertNotIn(f"LEAKED\tprod-m02\t{self.d['abc']}", out, target)
        # stat I/O error on a PV reference during _resolve_node_refs must report UNKNOWN, never false LEAKED.
        self._reset()
        link = os.path.join(self.tmp.name, "pv-link")
        os.symlink(self.d["abc"], link)
        Path(self.fix, "pv.json").write_text(json.dumps({"items": [{"metadata": {"name": "pv-link"}, "spec": {"hostPath": {"path": link}}, "status": {"phase": "Bound"}}]}))
        st_mock = Path(self.bin, "stat")
        st_mock.write_text(f"#!/bin/bash\nfor a in \"$@\"; do [[ \"$a\" == '{link}' ]] && exit 1; done\nexec /usr/bin/stat \"$@\"\n")
        os.chmod(st_mock, 0o755)
        rc, out, _, _ = self._run(extra_args=["--list-leaked-volumes"])
        st_mock.unlink()
        self.assertEqual(rc, 0)
        self.assertIn(f"UNKNOWN\tprod-m02\t{self.d['abc']}\t", out)
        self.assertIn("could not resolve protected paths on node", out)
        self.assertNotIn(f"LEAKED\tprod-m02\t{self.d['abc']}", out)
        # Incomplete _resolve_node_refs output with exit 0 must be treated as unresolved (None).
        with mock.patch.object(cn.common, "ssh", return_value=subprocess.CompletedProcess(["minikube"], 0, "E\t/mnt/vda1/x\t\n", "")):
            self.assertIsNone(cn._resolve_node_refs("prod", "prod-m02", {"/mnt/vda1/x"}, "15s", {}))
        # Bidirectional alias matching (/tmp <-> /mnt/vda1).
        self.assertTrue(cn._protected("/tmp/hostpath-provisioner/q/x", "q/x", {"/mnt/vda1/hostpath-provisioner/q/x"}, set()))
        self.assertTrue(cn._protected("/mnt/vda1/hostpath-provisioner/q/x", "q/x", {"/tmp/hostpath-provisioner/q/x"}, set()))
        # Late PV + stat/du failure + failed post-scan re-read.
        self._reset()
        Path(self.fix, "pv-after.json").write_text(json.dumps({"items": [{"metadata": {"name": "pv-late"}, "spec": {"hostPath": {"path": self.d["abc"]}}, "status": {"phase": "Bound"}}]}))
        self.assertNotIn(f"LEAKED\tprod-m02\t{self.d['abc']}", self._run(extra_args=["--list-leaked-volumes"])[1])
        self._reset()
        self.assertEqual(self._run(extra_args=["--list-leaked-volumes"], FAKE_PV_AFTER_FAIL="1")[0], 1)
        for n, bad in (("stat", self.d["abc"]), ("du", self.d["other"])):
            p = Path(self.bin, n)
            p.write_text(f"#!/bin/bash\nfor a in \"$@\"; do [[ \"$a\" == '{bad}' ]] && exit 1; done\nexec /usr/bin/{n} \"$@\"\n")
            os.chmod(p, 0o755)
        self._reset()
        out = self._run(extra_args=["--list-leaked-volumes"])[1]
        self.assertIn(f"UNKNOWN\tprod-m02\t{self.d['abc']}\tunknown\tunknown\tstat failed", out)
        self.assertIn(f"UNKNOWN\tprod-m02\t{self.d['other']}\t", out)
        self.assertNotIn(f"LEAKED\tprod-m02\t{self.d['abc']}", out)

    def test_bind_alias_parent_protects_child_in_cleanup_and_report(self):
        # Finding 1: PV mounting a bind alias of a candidate's parent dir shares parent dev:ino
        # with a disjoint canonical path; both cleanup and report modes must protect the child.
        bind_parent = os.path.join(self.tmp.name, "bind-parent")
        bind_other = os.path.join(self.tmp.name, "bind-other")
        qtile_parent = os.path.join(self.hp, "qtile-runners")
        base_parent = os.path.join(self.hp, "base-runners")
        st_mock = Path(self.bin, "stat")
        try:
            st_mock.write_text(
                "#!/bin/bash\n"
                f"args=(); for a in \"$@\"; do\n"
                f"  if [[ \"$a\" == '{bind_parent}' ]]; then args+=('{qtile_parent}')\n"
                f"  elif [[ \"$a\" == '{bind_other}' ]]; then args+=('{base_parent}')\n"
                f"  else args+=(\"$a\"); fi\n"
                "done\nexec /usr/bin/stat \"${args[@]}\"\n"
            )
            os.chmod(st_mock, 0o755)
            # Bind alias of parent qtile-runners protects abc in both cleanup and report modes.
            for mode in ("cleanup", "report"):
                self._reset()
                os.makedirs(bind_parent, exist_ok=True)
                Path(self.fix, "pv.json").write_text(json.dumps({"items": [
                    {"metadata": {"name": "pv-bind-parent"}, "spec": {"hostPath": {"path": bind_parent}}, "status": {"phase": "Bound"}},
                ]}))
                if mode == "cleanup":
                    rc, out, err, _ = self._run()
                    self.assertEqual(rc, 0, err)
                    self.assertTrue(os.path.isdir(self.d["abc"]))
                    self.assertNotIn("Removed orphaned", out)
                else:
                    rc, out, err, _ = self._run(extra_args=["--list-leaked-volumes"])
                    self.assertEqual(rc, 0, err)
                    self.assertNotIn(f"LEAKED\tprod-m02\t{self.d['abc']}", out)
            # Negative control: bind alias of unrelated sibling parent (base-runners) does not protect abc.
            for mode in ("cleanup", "report"):
                self._reset()
                os.makedirs(bind_other, exist_ok=True)
                Path(self.fix, "pv.json").write_text(json.dumps({"items": [
                    {"metadata": {"name": "pv-bind-other"}, "spec": {"hostPath": {"path": bind_other}}, "status": {"phase": "Bound"}},
                ]}))
                if mode == "cleanup":
                    rc, _, err, _ = self._run()
                    self.assertEqual(rc, 0, err)
                    self.assertFalse(os.path.exists(self.d["abc"]))
                else:
                    rc, out, err, _ = self._run(extra_args=["--list-leaked-volumes"])
                    self.assertEqual(rc, 0, err)
                    self.assertIn(f"LEAKED\tprod-m02\t{self.d['abc']}\t", out)
        finally:
            if st_mock.exists():
                st_mock.unlink()

    def test_ref_inspection_error_vs_enoent_in_cleanup_and_report(self):
        # Finding 2: non-ENOENT inspection/I/O errors (e.g. exit 2 or EACCES) on a ref must abort
        # cleanup on the node (no rm, no prune, exit 1) and report UNKNOWN (never LEAKED), whereas
        # confirmed ENOENT still allows cleanup and leak reporting.
        err_ref = os.path.join(self.tmp.name, "io-err-ref")
        missing_ref = os.path.join(self.tmp.name, "truly-missing-ref")
        st_mock = Path(self.bin, "stat")
        test_mock = Path(self.bin, "test")
        try:
            for code, msg in ((2, "Input/output error"), (1, "Permission denied")):
                st_mock.write_text(
                    "#!/bin/bash\n"
                    f"for a in \"$@\"; do [[ \"$a\" == '{err_ref}' ]] && {{ echo \"stat: cannot statx '{err_ref}': {msg}\" >&2; exit {code}; }}; done\n"
                    "exec /usr/bin/stat \"$@\"\n"
                )
                test_mock.write_text(
                    "#!/bin/bash\n"
                    f"for a in \"$@\"; do [[ \"$a\" == '{err_ref}' ]] && {{ echo \"test: {msg}\" >&2; exit {code}; }}; done\n"
                    "exec /usr/bin/test \"$@\"\n"
                )
                os.chmod(st_mock, 0o755)
                os.chmod(test_mock, 0o755)
                # Cleanup mode: abort node (skip rm AND prune, exit 1).
                self._reset()
                Path(self.du_f).write_text("80 1000\n")
                Path(self.fix, "pv.json").write_text(json.dumps({"items": [
                    {"metadata": {"name": "pv-io"}, "spec": {"hostPath": {"path": err_ref}}, "status": {"phase": "Bound"}},
                ]}))
                rc, out, err, log = self._run()
                self.assertEqual(rc, 1, (code, msg, err))
                self.assertIn("failed canonical identity check", err, (code, msg))
                self.assertNotIn("Removed orphaned", out, (code, msg))
                self.assertTrue(os.path.isdir(self.d["abc"]), (code, msg))
                self.assertFalse(any("ssh:prod-m02:sudo crictl" in x for x in log), (code, msg))
                # Report mode: report UNKNOWN, never LEAKED.
                self._reset()
                Path(self.fix, "pv.json").write_text(json.dumps({"items": [
                    {"metadata": {"name": "pv-io"}, "spec": {"hostPath": {"path": err_ref}}, "status": {"phase": "Bound"}},
                ]}))
                rc, out, err, _ = self._run(extra_args=["--list-leaked-volumes"])
                self.assertEqual(rc, 0, (code, msg, err))
                self.assertIn(f"UNKNOWN\tprod-m02\t{self.d['abc']}\t", out, (code, msg))
                self.assertIn("could not resolve protected paths on node", out, (code, msg))
                self.assertNotIn(f"LEAKED\tprod-m02\t{self.d['abc']}", out, (code, msg))
            # Symlink loop (ELOOP) is not confirmed ENOENT and must fail closed in both modes.
            for p in (st_mock, test_mock):
                if p.exists():
                    p.unlink()
            la, lb = os.path.join(self.tmp.name, "loop-a"), os.path.join(self.tmp.name, "loop-b")
            for p in (la, lb):
                if os.path.lexists(p):
                    os.unlink(p)
            os.symlink(lb, la)
            os.symlink(la, lb)
            self._reset()
            Path(self.du_f).write_text("80 1000\n")
            Path(self.fix, "pv.json").write_text(json.dumps({"items": [
                {"metadata": {"name": "pv-loop"}, "spec": {"hostPath": {"path": la}}, "status": {"phase": "Bound"}},
            ]}))
            rc, out, err, log = self._run()
            self.assertEqual(rc, 1, err)
            self.assertIn("failed canonical identity check", err)
            self.assertNotIn("Removed orphaned", out)
            self.assertTrue(os.path.isdir(self.d["abc"]))
            self.assertFalse(any("ssh:prod-m02:sudo crictl" in x for x in log))
            self._reset()
            Path(self.fix, "pv.json").write_text(json.dumps({"items": [
                {"metadata": {"name": "pv-loop"}, "spec": {"hostPath": {"path": la}}, "status": {"phase": "Bound"}},
            ]}))
            rc, out, err, _ = self._run(extra_args=["--list-leaked-volumes"])
            self.assertEqual(rc, 0, err)
            self.assertIn(f"UNKNOWN\tprod-m02\t{self.d['abc']}\t", out)
            self.assertNotIn(f"LEAKED\tprod-m02\t{self.d['abc']}", out)
            # Confirmed ENOENT on another node's PV path allows cleanup and report to proceed normally.
            for mode in ("cleanup", "report"):
                self._reset()
                Path(self.fix, "pv.json").write_text(json.dumps({"items": [
                    {"metadata": {"name": "pv-absent"}, "spec": {"hostPath": {"path": missing_ref}}, "status": {"phase": "Bound"}},
                ]}))
                if mode == "cleanup":
                    rc, _, err, _ = self._run()
                    self.assertEqual(rc, 0, err)
                    self.assertFalse(os.path.exists(self.d["abc"]))
                else:
                    rc, out, err, _ = self._run(extra_args=["--list-leaked-volumes"])
                    self.assertEqual(rc, 0, err)
                    self.assertIn(f"LEAKED\tprod-m02\t{self.d['abc']}\t", out)
        finally:
            for p in (st_mock, test_mock):
                if p.exists():
                    p.unlink()

    def test_volume_name_and_required_source_fields_in_cleanup_and_report(self):
        # Finding 3: require pod volume name and validate required fields of recognized sources
        # (e.g. CSI driver must be non-empty string) in both cleanup and report modes.
        bad_cases = (
            {"FAKE_POD_INVALID": '{"items":[{"metadata":{"namespace":"q","name":"p"},"spec":{"volumes":[{"hostPath":{"path":"/a"}}]}}]}'},
            {"FAKE_POD_INVALID": '{"items":[{"metadata":{"namespace":"q","name":"p"},"spec":{"volumes":[{"name":"c","csi":{"driver":123}}]}}]}'},
            {"FAKE_POD_INVALID": '{"items":[{"metadata":{"namespace":"q","name":"p"},"spec":{"volumes":[{"name":"e","ephemeral":{"foo":"bar"}}]}}]}'},
            {"FAKE_PV_INVALID": '{"items":[{"metadata":{"name":"pv1"},"spec":{"csi":{"driver":123,"volumeHandle":"vh"}}}]}'},
            {"FAKE_PV_INVALID": '{"items":[{"metadata":{"name":"pv1"},"spec":{"csi":{"driver":"d"}}}]}'},
            {"FAKE_PV_INVALID": '{"items":[{"metadata":{"name":"pv1"},"spec":{"nfs":{"server":123,"path":"/"}}}]}'},
        )
        for kw in bad_cases:
            for extra in ((), ("--list-leaked-volumes",)):
                self._reset()
                rc, _, _, log = self._run(extra_args=extra, **kw)
                self.assertEqual(rc, 1, (extra, kw))
                self.assertTrue(os.path.isdir(self.d["abc"]), (extra, kw))
                self.assertFalse(any(x.startswith("ssh:") for x in log), (extra, kw))
        # Valid CSI PV, CSI pod volume, and ephemeral pod volume pass validation.
        self._reset()
        Path(self.fix, "pv.json").write_text(json.dumps({"items": [
            {"metadata": {"name": "pv-csi"}, "spec": {"csi": {"driver": "hostpath.csi.k8s.io", "volumeHandle": "vh-1"}}, "status": {"phase": "Bound"}},
        ]}))
        Path(self.fix, "pods.json").write_text(json.dumps({"items": [
            {"metadata": {"namespace": "qtile-runners", "name": "p1"}, "spec": {"volumes": [
                {"name": "c", "csi": {"driver": "secrets-store.csi.k8s.io"}},
                {"name": "e", "ephemeral": {"volumeClaimTemplate": {"spec": {}}}},
            ]}},
        ]}))
        rc, _, err, _ = self._run()
        self.assertEqual(rc, 0, err)
        rc, _, err, _ = self._run(extra_args=["--list-leaked-volumes"])
        self.assertEqual(rc, 0, err)

    def _host_backing(self, path):
        rp = os.path.realpath(path)
        best = (-1, "", "", "")
        for line in Path("/proc/self/mountinfo").read_text().splitlines():
            f = line.split()
            mp = f[4].replace("\\040", " ").replace("\\134", "\\").rstrip("/") or "/"
            rt = f[3].replace("\\040", " ").replace("\\134", "\\").rstrip("/") or "/"
            if mp == "/" or rp == mp or rp.startswith(mp + "/"):
                if len(mp) >= best[0]:
                    best = (len(mp), f[2], rt, mp)
        _, mm, rt, mp = best
        suf = ("" if rp == "/" else rp) if mp == "/" else rp[len(mp):]
        back = (suf or "/") if rt == "/" else rt + suf
        return mm, back

    def test_initial_stat_io_error_not_masked_by_later_enoent(self):
        # Finding 1: an initial stat -L I/O error must stop immediately and never be masked
        # by subsequent stat probes returning ENOENT (for either plain missing or symlink paths).
        err_ref = os.path.join(self.tmp.name, "io-then-enoent")
        st_mock = Path(self.bin, "stat")
        ctr = Path(self.tmp.name, "stat.ctr")
        try:
            for variant in ("plain-enoent-after-io", "symlink-enoent-after-io"):
                if variant == "plain-enoent-after-io":
                    st_mock.write_text(
                        "#!/bin/bash\n"
                        f"for a in \"$@\"; do if [[ \"$a\" == '{err_ref}' ]]; then\n"
                        f"  n=$(( $(cat '{ctr}' 2>/dev/null || echo 0) + 1 )); printf '%s' \"$n\" > '{ctr}'\n"
                        "  if [[ \"$n\" -eq 1 ]]; then\n"
                        f"    echo \"stat: cannot statx '{err_ref}': Input/output error\" >&2; exit 1\n"
                        "  fi\n"
                        f"  echo \"stat: cannot statx '{err_ref}': No such file or directory\" >&2; exit 1\n"
                        "fi; done\n"
                        "exec /usr/bin/stat \"$@\"\n"
                    )
                else:
                    st_mock.write_text(
                        "#!/bin/bash\n"
                        "follow=0; for a in \"$@\"; do [[ \"$a\" == -L ]] && follow=1; done\n"
                        f"for a in \"$@\"; do if [[ \"$a\" == '{err_ref}' ]]; then\n"
                        "  if [[ \"$follow\" -eq 1 ]]; then\n"
                        f"    n=$(( $(cat '{ctr}' 2>/dev/null || echo 0) + 1 )); printf '%s' \"$n\" > '{ctr}'\n"
                        "    if [[ \"$n\" -eq 1 ]]; then\n"
                        f"      echo \"stat: cannot statx '{err_ref}': Input/output error\" >&2; exit 1\n"
                        "    fi\n"
                        f"    echo \"stat: cannot statx '{err_ref}': No such file or directory\" >&2; exit 1\n"
                        "  fi\n"
                        "  printf 'symbolic link\\n'; exit 0\n"
                        "fi; done\n"
                        "exec /usr/bin/stat \"$@\"\n"
                    )
                os.chmod(st_mock, 0o755)
                # Cleanup mode must abort node (no rm, no prune, exit 1).
                self._reset()
                if ctr.exists(): ctr.unlink()
                Path(self.du_f).write_text("80 1000\n")
                Path(self.fix, "pv.json").write_text(json.dumps({"items": [
                    {"metadata": {"name": "pv-io"}, "spec": {"hostPath": {"path": err_ref}}, "status": {"phase": "Bound"}},
                ]}))
                rc, out, err, log = self._run()
                self.assertEqual(rc, 1, (variant, err))
                self.assertIn("failed canonical identity check", err, variant)
                self.assertNotIn("Removed orphaned", out, variant)
                self.assertTrue(os.path.isdir(self.d["abc"]), variant)
                self.assertFalse(any("ssh:prod-m02:sudo crictl" in x for x in log), variant)
                # Report mode must report UNKNOWN, never LEAKED.
                self._reset()
                if ctr.exists(): ctr.unlink()
                Path(self.fix, "pv.json").write_text(json.dumps({"items": [
                    {"metadata": {"name": "pv-io"}, "spec": {"hostPath": {"path": err_ref}}, "status": {"phase": "Bound"}},
                ]}))
                rc, out, err, _ = self._run(extra_args=["--list-leaked-volumes"])
                self.assertEqual(rc, 0, (variant, err))
                self.assertIn(f"UNKNOWN\tprod-m02\t{self.d['abc']}\t", out, variant)
                self.assertIn("could not resolve protected paths on node", out, variant)
                self.assertNotIn(f"LEAKED\tprod-m02\t{self.d['abc']}", out, variant)
        finally:
            for p in (st_mock, ctr):
                if p.exists():
                    p.unlink()

    def test_external_bind_alias_of_subdir_protects_work_dir_and_fails_closed(self):
        # Finding 2: PV referencing an external bind alias of a subdirectory inside a work dir
        # must protect the work dir in both cleanup and report modes; unreadable or malformed
        # mountinfo must fail closed.
        ext_alias = os.path.join(self.tmp.name, "ext-sub-alias")
        ext_nested = os.path.join(ext_alias, "nested")
        ext_other = os.path.join(self.tmp.name, "ext-other-alias")
        cat_mock = Path(self.bin, "cat")
        mi_file = Path(self.tmp.name, "fake-mountinfo")
        real_cat = shutil.which("cat") or "/bin/cat"
        try:
            def _write_cat_mock(mode):
                if mode == "fail":
                    cat_mock.write_text(
                        f"#!/bin/bash\nif [[ \"$*\" == '/proc/self/mountinfo' ]]; then exit 1; fi\nexec {real_cat} \"$@\"\n"
                    )
                else:
                    cat_mock.write_text(
                        f"#!/bin/bash\nif [[ \"$*\" == '/proc/self/mountinfo' ]]; then exec {real_cat} '{mi_file}'; fi\nexec {real_cat} \"$@\"\n"
                    )
                os.chmod(cat_mock, 0o755)

            _write_cat_mock("file")
            old = time.time() - 7 * 3600
            # Positive cases: PV references external bind alias of abc/sub (and nested path under it).
            for ref_path in (ext_alias, ext_nested):
                for mode in ("cleanup", "report"):
                    self._reset()
                    abc_sub = os.path.join(self.d["abc"], "sub")
                    os.makedirs(abc_sub, exist_ok=True)
                    os.utime(abc_sub, (old, old)); os.utime(self.d["abc"], (old, old))
                    os.makedirs(ext_nested, exist_ok=True)
                    os.makedirs(ext_other, exist_ok=True)
                    mm, abc_sub_back = self._host_backing(abc_sub)
                    _, ph_sub_back = self._host_backing(os.path.join(self.d["ph"], "sub"))
                    base_mi = Path("/proc/self/mountinfo").read_text().rstrip("\n")
                    mi_file.write_text(
                        f"{base_mi}\n"
                        f"9991 1 {mm} {abc_sub_back} {os.path.realpath(ext_alias)} rw,relatime - ext4 /dev/fake rw\n"
                        f"9992 1 {mm} {ph_sub_back} {os.path.realpath(ext_other)} rw,relatime - ext4 /dev/fake rw\n"
                    )
                    Path(self.fix, "pv.json").write_text(json.dumps({"items": [
                        {"metadata": {"name": "pv-ext-sub"}, "spec": {"hostPath": {"path": ref_path}}, "status": {"phase": "Bound"}},
                    ]}))
                    if mode == "cleanup":
                        rc, out, err, _ = self._run()
                        self.assertEqual(rc, 0, (ref_path, err))
                        self.assertTrue(os.path.isdir(self.d["abc"]), ref_path)
                        self.assertNotIn(self.d["abc"], out, ref_path)
                    else:
                        rc, out, err, _ = self._run(extra_args=["--list-leaked-volumes"])
                        self.assertEqual(rc, 0, (ref_path, err))
                        self.assertNotIn(f"LEAKED\tprod-m02\t{self.d['abc']}", out, ref_path)
            # Negative control: external bind alias of unrelated sibling subdir does not protect abc.
            for mode in ("cleanup", "report"):
                self._reset()
                os.makedirs(ext_other, exist_ok=True)
                mm, ph_sub_back = self._host_backing(os.path.join(self.d["ph"], "sub"))
                base_mi = Path("/proc/self/mountinfo").read_text().rstrip("\n")
                mi_file.write_text(
                    f"{base_mi}\n"
                    f"9992 1 {mm} {ph_sub_back} {os.path.realpath(ext_other)} rw,relatime - ext4 /dev/fake rw\n"
                )
                Path(self.fix, "pv.json").write_text(json.dumps({"items": [
                    {"metadata": {"name": "pv-ext-other"}, "spec": {"hostPath": {"path": ext_other}}, "status": {"phase": "Bound"}},
                ]}))
                if mode == "cleanup":
                    rc, _, err, _ = self._run()
                    self.assertEqual(rc, 0, err)
                    self.assertFalse(os.path.exists(self.d["abc"]))
                else:
                    rc, out, err, _ = self._run(extra_args=["--list-leaked-volumes"])
                    self.assertEqual(rc, 0, err)
                    self.assertIn(f"LEAKED\tprod-m02\t{self.d['abc']}\t", out)
            # Fail closed when mountinfo is unreadable or malformed.
            for bad_kind in ("fail", "malformed"):
                if bad_kind == "fail":
                    _write_cat_mock("fail")
                else:
                    _write_cat_mock("file")
                    mi_file.write_text("not a valid mountinfo line\n")
                self._reset()
                Path(self.du_f).write_text("80 1000\n")
                rc, out, err, log = self._run()
                self.assertEqual(rc, 1, (bad_kind, err))
                self.assertTrue(os.path.isdir(self.d["abc"]), bad_kind)
                self.assertNotIn("Removed orphaned", out, bad_kind)
                self.assertFalse(any("ssh:prod-m02:sudo crictl" in x for x in log), bad_kind)
                self._reset()
                rc, out, err, _ = self._run(extra_args=["--list-leaked-volumes"])
                self.assertEqual(rc, 0, (bad_kind, err))
                self.assertIn(f"UNKNOWN\tprod-m02\t{self.d['abc']}\t", out, bad_kind)
                self.assertNotIn(f"LEAKED\tprod-m02\t{self.d['abc']}", out, bad_kind)
        finally:
            for p in (cat_mock, mi_file):
                if p.exists():
                    p.unlink()
            for p in (ext_alias, ext_other):
                shutil.rmtree(p, ignore_errors=True)

    def test_directory_touched_after_find_selection_is_not_deleted(self):
        # Finding 3: a directory touched after find selection (before measure/delete)
        # must fail the pre-delete minimum age recheck and remain untouched.
        for dry in ("0", "1"):
            self._reset()
            rc, out, err, _ = self._run(DRY_RUN=dry, FAKE_FIND_TOUCH=self.d["abc"])
            self.assertEqual(rc, 0, (dry, err))
            self.assertTrue(os.path.isdir(self.d["abc"]), dry)
            self.assertNotIn("Removed orphaned", out, dry)
            self.assertNotIn("DRY_RUN: would remove", out, dry)

    def test_scaleio_validation_matches_k8s_v135(self):
        # Finding 4: Kubernetes v1.35 validateScaleIO* requires gateway, system, and volumeName,
        # while secretRef is optional/nullable.
        for sref in ({}, {"secretRef": None}, {"secretRef": {"name": "sio-secret"}}):
            sio = {"gateway": "https://gw", "system": "sys", "volumeName": "vol1", **sref}
            for extra in ((), ("--list-leaked-volumes",)):
                self._reset()
                Path(self.fix, "pv.json").write_text(json.dumps({"items": [
                    {"metadata": {"name": "pv-sio"}, "spec": {"scaleIO": sio}, "status": {"phase": "Bound"}},
                ]}))
                Path(self.fix, "pods.json").write_text(json.dumps({"items": [
                    {"metadata": {"namespace": "qtile-runners", "name": "p1"}, "spec": {"volumes": [
                        {"name": "sio", "scaleIO": sio},
                    ]}},
                ]}))
                rc, _, err, _ = self._run(extra_args=extra)
                self.assertEqual(rc, 0, (sref, extra, err))
        # Missing volumeName must be rejected even when secretRef is present.
        bad_sio = {"gateway": "https://gw", "system": "sys", "secretRef": {"name": "sio-secret"}}
        for kw in (
            {"FAKE_PV_INVALID": json.dumps({"items": [{"metadata": {"name": "pv-sio"}, "spec": {"scaleIO": bad_sio}}]})},
            {"FAKE_POD_INVALID": json.dumps({"items": [{"metadata": {"namespace": "q", "name": "p"}, "spec": {"volumes": [{"name": "sio", "scaleIO": bad_sio}]}}]})},
        ):
            for extra in ((), ("--list-leaked-volumes",)):
                self._reset()
                rc, _, _, log = self._run(extra_args=extra, **kw)
                self.assertEqual(rc, 1, (extra, kw))
                self.assertTrue(os.path.isdir(self.d["abc"]), (extra, kw))
                self.assertFalse(any(x.startswith("ssh:") for x in log), (extra, kw))

    def test_empty_numeric_env_overrides_use_defaults(self):
        # Finding 5: empty numeric env overrides (e.g. MIN_AGE_MINUTES=) must fall back
        # to their defaults like shell ${VAR:-default}, while "0" is kept and invalid strings fail.
        rc, _, err, log = self._run(
            MIN_AGE_MINUTES="",
            IMAGE_PRUNE_THRESHOLD_PERCENT="",
            DISK_HIGH_WATER_PERCENT="",
            CLEANUP_BATCH_SIZE="",
            MAX_CLEANUP_BATCHES="",
            CLEANUP_TIME_BUDGET_SECONDS="",
            STATUS_ATTEMPTS="",
            STATUS_RETRY_DELAY_SECONDS="",
        )
        self.assertEqual(rc, 0, err)
        self.assertFalse(os.path.exists(self.d["abc"]))
        self.assertTrue(os.path.isdir(self.d["fresh"]))
        self.assertTrue(any("-mmin +360" in x for x in log), log)
        # Explicit "0" must still be honored (not replaced with 360).
        self._reset()
        rc, _, err, log = self._run(MIN_AGE_MINUTES="0", STATUS_RETRY_DELAY_SECONDS="0")
        self.assertEqual(rc, 0, err)
        self.assertTrue(any("-mmin +0" in x for x in log), log)
        # Whitespace or negative strings still fail validation.
        for bad in (" ", "-1"):
            self._reset()
            self.assertEqual(self._run(MIN_AGE_MINUTES=bad)[0], 1, bad)

    def test_nested_mount_inside_candidate_skipped_in_cleanup_and_report(self):
        # Round-6 Finding 1: candidates containing a nested mount point (including a
        # same-filesystem bind mount) or mounted directly must be skipped in cleanup
        # (live and dry-run) and marked UNKNOWN (never LEAKED) in report mode, while
        # unrelated safe orphans proceed and sibling-prefix mounts do not falsely match.
        cat_mock = Path(self.bin, "cat")
        mi_file = Path(self.tmp.name, "fake-mountinfo-r6-1")
        real_cat = shutil.which("cat") or "/bin/cat"
        target_dir = os.path.join(self.tmp.name, "bind-target")
        try:
            cat_mock.write_text(
                f"#!/bin/bash\nif [[ \"$*\" == '/proc/self/mountinfo' ]]; then exec {real_cat} '{mi_file}'; fi\nexec {real_cat} \"$@\"\n"
            )
            os.chmod(cat_mock, 0o755)
            old = time.time() - 7 * 3600
            for case in ("nested-same-fs", "direct-mount"):
                for mode in ("cleanup", "dry-run", "report"):
                    self._reset()
                    os.makedirs(target_dir, exist_ok=True)
                    Path(target_dir, "keep").write_text("keep\n")
                    abc_sub = os.path.join(self.d["abc"], "sub")
                    os.makedirs(abc_sub, exist_ok=True)
                    os.utime(abc_sub, (old, old)); os.utime(self.d["abc"], (old, old))
                    safe = os.path.join(self.hp, "qtile-runners", "arc-qtile-runner-safe-work")
                    os.makedirs(safe, exist_ok=True); Path(safe, "file").write_text("cache\n")
                    os.utime(safe, (old, old))
                    mm, target_back = self._host_backing(target_dir)
                    mp = os.path.realpath(abc_sub) if case == "nested-same-fs" else os.path.realpath(self.d["abc"])
                    base_mi = Path("/proc/self/mountinfo").read_text().rstrip("\n")
                    mi_file.write_text(
                        f"{base_mi}\n"
                        f"9993 1 {mm} {target_back} {mp} rw,relatime - ext4 /dev/fake rw\n"
                    )
                    if mode == "cleanup":
                        rc, out, err, _ = self._run()
                        self.assertEqual(rc, 0, (case, err))
                        self.assertTrue(os.path.isdir(self.d["abc"]), case)
                        self.assertNotIn(self.d["abc"], out, case)
                        self.assertIn("contains nested mount point", err, case)
                        self.assertFalse(os.path.exists(safe), case)
                    elif mode == "dry-run":
                        rc, out, err, _ = self._run(DRY_RUN="1")
                        self.assertEqual(rc, 0, (case, err))
                        self.assertTrue(os.path.isdir(self.d["abc"]), case)
                        self.assertNotIn(self.d["abc"], out, case)
                        self.assertIn(f"DRY_RUN: would remove orphaned {safe}", out, case)
                    else:
                        rc, out, err, _ = self._run(extra_args=["--list-leaked-volumes"])
                        self.assertEqual(rc, 0, (case, err))
                        self.assertIn(f"UNKNOWN\tprod-m02\t{self.d['abc']}\t", out, case)
                        self.assertIn("contains nested mount point", out, case)
                        self.assertNotIn(f"LEAKED\tprod-m02\t{self.d['abc']}", out, case)
                        self.assertIn(f"LEAKED\tprod-m02\t{safe}\t", out, case)
            # Negative control: mount under sibling-prefix dir does not skip abc.
            for mode in ("cleanup", "report"):
                self._reset()
                os.makedirs(target_dir, exist_ok=True)
                mm, target_back = self._host_backing(target_dir)
                sib_mp = os.path.realpath(self.d["abc"]) + "-extra/sub"
                base_mi = Path("/proc/self/mountinfo").read_text().rstrip("\n")
                mi_file.write_text(
                    f"{base_mi}\n"
                    f"9994 1 {mm} {target_back} {sib_mp} rw,relatime - ext4 /dev/fake rw\n"
                )
                if mode == "cleanup":
                    rc, _, err, _ = self._run()
                    self.assertEqual(rc, 0, err)
                    self.assertFalse(os.path.exists(self.d["abc"]))
                else:
                    rc, out, err, _ = self._run(extra_args=["--list-leaked-volumes"])
                    self.assertEqual(rc, 0, err)
                    self.assertIn(f"LEAKED\tprod-m02\t{self.d['abc']}\t", out)
        finally:
            for p in (cat_mock, mi_file):
                if p.exists():
                    p.unlink()
            shutil.rmtree(target_dir, ignore_errors=True)

    def test_per_path_recheck_before_delete_and_report_scan_change(self):
        # Round-6 Finding 2: recheck identity and minimum age per path immediately before
        # removing that individual path (not once for the whole batch), and in report mode
        # recheck after slow du so a refreshed dir is never deleted or reported LEAKED.
        rm_mock = Path(self.bin, "rm")
        st_mock = Path(self.bin, "stat")
        du_mock = Path(self.bin, "du")
        real_rm = shutil.which("rm") or "/bin/rm"
        real_stat = shutil.which("stat") or "/usr/bin/stat"
        real_du = shutil.which("du") or "/usr/bin/du"
        touched = Path(self.tmp.name, "touched.flag")
        try:
            # Cleanup mode (batch of 2): touching p2 while p1 is removed must preserve p2.
            self._reset()
            old = time.time() - 7 * 3600
            p1 = self.d["abc"]
            p2 = os.path.join(self.hp, "qtile-runners", "arc-qtile-runner-second-work")
            os.makedirs(p2); Path(p2, "file").write_text("cache\n"); os.utime(p2, (old, old))
            rm_mock.write_text(
                "#!/bin/bash\n"
                f"for a in \"$@\"; do [[ \"$a\" == '{p1}' ]] && touch '{p2}'; done\n"
                f"exec {real_rm} \"$@\"\n"
            )
            os.chmod(rm_mock, 0o755)
            rc, out, err, _ = self._run(FAKE_FIND_OUTPUT=f"{p1}\\n{p2}\\n", CLEANUP_BATCH_SIZE="2")
            rm_mock.unlink()
            self.assertEqual(rc, 0, err)
            self.assertFalse(os.path.exists(p1))
            self.assertTrue(os.path.isdir(p2))
            self.assertIn(f"Removed orphaned {p1}", out)
            self.assertNotIn(f"Removed orphaned {p2}", out)

            # Cleanup mode (live & dry-run): touching candidate during its own ancestor check
            # (after initial stat) must be caught by the immediate pre-delete recheck.
            qtile_parent = os.path.realpath(os.path.join(self.hp, "qtile-runners"))
            for dry in ("0", "1"):
                self._reset()
                if touched.exists():
                    touched.unlink()
                st_mock.write_text(
                    "#!/bin/bash\n"
                    f"if [[ ! -f '{touched}' ]]; then\n"
                    f"  for a in \"$@\"; do if [[ \"$a\" == '{qtile_parent}' ]]; then touch '{self.d['abc']}'; touch '{touched}'; break; fi; done\n"
                    "fi\n"
                    f"exec {real_stat} \"$@\"\n"
                )
                os.chmod(st_mock, 0o755)
                rc, out, err, _ = self._run(DRY_RUN=dry)
                st_mock.unlink()
                self.assertEqual(rc, 0, (dry, err))
                self.assertTrue(os.path.isdir(self.d["abc"]), dry)
                self.assertNotIn("Removed orphaned", out, dry)
                self.assertNotIn("DRY_RUN: would remove", out, dry)

            # Report mode: touching candidate during slow du must report UNKNOWN, never LEAKED.
            self._reset()
            du_mock.write_text(
                "#!/bin/bash\n"
                f"for a in \"$@\"; do [[ \"$a\" == '{self.d['abc']}' ]] && touch '{self.d['abc']}'; done\n"
                f"exec {real_du} \"$@\"\n"
            )
            os.chmod(du_mock, 0o755)
            rc, out, err, _ = self._run(extra_args=["--list-leaked-volumes"])
            du_mock.unlink()
            self.assertEqual(rc, 0, err)
            self.assertIn(f"UNKNOWN\tprod-m02\t{self.d['abc']}\t", out)
            self.assertIn("changed during scan", out)
            self.assertNotIn(f"LEAKED\tprod-m02\t{self.d['abc']}", out)
        finally:
            for p in (rm_mock, st_mock, du_mock, touched):
                if p.exists():
                    p.unlink()

    def test_mountinfo_validates_every_row_even_unmatched_in_cleanup_and_report(self):
        # Round-6 Finding 3: validate required mountinfo fields (including absolute mount
        # root and mount point) on every row before using the snapshot, even unrelated rows,
        # while still accepting real Linux nsfs rows (e.g. net:[inode]).
        cat_mock = Path(self.bin, "cat")
        mi_file = Path(self.tmp.name, "fake-mountinfo-r6-3")
        real_cat = shutil.which("cat") or "/bin/cat"
        try:
            cat_mock.write_text(
                f"#!/bin/bash\nif [[ \"$*\" == '/proc/self/mountinfo' ]]; then exec {real_cat} '{mi_file}'; fi\nexec {real_cat} \"$@\"\n"
            )
            os.chmod(cat_mock, 0o755)
            base_mi = Path("/proc/self/mountinfo").read_text().rstrip("\n")
            bad_rows = (
                "9996 1 8:1 relative/root /unrelated/mnt rw,relatime - ext4 /dev/fake rw",
                "9996 1 8:1 / unrelated/mnt rw,relatime - ext4 /dev/fake rw",
                "9996 1 8:1 / /unrelated/mnt rw,relatime - ext4 /dev/fake",
                "9996 1 8:1 / /unrelated/mnt rw,relatime ext4 /dev/fake rw",
                "9996 1 0:7 relative/ns /run/netns/bad rw - nsfs nsfs rw",
                r"9996 1 8:1 /bad\011root /unrelated/mnt rw - ext4 /dev/fake rw",
            )
            for row in bad_rows:
                mi_file.write_text(f"{base_mi}\n{row}\n")
                # Cleanup mode must abort node (no rm, no prune, exit 1).
                self._reset()
                Path(self.du_f).write_text("80 1000\n")
                rc, out, err, log = self._run()
                self.assertEqual(rc, 1, (row, err))
                self.assertTrue(os.path.isdir(self.d["abc"]), row)
                self.assertNotIn("Removed orphaned", out, row)
                self.assertFalse(any("ssh:prod-m02:sudo crictl" in x for x in log), row)
                # Report mode must report UNKNOWN, never LEAKED.
                self._reset()
                rc, out, err, _ = self._run(extra_args=["--list-leaked-volumes"])
                self.assertEqual(rc, 0, (row, err))
                self.assertIn(f"UNKNOWN\tprod-m02\t{self.d['abc']}\t", out, row)
                self.assertNotIn(f"LEAKED\tprod-m02\t{self.d['abc']}", out, row)
            # Valid unrelated nsfs row must still succeed in both cleanup and report modes.
            mi_file.write_text(f"{base_mi}\n9997 1 0:7 net:[4026533280] /run/netns/cni-test rw - nsfs nsfs rw\n")
            self._reset()
            rc, _, err, _ = self._run()
            self.assertEqual(rc, 0, err)
            self.assertFalse(os.path.exists(self.d["abc"]))
            self._reset()
            rc, out, err, _ = self._run(extra_args=["--list-leaked-volumes"])
            self.assertEqual(rc, 0, err)
            self.assertIn(f"LEAKED\tprod-m02\t{self.d['abc']}\t", out)
        finally:
            for p in (cat_mock, mi_file):
                if p.exists():
                    p.unlink()


if __name__ == "__main__":
    unittest.main()
