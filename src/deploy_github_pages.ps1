[CmdletBinding()]
param(
  [switch]$CheckOnly,
  [string]$Remote = "origin"
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$repositoryRoot = [System.IO.Path]::GetFullPath(
  (Join-Path -Path $PSScriptRoot -ChildPath "..")
)
# Keep staging, the Git index, and object writes outside the repository.
# A checkout inside Dropbox can lock newly written files and break Git's
# index.lock rename on Windows, and leftover worktrees under tmp\ were
# stranded when that happened.
$temporaryParent = [System.IO.Path]::GetFullPath((Join-Path (
  [System.IO.Path]::GetTempPath()
) "CrimeDecomp"))
$stagingRoot = Join-Path (
  $temporaryParent
) ("github-pages-deploy-" + [guid]::NewGuid().ToString("N"))
$utf8NoBom = [System.Text.UTF8Encoding]::new($false)
$stagingCreated = $false

. (Join-Path $PSScriptRoot "native_command.ps1")

function Invoke-GitCapture {
  param(
    [Parameter(Mandatory = $true)]
    [string]$WorkingDirectory,
    [Parameter(Mandatory = $true)]
    [string[]]$Arguments
  )

  $previousErrorActionPreference = $ErrorActionPreference
  try {
    # Windows PowerShell 5 wraps ordinary native stderr (including Git progress
    # and the autocrlf LF notice) as ErrorRecord objects. Git's exit code
    # remains the authoritative success signal. Returned text is stdout only,
    # so a warning cannot be parsed as a commit hash or a ref.
    $ErrorActionPreference = "Continue"
    $merged = & git -C $WorkingDirectory @Arguments 2>&1
    $exitCode = $LASTEXITCODE
  } finally {
    $ErrorActionPreference = $previousErrorActionPreference
  }
  $split = Split-NativeCommandOutput $merged
  if ($exitCode -ne 0) {
    $detail = @($split.Stdout, $split.Stderr | Where-Object { $_ }) -join [Environment]::NewLine
    throw "git $($Arguments -join ' ') failed:`n$detail"
  }
  if ($split.Stderr) {
    Write-Host $split.Stderr
  }
  return $split.Stdout
}

function Get-GitConfigValue {
  param(
    [Parameter(Mandatory = $true)]
    [string]$WorkingDirectory,
    [Parameter(Mandatory = $true)]
    [string]$Key
  )

  $previousErrorActionPreference = $ErrorActionPreference
  try {
    $ErrorActionPreference = "Continue"
    $value = & git -C $WorkingDirectory config --get -- $Key 2>$null
    $exitCode = $LASTEXITCODE
  } finally {
    $ErrorActionPreference = $previousErrorActionPreference
  }
  if ($exitCode -ne 0) {
    return $null
  }
  $text = ([string]$value).Trim()
  if ([string]::IsNullOrWhiteSpace($text)) {
    return $null
  }
  return $text
}

function Copy-GitIdentity {
  param(
    [Parameter(Mandatory = $true)]
    [string]$SourceDirectory,
    [Parameter(Mandatory = $true)]
    [string]$DestinationDirectory
  )

  foreach ($key in @(
      "user.name",
      "user.email",
      "commit.gpgsign",
      "gpg.format",
      "user.signingkey"
    )) {
    $value = Get-GitConfigValue -WorkingDirectory $SourceDirectory -Key $key
    if ($null -ne $value) {
      Invoke-GitCapture -WorkingDirectory $DestinationDirectory `
        -Arguments @("config", $key, $value) | Out-Null
    }
  }
}

function Test-PathInsideDirectory {
  param(
    [Parameter(Mandatory = $true)]
    [string]$Path,
    [Parameter(Mandatory = $true)]
    [string]$Directory
  )

  $fullPath = [System.IO.Path]::GetFullPath($Path)
  $fullDirectory = [System.IO.Path]::GetFullPath($Directory)
  if ([string]::Equals(
      $fullPath,
      $fullDirectory,
      [System.StringComparison]::OrdinalIgnoreCase
    )) {
    return $true
  }
  $prefix = $fullDirectory.TrimEnd(
    [System.IO.Path]::DirectorySeparatorChar,
    [System.IO.Path]::AltDirectorySeparatorChar
  ) + [System.IO.Path]::DirectorySeparatorChar
  return $fullPath.StartsWith(
    $prefix,
    [System.StringComparison]::OrdinalIgnoreCase
  )
}

function Remove-DirectoryWithRetry {
  param(
    [Parameter(Mandatory = $true)]
    [string]$Path,
    [Parameter(Mandatory = $true)]
    [string]$Label
  )

  if (-not (Test-Path -LiteralPath $Path)) {
    return
  }
  for ($cleanupAttempt = 1; $cleanupAttempt -le 5; $cleanupAttempt++) {
    try {
      Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction Stop
      return
    } catch {
      if ($cleanupAttempt -eq 5) {
        Write-Warning (
          "Could not remove ${Label} after 5 attempts: $Path. " +
          $_.Exception.Message
        )
      } else {
        Start-Sleep -Milliseconds (250 * $cleanupAttempt)
      }
    }
  }
}

function Remove-LegacyGitHubPagesWorktrees {
  $legacyParent = Join-Path $repositoryRoot "tmp"
  $legacyPrefix = [System.IO.Path]::GetFullPath($legacyParent) + `
    [System.IO.Path]::DirectorySeparatorChar
  $legacyNamePrefix = "github-pages-deploy-"

  $worktreeText = ""
  try {
    $worktreeText = Invoke-GitCapture -WorkingDirectory $repositoryRoot `
      -Arguments @("worktree", "list", "--porcelain")
  } catch {
    Write-Warning "Could not list Git worktrees while cleaning leftover GitHub Pages staging: $($_.Exception.Message)"
  }

  $legacyWorktrees = @()
  foreach ($line in @($worktreeText -split "`r?`n")) {
    if ($line -notmatch "^worktree (.+)$") {
      continue
    }
    $worktreePath = [System.IO.Path]::GetFullPath($Matches[1])
    $leaf = [System.IO.Path]::GetFileName($worktreePath)
    if ($worktreePath.StartsWith(
        $legacyPrefix,
        [System.StringComparison]::OrdinalIgnoreCase
      ) -and $leaf.StartsWith(
        $legacyNamePrefix,
        [System.StringComparison]::OrdinalIgnoreCase
      )) {
      $legacyWorktrees += $worktreePath
    }
  }

  foreach ($worktreePath in $legacyWorktrees) {
    $previousErrorActionPreference = $ErrorActionPreference
    try {
      $ErrorActionPreference = "Continue"
      & git -C $repositoryRoot worktree remove --force -- $worktreePath
      $removeExit = $LASTEXITCODE
    } finally {
      $ErrorActionPreference = $previousErrorActionPreference
    }
    if ($removeExit -ne 0) {
      Write-Warning "Could not remove leftover GitHub Pages worktree: $worktreePath"
      Remove-DirectoryWithRetry -Path $worktreePath -Label "leftover GitHub Pages worktree"
    }
  }

  $previousErrorActionPreference = $ErrorActionPreference
  try {
    $ErrorActionPreference = "Continue"
    & git -C $repositoryRoot worktree prune
  } finally {
    $ErrorActionPreference = $previousErrorActionPreference
  }

  if (Test-Path -LiteralPath $legacyParent -PathType Container) {
    $leftoverDirectories = @(
      Get-ChildItem -LiteralPath $legacyParent -Directory -ErrorAction SilentlyContinue |
        Where-Object {
          $_.Name.StartsWith(
            $legacyNamePrefix,
            [System.StringComparison]::OrdinalIgnoreCase
          )
        }
    )
    foreach ($directory in $leftoverDirectories) {
      Remove-DirectoryWithRetry -Path $directory.FullName `
        -Label "leftover GitHub Pages staging directory"
    }
  }
}

function Assert-GitQuiet {
  param(
    [Parameter(Mandatory = $true)]
    [string[]]$Arguments,
    [Parameter(Mandatory = $true)]
    [string]$FailureMessage
  )

  $previousErrorActionPreference = $ErrorActionPreference
  try {
    $ErrorActionPreference = "Continue"
    & git -C $repositoryRoot @Arguments
    $exitCode = $LASTEXITCODE
  } finally {
    $ErrorActionPreference = $previousErrorActionPreference
  }
  if ($exitCode -eq 1) {
    throw $FailureMessage
  }
  if ($exitCode -ne 0) {
    throw "git $($Arguments -join ' ') failed with exit code $exitCode."
  }
}

$crimeTypes = @(
  "murder", "rape", "robbery", "assault", "burglary", "theft", "motor",
  "violent", "property"
)
$appFiles = @("app.js", "index.html", "styles.css")
$dataFiles = @("cities.csv", "global_stl.csv")
foreach ($crime in $crimeTypes) {
  $dataFiles += @(
    "decomposition_$crime.csv",
    "city_trends_$crime.csv",
    "city_seasons_$crime.csv",
    "residual_se_$crime.csv"
  )
}

$bundleFiles = @()
foreach ($file in $appFiles) {
  $bundleFiles += [PSCustomObject]@{
    Source = Join-Path $repositoryRoot "src\app\$file"
    SourceRelative = "src/app/$file"
    TargetRelative = "app/$file"
  }
}
foreach ($file in $dataFiles) {
  $bundleFiles += [PSCustomObject]@{
    Source = Join-Path $repositoryRoot "src\data\app\$file"
    SourceRelative = "src/data/app/$file"
    TargetRelative = "data/app/$file"
  }
}

$cityOverviewSourceDir = Join-Path $repositoryRoot "src\data\app\city_overview"
$cityOverviewFiles = @(Get-ChildItem -LiteralPath $cityOverviewSourceDir -Filter "*.csv" -File `
  -ErrorAction Stop)
if ($cityOverviewFiles.Count -eq 0) {
  throw "No per-city overview CSVs found in $cityOverviewSourceDir. Run src/run_model.R first."
}
foreach ($file in $cityOverviewFiles) {
  $bundleFiles += [PSCustomObject]@{
    Source = $file.FullName
    SourceRelative = "src/data/app/city_overview/$($file.Name)"
    TargetRelative = "data/app/city_overview/$($file.Name)"
  }
}

foreach ($item in $bundleFiles) {
  if (-not (Test-Path -LiteralPath $item.Source -PathType Leaf)) {
    throw "Missing GitHub Pages input: $($item.Source)"
  }
  if ((Get-Item -LiteralPath $item.Source).Length -eq 0) {
    throw "GitHub Pages input is empty: $($item.Source)"
  }
}

$currentBranch = Invoke-GitCapture -WorkingDirectory $repositoryRoot `
  -Arguments @("branch", "--show-current")
if ($currentBranch -ne "main") {
  throw "Check out main before deploying GitHub Pages (current branch: $currentBranch)."
}

Assert-GitQuiet -Arguments @("diff", "--quiet", "--", "src/app") `
  -FailureMessage "Commit or discard the unstaged src/app changes before deploying."
Assert-GitQuiet -Arguments @("diff", "--cached", "--quiet", "--", "src/app") `
  -FailureMessage "Commit the staged src/app changes before deploying."

$mainCommit = Invoke-GitCapture -WorkingDirectory $repositoryRoot `
  -Arguments @("rev-parse", "HEAD")

Write-Host "Fetching $Remote/main and $Remote/gh-pages..."
$fetchOutput = Invoke-GitCapture -WorkingDirectory $repositoryRoot -Arguments @(
  "fetch",
  "--prune",
  $Remote,
  "refs/heads/main:refs/remotes/$Remote/main",
  "refs/heads/gh-pages:refs/remotes/$Remote/gh-pages"
)
if ($fetchOutput) {
  Write-Host $fetchOutput
}

$remoteMainCommit = Invoke-GitCapture -WorkingDirectory $repositoryRoot `
  -Arguments @("rev-parse", "refs/remotes/$Remote/main")
if ($mainCommit -ne $remoteMainCommit) {
  throw @"
Local main is not identical to $Remote/main.
Local:  $mainCommit
Remote: $remoteMainCommit
Push or synchronize main before deploying GitHub Pages.
"@
}

$stagingFullPath = [System.IO.Path]::GetFullPath($stagingRoot)
$temporaryPrefix = [System.IO.Path]::GetFullPath($temporaryParent) + `
  [System.IO.Path]::DirectorySeparatorChar
if (-not $stagingFullPath.StartsWith(
    $temporaryPrefix,
    [System.StringComparison]::OrdinalIgnoreCase
  )) {
  throw "Refusing to use an unexpected staging path: $stagingFullPath"
}
if (Test-PathInsideDirectory -Path $stagingFullPath -Directory $repositoryRoot) {
  throw "Refusing to stage GitHub Pages inside the repository: $stagingFullPath"
}

try {
  Remove-LegacyGitHubPagesWorktrees

  New-Item -ItemType Directory -Path $stagingRoot -Force | Out-Null
  $stagingCreated = $true
  Write-Host "Preparing GitHub Pages staging in $stagingRoot"

  $initOutput = Invoke-GitCapture -WorkingDirectory $stagingRoot `
    -Arguments @("init")
  if ($initOutput) {
    Write-Host $initOutput
  }
  Copy-GitIdentity -SourceDirectory $repositoryRoot `
    -DestinationDirectory $stagingRoot

  $pagesFetchOutput = Invoke-GitCapture -WorkingDirectory $stagingRoot -Arguments @(
    "fetch",
    "--no-tags",
    "--",
    $repositoryRoot,
    "refs/remotes/$Remote/gh-pages"
  )
  if ($pagesFetchOutput) {
    Write-Host $pagesFetchOutput
  }
  $checkoutOutput = Invoke-GitCapture -WorkingDirectory $stagingRoot `
    -Arguments @("checkout", "--detach", "FETCH_HEAD")
  if ($checkoutOutput) {
    Write-Host $checkoutOutput
  }

  $removeOutput = Invoke-GitCapture -WorkingDirectory $stagingRoot -Arguments @(
    "rm", "-r", "--ignore-unmatch", "--",
    "app", "data", "index.html", ".nojekyll", "deployment.json"
  )
  if ($removeOutput) {
    Write-Host $removeOutput
  }

  foreach ($directory in @("app", "data\app", "data\app\city_overview")) {
    New-Item -ItemType Directory -Path (
      Join-Path $stagingRoot $directory
    ) -Force | Out-Null
  }

  foreach ($item in $bundleFiles) {
    $nativeTarget = $item.TargetRelative.Replace(
      "/", [System.IO.Path]::DirectorySeparatorChar
    )
    Copy-Item -LiteralPath $item.Source `
      -Destination (Join-Path $stagingRoot $nativeTarget)
  }

  $rootIndex = @'
<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>Crime decomposition explorer</title>
  <meta http-equiv="refresh" content="0; url=app/">
  <link rel="canonical" href="app/">
</head>
<body>
  <p><a href="app/">Open the crime decomposition explorer</a>.</p>
</body>
</html>
'@
  [System.IO.File]::WriteAllText(
    (Join-Path $stagingRoot "index.html"),
    ($rootIndex.Replace("`r`n", "`n") + "`n"),
    $utf8NoBom
  )
  [System.IO.File]::WriteAllText(
    (Join-Path $stagingRoot ".nojekyll"),
    "# Serve the static application without Jekyll processing.`n",
    $utf8NoBom
  )

  $fileManifest = foreach ($item in $bundleFiles) {
    [ordered]@{
      source = $item.SourceRelative
      deployed_as = $item.TargetRelative
      sha256 = (Get-FileHash -LiteralPath $item.Source -Algorithm SHA256).Hash.ToLowerInvariant()
    }
  }
  $deploymentManifest = [ordered]@{
    main_commit = $mainCommit
    files = @($fileManifest)
  }
  $manifestJson = $deploymentManifest | ConvertTo-Json -Depth 5
  [System.IO.File]::WriteAllText(
    (Join-Path $stagingRoot "deployment.json"),
    ($manifestJson.Replace("`r`n", "`n") + "`n"),
    $utf8NoBom
  )

  $addOutput = Invoke-GitCapture -WorkingDirectory $stagingRoot `
    -Arguments @("-c", "core.autocrlf=input", "add", "--all")
  if ($addOutput) {
    Write-Host $addOutput
  }

  $previousErrorActionPreference = $ErrorActionPreference
  try {
    $ErrorActionPreference = "Continue"
    & git -C $stagingRoot diff --cached --quiet
    $cachedDiffExit = $LASTEXITCODE
  } finally {
    $ErrorActionPreference = $previousErrorActionPreference
  }
  $hasChanges = $cachedDiffExit -eq 1
  if ($cachedDiffExit -notin @(0, 1)) {
    throw "Unable to compare the staged GitHub Pages bundle."
  }

  if (-not $hasChanges) {
    Write-Host "GitHub Pages is up to date with main $mainCommit."
    return
  }

  Write-Host "GitHub Pages differs from the current main deployment bundle:"
  & git -C $stagingRoot diff --cached --stat
  if ($LASTEXITCODE -ne 0) {
    throw "Unable to summarize the GitHub Pages differences."
  }

  if ($CheckOnly) {
    throw "GitHub Pages is not up to date. Run this script without -CheckOnly to deploy it."
  }

  $shortCommit = $mainCommit.Substring(0, 7)
  $commitOutput = Invoke-GitCapture -WorkingDirectory $stagingRoot `
    -Arguments @("commit", "-m", "Deploy main $shortCommit")
  if ($commitOutput) {
    Write-Host $commitOutput
  }
  $deploymentCommit = Invoke-GitCapture -WorkingDirectory $stagingRoot `
    -Arguments @("rev-parse", "HEAD")

  # Push from the repository so existing remote credentials and URL rewrites
  # still apply. Fetching the new commit does not write the working-tree index.
  $importOutput = Invoke-GitCapture -WorkingDirectory $repositoryRoot -Arguments @(
    "fetch",
    "--no-tags",
    "--",
    $stagingRoot,
    "HEAD"
  )
  if ($importOutput) {
    Write-Host $importOutput
  }
  $importedCommit = Invoke-GitCapture -WorkingDirectory $repositoryRoot `
    -Arguments @("rev-parse", "FETCH_HEAD")
  if ($importedCommit -ne $deploymentCommit) {
    throw @"
The staged GitHub Pages commit could not be imported for push.
Expected: $deploymentCommit
Imported: $importedCommit
"@
  }

  $pushOutput = Invoke-GitCapture -WorkingDirectory $repositoryRoot `
    -Arguments @("push", $Remote, "${deploymentCommit}:refs/heads/gh-pages")
  if ($pushOutput) {
    Write-Host $pushOutput
  }

  $remotePagesLine = Invoke-GitCapture -WorkingDirectory $repositoryRoot `
    -Arguments @("ls-remote", "--heads", $Remote, "refs/heads/gh-pages")
  $remotePagesCommit = ($remotePagesLine -split "\s+")[0]
  if ($remotePagesCommit -ne $deploymentCommit) {
    throw @"
The push completed, but the remote verification did not match.
Expected: $deploymentCommit
Remote:   $remotePagesCommit
"@
  }

  Write-Host "Deployed main $mainCommit to $Remote/gh-pages."
  Write-Host "GitHub Pages commit: $deploymentCommit"
} finally {
  if ($stagingCreated -or (Test-Path -LiteralPath $stagingRoot)) {
    Remove-DirectoryWithRetry -Path $stagingRoot `
      -Label "temporary GitHub Pages staging directory"
  }
}
