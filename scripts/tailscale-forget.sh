#!/usr/bin/env bash
# tailscale-forget.sh — delete the tailnet devices of nodes about to be
# (re)created, so a new node joins under its own name instead of <name>-1,
# which k3s's certificate and the kubeconfig_tailnet output don't carry
# (enable_tailscale).
#
#   scripts/tailscale-forget.sh [--offline-only] <hostname>...
#
# Deletes every device whose hostname is exactly one of the arguments.
# --offline-only spares devices connected to Tailscale (deploy.sh: a rebuild
# must not log out a running cluster's nodes); replace-node.sh deletes the
# replaced node's device online or not.
#
# Credentials, the ones the Tailscale Terraform provider reads (a value may be
# file:<path>): TAILSCALE_OAUTH_CLIENT_ID + TAILSCALE_OAUTH_CLIENT_SECRET (an
# OAuth client with the devices:core scope), or TAILSCALE_API_KEY. Without
# them it prints the manual step and exits 0. DRY_RUN=true only lists.
# TAILSCALE_TAILNET (default "-", the credentials' own tailnet).
set -euo pipefail

exec python3 -I - "$@" <<'PY'
import json, os, sys, urllib.parse, urllib.request

def log(msg):
    print(f"[tailscale-forget] {msg}", file=sys.stderr)

args = sys.argv[1:]
offline_only = "--offline-only" in args
names = [a for a in args if a != "--offline-only"]
if not names:
    log("usage: tailscale-forget.sh [--offline-only] <hostname>...")
    sys.exit(2)

def setting(name):
    value = os.environ.get(name, "")
    if value.startswith("file:"):
        with open(value[5:]) as f:
            value = f.read().strip()
    return value

api = os.environ.get("TAILSCALE_BASE_URL", "https://api.tailscale.com").rstrip("/")
tailnet = os.environ.get("TAILSCALE_TAILNET", "-")
client_id, secret, api_key = (setting(n) for n in
    ("TAILSCALE_OAUTH_CLIENT_ID", "TAILSCALE_OAUTH_CLIENT_SECRET", "TAILSCALE_API_KEY"))

if client_id and secret:
    body = urllib.parse.urlencode({"client_id": client_id, "client_secret": secret,
                                   "grant_type": "client_credentials"}).encode()
    with urllib.request.urlopen(urllib.request.Request(f"{api}/api/v2/oauth/token", data=body), timeout=30) as r:
        token = json.load(r)["access_token"]
elif api_key:
    token = api_key
else:
    log("no Tailscale credentials: delete these devices in the admin console before the "
        f"new nodes join, or they come back as <name>-1: {' '.join(names)}")
    sys.exit(0)

def call(method, path):
    req = urllib.request.Request(f"{api}/api/v2/{path}", method=method,
                                 headers={"Authorization": f"Bearer {token}"})
    with urllib.request.urlopen(req, timeout=30) as r:
        data = r.read()
        return json.loads(data) if data else None

devices = call("GET", f"tailnet/{urllib.parse.quote(tailnet)}/devices?fields=all")["devices"]
dry = os.environ.get("DRY_RUN") == "true"
for d in devices:
    if d.get("hostname") not in names:
        continue
    online = bool(d.get("connectedToControl"))
    label = f"{d.get('name')} ({'online' if online else 'offline'}, last seen {d.get('lastSeen', '?')})"
    if offline_only and online:
        log(f"kept {label}: online")
    elif dry:
        log(f"would delete {label}")
    else:
        call("DELETE", f"device/{d['nodeId']}")
        log(f"deleted {label}")
PY
