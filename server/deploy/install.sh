#!/bin/bash
# Installs or upgrades syncd as a systemd service. See --help.
set -euo pipefail

env_file=/etc/syncd.env
here=$(cd "$(dirname "$0")" && pwd)
binary=${1:-$here/../syncd}

usage() {
	cat <<'EOF'
Install syncd as a systemd service and start it, or upgrade it.

Usage:
  sudo ./install.sh [BINARY]
  ./install.sh -h | --help

Arguments:
  BINARY        The syncd binary to install (default: ../syncd, relative to this script)

Options:
  -h, --help    Show this help and exit

Environment:
  SYNC_ADDR     Address to listen on (default: 127.0.0.1:8080). Used on the first install only.

Examples:
  sudo ./install.sh                             Install, or upgrade to, ../syncd
  sudo ./install.sh ~/Downloads/syncd           Use a binary from somewhere else
  sudo SYNC_ADDR=127.0.0.1:9000 ./install.sh    Listen on another port

Files:
  /etc/syncd.env                        Settings and the token the plugin needs (root only)
  /var/lib/syncd/vault.db               The database, which holds your notes
  /usr/local/bin/syncd                  The installed binary
  /etc/systemd/system/syncd.service     The service

An upgrade keeps the token, settings and database. To change a setting, edit /etc/syncd.env and
run: sudo systemctl restart syncd

Needs Linux with systemd, and curl, openssl and ss.
EOF
}

fail() { echo "install.sh: $*" >&2; exit 1; }

case ${1:-} in
-h | --help) usage; exit ;;
-*) fail "unknown option $1. See --help" ;;
esac
[ $# -le 1 ] || fail "expected one binary, got $# arguments. See --help"

command -v systemctl >/dev/null || fail "this needs Linux with systemd"
[ "$(id -u)" = 0 ] || fail "run this with sudo. See --help"
[ -f "$binary" ] && [ -x "$binary" ] || fail "no syncd binary at $binary: build it first, or pass its path"

# An existing file wins over SYNC_ADDR: it's what the service will use.
if [ -s "$env_file" ]; then
	addr=$(sed -n 's/^SYNC_ADDR=//p' "$env_file" | tail -n 1)
else
	addr=${SYNC_ADDR:-}
fi
addr=${addr:-127.0.0.1:8080}

# Otherwise the health check below could get its answer from whatever holds the port.
if ! systemctl is-active --quiet syncd && [ -n "$(ss -Hltn "sport = :${addr##*:}")" ]; then
	fail "port ${addr##*:} is in use, so nothing was changed. Set SYNC_ADDR to use another"
fi

id syncd >/dev/null 2>&1 || useradd --system --home-dir /var/lib/syncd --shell /usr/sbin/nologin syncd
install -m 0755 "$binary" /usr/local/bin/syncd
install -m 0644 "$here/syncd.service" /etc/systemd/system/syncd.service

first_install=
if [ ! -s "$env_file" ]; then
	first_install=yes
	# Only root can read the token. systemd reads the file before it drops to the syncd user.
	install -m 0600 /dev/null "$env_file"
	token=$(openssl rand -hex 32)
	printf 'SYNC_TOKEN=%s\nSYNC_ADDR=%s\n' "$token" "$addr" >"$env_file"
fi

systemctl daemon-reload
systemctl enable --quiet syncd
systemctl restart syncd

for _ in {1..20}; do
	if curl -fs -o /dev/null "http://$addr/healthz"; then
		echo "syncd is running on http://$addr"
		echo "To see the token for the plugin: sudo cat $env_file"
		if [[ $first_install && $addr == 127.0.0.1:* ]]; then
			echo 'Only this machine can reach it so far. To connect your devices, see "Expose on the tailnet" in the README.'
		fi
		exit 0
	fi
	sleep 0.5
done
fail "syncd didn't answer on http://$addr. See: journalctl -u syncd"
