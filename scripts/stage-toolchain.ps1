# Stage the complete toolchain layout ore resolves: bin/{ore,wfc} next to
# lib/{runtime archive, host archive, runtime sys object, backend object},
# then pack it into a release archive (.tar.gz on Linux, .zip on Windows).
param(
    [Parameter(Mandatory = $true)][string] $OutDir,
    [Parameter(Mandatory = $true)][string] $Archive
)
$ErrorActionPreference = "Stop"
$windows = [Environment]::OSVersion.Platform -eq "Win32NT"
$exe = if ($windows) { ".exe" } else { "" }

$bin = Join-Path $OutDir "bin"
$lib = Join-Path $OutDir "lib"
Remove-Item $OutDir -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force -Path $bin, $lib | Out-Null

Copy-Item "zig-out/bin/ore$exe" $bin
Copy-Item "wfr-bin/wfc$exe" $bin
# Per-platform archive names, matching the build's own spellings; a missing
# artifact fails the staging.
$libs = if ($windows) {
    @("wfr_std.lib", "wfr_abi_host.lib", "wfr_std_sys.obj", "wfr_backend.obj")
} else {
    @("libwfr_std.a", "libwfr_abi_host.a", "wfr_std_sys_linux.o", "wfr_backend.o")
}
foreach ($name in $libs) { Copy-Item (Join-Path "zig-out/lib" $name) $lib }
if (-not $windows) { chmod +x (Join-Path $bin "ore"), (Join-Path $bin "wfc") }

if (Test-Path $Archive) { Remove-Item $Archive -Force }
if ($windows) {
    Compress-Archive -Path (Join-Path $OutDir "*") -DestinationPath $Archive
} else {
    tar -czf $Archive -C $OutDir .
    if ($LASTEXITCODE -ne 0) { Write-Output "FAILED: tar"; exit 1 }
}

Write-Output "staged ${Archive}:"
Get-ChildItem $OutDir -Recurse -File | ForEach-Object {
    Write-Output ("  " + $_.FullName.Substring((Resolve-Path $OutDir).Path.Length + 1))
}
