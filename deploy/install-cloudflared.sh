#!/usr/bin/env bash
set -euo pipefail

dest=${1:?usage: install-cloudflared.sh destination}
version=2026.5.1
sha256=3c6a5ba995a258dbe90f98e5fdb2c2620b7be72c3ca761614f6eb52aee252cea
url="https://github.com/cloudflare/cloudflared/releases/download/${version}/cloudflared-linux-amd64"
tmp=$(mktemp)
cleanup() {
  rm -f -- "${tmp}"
}
trap cleanup EXIT

curl --fail --location --silent --show-error --retry 3 --retry-delay 2 \
  --output "${tmp}" "${url}"
printf '%s  %s\n' "${sha256}" "${tmp}" | sha256sum --check --status
install -m 0755 "${tmp}" "${dest}"
"${dest}" --version
