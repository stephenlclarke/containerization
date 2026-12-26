# Sources for the optional ARM64 runc guest

The guest contains the `runc.arm64` binary from the
[runc v1.5.1 release](https://github.com/opencontainers/runc/releases/tag/v1.5.1)
at `/sbin/runc`. The default guest does not contain this binary.

Upstream identifies two libraries statically linked into this binary:
libseccomp 2.6.0 (LGPL-2.1) and libpathrs 0.2.5 (MPL-2.0).
The companion directory contains the three original source archives from the
same release, plus the top-level runc licence and notice from the runc archive.
Keep these materials with the runc guest. They describe the runc component,
not the other programs in the guest.

`UPSTREAM.sha256` identifies the three source archives and the binary in the
guest. `GUEST-RUNC.sha256` at the root of the candidate bundle identifies
the exported OCI archive and all companion files. From that directory, run
`shasum -a 256 -c GUEST-RUNC.sha256` to check the bundle. This checks file
integrity; it does not establish that a VM has booted the guest.
