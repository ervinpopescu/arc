#!/usr/bin/env python3
"""Heal Minikube nodes that lost their IPv4 default route."""

import datetime, os, sys, time, common

_ROUTE_CMD = 'out=$(ip -4 route show default) && if [ -n "$out" ]; then echo present; else echo absent; fi'


def _route_ok(profile, node, env):
    r = common.ssh(profile, node, _ROUTE_CMD, "15s", env)
    if r.returncode != 0:
        return 2
    val = r.stdout.strip()
    return 0 if val == "present" else (1 if val == "absent" else 2)


def _valid_calico(pod, node):
    meta, spec, st = pod.get("metadata"), pod.get("spec"), pod.get("status")
    if not (isinstance(meta, dict) and isinstance(spec, dict) and isinstance(st, dict)):
        return False
    labels, conds = meta.get("labels"), st.get("conditions")
    if not (
        isinstance(meta.get("name"), str) and bool(meta["name"])
        and meta.get("namespace") == "kube-system"
        and isinstance(labels, dict) and labels.get("k8s-app") == "calico-node"
        and spec.get("nodeName") == node
        and isinstance(conds, list)
    ):
        return False
    ready = []
    for c in conds:
        if not (isinstance(c, dict) and isinstance(c.get("type"), str) and bool(c["type"]) and c.get("status") in ("True", "False", "Unknown")):
            return False
        if c["type"] == "Ready":
            ready.append(c["status"])
    return len(ready) <= 1


def _creating(pod):
    st = pod.get("status") or {}
    return any(
        ((cs.get("state") or {}).get("waiting") or {}).get("reason") == "ContainerCreating"
        for k in ("containerStatuses", "initContainerStatuses") for cs in (st.get(k) or [])
    )


def main(argv=None):
    args = sys.argv[1:] if argv is None else argv
    defaults = args[0] if args else os.path.join(os.path.dirname(os.path.abspath(__file__)), "../../runners/qtile/defaults.sh")
    env = dict(os.environ)
    if not common.source_defaults(defaults, env):
        return 1
    common.default_minikube_home(env)

    profile = env.get("DEFAULT_MINIKUBE_PROFILE") or "prod"
    lock_dir = env.get("XDG_RUNTIME_DIR") or env.get("TMPDIR") or "/tmp"
    lock = common.acquire_lock(os.path.join(lock_dir, f"minikube-heal-{profile}.lock"))
    if lock is None:
        return 0
    try:
        dry_run = env.get("DRY_RUN", "0") == "1"
        mk_to = env.get("MINIKUBE_COMMAND_TIMEOUT") or "30s"
        k8s_to = env.get("KUBECTL_COMMAND_TIMEOUT") or "30s"
        verify_s = int(env.get("NETWORK_VERIFY_TIMEOUT_SECONDS") or "60")

        for attempt in range(1, 4):
            rc, entries, err = common.minikube_status(profile, mk_to, env)
            if rc == 0:
                break
            if attempt < 3:
                time.sleep(1)
        if rc != 0:
            print(f"Could not determine Minikube profile '{profile}' status (exit {rc}); skipping node healing.", flush=True)
            return 0
        if entries is None:
            common.eprint(f"ERROR: could not parse Minikube profile '{profile}' status: {err}")
            return 1
        nodes = [e["Name"] for e in entries if e["Host"] == "Running"]
        if not nodes:
            print(f"Minikube profile '{profile}' is not running; skipping node healing.", flush=True)
            return 0
        for e in entries:
            if e["Host"] != "Running":
                print(f"Node {e['Name']} host state is {e['Host']} (not Running); skipping.", flush=True)

        status = 0
        for node in nodes:
            if common.ssh(profile, node, "true", "15s", env).returncode != 0:
                print(f"Node {node} unreachable, skipping.", flush=True)
                continue
            rchk = _route_ok(profile, node, env)
            if rchk == 0:
                continue
            if rchk == 2:
                print(f"Node {node} became unreachable or returned invalid route output, skipping.", flush=True)
                continue

            print(f"Node {node} has no IPv4 default route.", flush=True)
            if dry_run:
                print(f"DRY_RUN: would restart systemd-networkd on {node}.", flush=True)
                continue
            if common.ssh(profile, node, "sudo systemctl restart systemd-networkd", "20s", env).returncode != 0:
                common.eprint(f"ERROR: systemd-networkd restart failed on {node}.")
                status = 1
                continue

            restored = unreachable = False
            deadline = time.monotonic() + verify_s
            while time.monotonic() < deadline:
                if common.ssh(profile, node, "true", "15s", env).returncode != 0:
                    unreachable = True
                    break
                rchk = _route_ok(profile, node, env)
                if rchk != 1:
                    restored, unreachable = (rchk == 0), (rchk == 2)
                    break
                if time.monotonic() < deadline:
                    time.sleep(5)
            if unreachable:
                print(f"Node {node} became unreachable during network verification, skipping.", flush=True)
                continue
            if not restored:
                common.eprint(f"ERROR: IPv4 default route was not restored on {node}.")
                status = 1
                continue
            print(f"IPv4 default route restored on {node}.", flush=True)

            calico, _, cerr = common.get_json(
                ["kubectl", "--context", profile, "get", "pods", "-n", "kube-system", "-l", "k8s-app=calico-node", "--field-selector", f"spec.nodeName={node}", "-o", "json"],
                k8s_to, env,
            )
            if calico is None:
                if cerr.startswith("parse:"):
                    common.eprint(f"Could not parse calico-node data on {node}; healer failed.")
                    status = 1
                else:
                    print(f"Could not inspect calico-node on {node}; skipping Calico restart.", flush=True)
                continue
            if not common.validate_items(calico["items"], lambda p: _valid_calico(p, node)):
                common.eprint(f"Could not parse calico-node data on {node}; healer failed.")
                status = 1
                continue
            for pod in calico["items"]:
                name = pod["metadata"]["name"]
                if [c["status"] for c in pod["status"]["conditions"] if c["type"] == "Ready"] != ["False"]:
                    continue
                print(f"Calico pod {name} on {node} is not Ready.", flush=True)
                print(f"Deleting Calico pod {name} on {node} to restart it immediately.", flush=True)
                if common.run_cmd(["kubectl", "--context", profile, "delete", "pod", "-n", "kube-system", name], k8s_to, env).returncode != 0:
                    if common.run_cmd(["kubectl", "--context", profile, "version", f"--request-timeout={k8s_to}"], k8s_to, env).returncode == 0:
                        common.eprint(f"ERROR: could not delete Calico pod {name} on {node}.")
                        status = 1
                    else:
                        common.eprint(f"WARNING: Kubernetes API is unreachable after Calico pod deletion failed on {node}; skipping.")

        # Report stuck pods with sandbox failures but never delete workload pods.
        pods, _, perr = common.get_json(["kubectl", "--context", profile, "get", "pods", "-A", "-o", "json"], k8s_to, env)
        if pods is None:
            if perr.startswith("parse:"):
                common.eprint("Could not parse pod data; healer failed.")
                status = 1
            else:
                print(f"Could not list pods from Minikube profile '{profile}'; skipping sandbox warnings.", flush=True)
            return status
        events, _, eerr = common.get_json(["kubectl", "--context", profile, "get", "events", "-A", "-o", "json"], k8s_to, env)
        if events is None:
            if eerr.startswith("parse:"):
                common.eprint("Could not parse cluster events; healer failed.")
                status = 1
            else:
                print(f"Could not list events from Minikube profile '{profile}'; skipping sandbox warnings.", flush=True)
            return status

        uids = {(e.get("involvedObject") or {}).get("uid") for e in events["items"] if e.get("reason") == "FailedCreatePodSandBox"}
        now = time.time()
        for pod in pods["items"]:
            meta = pod.get("metadata") or {}
            if (pod.get("status") or {}).get("phase") != "Pending" or not _creating(pod) or meta.get("uid") not in uids:
                continue
            ts = meta.get("creationTimestamp")
            try:
                if not ts or now - datetime.datetime.fromisoformat(ts).timestamp() <= 900:
                    continue
            except ValueError:
                common.eprint("Could not parse pod data; healer failed.")
                status = 1
                break
            print(f"WARNING: pod {meta.get('namespace', '')}/{meta.get('name', '')} on {(pod.get('spec') or {}).get('nodeName', '')} has FailedCreatePodSandBox events and is over 15 minutes old.", flush=True)
        return status
    finally:
        lock.close()


if __name__ == "__main__":
    raise SystemExit(main())
