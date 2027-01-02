# Self-hosting port notes

Living document for the Wolframite self-hosting port: the Zig toolchain
(frontend `compiler/`, Tungsten backend + Ferro linker `libs/backend/src/`,
wfr_std runtime `libs/std/src/`, and the compile-driving half of ore
`src/ore/`) is being re-implemented in Wolframite itself. This file records
the module map, the cleanup ledger, the parity policy, and the corpus manifest
that every parity gate compares against.

Normative references: `docs/syntax.md` and `docs/semantics.md` (frozen by
ADR-0001, `docs/adr/0001-syntax-freeze.md`), `docs/runtime.md`,
`docs/wfr_abi.md`, and the construct audit `docs/selfhost-checklist.md`. No
syntax changes are permitted; a port-discovered expressiveness blocker
requires an ADR, and a missing library routine gets a module under
`compiler/wfr/lib/`.

The port is a **mirror with cleanup**: the same pipeline and the same
observable behavior as the Zig seed, with deliberately restructured internals.
The Wolframite implementation lives in the tree it replaces — there is no
parallel port tree.

## 1. Port roots and layout

- `compiler/wfr/` — the **wfc program** (the self-hosted compiler binary is
  named `wfc`). One program is one import tree rooted at the entry directory:
  imports resolve to sibling files and subdirectories of the importing file
  (`docs/syntax.md` §4.5 — no parent traversal), so the wfc program is a flat
  module graph rooted at `compiler/wfr/main.wfr`, following the
  `examples/bootstrap/` pattern rather than scattering `.wfr` files across
  `compiler/`'s Zig pass folders. Layout:
  - `main.wfr` — the driver entry (reads the entry source, follows imports,
    runs the passes, drives the backend boundary and linking).
  - pass modules as sibling files: `token.wfr`/`lexer.wfr`, `ast.wfr` plus
    the parser split (`parser.wfr` driver, `parser_core.wfr` shared state,
    `parser_decls.wfr`, `parser_types.wfr`, `parser_stmts.wfr`,
    `parser_exprs.wfr`),
    `module_graph.wfr`, `types.wfr`, `resolve.wfr`, `scope.wfr`,
    `check_*.wfr`, `generics.wfr`, `definite_init.wfr`, `move_check.wfr`,
    `comptime_eval.wfr`, `lower*.wfr`, `emit_ir.wfr`.
  - `lib/` — the shared core: containers, text utilities, filesystem wrappers,
    and the one diagnostic model.
- `libs/std/wfr/` — the **wfr_std port**: `std.wfr` (entry), `abi.wfr`,
  `fmt.wfr`, `os.wfr`. Self-contained, because the runtime is the bottom layer
  and shares no source with the toolchain. This directory lives inside the
  `libs/std` submodule (Iron-Based/wfr_std): the files land upstream there and
  the parent repo bumps the pin — the same policy as Tungsten-side work.
- `src/ore/` — ore stays the Zig package manager and delegates compilation to
  the `wfc` binary; the stock `src/main.zig` / `src/root.zig` scaffold is
  deleted (the seed build produces ore as its only executable).
- The **Zig seed** keeps its current shape and role (it builds the first
  generation of wfc from source). The restructures below land in the seed as
  folders in the area that owns each monolith: `compiler/parser/` gains the
  grammar-level submodules, `compiler/semantic/check/`, `compiler/codegen/lower/`,
  and `libs/backend/src/` layers into `ir/`, `sim/`, `x86/`, `obj/`, `ferro/`.
  The Tungsten repo remains the reference implementation and the home of the
  `wfr_abi` host shim.

**Boundary rule:** Tungsten talks to the Wolframite frontend through the
`wfr_abi` text contract — never through a Zig package import, never through
the in-process `api.zig` context. The frontend emits deterministic, versioned
`wfr_abi` IR text; the backend consumes it. During the transition the backend
is a Zig static archive reached through the `wfr_abi` host entry points; after
the backend port the same serialized contract is the in-process boundary
between the two Wolframite components: the frontend calls the backend object's
R22-mangled entry points (`___wfr_m0_wfr_abi_host_*`) across a plain object
link (S6.6).

## 2. Module map (Zig seed → wfc)

The seed-side folders and the wfc-side modules correspond 1:1 through this
map. Rows marked *seed-only* stay in Zig by decision.

### 2.1 Frontend (`compiler/`)

| Zig module | wfc module | Notes |
|---|---|---|
| `lexer/token.zig` | `token.wfr` | packed span `{start, len, line, col}`; payload as a tagged enum; one keyword-lookup function (ordered `string_eq`, no map) |
| `lexer/lexer.zig` | `lexer.wfr` | byte-oriented scanning; one `Diagnostic` model from the first pass |
| `parser/ast.zig` | `ast.wfr` | `NodeKind` tags and packed spans on every node; checked u32 handles; flat scalar payloads and region-owned child lists; canonical dump uses an explicit traversal stack (ledger row 5) |
| `parser/parser.zig`, `parser/decls.zig`, `parser/types.zig`, `parser/stmts.zig`, `parser/exprs.zig` | `parser.wfr` + `parser_core.wfr`, `parser_decls.wfr`, `parser_types.wfr`, `parser_stmts.wfr`, `parser_exprs.wfr` | one recursive-descent driver; precedence table in exactly one place; one recovery policy (sync-token sets) |
| `semantic/module_graph.zig` | `module_graph.wfr` | import graph, load order, one-load-per-normalized-path |
| `semantic/resolve.zig`, `semantic/scope.zig` | `resolve.wfr`, `scope.wfr` | decl resolution, shadowing, compiler-implicit `Option`/`Result` |
| `semantic/types.zig` | `types.wfr`, `type_inference.wfr` | structural type representation; checked u32 handles; literal and strict-width inference; canonical type dumps |
| `semantic/typecheck.zig`, `semantic/check/expr.zig`, `semantic/check/calls.zig`, `semantic/check/abi.zig`, `semantic/check/match.zig`, `semantic/check/casts.zig` | `check_context.wfr`, `check_expr.wfr`, `check_calls.wfr`, `check_match.wfr`, `check_casts.wfr` | independent passes over a shared checker context; call and lowering code share aggregate ABI classification |
| `semantic/generics.zig` | `generics.wfr` | constraints, instance cache |
| `semantic/definite_init.zig` | `definite_init.wfr` | flow-sensitive delayed initialization and closure-capture checks |
| storage/borrow/escape checks within `semantic/typecheck.zig` | `borrow_check.wfr`, `escape_check.wfr` | lexical shared/exclusive borrows, mutation targets, and conservative local/region origin propagation |
| `semantic/move_check.zig` | `move_check.wfr` | explicit moves, partial aggregate places, restoration, and control-flow joins |
| comptime evaluation (within the semantic passes) | `comptime_eval.wfr` | constant blocks, function evaluation, builtin roster |
| `codegen/lower.zig` | `lower.wfr`, `lower_fns.wfr`, `lower_flow.wfr`, `lower_calls.wfr`, `lower_aggregates.wfr`, `lower_closures.wfr` | split by feature family |
| `src/ore/compile.zig`+`link.zig` (the compile-driving half) | `main.wfr` + `driver.wfr` + `commands.wfr` + `host.wfr` + `request.wfr` + `snapshot.wfr` | the stage-1 driver: one program rooted at `main.wfr`, the host boundary behind extern declarations, the command line via the request file (§4.1.2); the run/test/trace/disasm commands and the R62d test main land with S8.2 |
| `codegen/string.zig` | `emit_ir.wfr` | frontend-side writer producing canonical `wfr_abi` text; shares the one spellings/canonicalization table with printer and reader (ledger row 10) |
| `diagnostics.zig` | `lib/diagnostics.wfr` | the one `Diagnostic` model (code, span, message, notes) shared frontend-wide (ledger row 12) |
| `prelude.zig` | `prelude.wfr` | prelude roster per ADR-0001 |
| `formatter.zig` | — (deferred) | the source formatter port (`wfc fmt`) is dev tooling, deliberately out of scope; the `fmt.zig` alias shim was removed (ledger row 7) |
| `coverage.zig` | — (seed-only) | coverage instrumentation is diagnostic tooling; stays in the Zig seed |
| `smeltfile.zig`, `link_description.zig` | — (seed-only) | build/link descriptions are ore-side inputs; stay Zig with ore |
| `root.zig` | the import graph rooted at `main.wfr` | Zig package imports as module glue are replaced by the relative-file module graph (ledger row 13); the dual `fmt`/`smelt` exports are removed (ledger row 7) |

### 2.2 Backend and linker (`libs/backend/src/`)

Seed-side target folders: `ir/` (ir, reader, verify_ir), `sim/`, `x86/`
(codegen, disasm, check_codegen), `obj/` (obj_elf, obj_pe), `ferro/` (ferro*);
`api.zig`/`root.zig` stay at `src/` root. The port lives in its own program root
at `libs/backend/src/wfr/` (inside the Tungsten repo) with flat modules and its
own `lib/`; the wfc program root keeps only the frontend.

| Zig module | port module (`libs/backend/src/wfr/`) | Notes |
|---|---|---|
| `ir.zig` | `ir.wfr` | IR model + canonical printer |
| `reader.zig` | `reader.wfr` | `wfr_abi` text → IR, line:col diagnostics |
| `verify_ir.zig` | `verify.wfr` | verifier |
| `sim/sim.zig` | `sim.wfr` | instruction semantics, memory model, trap |
| `codegen.zig` | `x86.wfr` | x86-64 instruction encoder; seed side lands the `x86/` layer (`codegen`, `check_codegen`, `disasm`) |
| `disasm.zig` | `disasm.wfr` | disassembler for `wfc disasm` byte-parity; rendered through the boundary's `wfr_abi_host_disasm` entry point (§18 of docs/wfr_abi.md) |
| `obj_elf.zig`, `obj_pe.zig` | `obj_elf.wfr`, `obj_pe.wfr` | relocatable object emission |
| `ferro_reader.zig`, `ferro_types.zig` | `be_ferro_reader.wfr`, `be_ferro_types.wfr` | relocatable ELF/COFF reading, archive merge, and the object/relocation model |
| `ferro.zig`, `ferro_resolver.zig`, `ferro_reloc.zig` | `be_ferro_link.wfr`, `be_ferro_resolver.wfr` | symbol resolution, section merging/layout, `wfr_std_*` runtime symbol resolution |
| `ferro_elf.zig`, `ferro_pe.zig` | `be_ferro_elf.wfr`, `be_ferro_pe.wfr` | ELF/PE executable emission |
| `host.zig` (the `wfr_abi_host` archive) | `host.wfr` | the boundary entry module (program root): version, parse, verify, emit object, destroy, and the link entry. The seed archive stays for the seed path; the link entry forwards to its Ferro until the linker port |
| `api.zig`, `root.zig`, `main.zig` | — (seed-only / host shim) | the in-process Zig API is replaced by the `wfr_abi` text boundary (ledger row 9); the host entry-point shim lives upstream in Tungsten |
| `check_codegen.zig`, `closure_tests.zig`, `coverage.zig` | — (seed-only) | checker/test scaffolding; stay in the Zig seed |

### 2.3 Runtime (`libs/std/src/`)

| Zig module | wfc module | Notes |
|---|---|---|
| `std.zig` | `libs/std/wfr/std.wfr` | runtime entry; defines every `wfr_std_*` contract function |
| `abi.zig` | `libs/std/wfr/abi.wfr` | descriptor layout helpers; `build_string` is the runtime-owned allocation (descriptor + copied bytes) |
| `fmt.zig` | `libs/std/wfr/fmt.wfr` | itoa/utoa/hex and the shortest round-trip f64 renderer (Ryu over the compact power-of-five tables) |
| `os.zig` | `libs/std/wfr/os.wfr` | alloc/free, regions, memcpy/memset, descriptor and filesystem I/O, assert/panic — portable over the `wfr_std_sys_*` seam |
| — | `libs/std/wfr/sys_windows.wfr` | the Windows sys member: the `wfr_std_sys_*` surface over kernel32 (allowlisted imports) |
| — | `libs/std/wfr/sys_linux.wfr` | the Linux sys member: the same surface over the raw syscall stubs |
| — | `libs/std/wfr/pack.wfr` | the archive writer (GNU `ar` container) plus the Linux raw-syscall stub member |
| — | `libs/std/wfr/behavior*.wfr` | the per-symbol behavior suite, linked against both runtimes and compared |
| `build.zig` (the Zig static lib) | `scripts/build-wfc.ps1` packaging step | the archive is produced by the packer from the wfc-built members |

Runtime build rules (the runtime-exports mode):

- The runtime program is compiled with the `runtime-exports` request flag
  (ore's `--runtime-exports`). The resolver exempts the program's
  body-bearing `wfr_std_*` definitions from the runtime-symbol collision
  check, and the lowerer emits them like `main`: no hidden environment
  parameter and the bare symbol name, so each definition is the C-ABI
  function the compiler's `extern_call` sites expect (docs/wfr_abi.md §13
  keeps their exact spelling as the object symbol).
- Contract functions never call each other through the internal ABI — a
  bare-ABI callee would read the null environment as its first parameter —
  so shared logic lives in internal helpers (`compare_impl`,
  `write_stdout`, `owned_decimal`).
- The runtime program's module-scoped names use the `__wfr_rt_` prefix
  (functions and the literal pool alike). Two independently compiled
  programs reuse the `__wfr_m0_` names, and the runtime joins every link —
  without the distinct prefix its literals would resolve to the linked
  program's.
- Narrow (`i32`/`u8`) parameters do not survive the current backend's
  internal-call marshaling on this path: the exit status travels as
  `usize` through `exit_impl`, computed helpers return `u64` and cast at
  the assignment, and call-result aggregates are hoisted to locals before
  further use (the port conventions' call-result rule).
- The runtime and sys members pass distinct literal-pool prefixes
  (`runtime-exports` → `__wfr_rt_m`, `sys-exports` → `__wfr_sy_m`), so the
  three independently compiled programs that share one link never unify
  each other's string literals. The sys members pass both flags
  (ore's `--sys-exports` implies the runtime export rules and swaps only
  the pool prefix).
- The x86 frame-size formula changed on both implementations: frames are a
  multiple of 16, with the +8 reserved for `_main` (the entry stub calls it
  at RSP ≡ 0 mod 16; every other function enters at ≡ 8 after the caller's
  push). The old formula (always +8) left every non-entry function's calls
  8 off, which surfaced as faults in the runtime's own kernel32 calls and
  alternated with call depth. The checked-in H6 object snapshots and the
  focused x86/object record corpora were regenerated for both targets;
  `.wfir` (H5) snapshots are unchanged.

### 2.4 ore (`src/ore/`)

Stays Zig. ore keeps packages/manifest/update and delegates compilation to the
`wfc` binary — the in-process seed pipeline answers only to `--compiler seed`
(the bootstrap path); `wfc` owns `build/run/test/disasm/trace` directly. The
stock `src/main.zig`/`src/root.zig` scaffold is deleted (ledger row 8), so ore
is the seed build's only executable.

## 3. Cleanup ledger

Each row names the restructure that closes it — the folder layout on the Zig
side, the module split on the wfc side. Rows must be closed (implemented or
re-decided with recorded rationale) before the Zig tree is retired to the
bootstrap seed. Status is **open** for every row at the start of the port.

| # | Zig wart today | Cleanup decision | Seed-side target | Status |
|---|---|---|---|---|
| 1 | `semantic/typecheck.zig` monolith (8,737 lines) | Four independent passes over a shared checker context: expression typing; call + ABI checking; match/pattern + exhaustiveness; cast matrix. wfc mirrors them as sibling `check_*.wfr` modules | `compiler/semantic/check/` | **closed** — expression, call, shared ABI, match/pattern, and cast modules landed on both implementations; non-exhaustive fallback remains runtime behavior |
| 2 | `codegen/lower.zig` monolith (6,591 lines) | Split by feature family: fn/module scaffolding, control flow, calls + ABI, aggregates, closures, `?`/defer/regions | `compiler/codegen/lower/` | **closed (re-decided)** — the wfc side carries the complete split (`lower.wfr` shared state + `lower_fns`/`lower_flow`/`lower_calls`/`lower_aggregates`/`lower_closures`, with `?`/defer/region flush in `lower_flow`); the seed side landed `{fns,flow,calls}.zig` and keeps `lower.zig` for the rest. The seed is retired to the bootstrap role, so the remaining Zig-side move is moot; the split is final on the implementation that now owns the language |
| 3 | `parser/parser.zig` single file (2,834 lines) | Parser split by grammar level — `decls`, `types`, `stmts`, `exprs` beside the one recursive-descent driver; precedence table in exactly one place; one recovery policy | `compiler/parser/` submodules | **closed** |
| 4 | `libs/backend/src/` flat 20-file directory | Layered folders: `ir/`, `sim/`, `x86/`, `obj/`, `ferro/`; `api.zig`/`root.zig` stay at `src/` root | `libs/backend/src/` layers | **closed** — `ir/` (ir, reader, verify_ir), `sim/`, `x86/` (codegen, check_codegen, disasm), `obj/` (obj_elf, obj_pe), and `ferro/` (ferro, ferro_reader, ferro_types, ferro_reloc, ferro_resolver, ferro_elf, ferro_pe) all landed; `api.zig`/`root.zig` remain at the root |
| 5 | Enum-backed handle pools (`@backingInt`/`@fromBackingInt` idioms) | Plain u32-index newtype structs with checked constructors | `types`/symbols on both sides | **closed (re-decided)** — every ported pool uses checked u32-index handles with bounds-checked constructors (`ast.wfr`, `types.wfr`, IR module); the seed keeps its enum-backed handles as-is, since the seed is retired to the bootstrap role |
| 6 | Anonymous struct namespaces for helper fns | Module-level free functions or closures | throughout | **closed (re-decided)** — the wfc modules use module-level free functions throughout (with small closures for loop-local state); the seed's struct namespaces stay with the retired seed |
| 7 | Alias shims: `fmt.zig`, `smelt` alias, dual exports in `root.zig` | One formatter module, explicit names, no re-export chains | at retirement | **closed** — `compiler/fmt.zig`, the `fmt`/`smelt` aliases, and the dual test imports were removed; `formatter` and `smeltfile` are the only names |
| 8 | Stock scaffold `src/main.zig` / `src/root.zig` | Deleted at retirement | `src/` | **closed** — the stock hello-world executable, its library module, the `run` step, and their test suites are deleted; the build graph now has ore as its only binary |
| 9 | Frontend ↔ Tungsten coupled by the in-process Zig `api.zig` | Only `wfr_abi` text crosses the boundary, in both the host-shim and post-port configurations | host shim + backend swap | **closed** — wfc links the Wolframite backend object and drives parse → verify → emit object → link through its mangled boundary entry points; the Zig `api.zig` remains only inside the seed's own pipeline, which is the seed's role |
| 10 | IR builder (`api.zig`) and printer as separate canonicalization paths | One spellings/canonicalization table shared by emitter, printer, and reader; round-trip tests keep them honest | emitter + `reader.wfr` | **closed (re-decided)** — the port trees cannot import across their roots, so each component owns a copy of the table: the frontend's in `compiler/wfr/emit_ir.wfr` (spellings, canonical writer, 160-snapshot round-trip) and the backend's in `libs/backend/src/wfr/ir.wfr` (printer) + `reader.wfr` (inverse spellings). Both copies are pinned byte-identical to the seed printer by the same corpus: the emitter manifest round-trip and the backend reader round-trip (`print∘parse` over all 160 snapshots). |
| 11 | Ferro's seven files layered by accident of growth | Explicit layering inside `ferro/`: object reader → resolution → layout → executable emission | `libs/backend/src/ferro/` | **closed** — the folder landed with the reader/relocation model (`ferro_reader`, `ferro_types`), resolution and layout (`ferro`, `ferro_resolver`, `ferro_reloc`), and executable emission (`ferro_elf`, `ferro_pe`); the wfc mirrors (`be_ferro_*.wfr`) follow the same layering and are pinned by the seed record corpora (§5.20, §5.21) |
| 12 | Diagnostics constructed ad hoc per pass | One `Diagnostic` model (code, span, message, notes) shared frontend-wide from the first ported pass | `lib/diagnostics.wfr` | **closed** |
| 13 | Zig package imports (`@import("Tungsten")`, `"compiler"`) as module glue | The wfc program rooted at `compiler/wfr/` as a relative-file module graph; ore builds the entry | `compiler/wfr/main.wfr` | **closed** — the driver's build command runs the wfc program from the request file; ore delegates to it (`--compiler`) |
| 14 | Per-pass arena discipline implicit | Every pipeline stage owns a region; the driver resets per compilation unit — no global state; audited in the hardening sweep | wfc driver | **closed** — one command per process inside one region, asserted by allocation count in `main.wfr` and by every manifest check's region-release test; the post-retirement sweep re-audits per-stage reuse as its own gate |

## 4. Parity policy and harness levels

Differential parity against the Zig seed is the safety net. The seed's outputs
are deterministic (byte-identical IR text and object bytes), so every ported
pass is gated by comparing Wolframite vs Zig over the corpus manifest in §5.

Harness levels (each a snapshot compared byte-for-byte):

- **H1** — token-stream dump
- **H2** — canonical AST dump (deterministic traversal, stable spelling)
- **H3** — accept/reject decisions + diagnostics counts (statement-level)
- **H4** — symbol + mangle-set dump
- **H5** — `.wfir` bytes
- **H6** — object bytes (ELF64/PE/COFF per target)
- **H7** — linked-binary run output

Rules:

1. **Byte parity is the default gate** at every level reached. Nothing is
   "ported" until it is indistinguishable, or the divergence is explicit and
   documented in this file.
2. A deliberate divergence (cleanup may reorder output) must state the
   divergence here; its gate then falls back to documented equivalence
   (behavioral parity of run outputs, reviewed disassembly diff) — never a
   silent diff.
3. **Diagnostics may improve; decisions may not.** Message text and wording are
   free; accept/reject outcomes and error counts/locations at the statement
   level must match the seed unless a behavior is explicitly re-ratified, which
   requires a `docs/semantics.md` update in the same change.
4. **Determinism lock:** double-compiling every corpus input must produce
   byte-identical `.wfir` and objects.
5. The harness accepts a "compiler under test" switch so it points at wfc
   instead of the seed with zero harness rework.
6. `wfr_abi` is a versioned contract: any boundary change — including host
   entry points — updates `docs/wfr_abi.md` and round-trip tests in the same
   change. Target state: the contract ends the port unchanged at v1.
7. Wolframite-side unit tests are source `test` decls run through the test
   command of the toolchain under test.

### 4.1 Harness operation and snapshot format

Run host verification with `zig build parity`; it is also a dependency of
`zig build test`. Regenerate baselines deliberately with
`zig build parity -- --update`. `--only <substring>` selects cases, and
`--target <triple>` selects the source-compilation target. A cross-target run
verifies H1–H6 but neither executes foreign binaries nor compares H7; updating
one preserves any existing native H7 files.

Snapshots live under `tests/parity/snapshots/<target>/<case-id>/`:

| Artifact | Level | Contents |
|---|---|---|
| `tokens.txt` | H1 | Ordered tags, byte spans, line/column, escaped lexemes |
| `ast.txt` | H2 | Structural pre-resolution AST; source spans and text, no internal node handles |
| `semantic.txt` | H3 | Accept/reject, severity counts, phase and source location per diagnostic |
| `symbols.txt` | H4 | Sorted, deduplicated function/global/extern symbol and mangle set |
| `module.wfir` | H5 | Canonical `wfr_abi` bytes |
| `module.o` / `module.obj` | H6 | Relocatable object bytes for the selected target |
| `run.status`, `run.stdout`, `run.stderr` | H7 | Native termination and exact output streams |

The producer compiles every applicable input twice. IR and object equality are
mandatory; token, AST, diagnostics, and symbol dumps are also checked for
repeatability. Checked-in `.wfir` inputs additionally require
`print(parse(input)) == input`. The bootstrap's stdin is fed from `golden.in`.

The default producer is the in-process Zig seed. `--compiler <path>` instead
invokes this external contract for every case, with no other harness changes:

```text
<compiler> snapshot <source> <output-dir> --target <triple>
           [--run|--no-run] [--stdin <path>] [--expect accept|reject]
```

The target is a canonical triple (`x86_64-unknown-linux` or
`x86_64-microsoft-windows`). A successful snapshot invocation writes the
applicable artifacts above; a rejected source is a successful H1–H3 snapshot,
not a producer failure. `--compiler seed` explicitly selects the in-process
producer. The installed `zig-out/bin/wolframite-parity` executable implements
both sides of this protocol.

Run invocations spawn the linked program with only its own path as `argv[0]`
and the caller's environment plus one fixed variable,
`WOLFRAMITE_PARITY_PROBE=parity-probe-value`, so run output that reads the
environment stays deterministic (`examples/argv_env.wfr`). A producer whose
snapshot mode captures child output must set the same variable to match the
seed's H7 bytes.

Two case classes opt out of parts of this pipeline. **Heavy** cases (the
toolchain's own trees, §5.23) are skipped by the external producers unless
`--heavy` is passed — a wfc snapshot of a compiler-scale input costs two
full self-compiles — while the in-process seed producer always includes
them. **Determinism-only** cases (`snapshot = false`) are compiled twice per
target with the producer's determinism and accept/reject assertions, but no
snapshot is compared or written: the H1–H4 dumps of a compiler-scale input
would outweigh the rest of the corpus checked together, and their object
parity across pipelines is pinned by the fixed point (§4.1.3) instead.

The Wolframite scanner's dedicated H1 check is run from the repository root:

```text
zig build parity
zig build ore -- test compiler/wfr/token_parity.wfr
```

The first command generates the documentation-fence sources used by the check.
`compiler/wfr/token_parity.manifest` then maps every source module in the
example, negative, and documentation corpora to its checked-in `tokens.txt`
section. The Wolframite dump must match all 111 sections byte-for-byte, and the
test checks that its ambient region releases all corpus allocations. Focused
scanner tests cover EOF spans after every line-ending and trailing-construct
family, arbitrary escaped bytes, escaped newlines, NUL and non-ASCII bytes,
truncated token families, and exact error locations. On mismatch, the check
prints both complete snapshot sections.

The lexer performance smoke is the direct `wfr-bin/token_parity.exe` run after
the test build. On 2026-12-14, five Windows x86_64 debug runs on an AMD Ryzen 5
5625U processed 115,280 source bytes in 0.639–1.048 seconds wall-clock (median
0.939 seconds). This includes process startup, file I/O, snapshot comparison,
and all scanner unit tests, so it is a conservative bound on corpus lexing. The
recorded reference-host budget is **2.0 seconds**; exceeding it requires
investigation before the lexer performance gate is considered green.

The Wolframite AST's dedicated H2 check is run from the repository root:

```text
zig build parity
zig build ore -- test compiler/wfr/ast_parity.wfr
```

It shares `token_parity.manifest` with H1 and derives the corresponding `ast.txt`
path for each module. `compiler/wfr/ast.wfr` reconstructs a region-owned AST from
each seed canonical dump and serializes it with the Wolframite writer. All **108**
available AST sections match byte-for-byte; the remaining **3** sections are the
expected lexer-error `unavailable` records, which are independently regenerated
and compared. Focused tests cover literals, expressions, declarations, types,
statements, control flow, closures, propagation, regions, comptime forms, and the
post-resolution `fn_ref` spelling.

The bridge isolates the AST model and canonical serializer from source parsing;
native parser output will feed the same model and writer directly. Persisted
nodes use a `NodeKind` tag, a packed span, checked nonzero u32 child handles,
flat scalar payload columns, and region-owned list descriptors. Canonical output
omits internal handles and retains the seed's field order, source spans, escaped
text, operator spellings, and optional/`none` distinctions. Serialization uses an
explicit region-owned task stack instead of recursive descent, so deeply nested
aggregate expressions cannot exhaust the host call stack. Reconstruction also
uses per-node-family frames, and the corpus check verifies that its ambient
region releases all allocations.

The native declaration/type parser's dedicated H2/H3 check is run from the
repository root:

```text
zig build ore -- test compiler/wfr/parser_decl_parity.wfr
```

`compiler/wfr/parser_decl_parity.manifest` selects ten module sections from
`tests/parity/declarations/`: the main valid declaration/type program, its two
imports, and seven malformed declarations. Every native AST dump and
`semantic.txt` record matches the seed-generated expected bytes exactly. The
valid input covers named and aliased imports, generic functions and aggregates,
extern signatures, empty function/test bodies, shorthand bodies, module
bindings, references, arrays/slices, nested generic arguments, and function
types. The negative inputs pin extern-body/generic/main rejection, methods in
structs, a missing function body, propagation in a type, and a missing field
colon. The full manifest check also verifies that its ambient region releases
all allocations.

The complete native parser's H2 check is run from the repository root:

```text
zig build parity
zig build ore -- test compiler/wfr/parser_parity.wfr
```

It uses the full H1 manifest to parse every source module natively. All **108**
available canonical AST sections match byte-for-byte; the remaining **3**
lexer-error sections stop at tokenization as expected. The check covers
statements, control flow, matches and guards, closures, pipelines, propagation,
defer, unsafe and region blocks, comptime forms, postfix chains, aggregates,
and casts. `tests/parity/parser/precedence.wfr` additionally pins the seed's
operator-precedence and associativity ASTs as a focused golden. The complete
manifest run verifies that its ambient region releases all allocations.

The same `parser_parity.wfr` check also runs the recovery manifest in
`compiler/wfr/parser_recovery_parity.manifest`. Its **31** cases compare both the
recovered canonical AST and a parser-only H3 record (`parser.txt`) against the
seed: acceptance, severity counts, diagnostic order, and source locations all
match byte-for-byte. Thirty cases cover malformed declarations, types,
expressions, statements, and delimited lists, including cascades of up to 26
diagnostics. The accepted `trivia.wfr` case places line comments and nested
multiline block comments throughout a valid program; comments never become AST
nodes, and the dump requires no formatter participation. Every byte prefix of
the seed's dense regression program is also parsed to prove termination and
bounded token-stream progress. The complete recovery manifest verifies that its
ambient region releases all allocations.

Focused recovery snapshots use `parser.txt` rather than `semantic.txt`. The
record has the same accepted/rejected, severity-count, and location syntax, but
contains only lexer/parser diagnostics; no semantic pass can obscure the parser
comparison. Recovered ASTs retain the seed's distinction between an absent
optional value (`null`) and a present `NodeIdx.none` left by failed expression
parsing (`none`), including shorthand return bodies.

The seed parser is split into `decls.zig`, `types.zig`, `stmts.zig`, and
`exprs.zig` behind `parser.zig`; `exprs.zig` owns the only infix-precedence
table. The Wolframite parser uses the same grammar-level split. Statement
callers pass the block parser explicitly through expression and type functions,
which permits block/expression recursion without import cycles, function
pointers stored in parser state, or global state.

Parser recovery has one policy, implemented in `parser_core.wfr` and used by
both the driver and grammar modules:

- **Module synchronization:** after a failed declaration, the single driver in
  `parser.wfr` consumes one token before retrying. Grammar modules never perform
  this advance themselves, so every failure makes progress without skipping an
  additional token on success paths.
- **Delimiter synchronization:** generic parameters, function parameters,
  function-type parameters, generic arguments, aggregate bodies, and enum
  payload lists recover to their own closing delimiter or EOF. Recovery leaves
  that delimiter for the caller, which performs the ordinary expectation and
  emits the same trailing diagnostic as the seed when it is absent. Missing
  delimiters do not discard partially parsed parameters or force an early
  declaration exit: the remaining expectations and any function-body recovery
  still run, preserving both the partial AST and the seed's diagnostic count.
- **Statement synchronization:** recovery stops at a newline, semicolon,
  closing brace, or EOF and likewise leaves the synchronization token for its
  caller. EOF is a permanent sentinel even after recovery consumes it, so every
  loop terminates.

Parser-owned token, node, and diagnostic buffers use flat scalar descriptors in
`parser_core.Parser`; typed accessors reconstruct `List` views only for local
operations. Handles and type-representation payloads are also scalar `u32`
values. This keeps all persistent parser state region-owned without depending
on nested-aggregate field assignment.

The native module graph's dedicated parity check is run from the repository
root:

```text
zig build ore -- test compiler/wfr/module_graph_parity.wfr
```

`compiler/wfr/module_graph_parity.manifest` selects seven entries: the import
chain, nested namespaces, cross-module generics, the diamond-shaped
separate-objects graph, an import cycle, duplicate unaliased final components,
and a missing import. Every `wfr-module-graph 1` record matches the seed
byte-for-byte on two independent loads. Records contain normalized entry and
module paths, deterministic load order and source ids, per-module symbol lists
sorted by name and kind, resolved namespace targets (or `unbound`), and the
accept/reject count and source location of every diagnostic. Compiler-provided
prelude symbols and internal AST/scope handles are deliberately excluded.

The seed producer writes one focused record with
`zig build parity -- module-graph <source> <output-file>`; it also loads twice
and requires identical bytes before writing. The Wolframite loader shares one
region-owned AST node pool, diagnostics stream, and string interner across the
graph. Interned u32 strings are the only path and symbol keys, load-stack states
detect cycles at the importing declaration, and the manifest run verifies that
its ambient region releases all allocations.

The native resolver's dedicated binding and diagnostic check is run from the
repository root:

```text
zig build parity
zig build ore -- test compiler/wfr/resolve_parity.wfr
```

`compiler/wfr/resolve_parity.manifest` selects **108** entries: every top-level
`.wfr` input from the ordinary example, negative, bootstrap, and documentation
corpora, plus 19 focused resolver fixtures (the `examples/imports.wfr` entry is
shared with the ordinary corpus). Every `wfr-resolution 1` record matches the
seed byte-for-byte on two independent loads. Records contain source-level use
sites, symbol kinds, declaration sites, prelude slots, post-resolution `fn_ref`
markers, and the accept/reject count and source location of every diagnostic.
Internal AST and scope handles are deliberately excluded.

The seed producer writes one record with
`zig build parity -- resolution <source> <output-file>` and checks determinism
before writing. Both resolvers retain binding events after their local scopes
are popped. Module roots share graph-wide scope storage and the same interned
u32 names as paths and namespace symbols. The compiler-provided `Option` and
`Result` declarations are parsed once into the shared AST pool with a distinct
virtual source id, then injected into every module root. Composition-prelude
names and runtime symbols are reserved at every declaration and binding site;
import aliases expose only the target module's root scope. The manifest run
also verifies that its ambient region releases all allocations.

The structural type and literal-inference checks are run from the repository
root:

```text
zig build parity
zig build ore -- test compiler/wfr/type_parity.wfr
zig build ore -- test compiler/wfr/type_diagnostic_parity.wfr
```

`compiler/wfr/type_parity.manifest` selects **112** entries: the same 108
ordinary example, negative, bootstrap, resolver-focused, and documentation
entries as the resolver corpus, plus four focused type fixtures. Every
`wfr-types 1` record matches the seed byte-for-byte on two independent loads,
and the manifest run verifies ambient-region release. Records contain canonical
structural spellings for declaration types, literal types after expected-type
propagation, strict integer width/signedness mismatch records, and diagnostic
acceptance, counts, and locations. The focused fixtures cover named, applied
generic, function, reference, array, slice, and generic-parameter types;
literal-only expressions and typed siblings; explicit casts; and the exact
`integer widths differ, use \`as\`` / `integer signedness differs, use \`as\``
messages.

The seed producer writes one deterministic record with
`zig build parity -- types <source> <output-file>`. The dump is deliberately
not a full typechecker: call/ABI rules, match exhaustiveness, the cast legality
matrix, monomorphization, comptime evaluation, and memory-safety checks remain
in their dedicated semantic passes. Types that require those rules are emitted
as `inferred`; no guessed diagnostics are added. Type-pool storage and source
records use flat region-owned descriptors, nominal identity comes from resolver
bindings, and canonical spellings retain nested parameters, arguments,
elements, mutability, and return types rather than diagnostic abbreviations.

Expression, call, aggregate-ABI, match/pattern, enum-propagation, and cast checks
are run from the repository root:

```text
zig build ore -- test compiler/wfr/semantic_core_parity.wfr
```

`compiler/wfr/semantic_core_parity.manifest` selects **110** entries: 99 ordinary
example, negative, resolver, and documentation inputs shared with the
structural-type corpus, plus 11 focused fixtures under
`tests/parity/semantic_core/`. The focused inputs cover direct and indirect
calls, closures with contextual signatures, prelude calls, aggregate returns,
inline versus bulk copies, register-word and indirect parameters, hidden return
slots, unary/binary/array/condition errors, argument arity and type errors,
binding/return mismatches, scalar and enum matches, wildcard and payload
patterns, match guards, `?` propagation, the legal and rejected cast matrices,
`unsafe`-only conversions, cast rvalues, and computed-pointer dereferences. Every
`wfr-semantic-core 1` record matches the seed byte-for-byte on two independent
graph loads and verifies ambient-region release. Records contain deterministic
per-function ABI classes followed by acceptance, diagnostic counts, and
diagnostic locations. The seed producer is
`zig build parity -- semantic-core <source> <output-file>`.

On the seed side, `semantic/check/expr.zig` owns operator and mismatch rules,
`semantic/check/calls.zig` owns direct/indirect argument checking,
`semantic/check/abi.zig` is shared with lowering, `semantic/check/match.zig`
owns pattern and guard checking, and `semantic/check/casts.zig` owns conversion
classification and safety checks. The Wolframite modules use the same 16-byte
aggregate boundary and one region-owned checker context. `check_match.wfr`
owns pattern and propagation rules over the shared generic substitution
implementation; `check_casts.wfr` shares conversion classification with
computed-pointer tracking.

This is pass-scoped parity, not a claim of whole-semantic coverage. The memory-
safety-only `bad_escape.wfr` and `definite_init.wfr` negatives remain outside this
particular record. Inputs requiring behavior outside these passes are explicitly
excluded: `type_model.wfr`, `aggregate_args.wfr`, `bootstrap/main.wfr`,
`composition.wfr`, `comptime_branches.wfr`, `generics.wfr`,
`module_generics.wfr`, `separate_objects.wfr`, and the semantics documentation's
nested-closure input. `moves.wfr` and `wfr_abi_host.wfr` are also excluded from
this intermediate record. Every exclusion is covered by the complete generic and
comptime sweeps below; no excluded result is silently treated as accepted or
rejected.

Generic instantiation and R22 mangle-set parity are run from the repository
root:

```text
zig build parity
zig build ore -- test compiler/wfr/generics_parity.wfr
```

`compiler/wfr/generics_parity.manifest` selects **162** inputs: the complete
union of the module-graph, resolver, structural-type, semantic-core, generic,
memory-safety, and comptime manifests. This includes every ordinary example,
negative entry, and documentation-conformance input, plus all focused semantic
fixtures. Every `wfr-generics 1` record matches the seed byte-for-byte on two
independent graph loads and verifies ambient-region release. The generic report
runs the complete typechecker, including memory-safety and comptime behavior, so
its diagnostic record is a full-corpus accept/reject sweep as well as an
instance-set comparison. The focused generic cases cover recursive
self-instantiation, conflicting and missing type-argument inference, explicit
type-argument arity, post-substitution argument checking, and a 19-instance R22
matrix. The matrix covers signed and unsigned integers, floats, bool,
references, arrays, slices, function types, and applied struct/enum nominal
types. Cross-module coverage requires one shared `identity__i32` and distinct
`identity__m2_Token` / `identity__m3_Token` instances. The seed producer is
`zig build parity -- generics <source> <output-file>`; expected text is forced
to LF by the snapshot directory's `.gitattributes`.

`generics.wfr` owns structural type hashing and equality-driven cache lookup,
substitution, one-way template unification, R22 spelling, and graph-wide
function/aggregate caches. Hash collisions follow per-hash chains and compare
every argument structurally, so identity never depends on a `TypeIdx` or on the
hash alone. Function instances own fresh AST clones and are published before
their bodies are checked; clone-origin links resolve names in the defining
module and recursive requests reuse the published entry. The same cache and
substitution implementation also serves enum payload and match checking.

Definite-initialization, move, borrow, mutation, and storage/region escape checks
are run from the repository root:

```text
zig build ore -- test compiler/wfr/memory_safety_parity.wfr
```

`compiler/wfr/memory_safety_parity.manifest` selects **130** inputs: all 118
semantic-core/generic inputs plus 12 unique memory-safety fixtures. Every
`wfr-memory-safety 1` record matches the seed byte-for-byte on two independent
graph loads and verifies ambient-region release. The focused fixtures cover
straight-line, branch, loop, match, short-circuit, and closure initialization;
copy and affine moves; partial fields, restoration, loop transfers, and generic
instances; lexical borrow scopes, projected roots, existing-reference,
pipeline, and constructor aliases; immutable globals and shared references;
local/region returns, longer-lived assignments, slices, propagation, nested
regions, and escaping closure records. The seed producer is
`zig build parity -- memory-safety <source> <output-file>`.

Non-exhaustive matches remain **accepted** by typechecking. Missing integer
wildcards, missing enum variants, and guards that all fail are covered by
`match_fallbacks.wfr`; their no-arm behavior is the existing source-located
runtime panic, locked by the ordinary H1–H7 snapshots, not a semantic rejection.

Comptime evaluation and branch selection are run from the repository root:

```text
zig build ore -- test compiler/wfr/comptime_parity.wfr
```

`compiler/wfr/comptime_parity.manifest` selects the same **162** inputs as the
complete generic sweep. Every `wfr-comptime 1` record matches the seed
byte-for-byte on two independent graph loads and verifies ambient-region
release. The seed producer is
`zig build parity -- comptime <source> <output-file>`. Records contain canonical
comptime values and their structural type hashes, selected `comptime if`
branches, and the ordinary semantic diagnostic record. Values are ordered by
source module, comptime-form rank, best-effort source location, and finally AST
order for locationless nodes; internal node handles are not serialized. A node
without a seed-compatible source location sorts in source slot zero rather than
acquiring a module from a descendant that the seed's location walk would not
visit.

`comptime_eval.wfr` interprets scalar operations, short-circuiting and numeric
casts; lexical blocks, assignment, loops and unlabeled control flow; arrays,
strings and structs with value-copy semantics and zero-initialized omitted
fields; direct ordinary and monomorphized calls in fresh frames; all six
builtins; forward global initializers and dependency cycles; computed array
sizes and match values; and `comptime if` selection. Evaluation shares the
100,000-step budget and 256-call-depth limit with the seed. Only the selected
branch is typechecked and visited by definite-initialization, move, borrow, and
escape analysis. Cached values and lexical entries use flat scalar columns,
which avoids nested-aggregate layout corruption and keeps all storage in the
ambient region. Focused fixtures cover runtime values, invalid conditions,
bounds and division failures, missing returns, static-initializer failures,
builtin arity/type errors, assertions and generic constraints, labeled control,
propagation, and both execution limits.

The semantic performance smoke runs the eight direct debug executables
`wfr-bin/module_graph_parity.exe`, `resolve_parity.exe`, `type_parity.exe`,
`type_diagnostic_parity.exe`, `semantic_core_parity.exe`, `generics_parity.exe`,
`memory_safety_parity.exe`, and `comptime_parity.exe` after building them through
their respective test commands. On 2026-12-19, five complete Windows x86_64 runs
on an AMD Ryzen 5 5625U took **35.267–36.008 seconds** wall-clock, with a
**35.595-second** median. This includes process startup, manifest and snapshot
I/O, two independent graph loads per case, all pass-unit tests, and region
accounting. The reference-host budget for the complete suite is **45.0 seconds**;
exceeding it requires investigation before the semantic performance gate is
considered green.

The backend reader's malformed-IR corpus is produced one record at a time with
`zig build parity -- reader <input> <output-file>`; each `wfr-reader 1` record
pins accept/reject with the diagnostic kind and one-based line/column (§5.15).

The backend simulator's outcome corpus is produced the same way with
`zig build parity -- sim <input> <output-file>`; each `wfr-sim 1` record pins
the run status (the seed error name, or `ok`), the exit code when the run
completes, the executed instruction count, and the simulator memory words
(§5.16). The manifest is checked by `zig build ore -- test
libs/backend/src/wfr/sim_parity.wfr`, which also asserts ambient-region release.

The Wolframite simulator mirrors the seed's slot machine exactly: one 8-byte
slot per SSA value, byte-addressed memory independent from the slots,
deterministic zero reads of unspecified memory, per-function block/value-type
maps rebuilt on calls, and the seed's hidden-environment `call_ptr` frame. All
state is region-owned flat descriptors (the IR module is threaded as a
parameter, never stored). Two implementation notes: shifts are multiply/divide
loops because the backend's shift support is incomplete, and `f32`/`f16` float
conversions are explicit IEEE bit routines because the backend mislowers
`f32 -> f64` widening and same-width float/integer casts are unsafe-only.
`f16` conversions are covered by the corpus even though the frozen source
roster has no `f16` type. The trace writer uses the canonical IR instruction
spellings; trace text is not part of the parity record (focused tests pin it).

The `wfr_abi` emitter's dedicated H5 check is run from the repository root:

```text
zig build ore -- test compiler/wfr/emit_ir_parity.wfr
```

`compiler/wfr/emit_ir_parity.manifest` selects all **160** seed-generated
`module.wfir` snapshots (every accepted corpus input at H5, both targets). Each
snapshot is parsed into `compiler/wfr/emit_ir.wfr`'s IR model and re-emitted
with its canonical writer; the bytes must equal the snapshot exactly, and a
second independent parse+write must reproduce them (the harness's
`print(parse(input)) == input` invariant, driven against the seed printer's own
output). The parser is test scaffolding shaped by `docs/wfr_abi.md` and the
seed reader's block-range reconstruction (anchored first_inst from explicit
result slots, unanchored blocks first-fit into gaps, physical replay through
the builder); the productized reader with diagnostics and verification lands
with the backend port (`libs/backend/src/wfr/reader.wfr`). Focused tests cover type spellings, the seed
printer's golden module (byte-for-byte against `libs/backend/src/api.zig`'s
golden), canonical string/float/signed-constant spellings, every remaining
instruction form, malformed-value rejection (symbol grammar, empty jump
table), the literal pool's `__wfr_$str_N` naming, and payload split/recombine
round-trips. The manifest run verifies that its ambient region releases all
allocations.

The emitter performance smoke is the direct `wfr-bin/emit_ir_parity.exe` run
after the test build. On 2026-12-20, a Windows x86_64 debug run on an AMD
Ryzen 5 5625U processed all 320 parse+emit round-trips (160 modules twice),
the unit tests, and region accounting in **2.07 seconds** wall-clock. The
recorded reference-host budget is **3.0 seconds**; exceeding it requires
investigation before the emitter performance gate is considered green.

The lowering's dedicated H5 check is run from the repository root:

```text
zig build ore -- test compiler/wfr/lower_parity.wfr
```

`compiler/wfr/lower_parity.manifest` selects the full static corpus at H5
(all 42 `examples/*.wfr` programs, `examples/bootstrap/main.wfr`, and the
runtime-trap negative `non_exhaustive_match.wfr` — 47 programs, 94 snapshots
counting both targets). Each case runs the whole Wolframite frontend — graph
load, full typecheck (definite-init and capture inference included), then
`lower` into `emit_ir`'s IR model — and the canonical `module.wfir` bytes
must equal the seed's snapshots on both targets; a second independent
lower+write per case re-asserts the harness's double-compile determinism.
The manifest run verifies that its ambient region releases all allocations.
The doc-fence inputs (§5.4) are verified through the wfc driver's
external-producer snapshot command (`zig build parity --
--compiler-file wfr-bin/wfc.exe --only docs`; §4.1.2). Lowering surfaces
that would silently diverge are explicit lowering errors in the wfc
modules, so any corpus input that needs them fails loudly instead of
silently diverging.

The lowering performance smoke is the direct `wfr-bin/lower_parity.exe` run.
On 2026-12-21, a Windows x86_64 debug run on an AMD Ryzen 5 5625U lowered
all seven control-flow/call corpus cases (28 full pipelines including both
targets and the determinism re-runs) in **0.17 seconds** wall-clock; the
full 47-case corpus is re-measured when the stage-1 driver lands and the
run moves under `zig build`.

### 4.1.1 Backend findings recorded during the emitter port

The stage-0 seed compiling the wfc tree exposed lowering/codegen pitfalls that
every later ported module must respect. They are worked around inside the wfc
sources; each is a candidate backend fix, not a language change:

- Typed pointer **stores** are pointer-width (8 bytes) regardless of the
  pointee type, so `((addr as &mut u32)).* = v` clobbers four neighboring
  bytes. All compact-pool stores go through `list.write_at[T]` (exact
  `@sizeOf(T)` byte copies). Field stores on structs are field-width and safe.
- Language **slice indexing assumes 8-byte slots**: `slice[i]` reads at
  `data + i * 8`, so 4-byte-element pools must be read with
  `list.read_at[T](addr, i)`. Slices whose elements are 1 or 8 bytes index
  correctly. For the same reason, every u32 list parameter crosses module
  boundaries as a compact `(address, count)` pair.
- **Shifts trap** (`u64 >> 32` and i64 shifts raise illegal instruction) and
  chained casts (`x as i64 as u64`) trap; single casts and `+ - * / & ^ |`
  behave. 64-bit payload splitting therefore uses div/and and recombination
  uses multiply-add (`emit_ir.wfr`'s `uint_operands`/`signed_of`).
- A **nested call as a call argument** mis-lowers (the known `write_at` value
  case generalizes); results are hoisted to locals before the outer call.
- **Multi-line boolean conditions** (an operator continuing onto the next
  line) mis-evaluate; conditions are single-line.
- A struct **field of aggregate type passed as a by-value argument** (and
  nested aggregate struct-literal fields) mis-copies, so persisted structs keep
  their payloads in flat scalar columns (`name_start`/`name_len` instead of a
  nested `StringRef`) — the established port convention, now load-bearing.
- Module-level `let` constants are not visible across imports; shared
  constants get accessor functions (`iconst_opcode()`, `linux_target()`).
- A **nested call that takes the same `&mut` state as the outer call**
  mis-lowers (every `b_store(lo, ..., b_int_const(lo, ...))` shape). Results
  are hoisted to locals before the outer call — generalized from the
  `write_at` case; the lowering modules enforce it as a style invariant.
- **`map.get` payloads that are structs** (not scalars) come back corrupted
  through the `Option[V]` return. Map reads of struct values go through
  `find_occupied` + a direct `list.read_at[V]` of the slot
  (`lower.read_binding_slot`); the scope module already used this shape.
- **A call-result struct appended to a `List[T]` lands with its columns
  zeroed once the producing call's dead frame has been released** (the
  persisted-row case generalized): the typed append marshals the value from
  caller-side storage that deeper calls have since reused. Lists of type
  handles are therefore built from scalars — `types.append_type` appends a
  placeholder and rewrites the element through `write_at[u32]` — and the
  seed-harness source spelling is used for module records so runtime panic
  strings embed the same path either pipeline produces.
- **`usize` and `u64` are one structural type in the checker**, so a
  generic instantiated first with `u64` (lib/list's own tests) serves
  `read_at[usize]` call sites; a cast through `usize` at the use site keeps
  pointer-width integer casts legal (`driver.compile_entry`).
- **A `String` field inside a struct stored in a list** mis-copies (the
  nested-aggregate case generalizes to slices). List-stored structs keep
  string payloads in flat `data`/`len` columns
  (`lower.ShadowEntry`/`LoopTarget`).
- **`==` on module-level enums** (e.g. `control == lower.break_loop()`)
  mis-compiles; comparisons cast both sides to `u8` first, matching the
  `node.kind == ast.x_kind() as u8` convention used everywhere else.
- **A struct returned from a call and appended to a list** mis-copies its
  tail (`make_instance`'s signature params case): a call-result struct
  passed through `list.append[T]` lands with later scalar columns zeroed.
  Persisted rows write the call result through `list.write_at[u32]` scalar
  columns right after the append (`make_instance`'s signature params); the
  same shape bit the seed's own lowering during the port.
- **A struct field of struct type read out of a list-stored row and passed
  by value** mis-copies (`ShadowEntry.prev`): reading
  `entry.prev` (a nested `Binding`) corrupted the copy and trapped inside
  `map.set`. Flattened: `ShadowEntry` keeps `prev_value`/`prev_ty`/
  `prev_address`/`prev_mat` scalar columns and the restored `Binding` is
  rebuilt as a struct literal at the use site.
- Mutable locals are declared `mut x`, not `let mut x` (`let` bindings are
  immutable).
- Integer literals inside `if` branches do not inherit the surrounding
  annotation: `let n: u32 = if c { 1 } else { 0 }` is a type error; each branch
  needs its own `as` (`8 as u32`) or a typed helper function.
- `&mut T` is not coerced to `&T` at call sites: read-only helpers are called
  as `helper(&state.*, ...)` from functions holding the mutable borrow.
- A `&mut x` reborrow of a binding stays live until the enclosing block exits,
  so consecutive calls that take `&mut` each go in their own braces. Inside a
  function that already holds a reference parameter, pass it directly
  (`append_text(out, ...)`), never `&mut out`, or every later use of `out` in
  the same block conflicts.
- **A `TypePool` snapshot goes stale across calls that add types.** `pool_of`
  returns a three-field copy, so a pool captured before inference and used
  afterwards can miss the newest entries; `read_type`'s bounds check traps
  when a fresh index equals the stale length. Re-read the pool immediately
  before the use (the self-compile surfaced five such sites).
- **A conversion from a local read needs a bitcast.** Local reads lower to
  64-bit slot loads whose IR type is the slot's integer type, so `local as i32`
  on an `f64` local emitted `fptosi` from an integer value, and `local as
  usize` on a reference local emitted `ptrtoint` from one. The seed's
  in-process path never verified its own IR, so this only surfaced when the
  ported reader/verifier consumed it. Both lowerers now bitcast a
  local-identifier operand to the source's IR type (float or pointer) before
  a conversion that inspects the source class; parameters and fields already
  load at their own IR type and are untouched. The corollary the simulator
  port hit: a **narrower-than-8-byte float local** cannot take that bitcast at
  all (`i64 -> f32` is an illegal mixed-width bitcast the verifier rejects),
  so such conversions must stay inline on the producing expression instead of
  routing through a narrow local (`sim.wfr`'s `round_through_f32`).
- **Float literals must round like `std.fmt.parseFloat`.** The first port
  accumulated digits in an f64 and divided by the fraction scale, which is an
  ULP off for long literals (the 2^63 guards in `comptime_eval.wfr`). The
  parser now accumulates significant digits exactly in a u64, tracks the
  decimal exponent, and scales once. Same-width int/float casts are unsafe
  bitcasts, so u64→f64 is assembled from exact u32 halves.
- **Module paths are spelled with '/' on every host.** The seed joined and
  resolved import paths with the platform separator while the port
  normalizes; embedded source locations (a non-exhaustive match's panic
  message) therefore differed between the two objects. The seed normalizes
  through the same forward-slash spelling.

### 4.1.2 The wfc driver and the delegation contract

The stage-1 driver (`compiler/wfr/main.wfr` + `driver.wfr`, `host.wfr`,
`request.wfr`, `snapshot.wfr`) turns a source entry into a linked binary:
load the graph, run the shared checker, lower through the graph-wide
registry, hold the canonical `wfr_abi` bytes in memory, then drive the
`wfr_abi` host entry points (parse → verify → emit object → Ferro link) and
write the output. Diagnostics render to stderr in the seed's
`file:line:col` report with snippet and caret; toolchain artifacts resolve
from `zig-out/lib` and `build/zig-out/lib`.

**The backend swap (S6.6).** `host.wfr` in the frontend declares the
boundary entry points as externs, and the link step resolves them against the
Wolframite backend object (`libs/backend/src/wfr/host.wfr`, built into
`zig-out/lib/wfr_backend.obj` / `.o`). Three rules govern the boundary:

- **The spellings are R22-mangled.** The backend's entry module is module 0
  of its own program, so its definitions are `__wfr_m0_wfr_abi_host_<name>`
  in IR and `___wfr_m0_wfr_abi_host_<name>` as object symbols (native
  emission adds the function underscore). The frontend's externs spell it
  literally, and the driver's on-demand detection follows
  `host.backend_symbol_prefix()`, the same prefix. The boundary names are
  versioned with the `wfr_abi` format.
- **The hidden environment slot is explicit.** The backend definitions are
  ordinary Wolframite functions, so they carry the internal ABI's leading
  environment pointer; the frontend's extern declarations carry that slot as
  a leading `usize` and pass null. For the scalar and pointer parameters of
  this surface the C ABI of the extern call and the internal ABI of the
  definition assign the same registers and stack slots.
- **The records keep C layout.** `Diagnostic` is four `u32` fields followed
  by `message[256]` at offsets 0/4/8/12/16. Wolframite struct fields are
  eight-byte slots, so the backend never reads records through its struct
  fields: it writes each field at its contract offset (`put_diagnostic`).

The driver joins the backend object on demand when the program itself
declares a boundary entry point (the same rule ore applies to the program
object), and passes the runtime archive to `wfr_abi_host_link_entry` in the
ported Ferro linker. Zig's `wfr_abi_host.lib` is not part of that link; see
§4.2 for the one corpus example that needs it.

Two program objects compiled from independent Wolframite programs reuse
compiler-generated global names (`__wfr_m0_$str_0`, module-prefixed
helpers). Ferro namespaces a duplicate program definition as
`<object-index>$<name>` together with its relocations; names some object
references as undefined are external contract points and keep their
spelling. Without this, the backend's string literals would resolve to the
frontend's and vice versa.

**Request file.** Wolframite programs have no argv access — Ferro's entry
stub is `call _main; ret` and the runtime contract has no argv — so callers
hand the driver its command line through `wfc-request.txt` in the working
directory (one `key value` pair per line; the contract lives in
`request.wfr`). ore and the parity harness write the file, run the wfc
binary with no arguments, and delete it afterwards. One invocation runs one
command inside one region.

- ore: `ore build --compiler <path|wfc|seed>` (and the `[package] compiler`
  manifest key) delegates source builds to wfc; `--ir`, `--obj`, `-o`,
  `--target` map onto the request's `ir`/`object`/`output`/`target` keys.
  The delegation **default** is wfc, and ore does not compile on its own:
  a wfc binary that cannot be found is an error, and the in-process
  pipeline answers only to `--compiler seed` (the bootstrap path the
  from-source build script uses). `--dump-image`, `--emit-annotated`,
  `--separate-objects`, and `.wfir` input stay on the in-process seed path.
- Harness: `zig build parity -- --compiler-file <path>` runs the
  external-producer protocol through the request file; `--compiler <path>`
  keeps its argv contract for producers that have one.

**Driver commands (S8.2).** `command` is one of `build`, `run`, `test`,
`trace`, `disasm`, `snapshot` — ore's driver surface behind the request
file (`commands.wfr`):

- `run` / `trace` execute a previously built executable — the `output` key,
  or `wfr-bin/<stem>.exe` derived from `source` — with the request's `arg`
  lines as program arguments, inheriting wfc's standard streams, and exit
  with the child's status (`run` silently, `trace` with its `trace: ...`
  report lines).
- `test` builds the graph under the R62d test main (the request's `test`
  flag on `build` does the same without executing) and runs it, printing
  ore's `test: running '<path>'` and `test result: ...` lines.
- `disasm` renders a relocatable object through the backend boundary's
  `wfr_abi_host_disasm` entry point (docs/wfr_abi.md §18) into the same
  text `ore disasm` prints.

The execution commands rest on the runtime's `wfr_std_process_run` contract
(docs/runtime.md, "Process execution"): spawn with inherited standard
streams, wait, and map the result to an exit status (0..255), `-1` (could
not start), or `-2` (abnormal termination). ore's message texts are
reproduced where the runtime can know them; OS error names (e.g. the Zig
error in `ore run`'s "could not start" line) and the `ore`-prefixed usage
spelling are the recorded divergences. A child whose exec fails on Linux
exits 127, which the parent reports as that exit status; the pre-check
keeps missing paths on the `-1` result.

The toolchain is built from source by `scripts/build-wfc.ps1` (§4.1.3): the
seed builds the backend object and the first wfc, that wfc builds the runtime
objects and packer, the packer replaces the Zig-built runtime archive, and the
first wfc rebuilds wfc against the Wolframite backend and runtime.

**snapshot command.** wfc implements the external-producer `snapshot`
protocol (§4.1) for source entries (H1–H6) and checked-in `.wfir` modules
(H4–H6), producing every artifact twice and comparing (the determinism
lock). `run` is still rejected: the driver's process contract inherits the
standard streams rather than capturing them, so snapshot run cases (which
compare captured output) stay on the seed producer. The doc-fence corpus
(§5.4) is verified through wfc's snapshot by
`scripts/verify-wfc-snapshot.ps1`; the binary-parity gate over every
example is `scripts/verify-wfc-parity.ps1`, and the driver-command gate
(build/run/test/disasm against ore) is `scripts/verify-wfc-driver.ps1`.

On 2026-12-28, the gates over the full corpus (Windows x86_64):
`ore build --compiler wfc` produces binaries **byte-identical to the
seed's** for all 44 linked examples with identical H7 run outputs (10
non-entry support modules reject identically on both paths, and
`examples/wfr_abi_host.wfr` is the one documented linker divergence in
§4.2), and wfc's snapshot matches all **91** checked-in H1–H6 snapshot
families byte for byte, including the negative corpus and every doc fence.

### 4.1.3 The whole-toolchain fixed point

`scripts/build-wfc.ps1` builds every toolchain artifact from source and ends
at a wfc whose frontend, backend, linker, and runtime are all Wolframite:

1. `zig build` — the seed, plus the Zig-built runtime archive in
   `zig-out/lib`;
2. the seed pipeline builds the backend object;
3. the seed pipeline builds the first wfc (it links the Zig archive);
4. that wfc builds the runtime program's objects and the packer — the
   runtime-exports mode is wfc-only, so no seed path exists for this step;
5. the packer replaces the Zig-built archive with the Wolframite-built one;
6. the packer is relinked against the final archive, so the checked packer
   binary runs on the Wolframite runtime like every later build;
7. the first wfc rebuilds wfc, which now links the Wolframite backend
   object and runtime archive.

The ladder needs no pre-existing wfc, so a fresh tree bootstraps from
`zig build` alone. `scripts/verify-wfc-fixed-point.ps1` runs the ladder and
then two more generations: each generation's wfc rebuilds the backend object,
the runtime objects, the packer, the archive, and wfc itself, and hashes all
eight artifacts (both wfc objects and binaries, the backend object, both
runtime objects, the packer, and the packed archive) before the next
generation overwrites them. All eight must hash identical across the three
generations. The generation-1 pairs are cross-pipeline checks: the
seed-compiled backend object against the wfc-compiled one (the same
equality the object-level parity corpus pins per input), and the bootstrap
wfc's runtime objects, packer, and wfc against the later ones. The
archive is byte-stable because the packer writes zeroed member timestamps.

The first full run also exposed the one performance gap that made the fixed
point impractical: the check passes resolved every node's binding with a
linear scan of the resolver's binding list, so checking the frontend tree
cost hours. The graph now carries a `use_node -> binding` index built once
when loading finishes (`module_graph.build_binding_index`), and the check
passes look bindings up through `module_graph.binding_for_node` — the first
binding for a use node wins, exactly matching the scan it replaces. The
corpus records are byte-for-byte unchanged.

Budgets (2026-12-28, one Windows x86_64 debug run on an AMD Ryzen 5 5625U;
wall-clock, peak working set; `ore` drives both pipelines):

| Build | Seed pipeline | wfc |
|---|---|---|
| frontend tree, linked binary | 10.1 s, 603 MB | 1189.25 s, 6460 MB |
| runtime tree, core object | — | 4.06 s, 20 MB |

The runtime tree has no seed path (the runtime-exports mode is wfc-only), so
it reports the wfc build alone. The budgets enforced by
`scripts/verify-wfc-fixed-point.ps1` are **1800 seconds** and **7500 MB peak**
for a wfc build of the frontend tree, and **15 seconds** and **100 MB peak**
for the runtime tree; exceeding either fails the gate. The gap against the
seed is the debug-codegen cost of running the compiler on itself — the check
phase dominated until the binding lookup above was indexed.

### 4.1.4 The retirement gate

CI runs two pipelines per OS: the seed gate (`zig build test`) and the
self-hosted gate. The self-hosted gate is two scripts:

- `scripts/build-wfc.ps1` — build the seed, then the whole toolchain from
  source (§4.1.3's ladder). Runs under PowerShell/pwsh on Windows and Linux.
- `scripts/verify-selfhost.ps1` — the self-hosted toolchain tests itself:
  `wfc test` over every parity suite under `compiler/wfr/` and
  `libs/backend/src/wfr/` (each suite is compiled by wfc and its test decls
  run against the Wolframite-built runtime), then the whole parity corpus
  through the harness's external producer,
  `wolframite-parity --compiler-file <wfc> --no-run` — every case compiled
  twice by wfc, H1–H6 snapshots compared byte for byte against the
  seed-generated baselines. Run cases stay on the seed producer (§4.1.2):
  `--no-run` compares only the non-run artifacts. The heavy toolchain cases
  (§5.23) are skipped on this pass — a wfc snapshot of the frontend tree is
  two full self-compiles — and run ad hoc with `--heavy` as part of the
  hardening sweep (§4.1.5); their cross-pipeline object parity is the fixed
  point's generation-1 comparison (§4.1.3).

### 4.1.5 The hardening sweep

The post-retirement sweep re-audited the whole toolchain against four
invariants and expanded the corpus to compiler scale (§5.23). Each invariant
has a mechanical enforcement, so the sweep stays green by construction rather
than by a one-off manual pass.

**Region discipline (zero growth on corpus runs).** `main.wfr` asserts
`wfr_std_allocation_count` returns to its entry baseline after the command
region closes, so every wfc invocation over the corpus — every parity-suite
`wfc test`, every harness snapshot call — traps on a leak instead of
reporting success. The suite `compiler/wfr/hardening_parity.wfr` re-checks
this inside one process: the full frontend pipeline (graph load, check,
lower, emit) runs over five accepted corpus inputs (hello, namespaces, the
bootstrap exercise program, the generated large module, and the accepted
runtime-trap negative) and nine rejection programs, each inside its own
region, twice per input; the ambient allocation count must be back at the
entry baseline after every pass, and both passes must lower each accepted
input to identical `.wfir` hashes. The rejection inputs span the lexer,
parser, semantic, and graph-load stages.

**Diagnostic locations.** Every H3 record already pins a `file:line:col`
per diagnostic, and none of the 180 checked-in `semantic.txt` snapshots
contains a zero location. The hardening suite now enforces the invariant at
the source: for all nine rejection programs, every diagnostic must carry
`line >= 1` and `col >= 1` and resolve to a module path —
`module_graph.path_for_source` falls back to the entry path, so a
diagnostic can never render without a file.

**Performance budgets.** `scripts/verify-wfc-budgets.ps1` re-measures the
recorded budgets against their targets: the seed pipeline and wfc over the
frontend tree (§4.1.3's targets), wfc over the runtime tree, and wfc over
the whole example corpus. Measured 2026-12-31 (Windows x86_64 debug, AMD
Ryzen 5 5625U): frontend tree seed **10.86 s / 604.7 MB**, frontend tree wfc
**1548.46 s / 6607.6 MB**, runtime tree **4.12 s / 19.6 MB**, example corpus
(45 programs through wfc) **48.87 s**. Targets: the §4.1.3 budgets
unchanged (1800 s / 7500 MB frontend, 15 s / 100 MB runtime) plus **180 s**
for the corpus sweep. One earlier run the same day measured the frontend
build at 2002 s after hours of sustained wfc compiles on the same host;
an immediately following isolated run returned to 1548 s, so short
reference-host measurements should be taken on a cooled-down machine and a
single outlier is not an exception by itself. CI does not run the script —
the fixed-point script enforces the tree budgets there — so it is the tool
to run whenever a performance-relevant change lands; a persistent miss
files an exception by updating the target here with rationale.

**`unsafe` audit.** Every `unsafe {` block in the three Wolframite trees is
counted per file in `tests/parity/unsafe-inventory.txt` (58 files, 539
blocks) and checked by `scripts/audit-unsafe.ps1`; a drift fails until the
new blocks are re-audited and the inventory is regenerated deliberately
(`-Regenerate`). The sanctioned idiom classes are:

- raw handles to region-owned records and their reconstruction as typed
  references — `(&x) as usize` passed into the container and checker layers,
  `address as &T`/`&mut T` back out — the storage primitives of the checked
  containers and pass contexts, since the language deliberately has no safe
  raw-to-reference constructor (`docs/selfhost-checklist.md` §7);
- raw buffer descriptors in `mem.wfr`/`fs.wfr` (`raw_slice`, bulk byte
  copies) behind checked constructors;
- same-width bitcasts: float bit inspection for canonical spellings and the
  `f64`/`u64` round trips the runtime formatters need;
- the runtime and backend byte paths themselves (`libs/std/wfr`, backend
  objects, ELF/PE images, archives, syscalls), where explicit byte
  serialization is the sanctioned rewrite of host-layout reinterpretation.

### 4.2 Explicit baseline divergences

The following current behaviors are recorded, not hidden by the green harness:

- `docs/runtime.md` fence 2 uses the reserved word `region` as a parameter
  name. It is an H1–H3 rejection snapshot; the other runtime fences use H1–H6.
- `examples/link_description.wfr` intentionally has no `main`, so it ends at
  H6. Documentation snippets likewise have no linked-run requirement.
- Thirteen Linux example runs terminate with `SEGV` when linked against the
  **Zig-built** runtime (the fresh-tree seed link): `aggregate_args`,
  `aggregate_returns`, `bootstrap/main`, `closures`, `composition`,
  `definite_initialization`, `error_propagation`, `file_io`, `pipeline`,
  `regions`, `runtime`, `strings`, and `wfr_abi_host`. Their status and
  streams are locked as baselines because the harness on a fresh tree links
  the Zig archive. The **Wolframite-built** runtime does not reproduce the
  fault: every listed program linked against it runs the intended behavior,
  matching the Windows baselines (status and streams included; verified over
  the whole list). The bootstrap `golden.out` equality assertion therefore
  stays native-Windows-only — it must hold on a fresh tree, where the Zig
  runtime is what links.
- `array_bounds`, `slice_bounds`, and `slice_range_bounds` terminate with
  `TRAP` on Linux. Those are the examples' intended bounds-failure paths, not
  divergences.
- The legacy `examples/*.ir` files predate the versioned reader and are not
  executable harness inputs. Their corresponding `.wfr` programs are covered
  at H1–H7. The two versioned `.wfir` files are fixed-input H4–H7 cases.
- The seed currently accepts reads of moved places in deferred expressions,
  including direct reads and reads inside ordinary or prelude calls. The
  memory-safety port preserves that accept/reject behavior for parity; ordinary
  deferred-expression typing and cleanup behavior are unchanged.
- The wfc emitter's builder rejects values the seed's would serialize into
  non-conforming text: function/global/extern names must match the version 1
  `symbol` grammar and an empty `table_switch` is an error (`emit_ir.wfr`
  header comment). No corpus input reaches these paths, so H1–H7 parity is
  unaffected; the rejection is the ledger's checked-constructor cleanup.
- Module records in the wfc driver keep the entry's bare relative path (the
  parity harness's directory-plus-basename spelling), and ore's seed
  pipeline now loads the entry the same way, so runtime panic messages and
  diagnostics embed `match.wfr` rather than the CLI's `examples\match.wfr`
  spelling. Both pipelines produce identical bytes for a given invocation
  shape; the harness snapshots already used the bare spelling.
- wfc's snapshot writes `module.wfir` for a checked-in `.wfir` input by
  copying the bytes (the seed re-prints them through its printer; the
  checked-in files are round-trip stable, so the bytes agree). `--run`
  snapshots are rejected loudly rather than approximated (§4.1.2).
- The seed simulator is Zig, so safety-checked builds trap on signed
  arithmetic overflow (`i64` `add`/`sub`/`mul`); the Wolframite simulator
  wraps like the native x86-64 code it mirrors, matching the seed's
  release-mode behavior. No corpus input overflows, and the parity records
  never rely on the trap.
- The ported linker's executable write hands the freshly built image to
  `fs.write_file_bytes` as a raw (address, length) pair, and the ELF/PE
  builders return through caller-owned out-params: a call-result aggregate
  binding must not be marshaled back out by value (the port conventions'
  call-result rule bit the exact `match bytes { Ok(buf) => write(path, buf) }`
  shape, which produced a stale-slot length and a failed write).
- The seed's `wfr_std_print_hex` writes undefined stack bytes for the digits
  (the Zig 0.17 undefined pattern; no corpus input or prelude name reaches
  the entry). The port's implementation writes the correct `0x`-prefixed
  digits, so the two runtimes differ on this one convenience symbol; the
  behavior suite excludes it and the divergence is recorded here.
- The runtime swap replaces the Zig-built `wfr_std` archive with the
  Wolframite-built one (`scripts/build-wfc.ps1` packages it after `zig
  build`); both pipelines then link that same archive, and all 44 linked
  corpus binaries are byte-identical (`scripts/verify-wfc-parity.ps1`).
- ~~The memory-safety corpus loses one locationless escape diagnostic against
  the seed on two fixtures~~ **fixed.** The escape checker re-derived a
  closure's captures by walking its body, and that walk mistook the node's
  recorded env list (the capture set the checker stores for the lowerer) for
  closure-local bindings — so every captured binding was excluded and a
  returning closure never carried an origin. `escape_check.wfr` now reads the
  recorded env list the way the seed reads `cl.env`, and the two fixtures
  (`local_escape_errors.wfr`, `region_escape_errors.wfr`) match the seed
  records byte for byte; the other 128 memory-safety records and the 162
  generic-sweep records are unchanged.
- `examples/wfr_abi_host.wfr` builds under the seed (`ore build --compiler
  seed`) but wfc's linker rejects it with `UndefinedSymbol`: seed's
  `src/ore/link.zig` adds Zig's multi-member `wfr_abi_host.lib` on demand when
  the program has undefined `wfr_abi_host_*` externs, while `driver.wfr`
  passes only the runtime archive to `link_executable` (ported Ferro's archive
  reader also concatenates members wholesale instead of selecting by
  undefined symbol). The object bytes are identical on both paths (0 diff
  bytes). The self-hosted toolchain does not need that archive — it reaches
  the backend's boundary entry directly through `wfr_backend.obj` — so the
  divergence is recorded here and excluded from wfc's corpus link gate.

## 5. Corpus manifest

Every harness input, tagged with the harness levels that apply (§4). The
harness compiles each `.wfr` entry together with its whole import graph.

### 5.1 `examples/*.wfr` — frontend + full pipeline (H1–H7)

All single-file examples are positive programs: they lex, parse, check, lower,
emit IR, verify, emit an object, link, and run — so all carry H1–H7 unless
noted. Multi-file programs list their entry and imported modules.

| Input | Import graph | Levels | Notes |
|---|---|---|---|
| `aggregate_args.wfr` | — | H1–H7 | |
| `aggregate_copies.wfr` | — | H1–H7 | |
| `aggregate_returns.wfr` | — | H1–H7 | |
| `array_bounds.wfr` | — | H1–H7 | traps at runtime; H7 output is the trap message |
| `arrays.wfr` | — | H1–H7 | |
| `argv_env.wfr` | — | H1–H7 | argv/environment contract (`wfr_std_argc`/`arg`/`env_get`); H7 output is deterministic because run cases inherit the fixed `WOLFRAMITE_PARITY_PROBE=parity-probe-value` and re-spawn the program in child mode |
| `casts.wfr` | — | H1–H7 | see also backend fixture `casts.ir` |
| `closures.wfr` | — | H1–H7 | |
| `composition.wfr` | — | H1–H7 | |
| `comptime_branches.wfr` | — | H1–H7 | |
| `comptime_eval.wfr` | — | H1–H7 | |
| `control_flow.wfr` | — | H1–H7 | see also `control_flow.ir` |
| `definite_initialization.wfr` | — | H1–H7 | |
| `enums.wfr` | — | H1–H7 | |
| `error_propagation.wfr` | — | H1–H7 | |
| `externs.wfr` | — | H1–H7 | links `wfr_std_*` externs |
| `file_io.wfr` | — | H1–H7 | filesystem contract (`wfr_std_file_*`); H7 output is `file_io ok\n`, exit 0; writes and deletes `zig-out/file_io_example.tmp` |
| `functions.wfr` | — | H1–H7 | |
| `generics.wfr` | — | H1–H7 | |
| `globals.wfr` | — | H1–H7 | |
| `hello.wfr` | — | H1–H7 | minimal smoke input |
| `imports.wfr` | `import_math.wfr` → `import_ops.wfr` | H1–H7 | multi-module import chain |
| `interfaces.wfr` | — | H1–H7 | |
| `link_description.wfr` | — | H1–H6 | link-description feature; intentionally no `main` |
| `match.wfr` | — | H1–H7 | |
| `match_panic.wfr` | — | H1–H7 | non-exhaustive match traps at runtime |
| `module_generics.wfr` | `module_generic_ops.wfr`, `module_generic_left.wfr`, `module_generic_right.wfr` | H1–H7 | cross-module generics |
| `moves.wfr` | — | H1–H7 | move/borrow checking |
| `namespaces.wfr` | `namespaces/math.wfr` (→ `namespaces/ops.wfr`), `namespaces/text.wfr` | H1–H7 | subdirectory imports |
| `panic.wfr` | — | H1–H7 | traps at runtime |
| `pipeline.wfr` | — | H1–H7 | composition builtins |
| `pointers.wfr` | — | H1–H7 | |
| `regions.wfr` | — | H1–H7 | see also `regions.ir` |
| `result_errors.wfr` | — | H1–H7 | |
| `runtime.wfr` | — | H1–H7 | runtime contract |
| `separate_objects.wfr` | `separate_left.wfr`, `separate_right.wfr`, `separate_core.wfr`, `separate_util.wfr` | H1–H7 | separate-objects pipeline |
| `slice_bounds.wfr` | — | H1–H7 | traps at runtime |
| `slice_range_bounds.wfr` | — | H1–H7 | traps at runtime |
| `slices.wfr` | — | H1–H7 | see also `slices.ir` |
| `strings.wfr` | — | H1–H7 | |
| `structs.wfr` | — | H1–H7 | |
| `table_switch.wfr` | — | H1–H7 | |
| `unreachable.wfr` | — | H1–H7 | `unreachable` lowers to a trap |
| `unsafe.wfr` | — | H1–H7 | `unsafe` escape hatch |
| `variables.wfr` | — | H1–H7 | |

### 5.2 `examples/bootstrap/` — exercise program

| Input | Levels | Notes |
|---|---|---|
| `examples/bootstrap/main.wfr` | H1–H7 | entry; import graph: `lexer.wfr`, `parser.wfr`, `ast.wfr`, `evaluator.wfr`, `console.wfr`, `errors.wfr` |
| `examples/bootstrap/golden.in` / `golden.out` | H7 | deterministic input and expected run output; `golden.out` equality is enforced on native Windows, while the current Linux `SEGV` baseline is recorded under §4.2 |

### 5.3 Backend and IR fixtures (no frontend levels)

| Input | Levels | Notes |
|---|---|---|
| `examples/casts.ir`, `control_flow.ir`, `regions.ir`, `slices.ir` | legacy reference only | pre-versioned syntax, not accepted by the current reader; corresponding `.wfr` programs supply H1–H7 coverage |
| `examples/wfr_abi_hello_linux.wfir` | H4–H7 (target `linux_x86_64`) | frontend-independent `.wfir` round trip, object determinism, and native run when on Linux |
| `examples/wfr_abi_hello_windows.wfir` | H4–H7 (target `windows_x86_64`) | frontend-independent `.wfir` round trip, object determinism, and native run when on Windows |
| `examples/wfr_abi_host.wfr` | host-shim | Wolframite-only driver over the `wfr_abi_host_*` entry points: version, parse/verify of the checked-in `.wfir`, object emission, Ferro link, run |

### 5.4 ore-level and doc-conformance inputs

| Input | Levels | Notes |
|---|---|---|
| `examples/smeltfile` | ore-level (outside the compiler harness) | `ore smelt` manifest fixture; covered by ore tests |
| `docs/syntax.md` marked examples (26 `wfr`/`wfr-body`/`wfr-imports` fences) | H1–H6 | extracted into synthetic corpus files; no synthetic entry is linked |
| `docs/semantics.md` marked examples (1 `wfr` fence) | H1–H6 | same extraction path |
| `docs/runtime.md` `wfr` fences (6) | H1–H6, except fence 2 at H1–H3 | all six are in the parity corpus; fence 2's reserved-parameter rejection is recorded under §4.2 |

### 5.5 Negative and error-path inputs

`tests/parity/corpus/` contains `bad_cast.wfr`, `bad_escape.wfr`,
`definite_init.wfr`, `import_cycle.wfr` (+ `import_cycle_other.wfr`),
`invalid_byte.wfr`, `non_exhaustive_match.wfr`, `truncated_escape.wfr`,
`truncated_input.wfr`, `unterminated_comment.wfr`, and `unterminated_string.wfr`.
Every case except `non_exhaustive_match.wfr` uses H1–H3 and must reject
deterministically. `non_exhaustive_match.wfr` is deliberately an accepted H1–H7
case: exhaustiveness failure is a runtime trap in the current seed, not a
compile-time rejection. `import_cycle_other.wfr` is support, not a separate
corpus entry.

### 5.6 Declaration/type parser inputs

`tests/parity/declarations/` is the focused native-parser corpus checked by
`compiler/wfr/parser_decl_parity.wfr`; its seed-generated AST and diagnostic
records live in `expected/<case>/`. These inputs use H2–H3 only and are separate
from the full-pipeline corpus above.

| Input | Levels | Notes |
|---|---|---|
| `valid.wfr` | H2–H3 | all declaration forms and supported type constructors; imports `math.wfr` and `os/path.wfr`, whose canonical AST sections are checked independently |
| `extern_main.wfr` | H2–H3 | extern `main` rejection |
| `extern_body.wfr` | H2–H3 | extern body rejection |
| `extern_generic.wfr` | H2–H3 | extern generic-parameter rejection |
| `struct_method.wfr` | H2–H3 | method-in-struct recovery and following-brace diagnostic |
| `missing_body.wfr` | H2–H3 | EOF at a required function body |
| `type_question.wfr` | H2–H3 | postfix propagation rejected in a parameter type |
| `bad_field.wfr` | H2–H3 | missing field colon and aggregate recovery |

### 5.7 Expression parser golden inputs

`tests/parity/parser/precedence.wfr` is a focused H2 input checked by
`compiler/wfr/parser_parity.wfr`. Its seed-generated records live in
`expected/precedence/`; the semantic rejection is only the intentional absence
of `main`. The golden covers every precedence family, left/right associativity,
unary and postfix chains, cast chaining, pipelines, closures, ranges, and
compound assignment.

### 5.8 Parser recovery and trivia inputs

`tests/parity/parser/recovery/` contains the focused H2–H3 inputs selected by
`compiler/wfr/parser_recovery_parity.manifest`. Seed-generated `ast.txt` and
`parser.txt` records live in `tests/parity/parser/expected/<case>/`. These are
single-module parser checks, independent of semantic analysis and linking.

| Recovery area | Inputs | Levels |
|---|---|---|
| Rejected declarations | `extern_bad_shorthand.wfr`, `extern_shorthand_body.wfr`, `interface_decl.wfr`, `impl_block.wfr`, `class_decl.wfr`, `property_block.wfr`, `struct_inheritance.wfr` | H2–H3 |
| Function and type recovery | `fn_type_missing_arrow.wfr`, `bare_fn_type.wfr`, `missing_param_list.wfr`, `missing_return_type.wfr`, `missing_shorthand_body.wfr`, `generic_params_missing_close.wfr`, `impl_type.wfr`, `impl_pointer.wfr` | H2–H3 |
| Generic and index delimiters | `empty_brackets.wfr`, `generic_close_mismatch.wfr`, `generic_eof.wfr` | H2–H3 |
| Propagation and cast restrictions | `double_question.wfr`, `question_field_type.wfr`, `question_fn_return_type.wfr`, `question_let_type.wfr`, `question_return_type.wfr`, `as_let_type.wfr`, `as_param_type.wfr` | H2–H3 |
| Statement and expression recovery | `array_recovery.wfr`, `call_recovery.wfr`, `match_recovery.wfr`, `statement_recovery.wfr`, `unsafe_value.wfr` | H2–H3 |
| Comment/trivia independence | `trivia.wfr` (accepted) | H2–H3 |

The dense-prefix termination input is embedded in `parser_parity.wfr` and mirrors
the seed parser's no-crash regression source. It is a termination/progress check,
not a snapshot case.

### 5.9 Module-graph inputs

`compiler/wfr/module_graph_parity.manifest` maps each entry to a seed-generated
record under `tests/parity/module_graph/expected/`. The positive entries are
`examples/imports.wfr`, `examples/namespaces.wfr`,
`examples/module_generics.wfr`, and `examples/separate_objects.wfr`, together
with their recursive imports. The negative entries are the existing
`tests/parity/corpus/import_cycle.wfr` cycle and the focused
`tests/parity/module_graph/import_ambiguity.wfr` and `missing_import.wfr`
inputs. `left/util.wfr` and `right/util.wfr` support the ambiguity case. These
records cover graph structure, per-module symbols and aliases, and diagnostic
acceptance and locations; they do not replace the ordinary H1–H7 snapshots.

### 5.10 Resolver binding inputs

`compiler/wfr/resolve_parity.manifest` maps each entry to a seed-generated
`wfr-resolution 1` record under `tests/parity/resolution/expected/`. The ordinary
entries are the same top-level example, bootstrap, negative, and documentation
sources used by the main harness; recursive imports are resolved as part of
their entry graphs. The focused inputs under `tests/parity/resolution/` cover
first-class function values and rewrites, implicit `Option`/`Result` construction
and matching, lexical shadowing, extern and prelude pipeline callees, undefined
names, invalid generic/extern/main/prelude function values, runtime and prelude
collisions at every binder kind, composition-name reservations, duplicate
fields/variants/parameters/externs, and missing module members. These records
check binding sites and resolver-stage diagnostics; they do not include later
typechecking or lowering artifacts.

### 5.11 Structural type and inference inputs

`compiler/wfr/type_parity.manifest` maps each entry to a seed-generated
`wfr-types 1` record under `tests/parity/types/expected/`. Its 108 ordinary
entries mirror the resolver manifest so module graphs, negative inputs, and all
documentation fences exercise the same resolved ASTs. The four additional
entries under `tests/parity/types/` are `type_model.wfr` (every structural type
family and expected-literal propagation), `width_mismatch.wfr` (binary and
comparison width errors), `signedness_mismatch.wfr` (equal-width signedness),
and `explicit_casts.wfr` (explicit conversions without implicit-width errors).
These records check structural types and literal/integer inference only; they
do not claim full expression-typechecking or lowering parity.

### 5.12 Expression, match, cast, and ABI inputs

`compiler/wfr/semantic_core_parity.manifest` maps 110 entries to seed-generated
`wfr-semantic-core 1` records under `tests/parity/semantic_core/expected/`.
Ninety-nine inputs are shared with the structural-type corpus; the remaining
eleven are focused fixtures. `aggregate_abi.wfr`, `calls.wfr`,
`expression_errors.wfr`, `call_errors.wfr`, and `binding_errors.wfr` cover
aggregate classes, direct/indirect/prelude calls, contextual closures, and
expression diagnostics. `matches.wfr`, `match_errors.wfr`, and
`match_fallbacks.wfr` cover scalar/enum patterns, payload bindings, guards,
propagation, and accepted non-exhaustive cases. `cast_matrix.wfr`,
`cast_errors.wfr`, and `unsafe_cast_errors.wfr` cover every legal conversion
family, every rejected conversion family, unsafe-only operations, cast rvalues,
and computed-pointer dereferences. The manifest's exact exclusions are listed
in §4.1; these records do not claim generic-instantiation, comptime-evaluation,
memory-safety, or lowering parity.

### 5.13 Memory-safety inputs

`compiler/wfr/memory_safety_parity.manifest` maps 130 entries to seed-generated
`wfr-memory-safety 1` records under `tests/parity/memory_safety/expected/`. It
includes every semantic-core/generic input and 12 additional fixtures: ten
sources under `tests/parity/memory_safety/`, `examples/moves.wfr`, and the
ordinary `tests/parity/corpus/definite_init.wfr` negative. These sources cover
R43–R46, R48, R51, and R64–R65 accept/reject behavior, diagnostic counts, and
statement-level locations. Snapshot text uses LF on every host; the existing
semantic-core snapshot directory has a scoped `.gitattributes` rule for the
same determinism requirement.

### 5.14 Comptime inputs

`compiler/wfr/comptime_parity.manifest` maps 162 entries to seed-generated
`wfr-comptime 1` records under `tests/parity/comptime/expected/`. It includes the
complete memory-safety manifest, both ordinary comptime examples, every ordinary
and documentation input deferred by the intermediate semantic manifests, both
focused module-graph negatives, and focused sources under
`tests/parity/comptime/` for builtins, generic specialization, cross-module
calls, scalar and aggregate values, every comptime diagnostic class, and
execution limits. `cross_module_math.wfr` is import support rather than a
separate entry. The generic manifest covers the same 162-entry union and stores
its mangle and diagnostic records under `tests/parity/generics/expected/`.
Snapshot text uses LF on every host, enforced by scoped `.gitattributes` rules in
both expected directories.

### 5.15 `.wfir` reader inputs (backend IR core)

`libs/backend/src/wfr/reader_parity.manifest` maps 45 focused inputs to
seed-generated `wfr-reader 1` records under `tests/parity/wfir/expected/`. Each
record pins the accept/reject outcome and, for rejections, the diagnostic kind
(syntax or verification) and its one-based line/column; message text is free and
deliberately excluded. The seed producer is
`zig build parity -- reader <input> <output-file>` (two runs, byte-equal before
writing). Four accepted inputs exercise canonical round-trips (minimal, the
documented example, a full module covering every instruction family, and an
unanchored block layout); the rest cover one reader or verifier rule each:
header/version/target rejection, type-table and reference checks, duplicate
externs, global kinds and data-byte ranges, relocation resolution, string
escapes, opcode and predicate names, fconst hex width, integer ranges, result
slot anchoring, block layout reconstruction, out-of-range function/global/block
references, and the verifier's conversion, phi-predecessor, and terminator rules.
The same inputs are checked by `zig build ore -- test
libs/backend/src/wfr/reader_parity.wfr`, which also round-trips all 160
seed-generated `module.wfir` snapshots through the Wolframite reader and printer
byte-for-byte, twice per snapshot. Corpus text uses LF, enforced by a scoped
`.gitattributes` rule.

### 5.16 Simulator inputs (backend execution)

`libs/backend/src/wfr/sim_parity.manifest` maps 62 `case-id input-path` entries
to seed-generated `wfr-sim 1` records under `tests/parity/sim/expected/`. The
corpus is every `examples/*.wfr` H5 snapshot (plus `examples/bootstrap/main.wfr`),
the four accepted reader fixtures, the checked-in `wfr_abi_hello_linux.wfir`,
four documentation modules with an executable entry, and focused inputs under
`tests/parity/sim/` for trap, divide-by-zero, instruction-limit, table-switch
trap, float conversion, `f16` conversion, and an opcode-family program (the
remainder of the instruction set: `udiv`, `urem`, `or`, `shl`, `shr`, `fmul`,
`fdiv`, every `icmp`/`fcmp` predicate). Together the cases execute every
instruction family in the IR. A case without `main` records `no-main`; extern
calls stop at `ExternalCallUnimplemented`; `accepted_full.wfir` reaches
`UninitializedSlot` exactly as the seed does. The runner caps execution at
10,000 instructions (every corpus case finishes far below it except the
deliberate limit loop).

### 5.17 x86-64 emission inputs (backend codegen)

`libs/backend/src/wfr/x86_parity.manifest` maps 177 inputs to seed-generated
`wfr-x86 1` records under `tests/parity/x86/expected/`: 14 focused fixtures,
the checked-in minimal/documented `wfr_abi` fixtures and the Linux hello
module, plus all 160 corpus modules (both targets, every snapshot). Each record
pins the object-level emission product: `.text` and `.data` bytes as lowercase
hex, then the symbol table (name, section, value, size, function flag) and the
relocation list (section, offset, symbol, kind, addend), in emission order. The
seed producer is `zig build parity -- x86 <input> <output-file>` (two runs,
byte-equal before writing); the manifest check is
`zig build ore -- test libs/backend/src/wfr/x86_parity.wfr`, which also
verifies ambient-region release.

The inputs cover the whole emitter: signed and unsigned ALU, shifts, and all
ten `icmp` predicates; division and remainder; sized and unsized `alloca`,
`ptr_add`, and 8/16/32/64-bit loads and stores; branches, `cond_br`, loop back
edges, phi resolution, `ret`/`ret_void`, and `trap`; direct, extern, and
indirect calls with register and stack arguments on both targets, including
`sret`-shaped calls that pass an aggregate destination pointer as the first
argument; `malloc`, and narrow/float extern results; SysV and Win64 frames
including stack-passed parameters and the Windows guard-page probes; string,
data, and `fn_array` globals with `global_addr`/`func_addr` relocations; all
ten conversion opcodes (`sext`/`zext`/`trunc`/`fptosi`/`sitofp`/`fptrunc`/
`fpext`/`inttoptr`/`ptrtoint`/`bitcast`), including parameter sources whose
type is unknown; `fconst`, the four scalar float binops and all six `fcmp`
predicates at f32 and f64; and `table_switch` dispatch, stubs, phi resolution
and jump-table data (the corpus `examples/table_switch` module has 64 cases).

The port mirrors the seed's register assignment exactly: every parameter and
value-producing instruction owns one 8-byte frame slot (plus one data area per
`alloca`), assigned downward from `rbp`; `rax`/`rdx`/`xmm0` are the only
scratch registers; the frame is 32 bytes plus the slots, rounded to 16 and
offset by 8 so calls see a 16-aligned `rsp`. Branch displacements are patched
after all block offsets are known; jump tables are emitted after the function
symbol (each with its own `__wfr_switch_` symbol) and the stub jumps resolve
through the same patch list. Emit selection for separate objects remains
deferred.

The record is exactly the disassembler's input (`.text` bytes, symbols,
relocations), so record equality entails disasm dump equality; the readable
dump is the seed's `ore disasm` over either byte stream. A standalone
`disasm.wfr` comparison lands with `wfc disasm` in Phase 8.

### 5.18 Object-emission inputs (backend object writers)

`libs/backend/src/wfr/obj_parity.wfr` shares `x86_parity.manifest` (177
entries, §5.17) and maps each case to a seed-generated `wfr-object 1` record
under `tests/parity/object/expected/`. Each record pins the complete
relocatable object as lowercase hex: `format elf` for `linux_x86_64` inputs (95
records), `format pe` for `windows_x86_64` inputs (82 records), then `status` and
the object bytes. The record's input is exactly the x86 record's text/data
bytes, symbols, and relocations, so the two levels cover the same corpus. The
seed producer is `zig build parity -- object <input> <output-file>` (two runs,
byte-equal before writing); the manifest check is
`zig build ore -- test libs/backend/src/wfr/obj_parity.wfr`, which also
verifies ambient-region release. Both writers reject relocation kinds their
format cannot encode (ELF: `secrel32`; PE/COFF: `tpoff32`), pinned by the
modules' own tests.

### 5.19 Host-boundary inputs (backend entry module)

`libs/backend/src/wfr/host_parity.wfr` drives the `wfr_abi` host entry points
through their Wolframite definitions over `reader_parity.manifest` (§5.15).
Every case is parsed through `wfr_abi_host_parse` and must reproduce the seed
reader's `wfr-reader 1` record (accept, or reject with kind, line, column)
byte for byte, read from the C-layout diagnostic record. Accepted modules must
also re-verify and emit the same object bytes twice. The empty input is
excluded: it is the boundary's own invalid_argument rule (the shim rejects it
before the reader runs), covered by `host.wfr`'s tests along with the
size-query, destroy, invalid-handle, and malformed-input paths. The check is
`zig build ore -- test libs/backend/src/wfr/host_parity.wfr`. End-to-end
object parity through the boundary is the wfc snapshot gate (§4.1.2).

### 5.20 Ferro object-reader inputs (linker)

`libs/backend/src/wfr/be_ferro_parity.manifest` maps 23 cases to one combined
seed-generated `wfr-ferro 1` record in `tests/parity/ferro/expected.txt`.
Sixteen direct-object cases cover ELF64 and PE/COFF objects from the parity
snapshots (tiny and large modules, data-heavy programs, closures, regions/TLS,
the aggregate ABI, and the host-boundary example). Four archive cases
synthesize GNU `ar` containers from the same objects (ELF pair, ELF plus a
skipped non-object member, COFF pair, mixed-format members), so archive member
selection and the text/data/TLS merge are compared as well. Three error cases
pin the ObjectMissing and ObjectReadFailed outcomes (missing path, empty file,
non-object text). Each record lists every section (index, name, file offset,
size, flags, type, alignment, content length), every symbol (index, name,
section, value, size, binding), and every relocation (index, target section,
offset, symbol, kind, addend) in file order. The seed producer is
`zig build parity -- ferro-reader <manifest> <output-file>` (two runs,
byte-equal before writing); the manifest check is
`zig build ore -- test libs/backend/src/wfr/be_ferro_parity.wfr`, which also
verifies ambient-region release.

### 5.21 Ferro link inputs (linker)

`libs/backend/src/wfr/be_ferro_link_parity.manifest` maps 20 cases to one
combined seed-generated `wfr-ferro-link 1` record in
`tests/parity/ferro/link_expected.txt`. Twelve positive cases link corpus
program objects (hello, a two-object program with colliding globals, closures,
strings, regions, the aggregate ABI — ELF64 and PE/COFF) against a runtime
object compiled from the checked-in `tests/parity/wfir/ferro_link_runtime_*.wfir`
stand-in, which defines every `wfr_std_*` name the corpus references, so
resolution succeeds and the merged image is deterministic. Two `linkarch`
cases wrap the compiled runtime and a second corpus object in synthesized
single-member GNU `ar` containers and merge them canonically; two `linkobj`
cases pin the UndefinedSymbol taxonomy (a runtime without `wfr_std_print`);
`missing` and `garbage` cases pin ObjectMissing and ObjectReadFailed. Each
record dumps the merged program and runtime objects in the reader record
format, then the link status; on success the merged image (text/data/bss/TLS
sizes, abs32/addr64 site counts, import thunks, descriptor address and size,
and the name-sorted symbol map) and on UndefinedSymbol the unresolved names in
discovery order. The seed producer is
`zig build parity -- ferro-link <manifest> <output-file>` (two runs,
byte-equal before writing); the manifest check is
`zig build ore -- test libs/backend/src/wfr/be_ferro_link_parity.wfr`, which
also verifies ambient-region release. The resolver's undefined-symbol message
itself moves to the link driver (S7.4), which owns user-facing diagnostics;
the ported resolver returns the name list instead of printing.

### 5.22 Ferro executable-emission inputs (linker)

`libs/backend/src/wfr/be_ferro_exec_parity.manifest` maps five cases to one
combined seed-generated `wfr-ferro-exec 1` record in
`tests/parity/ferro/exec_expected.txt`: the hello program as an ELF64 and a
PE/COFF executable, a two-object program for both formats, and the PE GUI
flavor. Each case merges the corpus program objects with a runtime stand-in
(`ferro_link_runtime_*.wfir`), builds the executable image through
`be_ferro_elf`/`be_ferro_pe`, and pins the complete image bytes. The seed
producer is `zig build parity -- ferro-exec <manifest> <output-file>` (two
runs, byte-equal before writing); the manifest check is
`zig build ore -- test libs/backend/src/wfr/be_ferro_exec_parity.wfr`.

### 5.23 Generated and toolchain corpora (hardening sweep)

Three cases expand the corpus past hand-written scale; all three are accepted
inputs at H1–H6 on both targets, never run.

| Input | Levels | Notes |
|---|---|---|
| `tests/parity/generated/large_module.wfr` | H1–H6 | a deterministic ~2,300-line single module generated by `scripts/gen-large-module.py` (edit the script, never the module): 14 structs, 8 enums, generic scaffolding, and ~200 functions covering every statement and pattern family, closures, comptime forms, propagation, regions, and pipelines, plus a checksumming `main`. Regenerate and re-`--update` the snapshots after changing the generator. The same input joined the lowering manifest (`lower_parity.manifest`, 48 cases), so the in-process Wolframite frontend must also reproduce its `.wfir` bytes. |
| `compiler/wfr/main.wfr` (case `toolchain/frontend`) | H1–H6, determinism-only | the frontend tree as a corpus input: the producer compiles it twice per target and asserts acceptance and byte-identical products. No checked-in snapshots (the H1–H4 dumps of a 33k-line tree would outweigh the rest of the corpus; the cross-pipeline object comparison is the fixed point's generation-1 check, §4.1.3). Heavy: skipped by external producers unless `--heavy`. |
| `libs/backend/src/wfr/host.wfr` (case `toolchain/backend`) | H1–H6, determinism-only | the backend program root under the same rules. |

The generated module was compiled by both pipelines and produces byte-identical
`.wfir` bytes (the H5 snapshots pin this per target).