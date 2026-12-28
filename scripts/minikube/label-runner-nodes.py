#!/usr/bin/env python3
"""Ensure Minikube nodes without a node-role label receive one."""

import os, sys, common


def _valid_node(n, expect_name=None, need_rv=False):
    if not isinstance(n, dict):
        return False
    meta = n.get("metadata")
    if not (isinstance(meta, dict) and isinstance(meta.get("name"), str) and bool(meta["name"])):
        return False
    if expect_name is not None and meta["name"] != expect_name:
        return False
    labels = meta.get("labels")
    if labels is not None and not isinstance(labels, dict):
        return False
    if need_rv and not (isinstance(meta.get("resourceVersion"), str) and bool(meta["resourceVersion"])):
        return False
    return True


def _desired_role(labels):
    role = labels.get("node-role") or ""
    if "node-role.kubernetes.io/control-plane" in labels:
        return "system" if role != "system" else None
    return "worker" if role not in ("system", "worker") else None


def main(argv=None):
    args = sys.argv[1:] if argv is None else argv
    root = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
    env = dict(os.environ)
    common.load_env(os.path.join(root, ".env"), env)
    profile = (args[0] if args and args[0] else None) or env.get("DEFAULT_MINIKUBE_PROFILE") or "prod"

    data, _, err = common.get_json(["kubectl", "--context", profile, "get", "nodes", "-o", "json"], env=env)
    if data is None:
        msg = f"could not parse nodes for cluster '{profile}': {err}" if err.startswith("parse:") else f"cluster '{profile}' is not reachable."
        common.eprint(f"ERROR: {msg}")
        return 1
    if not common.validate_items(data["items"], _valid_node):
        common.eprint(f"ERROR: could not parse nodes for cluster '{profile}': invalid node record")
        return 1
    if not data["items"]:
        common.eprint(f"ERROR: no nodes found in cluster '{profile}'.")
        return 1

    for node in data["items"]:
        name = node["metadata"]["name"]
        if _desired_role(node["metadata"].get("labels") or {}) is None:
            continue
        # Re-read the node directly and verify name + resourceVersion before labeling.
        fresh, _, ferr = common.get_json(["kubectl", "--context", profile, "get", "node", name, "-o", "json"], env=env, expect_items=False)
        if fresh is None or not _valid_node(fresh, expect_name=name, need_rv=True):
            common.eprint(f"ERROR: could not re-read node '{name}' in cluster '{profile}': {ferr or 'invalid node record'}")
            return 1
        flabels = fresh["metadata"].get("labels") or {}
        target = _desired_role(flabels)
        if target is None:
            continue
        cmd = ["kubectl", "--context", profile, "label", "node", name, f"node-role={target}", f"--resource-version={fresh['metadata']['resourceVersion']}"]
        if "node-role" in flabels:
            cmd.append("--overwrite")
        r = common.run_cmd(cmd, env=env)
        if r.stdout:
            print(r.stdout, end="", flush=True)
        if r.returncode != 0:
            if r.stderr:
                common.eprint(r.stderr.rstrip("\n"))
            return r.returncode
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
