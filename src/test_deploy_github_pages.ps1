# Regression tests for GitHub Pages staging outside the repository.
# Worktrees under tmp\ wrote .git\worktrees\<name>\index inside Dropbox and
# failed on Windows with "Unable to write new index file".
$ErrorActionPreference = "Stop"

function Assert-True {
  param($Condition, [string]$Label)
  if (-not $Condition) {
    throw $Label
  }
}

function Assert-Equal {
  param($Actual, $Expected, [string]$Label)
  $actualText = if ($null -eq $Actual) { "" } else { [string]$Actual }
  $expectedText = if ($null -eq $Expected) { "" } else { [string]$Expected }
  if ($actualText -ne $expectedText) {
    throw "$Label`nActual:   [$actualText]`nExpected: [$expectedText]"
  }
}

function Invoke-Git {
  param(
    [Parameter(Mandatory = $true)]
    [string]$WorkingDirectory,
    [Parameter(Mandatory = $true)]
    [string[]]$Arguments
  )

  $previous = $ErrorActionPreference
  try {
    $ErrorActionPreference = "Continue"
    $output = & git -C $WorkingDirectory @Arguments 2>&1
    $exitCode = $LASTEXITCODE
  } finally {
    $ErrorActionPreference = $previous
  }
  if ($exitCode -ne 0) {
    throw "git $($Arguments -join ' ') failed in ${WorkingDirectory}:`n$output"
  }
  return $output
}

function Write-Utf8File {
  param(
    [Parameter(Mandatory = $true)]
    [string]$Path,
    [Parameter(Mandatory = $true)]
    [string]$Content
  )

  $directory = Split-Path -Parent $Path
  if (-not (Test-Path -LiteralPath $directory)) {
    New-Item -ItemType Directory -Path $directory -Force | Out-Null
  }
  $utf8NoBom = [System.Text.UTF8Encoding]::new($false)
  [System.IO.File]::WriteAllText($Path, $Content, $utf8NoBom)
}

$deployScript = Join-Path $PSScriptRoot "deploy_github_pages.ps1"
$nativeCommand = Join-Path $PSScriptRoot "native_command.ps1"
$deployText = Get-Content -LiteralPath $deployScript -Raw
Assert-True ($deployText -notmatch "worktree add") `
  "deploy script must not create a Git worktree"
Assert-True ($deployText -match 'GetTempPath\(\)') `
  "deploy script must stage under the process temp directory"
Assert-True ($deployText -match '\$temporaryParent = \[System\.IO\.Path\]::GetFullPath\(\(Join-Path \(') `
  "deploy script must build the staging parent from the temp directory"
Assert-True ($deployText -notmatch '\$temporaryParent = Join-Path \$repositoryRoot "tmp"') `
  "deploy script must not stage under repository tmp"

$crimeTypes = @(
  "murder", "rape", "robbery", "assault", "burglary", "theft", "motor",
  "violent", "property"
)
$fixtureRoot = Join-Path ([System.IO.Path]::GetTempPath()) (
  "crimedecomp-pages-test-" + [guid]::NewGuid().ToString("N")
)
$repo = Join-Path $fixtureRoot "repo"
$remote = Join-Path $fixtureRoot "remote.git"
$powerShellExe = (Get-Process -Id $PID).Path

try {
  New-Item -ItemType Directory -Path $repo | Out-Null
  New-Item -ItemType Directory -Path (Join-Path $repo "src\app") | Out-Null
  New-Item -ItemType Directory -Path (Join-Path $repo "src\data\app\city_overview") | Out-Null
  Copy-Item -LiteralPath $deployScript -Destination (Join-Path $repo "src\deploy_github_pages.ps1")
  Copy-Item -LiteralPath $nativeCommand -Destination (Join-Path $repo "src\native_command.ps1")

  Write-Utf8File -Path (Join-Path $repo "src\app\app.js") -Content "console.log('v1');`n"
  Write-Utf8File -Path (Join-Path $repo "src\app\index.html") -Content "<html>v1</html>`n"
  Write-Utf8File -Path (Join-Path $repo "src\app\styles.css") -Content "body{}"
  Write-Utf8File -Path (Join-Path $repo "src\data\app\cities.csv") -Content "city`nA`n"
  Write-Utf8File -Path (Join-Path $repo "src\data\app\global_stl.csv") -Content "month`n1`n"
  foreach ($crime in $crimeTypes) {
    foreach ($prefix in @("decomposition", "city_trends", "city_seasons", "residual_se")) {
      Write-Utf8File -Path (Join-Path $repo "src\data\app\${prefix}_$crime.csv") `
        -Content "id`n$crime`n"
    }
  }
  Write-Utf8File -Path (Join-Path $repo "src\data\app\city_overview\TEST001.csv") `
    -Content "city`nTEST001`n"
  Write-Utf8File -Path (Join-Path $repo "README.md") -Content "fixture`n"

  Invoke-Git -WorkingDirectory $repo -Arguments @("init", "-q")
  Invoke-Git -WorkingDirectory $repo -Arguments @("config", "user.email", "pages-test@example.com")
  Invoke-Git -WorkingDirectory $repo -Arguments @("config", "user.name", "Pages Test")
  Invoke-Git -WorkingDirectory $repo -Arguments @("checkout", "-q", "-b", "main")
  Invoke-Git -WorkingDirectory $repo -Arguments @("add", "--all")
  Invoke-Git -WorkingDirectory $repo -Arguments @("commit", "-q", "-m", "seed main")

  Invoke-Git -WorkingDirectory $fixtureRoot -Arguments @("init", "-q", "--bare", $remote)
  Invoke-Git -WorkingDirectory $repo -Arguments @("remote", "add", "origin", $remote)
  Invoke-Git -WorkingDirectory $repo -Arguments @("push", "-q", "origin", "main")

  $pagesSeed = Join-Path $fixtureRoot "pages-seed"
  New-Item -ItemType Directory -Path $pagesSeed | Out-Null
  Invoke-Git -WorkingDirectory $pagesSeed -Arguments @("init", "-q")
  Invoke-Git -WorkingDirectory $pagesSeed -Arguments @("config", "user.email", "pages-test@example.com")
  Invoke-Git -WorkingDirectory $pagesSeed -Arguments @("config", "user.name", "Pages Test")
  Write-Utf8File -Path (Join-Path $pagesSeed "index.html") -Content "old`n"
  Write-Utf8File -Path (Join-Path $pagesSeed "app\app.js") -Content "old`n"
  Invoke-Git -WorkingDirectory $pagesSeed -Arguments @("add", "--all")
  Invoke-Git -WorkingDirectory $pagesSeed -Arguments @("commit", "-q", "-m", "seed gh-pages")
  Invoke-Git -WorkingDirectory $pagesSeed -Arguments @("branch", "-M", "gh-pages")
  Invoke-Git -WorkingDirectory $pagesSeed -Arguments @("remote", "add", "origin", $remote)
  Invoke-Git -WorkingDirectory $pagesSeed -Arguments @("push", "-q", "origin", "gh-pages")

  # Recreate a leftover worktree from the old tmp\ staging path.
  Invoke-Git -WorkingDirectory $repo -Arguments @(
    "fetch", "-q", "origin", "refs/heads/gh-pages:refs/remotes/origin/gh-pages"
  )
  $legacyParent = Join-Path $repo "tmp"
  $legacyWorktree = Join-Path $legacyParent "github-pages-deploy-legacy"
  New-Item -ItemType Directory -Path $legacyParent | Out-Null
  Invoke-Git -WorkingDirectory $repo -Arguments @(
    "worktree", "add", "--detach", $legacyWorktree, "refs/remotes/origin/gh-pages"
  )
  Assert-True (Test-Path -LiteralPath $legacyWorktree) "legacy worktree was created"

  $deployOutput = & $powerShellExe -NoProfile -ExecutionPolicy Bypass -File (
    Join-Path $repo "src\deploy_github_pages.ps1"
  ) -Remote origin 2>&1
  if ($LASTEXITCODE -ne 0) {
    throw "deploy failed:`n$deployOutput"
  }
  $deployTextOut = [string]::Join("`n", @($deployOutput))
  Assert-True ($deployTextOut -match "Deployed main") "deploy reported success"
  Assert-True (-not (Test-Path -LiteralPath $legacyWorktree)) `
    "legacy tmp worktree was removed"
  $worktreeList = Invoke-Git -WorkingDirectory $repo -Arguments @("worktree", "list")
  Assert-Equal (@($worktreeList).Count) 1 "repository has only the main worktree"
  Assert-True (-not (Test-Path -LiteralPath (Join-Path $repo ".git\worktrees"))) `
    "deploy did not create worktree metadata"
  $tmpLeftovers = @()
  if (Test-Path -LiteralPath $legacyParent) {
    $tmpLeftovers = @(
      Get-ChildItem -LiteralPath $legacyParent -Directory -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -like "github-pages-deploy-*" }
    )
  }
  Assert-Equal $tmpLeftovers.Count 0 "no github-pages-deploy directories remain under tmp"

  $pagesCommit = (Invoke-Git -WorkingDirectory $remote -Arguments @(
      "rev-parse", "refs/heads/gh-pages"
    ) | Select-Object -Last 1).ToString().Trim()
  $pagesFiles = Invoke-Git -WorkingDirectory $remote -Arguments @(
    "ls-tree", "-r", "--name-only", "refs/heads/gh-pages"
  )
  $pagesFileText = [string]::Join("`n", @($pagesFiles))
  Assert-True ($pagesFileText -match "(?m)^deployment\.json$") "deployment.json was published"
  Assert-True ($pagesFileText -match "(?m)^app/app\.js$") "app.js was published"
  Assert-True ($pagesFileText -match "(?m)^data/app/city_overview/TEST001\.csv$") `
    "city overview CSV was published"

  $checkOutput = & $powerShellExe -NoProfile -ExecutionPolicy Bypass -File (
    Join-Path $repo "src\deploy_github_pages.ps1"
  ) -CheckOnly -Remote origin 2>&1
  if ($LASTEXITCODE -ne 0) {
    throw "CheckOnly failed after deploy:`n$checkOutput"
  }
  $checkText = [string]::Join("`n", @($checkOutput))
  Assert-True ($checkText -match "GitHub Pages is up to date") "CheckOnly sees a current site"
  $pagesCommitAfterCheck = (Invoke-Git -WorkingDirectory $remote -Arguments @(
      "rev-parse", "refs/heads/gh-pages"
    ) | Select-Object -Last 1).ToString().Trim()
  Assert-Equal $pagesCommitAfterCheck $pagesCommit "CheckOnly did not move gh-pages"

  Write-Utf8File -Path (Join-Path $repo "src\app\app.js") -Content "console.log('v2');`n"
  Invoke-Git -WorkingDirectory $repo -Arguments @("add", "--", "src/app/app.js")
  Invoke-Git -WorkingDirectory $repo -Arguments @("commit", "-q", "-m", "update app")
  Invoke-Git -WorkingDirectory $repo -Arguments @("push", "-q", "origin", "main")

  $staleCheck = & $powerShellExe -NoProfile -ExecutionPolicy Bypass -File (
    Join-Path $repo "src\deploy_github_pages.ps1"
  ) -CheckOnly -Remote origin 2>&1
  Assert-True ($LASTEXITCODE -ne 0) "CheckOnly fails when the site is stale"
  $staleText = [string]::Join("`n", @($staleCheck))
  Assert-True ($staleText -match "GitHub Pages is not up to date") `
    "CheckOnly explains that the site is stale"

  $redeploy = & $powerShellExe -NoProfile -ExecutionPolicy Bypass -File (
    Join-Path $repo "src\deploy_github_pages.ps1"
  ) -Remote origin 2>&1
  if ($LASTEXITCODE -ne 0) {
    throw "redeploy failed:`n$redeploy"
  }
  $updatedApp = Invoke-Git -WorkingDirectory $remote -Arguments @(
    "show", "refs/heads/gh-pages:app/app.js"
  )
  Assert-True (([string]::Join("`n", @($updatedApp))) -match "v2") `
    "redeploy published the updated app.js"
} finally {
  if (Test-Path -LiteralPath $fixtureRoot) {
    Remove-Item -LiteralPath $fixtureRoot -Recurse -Force
  }
}

Write-Host "github pages deploy tests passed"
