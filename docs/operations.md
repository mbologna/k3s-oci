# Operations

## Deploy

```bash
OS_FAMILY=opensuse TF_DIR=example scripts/deploy.sh
```

1. `import-image.sh` downloads the OS image (openSUSE Leap Immutable Base qcow2, Fedora CoreOS's
   oraclecloud build of `FCOS_STREAM`, or Flatcar's oraclecloud image of `FLATCAR_CHANNEL`),
   checks it against its published checksum, imports it with UEFI_64 firmware and A1.Flex
   compatibility, and prints the image OCID. `deploy.sh` records it in `k3s-image.auto.tfvars`.
2. `tofu apply` creates the network, load balancers, database, Bastion, bucket and nodes.
3. Once every node runs, the custom image is deleted.
4. The nodes bootstrap on their own (`/var/log/k3s-oci-bootstrap.log` on each). On openSUSE and
   Fedora CoreOS that includes a reboot; expect 10-20 minutes.
5. `deploy.sh` writes the kubeconfig output, opens the tunnel and waits for the servers.

## Access

```bash
scripts/tunnel.sh up                      # localhost:6443 through Bastion
export KUBECONFIG=~/.kube/k3s-oci-<cluster>
kubectl get nodes
scripts/tunnel.sh ssh server-0            # break-glass shell (needs ssh_public_key)
scripts/tunnel.sh down
```

Sessions last up to three hours (`SESSION_TTL`). For day-to-day kubectl without Bastion, put
Tailscale on the nodes (below), or run the Tailscale operator (`gitops/tailscale-operator/`) with
`apiServerProxyConfig`. The admin certificate lasts a year; any apply in its last 30 days renews
it (`tofu output -raw kubeconfig`).

### SSH and kubectl over Tailscale

With `enable_tailscale = true` and `tailscale_auth_key`, every node runs Tailscale on the host,
independent of Kubernetes, and joins the tailnet as `<cluster>-<node>`. It is installed the
way each OS expects it: Tailscale's package from pkgs.tailscale.com, layered with rpm-ostree on
Fedora CoreOS and staged with transactional-update on openSUSE. On Flatcar it is the Tailscale
system extension from the Flatcar sysext bakery (`tailscale_sysext_version`). The nodes take
no DNS settings and no routes from the tailnet, and advertise none. k3s's certificate carries
the tailnet names (with `tailscale_tailnet`, the FQDNs too), and `deploy.sh` writes the
`kubeconfig_tailnet` output, which points at the first node, next to the other kubeconfig:

```bash
export KUBECONFIG=~/.kube/k3s-oci-<cluster>-tailnet
kubectl get nodes
ssh core@<cluster>-server-0          # sles@ on opensuse; needs ssh_public_key
```

- **The key**: reusable, pre-authorized and tagged, so the nodes are tagged devices without key
  expiry. A node uses it only for its first login. Its tailnet state lives in
  `/var/lib/tailscale`, which reboots and OS updates keep. An expired key only stops new or
  replaced nodes from joining: mint a new one and `tofu apply` before replacing a node. The key is
  part of the node configuration, like the k3s token (SECURITY.md).
- **Who can reach what** is up to the tailnet policy for the key's tag. The Kubernetes API still
  requires a client certificate and SSH a key, but the policy decides who gets to try.
- **A replaced or rebuilt node** gets its name only once the old device is gone. Otherwise it
  joins as `<name>-1`, which neither the certificate nor `kubeconfig_tailnet` carries.
  `replace-node.sh` deletes the old device before it recreates the instance. Before the nodes
  boot, `deploy.sh` deletes offline devices under the nodes' names (a rebuild's leftovers).
  Both go through `scripts/tailscale-forget.sh`, which needs an OAuth client with the
  `devices:core` scope in `TAILSCALE_OAUTH_CLIENT_ID` / `TAILSCALE_OAUTH_CLIENT_SECRET` (or
  `TAILSCALE_API_KEY`; a value may be `file:<path>`, as for the Tailscale Terraform provider).
  Without them it prints the devices to delete by hand and carries on. The scripts read your root
  module's outputs, so re-export `tailscale_device_names` and `kubeconfig_tailnet` as
  `example/main.tf` does.
- **Updates**: Fedora CoreOS keeps layered packages across rebases, so every fcos-os release
  brings the current Tailscale. openSUSE's Tuesday-Thursday patch run also updates packages from
  Tailscale's repository (zypper patch doesn't see them). On Flatcar, systemd-sysupdate stages new
  extension releases and kured reboots into them.
- **Turning it on for a running cluster** only reaches new nodes (the instances ignore
  user_data changes): `tofu apply`, then replace the nodes one at a time.

## Upgrades

- **k3s:** the system-upgrade-controller Plan in `gitops/system-upgrade/plans.yaml` follows the
  stable channel in a 23:00-23:59 UTC window, one node at a time (pin a `version:` to let Renovate
  drive it). Flatcar nodes are excluded: systemd-sysupdate patches their k3s sysext within the
  minor, and a new minor is a new `k3s_version` plus node replacement.
- **OS, openSUSE:** daily security patches and Tuesday-Thursday routine patches into a new
  snapshot; kured reboots (02:15-04:15 UTC, security on any night).
- **OS, Flatcar:** update_engine downloads; kured reboots.
- **OS, Fedora CoreOS:** the `fcos-os` Plan (`gitops/fcos-os/`) rolls the release pinned there
  out, drained, one node at a time, Tuesday-Thursday. Keep `fcos_os_version` equal to it.
- **Machine changes** (the module's node script): new nodes only; the instances ignore user_data
  changes. Replace nodes one at a time.

## Backups

- **Cluster state, mysql:** Oracle's daily automatic backup (kept one day). For longer history,
  run a `mysqldump` CronJob to the bucket (`tofu output mysql_endpoint`, `mysql_password`).
- **Cluster state, etcd:** k3s snapshots every 12 hours; with `etcd_s3_access_key` they go to
  the bucket's `etcd/` prefix. Restore: `k3s server --cluster-reset --cluster-reset-restore-path`.
- **Longhorn:** a BackupTarget pointing at `s3://<cluster>-backups@<region>/longhorn/`
  (`gitops/longhorn/backup-target.yaml`), with `pollInterval` at a day: the 5-minute default
  exceeds the free 50,000 requests a month.
- **Boot volumes:** weekly, kept a week.

Restoring needs the Terraform state too: it holds the k3s token (which decrypts the datastore's
Secrets) and the cluster CAs.

## Replace a node

```bash
scripts/replace-node.sh server-1
```

It keeps the node's name and fixed IP:

1. Drains the node (if it is Ready; `DRAIN=false` skips it) and deletes its Node object. The
   node's password Secret, which would refuse a new node under the same name, goes with it (the
   Node owns it). With `datastore = "etcd"` it also removes the node's etcd member before the
   object goes (the `managed-etcd-controller` finalizer); the script stops if the Node stays.
2. Imports a fresh image of the module's `os_family` and runs `tofu apply -replace` on the
   instance with it.
3. Deletes the image once the instance runs, and waits until the node is Ready again. Longhorn
   rebuilds the node's replicas.

With `enable_tailscale` it also deletes the node's tailnet device first, so the new node joins
under the same name (`scripts/tailscale-forget.sh`, above). It reads `TF_DIR`, `MODULE` (the
module's address in `TF_DIR`, default `module.k3s_oci`) and `KUBECONFIG_OUT` like `deploy.sh`,
and opens the tunnel itself. With `datastore = "mysql"` any
server can be replaced. With etcd the first node (`tofu output first_node`) can't: its config
starts a new etcd cluster instead of joining the others. Replacing the only etcd server is a
restore (see Backups).

A replaced first node runs the Argo CD Helm install again with `argocd_chart_version`. Keep that
equal to the version `gitops/apps/argocd.yaml` pins, as the variable asks.

## Your own applications

1. Fork the repository and run `gitops/update-repo-url.sh https://github.com/you/k3s-oci.git`.
2. Set `gitops_repo_url` to your fork (`gitops_https_username` / `gitops_https_token` for a
   private one).
3. Add Argo CD Applications to `gitops/apps/`.

## Tear down

`tofu destroy` removes everything the module created. The bucket must be empty first (it is
versioned: delete every object version).
