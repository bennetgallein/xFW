#!/bin/bash
#
# Boot a throwaway VM on a real distro kernel and run the xFW load test in it.
#
# Why a VM: xFW's failures are kernel-side (BPF verifier, XDP/TCX attach) and
# only reproduce against a real kernel with real netdevs. A container shares the
# host kernel, so on GitHub runners you end up testing the runner's -azure
# kernel rather than the distro kernel you ship for.
#
# Uses KVM when /dev/kvm is present and falls back to TCG emulation otherwise,
# so it runs on a workstation, a Proxmox host, or a GitHub runner unchanged.
#
# Usage:
#   ci/vm-test.sh --deb <path> --distro debian-13 [--kernel-min 6.8] [--keep]
#
set -euo pipefail

DISTRO="debian-13"
DEB=""
RULES=""
MEM="2048"
CPUS="2"
TIMEOUT="900"
KEEP=0
WORKDIR="${XFW_VM_WORKDIR:-$(pwd)/.vm-test}"

usage() { sed -n '2,20p' "$0"; exit 2; }

while [ $# -gt 0 ]; do
	case "$1" in
		--deb)     DEB="$2"; shift 2 ;;
		--distro)  DISTRO="$2"; shift 2 ;;
		--rules)   RULES="$2"; shift 2 ;;
		--mem)     MEM="$2"; shift 2 ;;
		--cpus)    CPUS="$2"; shift 2 ;;
		--timeout) TIMEOUT="$2"; shift 2 ;;
		--keep)    KEEP=1; shift ;;
		-h|--help) usage ;;
		*) echo "unknown argument: $1" >&2; usage ;;
	esac
done

[ -n "$DEB" ] && [ -f "$DEB" ] || { echo "error: --deb <path> is required and must exist" >&2; exit 2; }

case "$DISTRO" in
	debian-13)
		IMG_URL="https://cloud.debian.org/images/cloud/trixie/latest/debian-13-genericcloud-amd64.qcow2"
		;;
	debian-12)
		IMG_URL="https://cloud.debian.org/images/cloud/bookworm/latest/debian-12-genericcloud-amd64.qcow2"
		;;
	ubuntu-24.04)
		IMG_URL="https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img"
		;;
	*) echo "error: unsupported distro '$DISTRO'" >&2; exit 2 ;;
esac

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
mkdir -p "$WORKDIR"
RUN="$WORKDIR/$DISTRO"
rm -rf "$RUN"; mkdir -p "$RUN"

# ------------------------------------------------------------ base image ----
BASE="$WORKDIR/base-$DISTRO.qcow2"
if [ ! -f "$BASE" ]; then
	echo "==> downloading $DISTRO cloud image"
	curl -fsSL "$IMG_URL" -o "$BASE.tmp"
	mv "$BASE.tmp" "$BASE"
fi
# Copy-on-write overlay so the cached base stays pristine across runs.
qemu-img create -q -f qcow2 -b "$BASE" -F qcow2 "$RUN/disk.qcow2" 8G

# ------------------------------------------------------- payload iso (vdb) ---
PAYLOAD="$RUN/payload"
mkdir -p "$PAYLOAD"
cp "$DEB" "$PAYLOAD/xfw.deb"
cp "$SCRIPT_DIR/guest-test.sh" "$PAYLOAD/guest-test.sh"
[ -n "$RULES" ] && cp "$RULES" "$PAYLOAD/xfw-http-rules.conf"
genisoimage -quiet -output "$RUN/payload.iso" -volid XFWTEST -joliet -rock "$PAYLOAD"

# ------------------------------------------------------- cloud-init seed -----
cat > "$RUN/meta-data" <<EOF
instance-id: xfw-test-$DISTRO
local-hostname: xfw-test
EOF

# The guest mounts the payload ISO, runs the test, then powers off. Everything
# goes to the serial console, which the host captures.
cat > "$RUN/user-data" <<'EOF'
#cloud-config
password: xfwtest
chpasswd: { expire: false }
ssh_pwauth: true
runcmd:
  - [ sh, -c, "mkdir -p /mnt/xfwtest && mount -o ro /dev/disk/by-label/XFWTEST /mnt/xfwtest" ]
  - [ sh, -c, "cp /mnt/xfwtest/guest-test.sh /root/ && chmod +x /root/guest-test.sh" ]
  - [ sh, -c, "/root/guest-test.sh /mnt/xfwtest/xfw.deb 2>&1 | tee /dev/console" ]
  - [ sh, -c, "echo XFW_TEST_DONE > /dev/console; sync; poweroff -f" ]
EOF
genisoimage -quiet -output "$RUN/seed.iso" -volid cidata -joliet -rock \
	"$RUN/user-data" "$RUN/meta-data"

# ----------------------------------------------------------------- accel -----
ACCEL=(-accel tcg -cpu max)
if [ -r /dev/kvm ] && [ -w /dev/kvm ]; then
	ACCEL=(-enable-kvm -cpu host)
	echo "==> using KVM"
else
	echo "==> /dev/kvm unavailable, falling back to TCG emulation (slower)"
fi

CONSOLE="$RUN/console.log"
echo "==> booting $DISTRO VM (timeout ${TIMEOUT}s), console -> $CONSOLE"

set +e
timeout "$TIMEOUT" qemu-system-x86_64 \
	"${ACCEL[@]}" \
	-m "$MEM" -smp "$CPUS" \
	-nographic -no-reboot \
	-drive file="$RUN/disk.qcow2",if=virtio,format=qcow2 \
	-drive file="$RUN/payload.iso",if=virtio,format=raw,readonly=on \
	-drive file="$RUN/seed.iso",if=virtio,format=raw,readonly=on \
	-netdev user,id=n0 -device virtio-net-pci,netdev=n0 \
	-serial "file:$CONSOLE" \
	-monitor none
QEMU_RC=$?
set -e

# ---------------------------------------------------------------- verdict ----
echo
echo "===================== guest test output ====================="
sed -n '/### kernel:/,/XFW_TEST_RESULT/p' "$CONSOLE" 2>/dev/null | sed 's/\r$//' || true
echo "============================================================"

RESULT="$(grep -a -o 'XFW_TEST_RESULT: .*' "$CONSOLE" 2>/dev/null | tail -1 | tr -d '\r')"

if [ -z "$RESULT" ]; then
	echo "RESULT: INCONCLUSIVE - no result line on the console (qemu rc=$QEMU_RC)."
	echo "        The VM may have failed to boot or cloud-init did not run."
	echo "        Full console: $CONSOLE"
	[ "$KEEP" -eq 0 ] && rm -rf "$RUN/payload"
	exit 3
fi

echo "$RESULT"
[ "$KEEP" -eq 0 ] && rm -f "$RUN/disk.qcow2" "$RUN/payload.iso" "$RUN/seed.iso"
case "$RESULT" in
	"XFW_TEST_RESULT: PASS") exit 0 ;;
	*) exit 1 ;;
esac
