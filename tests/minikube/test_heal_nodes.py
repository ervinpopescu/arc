#!/usr/bin/env python3
"""Unit tests for scripts/minikube/heal-nodes.py."""

import contextlib, fcntl, importlib.util, io, os, stat, subprocess, sys, tempfile, time, unittest
from pathlib import Path
from unittest import mock

REPO = os.path.abspath(os.path.join(os.path.dirname(__file__), "../.."))
SDIR = os.path.join(REPO, "scripts/minikube")
SCRIPT = os.path.join(SDIR, "heal-nodes.py")
DEFAULTS = os.path.join(REPO, "runners/qtile/defaults.sh")
sys.path.insert(0, SDIR)
_spec = importlib.util.spec_from_file_location("heal_nodes", SCRIPT)
heal_nodes = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(heal_nodes)

MOCK_MK = r"""#!/bin/bash
set -euo pipefail
printf 'minikube-home:%s\nminikube:%s\n' "${MINIKUBE_HOME:-unset}" "$*" >> "$HEAL_LOG"
case "$1" in
  status)
    a=$(grep -c '^minikube:status ' "$HEAL_LOG")
    [[ "$SCENARIO" == status-empty ]] && exit 0
    [[ "$SCENARIO" == status-bad ]] && { echo 'not-json'; exit 0; }
    [[ "$SCENARIO" == status-partial-row ]] && { echo '[{"Name":"prod","Host":"Running"},{"Name":"prod-m02"}]'; exit 0; }
    [[ "$SCENARIO" == status-unknown-node ]] && { echo '[{"Name":"prod","Host":"Running"},{"Name":"prod-m02","Host":"Unknown"}]'; exit 0; }
    [[ "$SCENARIO" == status-error || ( "$SCENARIO" == status-transient && "$a" == 1 ) ]] && exit 1
    if [[ "${SLOW_STATUS:-0}" == 1 ]]; then
      echo started >> "$HEAL_LOG"
      printf '[{"Name":"prod","Host":"Running"},'
      (trap '' TERM; /bin/sleep 5; echo orphan-alive >> "$HEAL_LOG") &
      /bin/sleep 5
      echo done >> "$HEAL_LOG"
      exit 0
    fi
    [[ "$SCENARIO" == stopped ]] && echo '[{"Name":"prod","Host":"Stopped"}]' || echo '[{"Name":"prod","Host":"Running"},{"Name":"prod-m02","Host":"Running"}]' ;;
  ssh)
    node=""; cmd=""
    while (($#)); do [[ "$1" == -n ]] && { node="$2"; shift 2; } || { [[ "$1" == -- ]] && { shift; cmd="$*"; break; } || shift; }; done
    echo "ssh:$node:$cmd" >> "$HEAL_LOG"
    [[ "$SCENARIO" == unreachable && "$node" == prod-m02 ]] && exit 1
    [[ "$SCENARIO" == unreachable-after && "$node" == prod-m02 && -f "$HEAL_LOG.r" && "$cmd" == true ]] && exit 1
    [[ "$cmd" == true ]] && exit 0
    if [[ "$cmd" == *'ip -4 route'* ]]; then
      if [[ "$SCENARIO" == route-strange && "$node" == prod-m02 ]]; then echo 'maybe'; exit 0; fi
      if [[ "$SCENARIO" == route-empty && "$node" == prod-m02 ]]; then exit 0; fi
      if [[ "$node" == prod || "$SCENARIO" =~ ^(healthy|status-transient|unreachable|stuck)$ || -f "$HEAL_LOG.f" ]]; then echo present; else echo absent; fi
    elif [[ "$cmd" == *'restart systemd-networkd'* ]]; then
      echo "restart:$node" >> "$HEAL_LOG"; touch "$HEAL_LOG.r"
      if [[ "$SCENARIO" =~ ^(heal|calico.*|api-outage|unreachable-after)$ ]]; then touch "$HEAL_LOG.f"; fi
    else exit 1; fi ;;
  *) exit 1 ;;
esac
"""

MOCK_K8S = r"""#!/bin/bash
set -euo pipefail
printf 'kubectl:%s\n' "$*" >> "$HEAL_LOG"
[[ "$SCENARIO" == stopped ]] && exit 1
case " $* " in
  *'version '*) [[ "$SCENARIO" == api-outage ]] && exit 1; exit 0 ;;
  *'delete pod -n kube-system calico-prod-m02'*) [[ "$SCENARIO" =~ ^(calico-err|api-outage)$ ]] && exit 1; exit 0 ;;
  *'get pods -n kube-system '*)
    case "$SCENARIO" in
      calico|calico-err|api-outage) echo '{"items":[{"metadata":{"name":"calico-prod-m02","namespace":"kube-system","labels":{"k8s-app":"calico-node"}},"spec":{"nodeName":"prod-m02"},"status":{"conditions":[{"type":"Ready","status":"False"}]}}]}' ;;
      calico-bad) echo '{"items":[{"metadata":{"name":"calico-prod-m02","namespace":"kube-system","labels":{"k8s-app":"calico-node"}},"spec":{"nodeName":"prod-m02"},"status":{}}]}' ;;
      calico-unknown) echo '{"items":[{"metadata":{"name":"calico-prod-m02","namespace":"kube-system","labels":{"k8s-app":"calico-node"}},"spec":{"nodeName":"prod-m02"},"status":{"conditions":[{"type":"Ready","status":"Unknown"}]}}]}' ;;
      calico-contradictory) echo '{"items":[{"metadata":{"name":"calico-prod-m02","namespace":"kube-system","labels":{"k8s-app":"calico-node"}},"spec":{"nodeName":"prod-m02"},"status":{"conditions":[{"type":"Ready","status":"True"},{"type":"Ready","status":"False"}]}}]}' ;;
      calico-wrong-label) echo '{"items":[{"metadata":{"name":"calico-prod-m02","namespace":"kube-system","labels":{"k8s-app":"coredns"}},"spec":{"nodeName":"prod-m02"},"status":{"conditions":[{"type":"Ready","status":"False"}]}}]}' ;;
      calico-wrong-node) echo '{"items":[{"metadata":{"name":"calico-prod-m02","namespace":"kube-system","labels":{"k8s-app":"calico-node"}},"spec":{"nodeName":"prod"},"status":{"conditions":[{"type":"Ready","status":"False"}]}}]}' ;;
      calico-wrong-ns) echo '{"items":[{"metadata":{"name":"calico-prod-m02","namespace":"default","labels":{"k8s-app":"calico-node"}},"spec":{"nodeName":"prod-m02"},"status":{"conditions":[{"type":"Ready","status":"False"}]}}]}' ;;
      calico-bad-cond) echo '{"items":[{"metadata":{"name":"calico-prod-m02","namespace":"kube-system","labels":{"k8s-app":"calico-node"}},"spec":{"nodeName":"prod-m02"},"status":{"conditions":[{"type":"Ready","status":"Maybe"}]}}]}' ;;
      *) echo '{"items":[]}' ;;
    esac ;;
  *'get pods -A '*) [[ "$SCENARIO" == stuck ]] && echo '{"items":[{"metadata":{"namespace":"qtile-runners","name":"qtile-listener","uid":"u1","creationTimestamp":"2020-01-01T00:00:00.123Z"},"spec":{"nodeName":"prod-m02"},"status":{"phase":"Pending","containerStatuses":[{"state":{"waiting":{"reason":"ContainerCreating"}}}]}}]}' || echo '{"items":[]}' ;;
  *'get events -A '*) [[ "$SCENARIO" == stuck ]] && echo '{"items":[{"involvedObject":{"uid":"u1"},"reason":"FailedCreatePodSandBox"}]}' || echo '{"items":[]}' ;;
  *) exit 1 ;;
esac
"""


class HealNodesTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.bin, self.rt = os.path.join(self.tmp.name, "bin"), os.path.join(self.tmp.name, "rt")
        self.log = os.path.join(self.tmp.name, "log")
        os.makedirs(self.bin); os.makedirs(self.rt)
        Path(self.log).write_text("")
        for n, b in (("minikube", MOCK_MK), ("kubectl", MOCK_K8S)):
            p = Path(self.bin, n)
            p.write_text(b)
            os.chmod(p, os.stat(p).st_mode | stat.S_IXUSR)

    def tearDown(self):
        self.tmp.cleanup()

    def _env(self, scenario="healthy", **kw):
        e = {k: v for k, v in os.environ.items() if k not in ("DRY_RUN", "SLOW_STATUS")}
        e.update(PATH=self.bin + os.pathsep + e.get("PATH", ""), XDG_RUNTIME_DIR=self.rt, HEAL_LOG=self.log, SCENARIO=scenario)
        e.update(kw)
        return e

    def _clear(self):
        for p in (self.log, self.log + ".r", self.log + ".f"):
            if os.path.exists(p): os.remove(p)
        Path(self.log).write_text("")

    def _run(self, scenario="healthy", defaults=DEFAULTS, **kw):
        self._clear()
        out, err = io.StringIO(), io.StringIO()
        with mock.patch.dict(os.environ, self._env(scenario, **kw), clear=True), contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            rc = heal_nodes.main([defaults])
        return rc, out.getvalue(), err.getvalue(), Path(self.log).read_text().splitlines()

    def test_defaults_comment_exit_false_unset_and_missing(self):
        df = Path(self.tmp.name, "defaults.sh")
        df.write_text("export DEFAULT_MINIKUBE_PROFILE=prod\nexport DRY_RUN=1 # test\n")
        rc, out, _, log = self._run("broken", defaults=str(df))
        self.assertEqual(rc, 0); self.assertIn("DRY_RUN: would restart", out)
        self.assertFalse(any(x.startswith("restart:") for x in log))
        for bad in ("exit 0\n", "false\nexport DRY_RUN=0\n"):
            df.write_text(bad)
            rc, _, _, log = self._run("broken", defaults=str(df))
            self.assertEqual(rc, 1, bad); self.assertEqual(log, [], bad)
        df.write_text("unset DRY_RUN\nexport DEFAULT_MINIKUBE_PROFILE=prod\n")
        rc, out, _, log = self._run("heal", defaults=str(df), DRY_RUN="1")
        self.assertEqual(rc, 0); self.assertEqual(log.count("restart:prod-m02"), 1)
        rc, _, _, log = self._run("healthy", defaults=str(df) + ".missing")
        self.assertEqual(rc, 1); self.assertEqual(log, [])

    def test_minikube_home_default_and_override(self):
        e = self._env(XDG_DATA_HOME=os.path.join(self.tmp.name, "xdg")); e.pop("MINIKUBE_HOME", None)
        with mock.patch.dict(os.environ, e, clear=True), contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(heal_nodes.main([DEFAULTS]), 0)
        self.assertIn(f"minikube-home:{self.tmp.name}/xdg/minikube", Path(self.log).read_text().splitlines())
        custom = os.path.join(self.tmp.name, "custom")
        self.assertIn(f"minikube-home:{custom}", self._run(MINIKUBE_HOME=custom)[3])

    def test_healthy_unreachable_stopped_unknown_and_bad_status(self):
        rc, _, _, log = self._run("healthy")
        self.assertEqual(rc, 0); self.assertFalse(any(x.startswith("restart:") for x in log))
        rc, out, _, log = self._run("unreachable")
        self.assertEqual(rc, 0); self.assertIn("Node prod-m02 unreachable", out)
        self.assertFalse(any(x.startswith("restart:") for x in log))
        rc, out, _, log = self._run("status-unknown-node")
        self.assertEqual(rc, 0); self.assertFalse(any(x.startswith("ssh:prod-m02:") or x.startswith("restart:prod-m02") for x in log))
        rc, out, _, log = self._run("stopped")
        self.assertEqual(rc, 0); self.assertIn("not running", out)
        self.assertFalse(any(x.startswith(("ssh:", "kubectl:")) for x in log))
        for s in ("status-empty", "status-bad", "status-partial-row"):
            rc, _, err, log = self._run(s)
            self.assertEqual(rc, 1, s); self.assertIn("could not parse", err)
            self.assertFalse(any(x.startswith(("ssh:", "kubectl:")) for x in log))
        rc, _, _, log = self._run("status-transient")
        self.assertEqual(rc, 0); self.assertEqual(log.count("minikube:status -p prod -o json"), 2)
        rc, out, _, log = self._run("status-error")
        self.assertEqual(rc, 0); self.assertIn("status (exit 1)", out)
        self.assertEqual(log.count("minikube:status -p prod -o json"), 3)

    def test_strange_or_empty_route_never_restarts(self):
        for s in ("route-strange", "route-empty"):
            rc, out, _, log = self._run(s)
            self.assertEqual(rc, 0, s); self.assertIn("skipping", out)
            self.assertFalse(any(x.startswith("restart:") for x in log), s)

    def test_heal_broken_and_calico_validation(self):
        rc, out, _, log = self._run("heal")
        self.assertEqual(rc, 0); self.assertEqual(log.count("restart:prod-m02"), 1); self.assertIn("restored on prod-m02.", out)
        rc, _, err, log = self._run("broken", NETWORK_VERIFY_TIMEOUT_SECONDS="0")
        self.assertEqual(rc, 1); self.assertIn("was not restored", err); self.assertFalse(any("delete" in x for x in log))
        self.assertIn("became unreachable", self._run("unreachable-after")[1])
        self.assertEqual(self._run("calico")[3].count("kubectl:--context prod delete pod -n kube-system calico-prod-m02"), 1)
        for bad in ("calico-bad", "calico-contradictory", "calico-wrong-label", "calico-wrong-node", "calico-wrong-ns", "calico-bad-cond"):
            rc, _, _, log = self._run(bad)
            self.assertEqual(rc, 1, bad); self.assertFalse(any("delete" in x for x in log), bad)
        rc, _, _, log = self._run("calico-unknown")
        self.assertEqual(rc, 0); self.assertFalse(any("delete" in x for x in log))
        rc, _, err, _ = self._run("calico-err")
        self.assertEqual(rc, 1); self.assertIn("could not delete Calico pod", err)
        rc, _, err, log = self._run("api-outage")
        self.assertEqual(rc, 0); self.assertIn("Kubernetes API is unreachable", err)
        self.assertLess(log.index("kubectl:--context prod delete pod -n kube-system calico-prod-m02"), log.index("kubectl:--context prod version --request-timeout=30s"))

    def test_status_timeout_kills_pg_including_sigterm_ignoring_child(self):
        r = subprocess.run([sys.executable, SCRIPT, DEFAULTS], env=self._env("healthy", SLOW_STATUS="1", MINIKUBE_COMMAND_TIMEOUT="0.5s"), text=True, capture_output=True)
        self.assertEqual(r.returncode, 0); self.assertIn("exit 124", r.stdout)
        time.sleep(0.3)
        log = Path(self.log).read_text().splitlines()
        self.assertIn("started", log); self.assertNotIn("done", log); self.assertNotIn("orphan-alive", log)
        self.assertFalse(any(x.startswith("ssh:") for x in log))

    def test_stuck_pods_dry_run_and_lock(self):
        self.assertIn("FailedCreatePodSandBox", self._run("stuck")[1])
        rc, out, _, log = self._run("broken", DRY_RUN="1")
        self.assertEqual(rc, 0); self.assertIn("DRY_RUN: would restart", out)
        self.assertFalse(any(x.startswith("restart:") or "delete" in x for x in log))
        with open(os.path.join(self.rt, "minikube-heal-prod.lock"), "a+") as fh:
            fcntl.flock(fh.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            self._clear(); t0 = time.monotonic()
            r = subprocess.run([sys.executable, SCRIPT, DEFAULTS], env=self._env(), text=True, capture_output=True)
        self.assertEqual(r.returncode, 0); self.assertLess(time.monotonic() - t0, 2.0); self.assertEqual(Path(self.log).read_text(), "")


if __name__ == "__main__":
    unittest.main()
