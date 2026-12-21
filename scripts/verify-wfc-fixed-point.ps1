# Frontend fixed point: the seed-built wfc compiles the wfc tree, the result
# compiles it again, and every generation must produce byte-identical objects
# and binaries.
$ErrorActionPreference = "Continue"
$ore = ".\zig-out\bin\ore.exe"
New-Item -ItemType Directory -Force -Path wfr-bin | Out-Null

$gens = @("wfr-bin\wfc.exe", "wfr-bin\wfc2.exe", "wfr-bin\wfc3.exe")

Write-Output "building generation 1 (seed pipeline) ..."
& $ore build compiler/wfr/main.wfr --emit-bin -o $gens[0]
if ($LASTEXITCODE -ne 0) { Write-Output "FAILED: generation 1"; exit 1 }

for ($i = 1; $i -lt $gens.Count; $i++) {
    Write-Output "building $($gens[$i]) with $($gens[$i - 1]) ..."
    & $ore build --compiler $gens[$i - 1] compiler/wfr/main.wfr --emit-bin -o $gens[$i]
    if ($LASTEXITCODE -ne 0) { Write-Output "FAILED: generation $i"; exit 1 }
}

function HashOf($path) {
    $line = certutil -hashfile $path SHA256 | Select-String -Pattern "^[0-9a-f]{64}$"
    return $line.Matches[0].Value
}

$passed = 0; $failed = 0
for ($i = 1; $i -lt $gens.Count; $i++) {
    foreach ($ext in @("obj", "exe")) {
        $prev = $gens[$i - 1] -replace '\.exe$', ".$ext"
        $curr = $gens[$i] -replace '\.exe$', ".$ext"
        $a = HashOf $prev
        $b = HashOf $curr
        if ($a -eq $b) { $passed += 1; Write-Output "identical: $prev == $curr" }
        else { $failed += 1; Write-Output "DIFFER: $prev vs $curr" }
    }
}
Write-Output ""
Write-Output "identical artifacts: $passed"
Write-Output "differences:         $failed"
if ($failed -gt 0) { exit 1 }
