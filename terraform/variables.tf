variable "hcloud_token" {
  description = "Hetzner Cloud API token (read/write). Pass via TF_VAR_hcloud_token, never commit it."
  type        = string
  sensitive   = true
}

variable "name" {
  description = "Server name; also used as a prefix for the firewall and SSH key resources."
  type        = string
  default     = "hardened-01"

  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9-]{1,61}[a-z0-9]$", var.name))
    error_message = "name must be a valid lowercase hostname label (3-63 chars, a-z 0-9 -)."
  }
}

variable "server_type" {
  description = "Hetzner server type. cx22 = 2 vCPU / 4 GB, the cheapest x86 plan that runs Docker + Postgres comfortably."
  type        = string
  default     = "cx22"
}

variable "location" {
  description = "Hetzner location (fsn1, nbg1, hel1, ash, hil, sin)."
  type        = string
  default     = "fsn1"

  validation {
    condition     = contains(["fsn1", "nbg1", "hel1", "ash", "hil", "sin"], var.location)
    error_message = "location must be one of fsn1, nbg1, hel1, ash, hil, sin."
  }
}

variable "image" {
  description = "Ubuntu LTS image name."
  type        = string
  default     = "ubuntu-24.04"

  validation {
    condition     = can(regex("^ubuntu-(22|24|26)\\.04$", var.image))
    error_message = "image must be an Ubuntu LTS release (ubuntu-22.04, ubuntu-24.04, ubuntu-26.04)."
  }
}

variable "admin_user" {
  description = "Non-root sudo user created by cloud-init and used by Ansible."
  type        = string
  default     = "deploy"

  validation {
    condition     = can(regex("^[a-z_][a-z0-9_-]{0,31}$", var.admin_user)) && var.admin_user != "root"
    error_message = "admin_user must be a valid POSIX username and must not be root."
  }
}

variable "ssh_public_key_path" {
  description = "Path to the admin SSH public key injected via cloud-init (ed25519 recommended)."
  type        = string
  default     = "~/.ssh/id_ed25519.pub"
}

variable "ssh_allowed_cidrs" {
  description = "CIDRs allowed to reach port 22 at the Hetzner edge firewall. Narrow this to your own IP(s)."
  type        = list(string)

  validation {
    condition     = length(var.ssh_allowed_cidrs) > 0 && alltrue([for c in var.ssh_allowed_cidrs : can(cidrhost(c, 0))])
    error_message = "ssh_allowed_cidrs must be a non-empty list of valid CIDRs, e.g. [\"203.0.113.7/32\"]."
  }
}

variable "enable_ipv6" {
  description = "Attach a public IPv6 address."
  type        = bool
  default     = true
}

variable "inventory_path" {
  description = "Where to write the generated Ansible inventory."
  type        = string
  default     = "../ansible/inventory/hosts.ini"
}

variable "labels" {
  description = "Extra labels applied to all resources."
  type        = map(string)
  default     = {}
}
