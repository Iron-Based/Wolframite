# Unsafe-block audit for the Wolframite toolchain trees.
#
# Every `unsafe {` block in compiler/wfr, libs/backend/src/wfr, and
# libs/std/wfr must appear in tests/parity/unsafe-inventory.txt. A drift
# means new unsafe code landed: re-audit it against the sanctioned idioms
# recorded in docs/selfhost-port-notes.md (hardening sweep section), then
# refresh the inventory with -Regenerate once every new block is justified.
param([switch]$Regenerate)
$ErrorActionPreference = "Stop"
$roots = @("compiler/wfr", "libs/backend/src/wfr", "libs/std/wfr")
$inventoryPath = "tests/parity/unsafe-inventory.txt"

$found = @{}
foreach ($root in $roots) {
    foreach ($file in Get-ChildItem $root -Recurse -Filter *.wfr) {
        $text = [IO.File]::ReadAllText($file.FullName)
        $count = [regex]::Matches($text, "unsafe \{").Count
        if ($count -gt 0) {
            $path = ($file.FullName -replace [regex]::Escape((Get-Location).Path + [IO.Path]::DirectorySeparatorChar), "") -replace [regex]::Escape([IO.Path]::DirectorySeparatorChar), "/"
            $found[$path] = $count
        }
    }
}

if ($Regenerate) {
    $lines = @(
        "# One 'unsafe {' occurrence count per toolchain source file.",
        "# Refresh with: pwsh scripts/audit-unsafe.ps1 -Regenerate",
        "# New blocks must first be audited against the sanctioned idioms in",
        "# docs/selfhost-port-notes.md (hardening sweep section)."
    )
    foreach ($key in ($found.Keys | Sort-Object)) {
        $lines += ("{0}`t{1}" -f $key, $found[$key])
    }
    Set-Content -Path $inventoryPath -Value $lines -Encoding ascii
    Write-Output "inventory regenerated: $($found.Count) files, $(($found.Values | Measure-Object -Sum).Sum) unsafe blocks"
    exit 0
}

$recorded = @{}
foreach ($line in Get-Content $inventoryPath) {
    if ($line -eq "" -or $line.StartsWith("#")) { continue }
    $parts = $line -split "`t"
    $recorded[$parts[0]] = [int]$parts[1]
}

$drift = 0
foreach ($key in ($found.Keys | Sort-Object)) {
    if (-not $recorded.ContainsKey($key)) {
        Write-Output "DRIFT: new file with unsafe blocks: $key ($($found[$key]))"
        $drift += 1
    } elseif ($recorded[$key] -ne $found[$key]) {
        Write-Output "DRIFT: $key recorded $($recorded[$key]) but found $($found[$key])"
        $drift += 1
    }
}
foreach ($key in ($recorded.Keys | Sort-Object)) {
    if (-not $found.ContainsKey($key)) {
        Write-Output "DRIFT: inventory lists a file without unsafe blocks: $key"
        $drift += 1
    }
}

$total = ($found.Values | Measure-Object -Sum).Sum
if ($drift -ne 0) {
    Write-Output "unsafe audit: $drift drift(s) across $($found.Count) files ($total blocks)"
    exit 1
}
Write-Output "unsafe audit: $($found.Count) files, $total unsafe blocks, all recorded"
exit 0
