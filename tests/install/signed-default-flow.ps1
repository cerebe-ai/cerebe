# Signed default-flow smoke test (no CEREBE_INSTALL_DIR, CI, or CEREBE_SKIP_REPO).
# Pinned to v9.32.0, the first stable signed release carrying
# dark-factory#14707 (unadopted-repo doctor advisory fix) and #14711.
# Verifies real cosign + slsa-verifier checks, $HOME-only `cerebe setup --scope home`,
# `cerebe doctor` inside an unadopted repo and outside any repo, and zero repo mutation.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$version = '9.32.0'
$installer = [IO.Path]::GetFullPath("$PSScriptRoot/../../install.ps1")
$work = Join-Path ([IO.Path]::GetTempPath()) ('cerebe-signed-default-' + [guid]::NewGuid())
$homeDir = Join-Path $work 'home'
$localAppData = Join-Path $homeDir 'AppData\Local'
$appData = Join-Path $homeDir 'AppData\Roaming'
$xdgConfig = Join-Path $homeDir '.config'
$xdgData = Join-Path $homeDir '.local\share'
$xdgCache = Join-Path $homeDir '.cache'
$tmpDir = Join-Path $work 'tmp'
$repo = Join-Path $work 'repo'
$outside = Join-Path $work 'outside'
$releasePath = Join-Path $work 'release.json'
$hostExe = (Get-Process -Id $PID).Path

$envKeys = @(
    'CI', 'CEREBE_INSTALL_DIR', 'CEREBE_SKIP_REPO', 'CEREBE_BIN', 'CEREBE_VERSION', 'CEREBE_RELEASE_JSON',
    'GH_TOKEN', 'GITHUB_TOKEN',
    'USERPROFILE', 'HOME', 'HOMEDRIVE', 'HOMEPATH',
    'LOCALAPPDATA', 'APPDATA', 'XDG_CONFIG_HOME', 'XDG_DATA_HOME', 'XDG_CACHE_HOME',
    'TEMP', 'TMP', 'PATH'
)
$saved = @{}
foreach ($key in $envKeys) { $saved[$key] = [Environment]::GetEnvironmentVariable($key, 'Process') }
$userPath = [Environment]::GetEnvironmentVariable('Path', 'User')

function Invoke-GitChecked([string[]]$GitArgs) {
    $ErrorActionPreference = 'Continue'
    $out = & git -C $repo @GitArgs 2>&1
    $code = $LASTEXITCODE
    $ErrorActionPreference = 'Stop'
    if ($code -ne 0) {
        throw "git $($GitArgs -join ' ') failed (exit $code): $($out -join "`n")"
    }
    return ($out | ForEach-Object { [string]$_ }) -join "`n"
}

function Get-RepoSnapshot {
    $repoRoot = [IO.Path]::GetFullPath($repo).TrimEnd('\', '/')
    $tree = @(Get-ChildItem -LiteralPath $repo -Recurse -Force | Where-Object {
        $rel = $_.FullName.Substring($repoRoot.Length).TrimStart('\', '/')
        $rel -ne '.git' -and !$rel.StartsWith('.git\', [StringComparison]::OrdinalIgnoreCase) -and !$rel.StartsWith('.git/', [StringComparison]::OrdinalIgnoreCase)
    } | ForEach-Object {
        $_.FullName.Substring($repoRoot.Length).TrimStart('\', '/') -replace '\\', '/'
    } | Sort-Object)
    $hooksDir = Join-Path $repo '.git\hooks'
    $hooksRoot = [IO.Path]::GetFullPath($hooksDir).TrimEnd('\', '/')
    $hooks = if (Test-Path -LiteralPath $hooksDir -PathType Container) {
        @(Get-ChildItem -LiteralPath $hooksDir -Recurse -Force | ForEach-Object {
            $rel = $_.FullName.Substring($hooksRoot.Length).TrimStart('\', '/') -replace '\\', '/'
            if ($_.PSIsContainer) {
                "dir`t$rel"
            } else {
                $h = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash
                "file`t$rel`t$h"
            }
        } | Sort-Object)
    } else { @() }
    $gitConfigPath = Join-Path $repo '.git\config'
    $gitConfigSha = if (Test-Path -LiteralPath $gitConfigPath -PathType Leaf) {
        (Get-FileHash -LiteralPath $gitConfigPath -Algorithm SHA256).Hash
    } else { '' }
    return @{
        head = Invoke-GitChecked -GitArgs @('rev-parse', 'HEAD')
        status = Invoke-GitChecked -GitArgs @('status', '--porcelain=v1', '-uall')
        diff = Invoke-GitChecked -GitArgs @('diff')
        cached = Invoke-GitChecked -GitArgs @('diff', '--cached')
        index = Invoke-GitChecked -GitArgs @('ls-files', '--stage')
        readmeSha = (Get-FileHash -LiteralPath (Join-Path $repo 'README.md') -Algorithm SHA256).Hash
        agentsSha = (Get-FileHash -LiteralPath (Join-Path $repo 'AGENTS.md') -Algorithm SHA256).Hash
        tree = ($tree -join "`n")
        hooks = ($hooks -join "`n")
        gitConfigSha = $gitConfigSha
    }
}

function Assert-RepoUnchanged($Before, [string]$Label) {
    $after = Get-RepoSnapshot
    foreach ($key in @('head', 'status', 'diff', 'cached', 'index', 'readmeSha', 'agentsSha', 'tree', 'hooks', 'gitConfigSha')) {
        if ($Before[$key] -cne $after[$key]) {
            throw "$Label - repo $key changed.`nBefore:`n$($Before[$key])`nAfter:`n$($after[$key])"
        }
    }
    if ($after.status) {
        throw "$Label - repo status is not empty:`n$($after.status)"
    }
    foreach ($extra in @('.cerebe', 'cerebe.yaml', 'cerebe\config.json')) {
        if (Test-Path -LiteralPath (Join-Path $repo $extra)) {
            throw "$Label - unexpected repo entry created: $extra"
        }
    }
    Write-Host "ok - $Label"
}

function Set-IsolatedEnv {
    foreach ($key in @('CI', 'CEREBE_INSTALL_DIR', 'CEREBE_SKIP_REPO', 'CEREBE_BIN', 'GH_TOKEN', 'GITHUB_TOKEN')) {
        [Environment]::SetEnvironmentVariable($key, $null, 'Process')
    }
    [Environment]::SetEnvironmentVariable('USERPROFILE', $homeDir, 'Process')
    [Environment]::SetEnvironmentVariable('HOME', $homeDir, 'Process')
    $root = [IO.Path]::GetPathRoot($homeDir)
    if ($root -match '^[A-Za-z]:\\$') {
        $drive = $root.TrimEnd('\')
        [Environment]::SetEnvironmentVariable('HOMEDRIVE', $drive, 'Process')
        [Environment]::SetEnvironmentVariable('HOMEPATH', $homeDir.Substring($drive.Length), 'Process')
    }
    [Environment]::SetEnvironmentVariable('LOCALAPPDATA', $localAppData, 'Process')
    [Environment]::SetEnvironmentVariable('APPDATA', $appData, 'Process')
    [Environment]::SetEnvironmentVariable('XDG_CONFIG_HOME', $xdgConfig, 'Process')
    [Environment]::SetEnvironmentVariable('XDG_DATA_HOME', $xdgData, 'Process')
    [Environment]::SetEnvironmentVariable('XDG_CACHE_HOME', $xdgCache, 'Process')
    [Environment]::SetEnvironmentVariable('TEMP', $tmpDir, 'Process')
    [Environment]::SetEnvironmentVariable('TMP', $tmpDir, 'Process')
    [Environment]::SetEnvironmentVariable('CEREBE_VERSION', $version, 'Process')
    [Environment]::SetEnvironmentVariable('CEREBE_RELEASE_JSON', $releasePath, 'Process')
}

function Invoke-IsolatedCommand([string]$Cwd, [string]$Exe, [string[]]$CmdArgs) {
    Push-Location -LiteralPath $Cwd
    try {
        Set-IsolatedEnv
        $ErrorActionPreference = 'Continue'
        $out = & $Exe @CmdArgs 2>&1
        $code = $LASTEXITCODE
        $ErrorActionPreference = 'Stop'
        return @{
            Code = $code
            Text = ($out | ForEach-Object { [string]$_ }) -join "`n"
        }
    } finally {
        Pop-Location
    }
}

try {
    foreach ($dir in @($homeDir, $localAppData, $appData, $xdgConfig, $xdgData, $xdgCache, $tmpDir, $repo, $outside)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }

    # Fetch release metadata while GH_TOKEN is still present; install.ps1 runs
    # without tokens and still performs every signature and provenance check.
    $releaseText = & gh api "repos/cerebe-ai/cerebe/releases/tags/v$version"
    if ($LASTEXITCODE -ne 0) { throw "could not fetch signed release v$version" }
    $utf8NoBom = New-Object Text.UTF8Encoding $false
    [IO.File]::WriteAllText($releasePath, ($releaseText -join "`n"), $utf8NoBom)

    # Create a fresh unadopted repository with an existing AGENTS.md.
    $initOut = Invoke-GitChecked -GitArgs @('init', '-q')
    $null = $initOut
    [IO.File]::WriteAllText((Join-Path $repo 'README.md'), "# Fixture`n", $utf8NoBom)
    [IO.File]::WriteAllText((Join-Path $repo 'AGENTS.md'), "# Existing agent instructions`nKeep this file untouched.`n", $utf8NoBom)
    $null = Invoke-GitChecked -GitArgs @('add', 'README.md', 'AGENTS.md')
    $null = Invoke-GitChecked -GitArgs @('-c', 'core.autocrlf=false', '-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.invalid', 'commit', '-q', '-m', 'initial')

    # Seed active pre-commit and pre-push hooks so Get-RepoSnapshot verifies hook content hashes, not only names.
    $hooksSeedDir = Join-Path $repo '.git\hooks'
    New-Item -ItemType Directory -Path $hooksSeedDir -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $hooksSeedDir 'pre-commit'), "#!/bin/sh`n# existing user pre-commit hook sentinel`nexit 0`n", $utf8NoBom)
    [IO.File]::WriteAllText((Join-Path $hooksSeedDir 'pre-push'), "#!/bin/sh`n# existing user pre-push hook sentinel`nexit 0`n", $utf8NoBom)

    $before = Get-RepoSnapshot
    if (!$before.hooks.Contains("file`tpre-commit`t") -or !$before.hooks.Contains("file`tpre-push`t")) {
        throw "fixture did not record seeded pre-commit and pre-push hook content hashes:`n$($before.hooks)"
    }
    Write-Host 'ok - fixture seeds active pre-commit and pre-push hooks with content hashes'

    # Run the real installer in a child host process so Out-Host/Write-Host are captured.
    $installRes = Invoke-IsolatedCommand -Cwd $repo -Exe $hostExe -CmdArgs @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $installer)
    if ($installRes.Code -ne 0) {
        throw "default install.ps1 failed (exit $($installRes.Code)):`n$($installRes.Text)"
    }
    Write-Host "ok - default install.ps1 exits 0 on signed v$version"

    if (!$installRes.Text.Contains('cerebe setup:') -or !$installRes.Text.Contains('All checks passed.')) {
        throw "install.ps1 did not run released cerebe setup --scope home and repo doctor:`n$($installRes.Text)"
    }
    Write-Host 'ok - install.ps1 ran released cerebe setup --scope home and repo doctor (not binaries-only)'

    $binDir = Join-Path $localAppData 'Programs\Cerebe'
    $cerebeBin = Join-Path $binDir 'cerebe.exe'
    $cycloneBin = Join-Path $binDir 'cyclone.exe'
    if (!(Test-Path -LiteralPath $cerebeBin -PathType Leaf) -or !(Test-Path -LiteralPath $cycloneBin -PathType Leaf)) {
        throw "expected binaries missing under isolated LOCALAPPDATA ($binDir):`n$($installRes.Text)"
    }
    $verRes = Invoke-IsolatedCommand -Cwd $outside -Exe $cerebeBin -CmdArgs @('--version')
    if ($verRes.Code -ne 0 -or !$verRes.Text.Contains($version)) {
        throw "unexpected installed cerebe --version (exit $($verRes.Code)): $($verRes.Text)"
    }
    Write-Host "ok - cerebe.exe and cyclone.exe v$version installed into isolated LOCALAPPDATA"

    Assert-RepoUnchanged $before 'default install.ps1 leaves unadopted repo working tree, index, AGENTS.md, and hooks unchanged'

    $docRepo = Invoke-IsolatedCommand -Cwd $repo -Exe $cerebeBin -CmdArgs @('doctor')
    if ($docRepo.Code -ne 0 -or !$docRepo.Text.Contains('All checks passed.') -or !$docRepo.Text.Contains('setup.harness-wiring')) {
        throw "standalone cerebe doctor failed inside unadopted repo (exit $($docRepo.Code)):`n$($docRepo.Text)"
    }
    Write-Host 'ok - installed cerebe.exe doctor exits 0 and passes inside unadopted repo'

    Assert-RepoUnchanged $before 'standalone cerebe.exe doctor leaves unadopted repo unchanged'

    $docOutside = Invoke-IsolatedCommand -Cwd $outside -Exe $cerebeBin -CmdArgs @('doctor')
    if ($docOutside.Code -ne 0 -or !$docOutside.Text.Contains('All checks passed.')) {
        throw "standalone cerebe doctor failed outside any git repo (exit $($docOutside.Code)):`n$($docOutside.Text)"
    }
    Write-Host 'ok - installed cerebe.exe doctor exits 0 and passes outside any git repo'
} finally {
    foreach ($key in $saved.Keys) { [Environment]::SetEnvironmentVariable($key, $saved[$key], 'Process') }
    [Environment]::SetEnvironmentVariable('Path', $userPath, 'User')
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}
exit 0
