# Stage-1 gate: ore build --compiler wfc must produce binaries byte-identical
# to the seed pipeline's, with identical run outputs.
$ErrorActionPreference = "Continue"
& "$PSScriptRoot\build-wfc.ps1"
if ($LASTEXITCODE -ne 0) { exit 1 }
$ore = ".\zig-out\bin\ore.exe"
New-Item -ItemType Directory -Force -Path zig-out\parity-seed, zig-out\parity-wfc | Out-Null
Remove-Item zig-out\parity-seed\*, zig-out\parity-wfc\* -ErrorAction SilentlyContinue

$entries = Get-ChildItem examples -Filter *.wfr | ForEach-Object { "examples/" + $_.Name }
$entries += "examples/bootstrap/main.wfr"

$passed = 0; $failed = 0; $bothFailed = 0
foreach ($entry in $entries) {
    $stem = [IO.Path]::GetFileNameWithoutExtension($entry) -replace '/', '_'
    $seedExe = "zig-out\parity-seed\$stem.exe"
    $wfcExe  = "zig-out\parity-wfc\$stem.exe"

    & $ore build $entry -o $seedExe *> $null
    $seedCode = $LASTEXITCODE
    & $ore build --compiler wfc $entry -o $wfcExe *> $null
    $wfcCode = $LASTEXITCODE

    if ($seedCode -ne 0 -and $wfcCode -ne 0) { $bothFailed += 1; Write-Output "both-fail: $entry"; continue }
    if ($seedCode -ne 0 -or $wfcCode -ne 0) { $failed += 1; Write-Output "MISMATCHED-OUTCOME: $entry (seed=$seedCode wfc=$wfcCode)"; continue }

    $seedBytes = [IO.File]::ReadAllBytes((Resolve-Path $seedExe))
    $wfcBytes = [IO.File]::ReadAllBytes((Resolve-Path $wfcExe))
    if ($seedBytes.Length -ne $wfcBytes.Length) { $failed += 1; Write-Output "SIZE-DIFF: $entry ($($seedBytes.Length) vs $($wfcBytes.Length))"; continue }
    $same = $true
    for ($i = 0; $i -lt $seedBytes.Length; $i++) { if ($seedBytes[$i] -ne $wfcBytes[$i]) { $same = $false; Write-Output "BYTE-DIFF at ${i}: $entry"; break } }
    if ($same) { $passed += 1 } else { $failed += 1 }
}
Write-Output ""
Write-Output "identical binaries: $passed"
Write-Output "both rejected:      $bothFailed"
Write-Output "mismatches:         $failed"
