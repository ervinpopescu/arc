#!/usr/bin/env python3
"""Clean up orphaned runner work dirs and unused images on Minikube nodes."""

import argparse, fnmatch, os, re, shlex, time, common

_PATH_RE = re.compile(r"^/[A-Za-z0-9._/-]+$")
_NONNEG_RE = re.compile(r"^[0-9]+$")
_POS_RE = re.compile(r"^[1-9][0-9]*$")
_REL_RE = re.compile(r"^([A-Za-z0-9._-]+)/([A-Za-z0-9._-]+)$")
_NODE_RE = re.compile(r"^[A-Za-z0-9._-]+$")
_DEV_INO_RE = re.compile(r"^[0-9]+:[0-9]+$")
_ALIASES = ("/mnt/vda1/hostpath-provisioner", "/tmp/hostpath-provisioner")
_PV_META_SPEC = {
    "capacity", "accessModes", "claimRef", "persistentVolumeReclaimPolicy",
    "storageClassName", "mountOptions", "volumeMode", "nodeAffinity",
    "volumeAttributesClassName",
}
# Required top-level fields per Kubernetes core/v1 volume source.
# Deeper optional fields (readOnly, fsType, projected sources/items, mount
# options, etc.) trust Kubernetes API validation.
_COMMON_SOURCE_FIELDS = {
    "awsElasticBlockStore": {"volumeID": "str"},
    "azureDisk": {"diskName": "str", "diskURI": "str"},
    "azureFile": {"secretName": "str", "shareName": "str"},
    "cephfs": {"monitors": "strs"},
    "cinder": {"volumeID": "str"},
    "csi": {"driver": "str"},
    "fc": (),
    "flexVolume": {"driver": "str"},
    "flocker": (),
    "gcePersistentDisk": {"pdName": "str"},
    "glusterfs": {"endpoints": "str", "path": "str"},
    "hostPath": {"path": "abs"},
    "iscsi": {"targetPortal": "str", "iqn": "str", "lun": "uint"},
    "nfs": {"server": "str", "path": "str"},
    "photonPersistentDisk": {"pdID": "str"},
    "portworxVolume": {"volumeID": "str"},
    "quobyte": {"registry": "str", "volume": "str"},
    "rbd": {"monitors": "strs", "image": "str"},
    "scaleIO": {"gateway": "str", "system": "str", "volumeName": "str"},
    "storageos": {"volumeName": "str"},
    "vsphereVolume": {"volumePath": "str"},
}
_PV_SOURCE_FIELDS = {
    **_COMMON_SOURCE_FIELDS,
    "csi": {"driver": "str", "volumeHandle": "str"},
    "local": {"path": "abs"},
}
_POD_SOURCE_FIELDS = {
    **_COMMON_SOURCE_FIELDS,
    "configMap": {"name": "str"},
    "downwardAPI": {},
    "emptyDir": {},
    "ephemeral": {"volumeClaimTemplate": "vct"},
    "gitRepo": {"repository": "str"},
    "image": {"reference": "str"},
    "persistentVolumeClaim": {"claimName": "str"},
    "projected": {},
    "secret": {"secretName": "str"},
}
_NODE_ANC_HELPER = (
    '_anc_ids() { '
    'local a=$1 ai out=""; '
    'while [ "$a" != "/" ]; do '
    'a=${a%/*}; [ -n "$a" ] || a=/; '
    'ai=$(sudo stat -c "%d:%i" -- "$a" 2>/dev/null) || return 1; '
    '[[ "$ai" =~ ^[0-9]+:[0-9]+$ ]] || return 1; '
    'out=${out:+$out,}$ai; '
    'done; printf "%s" "$out"; }; '
)
_NODE_ENOENT_HELPER = (
    '_is_enoent() { '
    'local rc=$1 err=$2 re="^([^[:space:]:]*/)?stat: (cannot statx?|can\'t stat) .*: No such file or directory$"; '
    '[ "$rc" -eq 1 ] && [[ "$err" != *$\'\\n\'* ]] && [[ "$err" =~ $re ]]; }; '
)
_NODE_DEV_HELPER = (
    '_dev_mm() { '
    'local d=$1; [[ "$d" =~ ^[0-9]+$ ]] || return 1; '
    'printf "%d:%d" "$(( ((d >> 8) & 4095) | ((d >> 32) & ~4095) ))" "$(( (d & 255) | ((d >> 12) & ~255) ))"; }; '
)
_MOUNT_AWK = (
    r'function u(s, o,i,c,k){o="";for(i=1;i<=length(s);i++){c=substr(s,i,1);'
    r'if(c=="\\"&&i+3<=length(s)){k=substr(s,i+1,3);'
    r'if(k=="040"){o=o" ";i+=3;continue}'
    r'if(k=="011"){o=o"\t";i+=3;continue}'
    r'if(k=="012"){o=o"\n";i+=3;continue}'
    r'if(k=="134"){o=o"\\";i+=3;continue}}o=o c}return o}'
    r'BEGIN{p=ENVIRON["P"];while(length(p)>1&&substr(p,length(p),1)=="/")p=substr(p,1,length(p)-1);b=-1;bad=0;n=0}'
    r'{n++;sep=0;for(i=7;i<=NF;i++)if($i=="-"){sep=i;break}'
    r'if(!sep||NF<sep+3||$1!~/^[0-9]+$/||$2!~/^[0-9]+$/||$3!~/^[0-9]+:[0-9]+$/||$4==""||$5!~/^\//||$6!~/^(rw|ro)(,|$)/||$(sep+1)==""||$(sep+2)==""||$(sep+3)!~/^(rw|ro)(,|$)/){bad=1;exit 1}'
    r'r=u($4);m=u($5);ns=($(sep+1)=="nsfs"&&$4~/^[a-z]+:\[[0-9]+\]$/);'
    r'if((!ns&&($4!~/^\//||r!~/^\//))||m!~/^\//||r~/[\t\n]/||m~/[\t\n]/){bad=1;exit 1}'
    r'while(length(m)>1&&substr(m,length(m),1)=="/")m=substr(m,1,length(m)-1);'
    r'while(length(r)>1&&substr(r,length(r),1)=="/")r=substr(r,1,length(r)-1);'
    r'mpid[n]=$2;mdev[n]=$3;mroot[n]=r;mmp[n]=m;id_idx[$1]=n;'
    r'if(p!=""&&(m=="/"||p==m||substr(p,1,length(m)+1)==m"/")){l=length(m);if(l>=b){b=l;bmm=$3;br=r;bm=m}}}'
    r'END{if(bad||!n)exit 1;if(p=="")exit 0;'
    r'if(b<0||br!~/^\//||br~/[\t\n]/||br~/^\/\/deleted($|\/)/||br~/\/\/deleted$/)exit 1;'
    r'suf=(bm=="/")?(p=="/"?"":p):substr(p,length(bm)+1);'
    r'bk=(br=="/")?(suf==""?"/":suf):br suf;'
    r'if(bk~/[\t\n]/||bk!~/^\//)exit 1;nest=0;'
    r'for(j=1;j<=n;j++){mj=mmp[j];'
    r'if(p=="/"?(mj!="/"):(mj==p||substr(mj,1,length(p)+1)==p"/")){nest=1;break}'
    r'pi=id_idx[mpid[j]];if(pi&&mdev[pi]==bmm&&mroot[pi]~/^\//&&mroot[pi]!~/^\/\/deleted($|\/)/&&mroot[pi]!~/\/\/deleted$/){pm=mmp[pi];'
    r'if(pm=="/"||mj==pm||substr(mj,1,length(pm)+1)==pm"/"){psuf=(pm=="/")?(mj=="/"?"":mj):substr(mj,length(pm)+1);'
    r'pbk=(mroot[pi]=="/")?(psuf==""?"/":psuf):mroot[pi] psuf;'
    r'if(bk=="/"?(pbk!="/"):(pbk==bk||substr(pbk,1,length(bk)+1)==bk"/")){nest=1;break}}}}'
    r'printf "%s\t%s\t%d",bmm,bk,nest}'
)
_NODE_MOUNT_HELPER = f'_mount_back() {{ P="$1" awk {shlex.quote(_MOUNT_AWK)} <<<"$_mi"; }}; '


def _alias_paths(path):
    n = common.norm_path(path)
    out = {n}
    for a in _ALIASES:
        if n == a:
            out |= set(_ALIASES)
        elif n.startswith(a + "/"):
            rel = n[len(a) + 1:]
            out |= {common.norm_path(f"{b}/{rel}") for b in _ALIASES}
    return out


def _valid_field(val, kind):
    if kind == "str":
        return isinstance(val, str) and bool(val)
    if kind == "abs":
        return isinstance(val, str) and val.startswith("/")
    if kind == "strs":
        return isinstance(val, list) and bool(val) and all(isinstance(x, str) and bool(x) for x in val)
    if kind == "uint":
        return isinstance(val, int) and not isinstance(val, bool) and val >= 0
    if kind == "vct":
        return isinstance(val, dict) and isinstance(val.get("spec"), dict)
    return False


def _valid_source(k, val, schema):
    if k not in schema or not isinstance(val, dict):
        return False
    if k == "fc":
        return (_valid_field(val.get("targetWWNs"), "strs") and _valid_field(val.get("lun"), "uint")) or _valid_field(val.get("wwids"), "strs")
    if k == "flocker":
        return _valid_field(val.get("datasetName"), "str") or _valid_field(val.get("datasetUUID"), "str")
    return all(_valid_field(val.get(f), t) for f, t in schema[k].items())


def _valid_pv(it):
    m, s = it.get("metadata"), it.get("spec")
    if not (isinstance(m, dict) and isinstance(m.get("name"), str) and m["name"] and isinstance(s, dict)):
        return False
    c = s.get("claimRef")
    if c is not None and not (isinstance(c, dict) and isinstance(c.get("namespace"), str) and c["namespace"] and isinstance(c.get("name"), str) and c["name"]):
        return False
    srcs = [k for k in s if k not in _PV_META_SPEC]
    return len(srcs) == 1 and _valid_source(srcs[0], s[srcs[0]], _PV_SOURCE_FIELDS)


def _valid_pvc(it):
    m = it.get("metadata")
    return isinstance(m, dict) and isinstance(m.get("namespace"), str) and bool(m["namespace"]) and isinstance(m.get("name"), str) and bool(m["name"])


def _valid_pod(it):
    if not (_valid_pvc(it) and isinstance(it.get("spec"), dict)):
        return False
    vols = it["spec"].get("volumes")
    if vols is None:
        return True
    if not isinstance(vols, list):
        return False
    for v in vols:
        if not (isinstance(v, dict) and isinstance(v.get("name"), str) and bool(v["name"])):
            return False
        srcs = [k for k in v if k != "name"]
        if len(srcs) != 1 or not _valid_source(srcs[0], v[srcs[0]], _POD_SOURCE_FIELDS):
            return False
    return True


def _valid_ready_node(n):
    meta, st = n.get("metadata"), n.get("status")
    conds = st.get("conditions") if isinstance(st, dict) else None
    if not (isinstance(meta, dict) and isinstance(meta.get("name"), str) and _NODE_RE.match(meta["name"]) and isinstance(conds, list)):
        return False
    ready = []
    for c in conds:
        if not (isinstance(c, dict) and isinstance(c.get("type"), str) and bool(c["type"]) and c.get("status") in ("True", "False", "Unknown")):
            return False
        if c["type"] == "Ready":
            ready.append(c["status"])
    return ready == ["True"]


def _fetch_refs(profile, k8s_to, env):
    pv, _, e1 = common.get_json(["kubectl", "--context", profile, "get", "pv", "-o", "json"], k8s_to, env)
    pvc, _, e2 = common.get_json(["kubectl", "--context", profile, "get", "pvc", "-A", "-o", "json"], k8s_to, env) if pv else (None, 1, "")
    pods, _, e3 = common.get_json(["kubectl", "--context", profile, "get", "pods", "-A", "-o", "json"], k8s_to, env) if pvc else (None, 1, "")
    for d, err in ((pv, e1), (pvc, e2), (pods, e3)):
        if d is None:
            return None, ("parse" if err.startswith("parse:") else "api"), err
    if not (common.validate_items(pv["items"], _valid_pv) and common.validate_items(pvc["items"], _valid_pvc) and common.validate_items(pods["items"], _valid_pod)):
        return None, "parse", "invalid PV, PVC, or pod record"
    pv_p, pv_c, other_p, other_c = set(), set(), set(), set()
    for it in pv["items"]:
        s = it["spec"]
        for k in ("hostPath", "local"):
            if s.get(k):
                pv_p |= _alias_paths(s[k]["path"])
        if s.get("claimRef"):
            pv_c.add(f"{s['claimRef']['namespace']}/{s['claimRef']['name']}")
    for it in pvc["items"]:
        other_c.add(f"{it['metadata']['namespace']}/{it['metadata']['name']}")
    for pod in pods["items"]:
        ns, pname = pod["metadata"]["namespace"], pod["metadata"]["name"]
        for v in pod["spec"].get("volumes") or []:
            if "persistentVolumeClaim" in v:
                other_c.add(f"{ns}/{v['persistentVolumeClaim']['claimName']}")
            elif "hostPath" in v:
                other_p |= _alias_paths(v["hostPath"]["path"])
            elif "ephemeral" in v:
                other_c.add(f"{ns}/{pname}-{v['name']}")
    return (pv["items"], pv_p, pv_c, other_p, other_c), "", ""


def _path_overlaps(a, b):
    if not a or not b:
        return False
    return a == b or b.startswith(a.rstrip("/") + "/") or a.startswith(b.rstrip("/") + "/")


def _protected(path, rel, paths, claims):
    return rel in claims or any(_path_overlaps(ap, ref) for ap in _alias_paths(path) for ref in paths)


def _id_protected(rp, dev_ino, anc_ids, cand_mm, cand_back, real_set, dir_set, id_set, dir_id_set, back_set, back_dir_set):
    if dev_ino and dev_ino in id_set:
        return True
    if any(aid in dir_id_set for aid in anc_ids):
        return True
    if rp:
        pfx = rp.rstrip("/") + "/"
        if any(rr == rp or rr.startswith(pfx) for rr in real_set):
            return True
        if any(rp.startswith(rr.rstrip("/") + "/") for rr in dir_set):
            return True
    if cand_mm and cand_back:
        bpfx = cand_back.rstrip("/") + "/"
        if any(mm == cand_mm and (rb == cand_back or rb.startswith(bpfx)) for mm, rb in back_set):
            return True
        if any(mm == cand_mm and cand_back.startswith(rb.rstrip("/") + "/") for mm, rb in back_dir_set):
            return True
    return False


def _resolve_node_refs(profile, node, paths, timeout, env):
    if not paths:
        return set(), set(), set(), set(), set(), set(), set()
    sorted_paths = sorted(paths)
    quoted = " ".join(shlex.quote(p) for p in sorted_paths)
    script = (
        f"set -euo pipefail; {_NODE_ANC_HELPER}{_NODE_ENOENT_HELPER}{_NODE_DEV_HELPER}{_NODE_MOUNT_HELPER}"
        '_mi=$(sudo cat /proc/self/mountinfo 2>/dev/null) || exit 1; [ -n "$_mi" ] || exit 1; _mount_back "" >/dev/null || exit 1; '
        f"for r in {quoted}; do "
        'rc=0; st=$(sudo env LC_ALL=C stat -L -c "%F:%d:%i" -- "$r" 2>&1) || rc=$?; '
        'if [ "$rc" -eq 0 ]; then '
        '[[ "$st" != *$\'\\n\'* && "$st" =~ ^(.+):([0-9]+):([0-9]+)$ ]] || exit 1; '
        'ft=${BASH_REMATCH[1]}; dev=${BASH_REMATCH[2]}; ri="${dev}:${BASH_REMATCH[3]}"; '
        'if [ "$ft" = "directory" ]; then kind=D; else kind=F; fi; '
        'rr=$(sudo realpath -e -- "$r") || exit 1; '
        'ancs=$(_anc_ids "$rr") || exit 1; '
        'mb=$(_mount_back "$rr") || exit 1; IFS=$\'\\t\' read -r rmm rback _rnest <<<"$mb"; '
        'smm=$(_dev_mm "$dev") || exit 1; '
        'printf "%s\\t%s\\t%s\\t%s\\t%s\\t%s\\t%s\\n" "$kind" "$rr" "$ri" "$ancs" "$smm" "$rmm" "$rback"; '
        'else '
        '_is_enoent "$rc" "$st" || exit 1; '
        'rc=0; lst=$(sudo env LC_ALL=C stat -c "%F" -- "$r" 2>&1) || rc=$?; '
        'if [ "$rc" -eq 0 ]; then '
        '[ "$lst" = "symbolic link" ] || exit 1; '
        'rr=$(sudo realpath -m -- "$r") || exit 1; '
        'mb=$(_mount_back "$rr") || exit 1; IFS=$\'\\t\' read -r rmm rback _rnest <<<"$mb"; '
        'printf "L\\t%s\\t%s\\t%s\\n" "$rr" "$rmm" "$rback"; '
        'else '
        '_is_enoent "$rc" "$lst" || exit 1; '
        'rr=$(sudo realpath -m -- "$r") || exit 1; '
        'mb=$(_mount_back "$rr") || exit 1; IFS=$\'\\t\' read -r rmm rback _rnest <<<"$mb"; '
        'printf "A\\t%s\\t%s\\t%s\\n" "$rr" "$rmm" "$rback"; '
        'fi; fi; done'
    )
    r = common.ssh(profile, node, script, timeout, env)
    if r.returncode != 0:
        return None
    lines = r.stdout.splitlines()
    if len(lines) != len(sorted_paths):
        return None
    reals, dirs, ids, dir_ids, backs, back_dirs, bad_mms = set(), set(), set(), set(), set(), set(), set()
    for line in lines:
        t = line.split("\t")
        if t[0] in ("D", "F") and len(t) == 7 and t[1].startswith("/") and _DEV_INO_RE.match(t[2]) and _DEV_INO_RE.match(t[4]) and _DEV_INO_RE.match(t[5]) and t[6].startswith("/"):
            ancs = [a for a in t[3].split(",") if a]
            if (t[1] == "/" and ancs) or (t[1] != "/" and (not ancs or not all(_DEV_INO_RE.match(a) for a in ancs))):
                return None
            reals.add(t[1]); ids.add(t[2]); ids.update(ancs); backs.add((t[5], t[6]))
            if t[4] != t[5]:
                bad_mms.add(t[4]); bad_mms.add(t[5])
            if t[0] == "D":
                dirs.add(t[1]); dir_ids.add(t[2]); back_dirs.add((t[5], t[6]))
        elif t[0] == "L" and len(t) == 4 and t[1].startswith("/") and _DEV_INO_RE.match(t[2]) and t[3].startswith("/"):
            reals.add(t[1]); backs.add((t[2], t[3]))
        elif t[0] == "A" and len(t) == 4 and t[1].startswith("/") and _DEV_INO_RE.match(t[2]) and t[3].startswith("/"):
            backs.add((t[2], t[3]))
        else:
            return None
    return reals, dirs, ids, dir_ids, backs, back_dirs, bad_mms


def _node_disk(profile, node, disk_path, timeout, env):
    r = common.ssh(profile, node, f"df -P {shlex.quote(disk_path)} | awk 'NR == 2 {{ print int($5), $3 }}'", timeout, env)
    parts = r.stdout.split() if r.returncode == 0 else []
    try:
        return (int(parts[0]), int(parts[1])) if len(parts) >= 2 else None
    except ValueError:
        return None


def _fmt_age(secs):
    s = max(0, int(secs))
    d, r = divmod(s, 86400)
    h, r = divmod(r, 3600)
    m, s = divmod(r, 60)
    return f"{d}d{h}h" if d else (f"{h}h{m}m" if h else (f"{m}m{s}s" if m else f"{s}s"))


def _list_leaked_volumes(profile, nodes, root, batch_size, node_to, measure_to, k8s_to, env):
    r1, _, err = _fetch_refs(profile, k8s_to, env)
    if r1 is None:
        common.eprint(f"ERROR: could not list cluster refs before scan for '{profile}': {err}")
        return 1
    _, p1, c1, op1, oc1 = r1
    prefix, rows = root.rstrip("/") + "/", []
    for node in nodes:
        if common.ssh(profile, node, "true", "15s", env).returncode != 0:
            rows.append((node, root, "", "unknown", None, None, "node unreachable", "", "", (), "", ""))
            continue
        fr = common.ssh(profile, node, f"nice -n 19 ionice -c3 sudo find {shlex.quote(root)} -mindepth 2 -maxdepth 2 -type d", node_to, env)
        if fr.returncode != 0:
            rows.append((node, root, "", "unknown", None, None, f"find failed (exit {fr.returncode})", "", "", (), "", ""))
            continue
        if fr.stderr:
            stripped = fr.stderr.strip()
            msg = stripped.splitlines()[0] if stripped else "non-empty stderr"
            rows.append((node, root, "", "unknown", None, None, f"find reported errors: {msg}", "", "", (), "", ""))
            continue
        todo = []
        for raw in fr.stdout.splitlines():
            if not raw:
                continue
            p = common.norm_path(raw)
            rel = p[len(prefix):] if p.startswith(prefix) else ""
            m = _REL_RE.match(rel)
            if not m or m.group(1) in (".", ".."):
                rows.append((node, p, rel, "unknown", None, None, "unexpected directory layout", "", "", (), "", ""))
            elif not _protected(p, rel, p1, c1):
                todo.append((p, rel))
        for i in range(0, len(todo), batch_size):
            batch = todo[i : i + batch_size]
            quoted = " ".join(shlex.quote(p) for p, _ in batch)
            script = (
                f"{_NODE_ANC_HELPER}{_NODE_DEV_HELPER}{_NODE_MOUNT_HELPER}"
                f"for p in {quoted}; do "
                "st=$(sudo stat -c '%d:%i:%Y:%Z' -- \"$p\" 2>/dev/null) || { printf 'U\\tstat failed\\t%s\\n' \"$p\"; continue; }; "
                "case \"$st\" in ''|*[!0-9:]*) printf 'U\\tstat parse failed\\t%s\\n' \"$p\"; continue;; esac; "
                "IFS=':' read -r d_id ino mt ct _extra <<<\"$st\"; "
                "[ -n \"$d_id\" ] && [ -n \"$ino\" ] && [ -n \"$mt\" ] && [ -n \"$ct\" ] && [ -z \"$_extra\" ] || { printf 'U\\tstat parse failed\\t%s\\n' \"$p\"; continue; }; "
                "id=\"${d_id}:${ino}\"; "
                "rp=$(sudo realpath -e -- \"$p\" 2>/dev/null) || { printf 'U\\trealpath failed\\t%s\\t%s\\n' \"$p\" \"$mt\"; continue; }; "
                "ancs=$(_anc_ids \"$rp\") || { printf 'U\\tancestor stat failed\\t%s\\t%s\\n' \"$p\" \"$mt\"; continue; }; "
                "_mi=$(sudo cat /proc/self/mountinfo 2>/dev/null) || _mi=\"\"; "
                "[ -n \"$_mi\" ] || { printf 'U\\tmountinfo failed\\t%s\\t%s\\n' \"$p\" \"$mt\"; continue; }; "
                "mb=$(_mount_back \"$rp\" 2>/dev/null) || { printf 'U\\tmountinfo failed\\t%s\\t%s\\n' \"$p\" \"$mt\"; continue; }; "
                "IFS=$'\\t' read -r cmm cback cnest <<<\"$mb\"; "
                "csmm=$(_dev_mm \"$d_id\") || { printf 'U\\tmount device parse failed\\t%s\\t%s\\n' \"$p\" \"$mt\"; continue; }; "
                "[ \"$csmm\" = \"$cmm\" ] || { printf 'U\\tmount device mismatch\\t%s\\t%s\\n' \"$p\" \"$mt\"; continue; }; "
                "[ \"$cnest\" = \"0\" ] || { printf 'U\\tcontains nested mount point\\t%s\\t%s\\n' \"$p\" \"$mt\"; continue; }; "
                "du_out=$(sudo ionice -c3 nice -n 19 du -sk -- \"$p\" 2>/dev/null) || { printf 'U\\tunreadable folder or du failed\\t%s\\t%s\\n' \"$p\" \"$mt\"; continue; }; "
                "sz=$(printf '%s\\n' \"$du_out\" | awk 'NR==1{print $1}'); "
                "case \"$sz\" in ''|*[!0-9]*) printf 'U\\tdu parse failed\\t%s\\t%s\\n' \"$p\" \"$mt\"; continue;; esac; "
                "st2=$(sudo stat -c '%d:%i:%Y:%Z' -- \"$p\" 2>/dev/null) || { printf 'U\\tstat failed after du\\t%s\\t%s\\n' \"$p\" \"$mt\"; continue; }; "
                "if [ \"$st2\" != \"$st\" ]; then IFS=':' read -r _ _ mt2 _ _ <<<\"$st2\"; case \"$mt2\" in ''|*[!0-9]*) mt2=\"$mt\";; esac; printf 'U\\tdirectory changed during scan\\t%s\\t%s\\n' \"$p\" \"$mt2\"; continue; fi; "
                "_mi=$(sudo cat /proc/self/mountinfo 2>/dev/null) || _mi=\"\"; "
                "[ -n \"$_mi\" ] || { printf 'U\\tmountinfo failed\\t%s\\t%s\\n' \"$p\" \"$mt\"; continue; }; "
                "mb2=$(_mount_back \"$rp\" 2>/dev/null) || { printf 'U\\tmountinfo failed\\t%s\\t%s\\n' \"$p\" \"$mt\"; continue; }; "
                "IFS=$'\\t' read -r cmm2 cback2 cnest2 <<<\"$mb2\"; "
                "[ \"$cnest2\" = \"0\" ] || { printf 'U\\tcontains nested mount point\\t%s\\t%s\\n' \"$p\" \"$mt\"; continue; }; "
                "[ \"$cmm2\" = \"$cmm\" ] && [ \"$cback2\" = \"$cback\" ] || { printf 'U\\tmount state changed during scan\\t%s\\t%s\\n' \"$p\" \"$mt\"; continue; }; "
                "printf 'O\\t%s\\t%s\\t%s\\t%s\\t%s\\t%s\\t%s\\t%s\\n' \"$p\" \"$mt\" \"$sz\" \"$id\" \"$rp\" \"$ancs\" \"$cmm\" \"$cback\"; done"
            )
            mr = common.ssh(profile, node, script, measure_to, env)
            got = {}
            for line in mr.stdout.splitlines():
                t = line.split("\t")
                if t[0] == "O" and len(t) == 9 and t[2].isdigit() and t[3].isdigit() and _DEV_INO_RE.match(t[4]) and t[5].startswith("/") and _DEV_INO_RE.match(t[7]) and t[8].startswith("/"):
                    ancs = tuple(a for a in t[6].split(",") if a)
                    if (t[5] == "/" and not ancs) or (ancs and all(_DEV_INO_RE.match(a) for a in ancs)):
                        got[t[1]] = ("ok", int(t[2]), int(t[3]), "", t[4], t[5], ancs, t[7], t[8])
                elif t[0] == "U" and len(t) >= 3:
                    got[t[2]] = ("unknown", int(t[3]) if len(t) >= 4 and t[3].isdigit() else None, None, t[1], "", "", (), "", "")
            for p, rel in batch:
                rows.append((node, p, rel, *got.get(p, ("unknown", None, None, f"measurement failed (exit {mr.returncode})" if mr.returncode else "missing measurement output", "", "", (), "", ""))))
    # Re-read refs after slow measurement so newly created PVs, PVCs, or pods are respected.
    r2, _, err2 = _fetch_refs(profile, k8s_to, env)
    if r2 is None:
        common.eprint(f"ERROR: could not re-read PVs after scan for '{profile}': {err2}")
        return 1
    _, p2, c2, op2, oc2 = r2
    all_p, all_c, all_op, all_oc = p1 | p2, c1 | c2, op1 | op2, oc1 | oc2
    node_pv_ids, node_op_ids = {}, {}
    for node in {r[0] for r in rows if r[3] == "ok"}:
        node_pv_ids[node] = _resolve_node_refs(profile, node, all_p, node_to, env)
        node_op_ids[node] = _resolve_node_refs(profile, node, all_op, node_to, env) if node_pv_ids[node] is not None else None
    now, leaked, unknown = time.time(), 0, 0
    for node, p, rel, st, mtime, kb, reason, dev_ino, rp, anc_ids, cand_mm, cand_back in rows:
        if rel and _protected(p, rel, all_p, all_c):
            continue
        if st == "ok":
            pvid = node_pv_ids.get(node)
            opid = node_op_ids.get(node)
            if pvid is None or opid is None:
                st, reason = "unknown", "could not resolve protected paths on node"
            elif cand_mm in pvid[6] or cand_mm in opid[6]:
                st, reason = "unknown", "could not verify mount backing overlap on node"
            elif _id_protected(rp, dev_ino, anc_ids, cand_mm, cand_back, *pvid[:6]):
                continue
            elif mtime is not None and now - mtime < 3600:
                st, reason = "unknown", "younger than 1h"
            elif (rel and _protected(p, rel, all_op, all_oc)) or _id_protected(rp, dev_ino, anc_ids, cand_mm, cand_back, *opid[:6]):
                st, reason = "unknown", "referenced by PVC or pod with no PV"
        sz = f"{kb * 1024} bytes" if kb is not None else "unknown"
        age = _fmt_age(now - mtime) if mtime is not None else "unknown"
        if st == "unknown":
            unknown += 1
            print(f"UNKNOWN\t{node}\t{p}\t{sz}\t{age}\t{reason}", flush=True)
        else:
            leaked += 1
            print(f"LEAKED\t{node}\t{p}\t{sz}\t{age}\tunreferenced at the time of the snapshot", flush=True)
    print(f"SUMMARY: leaked={leaked} unknown={unknown} (report only; nothing deleted)", flush=True)
    return 0


def _delete_batch(profile, node, idx, paths, dry_run, disk_path, node_to, del_to, k8s_to, root, init_paths, init_claims, min_age, env):
    # Measure sizes and capture dev:ino:mtime:ctime BEFORE the final reference check so slow du never widens the delete race window.
    quoted = " ".join(shlex.quote(p) for p in paths)
    m_cmd = (
        f"set -euo pipefail; rr=$(sudo realpath -e -- {shlex.quote(root)}); printf 'R\\t%s\\n' \"$rr\"; "
        f"for p in {quoted}; do "
        '[ ! -L "$p" ] && [ -d "$p" ] || { printf "E\\tnot-dir\\t%s\\n" "$p"; continue; }; '
        'rp=$(sudo realpath -e -- "$p"); id=$(sudo stat -c "%d:%i:%Y:%Z" -- "$p"); '
        'kb=$(sudo du -sk -- "$p" | awk "NR==1{print \\$1}"); '
        'printf "M\\t%s\\t%s\\t%s\\t%s\\n" "$p" "$kb" "$id" "$rp"; done'
    )
    mr = common.ssh(profile, node, m_cmd, del_to, env)
    if mr.returncode != 0:
        common.eprint(f"WARNING: could not measure batch {idx} on {node}; stopping runner work dir cleanup on {node}.")
        return "stop"
    root_real, measured = "", {}
    for line in mr.stdout.splitlines():
        t = line.split("\t")
        if t[0] == "R" and len(t) == 2:
            root_real = t[1]
        elif t[0] == "M" and len(t) == 5 and t[2].isdigit():
            measured[t[1]] = (int(t[2]), t[3], t[4])
    if not root_real:
        common.eprint(f"WARNING: could not measure batch {idx} on {node}; stopping runner work dir cleanup on {node}.")
        return "stop"
    rr_pfx = root_real.rstrip("/") + "/"
    cands = []
    for p in paths:
        if p not in measured:
            continue
        kb, ident, rp = measured[p]
        if not rp.startswith(rr_pfx):
            common.eprint(f"ERROR: refusing to touch '{p}' on {node}; resolved path '{rp}' escapes {root_real}.")
            return "abort"
        cands.append((p, kb, ident))
    if not cands:
        return "ok"

    if not dry_run:
        # Final reference check immediately before deletion; failures abort the node (no rm, no prune, non-zero exit).
        refs, _, err = _fetch_refs(profile, k8s_to, env)
        if refs is None:
            common.eprint(f"ERROR: could not re-read refs before batch {idx} on {node} ({err}); aborting cleanup on {node}.")
            return "abort"
        _, pv_p, pv_c, op, oc = refs
        fresh_paths, fresh_claims = pv_p | op, pv_c | oc
    else:
        fresh_paths, fresh_claims = init_paths, init_claims
    prefix = root.rstrip("/") + "/"
    cands = [(p, kb, ident) for p, kb, ident in cands if not _protected(p, p[len(prefix):], fresh_paths, fresh_claims)]
    if not cands:
        return "ok"

    # Resolve canonical/dev:ino/mount-backing identities on the node and recheck dev:ino:mtime:ctime,
    # minimum age, and nested mount points per path immediately before removing that individual path.
    # Note: hostpath-provisioner has no shared lock protocol with this script, so a sub-second
    # external provisioning race remains if a new PV reuses an existing >6h-old dir after the final snapshot and stat.
    min_age_m = int(min_age)
    min_age_req = (min_age_m * 60 + 1) if min_age_m > 0 else 0
    prot_q = " ".join(shlex.quote(r) for r in sorted(fresh_paths))
    cand_q = " ".join(f"{shlex.quote(p)} {shlex.quote(ident)}" for p, _, ident in cands)
    per_path_action = (
        'printf "OK\\t%s\\n" "$p"'
        if dry_run else
        'sudo ionice -c 3 nice -n 19 rm -rf --one-file-system -- "$p" || { rc=$?; [ "$rc" -eq 42 ] && exit 1 || exit "$rc"; }; '
        'printf "OK\\t%s\\n" "$p"'
    )
    v_cmd = (
        f"set -euo pipefail; {_NODE_ANC_HELPER}{_NODE_ENOENT_HELPER}{_NODE_DEV_HELPER}{_NODE_MOUNT_HELPER}"
        '_mi=$(sudo cat /proc/self/mountinfo 2>/dev/null) || exit 42; [ -n "$_mi" ] || exit 42; _mount_back "" >/dev/null || exit 42; '
        f"root_real=$(sudo realpath -e -- {shlex.quote(root)}) || exit 42; "
        f"declare -A p_real=() p_dir=() p_id=() p_dir_id=() p_back=() p_back_dir=() p_bad_mm=(); for r in {prot_q}; do "
        'rc=0; st=$(sudo env LC_ALL=C stat -L -c "%F:%d:%i" -- "$r" 2>&1) || rc=$?; '
        'if [ "$rc" -eq 0 ]; then '
        '[[ "$st" != *$\'\\n\'* && "$st" =~ ^(.+):([0-9]+):([0-9]+)$ ]] || exit 42; '
        'ft=${BASH_REMATCH[1]}; dev=${BASH_REMATCH[2]}; ri="${dev}:${BASH_REMATCH[3]}"; '
        'rr=$(sudo realpath -e -- "$r") || exit 42; [ -n "$rr" ] || exit 42; '
        'ancs=$(_anc_ids "$rr") || exit 42; '
        'mb=$(_mount_back "$rr") || exit 42; IFS=$\'\\t\' read -r rmm rback _rnest <<<"$mb"; rbk="${rmm}"$\'\\t\'"${rback}"; '
        'rsmm=$(_dev_mm "$dev") || exit 42; '
        'p_real["$rr"]=1; p_id["$ri"]=1; p_back["$rbk"]=1; '
        'if [ "$rsmm" != "$rmm" ]; then p_bad_mm["$rsmm"]=1; p_bad_mm["$rmm"]=1; fi; '
        'if [ "$ft" = "directory" ]; then p_dir["$rr"]=1; p_dir_id["$ri"]=1; p_back_dir["$rbk"]=1; fi; '
        'for _ai in ${ancs//,/ }; do p_id["$_ai"]=1; done; '
        'else '
        '_is_enoent "$rc" "$st" || exit 42; '
        'rc=0; lst=$(sudo env LC_ALL=C stat -c "%F" -- "$r" 2>&1) || rc=$?; '
        'if [ "$rc" -eq 0 ]; then '
        '[ "$lst" = "symbolic link" ] || exit 42; '
        'rr=$(sudo realpath -m -- "$r") || exit 42; [ -n "$rr" ] || exit 42; '
        'mb=$(_mount_back "$rr") || exit 42; IFS=$\'\\t\' read -r rmm rback _rnest <<<"$mb"; p_real["$rr"]=1; p_back["${rmm}"$\'\\t\'"${rback}"]=1; '
        'else '
        '_is_enoent "$rc" "$lst" || exit 42; '
        'rr=$(sudo realpath -m -- "$r") || exit 42; [ -n "$rr" ] || exit 42; '
        'mb=$(_mount_back "$rr") || exit 42; IFS=$\'\\t\' read -r rmm rback _rnest <<<"$mb"; p_back["${rmm}"$\'\\t\'"${rback}"]=1; '
        'fi; fi; done; '
        f"cands=({cand_q}); "
        'for ((i=0; i<${#cands[@]}; i+=2)); do p=${cands[i]}; exp=${cands[i+1]}; '
        'if ! sudo test -d "$p" || sudo test -L "$p"; then continue; fi; '
        'rp=$(sudo realpath -e -- "$p") || exit 42; case "$rp" in "$root_real"/*) ;; *) exit 42;; esac; '
        'cur=$(sudo stat -c "%d:%i:%Y:%Z" -- "$p") || continue; [ "$cur" = "$exp" ] || continue; '
        'now_s=$(date +%s) || exit 42; [[ "$now_s" =~ ^[0-9]+$ ]] || exit 42; '
        f'_ct=${{cur%:*}}; cmtime=${{_ct##*:}}; [[ "$cmtime" =~ ^[0-9]+$ ]] || continue; (( now_s - cmtime >= {min_age_req} )) || continue; '
        'ci=${cur%:*:*}; '
        '_mi=$(sudo cat /proc/self/mountinfo 2>/dev/null) || exit 42; [ -n "$_mi" ] || exit 42; '
        'cmb=$(_mount_back "$rp") || exit 42; IFS=$\'\\t\' read -r cmm cback cnest <<<"$cmb"; '
        'csmm=$(_dev_mm "${ci%%:*}") || exit 42; [ "$csmm" = "$cmm" ] || exit 42; '
        '[ -z "${p_bad_mm[$cmm]:-}" ] || exit 42; '
        'if [ "$cnest" != "0" ]; then printf "SKIP_MOUNT\\t%s\\n" "$p"; continue; fi; '
        'prot=0; if [ -n "${p_id[$ci]:-}" ]; then prot=1; fi; '
        'if [ "$prot" -eq 0 ]; then cancs=$(_anc_ids "$rp") || exit 42; '
        'for _ai in ${cancs//,/ }; do if [ -n "${p_dir_id[$_ai]:-}" ]; then prot=1; break; fi; done; fi; '
        'if [ "$prot" -eq 0 ]; then rp_pfx="${rp%/}/"; for rr in "${!p_real[@]}"; do '
        'if [ "$rp" = "$rr" ] || [[ "$rr" == "$rp_pfx"* ]]; then prot=1; break; fi; '
        'if [ -n "${p_dir[$rr]:-}" ]; then rr_pfx="${rr%/}/"; if [[ "$rp" == "$rr_pfx"* ]]; then prot=1; break; fi; fi; '
        'done; fi; '
        'if [ "$prot" -eq 0 ]; then cb_pfx="${cback%/}/"; for bk in "${!p_back[@]}"; do '
        'IFS=$\'\\t\' read -r bmm rb <<<"$bk"; '
        'if [ "$bmm" = "$cmm" ]; then '
        'if [ "$rb" = "$cback" ] || [[ "$rb" == "$cb_pfx"* ]]; then prot=1; break; fi; '
        'if [ -n "${p_back_dir[$bk]:-}" ]; then rb_pfx="${rb%/}/"; if [[ "$cback" == "$rb_pfx"* ]]; then prot=1; break; fi; fi; '
        'fi; done; fi; '
        '[ "$prot" -eq 0 ] || continue; '
        'if ! sudo test -d "$p" || sudo test -L "$p"; then continue; fi; '
        'rp2=$(sudo realpath -e -- "$p") || exit 42; [ "$rp2" = "$rp" ] || continue; '
        'now_s=$(date +%s) || exit 42; [[ "$now_s" =~ ^[0-9]+$ ]] || exit 42; '
        'cur2=$(sudo stat -c "%d:%i:%Y:%Z" -- "$p") || continue; [ "$cur2" = "$exp" ] || continue; '
        f'_ct2=${{cur2%:*}}; cmtime2=${{_ct2##*:}}; [[ "$cmtime2" =~ ^[0-9]+$ ]] || continue; (( now_s - cmtime2 >= {min_age_req} )) || continue; '
        '_mi=$(sudo cat /proc/self/mountinfo 2>/dev/null) || exit 42; [ -n "$_mi" ] || exit 42; '
        'cmb2=$(_mount_back "$rp") || exit 42; '
        'if [ "$cmb2" != "$cmb" ]; then IFS=$\'\\t\' read -r _ _ cnest2 <<<"$cmb2"; '
        'if [ "$cnest2" != "0" ]; then printf "SKIP_MOUNT\\t%s\\n" "$p"; fi; continue; fi; '
        f'{per_path_action}; done'
    )
    r = common.ssh(profile, node, v_cmd, del_to, env)
    if r.returncode == 42:
        common.eprint(f"ERROR: failed canonical identity check for batch {idx} on {node}; aborting cleanup on {node}.")
        return "abort"
    if r.returncode != 0:
        msg = f"could not verify batch {idx} on {node}" if dry_run else f"batch {idx} on {node} failed"
        common.eprint(f"WARNING: {msg}; stopping runner work dir cleanup on {node}.")
        return "stop"
    skip_mounts = {line.split("\t", 1)[1] for line in r.stdout.splitlines() if line.startswith("SKIP_MOUNT\t")}
    for p in paths:
        if p in skip_mounts:
            common.eprint(f"WARNING: skipping {p} on {node}; contains nested mount point.")
    ok_paths = {line.split("\t", 1)[1] for line in r.stdout.splitlines() if line.startswith("OK\t")}
    acted = [(p, kb) for p, kb, _ in cands if p in ok_paths]
    if not acted:
        return "ok"
    total_kb = 0
    for p, kb in acted:
        total_kb += kb
        print(f"{'DRY_RUN: would remove' if dry_run else 'Removed'} orphaned {p} on {node} ({kb * 1024} bytes).", flush=True)
    if dry_run:
        print(f"DRY_RUN: batch {idx} on {node} would remove {len(acted)} orphaned dir(s) ({total_kb * 1024} bytes).", flush=True)
        return "ok"
    print(f"Batch {idx} on {node} removed {len(acted)} orphaned dir(s) ({total_kb * 1024} bytes).", flush=True)
    disk = _node_disk(profile, node, disk_path, node_to, env)
    if disk is None:
        common.eprint(f"WARNING: could not read {disk_path} usage on {node} after batch {idx}.")
    else:
        print(f"{disk_path} on {node} is {disk[0]}% used after batch {idx}.", flush=True)
    return "ok"


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("defaults", nargs="?")
    ap.add_argument("--list-leaked-volumes", action="store_true")
    args = ap.parse_args(argv)
    defaults = args.defaults or os.path.join(os.path.dirname(os.path.abspath(__file__)), "../../runners/qtile/defaults.sh")
    env = dict(os.environ)
    if not common.source_defaults(defaults, env):
        return 1
    common.default_minikube_home(env)

    profile = env.get("DEFAULT_MINIKUBE_PROFILE") or "prod"
    lock_dir = env.get("XDG_RUNTIME_DIR") or env.get("TMPDIR") or "/tmp"
    lock = common.acquire_lock(os.path.join(lock_dir, f"minikube-cleanup-{profile}.lock"))
    if lock is None:
        if args.list_leaked_volumes:
            common.eprint("ERROR: another cleanup-nodes run holds the lock; retry after it finishes.")
            return 1
        return 0
    try:
        root = env.get("HOSTPATH_ROOT") or "/mnt/vda1/hostpath-provisioner"
        disk_path = env.get("DISK_PATH") or "/mnt/vda1"
        min_age, prune_pct, high_pct = env.get("MIN_AGE_MINUTES") or "360", env.get("IMAGE_PRUNE_THRESHOLD_PERCENT") or "60", env.get("DISK_HIGH_WATER_PERCENT") or "90"
        batch_s, max_b, budget_s = env.get("CLEANUP_BATCH_SIZE") or "25", env.get("MAX_CLEANUP_BATCHES") or "20", env.get("CLEANUP_TIME_BUDGET_SECONDS") or "1800"
        st_tries, st_delay = env.get("STATUS_ATTEMPTS") or "4", env.get("STATUS_RETRY_DELAY_SECONDS") or "15"
        if not (all(_PATH_RE.match(x) for x in (root, disk_path)) and all(_NONNEG_RE.match(x) for x in (min_age, prune_pct, high_pct, st_delay)) and all(_POS_RE.match(x) for x in (batch_s, max_b, budget_s, st_tries))):
            common.eprint("ERROR: HOSTPATH_ROOT and DISK_PATH must be plain absolute paths; the MIN_AGE_MINUTES, percent thresholds, and status retry delay must be integers; the status attempts and cleanup batch settings must be integers at least 1.")
            return 1

        dry_run, force_prune = env.get("DRY_RUN", "0") == "1", env.get("FORCE_IMAGE_PRUNE", "0") == "1"
        mk_to, k8s_to = env.get("MINIKUBE_COMMAND_TIMEOUT") or "30s", env.get("KUBECTL_COMMAND_TIMEOUT") or "30s"
        node_to, del_to = env.get("NODE_COMMAND_TIMEOUT") or "30s", env.get("NODE_DELETE_TIMEOUT") or "15m"
        prune_t, high_t, batch_size, max_batches, budget = int(prune_pct), int(high_pct), int(batch_s), int(max_b), int(budget_s)
        attempts, retry_delay, started, batches_done = int(st_tries), int(st_delay), time.monotonic(), 0

        if dry_run and not args.list_leaked_volumes:
            print("DRY_RUN=1: reporting only; nothing will be removed or pruned.", flush=True)

        for i in range(1, attempts + 1):
            rc, entries, err = common.minikube_status(profile, mk_to, env)
            if rc == 0:
                break
            if i < attempts:
                time.sleep(retry_delay)
        if rc == 0:
            if entries is None:
                common.eprint(f"ERROR: could not parse Minikube profile '{profile}' status: {err}")
                return 1
            nodes = [e["Name"] for e in entries if e["Host"] == "Running"]
            if not nodes:
                print(f"Minikube profile '{profile}' is not running; skipping node cleanup.", flush=True)
                return 0
            if not args.list_leaked_volumes:
                for e in entries:
                    if e["Host"] != "Running":
                        print(f"Node {e['Name']} host state is {e['Host']} (not Running); skipping.", flush=True)
        elif rc == 124:
            print(f"Minikube status for '{profile}' timed out (exit 124); skipping node cleanup.", flush=True)
            return 0
        else:
            ndata, _, _ = common.get_json(["kubectl", "--context", profile, "get", "nodes", "-o", "json"], k8s_to, env)
            items = ndata["items"] if ndata else []
            if not (bool(items) and common.validate_items(items, _valid_ready_node)):
                print(f"Could not determine Minikube profile '{profile}' status (exit {rc}) and nodes are not all Ready; skipping node cleanup.", flush=True)
                return 0
            # Require a successful Minikube inventory on fallback before touching any node.
            nl = common.run_cmd(["minikube", "node", "list", "-p", profile], mk_to, env)
            if nl.returncode != 0:
                print(f"Could not list nodes for Minikube profile '{profile}' (exit {nl.returncode}); skipping node cleanup.", flush=True)
                return 0
            mk_nodes = [line.split()[0] for line in nl.stdout.splitlines() if line.strip()]
            if not mk_nodes or not all(_NODE_RE.match(n) for n in mk_nodes):
                common.eprint(f"ERROR: could not parse node list for Minikube profile '{profile}'.")
                return 1
            ready_names = {n["metadata"]["name"] for n in items}
            nodes = [n for n in mk_nodes if n in ready_names]
            if not nodes:
                print(f"Could not determine Minikube profile '{profile}' status (exit {rc}) and no Ready Minikube nodes matched; skipping node cleanup.", flush=True)
                return 0
            print(f"Minikube status for '{profile}' failed (exit {rc}) but every node is Ready; continuing with cleanup.", flush=True)

        if args.list_leaked_volumes:
            return _list_leaked_volumes(profile, nodes, root, batch_size, node_to, del_to, k8s_to, env)

        # Protection is decided from cluster state, so an unreadable API means no deletions.
        refs, kind, err = _fetch_refs(profile, k8s_to, env)
        if refs is None:
            if kind == "parse":
                common.eprint("Could not parse PV, PVC, or pod data; cleanup failed.")
                return 1
            print(f"Could not list PVs, PVCs, or pods for Minikube profile '{profile}'; skipping node cleanup.", flush=True)
            return 0
        pv_items, pv_p, pv_c, op, oc = refs
        p_paths, p_claims = pv_p | op, pv_c | oc

        for x in pv_items:
            if (x.get("status") or {}).get("phase") == "Released" and x["spec"].get("persistentVolumeReclaimPolicy") == "Delete":
                print(f"WARNING: Released PV {x['metadata']['name']} has reclaimPolicy Delete; leaving it and its hostPath data in place for manual review.", flush=True)

        failures, prefix = 0, root.rstrip("/") + "/"
        for node in nodes:
            if common.ssh(profile, node, "true", "15s", env).returncode != 0:
                print(f"Node {node} unreachable, skipping.", flush=True)
                continue
            fr = common.ssh(profile, node, f"sudo find {shlex.quote(root)} -mindepth 2 -maxdepth 2 -type d -name '*-runner-*-work' -mmin +{min_age}", node_to, env)
            if fr.returncode != 0 or fr.stderr:
                stripped = fr.stderr.strip()
                detail = stripped.splitlines()[0] if stripped else ("non-empty stderr" if fr.stderr else f"exit {fr.returncode}")
                print(f"Could not list runner work dirs on {node} ({detail}); skipping directory cleanup.", flush=True)
                failures = 1
                continue
            orphans = []
            for p in fr.stdout.splitlines():
                if not p:
                    continue
                rel = p[len(prefix):] if p.startswith(prefix) else ""
                m = _REL_RE.match(rel)
                if not m or m.group(1) in (".", "..") or not fnmatch.fnmatchcase(m.group(2), "*-runner-*-work") or m.group(2) == "tool-cache-runnerset":
                    common.eprint(f"ERROR: refusing to touch '{p}' on {node}; it is not a runner work dir under {root}.")
                    failures = 1
                elif not _protected(p, rel, p_paths, p_claims):
                    orphans.append(p)
            aborted = False
            for idx, start in enumerate(range(0, len(orphans), batch_size), 1):
                if batches_done >= max_batches:
                    print(f"Batch cap of {max_batches} reached; leaving remaining orphaned dirs on {node} for the next run.", flush=True)
                    break
                if time.monotonic() - started >= budget:
                    print(f"Time budget of {budget}s reached; leaving remaining orphaned dirs on {node} for the next run.", flush=True)
                    break
                batches_done += 1
                res = _delete_batch(profile, node, idx, orphans[start : start + batch_size], dry_run, disk_path, node_to, del_to, k8s_to, root, p_paths, p_claims, min_age, env)
                if res == "abort":
                    failures = 1
                    aborted = True
                    break
                if res != "ok":
                    break
            if aborted:
                continue

            disk = _node_disk(profile, node, disk_path, node_to, env)
            if disk is None:
                common.eprint(f"Could not read disk usage on {node}; skipping image prune.")
                failures = 1
            elif force_prune or disk[0] > prune_t:
                if dry_run:
                    print(f"DRY_RUN: would prune unused images on {node} ({disk[0]}% used).", flush=True)
                elif common.ssh(profile, node, "sudo crictl rmi --prune", del_to, env).returncode != 0:
                    common.eprint(f"ERROR: unused image prune failed on {node}.")
                    failures = 1
                else:
                    after = _node_disk(profile, node, disk_path, node_to, env)
                    if after is None:
                        common.eprint(f"Could not read disk usage on {node} after image prune.")
                        failures = 1
                    else:
                        print(f"Pruned unused images on {node}: {disk[0]}% -> {after[0]}% used ({(disk[1] - after[1]) * 1024} bytes freed).", flush=True)

            disk = _node_disk(profile, node, disk_path, node_to, env)
            if disk is None:
                common.eprint(f"Could not read disk usage on {node} for the high-water check.")
                failures = 1
            elif disk[0] > high_t:
                print(f"WARNING: {disk_path} on {node} is {disk[0]}% used, above the {high_t}% high-water mark.", flush=True)
        return failures
    finally:
        lock.close()


if __name__ == "__main__":
    raise SystemExit(main())
