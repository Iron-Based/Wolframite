# Corpus parity: the seed pipeline (`--compiler seed`) against wfc (`--compiler
# wfc`) over every example. Accept/reject outcomes and H7 run outputs must
# match; linked binary bytes are compared and reported.
$ErrorActionPreference = "Continue"
& "$PSScriptRoot\build-wfc.ps1"
if ($LASTEXITCODE -ne 0) { exit 1 }
$ore = ".\zig-out\bin\ore.exe"
New-Item -ItemType Directory -Force -Path zig-out\parity-seed, zig-out\parity-wfc | Out-Null
Remove-Item zig-out\parity-seed\*, zig-out\parity-wfc\* -ErrorAction SilentlyContinue
$emptyIn = (Join-Path (Resolve-Path "zig-out").Path "parity-empty.in")
[IO.File]::WriteAllBytes($emptyIn, @())

$entries = Get-ChildItem examples -Filter *.wfr | ForEach-Object { "examples/" + $_.Name }
$entries += "examples/bootstrap/main.wfr"

function Run-Binary($path, $stdinPath, $outPath, $errPath) {
    $proc = Start-Process -FilePath (Resolve-Path $path) -RedirectStandardInput $stdinPath -RedirectStandardOutput $outPath -RedirectStandardError $errPath -NoNewWindow -PassThru
    $null = $proc.Handle
    $proc.WaitForExit()
    return $proc.ExitCode
}

$passed = 0; $runOk = 0; $failed = 0; $bothFailed = 0; $documented = 0
foreach ($entry in $entries) {
    $stem = [IO.Path]::GetFileNameWithoutExtension($entry) -replace '/', '_'
    $seedExe = "zig-out\parity-seed\$stem.exe"
    $wfcExe  = "zig-out\parity-wfc\$stem.exe"

    & $ore build --compiler seed $entry -o $seedExe *> $null
    $seedCode = $LASTEXITCODE
    & $ore build --compiler wfc $entry -o $wfcExe *> $null
    $wfcCode = $LASTEXITCODE

    if ($seedCode -ne 0 -and $wfcCode -ne 0) { $bothFailed += 1; continue }
    # The wfr_abi_host archive limitation is recorded in §4.2.
    if ($entry -eq "examples/wfr_abi_host.wfr" -and $seedCode -eq 0 -and $wfcCode -ne 0) {
        $documented += 1
        Write-Output "documented-divergence: $entry (seed linked, wfc rejected)"
        continue
    }
    if ($seedCode -ne 0 -or $wfcCode -ne 0) { $failed += 1; Write-Output "OUTCOME-DIFF: $entry (seed=$seedCode wfc=$wfcCode)"; continue }

    $seedBytes = [IO.File]::ReadAllBytes((Resolve-Path $seedExe))
    $wfcBytes = [IO.File]::ReadAllBytes((Resolve-Path $wfcExe))
    $same = ($seedBytes.Length -eq $wfcBytes.Length)
    if ($same) {
        for ($i = 0; $i -lt $seedBytes.Length; $i++) { if ($seedBytes[$i] -ne $wfcBytes[$i]) { $same = $false; break } }
    }
    if ($same) { $passed += 1 }

    $stdinPath = if ($entry -eq "examples/bootstrap/main.wfr") { "examples/bootstrap/golden.in" } else { $emptyIn }
    $seedOut = "zig-out\parity-seed\$stem.out"
    $wfcOut = "zig-out\parity-wfc\$stem.out"
    $seedRun = Run-Binary $seedExe $stdinPath $seedOut "zig-out\parity-seed\$stem.err"
    $wfcRun = Run-Binary $wfcExe $stdinPath $wfcOut "zig-out\parity-wfc\$stem.err"
    $a = [IO.File]::ReadAllBytes((Resolve-Path $seedOut))
    $b = [IO.File]::ReadAllBytes((Resolve-Path $wfcOut))
    $ea = [IO.File]::ReadAllBytes((Resolve-Path "zig-out\parity-seed\$stem.err"))
    $eb = [IO.File]::ReadAllBytes((Resolve-Path "zig-out\parity-wfc\$stem.err"))
    $sameRun = ($seedRun -eq $wfcRun) -and [System.Linq.Enumerable]::SequenceEqual($a, $b) -and [System.Linq.Enumerable]::SequenceEqual($ea, $eb)
    if ($sameRun) { $runOk += 1 } else { $failed += 1; Write-Output "RUN-DIFF: $entry (seed=$seedRun wfc=$wfcRun)" }
}
Write-Output ""
Write-Output "identical binaries: $passed"
Write-Output "run parity:         $runOk"
Write-Output "both rejected:      $bothFailed"
Write-Output "documented:         $documented"
Write-Output "mismatches:         $failed"
if ($failed -ne 0) { exit 1 }
