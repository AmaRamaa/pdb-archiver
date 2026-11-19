<#
.SYNOPSIS
    Rebuilds PdbArchiver-Setup.exe, PdbArchiver-Live.exe and PdbArchiver-Update.exe from the sources in the launchers folder.

.DESCRIPTION
    Uses the C# compiler that is part of Windows (.NET Framework 4, csc.exe): nothing to download or install.
    Use it if an antivirus removed an .exe: an .exe built on your own PC has no "downloaded from the internet" mark.
    Right-click this file > Run with PowerShell. (The updater runs it with -NoPause after an update that changed a launcher.)
#>
[CmdletBinding()]
param([switch]$NoPause)

$ErrorActionPreference = 'Stop'
$root = if ($PSScriptRoot) { $PSScriptRoot } elseif ($PSCommandPath) { Split-Path -Parent $PSCommandPath } else { (Get-Location).Path }
try {
    $csc = @("$env:WINDIR\Microsoft.NET\Framework64\v4.0.30319\csc.exe", "$env:WINDIR\Microsoft.NET\Framework\v4.0.30319\csc.exe") |
        Where-Object { Test-Path $_ } | Select-Object -First 1
    if (-not $csc) { throw 'The Windows C# compiler (csc.exe from .NET Framework 4) was not found on this PC.' }

    & $csc /nologo /target:winexe /optimize+ "/out:$root\PdbArchiver-Setup.exe" /reference:System.Windows.Forms.dll "$root\launchers\SetupLauncher.cs"
    if ($LASTEXITCODE -ne 0) { throw 'Compiling the settings launcher failed.' }
    & $csc /nologo /target:exe /optimize+ "/out:$root\PdbArchiver-Live.exe" "$root\launchers\LiveLauncher.cs"
    if ($LASTEXITCODE -ne 0) { throw 'Compiling the live console launcher failed.' }
    & $csc /nologo /target:exe /optimize+ "/out:$root\PdbArchiver-Update.exe" "$root\launchers\UpdateLauncher.cs"
    if ($LASTEXITCODE -ne 0) { throw 'Compiling the update launcher failed.' }

    Write-Host ''
    Write-Host 'Built PdbArchiver-Setup.exe, PdbArchiver-Live.exe and PdbArchiver-Update.exe in:' -ForegroundColor Green
    Write-Host "  $root"
} catch {
    Write-Host "FAILED: $($_.Exception.Message)" -ForegroundColor Red
}
if (-not $NoPause -and $Host.Name -eq 'ConsoleHost' -and -not [Console]::IsInputRedirected) { Read-Host 'Press Enter to close' | Out-Null }
