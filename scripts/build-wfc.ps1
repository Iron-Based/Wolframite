# Build the Wolframite backend object, the Wolframite runtime archive, and
# then wfc from source with the seed.
#
# wfc is frontend + backend: the backend program (libs/backend/src/wfr)
# compiles to a relocatable object that joins the wfc link where the
# wfr_abi_host archive used to (docs/selfhost-port-notes.md §4.1.2). The
# runtime program (libs/std/wfr) compiles the same way and its members are
# packaged into the wfr_std archive that every link consumes, so rebuilt wfc
# binaries run on the Wolframite runtime. The seed builds every artifact from
# source.
$ErrorActionPreference = "Continue"
$ext = if ([Environment]::OSVersion.Platform -eq "Win32NT") { "obj" } else { "o" }
$target = if ([Environment]::OSVersion.Platform -eq "Win32NT") { "x86_64-microsoft-windows" } else { "x86_64-unknown-linux" }
$raw = if ([Environment]::OSVersion.Platform -eq "Win32NT") { "windows" } else { "linux" }
$archive = if ([Environment]::OSVersion.Platform -eq "Win32NT") { "zig-out\lib\wfr_std.lib" } else { "zig-out\lib\libwfr_std.a" }
$sysObject = if ([Environment]::OSVersion.Platform -eq "Win32NT") { "zig-out\lib\wfr_std_sys.obj" } else { "zig-out\lib\wfr_std_sys_linux.o" }
$sysSource = if ([Environment]::OSVersion.Platform -eq "Win32NT") { "libs/std/wfr/sys_windows.wfr" } else { "libs/std/wfr/sys_linux.wfr" }

zig build
if ($LASTEXITCODE -ne 0) { Write-Output "FAILED: zig build"; exit 1 }

$ore = ".\zig-out\bin\ore.exe"
New-Item -ItemType Directory -Force -Path zig-out\lib, wfr-bin | Out-Null

Write-Output "building the backend object ..."
& $ore build libs/backend/src/wfr/host.wfr --obj --compiler seed -o "zig-out\lib\wfr_backend.$ext"
if ($LASTEXITCODE -ne 0) { Write-Output "FAILED: backend object"; exit 1 }

Write-Output "building the runtime objects ..."
& $ore build libs/std/wfr/std.wfr --obj --runtime-exports --compiler wfc --target $target -o "zig-out\lib\wfr_std_core.$ext"
if ($LASTEXITCODE -ne 0) { Write-Output "FAILED: runtime core object"; exit 1 }
& $ore build $sysSource --obj --sys-exports --compiler wfc --target $target -o $sysObject
if ($LASTEXITCODE -ne 0) { Write-Output "FAILED: runtime sys object"; exit 1 }
& $ore build libs/std/wfr/pack.wfr --compiler wfc --emit-bin -o wfr-bin\pack.exe
if ($LASTEXITCODE -ne 0) { Write-Output "FAILED: runtime packer"; exit 1 }
@"
core zig-out/lib/wfr_std_core.$ext
sys $sysObject
raw $raw
output $archive
"@ | Set-Content -Path pack-request.txt -Encoding ascii
& wfr-bin\pack.exe
if ($LASTEXITCODE -ne 0) { Write-Output "FAILED: runtime archive"; exit 1 }
Remove-Item pack-request.txt -ErrorAction SilentlyContinue

Write-Output "building wfc ..."
& $ore build compiler/wfr/main.wfr --emit-bin --compiler seed -o wfr-bin\wfc.exe
if ($LASTEXITCODE -ne 0) { Write-Output "FAILED: wfc"; exit 1 }
