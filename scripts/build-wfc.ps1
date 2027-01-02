# Build every toolchain artifact from source, ending at a wfc whose frontend,
# backend, linker, and runtime are all Wolframite. Runs under PowerShell or
# pwsh on Windows and Linux.
#
# The seed pipeline builds the backend object and the first wfc (which links
# the Zig-built runtime archive from `zig build`); that wfc builds the runtime
# program's objects and the packer (the runtime-exports mode is wfc-only);
# the packer replaces the Zig-built wfr_std archive with the Wolframite-built
# one; the first wfc then rebuilds wfc, which links the Wolframite backend
# and runtime.
$ErrorActionPreference = "Continue"
$windows = [Environment]::OSVersion.Platform -eq "Win32NT"
$exe = if ($windows) { ".exe" } else { "" }
$ext = if ($windows) { "obj" } else { "o" }
$target = if ($windows) { "x86_64-microsoft-windows" } else { "x86_64-unknown-linux" }
$raw = if ($windows) { "windows" } else { "linux" }
$archive = if ($windows) { "zig-out/lib/wfr_std.lib" } else { "zig-out/lib/libwfr_std.a" }
$sysObject = if ($windows) { "zig-out/lib/wfr_std_sys.obj" } else { "zig-out/lib/wfr_std_sys_linux.o" }
$sysSource = if ($windows) { "libs/std/wfr/sys_windows.wfr" } else { "libs/std/wfr/sys_linux.wfr" }
# WOLFRAMITE_ORE drives the ladder with an installed ore (a stage0 archive
# unpacked to a scratch prefix); the default is the seed ore zig builds.
$ore = if ($env:WOLFRAMITE_ORE) { $env:WOLFRAMITE_ORE } else { "zig-out/bin/ore$exe" }
$wfc = "wfr-bin/wfc$exe"

zig build
if ($LASTEXITCODE -ne 0) { Write-Output "FAILED: zig build"; exit 1 }

New-Item -ItemType Directory -Force -Path zig-out/lib, wfr-bin | Out-Null

Write-Output "building the backend object ..."
& $ore build libs/backend/src/wfr/host.wfr --obj --compiler seed -o "zig-out/lib/wfr_backend.$ext"
if ($LASTEXITCODE -ne 0) { Write-Output "FAILED: backend object"; exit 1 }

Write-Output "building the first wfc (Zig runtime) ..."
& $ore build compiler/wfr/main.wfr --emit-bin --compiler seed -o $wfc
if ($LASTEXITCODE -ne 0) { Write-Output "FAILED: first wfc"; exit 1 }

Write-Output "building the runtime objects ..."
& $ore build libs/std/wfr/std.wfr --obj --runtime-exports --compiler wfc --target $target -o "zig-out/lib/wfr_std_core.$ext"
if ($LASTEXITCODE -ne 0) { Write-Output "FAILED: runtime core object"; exit 1 }
& $ore build $sysSource --obj --sys-exports --compiler wfc --target $target -o $sysObject
if ($LASTEXITCODE -ne 0) { Write-Output "FAILED: runtime sys object"; exit 1 }
$pack = "wfr-bin/pack$exe"
& $ore build libs/std/wfr/pack.wfr --compiler wfc --emit-bin -o $pack
if ($LASTEXITCODE -ne 0) { Write-Output "FAILED: runtime packer"; exit 1 }
@"
core zig-out/lib/wfr_std_core.$ext
sys $sysObject
raw $raw
output $archive
"@ | Set-Content -Path pack-request.txt -Encoding ascii
& $pack
if ($LASTEXITCODE -ne 0) { Write-Output "FAILED: runtime archive"; exit 1 }
Remove-Item pack-request.txt -ErrorAction SilentlyContinue

# Rebuild the packer against the final archive so the checked packer binary
# links the Wolframite runtime like every later generation's does.
& $ore build libs/std/wfr/pack.wfr --compiler wfc --emit-bin -o $pack
if ($LASTEXITCODE -ne 0) { Write-Output "FAILED: packer relink"; exit 1 }

Write-Output "rebuilding wfc on the Wolframite runtime ..."
# Build beside the running compiler and move into place: a process cannot
# overwrite its own executable on Windows.
$wfcFinal = "wfr-bin/wfc-final$exe"
& $ore build compiler/wfr/main.wfr --emit-bin --compiler wfc -o $wfcFinal
if ($LASTEXITCODE -ne 0) { Write-Output "FAILED: wfc"; exit 1 }
Move-Item -Force $wfcFinal $wfc
Move-Item -Force "wfr-bin/wfc-final.$ext" "wfr-bin/wfc.$ext"
exit 0
