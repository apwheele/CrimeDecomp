# Split Windows PowerShell native-command output.
#
# With $ErrorActionPreference = Stop, redirecting stderr (2>&1) turns each
# stderr line into an ErrorRecord. Git's exit code is still the success
# signal. Callers that parse paths or commit hashes must see stdout only:
# an autocrlf notice is not a file.

function Split-NativeCommandOutput {
  param($Output)

  $stdout = New-Object System.Collections.Generic.List[string]
  $stderr = New-Object System.Collections.Generic.List[string]
  if ($null -ne $Output) {
    foreach ($item in @($Output)) {
      if ($null -eq $item) {
        continue
      }
      if ($item -is [System.Management.Automation.ErrorRecord]) {
        $stderr.Add($item.ToString())
      } else {
        $stdout.Add([string]$item)
      }
    }
  }

  [pscustomobject]@{
    Stdout = ([string]::Join([Environment]::NewLine, $stdout.ToArray())).Trim()
    Stderr = ([string]::Join([Environment]::NewLine, $stderr.ToArray())).Trim()
  }
}

function Get-GitPathLines {
  param([string]$Text)

  if ([string]::IsNullOrWhiteSpace($Text)) {
    return @()
  }
  return @($Text -split "`r?`n" | Where-Object {
      $_ -and $_ -notmatch '^(?i)(?:warning|error|fatal):'
    })
}

# porcelain v1 is "XY path" (the third character is a space). A Git
# warning does not have that shape, so it cannot become a path.
function Get-GitPorcelainPaths {
  param([string]$Text)

  if ([string]::IsNullOrWhiteSpace($Text)) {
    return @()
  }
  return @($Text -split "`r?`n" | Where-Object {
      $_ -and $_.Length -ge 4 -and $_[2] -eq ' '
    } | ForEach-Object { $_.Substring(3) })
}
