# Linux Server Hardening & Encrypted Auto-Backup (IaC)

One command provisions an Ubuntu LTS server on Hetzner Cloud. A second command hardens it, deploys a Docker + Nginx stack,
and starts encrypted off-site PostgreSQL backups. The CI pipeline applies the whole playbook to a fresh Ubuntu VM and fails
unless all four of these hold:
- a second run changes nothing (idempotent);
- password SSH is refused;
- a backup made by the real systemd unit restores byte-identical data;
- the live state passes a 27-point compliance check (`scripts/verify-hardening.sh`).

## Status

| Evidence | State |
|---|---|
| shellcheck (all scripts), YAML parse, port-exposure check | passing locally |
| CI: lint, backup E2E, full converge on a fresh Ubuntu VM | passing on GitHub Actions (see badge on the profile README) |
| Real Hetzner deploy, R2 backup, timed restore drill | not yet run |
| Lynis hardening index before/after | 57 before, 66 after (measured by the CI converge job) |

This table is updated from real runs only. Numbers are added when they exist, not before.

```mermaid
flowchart LR
  dev[Workstation] -- terraform apply --> hc[Hetzner Cloud]
  hc --> fw[Cloud firewall<br/>22 from admin CIDR, 80/443]
  fw --> vm[Ubuntu VM<br/>cloud-init: key-only SSH]
  dev -- ansible-playbook --> vm
  subgraph vm_roles[Ansible roles]
    common[common<br/>sshd, fail2ban, sysctl,<br/>unattended-upgrades]
    ufw[firewall<br/>UFW default-deny]
    stack[docker_nginx<br/>TLS gateway, internal backend net]
    bk[backups<br/>systemd timer]
  end
  vm --- vm_roles
  bk -- "pg_dump | age (public key)" --> s3[(R2 / B2 bucket)]
  bk -- start/ok/fail --> hb[healthchecks.io]
  key[Offline age private key] -. restore only .-> s3
```

## Design decisions

| Decision | Why |
|---|---|
| Two firewall layers (Hetzner + UFW) | A UFW mistake still leaves the cloud edge closed. The edge allows SSH only from `ssh_allowed_cidrs`. |
| Only nginx publishes ports; backend network is `internal: true` | Docker-published ports bypass UFW. CI fails if any other service gains a port (`tests/check_compose.py`). |
| Backups encrypted with an age **public** key, streamed | The server can write backups but never read them. No plaintext dump ever touches disk. |
| Prune only after a size-verified upload, sha256 stored next to each object | A failed upload can never delete the last good backup, and a tampered object is refused on restore. |
| In-place restore goes into a scratch DB, then a rename swap | A wrong key, corrupt dump or failed restore leaves the live DB untouched. The old DB is kept as `<db>_pre_restore_<ts>`. |
| `authorized_key exclusive` | Rotating an SSH key removes every key not listed. No forgotten keys stay behind. |
| Terraform ignores `ssh_keys` changes | Key rotation through Ansible doesn't destroy and recreate the server. |

## Quick start (WSL/Linux)

```bash
cp terraform/terraform.tfvars.example terraform/terraform.tfvars   # hcloud_token, ssh_allowed_cidrs = ["<your-ip>/32"]
cp ansible/group_vars/all/vault.yml.example ansible/group_vars/all/vault.yml && ansible-vault encrypt ansible/group_vars/all/vault.yml
age-keygen -o ~/backup-key.txt     # store offline; only the public key goes to the server
export BACKUP_AGE_RECIPIENT=age1... BACKUP_S3_ENDPOINT=https://<acct>.r2.cloudflarestorage.com \
       BACKUP_S3_BUCKET=db-backups BACKUP_HEARTBEAT_URL=https://hc-ping.com/<uuid>
make up deploy verify              # provision, harden, compliance check
make backup-now                    # one backup through systemd
make restore-check KEY=~/backup-key.txt
make down                          # teardown; bucket backups survive
```

## Tests

| Layer | What runs | Where |
|---|---|---|
| Static | `terraform fmt/validate`, shellcheck, ansible-lint, Trivy IaC scan, port-exposure check | CI `lint`, `make lint` |
| Backup pipeline | 23 assertions against real Postgres + MinIO: backup, encryption, prune, heartbeat, in-place restore checksum, wrong key, tampered object, S3 outage | CI `backup-e2e`, `make test` |
| Full converge | Playbook on a fresh Ubuntu 24.04 VM, idempotence, SSH login tests, systemd backup + restore, `scripts/verify-hardening.sh`, Lynis score before/after in the job summary | CI `converge` |

Recovery, key rotation and ransomware notes: [docs/DISASTER_RECOVERY.md](docs/DISASTER_RECOVERY.md).

## License

All rights reserved. Published for portfolio review only; see [LICENSE](LICENSE).
