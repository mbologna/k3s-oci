# Offline render test: the OCI provider is mocked, so this needs no tenancy. It
# renders every os_family's node configuration and checks what OCI and the
# nodes would reject: user_data over 32,000 bytes, Ignition that is not version
# 3.4.0 JSON, a k3s config without the datastore it was asked for.

mock_provider "oci" {
  mock_data "oci_identity_regions" {
    defaults = {
      regions = [{ key = "PHX", name = "us-phoenix-1" }]
    }
  }
  mock_data "oci_core_services" {
    defaults = {
      services = [{ id = "ocid1.service.oc1.phx.mock", cidr_block = "all-phx-services-in-oracle-services-network", description = "", name = "All PHX Services In Oracle Services Network" }]
    }
  }
  mock_data "oci_objectstorage_namespace" {
    defaults = { namespace = "mocknamespace" }
  }
  mock_resource "oci_load_balancer_load_balancer" {
    defaults = {
      ip_address_details = [{ ip_address = "10.0.1.5", is_public = false, reserved_ip = [] }]
    }
  }
  mock_resource "oci_mysql_mysql_db_system" {
    defaults = { ip_address = "10.0.1.20" }
  }
  mock_resource "oci_objectstorage_preauthrequest" {
    defaults = { full_path = "https://objectstorage.us-phoenix-1.oraclecloud.com/p/mock/n/mocknamespace/b/k3s-oci-backups/o/k3s-oci/server-0.sh" }
  }
  mock_resource "oci_network_load_balancer_network_load_balancer" {
    defaults = {
      ip_addresses = [{ ip_address = "203.0.113.10", is_public = true, ip_version = "IPV4", reserved_ip = [] }]
    }
  }
}

variables {
  tenancy_ocid        = "ocid1.tenancy.oc1..mock"
  compartment_ocid    = "ocid1.tenancy.oc1..mock"
  availability_domain = "Mock:PHX-AD-1"
  image_id            = "ocid1.image.oc1.phx.mock"
  ssh_public_key      = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMockMockMockMockMockMockMockMockMockMockMock test"
  certmanager_email   = "admin@example.com"
  gitops_https_token  = "mock-token"
}

run "opensuse_mysql" {
  command = apply

  assert {
    condition     = alltrue([for ud in local.user_data : length(ud) < 32000])
    error_message = "opensuse user_data is over 32,000 bytes."
  }
  assert {
    condition     = strcontains(local.node_script["server-0"], "two_phase_begin opensuse_install")
    error_message = "the opensuse script lacks its bootstrap."
  }
  assert {
    condition     = strcontains(local.node_script["server-0"], "export BLOCK_POD_METADATA_CIDR=\"10.42.0.0/16\"")
    error_message = "the node script does not keep the pod network away from the metadata service."
  }
  assert {
    condition     = yamldecode(base64decode(regex("K3S_CONFIG_B64=\"([^\"]+)\"", local.node_script["server-1"])[0]))["datastore-endpoint"] == "mysql://k3s:${random_password.mysql_admin[0].result}@tcp(10.0.1.20:3306)/k3s"
    error_message = "the k3s config does not point kine at the database."
  }
  assert {
    condition     = length([for d in split("\n---\n", local.bootstrap_manifests) : d if yamldecode(d).kind == "ClusterIssuer"]) == 2 && contains([for d in split("\n---\n", local.bootstrap_manifests) : yamldecode(d).metadata.name], "app-of-apps")
    error_message = "the bootstrap manifests lack the App of Apps or the ClusterIssuers."
  }
}

run "fcos_ignition" {
  command = apply

  variables {
    os_family = "fcos"
  }

  assert {
    condition     = alltrue([for ud in local.user_data : length(ud) < 32000])
    error_message = "fcos user_data is over 32,000 bytes."
  }
  assert {
    condition     = jsondecode(base64decode(local.user_data["server-0"])).ignition.version == "3.4.0"
    error_message = "fcos user_data is not Ignition 3.4.0."
  }
  assert {
    condition     = contains([for u in jsondecode(base64decode(local.user_data["server-0"])).systemd.units : u.name], "zincati.service")
    error_message = "Zincati is not masked on fcos."
  }
  assert {
    condition     = strcontains(local.node_script["server-0"], "two_phase_begin fcos_install")
    error_message = "the fcos script lacks its bootstrap."
  }
  assert {
    condition     = contains([for d in split("\n---\n", local.bootstrap_manifests) : yamldecode(d).metadata.name], "optional-fcos-os")
    error_message = "fcos clusters do not get the fcos-os Application."
  }
}

run "flatcar_ignition" {
  command = apply

  variables {
    os_family = "flatcar"
  }

  assert {
    condition     = alltrue([for ud in local.user_data : length(ud) < 32000])
    error_message = "flatcar user_data is over 32,000 bytes."
  }
  assert {
    condition     = contains([for f in jsondecode(base64decode(local.user_data["server-0"])).storage.files : f.path], "/opt/extensions/k3s/k3s-${var.k3s_version}-arm64.raw")
    error_message = "flatcar Ignition lacks the k3s system extension."
  }
  assert {
    condition     = contains([for u in jsondecode(base64decode(local.user_data["server-0"])).systemd.units : u.name], "locksmithd.service")
    error_message = "locksmithd is not masked on flatcar."
  }
}

run "etcd_three_servers" {
  command = apply

  variables {
    datastore = "etcd"
    nodes = {
      server-0 = { ocpus = 2, memory_gbs = 8, boot_gb = 67, fault_domain = "FAULT-DOMAIN-1", ip_host = 10 }
      server-1 = { ocpus = 1, memory_gbs = 8, boot_gb = 67, fault_domain = "FAULT-DOMAIN-2", ip_host = 11 }
      server-2 = { ocpus = 1, memory_gbs = 8, boot_gb = 66, fault_domain = "FAULT-DOMAIN-3", ip_host = 12 }
    }
  }

  assert {
    condition     = local.k3s_config["server-0"]["cluster-init"] == true && local.k3s_config["server-2"]["server"] == "https://10.0.1.10:6443"
    error_message = "etcd: server-0 does not start the cluster, or server-2 does not join it."
  }
  assert {
    condition     = !contains(keys(local.k3s_config["server-1"]), "datastore-endpoint")
    error_message = "etcd mode still points at a database."
  }
}

run "pod_metadata_access_allowed" {
  command = apply

  variables {
    block_pod_metadata_access = false
  }

  assert {
    condition     = strcontains(local.node_script["server-0"], "export BLOCK_POD_METADATA_CIDR=\"\"")
    error_message = "block_pod_metadata_access = false still blocks the metadata service."
  }
}

run "uptime_vantage_point_skips_external" {
  command = apply

  variables {
    alert_email = "admin@example.com"
    uptime_urls = ["https://app.example.com/healthz"]
  }

  override_data {
    target = data.oci_apm_synthetics_public_vantage_points.this[0]
    values = {
      public_vantage_point_collection = [{
        items = [
          { name = "OraclePublicExternal-us-ashburn-1", display_name = "External", geo = [] },
          { name = "OraclePublic-us-phoenix-1", display_name = "Phoenix", geo = [] },
        ]
      }]
    }
  }

  assert {
    condition     = local.uptime_vantage_point == "OraclePublic-us-phoenix-1"
    error_message = "the uptime check runs from an OraclePublicExternal vantage point, which the free tier rejects."
  }
}

run "uptime_vantage_point_rejects_external" {
  command = plan

  variables {
    uptime_vantage_point = "OraclePublicExternal-us-ashburn-1"
  }

  expect_failures = [var.uptime_vantage_point]
}

run "tailscale_opensuse" {
  command = apply

  variables {
    enable_tailscale   = true
    tailscale_auth_key = "tskey-auth-mock"
    tailscale_tailnet  = "tail1234.ts.net"
  }

  assert {
    condition     = alltrue([for ud in local.user_data : length(ud) < 32000])
    error_message = "opensuse user_data with Tailscale is over 32,000 bytes."
  }
  assert {
    condition     = strcontains(local.node_script["server-1"], "export TAILSCALE_HOSTNAME=\"k3s-oci-server-1\"") && strcontains(local.node_script["server-1"], "TAILSCALE_AUTH_KEY=\"tskey-auth-mock\"")
    error_message = "the node script lacks the Tailscale hostname or key."
  }
  assert {
    condition     = contains(local.k3s_config["server-0"]["tls-san"], "k3s-oci-server-1") && contains(local.k3s_config["server-0"]["tls-san"], "k3s-oci-server-1.tail1234.ts.net")
    error_message = "k3s's certificate does not carry the nodes' tailnet names."
  }
  assert {
    condition     = output.tailscale_device_names == { server-0 = "k3s-oci-server-0", server-1 = "k3s-oci-server-1" }
    error_message = "tailscale_device_names does not list the nodes' tailnet hostnames."
  }
  assert {
    condition     = yamldecode(nonsensitive(output.kubeconfig_tailnet)).clusters[0].cluster.server == "https://k3s-oci-server-0.tail1234.ts.net:6443"
    error_message = "kubeconfig_tailnet does not point at the first node's tailnet name."
  }
}

run "tailscale_flatcar" {
  command = apply

  variables {
    os_family          = "flatcar"
    enable_tailscale   = true
    tailscale_auth_key = "tskey-auth-mock"
  }

  assert {
    condition     = contains([for f in jsondecode(base64decode(local.user_data["server-0"])).storage.files : f.path], "/opt/extensions/tailscale/tailscale-${var.tailscale_sysext_version}-arm64.raw")
    error_message = "flatcar Ignition lacks the Tailscale system extension."
  }
  assert {
    condition     = contains([for l in jsondecode(base64decode(local.user_data["server-0"])).storage.links : l.path], "/etc/extensions/tailscale.raw")
    error_message = "flatcar Ignition does not enable the Tailscale system extension."
  }
}

run "tailscale_off" {
  command = apply

  assert {
    condition     = output.tailscale_device_names == null && output.kubeconfig_tailnet == null
    error_message = "without enable_tailscale the Tailscale outputs are not null."
  }
  assert {
    condition     = strcontains(local.node_script["server-0"], "TAILSCALE_AUTH_KEY=\"\"") && length(local.k3s_config["server-0"]["tls-san"]) == 2
    error_message = "without enable_tailscale the node script still sets up Tailscale."
  }
}

run "tailscale_key_needs_switch" {
  command = plan

  variables {
    tailscale_auth_key = "tskey-auth-mock"
  }

  expect_failures = [var.enable_tailscale]
}

run "tailscale_key_format" {
  command = plan

  variables {
    enable_tailscale   = true
    tailscale_auth_key = "not-a-key"
  }

  expect_failures = [var.tailscale_auth_key]
}

# ssh_public_key and k3s_version may both be null (no break-glass key; follow
# k3s_channel). coalesce() rejects null-or-empty arguments, so the module once
# failed to plan with the default ssh_public_key.
run "opensuse_no_ssh_key_no_pinned_k3s" {
  command = apply

  variables {
    ssh_public_key = null
    k3s_version    = null
  }

  assert {
    condition     = strcontains(local.node_script["server-0"], "export SSH_PUBLIC_KEY=\"\"")
    error_message = "a null ssh_public_key should render as an empty key."
  }
}

run "fcos_no_ssh_key" {
  command = apply

  variables {
    os_family      = "fcos"
    ssh_public_key = null
  }

  assert {
    condition     = length(try(jsondecode(base64decode(local.user_data["server-0"])).passwd.users, [])) == 0
    error_message = "a null ssh_public_key should add no SSH user to the Ignition config."
  }
}
