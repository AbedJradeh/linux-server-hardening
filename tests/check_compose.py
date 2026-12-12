"""Guard: in the rendered compose template only the nginx gateway may publish ports.

Docker-published ports bypass UFW, so a stray `ports:` on postgres would expose it to the internet.
Usage: python tests/check_compose.py [path/to/compose.yaml.j2]
"""
import re
import sys
from pathlib import Path

DEFAULT = Path(__file__).resolve().parent.parent / "ansible/roles/docker_nginx/templates/compose.yaml.j2"


def services_with_ports(text: str) -> dict[str, list[str]]:
    found: dict[str, list[str]] = {}
    in_services = False
    current = None
    for line in text.splitlines():
        if re.match(r"^services:\s*$", line):
            in_services = True
            continue
        if in_services and re.match(r"^\S", line):
            in_services = False
        if not in_services:
            continue
        m = re.match(r"^  ([A-Za-z0-9_-]+):\s*$", line)
        if m:
            current = m.group(1)
            continue
        if current and re.match(r"^    (ports|expose):", line):
            found.setdefault(current, []).append(line.strip())
    return found


def main() -> int:
    path = Path(sys.argv[1]) if len(sys.argv) > 1 else DEFAULT
    found = services_with_ports(path.read_text(encoding="utf-8"))
    offenders = {k: v for k, v in found.items() if k != "nginx"}
    if offenders:
        print(f"FAIL: services other than nginx publish ports: {offenders}")
        return 1
    if "nginx" not in found:
        print("FAIL: nginx gateway publishes no ports")
        return 1
    print("ok: only nginx publishes ports")
    return 0


if __name__ == "__main__":
    # Self-check so the guard itself cannot silently rot.
    bad = "services:\n  nginx:\n    ports:\n      - 80:80\n  postgres:\n    ports:\n      - 5432:5432\nvolumes: {}\n"
    assert set(services_with_ports(bad)) == {"nginx", "postgres"}
    sys.exit(main())
