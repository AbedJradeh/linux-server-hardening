locals {
  ssh_public_key = trimspace(file(pathexpand(var.ssh_public_key_path)))

  labels = merge({
    project    = "linux-hardening"
    managed_by = "terraform"
  }, var.labels)

  all_ips = ["0.0.0.0/0", "::/0"]
}

resource "hcloud_ssh_key" "admin" {
  name       = "${var.name}-admin"
  public_key = local.ssh_public_key
  labels     = local.labels
}

# Edge firewall: default-deny ingress at the hypervisor. UFW on the host is the second layer.
# Hetzner cloud firewalls drop all inbound traffic not matched by a rule; outbound is unrestricted.
resource "hcloud_firewall" "edge" {
  name   = "${var.name}-edge"
  labels = local.labels

  rule {
    description = "SSH from admin CIDRs only"
    direction   = "in"
    protocol    = "tcp"
    port        = "22"
    source_ips  = var.ssh_allowed_cidrs
  }

  rule {
    description = "HTTP"
    direction   = "in"
    protocol    = "tcp"
    port        = "80"
    source_ips  = local.all_ips
  }

  rule {
    description = "HTTPS"
    direction   = "in"
    protocol    = "tcp"
    port        = "443"
    source_ips  = local.all_ips
  }

  rule {
    description = "ICMP (path MTU discovery, ping)"
    direction   = "in"
    protocol    = "icmp"
    source_ips  = local.all_ips
  }
}

resource "hcloud_server" "this" {
  name         = var.name
  server_type  = var.server_type
  location     = var.location
  image        = var.image
  ssh_keys     = [hcloud_ssh_key.admin.id]
  firewall_ids = [hcloud_firewall.edge.id]
  labels       = local.labels

  user_data = templatefile("${path.module}/cloud-init.yaml.tftpl", {
    admin_user     = var.admin_user
    ssh_public_key = local.ssh_public_key
    hostname       = var.name
  })

  public_net {
    ipv4_enabled = true
    ipv6_enabled = var.enable_ipv6
  }

  # Immutable host: a change to user_data or image forces replacement (provider behaviour).
  # ssh_keys is ignored so rotating the admin key (done by Ansible, see docs/DISASTER_RECOVERY.md)
  # does not destroy a running server.
  lifecycle {
    ignore_changes = [ssh_keys]
  }
}

resource "local_file" "ansible_inventory" {
  filename        = var.inventory_path
  file_permission = "0644"
  content = templatefile("${path.module}/inventory.ini.tftpl", {
    name       = hcloud_server.this.name
    ipv4       = hcloud_server.this.ipv4_address
    admin_user = var.admin_user
  })
}
