<#
.SYNOPSIS
    FreeModels API manager + local proxy with auto key rotation.

.DESCRIPTION
    Manages a dictionary of API keys for freemodel.dev.
      * TUI: view / add / delete / set active / start-stop proxy.
      * Local HTTP proxy on http://localhost:17890 that forwards to freemodel.dev
        and auto-switches the active key on 429 / 402 / 403 / 5xx.

    For OpenCode, point the provider's baseURL to http://localhost:17890
    (or http://localhost:17890/v1 for the OpenAI-compatible one).

    Made by KebiLab
#>

[CmdletBinding()]
param(
    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$Args
)

# --- Assemblies -------------------------------------------------------------

try { Add-Type -AssemblyName System.Net.Http } catch { }
try { [System.Net.Http.HttpMethod] | Out-Null } catch { }

# --- Configuration ----------------------------------------------------------

$Script:StoreDir           = Join-Path $env:USERPROFILE '.config\freemodelapi'
$Script:StorePath          = Join-Path $Script:StoreDir 'store.json'
$Script:ProxyLogPath       = Join-Path $Script:StoreDir 'proxy.log'
$Script:DefaultPort        = 17890
$Script:AnthropicHost      = 'cc.freemodel.dev'
$Script:OpenAIHost         = 'api.freemodel.dev'
$Script:ExhaustedCodes     = @(401, 429, 402, 403)
$Script:Treat5xxAsExhausted = $true
$Script:CooldownMinutes    = 5
$Script:MaxRetries         = 8

# --- Store helpers ----------------------------------------------------------

function Initialize-Store {
    if (-not (Test-Path $Script:StoreDir)) {
        New-Item -ItemType Directory -Path $Script:StoreDir -Force | Out-Null
    }
    if (-not (Test-Path $Script:StorePath)) {
        $initial = [ordered]@{
            active = ''
            keys   = [ordered]@{}
            proxy  = [ordered]@{
                port    = $Script:DefaultPort
                running = $false
                pid     = $null
            }
            stats  = [ordered]@{
                total_requests = 0
                switches       = 0
                last_switch    = $null
            }
        }
        ($initial | ConvertTo-Json -Depth 10) | Set-Content -Path $Script:StorePath -Encoding UTF8
    }
}

function Read-Store {
    $tries = 0
    while ($tries -lt 8) {
        try {
            $raw = Get-Content -Path $Script:StorePath -Raw -Encoding UTF8 -ErrorAction Stop
            return $raw | ConvertFrom-Json
        } catch {
            $tries++
            Start-Sleep -Milliseconds 80
        }
    }
    throw "Failed to read store at $Script:StorePath"
}

function Write-Store([PSCustomObject]$Store) {
    $tempPath = "$Script:StorePath.tmp"
    ($Store | ConvertTo-Json -Depth 10) | Set-Content -Path $tempPath -Encoding UTF8 -ErrorAction Stop
    Move-Item -Path $tempPath -Destination $Script:StorePath -Force -ErrorAction Stop
}

function Get-Key-By-Name($Store, [string]$Name) {
    foreach ($p in $Store.keys.PSObject.Properties) {
        if ($p.Name -eq $Name) { return $p.Value }
    }
    return $null
}

function Test-Key-Available($KeyData) {
    if ($null -eq $KeyData) { return $false }
    if ($KeyData.status -ne 'exhausted') { return $true }
    if (-not $KeyData.exhausted_at) { return $true }
    try {
        $exhTime = [DateTime]::Parse($KeyData.exhausted_at)
    } catch { return $true }
    return ((Get-Date) - $exhTime).TotalMinutes -ge $Script:CooldownMinutes
}

function Get-Next-Available-Key($Store, [hashtable]$Tried) {
    foreach ($p in $Store.keys.PSObject.Properties) {
        if ($Tried.ContainsKey($p.Name)) { continue }
        if (Test-Key-Available $p.Value) { return $p.Name }
    }
    return $null
}

function Mask-Key([string]$Key) {
    if ([string]::IsNullOrEmpty($Key)) { return '(empty)' }
    if ($Key.Length -le 12) { return '*' * $Key.Length }
    return $Key.Substring(0, 5) + '...' + $Key.Substring($Key.Length - 4)
}

function Write-Proxy-Log($Message) {
    $line = "[{0}] {1}" -f (Get-Date).ToString('o'), $Message
    try { Add-Content -Path $Script:ProxyLogPath -Value $line -Encoding UTF8 } catch { }
}

# --- Proxy management -------------------------------------------------------

function Test-Proxy-Running($Store) {
    if (-not $Store.proxy.running -or -not $Store.proxy.pid) { return $false }
    $proc = Get-Process -Id $Store.proxy.pid -ErrorAction SilentlyContinue
    return $null -ne $proc
}

function Start-Proxy-Background {
    $store = Read-Store
    if (Test-Proxy-Running $store) {
        Write-Host "Proxy already running (PID $($store.proxy.pid))" -ForegroundColor Yellow
        return
    }
    $port       = [int]$store.proxy.port
    $scriptPath = $PSCommandPath
    if (-not $scriptPath -or -not (Test-Path $scriptPath)) {
        Write-Host "Cannot determine script path for background launch." -ForegroundColor Red
        return
    }
    $argList = @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass',
        '-File', "`"$scriptPath`"",
        'proxy', '--port', "$port"
    )
    $proc = Start-Process -FilePath 'powershell.exe' -ArgumentList $argList -WindowStyle Hidden -PassThru
    $store.proxy.running = $true
    $store.proxy.pid     = $proc.Id
    Write-Store $store
    Write-Host "Proxy started (PID $($proc.Id), port $port)" -ForegroundColor Green
    Write-Proxy-Log "Started PID=$($proc.Id) port=$port"
}

function Stop-Proxy-Background {
    $store = Read-Store
    if ($store.proxy.pid) {
        try {
            Stop-Process -Id $store.proxy.pid -Force -ErrorAction Stop
        } catch {
            Write-Host "PID $($store.proxy.pid) not running." -ForegroundColor DarkGray
        }
    }
    $store.proxy.running = $false
    $store.proxy.pid     = $null
    Write-Store $store
    Write-Host "Proxy stopped." -ForegroundColor Green
    Write-Proxy-Log "Stopped"
}

function Run-Proxy-Foreground([int]$Port) {
    $listener = New-Object System.Net.HttpListener
    $prefix   = "http://localhost:$Port/"
    $listener.Prefixes.Add($prefix)
    try {
        $listener.Start()
    } catch {
        Write-Host "Failed to start proxy on $prefix`:`n$_" -ForegroundColor Red
        return
    }
    Write-Host "Proxy listening on $prefix" -ForegroundColor Green
    Write-Host "Press Ctrl+C to stop." -ForegroundColor DarkGray
    Write-Proxy-Log "Foreground start port=$Port"

    $client = New-Object System.Net.Http.HttpClient
    $client.Timeout = [TimeSpan]::FromMinutes(10)

    try {
        while ($listener.IsListening) {
            $context = $listener.GetContext()
            try {
                Invoke-ProxyRequest -Context $context -Client $client
            } catch {
                Write-Host "Request error: $_" -ForegroundColor Red
                Write-Proxy-Log "Request error: $_"
                try {
                    $context.Response.StatusCode = 502
                    $context.Response.Close()
                } catch { }
            }
        }
    } finally {
        $listener.Stop()
        $client.Dispose()
        Write-Host "Proxy stopped." -ForegroundColor Yellow
        Write-Proxy-Log "Foreground stop"
    }
}

function Invoke-ProxyRequest {
    param($Context, $Client)

    $request  = $Context.Request
    $response = $Context.Response
    $path     = $request.Url.AbsolutePath
    $method   = $request.HttpMethod

    $isAnthropic = $false
    if ($request.Headers['anthropic-version']) { $isAnthropic = $true }
    elseif ($path -eq '/v1/messages')            { $isAnthropic = $true }

    $upstreamHost = if ($isAnthropic) { $Script:AnthropicHost } else { $Script:OpenAIHost }
    $upstream     = "https://$upstreamHost$path"

    $body = $null
    if ($request.HasEntityBody) {
        $reader = New-Object System.IO.StreamReader($request.InputStream, $request.ContentEncoding)
        $body   = $reader.ReadToEnd()
        $reader.Close()
    }

    $store = Read-Store
    if ([string]::IsNullOrEmpty($store.active) -or -not (Get-Key-By-Name $store $store.active)) {
        Write-Proxy-ErrorResponse $response 500 'No active API key configured. Run "freemodelapi" to add one.'
        return
    }

    $tried          = @{}
    $lastError      = 'unknown'
    $originalActive = $store.active
    $switched       = $false

    for ($i = 0; $i -lt $Script:MaxRetries; $i++) {
        if ($i -eq 0) {
            $currentKeyName = $store.active
        } else {
            $currentKeyName = Get-Next-Available-Key $store $tried
            if (-not $currentKeyName) { break }
            $store.active = $currentKeyName
            $switched = $true
        }
        if ($tried.ContainsKey($currentKeyName)) { continue }
        $tried[$currentKeyName] = $true

        $keyData = Get-Key-By-Name $store $currentKeyName
        if (-not $keyData) { continue }
        $currentKey = $keyData.key

        try {
            $httpMethod = switch ($method.ToUpper()) {
                'GET'     { [System.Net.Http.HttpMethod]::Get }
                'POST'    { [System.Net.Http.HttpMethod]::Post }
                'PUT'     { [System.Net.Http.HttpMethod]::Put }
                'DELETE'  { [System.Net.Http.HttpMethod]::Delete }
                'HEAD'    { [System.Net.Http.HttpMethod]::Head }
                'OPTIONS' { [System.Net.Http.HttpMethod]::Options }
                default   { New-Object System.Net.Http.HttpMethod($method) }
            }
            $upstreamReq = New-Object System.Net.Http.HttpRequestMessage(
                $httpMethod,
                $upstream
            )
            if ($isAnthropic) {
                $null = $upstreamReq.Headers.TryAddWithoutValidation('x-api-key', $currentKey)
                $null = $upstreamReq.Headers.TryAddWithoutValidation('anthropic-version', '2023-06-01')
            } else {
                $null = $upstreamReq.Headers.TryAddWithoutValidation('Authorization', "Bearer $currentKey")
            }

            foreach ($h in $request.Headers.AllKeys) {
                if ($h -in @('Authorization', 'x-api-key', 'Host', 'Content-Length', 'Connection')) { continue }
                $values = $request.Headers[$h]
                if (-not $upstreamReq.Headers.TryAddWithoutValidation($h, $values)) {
                    if ($body) {
                        try { $null = $upstreamReq.Content.Headers.TryAddWithoutValidation($h, $values) } catch { }
                    }
                }
            }

            if ($body) {
                $ct = $request.ContentType
                if (-not $ct) { $ct = 'application/json' }
                $content = New-Object System.Net.Http.StringContent($body, [System.Text.Encoding]::UTF8)
                $content.Headers.ContentType = [System.Net.Http.Headers.MediaTypeHeaderValue]::Parse($ct)
                $upstreamReq.Content = $content
            }

            $upstreamResp = $Client.SendAsync(
                $upstreamReq,
                [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead
            ).Result

            $status      = [int]$upstreamResp.StatusCode
            $isExhausted = $Script:ExhaustedCodes -contains $status `
                -or ($Script:Treat5xxAsExhausted -and $status -ge 500 -and $status -lt 600)
            Write-Proxy-Log "key=$currentKeyName -> upstream $upstream -> HTTP $status (anthropic=$isAnthropic)"

            $store.stats.total_requests++

            if (-not $isExhausted) {
                Forward-Response $response $upstreamResp
                $keyData.last_success = (Get-Date).ToString('o')
                $keyData.status       = 'active'
                $keyData.exhausted_at = $null
                $keyData.last_error   = $null
                if ($switched) {
                    Write-Proxy-Log "OK with key=$currentKeyName (was $originalActive)"
                }
                Write-Store $store
                return
            }

            try { $errBody = $upstreamResp.Content.ReadAsStringAsync().Result } catch { $errBody = '' }
            $upstreamResp.Dispose()

            $keyData.status       = 'exhausted'
            $keyData.exhausted_at = (Get-Date).ToString('o')
            $keyData.last_error   = "HTTP $status"
            $lastError            = "HTTP $status"
            $store.stats.switches++
            $store.stats.last_switch = (Get-Date).ToString('o')

            Write-Proxy-Log "Switch: $currentKeyName -> next (HTTP $status). Body: $(
                if ($errBody.Length -gt 200) { $errBody.Substring(0,200) + '...' } else { $errBody }
            )"
        } catch {
            $errMsg             = $_.Exception.Message
            $keyData.status     = 'error'
            $keyData.last_error = $errMsg
            $lastError          = $errMsg
            $store.stats.switches++
            $store.stats.last_switch = (Get-Date).ToString('o')
            Write-Proxy-Log "Error on $currentKeyName : $errMsg"
        }

        Write-Store $store
    }

    Write-Proxy-ErrorResponse $response 502 "All API keys exhausted. Last error: $lastError"
}

function Forward-Response($Response, $UpstreamResponse) {
    $Response.StatusCode = [int]$UpstreamResp.StatusCode
    foreach ($h in $UpstreamResponse.Headers) {
        foreach ($v in $h.Value) {
            try { $Response.Headers.Add($h.Key, $v) } catch { }
        }
    }
    foreach ($h in $UpstreamResponse.Content.Headers) {
        foreach ($v in $h.Value) {
            try { $Response.Headers.Add($h.Key, $v) } catch { }
        }
    }
    $upstreamStream = $UpstreamResponse.Content.ReadAsStreamAsync().Result
    $outputStream   = $Response.OutputStream
    $buffer         = New-Object byte[] 8192
    try {
        while (($read = $upstreamStream.Read($buffer, 0, $buffer.Length)) -gt 0) {
            $outputStream.Write($buffer, 0, $read)
        }
    } finally {
        try { $upstreamStream.Close() } catch { }
        try { $outputStream.Close() }   catch { }
    }
}

function Write-Proxy-ErrorResponse($Response, [int]$Status, [string]$Message) {
    $Response.StatusCode      = $Status
    $Response.ContentType     = 'application/json'
    $payload                  = @{ error = $Message } | ConvertTo-Json -Compress
    $buffer                   = [System.Text.Encoding]::UTF8.GetBytes($payload)
    $Response.ContentLength64 = $buffer.Length
    $Response.OutputStream.Write($buffer, 0, $buffer.Length)
    $Response.OutputStream.Close()
}

# --- TUI --------------------------------------------------------------------

function Render-Screen {
    Clear-Host
    Write-Host "=== FreeModels API Manager ===" -ForegroundColor Cyan
    Write-Host "Store: $Script:StorePath" -ForegroundColor DarkGray

    $store = Read-Store
    $actuallyRunning = Test-Proxy-Running $store
    if ($store.proxy.running -and -not $actuallyRunning) {
        $store.proxy.running = $false
        $store.proxy.pid     = $null
        Write-Store $store
    }

    $proxyLabel = if ($actuallyRunning) { "RUNNING (PID $($store.proxy.pid), port $($store.proxy.port))" } else { "STOPPED" }
    $proxyColor = if ($actuallyRunning) { 'Green' } else { 'Red' }
    Write-Host "Proxy: " -NoNewline
    Write-Host $proxyLabel -ForegroundColor $proxyColor
    Write-Host "Stats: requests=$($store.stats.total_requests), switches=$($store.stats.switches)" -ForegroundColor DarkGray
    Write-Host ""

    Write-Host "Keys:" -ForegroundColor Yellow
    if ($store.keys.PSObject.Properties.Count -eq 0) {
        Write-Host "  (none - press A to add)" -ForegroundColor DarkGray
    } else {
        $i = 0
        foreach ($p in $store.keys.PSObject.Properties) {
            $i++
            $k          = $p.Value
            $marker     = if ($p.Name -eq $store.active) { '*' } else { ' ' }
            $statusColor = switch ($k.status) {
                'active'    { 'Green' }
                'exhausted' { 'Red' }
                'error'     { 'Yellow' }
                default     { 'Gray' }
            }
            Write-Host ("  {0}. {1} " -f $i, $marker) -NoNewline
            Write-Host ("{0,-16}" -f $k.name) -NoNewline
            Write-Host ("[{0,-9}] " -f $k.status) -ForegroundColor $statusColor -NoNewline
            Write-Host (Mask-Key $k.key) -ForegroundColor DarkGray
        }
    }
    Write-Host ""
    Write-Host "[A]dd  [D]elete  [S]et active  [P]roxy toggle  [R]eset exhausted  [Q]uit" -ForegroundColor Cyan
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
    $name = (Read-Host "Name (e.g. main, backup1)").Trim()
    if ([string]::IsNullOrEmpty($name)) { return }
    $key = Read-Host "API key"
    if ([string]::IsNullOrEmpty($key)) { return }

    $store = Read-Store
    if ($store.keys.PSObject.Properties.Name -contains $name) {
        Write-Host "Key '$name' already exists." -ForegroundColor Red
        Start-Sleep -Seconds 1
        return
    }
    $newKey = [PSCustomObject]@{
        name         = $name
        key          = $key
        status       = 'active'
        exhausted_at = $null
        last_success = $null
        last_error   = $null
    }
    $store.keys | Add-Member -NotePropertyName $name -NotePropertyValue $newKey -Force
    if ([string]::IsNullOrEmpty($store.active)) { $store.active = $name }
    Write-Store $store
    Write-Host "Added '$name'." -ForegroundColor Green
    Start-Sleep -Milliseconds 800
}

function Handle-Delete {
    $store = Read-Store
    $names = @($store.keys.PSObject.Properties.Name)
    if ($names.Count -eq 0) {
        Write-Host "No keys to delete." -ForegroundColor Yellow
        Start-Sleep -Seconds 1
        return
    }
    $n = Prompt-Number "Number to delete (empty to cancel)" $names.Count
    if (-not $n) { return }
    $name    = $names[$n - 1]
    $confirm = Read-Host "Delete '$name'? (y/N)"
    if ($confirm.ToLower() -ne 'y') { return }
    $store.keys.PSObject.Properties.Remove($name)
    if ($store.active -eq $name) {
        $remaining = @($store.keys.PSObject.Properties.Name)
        $store.active = if ($remaining.Count -gt 0) { $remaining[0] } else { '' }
    }
    Write-Store $store
    Write-Host "Deleted '$name'." -ForegroundColor Green
    Start-Sleep -Milliseconds 800
}

function Handle-SetActive {
    $store = Read-Store
    $names = @($store.keys.PSObject.Properties.Name)
    if ($names.Count -eq 0) { return }
    $n = Prompt-Number "Number to set active" $names.Count
    if (-not $n) { return }
    $name = $names[$n - 1]
    $store.active = $name
    foreach ($p in $store.keys.PSObject.Properties) {
        if ($p.Value.status -in @('exhausted', 'error')) {
            $p.Value.status       = 'active'
            $p.Value.exhausted_at = $null
            $p.Value.last_error   = $null
        }
    }
    Write-Store $store
    Write-Host "Active: $name." -ForegroundColor Green
    Start-Sleep -Milliseconds 800
}

function Reset-Exhausted {
    $store = Read-Store
    $count = 0
    foreach ($p in $store.keys.PSObject.Properties) {
        if ($p.Value.status -in @('exhausted', 'error')) {
            $p.Value.status       = 'active'
            $p.Value.exhausted_at = $null
            $p.Value.last_error   = $null
            $count++
        }
    }
    Write-Store $store
    Write-Host "Reset $count key(s)." -ForegroundColor Green
    Start-Sleep -Milliseconds 800
}

function Handle-ProxyToggle {
    $store = Read-Store
    if (Test-Proxy-Running $store) { Stop-Proxy-Background }
    else { Start-Proxy-Background }
    Start-Sleep -Milliseconds 500
}

function Show-List {
    $store = Read-Store
    Write-Host ""
    Write-Host "Active: $($store.active)" -ForegroundColor Cyan
    Write-Host ""
    if ($store.keys.PSObject.Properties.Count -eq 0) {
        Write-Host "  (no keys)" -ForegroundColor DarkGray
    } else {
        foreach ($p in $store.keys.PSObject.Properties) {
            $k          = $p.Value
            $marker     = if ($p.Name -eq $store.active) { '*' } else { ' ' }
            $statusColor = switch ($k.status) {
                'active'    { 'Green' }
                'exhausted' { 'Red' }
                'error'     { 'Yellow' }
                default     { 'Gray' }
            }
            Write-Host ("  {0} {1,-16} [{2,-9}] {3}" -f $marker, $k.name, $k.status, (Mask-Key $k.key))
            if ($k.last_error) { Write-Host "      last error: $($k.last_error)" -ForegroundColor DarkGray }
        }
    }
    Write-Host ""
}

function Show-Tui {
    while ($true) {
        Render-Screen
        $choice = Read-Host "`nChoice"
        switch ($choice.Trim().ToUpper()) {
            'A' { Handle-Add }
            'D' { Handle-Delete }
            'S' { Handle-SetActive }
            'P' { Handle-ProxyToggle }
            'R' { Reset-Exhausted }
            'Q' { return }
            ''  { }
            default { Write-Host "Unknown: $choice" -ForegroundColor Yellow; Start-Sleep -Seconds 1 }
        }
    }
}

# --- CLI --------------------------------------------------------------------

function Show-Help {
    @"
freemodelapi - FreeModels API manager + auto-switch proxy

Usage:
  freemodelapi                    Open TUI
  freemodelapi list               List keys
  freemodelapi add <name> <key>   Add a key
  freemodelapi remove <name>      Remove a key
  freemodelapi active <name>      Set active key
  freemodelapi reset              Reset exhausted/error keys
  freemodelapi start              Start proxy in background
  freemodelapi stop               Stop proxy
  freemodelapi status             Show status
  freemodelapi proxy [--port N]   Run proxy in foreground (default $Script:DefaultPort)
  freemodelapi help               This help
"@
}

# --- Main -------------------------------------------------------------------

Initialize-Store

if (-not $Args -or $Args.Count -eq 0) {
    Show-Tui
    return
}

$cmd = $Args[0]
switch ($cmd) {
    'help' {
        Show-Help
    }
    'list' {
        Show-List
    }
    'add' {
        if ($Args.Count -lt 3) {
            Write-Host 'Usage: freemodelapi add <name> <key>' -ForegroundColor Yellow
            return
        }
        $name = $Args[1]
        $key  = $Args[2]
        $store = Read-Store
        if ($store.keys.PSObject.Properties.Name -contains $name) {
            Write-Host "Key '$name' already exists." -ForegroundColor Red
            return
        }
        $store.keys | Add-Member -NotePropertyName $name -NotePropertyValue ([PSCustomObject]@{
            name         = $name
            key          = $key
            status       = 'active'
            exhausted_at = $null
            last_success = $null
            last_error   = $null
        }) -Force
        if ([string]::IsNullOrEmpty($store.active)) { $store.active = $name }
        Write-Store $store
        Write-Host "Added '$name'." -ForegroundColor Green
    }
    'remove' {
        if ($Args.Count -lt 2) {
            Write-Host 'Usage: freemodelapi remove <name>' -ForegroundColor Yellow
            return
        }
        $name  = $Args[1]
        $store = Read-Store
        if (-not ($store.keys.PSObject.Properties.Name -contains $name)) {
            Write-Host "Key '$name' not found." -ForegroundColor Red
            return
        }
        $store.keys.PSObject.Properties.Remove($name)
        if ($store.active -eq $name) {
            $remaining = @($store.keys.PSObject.Properties.Name)
            $store.active = if ($remaining.Count -gt 0) { $remaining[0] } else { '' }
        }
        Write-Store $store
        Write-Host "Removed '$name'." -ForegroundColor Green
    }
    'active' {
        if ($Args.Count -lt 2) {
            Write-Host 'Usage: freemodelapi active <name>' -ForegroundColor Yellow
            return
        }
        $name  = $Args[1]
        $store = Read-Store
        if (-not ($store.keys.PSObject.Properties.Name -contains $name)) {
            Write-Host "Key '$name' not found." -ForegroundColor Red
            return
        }
        $store.active = $name
        Write-Store $store
        Write-Host "Active: $name." -ForegroundColor Green
    }
    'reset' { Reset-Exhausted }
    'start' { Start-Proxy-Background }
    'stop'  { Stop-Proxy-Background }
    'status' {
        $store   = Read-Store
        $running = Test-Proxy-Running $store
        Write-Host "Proxy running: $running"
        if ($running) { Write-Host "PID:  $($store.proxy.pid)" }
        Write-Host "Port: $($store.proxy.port)"
        Write-Host "Active key:    $($store.active)"
        Write-Host "Total requests:$($store.stats.total_requests)"
        Write-Host "Switches:      $($store.stats.switches)"
        Write-Host "Last switch:   $($store.stats.last_switch)"
    }
    'proxy' {
        $port = $Script:DefaultPort
        for ($i = 1; $i -lt $Args.Count; $i++) {
            if ($Args[$i] -eq '--port' -and $i + 1 -lt $Args.Count) {
                $port = [int]$Args[$i + 1]
            }
        }
        Run-Proxy-Foreground $port
    }
    default {
        Write-Host "Unknown command: $cmd" -ForegroundColor Red
        Show-Help
    }
}
