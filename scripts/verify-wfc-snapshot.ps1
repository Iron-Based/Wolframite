# Compare wfc snapshot artifacts against the checked-in seed snapshots for
# every case that has them (H1-H6; run artifacts are out of scope until wfc
# gains a subprocess facility).
$ErrorActionPreference = "Continue"
& "$PSScriptRoot\build-wfc.ps1"
if ($LASTEXITCODE -ne 0) { exit 1 }
$targets = @("windows_x86_64")
$pass = 0; $fail = 0; $skipped = 0
$caseRoots = @("examples", "negative")
foreach ($target in $targets) {
  $snapshotRoot = "tests\parity\snapshots\$target"
  # Case ids are two levels deep (examples/hello) or three (docs/syntax/001).
  $cases = Get-ChildItem $snapshotRoot -Directory | ForEach-Object {
    $group = $_.Name
    Get-ChildItem $_.FullName -Directory | ForEach-Object {
      $sub = $group + "/" + $_.Name
      $inner = Get-ChildItem $_.FullName -Directory -ErrorAction SilentlyContinue
      if ($inner) { $inner | ForEach-Object { $sub + "/" + $_.Name } } else { $sub }
    }
  }
  foreach ($case in $cases) {
    # Map the snapshot case id back to a source path.
    $source = $null
    if ($case -eq "examples/bootstrap/main") { $source = "examples/bootstrap/main.wfr" }
    elseif ($case -like "ir/*") { $source = "examples\" + ($case.Substring(3)) + ".wfir" }
    elseif ($case -like "docs/*") { $source = ".zig-cache\parity-work\sources\docs\" + $case.Substring(5) + "\main.wfr" }
    else {
      $parts = $case -split "/", 2
      if ($parts.Count -eq 2 -and (Test-Path ("examples\" + $parts[1] + ".wfr"))) {
        $source = "examples\" + $parts[1] + ".wfr"
      } elseif ($parts.Count -eq 2 -and (Test-Path ("tests\parity\corpus\" + $parts[1] + ".wfr"))) {
        $source = "tests\parity\corpus\" + $parts[1] + ".wfr"
      }
    }
    if ($null -eq $source -or -not (Test-Path $source)) { $skipped += 1; continue }

    New-Item -ItemType Directory -Force -Path zig-out\snap-test | Out-Null
    Remove-Item zig-out\snap-test\* -ErrorAction SilentlyContinue
    $flags = "no-run"
    # non_exhaustive_match is the deliberately accepted negative (runtime trap);
    # docs/runtime/002 is the rejected reserved-word fence.
    if (($case -like "negative/*" -and $case -ne "negative/non_exhaustive_match") -or $case -eq "docs/runtime/002") { $flags = "expect reject`nno-run" }
    Set-Content -Path wfc-request.txt -Value "command snapshot`nsource $source`noutput zig-out/snap-test`ntarget x86_64-microsoft-windows`n$flags`n" -NoNewline
    & .\wfr-bin\wfc.exe *> $null
    $code = $LASTEXITCODE
    Remove-Item wfc-request.txt -ErrorAction SilentlyContinue
    if ($code -ne 0) { $fail += 1; Write-Output "$case : wfc exit $code"; continue }

    $ok = $true
    foreach ($artifact in @("tokens.txt", "ast.txt", "semantic.txt", "symbols.txt", "module.wfir", "module.obj")) {
      $expected = "$snapshotRoot\$case\$artifact"
      if (-not (Test-Path $expected)) { continue }
      $actual = "zig-out\snap-test\$artifact"
      if (-not (Test-Path $actual)) { $ok = $false; Write-Output "$case : missing $artifact"; break }
      $e = [IO.File]::ReadAllBytes($expected); $a = [IO.File]::ReadAllBytes($actual)
      if ($e.Length -ne $a.Length) { $ok = $false; Write-Output "$case : $artifact size diff ($($e.Length) vs $($a.Length))"; break }
      if (Compare-Object $e $a -SyncWindow 0) { $ok = $false; Write-Output "$case : $artifact bytes differ"; break }
    }
    if ($ok) { $pass += 1 } else { $fail += 1 }
  }
}
Write-Output "snapshot parity: $pass pass, $fail fail, $skipped skipped"
