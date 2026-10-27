# Regression tests for Git stderr leaking into release path lists.
# The October 26, 2026 weekly release refused to commit because
# "LF will be replaced by CRLF" was parsed as a changed file.
$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "native_command.ps1")

function Assert-Equal {
  param($Actual, $Expected, [string]$Label)
  $actualText = if ($null -eq $Actual) { "" } else { [string]$Actual }
  $expectedText = if ($null -eq $Expected) { "" } else { [string]$Expected }
  if ($actualText -ne $expectedText) {
    throw "$Label`nActual:   [$actualText]`nExpected: [$expectedText]"
  }
}

$warning = "warning: in the working copy of 'src/data/raw/rtci_crime_trends.csv', LF will be replaced by CRLF the next time Git touches it"
$record = [System.Management.Automation.ErrorRecord]::new(
  [System.InvalidOperationException]::new($warning),
  "NativeCommandError",
  [System.Management.Automation.ErrorCategory]::NotSpecified,
  $null
)
$split = Split-NativeCommandOutput @(
  $record,
  "src/data/raw/rtci_crime_trends.csv",
  "paper.md"
)
Assert-Equal $split.Stdout "src/data/raw/rtci_crime_trends.csv`r`npaper.md" "stdout drops ErrorRecords"
Assert-Equal $split.Stderr $warning "stderr keeps the Git warning"
$paths = Get-GitPathLines ($warning + "`n" + $split.Stdout)
Assert-Equal ($paths -join "|") "src/data/raw/rtci_crime_trends.csv|paper.md" "path lines drop a leaked warning"

$porcelain = Get-GitPorcelainPaths ($warning + "`n M src/data/raw/rtci_crime_trends.csv`nM  paper.md")
Assert-Equal ($porcelain -join "|") "src/data/raw/rtci_crime_trends.csv|paper.md" "porcelain ignores the warning"
Assert-Equal ((Get-GitPorcelainPaths "").Count) 0 "empty porcelain"
Assert-Equal ((Get-GitPathLines "fatal: not a git repository").Count) 0 "fatal is not a path"

$repo = Join-Path ([System.IO.Path]::GetTempPath()) ("crimedecomp-eol-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $repo | Out-Null
try {
  & git -C $repo init -q
  if ($LASTEXITCODE -ne 0) { throw "git init failed" }
  & git -C $repo config user.email "release-test@example.com"
  & git -C $repo config user.name "Release Test"
  & git -C $repo config core.autocrlf true
  $csv = Join-Path $repo "rtci_crime_trends.csv"
  [System.IO.File]::WriteAllText($csv, "agency,count`nA,1`n")
  & git -C $repo add -- rtci_crime_trends.csv
  if ($LASTEXITCODE -ne 0) { throw "git add failed" }
  & git -C $repo commit -q -m "seed"
  if ($LASTEXITCODE -ne 0) { throw "git commit failed" }
  [System.IO.File]::WriteAllText($csv, "agency,count`nA,2`n")

  $previous = $ErrorActionPreference
  try {
    $ErrorActionPreference = "Continue"
    $merged = & git -C $repo -c color.ui=false diff --name-only HEAD -- 2>&1
    $exitCode = $LASTEXITCODE
  } finally {
    $ErrorActionPreference = $previous
  }
  if ($exitCode -ne 0) { throw "git diff failed with exit code $exitCode" }
  $live = Split-NativeCommandOutput $merged
  if ($live.Stderr -notmatch 'LF will be replaced by CRLF') {
    throw "Expected the autocrlf warning on stderr.`nStderr: [$($live.Stderr)]"
  }
  Assert-Equal (Get-GitPathLines $live.Stdout) "rtci_crime_trends.csv" "live diff stdout is only the csv"
} finally {
  Remove-Item -LiteralPath $repo -Recurse -Force
}

Write-Host "native command tests passed"
