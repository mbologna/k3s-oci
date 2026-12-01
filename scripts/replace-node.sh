#!/usr/bin/env bash
# replace-node.sh — replace one node, keeping its name and fixed IP:
#   1. drain it (when it is Ready) and delete its Node object: the node's
#      password Secret (owned by the Node) goes with it and, with datastore =
#      "etcd", k3s removes its etcd member first (the managed-etcd-controller
#      finalizer on the Node);
#   2. with enable_tailscale, delete the node's tailnet device, so the new node
#      joins under the same name (scripts/tailscale-forget.sh);
#      import a fresh image of the module's os_family (scripts/import-image.sh);
#   3. tofu apply -replace the instance with that image;
#   4. delete the image once the instance is RUNNING;
#   5. wait until the new node is Ready. Longhorn rebuilds its replicas.
#
#   scripts/replace-node.sh server-1
#
# With datastore = "etcd" the first node (output first_node) can't be replaced
# this way: its config starts a new etcd cluster (cluster-init) instead of
# joining the survivors. Nor can a single etcd server: that is a restore
# (docs/operations.md).
#
# Env: TF_DIR (default ../example), MODULE (address of the module in TF_DIR,
# default module.k3s_oci), OS_FAMILY (default: the module's os_family),
# KUBECONFIG_OUT (default ~/.kube/k3s-oci-<cluster>), DRAIN=false to skip the
# drain, DRAIN_TIMEOUT (default 10m), KEEP_IMAGE=true to keep the image, plus
# what import-image.sh reads (FCOS_STREAM, FLATCAR_CHANNEL) and, with
# enable_tailscale, the Tailscale credentials tailscale-forget.sh reads.
# The Kubernetes API is reached through scripts/tunnel.sh up (opened here).
# Requires: tofu, oci CLI, kubectl, qemu-img, curl, python3, ssh (xz for fcos).
set -euo pipefail

NODE="${1:?usage: replace-node.sh <node name>}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TF_DIR="${TF_DIR:-$SCRIPT_DIR/../example}"
MODULE="${MODULE:-module.k3s_oci}"
DRAIN="${DRAIN:-true}"
DRAIN_TIMEOUT="${DRAIN_TIMEOUT:-10m}"
export TF_DIR GODEBUG="${GODEBUG:-http2client=0}"

log() { echo "[replace-node] $*" >&2; }
die() { echo "[replace-node] ERROR: $*" >&2; exit 1; }
tf() { tofu -chdir="$TF_DIR" "$@"; }
# json_get <json> <python expression on d>: print a value from a tofu output.
json_get() { python3 -c 'import json,sys; d=json.loads(sys.argv[1]); v=eval(sys.argv[2]); print("" if v is None else v)' "$@"; }

for tool in tofu oci kubectl qemu-img curl python3 ssh; do
  command -v "$tool" >/dev/null || die "$tool not found"
done

tf init -input=false >/dev/null
IPS=$(tf output -json node_private_ips)
IP=$(json_get "$IPS" 'd.get(sys.argv[3])' "$NODE" 2>/dev/null) || true
[[ -n "$IP" ]] || die "no node named $NODE (tofu output node_private_ips)"
COUNT=$(json_get "$IPS" 'len(d)')
MODULE_OS=$(tf output -raw os_family)
OS_FAMILY="${OS_FAMILY:-$MODULE_OS}"
[[ "$OS_FAMILY" == "$MODULE_OS" ]] || die "OS_FAMILY=$OS_FAMILY, but the module's os_family is $MODULE_OS"
# mysql_endpoint is null exactly when datastore = "etcd".
if [[ "$(tf output -json mysql_endpoint)" == null ]]; then
  [[ "$COUNT" -gt 1 ]] || die "$NODE is the only etcd server: replacing it starts an empty cluster. Restore from an etcd snapshot instead (docs/operations.md)."
  [[ "$NODE" != "$(tf output -raw first_node)" ]] || die "$NODE starts the etcd cluster (cluster-init): a replacement would start a new cluster instead of joining. Replace the other servers only."
  ETCD=true
else
  ETCD=false
fi

# ── 1. remove the node from the cluster ───────────────────────────────────────
KUBECONFIG_OUT="${KUBECONFIG_OUT:-$HOME/.kube/k3s-oci-$(tf output -raw cluster_name)}"
mkdir -p "$(dirname "$KUBECONFIG_OUT")"
(umask 077 && tf output -raw kubeconfig > "$KUBECONFIG_OUT")
"$SCRIPT_DIR/tunnel.sh" up
export KUBECONFIG="$KUBECONFIG_OUT"
kubectl get nodes >/dev/null || die "the Kubernetes API does not answer through the tunnel"

ready() { [[ "$(kubectl get node "$1" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" == True ]]; }
# node_exists <name>: whether the Node object exists. An API error is not an
# answer (with etcd, the internal LB can still pick the removed server for a
# few seconds): retry for a minute.
node_exists() {
  local out _
  for _ in $(seq 1 12); do
    if out=$(kubectl get node "$1" --ignore-not-found -o name 2>/dev/null); then
      [[ -n "$out" ]]
      return
    fi
    sleep 5
  done
  die "the Kubernetes API does not answer"
}

if node_exists "$NODE"; then
  if [[ "$DRAIN" == true ]] && ready "$NODE"; then
    log "draining $NODE"
    kubectl drain "$NODE" --ignore-daemonsets --delete-emptydir-data --timeout="$DRAIN_TIMEOUT" \
      || die "draining $NODE failed (kubectl uncordon $NODE to undo; DRAIN_TIMEOUT, or DRAIN=false to skip)"
  else
    log "$NODE is not Ready (or DRAIN=false): not draining"
  fi
  # The Node's finalizers run first: with etcd, k3s removes the member and only
  # then lets the object go, so a Node still present means the member may be too.
  kubectl delete node "$NODE" --timeout=5m || true
  if node_exists "$NODE"; then
    if [[ "$ETCD" == true ]]; then
      die "the Node $NODE is still there: its finalizer waits until k3s has removed the etcd member. Is the etcd quorum intact? Check a survivor's k3s log (journalctl -u k3s), then rerun."
    fi
    die "the Node $NODE could not be deleted"
  fi
  log "Node $NODE deleted$([[ "$ETCD" == true ]] && echo ", with its etcd member")"
else
  log "no Node $NODE in the cluster: nothing to remove"
fi

# ── 2-4. new instance from a fresh image ──────────────────────────────────────
# The new node joins the tailnet under the old one's name, which k3s's
# certificate carries, only once the old device is gone (online or not: the
# instance is going). Should the replacement fail, the old node stays off the
# tailnet until someone logs it in again (Bastion still reaches it).
TS_NAME=$( (tf output -json tailscale_device_names 2>/dev/null || echo null) | python3 -c 'import json,sys; d=json.load(sys.stdin); print((d or {}).get(sys.argv[1], ""))' "$NODE")
[[ -z "$TS_NAME" ]] || "$SCRIPT_DIR/tailscale-forget.sh" "$TS_NAME"

IMAGE_ID=$("$SCRIPT_DIR/import-image.sh" --os "$OS_FAMILY")
log "image $IMAGE_ID"
APPLY_START=$(date -u +%Y-%m-%dT%H:%M:%SZ)
tf apply -input=false -auto-approve -var "image_id=$IMAGE_ID" \
  -replace="${MODULE}.oci_core_instance.node[\"${NODE}\"]" \
  || die "tofu apply failed; the image $IMAGE_ID is kept (oci compute image delete --image-id $IMAGE_ID --force)"

INSTANCE=$(json_get "$(tf output -json node_instance_ids)" 'd[sys.argv[3]]' "$NODE")
# `instance get` has no --wait-for-state (only the action commands do).
for _ in $(seq 1 120); do
  [[ "$(oci compute instance get --instance-id "$INSTANCE" --query 'data."lifecycle-state"' --raw-output)" == RUNNING ]] && break
  sleep 10
done
if [[ "${KEEP_IMAGE:-false}" != true ]]; then
  oci compute image delete --image-id "$IMAGE_ID" --force >/dev/null
  log "custom image deleted"
fi

# The old instance ran k3s until tofu terminated it: had it registered its Node
# again meanwhile, the new node would be refused (its node password differs).
CREATED=$(kubectl get node "$NODE" -o jsonpath='{.metadata.creationTimestamp}' 2>/dev/null || true)
if [[ -n "$CREATED" && "$CREATED" < "$APPLY_START" ]]; then
  kubectl delete node "$NODE" --timeout=5m
  log "deleted the Node the old instance registered again"
fi

# ── 5. wait for the new node ──────────────────────────────────────────────────
# openSUSE and Fedora CoreOS reboot once into staged packages first.
log "waiting for $NODE ($IP) to be Ready"
for _ in $(seq 1 180); do
  ready "$NODE" && break
  sleep 10
done
ready "$NODE" || die "$NODE is not Ready after 30 minutes (/var/log/k3s-oci-bootstrap.log, scripts/tunnel.sh ssh $NODE)"
kubectl get nodes -o wide
log "$NODE replaced"
