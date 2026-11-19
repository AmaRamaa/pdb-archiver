#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Registers Upload-ToSupabase.ps1 as a Windows scheduled task that starts at boot and keeps running.

.DESCRIPTION
    Runs as SYSTEM, so it works with nobody logged in. Starts at every boot, has no run-time limit (Windows
    would otherwise stop a task after 72 hours), and a 5-minute watchdog restarts it if it ever stops.
    The source folder must be on a local disk (SYSTEM cannot see mapped network drives).
    Re-run to update the task; use -Remove to uninstall it.
    The outcome (OK / FAILED and why) is also written to install-result.txt, which the settings window shows.
#>
[CmdletBinding()]
param(
    [string]$TaskName = 'PDB Supabase Archiver',
    [switch]$Remove
)

$ErrorActionPreference = 'Stop'
$resultFile = Join-Path $PSScriptRoot 'install-result.txt'

function Write-Result([string]$Status, [string]$Message) {
    # The elevated PowerShell window closes by itself, so this file is how the settings window learns what happened.
    try { Set-Content -LiteralPath $resultFile -Value @($Status, (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message) -Encoding ASCII } catch { }
}

try {
    if (-not (Get-Command Register-ScheduledTask -ErrorAction SilentlyContinue)) {
        throw 'This Windows has no Register-ScheduledTask command (it needs Windows 8 / Server 2012 or newer).'
    }

    if ($Remove) {
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
        Write-Result 'REMOVED' "Removed the scheduled task '$TaskName'."
        Write-Host "Removed scheduled task '$TaskName'."
        return
    }

    $script  = Join-Path $PSScriptRoot 'Upload-ToSupabase.ps1'
    $secrets = Join-Path $PSScriptRoot 'secrets.json'
    if (-not (Test-Path -LiteralPath $secrets)) {
        throw 'secrets.json was not found next to the program. Save the settings in the window first (or copy secrets.example.json to secrets.json and fill in the uploader login).'
    }

    # Only SYSTEM and Administrators may read the uploader password (SIDs, so it works on any Windows language).
    $lockNote = ''
    $icaclsOut = icacls $secrets /inheritance:r /grant:r '*S-1-5-18:(R)' '*S-1-5-32-544:(F)'
    if ($LASTEXITCODE -ne 0) { $lockNote = " Warning: could not restrict access to secrets.json ($($icaclsOut -join ' '))." }

    $action    = New-ScheduledTaskAction -Execute 'powershell.exe' -WorkingDirectory $PSScriptRoot `
        -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$script`""
    # Two triggers: start at boot, and a watchdog that tries to start it every 5 minutes. While the program is
    # running the extra starts are ignored (MultipleInstances IgnoreNew); if it ever died, it is back within 5 minutes.
    $startup   = New-ScheduledTaskTrigger -AtStartup
    $watchdog  = New-ScheduledTaskTrigger -Once -At (Get-Date).Date -RepetitionInterval (New-TimeSpan -Minutes 5)
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $settings  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
        -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1)

    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger @($startup, $watchdog) -Principal $principal -Settings $settings -Force | Out-Null
    # A copy that is already running keeps its old settings and a second start is ignored, so stop it first.
    Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 2
    Start-ScheduledTask -TaskName $TaskName
    $state = (Get-ScheduledTask -TaskName $TaskName).State

    $message = "Installed '$TaskName' (state: $state). It starts at every boot, and a watchdog restarts it within 5 minutes if it stops.$lockNote"
    Write-Result 'OK' $message
    Write-Host $message
    Write-Host "Logs: $(Join-Path $PSScriptRoot 'logs')"
} catch {
    $detail = "$($_.Exception.Message) [Windows $([Environment]::OSVersion.Version), PowerShell $($PSVersionTable.PSVersion), script line $($_.InvocationInfo.ScriptLineNumber)]"
    Write-Result 'FAILED' $detail
    Write-Host "FAILED: $detail" -ForegroundColor Red
    exit 1
}
