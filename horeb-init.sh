#!/bin/sh
set -eu

[ -e /proc/self ] || /bin/toybox mount -t proc proc /proc
[ -c /dev/null ] || /bin/toybox mount -t devtmpfs devtmpfs /dev

export HOME=/home CODEX_HOME=/home/.codex PATH=/bin SHELL=/bin/sh
export SSL_CERT_FILE=/etc/ca-certificates.crt
export TERM=${TERM:-vt100}

printf 'Horeb booted with PID %s\n' "$$"
exec /bin/sh -i
