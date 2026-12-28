# Whole-toolchain fixed point: the seed builds every artifact from source,
# then wfc rebuilds the frontend, backend, runtime, and packer trees; every
# generation must produce byte-identical objects, archive, and binaries.
# Ends by timing the seed pipeline against wfc over the source trees.
$ErrorActionPreference = "Continue"
$ore = ".\zig-out\bin\ore.exe"
$ext = if ([Environment]::OSVersion.Platform -eq "Win32NT") { "obj" } else { "o" }
$target = if ([Environment]::OSVersion.Platform -eq "Win32NT") { "x86_64-microsoft-windows" } else { "x86_64-unknown-linux" }
$raw = if ([Environment]::OSVersion.Platform -eq "Win32NT") { "windows" } else { "linux" }
$suffix = if ([Environment]::OSVersion.Platform -eq "Win32NT") { ".exe" } else { "" }
$archive = if ([Environment]::OSVersion.Platform -eq "Win32NT") { "zig-out\lib\wfr_std.lib" } else { "zig-out\lib\libwfr_std.a" }
$sysObject = if ([Environment]::OSVersion.Platform -eq "Win32NT") { "zig-out\lib\wfr_std_sys.obj" } else { "zig-out\lib\wfr_std_sys_linux.o" }
$sysSource = if ([Environment]::OSVersion.Platform -eq "Win32NT") { "libs/std/wfr/sys_windows.wfr" } else { "libs/std/wfr/sys_linux.wfr" }
$roles = @("backend object", "runtime core", "runtime sys", "runtime archive", "packer object", "packer binary", "wfc object", "wfc binary")
$hashes = @{}
New-Item -ItemType Directory -Force -Path wfr-bin | Out-Null

function HashOf($path) {
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    $line = certutil -hashfile $path SHA256 | Select-String -Pattern "^[0-9a-fA-F]{64}$"
    if ($null -eq $line) { return $null }
    return $line.Matches[0].Value
}

# Record one generation's artifact hashes; the next generation overwrites
# every shared path, so this runs before the next build starts.
function Record($gen, $wfcObj, $wfcBin) {
    $paths = @{
        "backend object"  = "zig-out\lib\wfr_backend.$ext"
        "runtime core"    = "zig-out\lib\wfr_std_core.$ext"
        "runtime sys"     = $sysObject
        "runtime archive" = $archive
        "packer object"   = "wfr-bin\pack.$ext"
        "packer binary"   = "wfr-bin\pack$suffix"
        "wfc object"      = $wfcObj
        "wfc binary"      = $wfcBin
    }
    foreach ($role in $roles) {
        $hash = HashOf $paths[$role]
        if ($null -eq $hash) {
            Write-Output "FAILED: generation $gen is missing $role ($($paths[$role]))"
            exit 1
        }
        $hashes["$gen|$role"] = $hash
    }
}

Write-Output "building generation 1 (seed pipeline) ..."
& "$PSScriptRoot\build-wfc.ps1"
if ($LASTEXITCODE -ne 0) { Write-Output "FAILED: generation 1"; exit 1 }
Record 1 "wfr-bin\wfc.$ext" "wfr-bin\wfc$suffix"

# Generations 2 and 3: the previous generation's wfc rebuilds the whole
# toolchain — backend object, runtime objects, packer, archive, and wfc.
$compilers = @("", "wfr-bin\wfc$suffix", "wfr-bin\wfc2$suffix")
$stems = @("", "wfr-bin\wfc2", "wfr-bin\wfc3")
for ($g = 2; $g -le 3; $g++) {
    $compiler = $compilers[$g - 1]
    $stem = $stems[$g - 1]
    Write-Output "building generation $g with $compiler ..."

    & $ore build libs/backend/src/wfr/host.wfr --obj --compiler $compiler -o "zig-out\lib\wfr_backend.$ext"
    if ($LASTEXITCODE -ne 0) { Write-Output "FAILED: generation $g backend object"; exit 1 }
    & $ore build libs/std/wfr/std.wfr --obj --runtime-exports --compiler $compiler --target $target -o "zig-out\lib\wfr_std_core.$ext"
    if ($LASTEXITCODE -ne 0) { Write-Output "FAILED: generation $g runtime core object"; exit 1 }
    & $ore build $sysSource --obj --sys-exports --compiler $compiler --target $target -o $sysObject
    if ($LASTEXITCODE -ne 0) { Write-Output "FAILED: generation $g runtime sys object"; exit 1 }
    & $ore build libs/std/wfr/pack.wfr --compiler $compiler --emit-bin -o "wfr-bin\pack$suffix"
    if ($LASTEXITCODE -ne 0) { Write-Output "FAILED: generation $g packer"; exit 1 }
    @"
core zig-out/lib/wfr_std_core.$ext
sys $sysObject
raw $raw
output $archive
"@ | Set-Content -Path pack-request.txt -Encoding ascii
    & "wfr-bin\pack$suffix"
    if ($LASTEXITCODE -ne 0) { Write-Output "FAILED: generation $g runtime archive"; exit 1 }
    Remove-Item pack-request.txt -ErrorAction SilentlyContinue
    & $ore build compiler/wfr/main.wfr --emit-bin --compiler $compiler -o "$stem$suffix"
    if ($LASTEXITCODE -ne 0) { Write-Output "FAILED: generation $g wfc"; exit 1 }
    Record $g "$stem.$ext" "$stem$suffix"
}

$passed = 0; $failed = 0
foreach ($role in $roles) {
    $a = $hashes["1|$role"]; $b = $hashes["2|$role"]; $c = $hashes["3|$role"]
    if ($a -eq $b -and $b -eq $c) {
        $passed += 1
        Write-Output "identical: $role (generations 1-3)"
    } else {
        $failed += 1
        Write-Output "DIFFER: $role"
        Write-Output "  generation 1: $a"
        Write-Output "  generation 2: $b"
        Write-Output "  generation 3: $c"
    }
}
Write-Output ""
Write-Output "identical artifacts: $passed"
Write-Output "differences:         $failed"
if ($failed -gt 0) { exit 1 }

# Budgets: wall-clock and peak working set, the seed pipeline against wfc,
# over the source trees. The runtime tree has no seed path (the
# runtime-exports mode is wfc-only), so it reports the wfc build alone.
New-Item -ItemType Directory -Force -Path zig-out\fixed-point | Out-Null
$script:measureSeconds = 0.0
$script:measurePeak = 0.0
$script:measureCode = 0

function Measure-Build($childName, $oreArgs) {
    $outFile = "zig-out\fixed-point\measure.out"
    $errFile = "zig-out\fixed-point\measure.err"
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
        Start-Sleep -Milliseconds 2000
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

Write-Output ""
Write-Output "budgets (wall-clock, peak working set):"
Run-Measured "frontend tree, seed pipeline" "" 0 0 @("build", "compiler/wfr/main.wfr", "--emit-bin", "--compiler", "seed", "-o", "zig-out\fixed-point\seed-wfc$suffix")
Run-Measured "frontend tree, wfc" "wfc" 1800 7500 @("build", "compiler/wfr/main.wfr", "--emit-bin", "--compiler", "wfr-bin\wfc$suffix", "-o", "zig-out\fixed-point\wfc-wfc$suffix")
Run-Measured "runtime tree, wfc" "wfc" 15 100 @("build", "libs/std/wfr/std.wfr", "--obj", "--runtime-exports", "--compiler", "wfr-bin\wfc$suffix", "--target", $target, "-o", "zig-out\fixed-point\wfc-runtime.$ext")
Write-Output "fixed point and budgets green"
exit 0
