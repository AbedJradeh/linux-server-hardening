# Disaster Recovery Runbook

Backups are `pg_dump -Fc` streams encrypted with **age** using public recipients only. The server can
write backups but cannot read them. Without the age private key, every backup is unreadable. Keep that key
offline, in at least two places (password manager + printed/USB copy in a safe).

Object layout: `s3://<bucket>/<hostname>/postgres/<db>_<UTC-ts>.dump.age` and a matching `.sha256` file.

## 1. One-time key setup (workstation, never the server)

```powershell
age-keygen -o backup-key.txt          # prints "Public key: age1..."
```

Put the public key in `BACKUP_AGE_RECIPIENT` (or `backups_age_recipients` in group_vars) and run
`ansible-playbook site.yml --tags backups`. Move `backup-key.txt` offline. Do not copy it to the server.

## 2. Restore drills

Run these on the server (`ssh deploy@<ip>`). `pg-restore.sh` reads `/etc/pg-backup/backup.env`, so it needs sudo.

| Goal | Command |
|---|---|
| List backups | `sudo pg-restore.sh --list` |
| Verify the newest backup restores (side DB, live untouched) | `sudo pg-restore.sh --latest --identity /dev/stdin --target-db app_check < backup-key.txt` |
| Key never on server | `age -d -i backup-key.txt app_X.dump.age \| ssh deploy@<ip> sudo pg-restore.sh --from-stdin --target-db app_check` |
| Replace the live DB | `sudo pg-restore.sh --latest --identity KEY --in-place --yes` |

How `--in-place` stays safe:
- It decrypts and checks the PGDMP header, then restores into `<db>_incoming_<ts>`.
- Only after `pg_restore --exit-on-error` succeeds does it end connections and rename `<db>` → `<db>_pre_restore_<ts>`, then `incoming` → `<db>`.
- A wrong key, a corrupt object or a failed restore leaves the live DB untouched.
- Afterwards, drop the `_pre_restore_` DB yourself once the app is verified:
  `docker exec app-postgres dropdb -U app app_pre_restore_<ts>`.

Manual decryption without the scripts:

```bash
rclone copyto offsite:<bucket>/<host>/postgres/app_X.dump.age .   # or download from the R2/B2 console
sha256sum -c app_X.dump.age.sha256
age -d -i backup-key.txt app_X.dump.age > app.dump
pg_restore -l app.dump | head
```

## 3. Full server loss

```powershell
cd terraform; terraform apply            # new server, new IP, inventory regenerated
cd ..\ansible; ansible-playbook site.yml # hardening, stack, backup timer (same bucket/prefix if hostname kept)
```
Then: `ssh deploy@<new-ip> sudo pg-restore.sh --latest --identity /dev/stdin --in-place --yes < backup-key.txt`
Then: repoint DNS. If the old host was compromised, rotate everything in section 4 first.

## 4. Key rotation

| Secret | Procedure |
|---|---|
| age backup key | Generate a new key. Set BOTH public keys in `backups_age_recipients`, deploy, then confirm one backup decrypts with the new key. Remove the old recipient and deploy again. Keep the old private key until every backup it encrypted has expired (`backups_retention_days`). |
| SSH key | Put the new public key in `common_admin_ssh_public_keys` (list both during the transition) and run `--tags common`. The `authorized_key exclusive` setting removes every key not in the list. Test a new session before removing the old key. |
| S3 access key | Create the new token in R2/B2, update `vault.yml`, run `--tags backups`, run `sudo systemctl start pg-backup.service`, then revoke the old token. |
| Postgres password | Run `ALTER ROLE app PASSWORD '...'` inside the container, update `vault_postgres_password`, then run `--tags docker_nginx`. |
| Hetzner token | Revoke it in the console and update `terraform.tfvars`. Server state is unaffected. |

## 5. Ransomware / compromised server

The server holds S3 write credentials. With the default `REMOTE_PRUNE=true`, an attacker who has root can also delete objects. For real protection:
- Use a bucket token without delete permission, and set `backups_remote_prune: false`.
- Let the bucket lifecycle rule expire objects after N days instead.
- Optionally enable R2/B2 object lock.

## 6. Monitoring

Set `BACKUP_HEARTBEAT_URL` to a healthchecks.io check (period 1 day, grace 2 h).
- The script pings `/start` when it begins, `/fail` with the failing line, and the bare URL with the size on success.
- A missing ping means the timer never ran, which is also an alert.

Local log: `journalctl -u pg-backup.service`. Next run: `systemctl list-timers pg-backup.timer`.
