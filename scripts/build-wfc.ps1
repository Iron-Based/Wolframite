# Build the Wolframite backend object and then wfc from source with the seed.
#
# wfc is now frontend + backend: the backend program (libs/backend/src/wfr)
# compiles to a relocatable object that joins the wfc link where the
# wfr_abi_host archive used to (docs/selfhost-port-notes.md §4.1.2). The seed
# builds both artifacts from source.
$ErrorActionPreference = "Continue"
$ext = if ([Environment]::OSVersion.Platform -eq "Win32NT") { "obj" } else { "o" }

zig build
if ($LASTEXITCODE -ne 0) { Write-Output "FAILED: zig build"; exit 1 }

$ore = ".\zig-out\bin\ore.exe"
New-Item -ItemType Directory -Force -Path zig-out\lib, wfr-bin | Out-Null

Write-Output "building the backend object ..."
& $ore build libs/backend/src/wfr/host.wfr --obj -o "zig-out\lib\wfr_backend.$ext"
if ($LASTEXITCODE -ne 0) { Write-Output "FAILED: backend object"; exit 1 }

Write-Output "building wfc ..."
& $ore build compiler/wfr/main.wfr --emit-bin -o wfr-bin\wfc.exe
if ($LASTEXITCODE -ne 0) { Write-Output "FAILED: wfc"; exit 1 }
