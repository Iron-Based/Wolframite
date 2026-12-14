# wfc shared core

Shared library modules for the wfc program live in this directory: growable
containers, text utilities, and the shared diagnostic model. Pass modules
reach them through relative imports (for example `import lib::list` loads
`lib/list.wfr` beside the importing file).

## Modules

- `fs.wfr` — typed filesystem wrappers over the `wfr_std_file_*` contract
  (docs/runtime.md "Filesystem"): `read_file`/`write_file`/`delete_file`
  return `Result[usize, FileError]`, `file_exists` returns `bool`, and
  `slurp_file(path, &mut out)` reads a whole file into an ambient-region
  buffer (growing on `TooLarge`), returning `Ok(n)`/`Err(FileError)` and
  setting `out` — the slice travels through a caller-owned out-param because
  aggregate fields of a by-value returned struct dangle (see below).
- `mem.wfr` — raw allocation helpers over `wfr_std_alloc`/`wfr_std_free`
  (the ambient region), `copy_bytes`, `raw_slice`, `allocation_count`.
- `diagnostics.wfr` — the shared `Diagnostic` model (severity, phase, code,
  span, message, notes), with packed scalar storage and typed accessors.
- `list.wfr` — `List[T]`: growable array (`data`/`len`/`capacity`) with
  checked `append`/`append_raw`/`insert`/`grow` (`Result` returns), trapping
  `get`/`set`/`remove`/`pop` on bounds violations, and `read_into` for
  caller-owned aggregate outputs.
- `map.wfr` — `Map[K, V]`: open addressing with linear probing and
  tombstones over raw slot buffers; integer keys via `hash_u64`/`eq_u64`,
  String keys via the local `hash_string`/`eq_string` wrappers. Key ops are
  passed per call as fn values.
- `text.wfr` — generic slice helpers (`equals`/`starts_with`/`index_of`)
  plus byte/string equality and `hash_string`.
- `intern.wfr` — string interning: each distinct String gets one stable
  `u32` sid, backed by a `List[String]` (sid -> text) plus a
  `Map[String, u32]` (text -> sid) pair.
- `string_builder.wfr` — a StringBuilder is a `List[u8]`; the module adds
  `append`/`append_byte`/`append_i64`/`append_u64` (Result returns),
  `bytes` (live view), `to_string` (stable copy), `clear`.
- `parse.wfr` — checked integer parsing over `[]u8`: `parse_u64`,
  `parse_i64`, `parse_uint` (base 2..36) with a `ParseError` enum.

All allocation routes through the ambient region (plain `wfr_std_alloc`
calls). There is no general formatting subsystem: diagnostics compose
`itoa`/`utoa`/`string_concat` (ADR-0001 §2).

## Backend workarounds in use

The modules avoid several current-backend miscompilations, kept local so
the workarounds are greppable:

- Typed pointer arithmetic (`(&T) + i`) mis-scales for element sizes other
  than 1 and 8, and typed stores through `&mut T` are always 8 bytes wide —
  so `list.read_at`/`write_at` compute the byte address by hand
  (`index * @sizeOf(T)`) and copy exactly `@sizeOf(T)` bytes.
- Struct-init with inline generic fn calls mis-assigns fields; bind the
  field values to locals first.
- Reading a generic-typed struct field through a `&`/`&mut` parameter
  returns garbage, so `intern`/`string_builder` take the `List`/`Map`
  directly instead of a wrapper struct.
- Enum values cannot be compared with `==`, and a match-bound `Err`/`Some`
  payload loses its type — use nested patterns (`Err(Overflow) => ...`).
- Result/Option payloads wider than 8 bytes mis-store, so `to_string`
  returns the `String` directly (trapping on OOM) rather than `Ok(...)`.
- A by-value returned struct stores its aggregate fields (slices, enums) as
  pointers to the callee's stack allocas, which dangle after the return —
  read such a field immediately or pass it back through a `&mut` out-param
  in the caller's frame instead (`fs.slurp_file` does the latter). Records
  persisted in lists use flat scalar fields; `append_raw` and `read_into`
  copy their bytes without additional by-value aggregate calls.
- `mem.raw_slice` allocates its descriptor in the ambient region; a stack
  local would dangle after return.

Run the tests with `ore test compiler/wfr/main.wfr`.
