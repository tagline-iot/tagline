#!/usr/bin/env bash
# Deploy the platform admin QuickJS functions to the Compute Engine VM.
#
# The admin password is read from /etc/tagline/host.env on the VM and the
# deploy goes through an SSH tunnel to the loopback-only host (9080), so the
# password never crosses the public plain-HTTP port 8080.
#
#   scripts/deploy-gcp-functions.sh
#
# Environment: TAGLINE_VM_IP, TAGLINE_VM_USER (default: Terraform outputs),
# TAGLINE_TUNNEL_PORT (default 19080), TAGLINE_FN (default: rebuilt tagline-fn).
set -euo pipefail

repo_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tf_dir="$repo_dir/deploy/gcp/terraform"
ip="${TAGLINE_VM_IP:-$(terraform -chdir="$tf_dir" output -raw external_ip)}"
user="${TAGLINE_VM_USER:-$(terraform -chdir="$tf_dir" output -raw ssh_user)}"
target="$user@$ip"
port="${TAGLINE_TUNNEL_PORT:-19080}"
ssh_opts=(-o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 -o BatchMode=yes)

if [ -z "${TAGLINE_FN:-}" ]; then
	echo "==> Building tagline-fn"
	(cd "$repo_dir/functions" && zig build)
	export TAGLINE_FN="$repo_dir/functions/zig-out/bin/tagline-fn"
fi

control_dir="$(mktemp -d)"
control="$control_dir/ssh.sock"
cleanup() {
	ssh -S "$control" -O exit "$target" >/dev/null 2>&1 || true
	rmdir "$control_dir" 2>/dev/null || true
}
trap cleanup EXIT

echo "==> Opening tunnel 127.0.0.1:$port -> $target:9080"
ssh "${ssh_opts[@]}" -o ExitOnForwardFailure=yes -M -S "$control" -f -N \
	-L "$port:127.0.0.1:9080" "$target"

pass="$(ssh "${ssh_opts[@]}" "$target" "sudo sed -n 's/^TAGLINE_ADMIN_PASS=//p' /etc/tagline/host.env")"
admin_user="$(ssh "${ssh_opts[@]}" "$target" "sudo sed -n 's/^TAGLINE_ADMIN_USER=//p' /etc/tagline/host.env")"
[ -n "$pass" ] || { echo "Admin password not found in /etc/tagline/host.env (run scripts/deploy-gcp.sh first)"; exit 1; }

TAGLINE_URL="http://127.0.0.1:$port" \
	TAGLINE_ADMIN_USER="${admin_user:-admin}" \
	TAGLINE_ADMIN_PASS="$pass" \
	"$repo_dir/web/functions/platform-admin/deploy.sh"

echo "==> Verifying pages"
failed=0
for page in platform-tenants platform-deployments platform-cron-jobs platform-migrations platform-station-certificates; do
	code="$(curl -sS -m 15 -o /dev/null -w '%{http_code}' -u "${admin_user:-admin}:$pass" \
		"http://127.0.0.1:$port/fn/_default/$page/" || true)"
	echo "    $page: $code"
	[ "$code" = "200" ] || failed=1
done
[ "$failed" = 0 ] || { echo "==> Some pages failed; check: ssh $target sudo journalctl -u tagline-host -n 50"; exit 1; }
echo "==> Public URL: http://$ip:8080/fn/_default/platform-tenants/"
