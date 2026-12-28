#!/usr/bin/env python3
"""Unit tests for scripts/minikube/label-runner-nodes.py."""

import os, stat, subprocess, sys, tempfile, unittest
from pathlib import Path

SCRIPT = os.path.abspath(os.path.join(os.path.dirname(__file__), "../../scripts/minikube/label-runner-nodes.py"))


class LabelRunnerNodesTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.bin = os.path.join(self.tmp.name, "bin")
        self.log = os.path.join(self.tmp.name, "labels.log")
        os.makedirs(self.bin)
        Path(self.log).write_text("")

    def tearDown(self):
        self.tmp.cleanup()

    def _run(self, mock_body, *args, extra_env=None):
        p = Path(self.bin, "kubectl")
        p.write_text("#!/bin/sh\nset -eu\n" + mock_body + "\n")
        os.chmod(p, os.stat(p).st_mode | stat.S_IXUSR)
        Path(self.log).write_text("")
        env = {**os.environ, "PATH": self.bin + os.pathsep + os.environ.get("PATH", ""), "LABEL_LOG": self.log, **(extra_env or {})}
        r = subprocess.run([sys.executable, SCRIPT, *args], env=env, text=True, capture_output=True)
        return r, [x for x in Path(self.log).read_text().splitlines() if x]

    def test_role_rules_reread_and_resource_version_precondition(self):
        # cp2 is control-plane labeled worker -> restored to system with --resource-version & --overwrite.
        # empty-role and cp-empty have empty-string node-role -> must pass --overwrite with --resource-version.
        # late gets a valid role before label -> skipped. sysw keeps system. prod-m02 gets worker with --resource-version.
        r, log = self._run(r"""shift 2
case "$*" in
  "get nodes -o json") printf '%s\n' '{"items":[{"metadata":{"name":"prod","labels":{"node-role.kubernetes.io/control-plane":"","node-role":"system"}}},{"metadata":{"name":"cp2","labels":{"node-role.kubernetes.io/control-plane":"","node-role":"worker"}}},{"metadata":{"name":"cp-empty","labels":{"node-role.kubernetes.io/control-plane":"","node-role":""}}},{"metadata":{"name":"empty-role","labels":{"node-role":""}}},{"metadata":{"name":"late","labels":{}}},{"metadata":{"name":"prod-m02","labels":{}}},{"metadata":{"name":"sysw","labels":{"node-role":"system"}}},{"metadata":{"name":"w","labels":{"node-role":"worker"}}}]}' ;;
  "get node cp2 -o json") echo '{"metadata":{"name":"cp2","resourceVersion":"11","labels":{"node-role.kubernetes.io/control-plane":"","node-role":"worker"}}}' ;;
  "get node cp-empty -o json") echo '{"metadata":{"name":"cp-empty","resourceVersion":"14","labels":{"node-role.kubernetes.io/control-plane":"","node-role":""}}}' ;;
  "get node empty-role -o json") echo '{"metadata":{"name":"empty-role","resourceVersion":"15","labels":{"node-role":""}}}' ;;
  "get node late -o json") echo '{"metadata":{"name":"late","resourceVersion":"12","labels":{"node-role":"system"}}}' ;;
  "get node prod-m02 -o json") echo '{"metadata":{"name":"prod-m02","resourceVersion":"13","labels":{}}}' ;;
  "label node "*) printf '%s\n' "$*" >> "$LABEL_LOG" ;;
  *) exit 1 ;;
esac""", "")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(log, [
            "label node cp2 node-role=system --resource-version=11 --overwrite",
            "label node cp-empty node-role=system --resource-version=14 --overwrite",
            "label node empty-role node-role=worker --resource-version=15 --overwrite",
            "label node prod-m02 node-role=worker --resource-version=13",
        ])

    def test_mismatched_fresh_node_name_and_missing_rv_fail(self):
        for fresh_reply in (
            '{"metadata":{"name":"prod-m02","resourceVersion":"5","labels":{}}}',
            '{"metadata":{"name":"prod","labels":{"node-role.kubernetes.io/control-plane":""}}}',
            '[]',
        ):
            with self.subTest(fresh_reply=fresh_reply):
                r, log = self._run(f"""shift 2
case "$*" in
  "get nodes -o json") printf '%s\\n' '{{"items":[{{"metadata":{{"name":"prod","labels":{{"node-role.kubernetes.io/control-plane":""}}}}}}]}}' ;;
  "get node prod -o json") printf '%s\\n' '{fresh_reply}' ;;
  "label node "*) printf '%s\\n' "$*" >> "$LABEL_LOG" ;;
  *) exit 1 ;;
esac""", "prod")
                self.assertEqual(r.returncode, 1)
                self.assertNotIn("AttributeError", r.stderr)
                self.assertIn("could not re-read node", r.stderr)
                self.assertEqual(log, [])

    def test_empty_arg_uses_default_profile(self):
        r, log = self._run(r"""printf '%s\n' "$*" >> "$LABEL_LOG"
echo '{"items":[{"metadata":{"name":"n1","labels":{"node-role":"worker"}}}]}'""", "", extra_env={"DEFAULT_MINIKUBE_PROFILE": "staging"})
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(log, ["--context staging get nodes -o json"])

    def test_unreachable_empty_and_invalid_json_fail(self):
        for body, needle in (
            ("exit 1", "not reachable"),
            ("""printf '{"items":[]}'""", "no nodes found"),
            ("printf ''", "could not parse nodes"),
            ("printf 'not-json'", "could not parse nodes"),
            ("printf '{}'", "could not parse nodes"),
            ("""printf '{"items":[{}]}'""", "could not parse nodes"),
        ):
            with self.subTest(body=body):
                r, _ = self._run(body, "prod")
                self.assertEqual(r.returncode, 1)
                self.assertIn(needle, r.stderr)


if __name__ == "__main__":
    unittest.main()
