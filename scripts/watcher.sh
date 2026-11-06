#!/usr/bin/env bash

set -euo pipefail

last_hash=""
run_pid=""

stop_process() {
    if [[ -n "$run_pid" ]] && kill -0 "$run_pid" 2>/dev/null; then
        echo "==> Stopping process"
        kill "$run_pid" 2>/dev/null || true
        wait "$run_pid" 2>/dev/null || true
    fi
    run_pid=""
}

trap stop_process EXIT
trap 'stop_process; exit 130' INT TERM

echo "Watching for changes..."

while true; do
    current_hash=$(
        find . -type f \( -name "*.zig" -o -name "build.zig" -o -name "build.zig.zon" \) \
            | sort \
            | xargs sha256sum \
            | sha256sum
    )

    if [[ "$current_hash" != "$last_hash" ]]; then
        clear
        echo "==> Change detected ($(date))"
        stop_process
        if zig build; then
            ./zig-out/bin/tagline &
            run_pid=$!
        else
            echo "==> Build failed; waiting for the next change"
        fi
        last_hash="$current_hash"
    fi

    sleep 0.5
done
