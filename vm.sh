#!/usr/bin/env bash
set -euo pipefail

root=${1:?usage: bash vm.sh ROOT [QEMU arguments]}
shift
kernel=${KERNEL:-/run/booted-system/kernel}
if [[ -z ${KERNEL:-} && ! -r "$kernel" ]]; then
    kernel="/boot/vmlinuz-$(uname -r)"
fi
qemu=${QEMU:-qemu-system-x86_64}

if [[ ! -x "$root/etc/init" ]]; then
    printf 'Missing executable %s/etc/init. Build the root first.\n' "$root" >&2
    exit 1
fi
if [[ ! -r "$kernel" ]]; then
    printf 'Cannot read kernel %s. Set KERNEL to a bootable Linux kernel image.\n' "$kernel" >&2
    exit 1
fi
if ! command -v "$qemu" >/dev/null; then
    printf 'Cannot find %s. Set QEMU to a QEMU system emulator.\n' "$qemu" >&2
    exit 1
fi

# Keep the archive private and avoid carrying any host Codex state into the VM.
work=$(mktemp -d)
cleanup() {
    for file in "$work/lib/e1000.ko" "$work/initramfs.gz"; do
        if [[ -f "$file" ]]; then unlink "$file"; fi
    done
    if [[ -d "$work/lib" ]]; then rmdir "$work/lib"; fi
    rmdir "$work"
}
trap cleanup EXIT
initramfs=$work/initramfs.gz

nic=none
network_flag=
if [[ ${VM_NETWORK:-0} == 1 ]]; then
    nic=user,model=e1000
    network_flag=sinai.qemu=1
    module=${VM_E1000:-}
    if [[ -z "$module" && "$kernel" -ef /run/booted-system/kernel ]]; then
        module=$(modinfo -F filename e1000 2>/dev/null || true)
    fi
    if [[ "$module" != '(builtin)' ]]; then
        if [[ ! -r "$module" ]]; then
            printf 'Set VM_E1000 to the e1000 module built for KERNEL, or (builtin).\n' >&2
            exit 1
        fi
        mkdir "$work/lib"
        case "$module" in
            *.xz) xz -dc "$module" ;;
            *.zst) zstd -dc "$module" ;;
            *.gz) gzip -dc "$module" ;;
            *) cat "$module" ;;
        esac > "$work/lib/e1000.ko"
    fi
fi

(
    cd "$root"
    find . -xdev \
        \( -path ./dev -o -path ./proc -o -path ./sys -o -path ./run -o -path ./tmp \
           -o -path ./home/.codex -o -path ./root/.codex \) \
        -prune -print0 -o ! -type s -print0 |
        cpio --null --create --format=newc --owner=0:0 --quiet
    if [[ -d "$work/lib" ]]; then
        cd "$work"
        printf '%s\0' lib lib/e1000.ko |
            cpio --null --create --format=newc --owner=0:0 --quiet
    fi
) | gzip -1 > "$initramfs"

"$qemu" -machine accel=kvm:tcg -m "${VM_MEMORY:-3G}" \
    -display none -chardev stdio,id=console,mux=on,signal=off \
    -serial chardev:console -monitor none -nic "$nic" -no-reboot \
    -kernel "$kernel" -initrd "$initramfs" \
    -append "console=ttyS0 rdinit=/etc/init panic=1 quiet sinai.console=1 $network_flag ${KERNEL_CMDLINE:-}" \
    "$@"
