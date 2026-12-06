#!/usr/bin/env bash
set -euo pipefail

if (( $# < 2 )) || [[ ! -d $1 ]]; then
    printf 'Usage: %s ROOT COMMAND [ARG...]\n' "$0" >&2
    exit 2
fi

root=$1
entrypoint=$2
shift 2

terminal=(-i)
if [[ -t 0 && -t 1 ]]; then
    terminal=(-it)
fi

# Keep mount points and writable directories, but omit runtime state and auth.
image=$(tar --one-file-system --owner=0 --group=0 -C "$root" --exclude='*/.codex/*' \
    --exclude='./dev/*' --exclude='./proc/*' --exclude='./sys/*' \
    --exclude='./run/*' --exclude='./tmp/*' -cf - . | docker import -)
trap 'docker image rm "$image" >/dev/null' EXIT

docker run --rm --init=false "${terminal[@]}" --network "${CONTAINER_NETWORK:-none}" \
    --env PATH=/bin --env HOME=/home --env CODEX_HOME=/home/.codex \
    --env SSL_CERT_FILE=/etc/ca-certificates.crt \
    --entrypoint "$entrypoint" "$image" "$@"
