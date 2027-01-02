# Verify a staged toolchain archive: installed at a scratch prefix it must
# build and run a program on its own (ore resolves the runtime from
# <exedir>/../lib), and the build-wfc ladder must run end-to-end through the
# installed ore. Expects to run from the repository root.
param(
    [Parameter(Mandatory = $true)][string] $Archive
)
$ErrorActionPreference = "Continue"
$windows = [Environment]::OSVersion.Platform -eq "Win32NT"
$exe = if ($windows) { ".exe" } else { "" }
$repoRoot = (Get-Location).Path

$prefix = Join-Path ([IO.Path]::GetTempPath()) "wolframite-stage0-verify"
Remove-Item $prefix -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force -Path $prefix | Out-Null
if ($windows) {
    Expand-Archive $Archive $prefix
} else {
    tar -xzf $Archive -C $prefix
    if ($LASTEXITCODE -ne 0) { Write-Output "FAILED: archive extraction"; exit 1 }
}

$ore = Join-Path $prefix "bin/ore$exe"
$wfc = Join-Path $prefix "bin/wfc$exe"
foreach ($tool in @($ore, $wfc)) {
    if (-not (Test-Path $tool)) { Write-Output "FAILED: $tool missing from the archive"; exit 1 }
}

# 1. A scratch project builds and runs against the prefix alone: the seed
#    path resolves the runtime from <exedir>/../lib.
$scratch = Join-Path ([IO.Path]::GetTempPath()) "wolframite-stage0-scratch"
Remove-Item $scratch -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force -Path $scratch | Out-Null
Copy-Item (Join-Path $repoRoot "examples/hello.wfr") $scratch
Push-Location $scratch
& $ore build hello.wfr --emit-bin --compiler seed
if ($LASTEXITCODE -ne 0) { Write-Output "FAILED: scratch build against the prefix"; Pop-Location; exit 1 }
$hello = (& (Join-Path $scratch "wfr-bin/hello$exe")) -join "`n"
Pop-Location
if ($hello.TrimEnd() -ne "Hello, world!") { Write-Output "FAILED: scratch run printed '$hello'"; exit 1 }

# 2. The build-wfc ladder through the installed ore (zig still builds the
#    runtime archives the first wfc generation links against).
Remove-Item (Join-Path $repoRoot "wfr-bin") -Recurse -Force -ErrorAction SilentlyContinue
$env:WOLFRAMITE_ORE = $ore
$pwsh = if (Get-Command pwsh -ErrorAction SilentlyContinue) { "pwsh" } else { "powershell" }
& $pwsh (Join-Path $repoRoot "scripts/build-wfc.ps1")
$ladder = $LASTEXITCODE
Remove-Item Env:WOLFRAMITE_ORE -ErrorAction SilentlyContinue
if ($ladder -ne 0) { Write-Output "FAILED: build-wfc ladder through the installed ore"; exit 1 }

# 3. The rebuilt wfc compiles and runs a program through the installed ore.
Push-Location $repoRoot
& $ore build examples/hello.wfr --emit-bin --compiler wfc
if ($LASTEXITCODE -ne 0) { Write-Output "FAILED: hello through the rebuilt wfc"; Pop-Location; exit 1 }
$hello = (& (Join-Path $repoRoot "wfr-bin/hello$exe")) -join "`n"
Pop-Location
if ($hello.TrimEnd() -ne "Hello, world!") { Write-Output "FAILED: rebuilt-wfc run printed '$hello'"; exit 1 }

Write-Output "stage0 archive verified: scratch prefix and build-wfc ladder both green"
exit 0
