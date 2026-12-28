"""Shared stdlib helpers for Minikube node scripts."""

import fcntl, json, os, posixpath, re, signal, subprocess, sys

_DUR = {"": 1.0, "s": 1.0, "m": 60.0, "h": 3600.0}
_ENV_RE = re.compile(r"^\s*(?:export\s+)?([A-Za-z_]\w*)=(.*)$")
_BASH_INTERNAL = ("PWD", "OLDPWD", "SHLVL", "_")


def load_env(path, env):
    if not os.path.isfile(path):
        return
    with open(path, encoding="utf-8") as fh:
        for line in fh:
            m = _ENV_RE.match(line.rstrip("\r\n"))
            if not m:
                continue
            k, v = m.group(1), m.group(2)
            if len(v) >= 2 and v[0] == v[-1] and v[0] in ("'", '"'):
                v = v[1:-1]
            if not env.get(k):
                env[k] = v


def source_defaults(path, env):
    if not os.path.isfile(path):
        eprint(f"ERROR: defaults file not found: {path}")
        return False
    marker = f"__DEFAULTS_DONE_{os.getpid()}_{os.urandom(8).hex()}__"
    r = run_cmd(
        ["bash", "-c", 'set -euo pipefail; set -a; . "$1" >/dev/null; printf "%s\\0" "$2"; env -0', "_", os.path.abspath(path), marker],
        env=env, text=False,
    )
    prefix = marker.encode("ascii") + b"\0"
    if r.returncode != 0 or not r.stdout.startswith(prefix):
        stderr_txt = r.stderr.decode("utf-8", "replace").strip()
        detail = stderr_txt or (f"exit {r.returncode}" if r.returncode != 0 else "defaults file exited early")
        eprint(f"ERROR: failed to load defaults file {path}: {detail}")
        return False
    loaded = {}
    for entry in r.stdout[len(prefix):].split(b"\0"):
        if b"=" in entry:
            k, v = entry.split(b"=", 1)
            loaded[os.fsdecode(k)] = os.fsdecode(v)
    # Bash injects PWD/OLDPWD/SHLVL/_ on startup; keep caller values unless unset (bash always overwrites _).
    preserved = {k: env[k] for k in _BASH_INTERNAL if k in env and (k == "_" or k in loaded)}
    for k in _BASH_INTERNAL:
        loaded.pop(k, None)
    env.clear()
    env.update(loaded)
    env.update(preserved)
    return True


def default_minikube_home(env):
    if not env.get("MINIKUBE_HOME"):
        xdg = env.get("XDG_DATA_HOME") or os.path.join(env.get("HOME", ""), ".local", "share")
        env["MINIKUBE_HOME"] = os.path.join(xdg, "minikube")


def acquire_lock(path):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    fh = open(path, "a+", encoding="utf-8")
    try:
        fcntl.flock(fh.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        fh.close()
        return None
    return fh


def run_cmd(args, timeout=None, env=None, strip_cr=False, text=True):
    secs = None
    if timeout is not None:
        m = re.match(r"^(\d+(?:\.\d+)?)([smh]?)$", str(timeout).strip())
        if not m:
            raise ValueError(f"Invalid timeout: {timeout!r}")
        secs = float(m.group(1)) * _DUR[m.group(2)]
    kw = {"text": True, "encoding": "utf-8", "errors": "replace"} if text else {"text": False}
    p = subprocess.Popen(
        args, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        env=env, start_new_session=True, **kw,
    )
    try:
        out, err = p.communicate(timeout=secs)
        rc = p.returncode
    except subprocess.TimeoutExpired:
        for sig in (signal.SIGTERM, signal.SIGKILL):
            try:
                os.killpg(p.pid, sig)
            except ProcessLookupError:
                break
            try:
                p.wait(timeout=1.0)
            except subprocess.TimeoutExpired:
                pass
        p.wait()
        out, err, rc = (("", "command timed out") if text else (b"", b"command timed out")) + (124,)
    # Discard stdout on any failed or late command so partial output is never trusted.
    if rc != 0:
        out = "" if text else b""
    if strip_cr:
        cr, empty = ("\r", "") if text else (b"\r", b"")
        out, err = out.replace(cr, empty), err.replace(cr, empty)
    return subprocess.CompletedProcess(args, rc, out, err)


def validate_items(items, check):
    return isinstance(items, list) and all(isinstance(x, dict) and check(x) for x in items)


def get_json(args, timeout="30s", env=None, expect_items=True):
    r = run_cmd(args, timeout=timeout, env=env)
    if r.returncode != 0:
        return None, r.returncode, r.stderr.strip() or f"exit {r.returncode}"
    try:
        data = json.loads(r.stdout) if r.stdout.strip() else None
    except json.JSONDecodeError as exc:
        return None, 1, f"parse: invalid JSON: {exc}"
    if data is None:
        return None, 1, "parse: empty JSON response"
    if expect_items and (not isinstance(data, dict) or not isinstance(data.get("items"), list)):
        return None, 1, "parse: missing 'items' list in JSON"
    return data, 0, ""


def minikube_status(profile, timeout="30s", env=None):
    data, rc, err = get_json(
        ["minikube", "status", "-p", profile, "-o", "json"],
        timeout=timeout, env=env, expect_items=False,
    )
    if rc != 0:
        return (0, None, err) if err.startswith("parse:") else (rc, None, err)
    entries = [data] if isinstance(data, dict) else data
    ok = bool(entries) and validate_items(
        entries, lambda e: isinstance(e.get("Name"), str) and bool(e["Name"]) and isinstance(e.get("Host"), str) and bool(e["Host"])
    )
    return (0, entries, "") if ok else (0, None, "parse: malformed node list from minikube status")


def ssh(profile, node, cmd, timeout="30s", env=None):
    return run_cmd(["minikube", "ssh", "-p", profile, "-n", node, "--", cmd], timeout, env, strip_cr=True)


def norm_path(p):
    return posixpath.normpath("/" + p.lstrip("/")) if p.startswith("/") else posixpath.normpath(p)


def eprint(msg):
    print(msg, file=sys.stderr, flush=True)
