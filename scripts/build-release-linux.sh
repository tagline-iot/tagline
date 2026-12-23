#!/usr/bin/env bash
# Build a ReleaseSafe Tagline release tarball for the Debian 13 (trixie)
# Compute Engine image. The build runs inside a Debian 13 container so the
# binary links against the same glibc, OpenSSL, and libzmq versions that the
# VM installs, regardless of the workstation's distribution.
#
# Output: output/release/tagline-<version>-linux-amd64.tar.gz
set -euo pipefail

repo_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
base_image="${TAGLINE_BUILD_IMAGE:-docker.io/library/debian:13}"
container_cli="${CONTAINER_CLI:-$(command -v podman || command -v docker)}"
zig_bin="$(readlink -f "$(command -v zig)")"
zig_dir="$(dirname "$zig_bin")"
version="${TAGLINE_RELEASE_VERSION:-$(git -C "$repo_dir" rev-parse --short HEAD)$(git -C "$repo_dir" diff --quiet HEAD -- . || echo -dirty)}"
out_dir="$repo_dir/output/release"
stage="$out_dir/stage/tagline-$version"
cache_dir="$repo_dir/output/release-cache"
image_tag="localhost/tagline-build:debian13"

mkdir -p "$out_dir" "$cache_dir/local" "$cache_dir/global/tmp" "$cache_dir/prefix"

# Cache the toolchain image so repeated builds skip apt.
if ! "$container_cli" image exists "$image_tag" 2>/dev/null; then
	"$container_cli" build -t "$image_tag" - <<EOF
FROM $base_image
RUN apt-get update && \
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      ca-certificates pkg-config libzmq3-dev libssl-dev git && \
    rm -rf /var/lib/apt/lists/*
EOF
fi

echo "==> Building tagline $version in $image_tag"
"$container_cli" run --rm \
	--security-opt label=disable \
	-v "$repo_dir:/src" \
	-v "$zig_dir:/opt/zig:ro" \
	-w /src \
	-e ZIG_LOCAL_CACHE_DIR=/src/output/release-cache/local \
	-e ZIG_GLOBAL_CACHE_DIR=/src/output/release-cache/global \
	"$image_tag" \
	/opt/zig/zig build \
	-Dsrc-dir=/src/src/ \
	-Doptimize=ReleaseSafe \
	-Dcpu="${TAGLINE_RELEASE_CPU:-x86_64_v2}" \
	--prefix /src/output/release-cache/prefix

echo "==> Staging release"
rm -rf "$stage"
mkdir -p "$stage/bin" "$stage/scripts" "$stage/deploy"
install -m 0755 "$cache_dir/prefix/bin/tagline" "$cache_dir/prefix/bin/tagline-lns-join" "$stage/bin/"
install -m 0755 "$repo_dir/scripts/tagline-lns-station-dev-certs.sh" "$stage/scripts/"
tar -C "$repo_dir" --exclude=node_modules -cf - web | tar -C "$stage" -xf -
cp -r "$repo_dir/deploy/systemd" "$repo_dir/deploy/bin" "$stage/deploy/"
echo "$version" >"$stage/VERSION"

tarball="$out_dir/tagline-$version-linux-amd64.tar.gz"
tar -C "$out_dir/stage" -czf "$tarball" "tagline-$version"
ln -sfn "$(basename "$tarball")" "$out_dir/latest.tar.gz"
echo "==> $tarball"
