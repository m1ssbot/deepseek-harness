$ErrorActionPreference = 'Stop'
$Repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$OfficialRemoteName = 'upstream'
$OfficialRemoteUrl = 'https://github.com/deepseek-ai/deepseek-harness.git'
# Writable home: your GitHub fork. Official is fetch-only; never push there.
$ForkRemoteName = 'origin'
$BuiltRevFile = Join-Path $PSScriptRoot 'built-at.rev'

function Get-Semver([string]$VersionText) {
  if ($VersionText -match '^v?(?<maj>\d+)\.(?<min>\d+)\.(?<pat>\d+)') {
    return @{
      Major = [int]$Matches['maj']
      Minor = [int]$Matches['min']
      Patch = [int]$Matches['pat']
      Text  = "$($Matches['maj']).$($Matches['min']).$($Matches['pat'])"
    }
  }
  return $null
}

function Compare-Semver([hashtable]$A, [hashtable]$B) {
  if ($A.Major -ne $B.Major) { return $A.Major.CompareTo($B.Major) }
  if ($A.Minor -ne $B.Minor) { return $A.Minor.CompareTo($B.Minor) }
  return $A.Patch.CompareTo($B.Patch)
}

function Get-RepoManifest {
  $pkgPath = Join-Path $Repo 'package.json'
  if (-not (Test-Path -LiteralPath $pkgPath)) { return $null }
  try {
    return (Get-Content -LiteralPath $pkgPath -Raw | ConvertFrom-Json)
  } catch {
    return $null
  }
}

function Test-NodeRangeSatisfied([string]$VersionText, [string]$RangeSpec) {
  $v = Get-Semver $VersionText
  if (-not $v) { return $false }
  if ([string]::IsNullOrWhiteSpace($RangeSpec)) { return $true }
  foreach ($branch in ($RangeSpec -split '\|\|')) {
    $expr = $branch.Trim()
    if ($expr -match '^\^(?<ver>\d+\.\d+\.\d+)$') {
      $min = Get-Semver $Matches['ver']
      if ($v.Major -eq $min.Major -and (Compare-Semver $v $min) -ge 0) { return $true }
    } elseif ($expr -match '^>=(?<ver>\d+\.\d+\.\d+)$') {
      $min = Get-Semver $Matches['ver']
      if ((Compare-Semver $v $min) -ge 0) { return $true }
    }
  }
  return $false
}

function Get-PreferredNodeVersion([string]$RangeSpec) {
  if ([string]::IsNullOrWhiteSpace($RangeSpec)) { return $null }
  foreach ($branch in ($RangeSpec -split '\|\|')) {
    $expr = $branch.Trim()
    if ($expr -match '^(\^|>=)(?<ver>\d+\.\d+\.\d+)$') {
      return $Matches['ver']
    }
  }
  return $null
}

function Refresh-NodeAndPnpmPath {
  $nvmNode = 'C:\nvm4w\nodejs'
  if (Test-Path -LiteralPath (Join-Path $nvmNode 'node.exe')) {
    $env:PATH = "$nvmNode;$env:PATH"
  }
  $nodeCmd = Get-Command node.exe -ErrorAction SilentlyContinue
  if ($nodeCmd) {
    $nodeDir = Split-Path -Parent $nodeCmd.Source
    $env:PATH = "$nodeDir;$env:PATH"
  }
  $pnpmShimDir = Join-Path $PSScriptRoot 'shims'
  if (Test-Path -LiteralPath (Join-Path $pnpmShimDir 'pnpm')) {
    $env:PATH = "$pnpmShimDir;$env:PATH"
  }
}

function Ensure-LaunchToolchain {
  # Dynamically read engines.node and packageManager from package.json so
  # upstream version bumps never break the shortcut.
  $manifest = Get-RepoManifest
  $nodeRange = $null
  $pkgMgr = $null
  if ($manifest) {
    if ($manifest.engines -and $manifest.engines.node) { $nodeRange = "$($manifest.engines.node)" }
    if ($manifest.packageManager) { $pkgMgr = "$($manifest.packageManager)" }
  }

  $nvmCmd = Get-Command nvm.exe -ErrorAction SilentlyContinue
  if ($nvmCmd -and $nodeRange) {
    $current = (& node.exe -v) 2>$null
    if (-not (Test-NodeRangeSatisfied "$current" $nodeRange)) {
      $wanted = Get-PreferredNodeVersion $nodeRange
      if ($wanted) {
        Write-Host "Node $current does not satisfy engines.node ($nodeRange); switching to $wanted via nvm..." -ForegroundColor Yellow
        $previousEap = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
          & $nvmCmd.Source install $wanted 2>&1 | Out-Null
          & $nvmCmd.Source use $wanted 2>&1 | Out-Null
        } finally {
          $ErrorActionPreference = $previousEap
        }
      }
    }
  }

  Refresh-NodeAndPnpmPath

  $pnpmCmd = Get-Command pnpm.cmd -ErrorAction SilentlyContinue
  if (-not $pnpmCmd) { $pnpmCmd = Get-Command pnpm -ErrorAction SilentlyContinue }
  if (-not $pnpmCmd) {
    $corepack = Get-Command corepack.cmd -ErrorAction SilentlyContinue
    if ($corepack) {
      Write-Host 'Enabling corepack to provide pnpm...' -ForegroundColor Yellow
      $previousEap = $ErrorActionPreference
      $ErrorActionPreference = 'Continue'
      try {
        & $corepack.Source enable 2>&1 | Out-Null
        if ($pkgMgr -and $pkgMgr -match '^pnpm@') {
          & $corepack.Source prepare $pkgMgr --activate 2>&1 | Out-Null
        }
      } finally {
        $ErrorActionPreference = $previousEap
      }
      Refresh-NodeAndPnpmPath
    }
  }
}

function Configure-NativeBuildEnv {
  # Upstream `build:artifacts` runs `build:native-cua` (`dotnet publish`) on Windows.
  # Machines without a .NET SDK (only runtime or none) fail that gate unless skipped.
  if ($env:DSH_SKIP_CUA_HELPER_BUILD) { return }
  $hasDotnetSdk = $false
  $dotnetCmd = Get-Command dotnet.exe -ErrorAction SilentlyContinue
  if ($dotnetCmd) {
    $previousEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
      $sdks = @(
        & $dotnetCmd.Source --list-sdks 2>$null |
          ForEach-Object { "$_".Trim() } |
          Where-Object { $_ }
      )
      if ($LASTEXITCODE -eq 0 -and $sdks.Count -gt 0) {
        $hasDotnetSdk = $true
      }
    } finally {
      $ErrorActionPreference = $previousEap
    }
  }
  if (-not $hasDotnetSdk) {
    $env:DSH_SKIP_CUA_HELPER_BUILD = '1'
    Write-Host 'No .NET SDK detected; setting DSH_SKIP_CUA_HELPER_BUILD=1 so build:artifacts skips the Windows Computer Use helper.' -ForegroundColor Yellow
  }
}

Ensure-LaunchToolchain
Configure-NativeBuildEnv
# Node's fetch does not use HTTP_PROXY. Electron's download then fails and the
# shortcut stops before any window appears. Prefer the mirror, and tell
# @electron/get to use the existing local proxy when one is set.
if (-not $env:ELECTRON_MIRROR) {
  $env:ELECTRON_MIRROR = 'https://npmmirror.com/mirrors/electron/'
}
$env:ELECTRON_GET_USE_PROXY = '1'
if ($env:HTTPS_PROXY -and -not $env:GLOBAL_AGENT_HTTPS_PROXY) {
  $env:GLOBAL_AGENT_HTTPS_PROXY = $env:HTTPS_PROXY
}
if ($env:HTTP_PROXY -and -not $env:GLOBAL_AGENT_HTTP_PROXY) {
  $env:GLOBAL_AGENT_HTTP_PROXY = $env:HTTP_PROXY
}
# The workspace tsdown default entry also matches the private root package
# `@deepseek-ai/dsh-root`, which has no sources. Keep tiny placeholders so a
# host rebuild does not fail before the desktop opens.
$RootTypesDir = Join-Path $Repo 'lib\types'
$RootTypeStubs = @(
  (Join-Path $RootTypesDir 'index.js')
  (Join-Path $RootTypesDir 'startup.js')
)
if (-not (Test-Path -LiteralPath $RootTypesDir)) {
  New-Item -ItemType Directory -Path $RootTypesDir -Force | Out-Null
}
foreach ($stub in $RootTypeStubs) {
  if (-not (Test-Path -LiteralPath $stub)) {
    Set-Content -LiteralPath $stub -Value '// workspace root placeholder for tsdown default entry' -Encoding ascii
  }
}
Remove-Item Env:LEFTHOOK_VERBOSE -ErrorAction SilentlyContinue
# Host, client, and Electron shell artifacts required by `pnpm run start:desktop`.
# `start` uses --skip-build and imports official-bundles from lib/, so that probe
# must be present or the shortcut picks start and fails before Electron opens.
$ArtifactProbes = @(
  (Join-Path $Repo 'packages\client\ui-renderer\lib\client.js')
  (Join-Path $Repo 'packages\llm\llm\lib\typert.host.js')
  (Join-Path $Repo 'packages\api\session-controller\lib\client.js')
  (Join-Path $Repo 'packages\api\remotes\lib\client.js')
  (Join-Path $Repo 'packages\util\official-bundles\lib\index.js')
  (Join-Path $Repo 'apps\desktop\lib\main.js')
  (Join-Path $Repo 'apps\desktop-host\lib\index.js')
)

function Show-Error([string]$Message) {
  Write-Host $Message -ForegroundColor Red
  if ($env:DSH_LAUNCH_NO_UI -eq '1') { return }
  Add-Type -AssemblyName PresentationFramework
  [System.Windows.MessageBox]::Show($Message, 'DeepSeek Harness') | Out-Null
}

function Wait-ForClose([string]$Prompt = 'Press Enter to close') {
  if ($env:DSH_LAUNCH_NO_UI -eq '1') { return }
  Read-Host $Prompt
}

function Invoke-Git {
  param(
    [Parameter(Mandatory = $true)]
    [string[]]$GitArgs,
    [switch]$AllowFail
  )
  # git writes progress to stderr; with $ErrorActionPreference=Stop that becomes a
  # terminating error under Windows PowerShell 5.x when stderr is redirected.
  $previousEap = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try {
    $output = & git -C $Repo @GitArgs 2>&1
    $code = $LASTEXITCODE
  } finally {
    $ErrorActionPreference = $previousEap
  }
  if ($code -ne 0 -and -not $AllowFail) {
    $text = ($output | ForEach-Object { "$_" } | Out-String).Trim()
    throw "git $($GitArgs -join ' ') failed (exit $code)`n$text"
  }
  return @{
    ExitCode = $code
    Output   = $output
  }
}

function Get-GitText {
  param([hashtable]$Result)
  return (($Result.Output | ForEach-Object { "$_" }) -join "`n").Trim()
}

function Ensure-OfficialAndForkRemotes {
  $remoteNames = @(
    (Invoke-Git -GitArgs @('remote')).Output |
      ForEach-Object { "$_".Trim() } |
      Where-Object { $_ }
  )

  if ($remoteNames -notcontains $OfficialRemoteName) {
    Write-Host "Adding official remote '$OfficialRemoteName' -> $OfficialRemoteUrl"
    Invoke-Git -GitArgs @('remote', 'add', $OfficialRemoteName, $OfficialRemoteUrl) | Out-Null
  } else {
    $currentUrl = Get-GitText (Invoke-Git -GitArgs @('remote', 'get-url', $OfficialRemoteName))
    if ($currentUrl -ne $OfficialRemoteUrl) {
      Write-Host "Updating '$OfficialRemoteName' URL: $currentUrl -> $OfficialRemoteUrl"
      Invoke-Git -GitArgs @('remote', 'set-url', $OfficialRemoteName, $OfficialRemoteUrl) | Out-Null
    }
  }

  # Refuse accidental pushes to the official remote (no write access anyway).
  $officialPush = Get-GitText (Invoke-Git -GitArgs @('remote', 'get-url', '--push', $OfficialRemoteName) -AllowFail)
  if ($officialPush -ne 'no_push') {
    Invoke-Git -GitArgs @('remote', 'set-url', '--push', $OfficialRemoteName, 'no_push') | Out-Null
  }

  if ($remoteNames -notcontains $ForkRemoteName) {
    throw @"
Missing fork remote '$ForkRemoteName'.
Add your GitHub fork, e.g.:
  git remote add origin https://github.com/<you>/deepseek-harness.git
Then re-run this launcher.
"@
  }

  $forkUrl = Get-GitText (Invoke-Git -GitArgs @('remote', 'get-url', $ForkRemoteName))
  if ($forkUrl -match 'github\.com[/:]deepseek-ai/deepseek-harness(\.git)?$') {
    throw @"
Remote '$ForkRemoteName' points at the official repo:
  $forkUrl
Point origin at YOUR fork (you have no write access to deepseek-ai), e.g.:
  git remote set-url origin https://github.com/<you>/deepseek-harness.git
"@
  }

  return $forkUrl
}

function Get-OfficialDefaultBranchInfo {
  $headResult = Invoke-Git -GitArgs @('symbolic-ref', "refs/remotes/$OfficialRemoteName/HEAD") -AllowFail
  $defaultRef = Get-GitText $headResult
  if ($headResult.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($defaultRef)) {
    Write-Host "Remote HEAD not set; resolving default branch for '$OfficialRemoteName'..."
    Invoke-Git -GitArgs @('remote', 'set-head', $OfficialRemoteName, '-a') | Out-Null
    $defaultRef = Get-GitText (Invoke-Git -GitArgs @('symbolic-ref', "refs/remotes/$OfficialRemoteName/HEAD"))
  }

  if ($defaultRef -notmatch "refs/remotes/$([regex]::Escape($OfficialRemoteName))/(?<branch>.+)$") {
    throw "Could not resolve official default branch from $defaultRef"
  }

  $defaultBranch = $Matches['branch']
  $officialRef = "$OfficialRemoteName/$defaultBranch"
  $officialHead = Get-GitText (Invoke-Git -GitArgs @('rev-parse', $officialRef))
  $officialShort = Get-GitText (Invoke-Git -GitArgs @('rev-parse', '--short', $officialRef))
  return @{
    DefaultBranch = $defaultBranch
    OfficialRef   = $officialRef
    OfficialHead  = $officialHead
    OfficialShort = $officialShort
  }
}

function Copy-LocalDir {
  param(
    [Parameter(Mandatory = $true)][string]$From,
    [Parameter(Mandatory = $true)][string]$To
  )
  if (-not (Test-Path -LiteralPath $From)) { return }
  New-Item -ItemType Directory -Path $To -Force | Out-Null
  $previousEap = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try {
    # /XJ and /XD node_modules skip the symlink cycles under stale-quarantine.
    # /XF *.log avoids the open launch log, which otherwise fails the restore.
    # /E copies subdirs including empty; /NFL /NDL /NJH /NJS keep the console quiet.
    & robocopy $From $To /E /COPY:DAT /XJ /XD node_modules /XF *.log /R:1 /W:1 /NFL /NDL /NJH /NJS /NP | Out-Null
    $code = $LASTEXITCODE
  } finally {
    $ErrorActionPreference = $previousEap
  }
  # robocopy: 0-7 are success; 8+ is failure.
  if ($code -ge 8) {
    throw "Failed to copy .local ($From -> $To); robocopy exit $code"
  }
}

function Save-LocalDir {
  $localDir = Join-Path $Repo '.local'
  $backup = Join-Path $env:TEMP ('dsh-local-preserve-' + [guid]::NewGuid().ToString('N'))
  if (Test-Path -LiteralPath $localDir) {
    Write-Host 'Preserving .local/ across official sync...'
    Copy-LocalDir -From $localDir -To $backup
  }
  return $backup
}

function Restore-LocalDir {
  param([string]$Backup)
  $localDir = Join-Path $Repo '.local'
  if (-not $Backup -or -not (Test-Path -LiteralPath $Backup)) { return }
  Write-Host 'Restoring .local/ after official sync...'
  Copy-LocalDir -From $Backup -To $localDir
  Remove-Item -LiteralPath $Backup -Recurse -Force -ErrorAction SilentlyContinue
}

function Ensure-LaunchForkMaster {
  # Checkout fork master, merge official, keep tracked .local/.
  param([hashtable]$OfficialInfo)

  $defaultBranch = $OfficialInfo.DefaultBranch
  $officialRef = $OfficialInfo.OfficialRef
  $officialShort = $OfficialInfo.OfficialShort
  $forkMasterRef = "$ForkRemoteName/$defaultBranch"

  $localBackup = Save-LocalDir
  try {
    # Recover from any interrupted merge/rebase/cherry-pick left by a prior killed launch.
    if (Test-Path -LiteralPath (Join-Path $Repo '.git\MERGE_HEAD')) {
      Write-Host 'Detected an unfinished git merge; resolving or aborting before sync...' -ForegroundColor Yellow
      Resolve-LaunchMergeConflicts
      $leftover = @(
        (Invoke-Git -GitArgs @('diff', '--name-only', '--diff-filter=U') -AllowFail).Output |
          ForEach-Object { "$_".Trim() } |
          Where-Object { $_ }
      )
      if ($leftover.Count -gt 0) {
        Invoke-Git -GitArgs @('merge', '--abort') -AllowFail | Out-Null
      } else {
        $prevLh = $env:LEFTHOOK
        $env:LEFTHOOK = '0'
        try {
          Invoke-Git -GitArgs @('commit', '--no-edit') -AllowFail | Out-Null
        } finally {
          if ($null -eq $prevLh) { Remove-Item Env:LEFTHOOK -ErrorAction SilentlyContinue } else { $env:LEFTHOOK = $prevLh }
        }
      }
    }
    if ((Test-Path -LiteralPath (Join-Path $Repo '.git\rebase-merge')) -or (Test-Path -LiteralPath (Join-Path $Repo '.git\rebase-apply'))) {
      Write-Host 'Detected an unfinished git rebase; aborting before sync...' -ForegroundColor Yellow
      Invoke-Git -GitArgs @('rebase', '--abort') -AllowFail | Out-Null
    }
    if (Test-Path -LiteralPath (Join-Path $Repo '.git\CHERRY_PICK_HEAD')) {
      Write-Host 'Detected an unfinished git cherry-pick; aborting before sync...' -ForegroundColor Yellow
      Invoke-Git -GitArgs @('cherry-pick', '--abort') -AllowFail | Out-Null
    }

    $current = Get-GitText (Invoke-Git -GitArgs @('branch', '--show-current') -AllowFail)
    $localMaster = Invoke-Git -GitArgs @('show-ref', '--verify', '--quiet', "refs/heads/$defaultBranch") -AllowFail

    if ($current -eq $defaultBranch) {
      Write-Host "Already on launch branch '$defaultBranch'."
    } elseif ($localMaster.ExitCode -eq 0) {
      Write-Host "Checking out launch branch '$defaultBranch' (leaving other branches untouched)..."
      Invoke-Git -GitArgs @('switch', $defaultBranch) | Out-Null
    } else {
      Write-Host "Creating local '$defaultBranch' from $officialRef..."
      Invoke-Git -GitArgs @('switch', '-c', $defaultBranch, $officialRef) | Out-Null
    }

    $workBranch = Get-GitText (Invoke-Git -GitArgs @('branch', '--show-current'))
    if ($workBranch -ne $defaultBranch) {
      throw "Expected to be on '$defaultBranch' but current branch is '$workBranch'."
    }

    Invoke-Git -GitArgs @('branch', '--set-upstream-to', $forkMasterRef, $defaultBranch) -AllowFail | Out-Null

    $behindText = Get-GitText (Invoke-Git -GitArgs @('rev-list', '--count', "HEAD..$officialRef") -AllowFail)
    $behind = 0
    if ($behindText -match '^\d+$') { $behind = [int]$behindText }

    # Skip lefthook for launch sync: pre-merge-commit / pre-push can take many
    # minutes or fail for unrelated docs checks and used to abort the shortcut.
    $previousLefthook = $env:LEFTHOOK
    $env:LEFTHOOK = '0'
    try {
      if ($behind -gt 0) {
        Write-Host "Merging official $officialRef @ $officialShort into '$defaultBranch' ($behind commit(s))..."
        $merge = Invoke-Git -GitArgs @('merge', '--no-edit', $officialRef) -AllowFail
        if ($merge.ExitCode -ne 0) {
          Resolve-LaunchMergeConflicts
          $stillConflicted = @(
            (Invoke-Git -GitArgs @('diff', '--name-only', '--diff-filter=U') -AllowFail).Output |
              ForEach-Object { "$_".Trim() } |
              Where-Object { $_ }
          )
          if ($stillConflicted.Count -gt 0) {
            Write-Host 'Merge still has conflicts; aborting merge and launching the current tree.' -ForegroundColor Yellow
            Write-Host ($stillConflicted -join "`n")
            Invoke-Git -GitArgs @('merge', '--abort') -AllowFail | Out-Null
          } else {
            Invoke-Git -GitArgs @('commit', '--no-edit') -AllowFail | Out-Null
          }
        }
      } else {
        Write-Host "Launch branch already contains official @ $officialShort"
      }

      $workShort = Get-GitText (Invoke-Git -GitArgs @('rev-parse', '--short', 'HEAD'))
      Write-Host "Launch: $workBranch @ $workShort (fork $ForkRemoteName/$defaultBranch + official $officialShort)"

      Write-Host "Pushing '$defaultBranch' to fork '$ForkRemoteName' (no force; keeps .local/)..."
      $push = Invoke-Git -GitArgs @('push', '-u', $ForkRemoteName, "HEAD:refs/heads/$defaultBranch") -AllowFail
      if ($push.ExitCode -ne 0) {
        Write-Host 'Push failed; the desktop will still launch.' -ForegroundColor Yellow
        Write-Host (Get-GitText $push)
      }
    } finally {
      if ($null -eq $previousLefthook) {
        Remove-Item Env:LEFTHOOK -ErrorAction SilentlyContinue
      } else {
        $env:LEFTHOOK = $previousLefthook
      }
    }
  } finally {
    Restore-LocalDir -Backup $localBackup
  }
}

function Resolve-LaunchMergeConflicts {
  # Keep fork-local .local ignore rules and take upstream for everything else that
  # blocks a launch sync. Unresolved leftovers abort the merge and still launch.
  $conflicts = @(
    (Invoke-Git -GitArgs @('diff', '--name-only', '--diff-filter=U') -AllowFail).Output |
      ForEach-Object { "$_".Trim() } |
      Where-Object { $_ }
  )
  if ($conflicts.Count -eq 0) { return }

  foreach ($path in $conflicts) {
    if ($path -eq '.gitignore') {
      Write-Host 'Resolving .gitignore launch conflict (keep fork .local rules + upstream extras)...'
      $ours = Get-GitText (Invoke-Git -GitArgs @('show', ':2:.gitignore') -AllowFail)
      $theirs = Get-GitText (Invoke-Git -GitArgs @('show', ':3:.gitignore') -AllowFail)
      $lines = New-Object System.Collections.Generic.List[string]
      $seen = @{}
      foreach ($block in @($ours, $theirs)) {
        foreach ($raw in ($block -split "`n")) {
          $line = "$raw".TrimEnd("`r")
          if ($line -match '^(<<<<<<<|=======|>>>>>>>)') { continue }
          if ($seen.ContainsKey($line)) { continue }
          $seen[$line] = $true
          [void]$lines.Add($line)
        }
      }
      $text = ($lines -join "`n")
      if (-not $text.EndsWith("`n")) { $text += "`n" }
      [System.IO.File]::WriteAllText((Join-Path $Repo '.gitignore'), $text, [System.Text.UTF8Encoding]::new($false))
      Invoke-Git -GitArgs @('add', '--', '.gitignore') | Out-Null
      continue
    }

    # For other launch-blocking conflicts, prefer upstream so desktop can open.
    Write-Host "Taking upstream version for conflict: $path" -ForegroundColor Yellow
    Invoke-Git -GitArgs @('checkout', '--theirs', '--', $path) -AllowFail | Out-Null
    Invoke-Git -GitArgs @('add', '--', $path) -AllowFail | Out-Null
  }
}

function Sync-OfficialToForkAndPrepareWorkBranch {
  if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
    throw 'git not found. Install Git for Windows first.'
  }

  $inside = Get-GitText (Invoke-Git -GitArgs @('rev-parse', '--is-inside-work-tree'))
  if ($inside -ne 'true') {
    throw "Not a git repository:`n$Repo"
  }

  $forkUrl = Ensure-OfficialAndForkRemotes
  Write-Host "Official: $OfficialRemoteName ($OfficialRemoteUrl) [fetch-only]"
  Write-Host "Fork:     $ForkRemoteName ($forkUrl) [master sync + launch]"
  Write-Host 'Launch:   fork master (not local/dev)'

  Write-Host "Fetching official '$OfficialRemoteName' and fork '$ForkRemoteName'..."
  # Transient SSL / proxy failures are common on this machine; never block launch.
  $env:GIT_HTTP_LOW_SPEED_LIMIT = '1000'
  $env:GIT_HTTP_LOW_SPEED_TIME = '20'
  $fetchOfficial = Invoke-Git -GitArgs @('fetch', $OfficialRemoteName, '--prune') -AllowFail
  if ($fetchOfficial.ExitCode -ne 0) {
    Write-Host "Official fetch failed; continuing with the last known $OfficialRemoteName refs." -ForegroundColor Yellow
    Write-Host (Get-GitText $fetchOfficial)
  }
  Invoke-Git -GitArgs @('fetch', $ForkRemoteName, '--prune') -AllowFail | Out-Null

  $officialInfo = Get-OfficialDefaultBranchInfo
  Ensure-LaunchForkMaster -OfficialInfo $officialInfo
}

function Test-ArtifactProbes {
  foreach ($probe in $ArtifactProbes) {
    if (-not (Test-Path -LiteralPath $probe)) { return $false }
  }
  return $true
}

function Invoke-Pnpm {
  param(
    [Parameter(Mandatory = $true)]$PnpmCommand,
    [Parameter(Mandatory = $true)][string[]]$PnpmArgs
  )
  # Stream output directly to the console via Start-Process so long builds show
  # live progress without PowerShell 5.x turning stderr warnings into RemoteException.
  $pnpmExe = $PnpmCommand.Source
  if ($PnpmCommand.Name -notmatch '\.cmd$') {
    $cmd = Get-Command pnpm.cmd -ErrorAction SilentlyContinue
    if ($cmd) { $pnpmExe = $cmd.Source }
  }
  $quotedArgs = @(
    foreach ($arg in $PnpmArgs) {
      if ($arg -match '\s') { "`"$arg`"" } else { $arg }
    }
  )
  $proc = Start-Process -FilePath $pnpmExe -ArgumentList $quotedArgs -NoNewWindow -Wait -PassThru
  return $proc.ExitCode
}

function Test-OfficialDesktopReady {
  param([Parameter(Mandatory = $true)][string]$Head)
  if (-not (Test-ArtifactProbes)) { return $false }
  if (-not (Test-Path -LiteralPath $BuiltRevFile)) { return $false }
  $recorded = (Get-Content -LiteralPath $BuiltRevFile -Raw).Trim()
  return $recorded -eq $Head
}

function Invoke-OfficialDesktop {
  param(
    [Parameter(Mandatory = $true)]$PnpmCommand,
    [Parameter(Mandatory = $true)][string]$ScriptName
  )
  # Renderer DevTools stay on unless the environment explicitly disables them.
  if (-not $env:DSH_DESKTOP_OPEN_DEVTOOLS) {
    $env:DSH_DESKTOP_OPEN_DEVTOOLS = '1'
  }
  $pnpmExe = $PnpmCommand.Source
  if ($PnpmCommand.Name -notmatch '\.cmd$') {
    $cmd = Get-Command pnpm.cmd -ErrorAction SilentlyContinue
    if ($cmd) { $pnpmExe = $cmd.Source }
  }
  Write-Host "Launching official Electron desktop: pnpm run $ScriptName"
  Write-Host 'Close this window or press Ctrl+C to stop the desktop app.'
  # A function that calls a native program also returns that program's stdout.
  # Start-Process keeps the exit code separate and still writes to this console.
  $proc = Start-Process -FilePath $pnpmExe -ArgumentList @('run', '--dir', $Repo, $ScriptName) -NoNewWindow -Wait -PassThru
  return $proc.ExitCode
}

function Remove-BrokenWorkspaceLinks {
  $modules = Join-Path $Repo 'node_modules\.pnpm\node_modules'
  if (-not (Test-Path -LiteralPath $modules)) { return }
  $node = Get-Command node.exe -ErrorAction SilentlyContinue
  if (-not $node) { return }
  # pnpm install leaves symlinks to packages the merge deleted. Desktop project
  # prep calls realpath on every hoist link and stops on the first dangling one.
  $cleaner = @'
import fs from "node:fs"
import path from "node:path"
const root = process.argv[2]
let removed = 0
function walk(dir, depth) {
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    const full = path.join(dir, entry.name)
    if (entry.isSymbolicLink()) {
      let real
      try { real = fs.realpathSync(full) } catch (error) {
        if (error && error.code === "ENOENT") real = ""
        else throw error
      }
      if (real === "" || !fs.existsSync(path.join(real, "package.json"))) {
        fs.unlinkSync(full)
        removed += 1
        console.log("removed stale link " + path.relative(root, full))
      }
      continue
    }
    if (entry.isDirectory() && entry.name.startsWith("@") && depth < 2) walk(full, depth + 1)
  }
}
walk(root, 0)
console.log("broken links removed: " + removed)
'@
  $cleanerPath = Join-Path $env:TEMP 'dsh-remove-broken-links.mjs'
  Set-Content -LiteralPath $cleanerPath -Value $cleaner -Encoding utf8
  & $node.Source $cleanerPath $modules
}

if (-not (Test-Path (Join-Path $Repo 'package.json'))) {
  Show-Error "Source repo not found:`n$Repo"
  exit 1
}

$pnpm = Get-Command pnpm.cmd -ErrorAction SilentlyContinue
if (-not $pnpm) { $pnpm = Get-Command pnpm -ErrorAction SilentlyContinue }
if (-not $pnpm) {
  Show-Error 'pnpm not found. Enable corepack or install pnpm first.'
  exit 1
}
Write-Host 'Starting official DeepSeek Harness desktop...'
Write-Host "Repo: $Repo"
Write-Host 'App:  Electron shell (pnpm run dev:desktop / start:desktop)'
Write-Host 'Sync: merge official into fork master (no force-push, no reset --hard). Launch that master.'
Write-Host '.local/ is git-tracked on the fork and copied back after checkout so launch files survive.'
Write-Host ''

# Machine/user OPENSSL_CONF may point at a missing file (e.g. Postgres etc
# without openssl.cnf). Git for Windows (OpenSSL backend) then fails TLS.
# Prefer fixing the file on disk; only clear the process env as a last resort.
if ($env:OPENSSL_CONF -and -not (Test-Path -LiteralPath $env:OPENSSL_CONF)) {
  Write-Host "Clearing invalid OPENSSL_CONF (missing file): $($env:OPENSSL_CONF)" -ForegroundColor Yellow
  Remove-Item Env:OPENSSL_CONF
}

try {
  Sync-OfficialToForkAndPrepareWorkBranch
} catch {
  # Network / SSL / hook failures must not block opening the local desktop.
  Write-Host ''
  Write-Host "Official sync skipped; launching the current tree instead." -ForegroundColor Yellow
  Write-Host $_.Exception.Message -ForegroundColor Yellow
}

# Re-check Node/pnpm and native build flags after sync in case upstream bumped engines.
Ensure-LaunchToolchain
Configure-NativeBuildEnv
$pnpm = Get-Command pnpm.cmd -ErrorAction SilentlyContinue
if (-not $pnpm) { $pnpm = Get-Command pnpm -ErrorAction SilentlyContinue }
if (-not $pnpm) {
  Show-Error 'pnpm not found after toolchain check. Enable corepack or install pnpm first.'
  exit 1
}

Write-Host ''
Write-Host 'Installing / refreshing dependencies (pnpm install)...'
$installCode = Invoke-Pnpm -PnpmCommand $pnpm -PnpmArgs @('install', '--dir', $Repo)
if ($installCode -ne 0) {
  $msg = "pnpm install failed with exit code $installCode."
  Write-Host $msg -ForegroundColor Red
  Show-Error $msg
  Write-Host ''
  Wait-ForClose
  exit $installCode
}

Remove-BrokenWorkspaceLinks

$head = Get-GitText (Invoke-Git -GitArgs @('rev-parse', 'HEAD'))
$short = Get-GitText (Invoke-Git -GitArgs @('rev-parse', '--short', 'HEAD'))
# Never run start:desktop (--skip-build) against a different HEAD than built-at.rev.
# After official sync the probe files can still exist while imports/modules drift,
# which previously opened a broken desktop or failed with ERR_MODULE_NOT_FOUND.
if (-not (Test-OfficialDesktopReady -Head $head)) {
  Write-Host "Desktop artifacts are missing or stale for HEAD $short; running pnpm run build:artifacts..."
  Write-Host 'The first launch after a sync builds the Electron shell and can take several minutes.'
  $buildCode = Invoke-Pnpm -PnpmCommand $pnpm -PnpmArgs @('run', '--dir', $Repo, 'build:artifacts')
  if ($buildCode -ne 0) {
    $msg = "pnpm run build:artifacts failed with exit code $buildCode."
    Write-Host $msg -ForegroundColor Red
    Show-Error $msg
    Write-Host ''
    Wait-ForClose
    exit $buildCode
  }
  if (-not (Test-ArtifactProbes)) {
    $msg = "build:artifacts finished but desktop probe files are still missing."
    Write-Host $msg -ForegroundColor Red
    Show-Error $msg
    Write-Host ''
    Wait-ForClose
    exit 1
  }
  Set-Content -LiteralPath $BuiltRevFile -Value $head -Encoding ascii
  Write-Host "Recorded desktop build stamp for $short"
} else {
  Write-Host "Official desktop artifacts match HEAD $short; launching without a full rebuild."
}

Write-Host ''
$code = Invoke-OfficialDesktop -PnpmCommand $pnpm -ScriptName 'start:desktop'
if ($null -eq $code) { $code = 1 }
if ($code -ne 0) {
  # Rebuild once more, then retry start. Avoid `dev:desktop` here: its import graph
  # resolves package.json "main" (lib/) before it can schedule build:artifacts.
  Write-Host "pnpm run start:desktop exited $code; rebuilding artifacts and retrying." -ForegroundColor Yellow
  $buildCode = Invoke-Pnpm -PnpmCommand $pnpm -PnpmArgs @('run', '--dir', $Repo, 'build:artifacts')
  if ($buildCode -ne 0) {
    $msg = "pnpm run build:artifacts failed with exit code $buildCode after start failure."
    Write-Host $msg -ForegroundColor Red
    Show-Error $msg
    Write-Host ''
    Wait-ForClose
    exit $buildCode
  }
  Set-Content -LiteralPath $BuiltRevFile -Value $head -Encoding ascii
  $code = Invoke-OfficialDesktop -PnpmCommand $pnpm -ScriptName 'start:desktop'
  if ($null -eq $code) { $code = 1 }
}
if ($code -ne 0) {
  $msg = "pnpm run start:desktop failed with exit code $code."
  Write-Host $msg -ForegroundColor Red
  Show-Error $msg
  Write-Host ''
  Wait-ForClose
  exit $code
}
exit 0
