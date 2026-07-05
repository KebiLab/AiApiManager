<#
.SYNOPSIS
    AiApiManager installer.
.DESCRIPTION
    Downloads and installs freemodelapi and claudeapi to ~/.bin/
    and adds it to the user PATH.
    Made by KebiLab
#>

[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$repo = "KebiLab/AiApiManager"
$installDir = Join-Path $env:USERPROFILE "bin"
$files = @(
    "freemodelapi.ps1",
    "freemodelapi.cmd",
    "claudeapi.ps1",
    "claudeapi.cmd"
)

Write-Host "AiApiManager Installer" -ForegroundColor Cyan
Write-Host "Made by KebiLab" -ForegroundColor DarkGray
Write-Host ""

# Create install directory
if (-not (Test-Path $installDir)) {
    New-Item -ItemType Directory -Path $installDir -Force | Out-Null
    Write-Host "Created $installDir" -ForegroundColor Green
}

# Download files
foreach ($file in $files) {
    $url = "https://raw.githubusercontent.com/$repo/main/$file"
    $dest = Join-Path $installDir $file
    Write-Host "Downloading $file..." -NoNewline
    try {
        Invoke-WebRequest -Uri $url -OutFile $dest -UseBasicParsing -ErrorAction Stop
        Write-Host " OK" -ForegroundColor Green
    } catch {
        Write-Host " FAILED: $_" -ForegroundColor Red
        return
    }
}

# Add to PATH if not already
$userPath = [Environment]::GetEnvironmentVariable("PATH", "User")
if ($userPath -notlike "*$installDir*") {
    [Environment]::SetEnvironmentVariable("PATH", "$userPath;$installDir", "User")
    $env:PATH += ";$installDir"
    Write-Host "Added $installDir to PATH" -ForegroundColor Green
} else {
    Write-Host "$installDir already in PATH" -ForegroundColor DarkGray
}

Write-Host ""
Write-Host "Installation complete!" -ForegroundColor Green
Write-Host "Restart your terminal, then run:" -ForegroundColor Yellow
Write-Host "  freemodelapi   # for OpenCode proxy" -ForegroundColor Cyan
Write-Host "  claudeapi      # for Claude Code" -ForegroundColor Cyan
