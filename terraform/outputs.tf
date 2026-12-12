output "server_id" {
  description = "Hetzner server ID."
  value       = hcloud_server.this.id
}

output "ipv4_address" {
  description = "Public IPv4 address."
  value       = hcloud_server.this.ipv4_address
}

output "ipv6_address" {
  description = "Public IPv6 address (empty if disabled)."
  value       = var.enable_ipv6 ? hcloud_server.this.ipv6_address : ""
}

output "ssh_command" {
  description = "SSH command for the admin user."
  value       = "ssh ${var.admin_user}@${hcloud_server.this.ipv4_address}"
}

output "ansible_inventory_path" {
  description = "Generated Ansible inventory."
  value       = local_file.ansible_inventory.filename
}
