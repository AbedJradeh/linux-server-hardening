#!/usr/bin/env bash
# Post-deploy compliance check. Asserts the live state of a host, not the Ansible config.
# Run on a server:  ssh deploy@<ip> 'sudo bash -s' < scripts/verify-hardening.sh
# Exit code = number of failed checks (0 = compliant).
set -uo pipefail
[[ $EUID -eq 0 ]] || { echo "run as root (sudo)"; exit 99; }

pass=0 fail=0
check() { # $1 = description, rest = command that must succeed
  local d="$1"; shift
  if "$@" >/dev/null 2>&1; then printf 'PASS  %s\n' "$d"; pass=$((pass + 1))
  else printf 'FAIL  %s\n' "$d"; fail=$((fail + 1)); fi
}
# shellcheck disable=SC2329  # invoked indirectly via check "$@"
sshd_is() { sshd -T 2>/dev/null | grep -qix "$1 $2"; }

echo "== SSH"
check "root login disabled"            sshd_is permitrootlogin no
check "password auth disabled"         sshd_is passwordauthentication no
check "keyboard-interactive disabled"  sshd_is kbdinteractiveauthentication no
check "publickey is the only method"   sshd_is authenticationmethods publickey
check "X11 forwarding disabled"        sshd_is x11forwarding no
check "agent forwarding disabled"      sshd_is allowagentforwarding no
check "root password locked"           bash -c "passwd -S root | awk '{exit \$2 != \"L\"}'"

echo "== Firewall"
check "ufw active"                     bash -c "ufw status | grep -q '^Status: active'"
check "ufw default deny incoming"      bash -c "ufw status verbose | grep -q 'deny (incoming)'"
check "ufw opens only 22/80/443"       bash -c "! ufw status | awk '/ALLOW|LIMIT/ {split(\$1,a,\"/\"); print a[1]}' | grep -vxE '22|80|443|OpenSSH'"
check "ssh is rate-limited"            bash -c "ufw status | grep -E '^22(/tcp)? +LIMIT'"

echo "== Intrusion prevention and patching"
check "fail2ban sshd jail running"     fail2ban-client status sshd
check "unattended-upgrades enabled"    bash -c "apt-config dump | grep -q 'APT::Periodic::Unattended-Upgrade \"1\"'"
check "rp_filter on"                   bash -c "[[ \$(sysctl -n net.ipv4.conf.all.rp_filter) == 1 ]]"
check "ICMP redirects ignored"         bash -c "[[ \$(sysctl -n net.ipv4.conf.all.accept_redirects) == 0 ]]"

echo "== Containers"
check "docker running"                 systemctl is-active docker
check "only nginx publishes ports"     bash -c "! docker ps --format '{{.Names}} {{.Ports}}' | grep -- '->' | grep -v '^app-nginx '"
check "backend network is internal"    bash -c "[[ \$(docker network inspect app_backend -f '{{.Internal}}') == true ]]"
check "nginx root fs read-only"        bash -c "[[ \$(docker inspect app-nginx -f '{{.HostConfig.ReadonlyRootfs}}') == true ]]"
check "http redirects to https"        bash -c "curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1/ | grep -q 301"
check "https serves the app"           curl -fsk https://127.0.0.1/
check "security headers present"       bash -c "curl -skI https://127.0.0.1/ | grep -qi '^x-content-type-options: nosniff'"
check "server version hidden"          bash -c "! curl -skI https://127.0.0.1/ | grep -qiE '^server: nginx/[0-9]'"

echo "== Backups"
check "backup timer active"            systemctl is-active pg-backup.timer
check "backup env is 0600 root"        bash -c "[[ \$(stat -c '%a %U' /etc/pg-backup/backup.env) == '600 root' ]]"
check "no age private key on host"     bash -c "! grep -rqs AGE-SECRET-KEY /etc/pg-backup /var/backups/pg /root"
check "no plaintext dumps on disk"     bash -c "! grep -rlqs PGDMP /var/backups/pg"

echo "== $pass passed, $fail failed"
exit "$fail"
