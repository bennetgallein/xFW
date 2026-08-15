# VM-based build and load testing for xFW

## Why this exists

xFW's failures are kernel-side. The ones that cost us real time were:

- `Extension program changes packet data, while original does not` — the libxdp
  dispatcher in xdp-tools 1.5.4 refusing the program.
- `invalid variable-offset read from stack` — the 6.12 verifier rejecting the
  TCP options parser that 6.8 accepted.
- `BPF program is too large. Processed 1000001 insn` — the verifier's
  instruction budget.

None of these can be caught by compiling. They only appear when the program is
loaded against a **real kernel** with **real netdevs**. That rules out testing
in a container, because a container shares the host kernel: on a GitHub runner
you would be testing the runner's `-azure` kernel rather than the distro kernel
you actually ship for.

So: build in a container of the target distro, then boot that distro's cloud
image in QEMU and load the programs there.

## Layout

| File | Role |
|---|---|
| `ci/build-deb.sh` | Builds the `.deb` inside a container of the target distro |
| `ci/vm-test.sh` | Boots a throwaway VM and runs the load test on its kernel |
| `ci/guest-test.sh` | The test itself, executed inside the VM |
| `.github/workflows/vm-test.yml` | Matrix over distro/kernel on GitHub Actions |

## Local use

Needs `qemu-system-x86_64`, `qemu-img`, `genisoimage`, `curl` and `docker`.

```sh
./ci/build-deb.sh --distro debian-13 --out ./artifacts
./ci/vm-test.sh   --distro debian-13 \
                  --deb ./artifacts/tempesta-xfw_*.deb \
                  --rules examples/xfw-http-rules.conf
```

Exit codes: `0` pass, `1` fail, `3` inconclusive (VM did not boot or produced
no result line). On failure the VM console log is left in `.vm-test/<distro>/`;
that is where the verifier output lives.

Add `--keep` to retain the disk image for poking at a failure by hand.

## What the guest test asserts

1. The package installs, with its dependencies resolvable on that distro.
2. `xfwctl --start` succeeds and reports BPF maps available.
3. An XDP program is attached to a real netdev.
4. A TC program is attached (either `clsact/egress` or, with the custom loader,
   `tcx/egress`).
5. A ruleset **with `tcp_syncookies` enabled** loads. This matters: the TCP
   options parser is the code that failed the verifier, and an
   evaluation-mode-only ruleset does not exercise it.
6. `xfwctl --stop` detaches cleanly.

## Notes and gotchas this encodes

- **Build on the distro you ship for.** An Ubuntu-built binary will not install
  on Debian: the gRPC and boost sonames differ (Debian uses the `t64` variants).
- **`bpftool` must be present at build time.** The Makefile does
  `bpftool btf dump ... > vmlinux.h`; without the tool the redirect still
  creates the file, empty, and the build fails with about twenty misleading
  `unknown type name 'uint8_t'` errors. `build-deb.sh` installs it explicitly
  (`bpftool` on Debian, `linux-tools-generic` on Ubuntu) and then asserts the
  header is non-empty.
- **`jq` is required at runtime** by `xfwctl` to parse `xfw.json`. It is not in
  the package `Depends`; without it `xfwctl --start` silently discards the
  config and reports an empty device list with no error. `guest-test.sh`
  installs it and notes the gap.
- **KVM is optional.** `vm-test.sh` uses it when `/dev/kvm` is readable and
  writable, and falls back to TCG emulation otherwise, so the same script runs
  on a workstation, a Proxmox host, or a GitHub runner.
- **The kernel matrix is the point.** Ubuntu 24.04 ships 6.8 and Debian 13
  ships 6.12; that difference is what the whole class of bugs turns on. Adding
  a new row to the matrix is how you get early warning on the next kernel.
