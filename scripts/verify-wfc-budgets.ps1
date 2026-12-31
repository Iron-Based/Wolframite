# Budget measurement for the self-hosted toolchain.
#
# Re-measures the recorded performance budgets (docs/selfhost-port-notes.md,
# "Hardening sweep") against their targets: the seed pipeline and wfc over
# the frontend tree, wfc over the runtime tree, and wfc over the example
# corpus. Requires a built toolchain: run scripts/build-wfc.ps1 first.
$ErrorActionPreference = "Continue"
$ore = ".\zig-out\bin\ore.exe"
$ext = if ([Environment]::OSVersion.Platform -eq "Win32NT") { "obj" } else { "o" }
$target = if ([Environment]::OSVersion.Platform -eq "Win32NT") { "x86_64-microsoft-windows" } else { "x86_64-unknown-linux" }
$suffix = if ([Environment]::OSVersion.Platform -eq "Win32NT") { ".exe" } else { "" }
$wfc = "wfr-bin\wfc$suffix"

if (-not (Test-Path $ore)) { Write-Output "FAILED: $ore missing; run 'zig build' first"; exit 1 }
if (-not (Test-Path $wfc)) { Write-Output "FAILED: $wfc missing; run 'pwsh scripts/build-wfc.ps1' first"; exit 1 }
New-Item -ItemType Directory -Force -Path zig-out\budgets | Out-Null

$script:measureSeconds = 0.0
$script:measurePeak = 0.0
$script:measureCode = 0

function Measure-Build($childName, $oreArgs) {
    $outFile = "zig-out\budgets\measure.out"
    $errFile = "zig-out\budgets\measure.err"
    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    $proc = Start-Process -FilePath $ore -ArgumentList $oreArgs -NoNewWindow -PassThru -RedirectStandardOutput $outFile -RedirectStandardError $errFile
    $null = $proc.Handle
    $peak = [long]0
    while (-not $proc.HasExited) {
        $proc.Refresh()
        try { if ($proc.PeakWorkingSet64 -gt $peak) { $peak = $proc.PeakWorkingSet64 } } catch {}
        if ($childName -ne "") {
            foreach ($child in Get-Process -Name $childName -ErrorAction SilentlyContinue) {
                try { if ($child.PeakWorkingSet64 -gt $peak) { $peak = $child.PeakWorkingSet64 } } catch {}
            }
        }
        Start-Sleep -Milliseconds 500
    }
    $clock.Stop()
    $script:measureSeconds = [Math]::Round($clock.Elapsed.TotalSeconds, 2)
    $script:measurePeak = [Math]::Round($peak / 1MB, 1)
    $script:measureCode = $proc.ExitCode
}

function Run-Measured($label, $childName, $maxSeconds, $maxMb, $oreArgs) {
    Measure-Build $childName $oreArgs
    if ($script:measureCode -ne 0) {
        Write-Output "FAILED: $label (exit $($script:measureCode))"
        exit 1
    }
    Write-Output ("  {0}: {1} s, {2} MB peak" -f $label, $script:measureSeconds, $script:measurePeak)
    if ($maxSeconds -gt 0 -and ($script:measureSeconds -gt $maxSeconds -or $script:measurePeak -gt $maxMb)) {
        Write-Output "FAILED: $label exceeded budget ($maxSeconds s, $maxMb MB peak)"
        exit 1
    }
}

Write-Output "budgets (wall-clock, peak working set):"
Run-Measured "frontend tree, seed pipeline" "" 0 0 @("build", "compiler/wfr/main.wfr", "--emit-bin", "--compiler", "seed", "-o", "zig-out\budgets\seed-wfc$suffix")
Run-Measured "frontend tree, wfc" "wfc" 1800 7500 @("build", "compiler/wfr/main.wfr", "--emit-bin", "--compiler", $wfc, "-o", "zig-out\budgets\wfc-wfc$suffix")
Run-Measured "runtime tree, wfc" "wfc" 15 100 @("build", "libs/std/wfr/std.wfr", "--obj", "--runtime-exports", "--compiler", $wfc, "--target", $target, "-o", "zig-out\budgets\wfc-runtime.$ext")

# The example corpus through wfc: every top-level example plus the bootstrap
# entry. Non-entry support modules reject on both pipelines and are skipped;
# examples/wfr_abi_host.wfr is the one documented link divergence
# (docs/selfhost-port-notes.md 4.2) and is tolerated. Only the wfc builds
# count against the budget.
$entries = Get-ChildItem examples -Filter *.wfr | ForEach-Object { "examples/" + $_.Name }
$entries += "examples/bootstrap/main.wfr"
$corpusSeconds = 0.0
$built = 0
$rejected = 0
foreach ($entry in $entries) {
    $stem = [IO.Path]::GetFileNameWithoutExtension($entry) -replace '/', '_'
    & $ore build --compiler seed $entry -o "zig-out\budgets\seed-$stem$suffix" *> $null
    $seedCode = $LASTEXITCODE
    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    & $ore build --compiler $wfc $entry -o "zig-out\budgets\$stem$suffix" *> $null
    $wfcCode = $LASTEXITCODE
    $clock.Stop()
    if ($seedCode -ne 0 -and $wfcCode -ne 0) { continue }
    $corpusSeconds += $clock.Elapsed.TotalSeconds
    $built += 1
    if ($wfcCode -ne 0) {
        if ($entry -eq "examples/wfr_abi_host.wfr" -and $seedCode -eq 0) { continue }
        $rejected += 1
        Write-Output "FAILED: corpus build rejected $entry"
    }
}
$corpusSeconds = [Math]::Round($corpusSeconds, 2)
Write-Output ("  example corpus through wfc ({0} programs): {1} s" -f $built, $corpusSeconds)
if ($rejected -ne 0 -or $corpusSeconds -gt 180) {
    Write-Output "FAILED: corpus budget exceeded (180 s target)"
    exit 1
}
Write-Output "budgets green"
exit 0
