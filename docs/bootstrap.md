# Bootstrap: the stage0 toolchain

The toolchain compiles Wolframite with zero Zig at compile time, but the
repository cannot yet build itself: the Zig seed tree still bootstraps the
first `wfc`, and it is scheduled for removal. Its replacement is **stage0** —
a pinned, immutable release tag holding the last complete toolchain built by
Zig CI, published in the layout ore already resolves. Every later stage is
built by Wolframite binaries alone.

## Contents

The `stage0-v1` release carries one archive per platform
(`stage0-linux-x86_64.tar.gz`, `stage0-windows-x86_64.zip`), each unpacking to:

| Path | What it is |
|---|---|
| `bin/ore` | the package manager/CLI (still the Zig seed build) |
| `bin/wfc` | the self-hosted compiler: frontend, Tungsten backend, Ferro linker |
| `lib/wfr_std` | the Wolframite-built runtime archive (`libwfr_std.a` / `wfr_std.lib`) |
| `lib/wfr_abi_host` | the `wfr_abi` host shim archive, linked on demand |
| `lib/wfr_std_sys*` | the runtime's platform sys object (`sys_linux.wfr` / `sys_windows.wfr`) |
| `lib/wfr_backend` | the backend boundary object (`host.wfr` compiled to an object) |

The dev release assets (`ore-<platform>`) stage exactly the same layout, so
`ore update` clients and fresh installs see one shape everywhere.

## The layout ore resolves

ore finds its libraries in this order, first match wins:

1. `zig-out/lib` in the working directory (the in-repository build),
2. `<exedir>/../lib` — a binary installed as `<prefix>/bin/ore` reads
   `<prefix>/lib`, so a stage0 unpacked to any prefix works with no other
   setup,
3. `/usr/local/wolframite/lib` (the POSIX system install).

`wfc` is looked up at `wfr-bin/wfc` or `zig-out/bin/wfc` in the working
directory, or by explicit `--compiler <path>`.

## How the ladder consumes it

| Stage | Built by | Result |
|---|---|---|
| 0 (`stage0-v1`) | the last Zig CI run | the pinned archive above |
| 1 | stage-0 wfc | current wfc from source, on the Wolframite-built runtime archive |
| 2 | stage-1 wfc | ore from source (`src/ore/wfr/`) |
| 3 | stage-2 ore + wfc | wfc rebuilt by itself; fixed point through the smelt path |
| flip | — | CI's primary path = fetch stage0 → `ore smelt bootstrap test parity` |

Until the smelt bootstrap takes over, the ladder runs through the existing
scripts: `scripts/build-wfc.ps1` builds the whole toolchain from source. It
honors `WOLFRAMITE_ORE` — point it at a prefix's ore and the ladder runs with
the installed toolchain. That is also how CI verifies a staged archive:
`scripts/stage-toolchain.ps1` packs the layout above,
`scripts/verify-stage0.ps1` unpacks it to a scratch prefix, builds and runs a
program against the prefix alone, and re-runs the ladder through the installed
ore.

## Cutting the pin

The `stage0` workflow (manual dispatch) runs the full suite on both platforms,
stages and verifies the archives, then tags `stage0-v1` at the dispatched
commit. It refuses to run when the tag already exists.

```
gh workflow run stage0.yml
```

Until the pin is finalized (CI's flip to the self-hosted pipeline), it may be
re-cut from a green commit by deleting the tag and release and re-running the
workflow — a deliberate act, never a side effect of another change.

## Re-pin policy

The pin is immutable once finalized. Re-pinning requires its own recorded
decision with a rationale; it may never be absorbed silently into other work.

## Stage-0 compatibility rule

The tree must remain compilable by the pinned stage-0 wfc. CI enforces this
every run, because the bootstrap starts there. Syntax and semantics are frozen
(ADR-0001), so this should hold by construction; a violation is a
bootstrap-breaking change and requires an explicit re-pin with a recorded
rationale.

## Fetching a stage0

Download the archive for the host platform from the `stage0-v1` release and
unpack it to a prefix:

```sh
# Linux
mkdir -p ~/wolframite-stage0
tar -xzf stage0-linux-x86_64.tar.gz -C ~/wolframite-stage0
~/wolframite-stage0/bin/ore -V
```

```powershell
# Windows
Expand-Archive stage0-windows-x86_64.zip -DestinationPath "$HOME\wolframite-stage0"
& "$HOME\wolframite-stage0\bin\ore.exe" -V
```
