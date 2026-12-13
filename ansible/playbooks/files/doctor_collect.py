#!/usr/bin/env python3
"""Read-only facts about the home lab for playbooks/doctor.yml, run on the runner.

Usage: doctor_collect.py <repo dir> <OpenBao URL> <OpenBao CA> <Proxmox host> <SSH key>
Prints one JSON object. Reads the OpenBao root token from /etc/homelab/openbao-init.json
and never prints it.
"""
import json
import ssl
import subprocess
import sys
import urllib.error
import urllib.request

repo, bao_addr, bao_ca, pve_host, ssh_key = sys.argv[1:6]


def sh(*cmd, cwd=None):
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=30, cwd=cwd)
        return r.returncode, r.stdout.strip()
    except (OSError, subprocess.TimeoutExpired):
        return 127, ""


def unit(name):
    _, out = sh("systemctl", "show", name, "--property=Result",
                "--property=ExecMainExitTimestamp", "--property=ActiveState")
    return dict(l.split("=", 1) for l in out.splitlines() if "=" in l)


def bao(path, token=None):
    try:
        ctx = ssl.create_default_context(cafile=bao_ca)
    except OSError:
        return 0, {}
    req = urllib.request.Request(f"{bao_addr}{path}", headers={"X-Vault-Token": token} if token else {})
    try:
        with urllib.request.urlopen(req, timeout=5, context=ctx) as resp:
            return resp.status, json.load(resp)
    except urllib.error.HTTPError as err:
        try:
            return err.code, json.load(err)
        except ValueError:
            return err.code, {}
    except (urllib.error.URLError, OSError, ValueError):
        return 0, {}


facts = {}
facts["git"] = {
    ref: sh("git", "log", "-1", "--format=%h %cs %s", ref, cwd=repo)[1] for ref in ("HEAD", "origin/main")
}
for name in ("homelab-reconcile", "homelab-offsite-backup"):
    run = unit(f"{name}.service")
    facts[name] = {
        "timer": sh("systemctl", "is-active", f"{name}.timer")[1] or "missing",
        "last_run": run.get("ExecMainExitTimestamp", ""),
        "result": run.get("Result", ""),
    }

status, health = bao("/v1/sys/health")
facts["openbao"] = {
    "reachable": status != 0,
    "initialized": health.get("initialized", False),
    "sealed": health.get("sealed", True),
    "version": health.get("version", ""),
}
try:
    with open("/etc/homelab/openbao-init.json") as f:
        token = json.load(f)["root_token"]
except (OSError, ValueError, KeyError):
    token = None
facts["settings"] = {}
for path in ("runner/netbird", "runner/backup", "runner/google-oidc"):
    code, _ = bao(f"/v1/secret/metadata/{path}", token) if token else (0, {})
    facts["settings"][path] = code == 200

rc, out = sh("ssh", "-i", ssh_key, "-o", "BatchMode=yes", "-o", "ConnectTimeout=5",
             f"root@{pve_host}", "ls /etc/pve/priv/storage/")
facts["pbs_key"] = {"checked": rc == 0, "present": any(n.endswith(".enc") for n in out.split())}

import os  # noqa: E402
facts["google_login"] = os.path.exists("/etc/homelab/google-login.sha256")

rc, out = sh("kubectl", "get", "nodes", "--no-headers")
nodes = [l.split() for l in out.splitlines() if l.strip()]
facts["nodes"] = {"reachable": rc == 0, "total": len(nodes),
                  "ready": sum(1 for n in nodes if len(n) > 1 and n[1] == "Ready")}
rc, out = sh("kubectl", "-n", "argocd", "get", "applications.argoproj.io", "-o", "json")
apps = json.loads(out).get("items", []) if rc == 0 and out else []
facts["argocd"] = {
    "installed": rc == 0,
    "total": len(apps),
    "unhealthy": sorted(
        a["metadata"]["name"] for a in apps
        if a.get("status", {}).get("health", {}).get("status") != "Healthy"
        or a.get("status", {}).get("sync", {}).get("status") != "Synced"
    ),
}
print(json.dumps(facts))
