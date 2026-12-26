#!/usr/bin/env bash
# Install a release tarball (from scripts/build-release-linux.sh) on the
# Compute Engine VM created by deploy/gcp/terraform, then (re)start services.
#
#   scripts/deploy-gcp.sh [output/release/tagline-<version>-linux-amd64.tar.gz]
#
# The first run generates the platform admin password on the VM, stores it in
# /etc/tagline/host.env (root, 0600), and prints it once.
set -euo pipefail

repo_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tf_dir="$repo_dir/deploy/gcp/terraform"
tarball="$(readlink -f "${1:-$repo_dir/output/release/latest.tar.gz}")"
[ -f "$tarball" ] || { echo "Release tarball not found: $tarball (run scripts/build-release-linux.sh)"; exit 1; }

ip="${TAGLINE_VM_IP:-$(terraform -chdir="$tf_dir" output -raw external_ip)}"
user="${TAGLINE_VM_USER:-$(terraform -chdir="$tf_dir" output -raw ssh_user)}"
target="$user@$ip"
ssh_opts=(-o StrictHostKeyChecking=accept-new -o ConnectTimeout=10)
name="$(basename "$tarball" -linux-amd64.tar.gz)"

echo "==> Waiting for VM startup script on $target"
for _ in $(seq 1 60); do
	if ssh "${ssh_opts[@]}" "$target" test -f /var/lib/tagline-startup-done 2>/dev/null; then break; fi
	sleep 5
done

echo "==> Uploading $(basename "$tarball")"
scp "${ssh_opts[@]}" "$tarball" "$target:/tmp/$name.tar.gz"

ssh "${ssh_opts[@]}" "$target" sudo bash -s -- "$name" <<'REMOTE'
set -euo pipefail
name="$1"
releases=/opt/tagline/releases

# Clean versions are immutable; -dirty builds of the same commit overwrite.
if [ ! -d "$releases/$name" ] || [[ "$name" == *-dirty ]]; then
	tar -C "$releases" -xzf "/tmp/$name.tar.gz"
fi
rm -f "/tmp/$name.tar.gz"
ln -sfn "$releases/$name" /opt/tagline/current.new
mv -T /opt/tagline/current.new /opt/tagline/current

if [ ! -f /etc/tagline/host.env ]; then
	pass="$(openssl rand -base64 18 | tr -d '/+=')"
	umask 077
	cat >/etc/tagline/host.env <<EOF
TAGLINE_ADMIN_USER=admin
TAGLINE_ADMIN_PASS=$pass
TAGLINE_HTTP_PORT=9080
TAGLINE_DB_PATH=/var/lib/tagline/host/tagline.db
TAGLINE_FRONTEND_PATH=/opt/tagline/current/web
TAGLINE_LOG_DIR=/var/log/tagline
TAGLINE_LNS_RPC_UNIX=/run/tagline/lns-rpc.sock
TAGLINE_LNS_OPERATOR_KEY_FILE=/var/lib/tagline/lns/operator.key
TAGLINE_LNS_STATION_CERT_DIR=/var/lib/tagline/station
TAGLINE_LNS_STATION_CERT_SCRIPT=/opt/tagline/current/scripts/tagline-lns-station-dev-certs.sh
EOF
	echo "==> Generated platform admin credentials: admin / $pass"
fi
# The migration page downloads online backups of these databases. Installs
# whose host.env predates the page get the settings here.
for setting in \
	TAGLINE_LNS_DB_PATH=/var/lib/tagline/lns/lns.sqlite3 \
	TAGLINE_LNS_JOIN_DB_PATH=/var/lib/tagline/lns/join.sqlite3; do
	grep -q "^${setting%%=*}=" /etc/tagline/host.env || echo "$setting" >>/etc/tagline/host.env
done
[ -f /etc/tagline/lns.env ] || { umask 022; echo 'TAGLINE_LNS_EXTRA_ARGS=' >/etc/tagline/lns.env; }

if [ ! -f /var/lib/tagline/lns/operator.key ]; then
	sudo -u tagline /opt/tagline/current/bin/tagline lns init \
		--db /var/lib/tagline/lns/lns.sqlite3 \
		--operator-key-file /var/lib/tagline/lns/operator.key
fi

install -d -o tagline -g tagline -m 0700 /run/tagline
install -m 0644 /opt/tagline/current/deploy/systemd/* /etc/systemd/system/
systemctl daemon-reload
systemctl enable tagline-lns.socket tagline-lns-join.service tagline-lns.service tagline-host.service tagline-web-proxy.socket
systemctl restart tagline-lns.socket tagline-lns-join.service
systemctl restart tagline-lns.service tagline-host.service tagline-web-proxy.socket

sleep 2
systemctl --no-pager --lines=0 status tagline-lns.socket tagline-lns-join.service tagline-lns.service tagline-host.service tagline-web-proxy.socket || true
for _ in $(seq 1 15); do curl -fsS http://127.0.0.1:9080/healthz >/dev/null 2>&1 && break; sleep 1; done
curl -fsS http://127.0.0.1:9080/healthz && echo "==> Health check passed" || echo "==> Health check FAILED"
echo "==> Active release: $(cat /opt/tagline/current/VERSION)"
REMOTE
