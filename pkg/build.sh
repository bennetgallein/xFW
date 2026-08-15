#!/bin/bash

set -euo pipefail

PACKAGE_DIR="./PACKAGE"
DEBIAN_SOURCE="./pkg"

rm -rf "$PACKAGE_DIR"
mkdir -p $PACKAGE_DIR
cp -R "${DEBIAN_SOURCE}/." "${PACKAGE_DIR}"
cd "$PACKAGE_DIR" && dpkg-buildpackage -us -uc -b -d
# -d: skip dpkg-checkbuilddeps. Build-Depends only lists debhelper-compat;
# the actual toolchain (clang-19, boost, grpc, ...) is the same one documented
# in the top-level README and is expected to already be installed.
