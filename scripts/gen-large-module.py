#!/usr/bin/env python3
"""Regenerate tests/parity/generated/large_module.wfr.

The output is a deterministic ~1800-line Wolframite module that stress-tests
the toolchain at a scale the hand-written corpus never reaches: hundreds of
declarations, every statement and pattern family, generics, closures,
comptime forms, and propagation, all in one module. Edit this script, run it,
and commit the regenerated module; never edit the module by hand.
"""

import os

OUT = os.path.join(os.path.dirname(__file__), "..", "tests", "parity", "generated", "large_module.wfr")

# Scalar field types; index 0 stays i64 so record ids are always signed words.
FIELD_TYPES = ["i64", "f64", "u8", "i32", "u32", "bool", "u64", "[]u8"]
FIELD_NAMES = ["ident", "weight", "kind", "name", "ratio", "flags", "stamp", "alive"]
PHASE_VARIANTS = 8

lines = []


def emit(text=""):
    lines.append(text)


def fn(name, params, ret, body):
    sig = f"fn {name}({', '.join(params)})"
    if ret:
        sig += f" -> {ret}"
    emit(sig + " {")
    for row in body:
        emit("    " + row)
    emit("}")
    emit()


def field_type(record, index):
    if index == 0:
        return "i64"
    return FIELD_TYPES[(record + index) % len(FIELD_TYPES)]


def field_count(record):
    return 4 + (record % 5)


def literal_for(ty):
    return {
        "i64": "1",
        "f64": "2.5",
        "u8": "7",
        "i32": "3",
        "u32": "9",
        "bool": "true",
        "u64": "5",
        "[]u8": '"text"',
    }[ty]


# --- module-level globals -----------------------------------------------------
emit("let module_tag = \"generated large module\"")
emit()
emit("mut adjust: i64 = 0")
emit()
emit("fn bump_adjust(by: i64) -> i64 {")
emit("    adjust += by")
emit("    return adjust")
emit("}")
emit()

# --- structs -------------------------------------------------------------------
for s in range(14):
    emit(f"struct Record{s} {{")
    for f in range(field_count(s)):
        emit(f"    {FIELD_NAMES[f]}: {field_type(s, f)},")
    emit("}")
    emit()

# --- enums ---------------------------------------------------------------------
for e in range(4):
    emit(f"enum Phase{e} {{")
    for v in range(PHASE_VARIANTS):
        emit(f"    Step{e}_{v},")
    emit("}")
    emit()

for e in range(3):
    emit("enum Signal%d {" % e)
    emit(f"    Quiet{e},")
    emit(f"    Pulse{e}(i64),")
    emit(f"    Burst{e}(u8),")
    emit("}")
    emit()

emit("enum Wrap[T] {")
emit("    Full(T),")
emit("    Empty,")
emit("}")
emit()

# --- generic scaffolding --------------------------------------------------------
emit("struct Pair[A, B] {")
emit("    first: A,")
emit("    second: B,")
emit("}")
emit()

emit("struct Cell[T] {")
emit("    value: T,")
emit("}")
emit()

emit("fn pick_first[A, B](p: Pair[A, B]) -> A {")
emit("    return p.first")
emit("}")
emit()

emit("fn swap_pair[A, B](p: Pair[A, B]) -> Pair[B, A] {")
emit("    return Pair{ .first = p.second, .second = p.first }")
emit("}")
emit()

emit("fn cell_default[T](value: T) -> Cell[T] {")
emit("    return Cell{ .value = value }")
emit("}")
emit()

emit("fn wrapped[T](value: T) -> Wrap[T] {")
emit("    return Full(value)")
emit("}")
emit()

emit("fn unwrap_or[T](w: Wrap[T], fallback: T) -> T {")
emit("    return match w {")
emit("        Full(v) => v,")
emit("        Empty => fallback,")
emit("    }")
emit("}")
emit()

# --- family A: loops and arithmetic ---------------------------------------------
for i in range(24):
    n = 3 + (i % 9)
    fn(f"loop_checksum_{i}", [f"base{i}: i64"], "i64", [
        f"mut total: i64 = base{i} % 97",
        f"mut step: i64 = {n}",
        "while step > 0 {",
        "    total = total * 3 + step",
        "    if total > 100000 { total = total % 99991 }",
        "    step = step - 1",
        "}",
        f"for k in 0..{n + 2} {{",
        "    if k % 2 == 0 { total = total + k as i64 }",
        f"    else {{ total = total - {i} }}",
        "}",
        "return total",
    ])

# --- family B: matches over enums and integers ----------------------------------
for i in range(20):
    emit(f"fn classify_signal_{i}(s: Signal{i % 3}, x: i32) -> i64 {{")
    emit("    let tier = match x {")
    emit(f"        {i} => 100,")
    emit("        _ if x < 0 => x as i64,")
    emit("        _ => x as i64,")
    emit("    }")
    emit("    return match s {")
    emit(f"        Quiet{i % 3} => 0,")
    emit(f"        Pulse{i % 3}(v) => v * {i + 2},")
    emit(f"        Burst{i % 3}(b) => b as i64 + tier,")
    emit("    }")
    emit("}")
    emit()

for i in range(20, 32):
    emit(f"fn phase_weight_{i}(p: Phase{i % 4}, x: i64) -> i64 {{")
    emit("    let base = match p {")
    for v in range(PHASE_VARIANTS):
        emit(f"        Step{i % 4}_{v} => {v * (i + 3)} as i64,")
    emit("    }")
    emit("    return match x {")
    emit("        0 => base,")
    emit("        _ if x > 1000 => base - x % 1000,")
    emit("        _ => base + x,")
    emit("    }")
    emit("}")
    emit()

# --- family C: propagation chains -----------------------------------------------
for i in range(16):
    emit(f"fn checked_div_{i}(a: i64, b: i64) -> Result[i64, String] {{")
    emit("    if b == 0 {")
    emit(f'        return Err("divide by zero in checked_div_{i}")')
    emit("    }")
    emit("    return Ok(a / b)")
    emit("}")
    emit()

    emit(f"fn propagate_div_{i}(a: i64, b: i64) -> Result[i64, String] {{")
    emit(f"    let first = checked_div_{i}(a, b)?")
    emit(f"    let second = checked_div_{i}(first + {i}, b + 1)?")
    emit("    return Ok(first + second)")
    emit("}")
    emit()

    emit(f"fn optional_sum_{i}(a: Option[i64], b: Option[i64]) -> i64 {{")
    emit("    let left = match a {")
    emit("        Some(x) => x,")
    emit("        None => 0 as i64,")
    emit("    }")
    emit("    let right = match b {")
    emit("        Some(y) => y,")
    emit("        None => 0 as i64,")
    emit("    }")
    emit("    return left + right")
    emit("}")
    emit()

emit("fn settled(result: Result[i64, String]) -> i64 {")
emit("    return match result {")
emit("        Ok(v) => v,")
emit("        Err(_) => 0 as i64,")
emit("    }")
emit("}")
emit()

# --- family D: closures ----------------------------------------------------------
for i in range(12):
    fn(f"make_offset_{i}", [f"base{i}: i64"], "fn(i64) -> i64", [
        f"return |x| x * {i + 2} + base{i}",
    ])
    fn(f"apply_offset_{i}", [f"base{i}: i64", "x: i64"], "i64", [
        f"let add = make_offset_{i}(base{i})",
        "return add(x)",
    ])
    fn(f"closure_block_{i}", ["x: i64"], "i64", [
        "let scale = |v: i64| {",
        f"    let shifted = v + {i}",
        "    return shifted * 2",
        "}",
        "return scale(x)",
    ])

# --- family E: strings and slices ------------------------------------------------
for i in range(10):
    fn(f"byte_score_{i}", ["text: String"], "i64", [
        "mut total: u32 = 0",
        "for byte in text {",
        "    total += byte as u32",
        "}",
        f"return total as i64 + text.len as i64 * {i + 1}",
    ])
    fn(f"string_probe_{i}", ["text: String"], "i64", [
        f'let tag = "probe" + itoa({i} as i64)',
        "if string_eq(text, tag) {",
        "    return 1",
        "}",
        "let joined = string_concat(text, tag)",
        "if joined.len < 2 {",
        "    return -1",
        "}",
        "let head = joined[0..2]",
        f"return head.len as i64 + byte_score_{i}(joined)",
    ])

# --- family F: records and defer --------------------------------------------------
for i in range(10):
    count = field_count(i)
    args = ", ".join(f"{FIELD_NAMES[f]}: {field_type(i, f)}" for f in range(count))
    pairs = ", ".join(f".{FIELD_NAMES[f]} = {FIELD_NAMES[f]}" for f in range(count))
    names = ", ".join(FIELD_NAMES[f] for f in range(count))
    emit(f"fn build_record_{i}({args}) -> Record{i} {{")
    emit(f"    let record = Record{i}{{ {pairs} }}")
    emit("    defer assert(record.ident >= 0)")
    emit("    return record")
    emit("}")
    emit()

    emit(f"fn record_score_{i}({args}) -> i64 {{")
    emit(f"    let record = build_record_{i}({names})")
    emit(f"    return record.ident + {i}")
    emit("}")
    emit()

# --- family G: regions, casts, pipelines ------------------------------------------
for i in range(8):
    fn(f"region_score_{i}", ["seed: i64"], "i64", [
        f"region scratch_{i} {{",
        '    let label = "region" + itoa(seed)',
        "    defer assert(label.len >= 6)",
        f"    let width = label.len as i64 + seed % {i + 3}",
        "    if width < 0 { return -1 }",
        "    return width",
        "}",
        f"return seed + {i}",
    ])

for i in range(8, 14):
    fn(f"cast_matrix_{i}", ["raw: i64"], "i64", [
        "let narrow = raw as i32",
        "let wider = narrow as i64",
        "let small = raw as u8",
        "let up = small as i32",
        f"return wider + up as i64 + raw % {i * 7 + 11}",
    ])

for i in range(6):
    fn(f"piped_{i}", ["x: i64"], "i64", [
        f"let doubled = x |> scale_by_{i}",
        f"let shifted = x |> add_offset_{i}(_, {i + 1})",
        "return doubled + shifted",
    ])

for i in range(6):
    fn(f"scale_by_{i}", ["x: i64"], "i64", [f"return x * {2 * i + 2}"])

for i in range(6):
    fn(f"add_offset_{i}", ["x: i64", "by: i64"], "i64", [f"return x + by * {i + 2}"])

# --- family H: comptime ------------------------------------------------------------
emit("fn comptime_square(n: i64) -> i64 {")
emit("    return n * n")
emit("}")
emit()
emit("fn comptime_sum_to[T](n: T) -> T {")
emit("    if n == 0 { return 0 }")
emit("    return n + comptime_sum_to(n - 1)")
emit("}")
emit()
emit("let comptime_square_seven = comptime comptime_square(7)")
emit("let comptime_total = comptime comptime_sum_to(10)")
emit("let comptime_table: [comptime comptime_square(3)]i32 = [1, 2, 3, 4, 5, 6, 7, 8, 9]")
emit("let comptime_scale = comptime {")
emit("    let base = 3 as i64")
emit("    let extra = if base == 3 { 4 as i64 } else { 0 as i64 }")
emit("    base + extra")
emit("}")
emit()
emit("comptime {")
emit('    @assert(comptime_square_seven == 49, "comptime square failed")')
emit('    @assert(comptime_total == 55, "comptime sum failed")')
emit('    @assert(comptime_table[8] == 9, "comptime table failed")')
emit('    @assert(comptime_scale == 7, "comptime scale failed")')
emit("}")
emit()

for i in range(6):
    fn(f"comptime_probe_{i}", ["x: i64"], "i64", [
        f"let scaled = x * comptime_scale + comptime_table[{i}] as i64",
        "return scaled + comptime_square_seven % 13",
    ])

# --- main ---------------------------------------------------------------------------
emit("fn main() -> i32 {")
emit("    mut total: i64 = 0")
emit("    total += loop_checksum_0(1)")
emit("    total += loop_checksum_7(2)")
emit("    total += loop_checksum_13(3)")
emit("    total += loop_checksum_23(4)")
emit("    total += classify_signal_0(Quiet0, 3)")
emit("    total += classify_signal_9(Pulse0(12), -4)")
emit("    total += classify_signal_14(Burst2(9), 14)")
emit("    total += classify_signal_19(Burst1(2), 0)")
emit("    total += phase_weight_20(Step0_0, 5)")
emit("    total += phase_weight_27(Step3_6, 1001)")
emit("    total += phase_weight_31(Step3_3, -7)")
emit("    total += settled(propagate_div_0(84, 6))")
emit("    total += settled(propagate_div_7(240, 4))")
emit("    total += settled(propagate_div_15(90, 9))")
emit("    total += optional_sum_3(Some(9 as i64), Some(8 as i64))")
emit("    total += optional_sum_11(None, Some(8 as i64))")
emit("    total += apply_offset_3(10, 6)")
emit("    total += apply_offset_9(20, 5)")
emit("    total += closure_block_5(30)")
emit("    total += closure_block_11(40)")
emit('    total += byte_score_0("generated")')
emit('    total += byte_score_9("large module corpus")')
emit('    total += string_probe_4("probe4")')
emit('    total += string_probe_8("other")')
emit("    total += bump_adjust(6)")
emit("    total += bump_adjust(-2)")
for r in (0, 4, 9):
    count = field_count(r)
    call_args = ", ".join(literal_for(field_type(r, f)) for f in range(count))
    emit(f"    total += record_score_{r}({call_args})")
emit("    total += region_score_0(10)")
emit("    total += region_score_7(20)")
emit("    total += cast_matrix_8(300)")
emit("    total += cast_matrix_13(900)")
emit("    total += piped_0(6)")
emit("    total += piped_5(7)")
emit("    total += comptime_probe_0(2)")
emit("    total += comptime_probe_5(3)")
emit("    total += pick_first(Pair{ .first = 8 as i64, .second = 9 as i64 })")
emit("    total += swap_pair(Pair{ .first = 5 as i64, .second = 6.0 }).second")
emit("    total += cell_default(11 as i64).value")
emit("    total += unwrap_or(wrapped(13 as i64), 0 as i64)")
emit("    total += string_len(module_tag) as i64")
emit("    if total <= 0 { return 1 }")
emit("    return total as i32")
emit("}")


def main():
    path = os.path.abspath(OUT)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    header = [
        "// Generated by scripts/gen-large-module.py; edit the script, not this file.",
        "// A deterministic large single module: every statement and pattern family,",
        "// generics, closures, comptime forms, and propagation at corpus scale.",
        "",
    ]
    with open(path, "w", encoding="ascii", newline="\n") as handle:
        handle.write("\n".join(header + lines) + "\n")
    print(f"wrote {path} ({len(header) + len(lines) + 1} lines)")


if __name__ == "__main__":
    main()
