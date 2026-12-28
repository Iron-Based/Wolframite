# S8.1 gate: corpus binaries link against the Wolframite-built runtime and run
# identically to the same binaries linked against the Zig-built runtime, and
# the runtime behavior suite agrees between both runtimes.
#
# Builds the runtime objects + archive with wfc (stage-4 swap), then for each
# example links the same program object twice — once against each runtime —
# and compares run status/stdout/stderr. Outputs stay byte-identical; the
# linked binaries themselves differ because the runtime implementations do.
$ErrorActionPreference = "Continue"
$ore = ".\zig-out\bin\ore.exe"
$ext = "obj"
$target = "x86_64-microsoft-windows"

New-Item -ItemType Directory -Force -Path zig-out\lib, wfr-bin, zig-out\rt-parity | Out-Null

Write-Output "building the Wolframite runtime objects ..."
& $ore build libs/std/wfr/std.wfr --obj --runtime-exports --compiler wfc -o "zig-out\lib\wfr_std_core.$ext"
if ($LASTEXITCODE -ne 0) { Write-Output "FAILED: core object"; exit 1 }
& $ore build libs/std/wfr/sys_windows.wfr --obj --sys-exports --compiler wfc -o "zig-out\lib\wfr_std_sys.$ext"
if ($LASTEXITCODE -ne 0) { Write-Output "FAILED: sys object"; exit 1 }

Write-Output "building the packer and packaging the archive ..."
& $ore build libs/std/wfr/pack.wfr --compiler wfc --emit-bin -o wfr-bin\pack.exe
if ($LASTEXITCODE -ne 0) { Write-Output "FAILED: packer"; exit 1 }
@"
core zig-out/lib/wfr_std_core.obj
sys zig-out/lib/wfr_std_sys.obj
raw windows
output zig-out/lib/wfr_std_ported.lib
"@ | Set-Content -Path pack-request.txt -Encoding ascii
& wfr-bin\pack.exe
if ($LASTEXITCODE -ne 0) { Write-Output "FAILED: archive"; exit 1 }
Remove-Item pack-request.txt -ErrorAction SilentlyContinue

Write-Output "building the behavior suite ..."
& $ore build libs/std/wfr/behavior_exit3.wfr -o wfr-bin\behavior-exit3.exe *> $null
if ($LASTEXITCODE -ne 0) { Write-Output "FAILED: exit3 helper"; exit 1 }
& $ore build libs/std/wfr/behavior.wfr -o "zig-out\rt-parity\behavior.zig-rt.exe" *> $null
if ($LASTEXITCODE -ne 0) { Write-Output "FAILED: behavior suite (default runtime)"; exit 1 }
@"
command build
source libs/std/wfr/behavior.wfr
output zig-out/rt-parity/behavior.wfr-rt.exe
target $target
runtime zig-out/lib/wfr_std_ported.lib
"@ | Set-Content -Path wfc-request.txt -Encoding ascii
& wfr-bin\wfc.exe *> $null
$suiteCode = $LASTEXITCODE
Remove-Item wfc-request.txt -ErrorAction SilentlyContinue
if ($suiteCode -ne 0) { Write-Output "FAILED: behavior suite (ported runtime)"; exit 1 }
$suiteZigOut = "zig-out\rt-parity\behavior.zig.out"
$suiteZigErr = "zig-out\rt-parity\behavior.zig.err"
$suiteWfrOut = "zig-out\rt-parity\behavior.wfr.out"
$suiteWfrErr = "zig-out\rt-parity\behavior.wfr.err"
$bp1 = Start-Process -FilePath "zig-out\rt-parity\behavior.zig-rt.exe" -Wait -PassThru -RedirectStandardOutput $suiteZigOut -RedirectStandardError $suiteZigErr
$bp2 = Start-Process -FilePath "zig-out\rt-parity\behavior.wfr-rt.exe" -Wait -PassThru -RedirectStandardOutput $suiteWfrOut -RedirectStandardError $suiteWfrErr
$suiteOk = $true
if ($bp1.ExitCode -ne $bp2.ExitCode) { $suiteOk = $false; Write-Output "SUITE-STATUS-DIFF (zig=$($bp1.ExitCode) wfr=$($bp2.ExitCode))" }
foreach ($pair in @(@($suiteZigOut, $suiteWfrOut), @($suiteZigErr, $suiteWfrErr))) {
    $a = [System.IO.File]::ReadAllBytes((Resolve-Path $pair[0]))
    $b = [System.IO.File]::ReadAllBytes((Resolve-Path $pair[1]))
    if (-not [System.Linq.Enumerable]::SequenceEqual($a, $b)) { $suiteOk = $false; Write-Output "SUITE-OUTPUT-DIFF: $($pair[0])" }
}
if (-not $suiteOk) { exit 1 }
Write-Output "behavior suite identical across both runtimes"

$entries = Get-ChildItem examples -Filter *.wfr | ForEach-Object { "examples/" + $_.Name }
$entries += "examples/bootstrap/main.wfr"

$passed = 0; $failed = 0; $skipped = 0
foreach ($entry in $entries) {
    $stem = [IO.Path]::GetFileNameWithoutExtension($entry) -replace '/', '_'
    $zigRt = "zig-out\rt-parity\$stem.zig-rt.exe"
    $wfrRt = "zig-out\rt-parity\$stem.wfr-rt.exe"

    & $ore build $entry --compiler wfc -o $zigRt *> $null
    if ($LASTEXITCODE -ne 0) { $skipped += 1; continue }

    @"
command build
source $entry
output $($wfrRt -replace '\\', '/')
target $target
runtime zig-out/lib/wfr_std_ported.lib
"@ | Set-Content -Path wfc-request.txt -Encoding ascii
    & wfr-bin\wfc.exe *> $null
    $linkCode = $LASTEXITCODE
    Remove-Item wfc-request.txt -ErrorAction SilentlyContinue
    if ($linkCode -ne 0) { $failed += 1; Write-Output "LINK-FAIL: $entry"; continue }

    # Compare raw stdout and stderr files: PowerShell's 2>&1 wraps stderr
    # lines in ErrorRecords whose text embeds the binary path, which would
    # differ between the two runs even when the bytes match.
    $zigStdout = "zig-out\rt-parity\$stem.zig.out"
    $zigStderr = "zig-out\rt-parity\$stem.zig.err"
    $wfrStdout = "zig-out\rt-parity\$stem.wfr.out"
    $wfrStderr = "zig-out\rt-parity\$stem.wfr.err"
    $p1 = Start-Process -FilePath $zigRt -Wait -PassThru -RedirectStandardOutput $zigStdout -RedirectStandardError $zigStderr
    $p2 = Start-Process -FilePath $wfrRt -Wait -PassThru -RedirectStandardOutput $wfrStdout -RedirectStandardError $wfrStderr

    if ($p1.ExitCode -ne $p2.ExitCode) { $failed += 1; Write-Output "STATUS-DIFF: $entry (zig=$($p1.ExitCode) wfr=$($p2.ExitCode))"; continue }
    foreach ($pair in @(@($zigStdout, $wfrStdout), @($zigStderr, $wfrStderr))) {
        $a = [System.IO.File]::ReadAllBytes((Resolve-Path $pair[0]))
        $b = [System.IO.File]::ReadAllBytes((Resolve-Path $pair[1]))
        if (-not [System.Linq.Enumerable]::SequenceEqual($a, $b)) { $failed += 1; Write-Output "OUTPUT-DIFF: $entry"; continue }
    }
    $passed += 1
}
Write-Output ""
Write-Output "identical behavior: $passed"
Write-Output "unlinked (non-entry): $skipped"
Write-Output "mismatches:          $failed"
