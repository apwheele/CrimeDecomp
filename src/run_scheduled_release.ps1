[CmdletBinding()]
param(
  [string]$Remote = "origin",
  [string]$CondaEnvironment = "r2026",
  [string]$CondaExecutable = "",
  [switch]$PreflightOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

function Resolve-Executable {
  param(
    [Parameter(Mandatory = $true)]
    [string]$Name,
    [string[]]$FallbackPaths = @()
  )

  $command = Get-Command $Name -ErrorAction SilentlyContinue |
    Where-Object { $_.CommandType -eq "Application" } |
    Select-Object -First 1
  if ($null -ne $command) {
    return $command.Source
  }
  foreach ($path in $FallbackPaths) {
    if ($path -and (Test-Path -LiteralPath $path -PathType Leaf)) {
      return [System.IO.Path]::GetFullPath($path)
    }
  }
  throw "Required executable was not found: $Name"
}

. (Join-Path $PSScriptRoot "native_command.ps1")

function Invoke-External {
  param(
    [Parameter(Mandatory = $true)]
    [string]$FilePath,
    [string[]]$Arguments = @()
  )

  # Stderr notices (the autocrlf LF warning, WSL path translation) must
  # not become terminating errors. The process exit code decides.
  $previousErrorActionPreference = $ErrorActionPreference
  try {
    $ErrorActionPreference = "Continue"
    & $FilePath @Arguments
    $exitCode = $LASTEXITCODE
  } finally {
    $ErrorActionPreference = $previousErrorActionPreference
  }
  if ($exitCode -ne 0) {
    throw "$FilePath $($Arguments -join ' ') failed with exit code $exitCode."
  }
}

function Invoke-ExternalCapture {
  param(
    [Parameter(Mandatory = $true)]
    [string]$FilePath,
    [string[]]$Arguments = @(),
    [switch]$StandardOutputOnly
  )

  $previousErrorActionPreference = $ErrorActionPreference
  try {
    $ErrorActionPreference = "Continue"
    if ($StandardOutputOnly) {
      # Discard stderr entirely. Used for the WSL process probe, whose
      # stale-PATH translation notice is not useful in a process list.
      $merged = & $FilePath @Arguments 2>$null
    } else {
      $merged = & $FilePath @Arguments 2>&1
    }
    $exitCode = $LASTEXITCODE
  } finally {
    $ErrorActionPreference = $previousErrorActionPreference
  }
  $split = Split-NativeCommandOutput $merged
  if ($exitCode -ne 0) {
    $detail = @($split.Stdout, $split.Stderr | Where-Object { $_ }) -join [Environment]::NewLine
    throw "$FilePath $($Arguments -join ' ') failed:`n$detail"
  }
  if (-not $StandardOutputOnly -and $split.Stderr) {
    Write-Host $split.Stderr
  }
  return $split.Stdout
}

function Test-AllowedReleasePath {
  param([Parameter(Mandatory = $true)][string]$Path)

  $normalized = $Path.Replace("\", "/")
  return $normalized -in @("paper.pdf", "paper.docx", "paper.md") -or
    $normalized.StartsWith("output/markdown/images/") -or
    $normalized.StartsWith("src/data/raw/")
}

function Convert-WindowsPathToWsl {
  param([Parameter(Mandatory = $true)][string]$Path)

  $fullPath = [System.IO.Path]::GetFullPath($Path)
  if ($fullPath -match "^[A-Za-z]:\\") {
    $drive = $fullPath.Substring(0, 1).ToLowerInvariant()
    $remainder = $fullPath.Substring(3).Replace("\", "/")
    return "/mnt/$drive/$remainder"
  }
  throw "Could not convert the repository path to WSL format: $fullPath"
}

# Every run (but -PreflightOnly) emails its result; see src/release_mail.ps1
. (Join-Path $PSScriptRoot "release_mail.ps1")
$releaseMailSent = $false
trap {
  # Failures before the main block below (a missing tool, say)
  if (-not $PreflightOnly -and -not $releaseMailSent) {
    try {
      Send-ReleaseMail -Subject "CrimeDecomp weekly release FAILED" -Body (
        "The weekly release on $env:COMPUTERNAME failed before it started:`n`n" +
        $_.Exception.Message
      )
    } catch {
      Write-Warning "Could not send the release email: $($_.Exception.Message)"
    }
  }
  break
}

$candidateRoot = [System.IO.Path]::GetFullPath(
  (Join-Path -Path $PSScriptRoot -ChildPath "..")
)
$gitExecutable = Resolve-Executable -Name "git.exe"
$rootText = Invoke-ExternalCapture -FilePath $gitExecutable -Arguments @(
  "-C", $candidateRoot, "rev-parse", "--show-toplevel"
)
$repositoryRoot = [System.IO.Path]::GetFullPath(
  $rootText.Replace("/", [System.IO.Path]::DirectorySeparatorChar)
)
$wslExecutable = Resolve-Executable -Name "wsl.exe"
$pdfInfoExecutable = Resolve-Executable -Name "pdfinfo.exe" -FallbackPaths @(
  (Join-Path $env:LOCALAPPDATA "Programs\MiKTeX\miktex\bin\x64\pdfinfo.exe")
)
$pdfToPpmExecutable = Resolve-Executable -Name "pdftoppm.exe" -FallbackPaths @(
  (Join-Path $env:LOCALAPPDATA "Programs\MiKTeX\miktex\bin\x64\pdftoppm.exe")
)
if (-not $CondaExecutable) {
  $CondaExecutable = Resolve-Executable -Name "conda.exe" -FallbackPaths @(
    (Join-Path $env:USERPROFILE "miniconda3\Scripts\conda.exe"),
    (Join-Path $env:USERPROFILE "anaconda3\Scripts\conda.exe")
  )
} elseif (-not (Test-Path -LiteralPath $CondaExecutable -PathType Leaf)) {
  throw "Conda executable does not exist: $CondaExecutable"
} else {
  $CondaExecutable = [System.IO.Path]::GetFullPath($CondaExecutable)
}

$modelDirectory = Join-Path $repositoryRoot "src\data\model"
New-Item -ItemType Directory -Path $modelDirectory -Force | Out-Null
$lockPath = Join-Path $modelDirectory "scheduled-release.lock"
$logPath = Join-Path $modelDirectory "scheduled-release.log"
$releaseLock = $null
$transcriptStarted = $false
$logStartLine = if (Test-Path -LiteralPath $logPath) { @(Get-Content -LiteralPath $logPath).Count } else { 0 }
$releaseResult = $null
$releaseError = $null

try {
  try {
    $releaseLock = [System.IO.File]::Open(
      $lockPath,
      [System.IO.FileMode]::OpenOrCreate,
      [System.IO.FileAccess]::ReadWrite,
      [System.IO.FileShare]::None
    )
  } catch {
    throw "Another scheduled release is already running (lock: $lockPath)."
  }

  Start-Transcript -Path $logPath -Append | Out-Null
  $transcriptStarted = $true
  Set-Location -LiteralPath $repositoryRoot
  Write-Host "Scheduled CrimeDecomp release started at $([DateTime]::Now.ToString('s'))."
  Write-Host "Repository: $repositoryRoot"

  $branch = Invoke-ExternalCapture -FilePath $gitExecutable -Arguments @(
    "-C", $repositoryRoot, "branch", "--show-current"
  )
  if ($branch -ne "main") {
    throw "The scheduled release requires branch main (current branch: $branch)."
  }
  # Tracked files must be unchanged. Untracked files already present (a stray
  # screenshot, say) are left alone: they are never committed, and only files
  # the release creates count as unexpected after the render.
  $initialStatus = Invoke-ExternalCapture -FilePath $gitExecutable -Arguments @(
    "-C", $repositoryRoot, "status", "--porcelain=v1", "--untracked-files=no"
  )
  $initialStatusPaths = @(Get-GitPorcelainPaths $initialStatus)
  if ($initialStatusPaths.Count -gt 0) {
    throw "Tracked files must be unchanged before the scheduled release:`n$($initialStatusPaths -join "`n")"
  }
  $initialUntrackedText = Invoke-ExternalCapture -FilePath $gitExecutable -Arguments @(
    "-C", $repositoryRoot, "ls-files", "--others", "--exclude-standard"
  )
  $initialUntracked = @(Get-GitPathLines $initialUntrackedText)
  $untrackedInRelease = @($initialUntracked | Where-Object { Test-AllowedReleasePath -Path $_ })
  if ($untrackedInRelease.Count -gt 0) {
    throw "Untracked files inside the release paths would be committed:`n$($untrackedInRelease -join "`n")"
  }
  if ($initialUntracked.Count -gt 0) {
    Write-Host "Leaving untracked files alone: $($initialUntracked -join ', ')"
  }

  Invoke-External -FilePath $gitExecutable -Arguments @(
    "-C", $repositoryRoot, "fetch", "--prune", $Remote, "main"
  )
  $localCommit = Invoke-ExternalCapture -FilePath $gitExecutable -Arguments @(
    "-C", $repositoryRoot, "rev-parse", "HEAD"
  )
  $remoteRef = "refs/remotes/$Remote/main"
  $remoteCommit = Invoke-ExternalCapture -FilePath $gitExecutable -Arguments @(
    "-C", $repositoryRoot, "rev-parse", $remoteRef
  )
  if ($localCommit -ne $remoteCommit) {
    Invoke-External -FilePath $gitExecutable -Arguments @(
      "-C", $repositoryRoot, "merge", "--ff-only", $remoteRef
    )
    $localCommit = Invoke-ExternalCapture -FilePath $gitExecutable -Arguments @(
      "-C", $repositoryRoot, "rev-parse", "HEAD"
    )
    if ($localCommit -ne $remoteCommit) {
      throw "Local main contains commits that are not on $Remote/main; refusing an unattended release."
    }
  }

  $wslProcessCommand = @(
    "pgrep -a -x R || true",
    "pgrep -a -x Rscript || true",
    "pgrep -af 'bash src/run_models_sequential[.]sh' || true"
  ) -join "; "
  $modelProcesses = Invoke-ExternalCapture -FilePath $wslExecutable `
    -StandardOutputOnly -Arguments @(
      "-d", "Ubuntu", "--", "bash", "--noprofile", "--norc", "-c",
      $wslProcessCommand
    )
  if ($modelProcesses) {
    throw "A WSL R/model process is already active; refusing to start a duplicate:`n$modelProcesses"
  }

  Write-Host "Preflight checks passed; main matches $Remote/main and no model process is active."
  if ($PreflightOnly) {
    Write-Host "Preflight-only run completed successfully."
    return
  }

  # Check for new RTCI data first (the render does the same check, and skips
  # it within five minutes of this one). With no new data, current model
  # outputs, and no paper change since the last render, there is nothing to
  # render, validate, or commit.
  Invoke-External -FilePath $CondaExecutable -Arguments @(
    "run", "--no-capture-output", "-n", $CondaEnvironment,
    "Rscript", "src/sync_latest_data.R", "--ref=main"
  )
  $rawStatus = Invoke-ExternalCapture -FilePath $gitExecutable -Arguments @(
    "-C", $repositoryRoot, "status", "--porcelain=v1", "--", "src/data/raw"
  )
  $rawChangedFiles = @(Get-GitPorcelainPaths $rawStatus)
  # source_metadata.json alone changes when only the FBI agency name list was
  # updated (monthly); that is recorded without a render
  $rawChanges = @($rawChangedFiles | Where-Object { $_ -ne "src/data/raw/source_metadata.json" })
  & $CondaExecutable run -n $CondaEnvironment Rscript -e `
    "source('src/model_signature.R'); quit(status = if (isTRUE(rtci_output_status()`$current)) 0 else 3)"
  $outputsCurrent = $LASTEXITCODE -eq 0
  $paperRendered = Invoke-ExternalCapture -FilePath $gitExecutable -Arguments @(
    "-C", $repositoryRoot, "log", "-1", "--format=%ct", "--", "paper.md"
  )
  $paperSourcesChanged = Invoke-ExternalCapture -FilePath $gitExecutable -Arguments @(
    "-C", $repositoryRoot, "log", "-1", "--format=%ct", "--",
    "paper.qmd", "references.bib", "ggplot_theme.txt", "src/plots.R",
    "src/github-math.lua", "src/docx-clearpage.lua"
  )
  $paperCurrent = [long]$paperSourcesChanged -le [long]$paperRendered
  $nothingNew = ($rawChanges.Count -eq 0) -and $outputsCurrent -and $paperCurrent

  if ($nothingNew) {
    Write-Host "No new RTCI data, the model outputs are current, and the paper is up to date; nothing to render."
    if ($rawChangedFiles.Count -gt 0) {
      Invoke-External -FilePath $gitExecutable -Arguments @(
        "-C", $repositoryRoot, "commit", "-m", "Record upstream file revisions", "--",
        "src/data/raw/source_metadata.json"
      )
    }
    $releaseResult = "no update"
  } else {
    Write-Host ("Releasing: new RTCI inputs = $($rawChanges.Count -gt 0), model outputs current = $outputsCurrent, " +
      "paper current = $paperCurrent.")
    Invoke-External -FilePath $CondaExecutable -Arguments @(
      "run", "--no-capture-output", "-n", $CondaEnvironment,
      "quarto", "render", "paper.qmd", "--to", "all"
    )

    $wslRoot = Convert-WindowsPathToWsl -Path $repositoryRoot
    $escapedWslRoot = $wslRoot.Replace("'", "'\''")
    $validationCommand = "cd '$escapedWslRoot' && Rscript src/validate_outputs.R"
    Invoke-External -FilePath $wslExecutable -Arguments @(
      "-d", "Ubuntu", "--", "bash", "--noprofile", "--norc", "-c",
      $validationCommand
    )

    foreach ($artifact in @("paper.pdf", "paper.docx", "paper.md")) {
      if (-not (Test-Path -LiteralPath $artifact -PathType Leaf) -or
          (Get-Item -LiteralPath $artifact).Length -eq 0) {
        throw "Rendered artifact is missing or empty: $artifact"
      }
    }
    $pdfInfo = Invoke-ExternalCapture -FilePath $pdfInfoExecutable -Arguments @("paper.pdf")
    $pageMatch = [regex]::Match($pdfInfo, "(?m)^Pages:\s+(\d+)\s*$")
    if (-not $pageMatch.Success -or [int]$pageMatch.Groups[1].Value -lt 1) {
      throw "Could not verify the page count in paper.pdf."
    }
    $pageCount = [int]$pageMatch.Groups[1].Value
    # Keep disposable rasterized pages outside the Dropbox-synced repository.
    # Sync clients can briefly hold directory handles after pdftoppm exits.
    $temporaryParent = [System.IO.Path]::GetFullPath((Join-Path (
      [System.IO.Path]::GetTempPath()
    ) "CrimeDecomp"))
    $qaDirectory = [System.IO.Path]::GetFullPath((Join-Path $temporaryParent (
      "scheduled-paper-qa-" + [guid]::NewGuid().ToString("N")
    )))
    $temporaryPrefix = $temporaryParent + [System.IO.Path]::DirectorySeparatorChar
    if (-not $qaDirectory.StartsWith(
        $temporaryPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
      throw "Refusing to use an unexpected PDF QA directory: $qaDirectory"
    }
    try {
      New-Item -ItemType Directory -Path $qaDirectory -Force | Out-Null
      $qaPrefix = Join-Path $qaDirectory "paper-page"
      Invoke-External -FilePath $pdfToPpmExecutable -Arguments @(
        "-png", "-r", "110", "paper.pdf", $qaPrefix
      )
      $pageImages = @(Get-ChildItem -LiteralPath $qaDirectory -Filter "paper-page-*.png" -File)
      if ($pageImages.Count -ne $pageCount -or
          @($pageImages | Where-Object { $_.Length -eq 0 }).Count -gt 0) {
        throw "PDF rasterization produced $($pageImages.Count) valid pages; expected $pageCount."
      }
      Write-Host "Verified and rasterized all $pageCount pages of paper.pdf."
    } finally {
      if (Test-Path -LiteralPath $qaDirectory) {
        for ($cleanupAttempt = 1; $cleanupAttempt -le 5; $cleanupAttempt++) {
          try {
            Remove-Item -LiteralPath $qaDirectory -Recurse -Force -ErrorAction Stop
            break
          } catch {
            if ($cleanupAttempt -eq 5) {
              Write-Warning (
                "Could not remove disposable PDF QA directory after 5 attempts: " +
                "$qaDirectory. Release processing will continue. $($_.Exception.Message)"
              )
            } else {
              Start-Sleep -Milliseconds (250 * $cleanupAttempt)
            }
          }
        }
      }
    }

    $changedText = Invoke-ExternalCapture -FilePath $gitExecutable -Arguments @(
      "-C", $repositoryRoot, "diff", "--name-only", "HEAD", "--"
    )
    # Stdout only. Git's "LF will be replaced by CRLF" notice is stderr
    # and must not be classified as an unexpected path.
    $changedPaths = @(Get-GitPathLines $changedText)
    $untrackedText = Invoke-ExternalCapture -FilePath $gitExecutable -Arguments @(
      "-C", $repositoryRoot, "ls-files", "--others", "--exclude-standard"
    )
    $untrackedPaths = @(Get-GitPathLines $untrackedText |
      Where-Object { $_ -notin $initialUntracked })
    $unexpectedPaths = @($changedPaths + $untrackedPaths | Sort-Object -Unique |
      Where-Object { -not (Test-AllowedReleasePath -Path $_) })
    if ($unexpectedPaths.Count -gt 0) {
      throw "Unexpected worktree changes were produced; nothing was committed:`n$($unexpectedPaths -join "`n")"
    }
    # Each render rewrites paper.pdf and paper.docx (they embed timestamps), so
    # they are only committed along with a real change
    $contentChanges = @($changedPaths + $untrackedPaths | Sort-Object -Unique |
      Where-Object { $_ -notin @("paper.pdf", "paper.docx") })
    if ($contentChanges.Count -eq 0) {
      Invoke-External -FilePath $gitExecutable -Arguments @(
        "-C", $repositoryRoot, "checkout", "--", "paper.pdf", "paper.docx"
      )
    }
    $newData = $changedPaths -contains "src/data/raw/rtci_crime_trends.csv"

    Invoke-External -FilePath $gitExecutable -Arguments @(
      "-C", $repositoryRoot, "add", "-A", "--",
      "src/data/raw", "paper.pdf", "paper.docx", "paper.md",
      "output/markdown/images"
    )
    $previousErrorActionPreference = $ErrorActionPreference
    try {
      $ErrorActionPreference = "Continue"
      & $gitExecutable -C $repositoryRoot diff --cached --quiet
      $cachedDiffExit = $LASTEXITCODE
    } finally {
      $ErrorActionPreference = $previousErrorActionPreference
    }
    $hasReleaseChanges = $cachedDiffExit -eq 1
    if ($cachedDiffExit -notin @(0, 1)) {
      throw "Unable to inspect the staged scheduled-release changes."
    }
    if ($hasReleaseChanges) {
      Invoke-External -FilePath $gitExecutable -Arguments @(
        "-C", $repositoryRoot, "diff", "--cached", "--check"
      )
      $commitMessage = "Refresh RTCI outputs $([DateTime]::Now.ToString('yyyy-MM-dd'))"
      Invoke-External -FilePath $gitExecutable -Arguments @(
        "-C", $repositoryRoot, "commit", "-m", $commitMessage
      )
      $releaseResult = if ($newData) { "updated with new RTCI data" } else { "paper updated (no new RTCI data)" }
    } else {
      Write-Host "The RTCI snapshot and rendered paper are unchanged; no release commit is needed."
      $releaseResult = "no update"
    }
  }

  Invoke-External -FilePath $gitExecutable -Arguments @(
    "-C", $repositoryRoot, "push", $Remote, "main"
  )
  Invoke-External -FilePath "powershell.exe" -Arguments @(
    "-NoProfile", "-ExecutionPolicy", "Bypass", "-File",
    (Join-Path $repositoryRoot "src\deploy_github_pages.ps1"),
    "-Remote", $Remote
  )
  Invoke-External -FilePath "powershell.exe" -Arguments @(
    "-NoProfile", "-ExecutionPolicy", "Bypass", "-File",
    (Join-Path $repositoryRoot "src\deploy_github_pages.ps1"),
    "-CheckOnly", "-Remote", $Remote
  )

  $finalCommit = Invoke-ExternalCapture -FilePath $gitExecutable -Arguments @(
    "-C", $repositoryRoot, "rev-parse", "HEAD"
  )
  Write-Host "Scheduled release completed at $([DateTime]::Now.ToString('s'))."
  Write-Host "Published main commit: $finalCommit"
} catch {
  # Record why in the log; the task itself only reports an exit code
  $releaseError = $_.Exception.Message
  Write-Host "Scheduled release FAILED at $([DateTime]::Now.ToString('s')): $releaseError"
  throw
} finally {
  if ($transcriptStarted) {
    Stop-Transcript | Out-Null
  }
  if ($null -ne $releaseLock) {
    $releaseLock.Dispose()
  }
  if (-not $PreflightOnly) {
    $releaseMailSent = $true
    try {
      # This run's part of the cumulative log
      $runLog = Join-Path $modelDirectory "scheduled-release-last-run.log"
      if (Test-Path -LiteralPath $logPath) {
        Get-Content -LiteralPath $logPath | Select-Object -Skip $logStartLine |
          Set-Content -LiteralPath $runLog -Encoding UTF8
      }
      $facts = @()
      try {
        $source = Get-Content -Raw (Join-Path $repositoryRoot "src\data\raw\source_metadata.json") | ConvertFrom-Json
        $model = Get-Content -Raw (Join-Path $modelDirectory "model_metadata.json") | ConvertFrom-Json
        $facts += "RTCI sample: $($source.files.crime_data.name), downloaded $($source.downloaded_at_utc) UTC"
        $facts += "Modeled: $($model.cities) cities, $('{0:N0}' -f $model.rows) city-month-offense rows"
      } catch {
        $facts += "(Could not read the data summary: $($_.Exception.Message))"
      }
      $commit = (& $gitExecutable -C $repositoryRoot log -1 --format="%h %s") -join ""
      if ($null -eq $releaseError -and $null -ne $releaseResult) {
        $subject = "CrimeDecomp weekly release: $releaseResult"
        $body = @("The weekly release on $env:COMPUTERNAME finished: $releaseResult.", "") + $facts +
          @("Main: $commit", "App: https://apwheele.github.io/CrimeDecomp/", "", "Log: $runLog")
        Send-ReleaseMail -Subject $subject -Body ($body -join "`n")
      } else {
        $reason = if ($null -ne $releaseError) { $releaseError } else { "it stopped without finishing" }
        $body = @("The weekly release on $env:COMPUTERNAME failed:", "", $reason, "") + $facts +
          @("Main: $commit", "", "This run's log is attached.")
        Send-ReleaseMail -Subject "CrimeDecomp weekly release FAILED" -Body ($body -join "`n") `
          -Attachments @($runLog)
      }
    } catch {
      $mailError = "Could not send the release email: $($_.Exception.Message)"
      Write-Warning $mailError
      try { Add-Content -LiteralPath $logPath -Value $mailError } catch { }
    }
  }
}
