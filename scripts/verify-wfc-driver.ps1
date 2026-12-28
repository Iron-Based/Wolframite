# S8.2 gate: wfc's driver commands match ore's behavior over the corpus.
#
# For every runnable example: ore builds a binary and wfc builds one; the two
# binaries must be byte-identical, `wfc run` must produce the same stdout and
# exit status as running the ore-built binary, `wfc test` must match
# `ore test` (status and stdout) on the multi-module test examples, and
# `wfc disasm` must match `ore disasm` byte for byte on the built object.
$ErrorActionPreference = "Continue"
& "$PSScriptRoot\build-wfc.ps1"
if ($LASTEXITCODE -ne 0) { exit 1 }
$ore = ".\zig-out\bin\ore.exe"
$wfc = ".\wfr-bin\wfc.exe"
New-Item -ItemType Directory -Force -Path zig-out\drv-parity | Out-Null
Remove-Item zig-out\drv-parity\* -ErrorAction SilentlyContinue

$entries = Get-ChildItem examples -Filter *.wfr | ForEach-Object { "examples/" + $_.Name }

$built = 0; $bothFailed = 0; $runOk = 0; $testOk = 0; $disasmOk = 0; $failed = 0
foreach ($entry in $entries) {
    $stem = [IO.Path]::GetFileNameWithoutExtension($entry)
    $oreExe = "zig-out\drv-parity\$stem.ore.exe"
    $wfcExe = "zig-out\drv-parity\$stem.wfc.exe"

    # build: ore's pipeline vs wfc's request protocol; byte-identical output.
    & $ore build $entry -o $oreExe *> $null
    $oreCode = $LASTEXITCODE
    @"
command build
source $entry
output $($wfcExe -replace '\\', '/')
target x86_64-microsoft-windows
"@ | Set-Content -Path wfc-request.txt -Encoding ascii
    & $wfc *> $null
    $wfcCode = $LASTEXITCODE
    Remove-Item wfc-request.txt -ErrorAction SilentlyContinue

    if ($oreCode -ne 0 -and $wfcCode -ne 0) { $bothFailed += 1; continue }
    if ($oreCode -ne $wfcCode) { $failed += 1; Write-Output "BUILD-MISMATCH: $entry ($oreCode vs $wfcCode)"; continue }
    if ($oreCode -ne 0) { $bothFailed += 1; continue }
    $built += 1

    $oreBytes = [IO.File]::ReadAllBytes((Resolve-Path $oreExe))
    $wfcBytes = [IO.File]::ReadAllBytes((Resolve-Path $wfcExe))
    $same = ($oreBytes.Length -eq $wfcBytes.Length)
    if ($same) {
        for ($i = 0; $i -lt $oreBytes.Length; $i++) { if ($oreBytes[$i] -ne $wfcBytes[$i]) { $same = $false; break } }
    }
    if (-not $same) { $failed += 1; Write-Output "BYTE-DIFF: $entry"; continue }

    # run: `ore run` vs `wfc run` over the same built binary — both exit with
    # the child's status and forward its streams.
    $oreOut = "zig-out\drv-parity\$stem.ore.out"
    $wfcOut = "zig-out\drv-parity\$stem.wfc.out"
    & $ore run $entry -o $oreExe > $oreOut 2> "zig-out\drv-parity\$stem.ore.err"
    $oreRun = $LASTEXITCODE
    @"
command run
output $($wfcExe -replace '\\', '/')
"@ | Set-Content -Path wfc-request.txt -Encoding ascii
    & $wfc > $wfcOut 2> "zig-out\drv-parity\$stem.wfc.err"
    $wfcRun = $LASTEXITCODE
    Remove-Item wfc-request.txt -ErrorAction SilentlyContinue

    $sameRun = ($oreRun -eq $wfcRun)
    if ($sameRun) {
        $a = [IO.File]::ReadAllBytes((Resolve-Path $oreOut))
        $b = [IO.File]::ReadAllBytes((Resolve-Path $wfcOut))
        $sameRun = [System.Linq.Enumerable]::SequenceEqual($a, $b)
    }
    if ($sameRun) { $runOk += 1 } else { $failed += 1; Write-Output "RUN-MISMATCH: $entry ($oreRun vs $wfcRun)"; continue }

    # disasm: ore's dump vs wfc's dump over the ore-built object, byte for byte.
    $oreObj = "zig-out\drv-parity\$stem.ore.obj"
    & $ore build $entry --obj -o $oreObj *> $null
    & $ore disasm $oreObj > "zig-out\drv-parity\$stem.ore.dis" 2> $null
    $oreDis = $LASTEXITCODE
    @"
command disasm
source $($oreObj -replace '\\', '/')
"@ | Set-Content -Path wfc-request.txt -Encoding ascii
    & $wfc > "zig-out\drv-parity\$stem.wfc.dis" 2> $null
    $wfcDis = $LASTEXITCODE
    Remove-Item wfc-request.txt -ErrorAction SilentlyContinue
    $sameDis = ($oreDis -eq $wfcDis)
    if ($sameDis) {
        $a = [IO.File]::ReadAllBytes((Resolve-Path "zig-out\drv-parity\$stem.ore.dis"))
        $b = [IO.File]::ReadAllBytes((Resolve-Path "zig-out\drv-parity\$stem.wfc.dis"))
        $sameDis = [System.Linq.Enumerable]::SequenceEqual($a, $b)
    }
    if ($sameDis) { $disasmOk += 1 } else { $failed += 1; Write-Output "DISASM-MISMATCH: $entry"; continue }
}

# test: the multi-module test example through both drivers, both building to
# the same explicit output path so the "test: running" lines match byte for
# byte.
$testExe = "zig-out/drv-parity/test.exe"
$oreTestOut = "zig-out\drv-parity\test.ore.out"
$wfcTestOut = "zig-out\drv-parity\test.wfc.out"
& $ore test examples/imports.wfr -o $testExe > $oreTestOut 2> "zig-out\drv-parity\test.ore.err"
$oreTest = $LASTEXITCODE
@"
command test
source examples/imports.wfr
output $testExe
target x86_64-microsoft-windows
"@ | Set-Content -Path wfc-request.txt -Encoding ascii
& $wfc > $wfcTestOut 2> "zig-out\drv-parity\test.wfc.err"
$wfcTest = $LASTEXITCODE
Remove-Item wfc-request.txt -ErrorAction SilentlyContinue
$sameTest = ($oreTest -eq $wfcTest)
if ($sameTest) {
    $a = [IO.File]::ReadAllBytes((Resolve-Path $oreTestOut))
    $b = [IO.File]::ReadAllBytes((Resolve-Path $wfcTestOut))
    $sameTest = [System.Linq.Enumerable]::SequenceEqual($a, $b)
}
if ($sameTest) { $testOk += 1 } else { $failed += 1; Write-Output "TEST-MISMATCH ($oreTest vs $wfcTest)" }

Write-Output ""
Write-Output "identical builds:    $built"
Write-Output "both rejected:       $bothFailed"
Write-Output "run parity:          $runOk"
Write-Output "disasm parity:       $disasmOk"
Write-Output "test parity:         $testOk"
Write-Output "mismatches:          $failed"
if ($failed -ne 0) { exit 1 }
