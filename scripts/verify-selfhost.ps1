# The retirement gate: the self-hosted toolchain tests itself.
#
# Assumes scripts/build-wfc.ps1 ran (wfr-bin/wfc is the fully-Wolframite
# compiler; zig-out/lib holds the Wolframite-built runtime archive):
#   1. The seed parity harness runs the docs corpus (`--only docs`), which
#      materializes the fenced examples under .zig-cache/parity-work. The wfc
#      parity manifests reference those sources, and the suites themselves
#      cannot extract them from the markdown.
#   2. wfc test runs every parity suite (the Wolframite trees' test decls),
#      several at a time. Each suite is an independent wfc process, but wfc
#      reads its fixed-name `wfc-request.txt` from the working directory and
#      the driver emits the suite binaries into `wfr-bin/` there too, so every
#      concurrent suite gets its own working directory whose linked entries
#      mirror the repository root.
#   3. The parity corpus runs through wfc as the harness producer, comparing
#      the H1-H6 snapshots byte for byte. Run cases stay on the seed producer:
#      wfc's snapshot protocol cannot capture child output.
$ErrorActionPreference = "Continue"
$windows = [Environment]::OSVersion.Platform -eq "Win32NT"
$exe = if ($windows) { ".exe" } else { "" }
$repoRoot = (Get-Location).Path
Set-Location $repoRoot
# Absolute paths everywhere: the parallel suite workers start wfc with their
# own working directory, and no run may depend on the caller's location.
$wfc = Join-Path $repoRoot "wfr-bin/wfc$exe"
$parity = Join-Path $repoRoot "zig-out/bin/wolframite-parity$exe"
$target = if ($windows) { "x86_64-microsoft-windows" } else { "x86_64-unknown-linux" }
$throttle = [Math]::Max(2, [Environment]::ProcessorCount)

# ---------------------------------------------------------------------------
# 1. Docs corpus sources: the manifests read sources that only the seed
#    parity harness writes (docs/*.md fenced examples under
#    .zig-cache/parity-work/sources). Without this step every manifest-driven
#    suite fails with "cannot read .zig-cache/parity-work/...".
# ---------------------------------------------------------------------------
Write-Output "seed parity over the docs corpus (materializes .zig-cache/parity-work sources) ..."
& $parity --only docs
if ($LASTEXITCODE -ne 0) { Write-Output "FAILED: docs corpus through the seed parity harness"; exit 1 }

# ---------------------------------------------------------------------------
# 2. Suite workers: one working directory per suite.
# ---------------------------------------------------------------------------
$workRoot = Join-Path $repoRoot ".zig-cache/selfhost-work"

# Deletes the worker tree without following junctions/symlinks: a recursive
# delete that descends the links would gut the real repository directories.
function Remove-WorkerRoot {
    if (-not (Test-Path $workRoot)) { return }
    Get-ChildItem $workRoot -Directory -Force | ForEach-Object {
        Get-ChildItem $_.FullName -Force | ForEach-Object {
            if ($_.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
                [System.IO.Directory]::Delete($_.FullName)
            }
        }
        Remove-Item $_.FullName -Recurse -Force
    }
    Remove-Item $workRoot -Recurse -Force
}
Remove-WorkerRoot

# Everything a suite run reads or writes below its working directory: the
# suite sources and manifests, corpus sources and checked-in snapshots, the
# runtime/backend archives the suite binary links against, and the suite
# binaries the wfc driver emits into wfr-bin.
$linked = @("compiler", "libs", "tests", "examples", ".zig-cache", "zig-out", "wfr-bin")

$suites = @()
foreach ($dir in @("compiler/wfr", "libs/backend/src/wfr")) {
    foreach ($file in Get-ChildItem $dir -Filter *_parity.wfr) {
        $index = $suites.Count
        $worker = Join-Path $workRoot ("suite-{0:D2}" -f $index)
        New-Item -ItemType Directory -Force -Path $worker | Out-Null
        foreach ($entry in $linked) {
            $link = Join-Path $worker $entry
            $destination = Join-Path $repoRoot $entry
            if ($windows) {
                New-Item -ItemType Junction -Path $link -Value $destination | Out-Null
            } else {
                ln -s $destination $link
                if ($LASTEXITCODE -ne 0) { Write-Output "FAILED: ln -s $entry"; exit 1 }
            }
        }
        $suites += [pscustomobject]@{
            Index  = $index
            Name   = $file.Name
            Dir    = $dir
            Worker = $worker
            Wfc    = $wfc
            Request = "command test`nsource $dir/$($file.Name)`ntarget $target`nfailures-only`n"
            Out    = Join-Path $worker "stdout.txt"
            Err    = Join-Path $worker "stderr.txt"
        }
    }
}

Write-Output "running $($suites.Count) suites, up to $throttle at a time ..."
$results = $suites | ForEach-Object -ThrottleLimit $throttle -Parallel {
    $suite = $_
    Set-Content -Path (Join-Path $suite.Worker "wfc-request.txt") -Value $suite.Request -NoNewline -Encoding ascii
    $process = Start-Process -FilePath $suite.Wfc -WorkingDirectory $suite.Worker -NoNewWindow `
        -Wait -PassThru -RedirectStandardOutput $suite.Out -RedirectStandardError $suite.Err
    $code = $process.ExitCode
    if ($null -eq $code) { $code = -1 }
    Write-Host "[$($suite.Dir)/$($suite.Name)] exit $code"
    [pscustomobject]@{
        Index = $suite.Index
        Name  = $suite.Name
        Dir   = $suite.Dir
        Out   = $suite.Out
        Err   = $suite.Err
        Code  = $code
    }
}

$failed = 0
foreach ($result in ($results | Sort-Object Index)) {
    Write-Output "--- $($result.Dir)/$($result.Name)"
    Get-Content $result.Out -ErrorAction SilentlyContinue
    Get-Content $result.Err -ErrorAction SilentlyContinue
    if ($result.Code -ne 0) {
        $failed += 1
        Write-Output "SELFHOST-FAIL: $($result.Dir)/$($result.Name)"
    }
}
Write-Output "self-hosted suites: $($suites.Count) run, $failed failed"
if ($failed -ne 0) { Remove-WorkerRoot; exit 1 }
Remove-WorkerRoot

& $parity --compiler-file $wfc --no-run
if ($LASTEXITCODE -ne 0) { Write-Output "FAILED: parity corpus through wfc"; exit 1 }
exit 0
