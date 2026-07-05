<#
.SYNOPSIS
    Claude Code API key + provider manager.
.DESCRIPTION
    TUI for managing API keys and switching between providers (Aerolink, FreeModels).
    Updates ~/.claude/settings.json automatically.
    `claude` wrapper auto-rotates keys on 402 errors.

    Made by KebiLab
#>

[CmdletBinding()]
param(
    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$Args
)

# --- Config -----------------------------------------------------------------

$Script:StoreDir      = Join-Path $env:USERPROFILE '.claude'
$Script:StorePath     = Join-Path $Script:StoreDir 'api_keys.json'
$Script:SettingsPath  = Join-Path $Script:StoreDir 'settings.json'
$Script:ClaudeExe     = Join-Path $env:APPDATA 'npm\node_modules\@anthropic-ai\claude-code\bin\claude.exe'
$Script:RotateFlag    = Join-Path $Script:StoreDir '.rotate_needed'
$Script:LogPath       = Join-Path $Script:StoreDir 'claudeapi.log'

$Script:Providers = [ordered]@{
    aerolink   = [ordered]@{
        name    = 'Aerolink'
        baseURL = 'https://capi.aerolink.lat/'
        prefix  = 'aero_live__'
    }
    freemodel  = [ordered]@{
        name    = 'FreeModels'
        baseURL = 'https://cc.freemodel.dev'
        prefix  = 'fe_oa_'
    }
}

# --- Store ------------------------------------------------------------------

function Initialize-Store {
    if (-not (Test-Path $Script:StoreDir)) {
        New-Item -ItemType Directory -Path $Script:StoreDir -Force | Out-Null
    }
    if (-not (Test-Path $Script:StorePath)) {
        $initial = [ordered]@{
            current_index   = 0
            keys            = @()
            last_provider   = 'aerolink'
        }
        ($initial | ConvertTo-Json -Depth 10) | Set-Content -Path $Script:StorePath -Encoding UTF8
    }
}

function Read-Store {
    $tries = 0
    while ($tries -lt 5) {
        try {
            $raw = Get-Content -Path $Script:StorePath -Raw -Encoding UTF8 -ErrorAction Stop
            if ([string]::IsNullOrWhiteSpace($raw)) {
                return [PSCustomObject]@{ current_index = 0; keys = @(); last_provider = 'aerolink' }
            }
            $data = $raw | ConvertFrom-Json
            if ($null -eq $data.keys)       { $data | Add-Member -NotePropertyName keys -NotePropertyValue @() -Force }
            if ($null -eq $data.current_index) { $data | Add-Member -NotePropertyName current_index -NotePropertyValue 0 -Force }
            if ($null -eq $data.last_provider) { $data | Add-Member -NotePropertyName last_provider -NotePropertyValue 'aerolink' -Force }

            # Normalize old-format entries (strings -> PSCustomObject)
            $normalized = @()
            $idx = 0
            foreach ($entry in $data.keys) {
                if ($entry -is [string]) {
                    $p = Detect-Provider $entry
                    $normalized += [PSCustomObject]@{
                        name     = "key-$($idx+1)"
                        key      = $entry
                        provider = if ($p) { $p } else { 'unknown' }
                    }
                } else {
                    $normalized += $entry
                }
                $idx++
            }
            $data.keys = $normalized
            return $data
        } catch {
            $tries++
            Start-Sleep -Milliseconds 80
        }
    }
    throw "Failed to read store at $Script:StorePath"
}

function Write-Store($Data) {
    $tempPath = "$Script:StorePath.tmp"
    ($Data | ConvertTo-Json -Depth 10) | Set-Content -Path $tempPath -Encoding UTF8 -ErrorAction Stop
    Move-Item -Path $tempPath -Destination $Script:StorePath -Force -ErrorAction Stop
}

function Get-Provider-For-Key($Key) {
    if ($Key -like 'aero_live__*' -or $Key -like 'aero_live_*') { return 'aerolink' }
    if ($Key -like 'fe_oa_*')     { return 'freemodel' }
    return $null
}

function Mask-Key($Key) {
    if ([string]::IsNullOrEmpty($Key)) { return '(empty)' }
    if ($Key.Length -le 12) { return '*' * $Key.Length }
    return $Key.Substring(0, 8) + '...' + $Key.Substring($Key.Length - 4)
}

function Detect-Provider($Key) {
    if ($Key -like 'aero_live__*' -or $Key -like 'aero_live_*') { return 'aerolink' }
    if ($Key -like 'fe_oa_*')     { return 'freemodel' }
    return $null
}

# --- Settings.json ----------------------------------------------------------

function Update-ClaudeSettings($Key, $Provider) {
    if (-not (Test-Path $Script:SettingsPath)) { return }
    $raw = Get-Content -Path $Script:SettingsPath -Raw -Encoding UTF8
    $settings = $raw | ConvertFrom-Json
    $baseURL = $Script:Providers[$Provider].baseURL

    $settings.env.ANTHROPIC_API_KEY = $Key
    $settings.env.ANTHROPIC_BASE_URL = $baseURL
    $settings.apiKeyHelper = "echo '$Key'"

    ($settings | ConvertTo-Json -Depth 10) | Set-Content -Path $Script:SettingsPath -Encoding UTF8
    Write-Proxy-Log "Updated settings.json: provider=$Provider key=$(Mask-Key $Key)"
}

function Get-CurrentSettings {
    if (-not (Test-Path $Script:SettingsPath)) { return $null }
    $raw = Get-Content -Path $Script:SettingsPath -Raw -Encoding UTF8
    return $raw | ConvertFrom-Json
}

# --- Rotate flags -----------------------------------------------------------

function Set-RotateFlag    { '1' | Set-Content -Path $Script:RotateFlag -Encoding UTF8 }
function Test-RotateFlag   { Test-Path $Script:RotateFlag }
function Clear-RotateFlag  { Remove-Item $Script:RotateFlag -ErrorAction SilentlyContinue }

# --- Logging ----------------------------------------------------------------

function Write-Proxy-Log($Message) {
    $line = "[{0}] {1}" -f (Get-Date).ToString('o'), $Message
    try { Add-Content -Path $Script:LogPath -Value $line -Encoding UTF8 } catch { }
}

# --- TUI --------------------------------------------------------------------

function Render-Screen {
    Clear-Host
    Write-Host "=== Claude API Manager ===" -ForegroundColor Cyan
    Write-Host "Store: $Script:StorePath" -ForegroundColor DarkGray

    $store = Read-Store
    $settings = Get-CurrentSettings
    $currentURL = if ($settings -and $settings.env.ANTHROPIC_BASE_URL) { $settings.env.ANTHROPIC_BASE_URL } else { '(unknown)' }
    $currentKey = if ($settings -and $settings.env.ANTHROPIC_API_KEY) { Mask-Key $settings.env.ANTHROPIC_API_KEY } else { '(none)' }

    Write-Host "Provider: " -NoNewline
    $provider = Detect-Provider $settings.env.ANTHROPIC_API_KEY
    if ($provider) {
        Write-Host $Script:Providers[$provider].name -ForegroundColor Green
    } else {
        Write-Host $currentURL -ForegroundColor Yellow
    }
    Write-Host "Base URL: $currentURL" -ForegroundColor DarkGray
    Write-Host "Key:      $currentKey" -ForegroundColor DarkGray
    Write-Host ""

    Write-Host "Saved keys:" -ForegroundColor Yellow
    if ($store.keys.Count -eq 0) {
        Write-Host "  (none - press A to add)" -ForegroundColor DarkGray
    } else {
        $i = 0
        foreach ($entry in $store.keys) {
            $i++
            $k = if ($entry -is [PSCustomObject]) { $entry.key } else { $entry }
            $n = if ($entry -is [PSCustomObject] -and $entry.name) { $entry.name } else { "key-$i" }
            $p = Detect-Provider $k
            $pLabel = if ($p) { $Script:Providers[$p].name } else { '?' }
            $isActive = ($i - 1) -eq $store.current_index
            $marker = if ($isActive) { '*' } else { ' ' }
            $color = if ($isActive) { 'Green' } else { 'DarkGray' }
            Write-Host ("  {0}. {1} " -f $i, $marker) -NoNewline
            Write-Host ("{0,-12}" -f $n) -NoNewline -ForegroundColor $color
            Write-Host ("[{0,-10}]" -f $pLabel) -NoNewline -ForegroundColor DarkGray
            Write-Host (" {0}" -f (Mask-Key $k)) -ForegroundColor DarkGray
        }
    }
    Write-Host ""
    Write-Host "[A]dd  [D]elete  [S]et active  [P]rovider  [R]efresh  [Q]uit" -ForegroundColor Cyan
}

function Prompt-Number($Prompt, $Max) {
    while ($true) {
        $raw = Read-Host $Prompt
        if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
        if ($raw -match '^\d+$') {
            $n = [int]$raw
            if ($n -ge 1 -and $n -le $Max) { return $n }
        }
        Write-Host "Enter a number 1..$Max" -ForegroundColor Yellow
    }
}

function Handle-Add {
    Write-Host ""
    Write-Host "Providers:" -ForegroundColor Cyan
    Write-Host "  1. Aerolink   (aero_live__...)" -ForegroundColor DarkGray
    Write-Host "  2. FreeModels (fe_oa_...)" -ForegroundColor DarkGray
    $pn = Read-Host "Provider (1/2)"
    $providerKey = switch ($pn) { '1' { 'aerolink' } '2' { 'freemodel' } default { $null } }
    if (-not $providerKey) {
        Write-Host "Invalid provider" -ForegroundColor Red
        Start-Sleep -Seconds 1
        return
    }

    $name = (Read-Host "Name (e.g. main, backup1)").Trim()
    if ([string]::IsNullOrEmpty($name)) { return }
    $key = Read-Host "API key"
    if ([string]::IsNullOrEmpty($key)) { return }
    $key = $key.Trim().Trim('"', "'")

    $detected = Detect-Provider $key
    if ($detected -and $detected -ne $providerKey) {
        Write-Host "Warning: key looks like $detected but you chose $providerKey" -ForegroundColor Yellow
    }

    $store = Read-Store
    $entry = [PSCustomObject]@{
        name     = $name
        key      = $key
        provider = $providerKey
    }
    $store.keys = @($store.keys) + @($entry)
    if ($store.keys.Count -eq 1) { $store.current_index = 0 }
    Write-Store $store
    Write-Host "Added '$name' ($providerKey)." -ForegroundColor Green
    Start-Sleep -Milliseconds 800
}

function Handle-Delete {
    $store = Read-Store
    if ($store.keys.Count -eq 0) {
        Write-Host "No keys to delete." -ForegroundColor Yellow
        Start-Sleep -Seconds 1
        return
    }
    $n = Prompt-Number "Number to delete (empty to cancel)" $store.keys.Count
    if (-not $n) { return }
    $idx = $n - 1
    $entry = $store.keys[$idx]
    $confirm = Read-Host "Delete '$($entry.name)'? (y/N)"
    if ($confirm.ToLower() -ne 'y') { return }

    $newKeys = @()
    for ($i = 0; $i -lt $store.keys.Count; $i++) {
        if ($i -ne $idx) { $newKeys += $store.keys[$i] }
    }
    $store.keys = $newKeys
    if ($store.current_index -ge $store.keys.Count) {
        $store.current_index = [Math]::Max(0, $store.keys.Count - 1)
    }
    Write-Store $store
    Write-Host "Deleted." -ForegroundColor Green
    Start-Sleep -Milliseconds 800
}

function Handle-SetActive {
    $store = Read-Store
    if ($store.keys.Count -eq 0) { return }
    $n = Prompt-Number "Number to set active" $store.keys.Count
    if (-not $n) { return }
    $idx = $n - 1
    $store.current_index = $idx
    Write-Store $store
    $entry = $store.keys[$idx]
    Update-ClaudeSettings $entry.key $entry.provider
    Write-Host "Active: $($entry.name) ($($entry.provider))" -ForegroundColor Green
    Start-Sleep -Milliseconds 800
}

function Handle-SwitchProvider {
    $store = Read-Store
    if ($store.keys.Count -eq 0) {
        Write-Host "Add keys first." -ForegroundColor Yellow
        Start-Sleep -Seconds 1
        return
    }
    $current = $store.keys[$store.current_index]
    $currentProvider = if ($current -is [PSCustomObject]) { $current.provider } else { Detect-Provider $current }

    Write-Host ""
    Write-Host "Current: $currentProvider" -ForegroundColor Cyan
    Write-Host "Switch to:" -ForegroundColor Yellow
    $options = @()
    foreach ($pk in $Script:Providers.Keys) {
        $options += $pk
        $marker = if ($pk -eq $currentProvider) { ' (current)' } else { '' }
        Write-Host "  $($options.Count). $($Script:Providers[$pk].name)$marker"
    }
    $pn = Read-Host "Choice"
    if ($pn -notmatch '^\d+$') { return }
    $choice = [int]$pn - 1
    if ($choice -lt 0 -or $choice -ge $options.Count) { return }
    $targetProvider = $options[$choice]

    if ($targetProvider -eq $currentProvider) {
        Write-Host "Already using $targetProvider" -ForegroundColor Yellow
        Start-Sleep -Seconds 1
        return
    }

    # Find first key of target provider
    $found = $false
    for ($i = 0; $i -lt $store.keys.Count; $i++) {
        $k = $store.keys[$i]
        $p = if ($k -is [PSCustomObject]) { $k.provider } else { Detect-Provider $k }
        if ($p -eq $targetProvider) {
            $store.current_index = $i
            Write-Store $store
            Update-ClaudeSettings $k.key $targetProvider
            Write-Host "Switched to $($Script:Providers[$targetProvider].name) ($($k.name))" -ForegroundColor Green
            $found = $true
            break
        }
    }
    if (-not $found) {
        Write-Host "No $targetProvider keys saved. Add one first." -ForegroundColor Yellow
    }
    Start-Sleep -Milliseconds 800
}

function Show-Tui {
    while ($true) {
        Render-Screen
        $choice = Read-Host "`nChoice"
        switch ($choice.Trim().ToUpper()) {
            'A' { Handle-Add }
            'D' { Handle-Delete }
            'S' { Handle-SetActive }
            'P' { Handle-SwitchProvider }
            'R' { }
            'Q' { return }
            ''  { }
            default { Write-Host "Unknown: $choice" -ForegroundColor Yellow; Start-Sleep -Seconds 1 }
        }
    }
}

# --- CLI commands -----------------------------------------------------------

function Show-Help {
    @"
claudeapi - Claude Code API key + provider manager

Usage:
  claudeapi                    Open TUI
  claudeapi add <name> <key>   Add a key (auto-detects provider)
  claudeapi remove <name>      Remove a key
  claudeapi list               List keys
  claudeapi active <name>      Set active key
  claudeapi provider <name>    Switch provider (aerolink/freemodel)
  claudeapi status             Show current settings
  claudeapi help               This help
"@
}

function Show-List {
    $store = Read-Store
    $settings = Get-CurrentSettings
    $currentKey = if ($settings -and $settings.env.ANTHROPIC_API_KEY) { $settings.env.ANTHROPIC_API_KEY } else { '' }

    Write-Host ""
    Write-Host "Active key: $(Mask-Key $currentKey)" -ForegroundColor Cyan
    Write-Host "Base URL:   $($settings.env.ANTHROPIC_BASE_URL)" -ForegroundColor DarkGray
    Write-Host ""

    if ($store.keys.Count -eq 0) {
        Write-Host "  (no keys)" -ForegroundColor DarkGray
    } else {
        for ($i = 0; $i -lt $store.keys.Count; $i++) {
            $entry = $store.keys[$i]
            $k = if ($entry -is [PSCustomObject]) { $entry.key } else { $entry }
            $n = if ($entry -is [PSCustomObject] -and $entry.name) { $entry.name } else { "key-$($i+1)" }
            $p = if ($entry -is [PSCustomObject] -and $entry.provider) { $entry.provider } else { Detect-Provider $k }
            $pLabel = if ($p -and $Script:Providers[$p]) { $Script:Providers[$p].name } else { '?' }
            $isActive = $k -eq $currentKey
            $marker = if ($isActive) { '*' } else { ' ' }
            $color = if ($isActive) { 'Green' } else { 'DarkGray' }
            Write-Host ("  {0}. {1} " -f ($i+1), $marker) -NoNewline
            Write-Host ("{0,-12}" -f $n) -NoNewline -ForegroundColor $color
            Write-Host ("[{0,-10}]" -f $pLabel) -NoNewline -ForegroundColor DarkGray
            Write-Host (" {0}" -f (Mask-Key $k)) -ForegroundColor DarkGray
        }
    }
    Write-Host ""
}

function Show-Status {
    $settings = Get-CurrentSettings
    $store = Read-Store
    Write-Host "Provider: $($settings.env.ANTHROPIC_BASE_URL)"
    Write-Host "Key:      $(Mask-Key $settings.env.ANTHROPIC_API_KEY)"
    Write-Host "Keys stored: $($store.keys.Count)"
    Write-Host "Current index: $($store.current_index)"
}

# --- Claude wrapper (auto-rotate on 402) -----------------------------------

function Invoke-ClaudeWrapper {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
    if (-not (Test-Path $Script:ClaudeExe)) {
        Write-Host "Claude executable not found: $Script:ClaudeExe" -ForegroundColor Red
        return 1
    }

    if (Test-RotateFlag) {
        Clear-RotateFlag
        $data = Get-ClaudeApiKeys
        if ($data.keys.Count -gt 0) {
            $nextIndex = ($data.current_index + 1) % $data.keys.Count
            $data.current_index = $nextIndex
            Save-ClaudeApiKeys $data
            $k = $data.keys[$nextIndex]
            $p = if ($k -is [PSCustomObject]) { $k.provider } else { Detect-Provider $k }
            Update-ClaudeSettings $k.key $p
            Write-Host "[claude] Rotated to key #$($nextIndex+1)/$($data.keys.Count)" -ForegroundColor Yellow
        }
    }

    $isPrintMode = $false
    foreach ($a in $args) {
        if ($a -eq '-p' -or $a -eq '--print') { $isPrintMode = $true; break }
    }

    if (-not $isPrintMode) {
        & $script:ClaudeExe @args
        return $LASTEXITCODE
    }

    for ($attempt = 0; $attempt -lt 50; $attempt++) {
        $output = & $script:ClaudeExe @args 2>&1
        $exitCode = $LASTEXITCODE
        $outputText = if ($output) { ($output | Out-String) } else { "" }

        if ($outputText -match '402' -and $outputText -match 'rate limit') {
            $data = Get-ClaudeApiKeys
            $nextIndex = $data.current_index + 1
            if ($nextIndex -ge $data.keys.Count) {
                Write-Host "[claude] All keys exhausted. Run 'claudeapi' to add more." -ForegroundColor Red
                Set-RotateFlag
                $output | Write-Output
                return $exitCode
            }
            $data.current_index = $nextIndex
            Save-ClaudeApiKeys $data
            $k = $data.keys[$nextIndex]
            $p = if ($k -is [PSCustomObject]) { $k.provider } else { Detect-Provider $k }
            Update-ClaudeSettings $k.key $p
            Write-Host "[claude] 402 — switched to key #$($nextIndex+1)/$($data.keys.Count)" -ForegroundColor Yellow
            continue
        }

        $output | Write-Output
        return $exitCode
    }
    return 1
}

# --- Main -------------------------------------------------------------------

Initialize-Store

if (-not $Args -or $Args.Count -eq 0) {
    Show-Tui
    return
}

$cmd = $Args[0]
switch ($cmd) {
    'help' { Show-Help }
    'list' { Show-List }
    'status' { Show-Status }
    'add' {
        if ($Args.Count -lt 3) {
            Write-Host 'Usage: claudeapi add <name> <key>' -ForegroundColor Yellow
            return
        }
        $name = $Args[1]
        $key  = $Args[2].Trim().Trim('"', "'")
        $provider = Detect-Provider $key
        if (-not $provider) {
            Write-Host "Cannot detect provider for this key (expected aero_live__* or fe_oa_*)" -ForegroundColor Red
            return
        }
        $store = Read-Store
        $entry = [PSCustomObject]@{ name = $name; key = $key; provider = $provider }
        $store.keys = @($store.keys) + @($entry)
        if ($store.keys.Count -eq 1) { $store.current_index = 0 }
        Write-Store $store
        Write-Host "Added '$name' ($provider)." -ForegroundColor Green
    }
    'remove' {
        if ($Args.Count -lt 2) {
            Write-Host 'Usage: claudeapi remove <name>' -ForegroundColor Yellow
            return
        }
        $name = $Args[1]
        $store = Read-Store
        $newKeys = @()
        $found = $false
        foreach ($entry in $store.keys) {
            $n = if ($entry -is [PSCustomObject]) { $entry.name } else { '' }
            if ($n -eq $name) { $found = $true; continue }
            $newKeys += $entry
        }
        if (-not $found) {
            Write-Host "Key '$name' not found." -ForegroundColor Red
            return
        }
        $store.keys = $newKeys
        if ($store.current_index -ge $store.keys.Count) {
            $store.current_index = [Math]::Max(0, $store.keys.Count - 1)
        }
        Write-Store $store
        Write-Host "Removed '$name'." -ForegroundColor Green
    }
    'active' {
        if ($Args.Count -lt 2) {
            Write-Host 'Usage: claudeapi active <name>' -ForegroundColor Yellow
            return
        }
        $name = $Args[1]
        $store = Read-Store
        for ($i = 0; $i -lt $store.keys.Count; $i++) {
            $entry = $store.keys[$i]
            $n = if ($entry -is [PSCustomObject]) { $entry.name } else { '' }
            if ($n -eq $name) {
                $store.current_index = $i
                Write-Store $store
                $k = if ($entry -is [PSCustomObject]) { $entry.key } else { $entry }
                $p = if ($entry -is [PSCustomObject]) { $entry.provider } else { Detect-Provider $k }
                Update-ClaudeSettings $k $p
                Write-Host "Active: $name ($p)" -ForegroundColor Green
                return
            }
        }
        Write-Host "Key '$name' not found." -ForegroundColor Red
    }
    'provider' {
        if ($Args.Count -lt 2) {
            Write-Host 'Usage: claudeapi provider <aerolink|freemodel>' -ForegroundColor Yellow
            return
        }
        $target = $Args[1].ToLower()
        if (-not $Script:Providers[$target]) {
            Write-Host "Unknown provider: $target. Options: aerolink, freemodel" -ForegroundColor Red
            return
        }
        $store = Read-Store
        for ($i = 0; $i -lt $store.keys.Count; $i++) {
            $entry = $store.keys[$i]
            $p = if ($entry -is [PSCustomObject]) { $entry.provider } else { Detect-Provider $entry }
            if ($p -eq $target) {
                $store.current_index = $i
                Write-Store $store
                $k = if ($entry -is [PSCustomObject]) { $entry.key } else { $entry }
                Update-ClaudeSettings $k $target
                Write-Host "Switched to $($Script:Providers[$target].name) ($($entry.name))" -ForegroundColor Green
                return
            }
        }
        Write-Host "No $target keys saved." -ForegroundColor Yellow
    }
    'claude' {
        $rest = if ($Args.Count -gt 1) { $Args[1..($Args.Count-1)] } else { @() }
        Invoke-ClaudeWrapper @rest
    }
    default {
        Write-Host "Unknown command: $cmd" -ForegroundColor Red
        Show-Help
    }
}
