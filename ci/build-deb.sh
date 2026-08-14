#!/bin/bash
#
# Build the xFW .deb for a target distro inside a container of that distro, so
# the binary links against that distro's library sonames.
#
# Building on Ubuntu and installing on Debian does not work: the gRPC and boost
# sonames differ (Debian uses the t64 variants), so the package is uninstallable.
#
# Usage: ci/build-deb.sh --distro debian-13 --out ./artifacts [--src .]
#
set -euo pipefail

DISTRO="debian-13"
OUT="$(pwd)/artifacts"
SRC="$(pwd)"

while [ $# -gt 0 ]; do
	case "$1" in
		--distro) DISTRO="$2"; shift 2 ;;
		--out)    OUT="$2"; shift 2 ;;
		--src)    SRC="$2"; shift 2 ;;
		*) echo "unknown argument: $1" >&2; exit 2 ;;
	esac
done

case "$DISTRO" in
	debian-13)    IMAGE="debian:trixie" ;;
	debian-12)    IMAGE="debian:bookworm" ;;
	ubuntu-24.04) IMAGE="ubuntu:24.04" ;;
	*) echo "error: unsupported distro '$DISTRO'" >&2; exit 2 ;;
esac

SRC="$(cd "$SRC" && pwd)"
mkdir -p "$OUT"

# bpftool is easy to miss and fails silently: the Makefile redirects
# `bpftool btf dump ... > vmlinux.h`, so without it you get an empty header and
# ~20 bogus "unknown type name 'uint8_t'" errors that look like an include-path
# problem. On Ubuntu it arrives via linux-tools-generic, on Debian it is its own
# package.
COMMON_DEPS="git curl cmake make g++ pkgconf jq clang-19 clang-tools-19 \
libboost-all-dev flatbuffers-compiler libflatbuffers-dev libprotobuf-dev \
libgrpc++-dev libfmt-dev libspdlog-dev libmaxminddb-dev libbpf-dev \
libgtest-dev libxxhash-dev libbenchmark-dev xdp-tools dpkg-dev debhelper fakeroot"

case "$DISTRO" in
	debian-*)  EXTRA_DEPS="bpftool" ;;
	ubuntu-*)  EXTRA_DEPS="linux-tools-common linux-tools-generic" ;;
esac

echo "==> building for $DISTRO in $IMAGE"

docker run --rm \
	-v "$SRC":/src \
	-v "$OUT":/out \
	-e DEBIAN_FRONTEND=noninteractive \
	-e DEPS="$COMMON_DEPS $EXTRA_DEPS" \
	"$IMAGE" bash -euo pipefail -c '
		apt-get update -qq
		# shellcheck disable=SC2086
		apt-get install -y -qq $DEPS >/dev/null

		command -v bpftool >/dev/null || {
			echo "error: bpftool missing; vmlinux.h generation would silently produce an empty file" >&2
			exit 1
		}

		# Work on a copy so the checkout stays clean for other matrix legs.
		cp -a /src /build && cd /build
		git config --global --add safe.directory /build 2>/dev/null || true

		make -j"$(nproc)"

		# Guard against the silent-empty-header failure mode.
		test -s BUILD/include/vmlinux.h || { echo "error: vmlinux.h is empty" >&2; exit 1; }

		./pkg/build.sh
		find / -maxdepth 3 -name "tempesta-xfw_*.deb" -newermt "-60 min" -exec cp {} /out/ \;
		ls -l /out/*.deb
	'

echo "==> artifacts in $OUT"
ls -1 "$OUT"/*.deb
