# The retirement gate: the self-hosted toolchain tests itself.
#
# Assumes scripts/build-wfc.ps1 ran (wfr-bin/wfc is the fully-Wolframite
# compiler; zig-out/lib holds the Wolframite-built runtime archive):
#   1. wfc test runs every parity suite (the Wolframite trees' test decls).
#   2. The parity corpus runs through wfc as the harness producer, comparing
#      the H1-H6 snapshots byte for byte. Run cases stay on the seed producer:
#      wfc's snapshot protocol cannot capture child output.
$ErrorActionPreference = "Continue"
$exe = if ([Environment]::OSVersion.Platform -eq "Win32NT") { ".exe" } else { "" }
$wfc = "wfr-bin/wfc$exe"
$parity = "zig-out/bin/wolframite-parity$exe"

$failed = 0
$count = 0
$target = if ([Environment]::OSVersion.Platform -eq "Win32NT") { "x86_64-microsoft-windows" } else { "x86_64-unknown-linux" }
foreach ($dir in @("compiler/wfr", "libs/backend/src/wfr")) {
    foreach ($suite in Get-ChildItem $dir -Filter *_parity.wfr) {
        $count += 1
        Set-Content -Path wfc-request.txt -Value "command test`nsource $dir/$($suite.Name)`ntarget $target`nfailures-only`n" -NoNewline -Encoding ascii
        & $wfc
        $code = $LASTEXITCODE
        Remove-Item wfc-request.txt -ErrorAction SilentlyContinue
        if ($code -ne 0) {
            $failed += 1
            Write-Output "SELFHOST-FAIL: $dir/$($suite.Name)"
        }
    }
}
Write-Output "self-hosted suites: $count run, $failed failed"
if ($failed -ne 0) { exit 1 }

& $parity --compiler-file $wfc --no-run
if ($LASTEXITCODE -ne 0) { Write-Output "FAILED: parity corpus through wfc"; exit 1 }
exit 0
