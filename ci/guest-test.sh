#!/bin/bash
#
# Runs INSIDE the test VM. Installs the xFW package and proves the BPF programs
# actually load and attach on this VM's real kernel.
#
# This is the part containers cannot do: the failures we care about
# (BPF verifier rejections, XDP/TCX attach) only appear against a real kernel
# with real netdevs.
#
# Prints exactly one result line for the host to grep:
#     XFW_TEST_RESULT: PASS
#     XFW_TEST_RESULT: FAIL <reason>
#
set -u

DEB="${1:-/mnt/xfwtest/xfw.deb}"
IFACE="xfwtest0"
FAILED=0
FAILREASON=""

say()  { echo "### $*"; }
fail() { FAILED=1; [ -z "$FAILREASON" ] && FAILREASON="$*"; echo "!!! FAIL: $*"; }

say "kernel:  $(uname -r)"
say "distro:  $(. /etc/os-release && echo "$PRETTY_NAME")"
say "btf:     $(test -r /sys/kernel/btf/vmlinux && echo present || echo MISSING)"

# ---------------------------------------------------------------- install ----
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq >/dev/null 2>&1
# jq is required by xfwctl to parse xfw.json. It is not currently in the
# package Depends; without it xfwctl silently discards the config and reports
# an empty device list, so install it explicitly and flag the gap.
if ! dpkg-query -W jq >/dev/null 2>&1; then
	say "note: jq not pulled in by package Depends, installing explicitly"
fi
apt-get install -y -qq jq >/dev/null 2>&1
if ! apt-get install -y -qq "$DEB" >/tmp/install.log 2>&1; then
	tail -20 /tmp/install.log
	fail "package install failed"
	echo "XFW_TEST_RESULT: FAIL $FAILREASON"
	exit 1
fi
say "installed: $(dpkg-query -W -f='${Version}' tempesta-xfw 2>/dev/null)"

# --------------------------------------------------------------- configure ---
install -d -m 0755 /etc/tempesta /var/log/tempesta
ip link del "$IFACE" 2>/dev/null
ip link add "$IFACE" type dummy || fail "cannot create test interface"
ip link set "$IFACE" up

cat > /etc/tempesta/xfw.json <<EOF
{
    "devices": "$IFACE",
    "devices-mode": "skb",
    "event-logging": "off",
    "mgr-args": "--listen 127.0.0.1"
}
EOF

# ------------------------------------------------------------------- start ---
say "xfwctl --start"
if ! /opt/tempesta/bin/xfwctl --start 2>&1 | tee /tmp/start.log; then
	fail "xfwctl --start returned non-zero"
fi

# The loader writes its libbpf/verifier log under /tmp/tempesta/xfw. Surface it
# on failure: that is where "BPF program is too large" and
# "invalid variable-offset read from stack" show up.
if grep -qiE "error|failed" /tmp/start.log; then
	fail "loader reported an error"
	for f in $(ls -t /tmp/tempesta/xfw/*-load.* /tmp/tempesta/xfw/xdp-loader.* 2>/dev/null | head -3); do
		echo "----- $f -----"
		grep -iE "too large|invalid variable-offset|Extension program|failed to load|Processed [0-9]+ insn" "$f" | tail -10
	done
fi

# ------------------------------------------------------------------ verify ---
STATUS="$(/opt/tempesta/bin/xfwctl --status 2>&1)"
echo "$STATUS" | sed -n '1,8p'

echo "$STATUS" | grep -q "BPF maps:.*available"      || fail "BPF maps not available"
echo "$STATUS" | grep -q "Management daemon:.*active" || fail "management daemon not active"
ip -d link show "$IFACE" | grep -qE "xdp"             || fail "no XDP program attached to $IFACE"

# TC is attached either as clsact/egress (old) or tcx/egress (custom loader).
echo "$STATUS" | grep -qE "clsact/egress|tcx/egress"  || fail "no TC program attached"

# ------------------------------------------------------------------- rules ---
# Push a real ruleset that ENABLES tcp_syncookies, so the TCP options parser
# is actually exercised. That parser is what failed the verifier on 6.12.
RULES=/opt/tempesta/examples/xfw-http-rules.conf
[ -f "$RULES" ] || RULES=/mnt/xfwtest/xfw-http-rules.conf
if [ -f "$RULES" ]; then
	say "pushing ruleset (tcp_syncookies enabled): $RULES"
	if /opt/tempesta/bin/tfw push --conf "$RULES" 2>&1 | tee /tmp/push.log | tail -2; then
		grep -q "successfully" /tmp/push.log || fail "rule push did not report success"
	else
		fail "tfw push failed"
	fi
	/opt/tempesta/bin/xfwctl --status 2>&1 | grep -q "Filtering rules:.*loaded" \
		|| fail "rules not loaded after push"
else
	say "note: no ruleset found, skipping rule push"
fi

# -------------------------------------------------------------------- stop ---
/opt/tempesta/bin/xfwctl --stop >/dev/null 2>&1
ip -d link show "$IFACE" 2>/dev/null | grep -qE "xdp" && fail "XDP still attached after --stop"
ip link del "$IFACE" 2>/dev/null

# ------------------------------------------------------------------ result ---
if [ "$FAILED" -eq 0 ]; then
	echo "XFW_TEST_RESULT: PASS"
else
	echo "XFW_TEST_RESULT: FAIL $FAILREASON"
fi
exit "$FAILED"
