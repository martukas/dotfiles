#!/usr/bin/env pwsh

#if (-Not $IsWindows) {
#    Write-Error "This script only supports Windows" -ErrorAction Stop
#}

# This script must NOT run elevated. Nearly everything it installs lives in the user profile
# (pipx and its tools, the pre-commit cache, dotbot's symlinks), and files an elevated process
# creates there can end up owned by Administrators, locking the user out of their own tools.
# The few steps that genuinely need admin request elevation themselves.
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = New-Object Security.Principal.WindowsPrincipal($identity)
$isElevated = $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if ($isElevated -and -not $env:DOTFILES_ALLOW_ELEVATED) {
    Write-Error @"
Run this from a NORMAL (unelevated) terminal.

An elevated run gives Administrator ownership to files under your own profile, and your own
commands then fail on them. The steps that need admin (Developer Mode, the NumLock default,
machine-scope winget packages) ask for elevation on their own.

Set DOTFILES_ALLOW_ELEVATED=1 to override.
"@ -ErrorAction Stop
}

$found = [bool] (Get-Command -ErrorAction Ignore -Type Application pwsh)
if (-not($found))
{
    Write-Error "Latest PowerShell (pwsh.exe) is not installed. Pleas run 'winget install -e --id Microsoft.PowerShell'" -ErrorAction Stop
}

# Fail on first error
$ErrorActionPreference = "Stop"

$CONFIG_COMMON = "conf_common.yaml"
$CONFIG_WINDOWS = "conf_windows.yaml"
$DOTBOT_DIR = "dotbot"

$DOTBOT_BIN = "bin/dotbot"
$BASEDIR = $PSScriptRoot

# dotbot links with os.symlink, which on Windows needs either elevation or Developer Mode.
# Developer Mode is one HKLM value; set through the registry it does not start the Device
# Portal or SSH broker that the Settings toggle installs. Verified on Windows 11 Home:
# unelevated symlink creation begins working immediately, with no sign-out.
$APPMODEL_KEY = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\AppModelUnlock'
$APPMODEL_VALUE = 'AllowDevelopmentWithoutDevLicense'

function TestDeveloperMode() {
    try {
        $v = Get-ItemProperty -Path $APPMODEL_KEY -Name $APPMODEL_VALUE -ErrorAction Stop
        return $v.$APPMODEL_VALUE -eq 1
    } catch {
        return $false
    }
}

function EnsureDeveloperMode() {
    if (TestDeveloperMode) {
        Write-Output "Developer Mode already on; dotbot can create symlinks unelevated"
        return
    }
    Write-Output "Developer Mode is off, so dotbot cannot create symlinks as a normal user."
    Write-Output "Requesting elevation for a single registry write (expect a UAC prompt)."
    $regArgs = @(
        'add', 'HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft\Windows\CurrentVersion\AppModelUnlock',
        '/t', 'REG_DWORD', '/f', '/v', $APPMODEL_VALUE, '/d', '1'
    )
    # Declining the UAC prompt makes Start-Process throw rather than return an exit code,
    # so catch that and say what to do about it.
    try {
        $proc = Start-Process -FilePath reg.exe -ArgumentList $regArgs -Verb RunAs -Wait `
            -PassThru -ErrorAction Stop
    } catch {
        Write-Error @"
Elevation was declined or failed, so Developer Mode is still off.

dotbot cannot create symlinks without it, so there is no point continuing. Either re-run this
script and accept the prompt, or set the value once yourself from an elevated shell:

  reg add "HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft\Windows\CurrentVersion\AppModelUnlock" /t REG_DWORD /f /v AllowDevelopmentWithoutDevLicense /d 1

Underlying error: $($_.Exception.Message)
"@ -ErrorAction Stop
    }
    if ($proc.ExitCode -ne 0) {
        Write-Error "reg.exe exited $($proc.ExitCode); Developer Mode not enabled" -ErrorAction Stop
    }
    if (-not (TestDeveloperMode)) {
        Write-Error "Developer Mode still reads as off after the registry write" -ErrorAction Stop
    }
    Write-Output "Developer Mode enabled"
}

# Idempotent pipx installs, mirroring pipx_ensure in install.sh. Invoked as `python -m pipx`
# so it does not depend on this session having picked up the user scripts directory.
function PipxEnsure() {
    param([string]$Package)

    $installed = @(python -m pipx list --short 2>$null | ForEach-Object { ($_ -split '\s+')[0] })
    if ($installed -contains $Package) {
        python -m pipx upgrade $Package
    } else {
        python -m pipx install $Package
    }
}

# Re-read this session's PATH from the persisted machine and user values, so that tools an
# installer has just added become resolvable here.
#
# Deliberately read-only. Writing PATH back with SetEnvironmentVariable(..., 'User') would
# rewrite HKCU\Environment\Path as REG_SZ: the matching Get expands %VAR% references before
# returning them, so %NVM_HOME% and %NVM_SYMLINK% would be baked to whatever they point at
# today, and switching Node version with nvm would silently stop affecting PATH.
#
# And nothing here should prepend a directory ahead of these tools either. pipx's ensurepath
# and the Claude native installer both decide whether to persist ~/.local/bin by inspecting
# the PATH they inherit, so a session-only prepend makes them report "already in PATH" and
# skip persisting it. That is how Claude Code came to be installed on a second machine and
# not recognised in any terminal.
# Additive: appends persisted entries this session is missing, rather than replacing the
# session PATH, which would drop whatever the calling shell had added for itself.
function RefreshPath() {
    $persisted = @(
        [Environment]::GetEnvironmentVariable('Path', 'Machine')
        [Environment]::GetEnvironmentVariable('Path', 'User')
    ) -join ';'

    # the registry stores some entries with a trailing separator and the session's copy
    # of the same entry without, so compare them trimmed to avoid appending duplicates
    $have = @($env:Path -split ';' | Where-Object { $_ } |
        ForEach-Object { $_.TrimEnd('\') })
    foreach ($entry in ($persisted -split ';' | Where-Object { $_ })) {
        $trimmed = $entry.TrimEnd('\')
        if ($have -notcontains $trimmed) {
            $env:Path = $env:Path.TrimEnd(';') + ';' + $entry
            $have += $trimmed
        }
    }
}

RefreshPath

# install.sh matches on the first character, so "yes" works there. Match the same way, and
# keep the stages in the same order, so the two installers read as counterparts.
function AskYes() {
    param([string]$Question)

    $answer = Read-Host $Question
    return $answer -match '^[yY]'
}

Set-Location $BASEDIR

if (AskYes "Sync submodules?") {
    git submodule sync --quiet --recursive
    git submodule update --init --recursive
}

if (AskYes "[Windows] Install base tools (pipx + poetry, pre-commit, uv)?") {
    # pipx owns the tools, but pipx itself has to come from pip: there is no winget package
    # for it, where Linux gets it from apt. --user keeps it and its dependencies out of the
    # interpreter's own site-packages, which is what lets this run unelevated. No pip
    # self-upgrade: unelevated it cannot write Program Files, so it would just plant a
    # second pip in the user site shadowing the interpreter's own, and nothing here needs a
    # newer one. --no-warn-script-location because the user scripts directory deliberately
    # stays off PATH; everything below invokes python -m pipx.
    python -m pip install --user --upgrade --no-warn-script-location pipx
    python -m pipx ensurepath

    # Verify rather than trust. ensurepath decides by looking at os.environ['PATH'], so
    # anything that has put the directory into this session's PATH makes it report "already
    # in PATH" and persist nothing - which is how a machine ended up with Claude installed
    # and unreachable from any new terminal. Check the registry, which is what a new terminal
    # actually reads, and if the directory is missing let pipx write it with --force.
    # --force is not the default because userpath prepends unconditionally with no dedupe,
    # so forcing on every run would grow PATH without limit.
    $localBin = Join-Path $HOME '.local' 'bin'
    $persisted = [Environment]::GetEnvironmentVariable('Path', 'User') -split ';' |
        ForEach-Object { $_.TrimEnd('') }
    if ($persisted -notcontains $localBin.TrimEnd('')) {
        Write-Output "$localBin is not in the persisted PATH; forcing pipx to add it"
        python -m pipx ensurepath --force
    }

    # pick up whatever was just persisted, so pre-commit install below and uv in the
    # superpack stage resolve in this session
    RefreshPath

    PipxEnsure poetry
    PipxEnsure pre-commit
    PipxEnsure uv
    pre-commit install

    # pipx creates its log directory owner-only (util.open_owner_only), so on an elevated run
    # the owner lands as Administrators and the user's own pipx commands then die with
    # PermissionError writing a log. Unelevated this cannot happen, so only clean up when the
    # elevation override was used. pipx recreates the directory, correctly owned, on next use.
    if ($isElevated) {
        $pipxLogs = Join-Path $env:LOCALAPPDATA 'pipx' 'pipx' 'Logs'
        if (Test-Path $pipxLogs) {
            Remove-Item -Recurse -Force $pipxLogs -ErrorAction SilentlyContinue
        }
    }
}

if (AskYes "[Windows] Run superpack?") {
    Push-Location superpack
    uv sync
    # Runs as the user. superpack raises the entries marked "elevate" in the manifest itself,
    # so nothing it installs into this profile ends up owned by Administrators.
    # -Wait because the script must not continue until the package work has finished. This
    # used to be gated on "press any key" instead, which any buffered keystroke satisfied
    # immediately, letting the script run on while the TUI was still open.
    # Start-Process keeps the .NET working directory, which Push-Location does not change
    Start-Process pwsh -Wait -WindowStyle Maximized -WorkingDirectory $PWD -ArgumentList `
        "-Command & {uv run python .\superpack\superpack.py ..\windows\packages.yml}"
    Pop-Location
}

if (AskYes "[Windows] Apply Windows defaults (explorer, numlock, theme, PS modules)?") {
    .\windows\packages.ps1 default-modules
    .\windows\packages.ps1 windows-defaults
}

#file associations - notepad++, irfanview

if (AskYes "Link dotfiles (dotbot)?") {
    # only dotbot needs this, so do not demand it from a run that skips linking
    EnsureDeveloperMode

    foreach ($PYTHON in ('python', 'python3')) {
        # Python redirects to Microsoft Store in Windows 10 when not installed
        if (& { $ErrorActionPreference = "SilentlyContinue"
                ![string]::IsNullOrEmpty((&$PYTHON -V))
                $ErrorActionPreference = "Stop" }) {

            Write-Output "Linking dotfiles for general bash use"
            &$PYTHON $(Join-Path $BASEDIR -ChildPath $DOTBOT_DIR | Join-Path -ChildPath $DOTBOT_BIN) `
                -d $BASEDIR -c $CONFIG_COMMON $Args

            Write-Output "Linking Windows-specific dotfiles"
            &$PYTHON $(Join-Path $BASEDIR -ChildPath $DOTBOT_DIR | Join-Path -ChildPath $DOTBOT_BIN) `
                -d $BASEDIR -c $CONFIG_WINDOWS $Args

            return
        }
    }
    Write-Error "Error: Cannot find Python."
}
