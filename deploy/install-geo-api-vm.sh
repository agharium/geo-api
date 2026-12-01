#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "Run this provisioning script as root." >&2
  exit 1
fi

source_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
if ! command -v python3 >/dev/null 2>&1 || ! command -v visudo >/dev/null 2>&1; then
  echo "Provisioning requires Python 3 for safe archive validation and visudo for sudoers validation." >&2
  exit 1
fi
getent group geo-api >/dev/null || groupadd --system geo-api
getent passwd geo-api >/dev/null || useradd --system --gid geo-api --home-dir /opt/geo-api --shell /usr/sbin/nologin geo-api
getent group geo-api-deploy >/dev/null || groupadd --system geo-api-deploy

install -d -o root -g root -m 0755 /opt/geo-api
install -d -o root -g root -m 0755 /opt/geo-api/bin
install -d -o root -g root -m 0755 /opt/geo-api/releases
if [[ -L /opt/geo-api/state || ( -e /opt/geo-api/state && ! -d /opt/geo-api/state ) ]]; then
  echo "Refusing to provision an invalid deployment-state directory." >&2
  exit 1
fi
install -d -o root -g root -m 0700 /opt/geo-api/state
install -d -o root -g geo-api -m 0750 /opt/geo-api/shared
install -d -o root -g root -m 0755 /var/lib/geo-api-deploy
install -d -o root -g geo-api-deploy -m 0730 /var/lib/geo-api-deploy/incoming

if [[ -L /opt/geo-api/shared/.env ]]; then
  echo "Refusing to provision a symbolic-link production environment file." >&2
  exit 1
fi
if [[ -e /opt/geo-api/shared/.env && ! -f /opt/geo-api/shared/.env ]]; then
  echo "Refusing to provision a non-regular production environment file." >&2
  exit 1
fi
if [[ ! -e /opt/geo-api/shared/.env ]]; then
  install -o root -g geo-api -m 0640 /dev/null /opt/geo-api/shared/.env
else
  chown root:geo-api /opt/geo-api/shared/.env
  chmod 0640 /opt/geo-api/shared/.env
fi

install -o root -g root -m 0755 "$source_dir/geo-api-deploy.sh" /opt/geo-api/bin/activate-release.sh
install -o root -g root -m 0755 "$source_dir/rollback-release.sh" /opt/geo-api/bin/rollback-release.sh
install -d -o root -g root -m 0755 /usr/local/lib/geo-api
install -o root -g root -m 0755 "$source_dir/health-check.py" /usr/local/lib/geo-api/health-check.py
install -o root -g root -m 0644 "$source_dir/geo-api.service" /etc/systemd/system/geo-api.service
install -o root -g root -m 0440 "$source_dir/geo-api-deploy.sudoers" /etc/sudoers.d/geo-api-deploy
visudo -cf /etc/sudoers.d/geo-api-deploy
systemctl daemon-reload
systemctl enable geo-api.service

echo "Geo API release/state directories, root-owned activation entrypoint, unit, and sudoers rule installed."
echo "Add the authorized deployment account to geo-api-deploy, then create /opt/geo-api/shared/.env."
