#!/usr/bin/env pwsh

$SUCCESS=0

# Fail on first error
$ErrorActionPreference = "Stop"

function CreateStartupApp() {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '')]
    param()

    $Name = $args[0]
    $RunPath = $args[1]

    Write-Output "Creating startup app '$Name' -> $RunPath"

    $RegItem = @{
        Path = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
        Name = $Name
    }

    # Create path if missing
    $Path = Get-Item -Path $RegItem.Path -ErrorAction SilentlyContinue
    if ($null -eq $Path) { New-Item -Path $RegItem.Path }

    if ($null -eq (Get-ItemProperty @RegItem -ErrorAction SilentlyContinue)) {
        New-ItemProperty @RegItem -Value "$RunPath" -PropertyType String -Force | Out-Null
        Write-Host 'Added Registry value' -f Green
    } else {
        Write-Host "Value already exists" -f Yellow
        #set-ItemProperty @RegItem -Value "$RunPath"
    }
}

function DefaultModules() {
    # Unelevated, Install-Module goes through the legacy PowerShellGet stack, which wants to
    # bootstrap or update the NuGet provider that ships with pwsh under Program Files. That
    # write needs admin, so it fails with "Administrator rights are required" even with
    # -Scope CurrentUser and even when the module is already installed. PSResourceGet, which
    # pwsh 7.4+ ships, does not use that provider at all, so prefer it. Either way, skip
    # what is already there: PSGallery is untrusted, and a pointless update attempt is what
    # produced the warning.
    $modules = @('posh-git', 'PSScriptAnalyzer')
    $havePSResource = [bool] (Get-Command Install-PSResource -ErrorAction SilentlyContinue)

    foreach ($module in $modules) {
        if (Get-Module -ListAvailable -Name $module) {
            Write-Output "$module already installed"
            continue
        }
        Write-Output "Installing $module"
        if ($havePSResource) {
            Install-PSResource -Name $module -Scope CurrentUser -TrustRepository
        } else {
            Install-Module -Name $module -Scope CurrentUser -Force
        }
    }
}

function ColorizePrompt() {
    Write-Output "Setting up colorized and git-aware PowerShell prompt"
    winget install JanDeDobbeleer.OhMyPosh -s winget
    oh-my-posh font install Hack
    oh-my-posh font install Meslo
}

function DefaultFileExplorerSettings() {
    Write-Output "Show extensions and hidden files in file explorer"
    Set-Itemproperty -path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' `
      -Name 'HideFileExt' -value 0
    Set-Itemproperty -path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' `
      -Name 'Hidden' -value 1
    #Set-Itemproperty -path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' `
    #  -Name 'ShowSuperHidden' -value 1
}

function NumLockOnStartup() {
    # HKEY_USERS\.DEFAULT is outside the user's own hive, so this is the one default that needs
    # admin. Check first and elevate only when the value really differs, so a re-run on an
    # already-configured machine prompts for nothing.
    $path = 'registry::HKEY_USERS\.DEFAULT\Control Panel\Keyboard'
    $wanted = '2147483650'   # stored as REG_SZ; could also be 2 on some systems
    $current = $null
    try {
        $current = (Get-ItemProperty -Path $path -Name 'InitialKeyboardIndicators' `
            -ErrorAction Stop).InitialKeyboardIndicators
    } catch {
        $current = $null
    }
    if ("$current" -eq $wanted) {
        Write-Output "NumLock on at startup: already set"
        return
    }

    Write-Output "NumLock on at startup (needs admin; expect a UAC prompt)"
    $regArgs = @(
        'add', 'HKEY_USERS\.DEFAULT\Control Panel\Keyboard',
        '/t', 'REG_SZ', '/f', '/v', 'InitialKeyboardIndicators', '/d', $wanted
    )
    $proc = Start-Process -FilePath reg.exe -ArgumentList $regArgs -Verb RunAs -Wait -PassThru
    if ($proc.ExitCode -ne 0) {
        Write-Error "reg.exe exited $($proc.ExitCode); NumLock default not set" -ErrorAction Stop
    }
}

function DarkThemeUI() {
    Write-Output "Use dark UI theme"
    Set-ItemProperty -Path 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Themes\Personalize' `
      -Name 'AppsUseLightTheme' -Value 0
}

function Install-KeepassDarkTheme() {
    Write-Output "Installing Keepass plugins"
    Push-Location "$env:LOCALAPPDATA\Programs\KeePass2x\Plugins"
    Invoke-WebRequest -Uri "https://github.com/xatupal/KeeTheme/releases/latest/download/KeeTheme.dll" -OutFile "KeeTheme.dll"
    Invoke-WebRequest -Uri "https://github.com/xatupal/KeeTheme/releases/latest/download/KeeTheme.plgx" -OutFile "KeeTheme.plgx"
    mkdir 'DarkenKP'
    Push-Location 'DarkenKP'
    Invoke-WebRequest -Uri "https://github.com/BradyThe/DarkenKP/releases/latest/download/KeeTheme.ini" -OutFile "KeeTheme.ini"
    Pop-Location
    Pop-Location
}

# Claude Code is the OS-agnostic part of this repo: the durable settings, the plugin list
# and the CLAUDE.md / skills symlinks are all shared with Linux, and only the install route
# differs. Paths resolve from this script's own location, because superpack invokes it with
# superpack's working directory, not the repo root.
$CLAUDE_APPLY_SETTINGS = Join-Path (Split-Path $PSScriptRoot -Parent) 'common' 'claude' 'apply-settings.py'

function GetClaudePlugins() {
    # single source: the enabledPlugins keys in common/claude/settings.json
    return @(python $CLAUDE_APPLY_SETTINGS plugins)
}

function ClaudePluginsJson() {
    # empty when claude is absent, so callers can report rather than blow up
    if (Get-Command claude -ErrorAction SilentlyContinue) {
        return (claude plugin list --json 2>$null | Out-String)
    }
    return ""
}

function ClaudeMarketplaces() {
    # A plugin can only be installed from a marketplace that is configured, and none are
    # until Claude Code has been signed in: a machine where it has just been installed
    # reports "Configured marketplaces:" with nothing under it, and plugin install then
    # fails with a misleading "not found in marketplace" error.
    if (Get-Command claude -ErrorAction SilentlyContinue) {
        return (claude plugin marketplace list 2>$null | Out-String)
    }
    return ""
}

function CheckClaude() {
    # One entry, not two. superpack has no dependency mechanism and installs one package per
    # button press, so a separate config entry can be installed on a machine with no claude,
    # where applying the settings succeeds and then every plugin install fails. Mirrors
    # check_claude in linux/packages.sh: diagnostics to stderr, stdout only on success,
    # since superpack reads any stdout as "installed". apply-settings.py exits non-zero on
    # drift, which is information here and not a failure, so native exit codes must not
    # become terminating errors.
    $PSNativeCommandUseErrorActionPreference = $false

    if (-not (Get-Command claude -ErrorAction SilentlyContinue)) {
        [Console]::Error.WriteLine("claude not installed")
        return
    }

    $ok = $true
    python $CLAUDE_APPLY_SETTINGS check
    if ($LASTEXITCODE -ne 0) {
        $ok = $false
    }

    $plugins = ClaudePluginsJson
    foreach ($p in GetClaudePlugins) {
        if (-not $plugins.Contains('"' + $p + '"')) {
            [Console]::Error.WriteLine("plugin missing: $p")
            $ok = $false
        }
    }

    if ($ok) {
        Write-Output "claude installed and configured"
    }
}

function InstallClaude() {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingInvokeExpression', '')]
    param()

    if (-not (Get-Command claude -ErrorAction SilentlyContinue)) {
        # The native installer is the documented route on Windows and keeps itself updated
        # in the background. The winget package does not auto-update, and its upgrade fails
        # while Claude Code is running because Windows locks the executable. It needs no
        # elevation and installs into ~/.local/bin.
        Write-Output "Installing Claude Code with the native installer"
        Invoke-RestMethod https://claude.ai/install.ps1 | Invoke-Expression

        # install.ps1 puts that directory on PATH, but this process started before the
        # installer ran, so the plugin steps below would not find claude without this
        $env:Path = (Join-Path $HOME '.local' 'bin') + [IO.Path]::PathSeparator + $env:Path
    }

    python $CLAUDE_APPLY_SETTINGS apply

    # The binary and the durable settings install unattended. Plugins cannot: they come from
    # a marketplace, and no marketplace is configured until Claude Code has been signed in,
    # which is interactive and can only happen after the binary exists. So install what can
    # be installed, and say plainly what is left rather than failing obscurely.
    $plugins = ClaudePluginsJson
    $missing = @(GetClaudePlugins | Where-Object { -not $plugins.Contains('"' + $_ + '"') })
    if (-not $missing) {
        return
    }

    $markets = ClaudeMarketplaces
    $ready = @($missing | Where-Object { $markets.Contains(($_ -split '@')[-1]) })
    $blocked = @($missing | Where-Object { -not $markets.Contains(($_ -split '@')[-1]) })

    if ($ready) {
        # refresh the catalogue first: a configured marketplace can still be out of date
        Write-Output "Updating plugin marketplaces"
        claude plugin marketplace update
        foreach ($p in $ready) {
            Write-Output "Installing Claude plugin $p"
            claude plugin install $p --scope user
        }
    }

    if ($blocked) {
        Write-Output ""
        Write-Output "Not installed yet: $($blocked -join ', ')"
        Write-Output "Their marketplace is not configured on this machine, which only happens once"
        Write-Output "Claude Code has been signed in. Run 'claude', sign in, then install this"
        Write-Output "package again and the plugins will go in."
    }
}

$request=$args[0]

Switch ($request)
{
    {$_ -match 'test'} {
        Write-Output "---=== TEST CLAUSE OR PLACEHOLDER ===---"
        Write-Output "  Will not actually install anything."
        Write-Output " "
        Write-Output 'Press any key to continue...';
        $null = $Host.UI.RawUI.ReadKey('NoEcho,IncludeKeyDown');
        Exit $SUCCESS
    }
    {$_ -match 'startup'} {
        $prog_name=$args[1]
        $prog_path=$args[2]
        CreateStartupApp "$prog_name" "$prog_path"
        Exit $SUCCESS
    }
    {$_ -match 'default-modules'} {
        DefaultModules
    }
    {$_ -match 'windows-defaults'} {
        DefaultFileExplorerSettings
        NumLockOnStartup
        DarkThemeUI
        Exit $SUCCESS
    }
    {$_ -match 'install-keepass-plugins'} {
        Install-KeepassDarkTheme
        Exit $SUCCESS
    }
    {$_ -match 'install-komorebi'} {
        Install-Komorebi
        Exit $SUCCESS
    }
    {$_ -match 'colorize'} {
        ColorizePrompt
        Exit $SUCCESS
    }
    {$_ -match '^check-claude$'} {
        CheckClaude
        Exit $SUCCESS
    }
    {$_ -match '^install-claude$'} {
        InstallClaude
        Exit $SUCCESS
    }
    default {
        Write-Error "Request invalid" -ErrorAction Stop
    }
}
