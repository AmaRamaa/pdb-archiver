<#
.SYNOPSIS
    Live state console for the PDB Archiver.

.DESCRIPTION
    Shows, refreshed every second: whether the background program is running, what it is doing right now,
    which files it is waiting for or uploading, the last upload and the last error, and the latest log lines.
    It reads state\status.json (rewritten by Upload-ToSupabase.ps1 about once a second) and the newest log file.
    Leave it open on screen; Ctrl+C closes it. -Once prints a single frame and exits.
#>
[CmdletBinding()]
param(
    [string]$ConfigPath,
    [int]$RefreshSeconds = 1,
    [switch]$Once
)

$ErrorActionPreference = 'Stop'
$taskName = 'PDB Supabase Archiver'
# $PSScriptRoot is empty inside a param() default on some Windows PowerShell builds, so the default is set here.
$here = if ($PSScriptRoot) { $PSScriptRoot } elseif ($PSCommandPath) { Split-Path -Parent $PSCommandPath } else { (Get-Location).Path }
if (-not $ConfigPath) { $ConfigPath = Join-Path $here 'config.json' }
$cfg = $null
try { $cfg = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json } catch { }
$stateDir   = if ($cfg -and $cfg.StateFolder) { $cfg.StateFolder } else { Join-Path $here 'state' }
$logDir     = if ($cfg -and $cfg.LogFolder)   { $cfg.LogFolder }   else { Join-Path $here 'logs' }
$statusFile = Join-Path $stateDir 'status.json'
$interactive = (-not $Once) -and (-not [Console]::IsOutputRedirected)
$script:taskText = ''
$script:taskAt = [datetime]::MinValue

function Read-Status {
    for ($i = 0; $i -lt 3; $i++) {
        if (-not (Test-Path -LiteralPath $statusFile)) { return $null }
        try { return (Get-Content -LiteralPath $statusFile -Raw | ConvertFrom-Json) } catch { Start-Sleep -Milliseconds 150 }
    }
    return $null
}

function Format-Ago([double]$Seconds) {
    if ($Seconds -lt 90) { return ('{0:N0} s' -f $Seconds) }
    if ($Seconds -lt 5400) { return ('{0:N0} min' -f ($Seconds / 60)) }
    if ($Seconds -lt 172800) { return ('{0:N1} h' -f ($Seconds / 3600)) }
    return ('{0:N1} days' -f ($Seconds / 86400))
}

function Get-TaskText {
    # Best effort: Windows may hide an administrator-created task from a normal console.
    if (((Get-Date) - $script:taskAt).TotalSeconds -lt 10) { return $script:taskText }
    $script:taskAt = Get-Date
    try { $script:taskText = 'Windows task "{0}": {1}' -f $taskName, (Get-ScheduledTask -TaskName $taskName -ErrorAction Stop).State }
    catch { $script:taskText = 'Windows task "{0}": not visible from this console (not installed, or run this console as administrator to see it)' -f $taskName }
    return $script:taskText
}

function Get-Frame([int]$MaxFiles, [int]$MaxLog) {
    $f = New-Object System.Collections.ArrayList
    function Add-L([string]$Text, [string]$Color = 'Gray') { [void]$f.Add(@($Text, $Color)) }
    $now = Get-Date
    $s = Read-Status

    Add-L ('PDB ARCHIVER - LIVE STATE{0}{1:yyyy-MM-dd HH:mm:ss}' -f (' ' * 40), $now) 'White'
    Add-L ('=' * 100) 'DarkGray'

    if (-not $s) {
        Add-L 'STATUS    : NO STATUS YET' 'Red'
        Add-L "             The background program has not written its status file: $statusFile" 'Gray'
        Add-L '             Either it is not running (start it: settings window > Run it > Install), or it is an older version' 'Gray'
        Add-L '             of the program (copy the new files over and Install again), or it runs from a different folder.' 'Gray'
        Add-L (Get-TaskText) 'Gray'
    } else {
        $updated = [datetime]$s.updatedAt
        $age = ($now - $updated).TotalSeconds
        $alive = [bool](Get-Process -Id ([int]$s.pid) -ErrorAction SilentlyContinue)
        $limit = [Math]::Max(120, 6 * [int]$s.pollSeconds)
        if ($alive -and $age -le $limit) {
            Add-L ('STATUS    : RUNNING  - updated {0} ago, checks the folder every {1} s' -f (Format-Ago $age), $s.pollSeconds) 'Green'
        } elseif ($alive) {
            Add-L ('STATUS    : NOT RESPONDING  - the program exists but has not updated for {0}' -f (Format-Ago $age)) 'Yellow'
        } else {
            Add-L ('STATUS    : NOT RUNNING  - the program ended; last update {0} ago' -f (Format-Ago $age)) 'Red'
            Add-L '             It restarts by itself at boot and within 5 minutes through the watchdog task.' 'Gray'
            Add-L '             If this stays red: settings window > Run it, and read the log lines below.' 'Gray'
        }
        $actColor = if ($s.activity -match '^Uploading') { 'Cyan' } elseif ($s.activity -match 'WAITING|Cannot|retry') { 'Yellow' } else { 'White' }
        Add-L ('ACTIVITY  : {0}' -f $s.activity) $actColor
        Add-L ('WATCHING  : {0}   ({1})   after upload: {2}' -f $s.source, $s.pattern, $s.afterUpload) 'Gray'
        Add-L ('SENDING TO: {0}' -f $s.destination) 'Gray'
        $since = [datetime]$s.startedAt
        Add-L ('RUNNING   : since {0:yyyy-MM-dd HH:mm} ({1}), {2:N0} checks, {3} file(s) archived, {4} failure(s), memory {5} MB' -f $since, (Format-Ago (($now - $since).TotalSeconds)), $s.passes, $s.archived, $s.failures, $s.memoryMB) 'Gray'
        Add-L ('PROGRAM   : program file dated {0:yyyy-MM-dd HH:mm}' -f [datetime]$s.programDated) 'Gray'
        if ($s.lastUpload) {
            $lu = $s.lastUpload
            Add-L ('LAST UPLOAD: {0}  {1} MB  at {2:yyyy-MM-dd HH:mm:ss}  ({3} s)' -f $lu.name, $lu.sizeMB, [datetime]$lu.at, $lu.seconds) 'Green'
            Add-L ('             -> {0}   [storage: {1}, row: {2}]' -f $lu.path, $lu.storage, $lu.row) 'DarkGreen'
        } else {
            Add-L 'LAST UPLOAD: none since the program started' 'Gray'
        }
        if ($s.lastError) {
            $le = $s.lastError
            $m = [string]$le.message; if ($m.Length -gt 160) { $m = $m.Substring(0, 160) + '...' }
            Add-L ('LAST ERROR : {0:HH:mm:ss}  {1}  {2}' -f [datetime]$le.at, $le.file, $m) 'Red'
        } else {
            Add-L 'LAST ERROR : none since the program started' 'Gray'
        }
        if ($s.cleanup) {
            $c = $s.cleanup
            $on = @(); if ($c.supabase) { $on += 'Supabase' }; if ($c.local) { $on += 'local folder' }
            if ($on.Count) {
                Add-L ('CLEAN-UP  : month-end clean-up ON for {0} (keeps first + last file of each finished month; from day {1} of the next month)' -f ($on -join ' and '), $c.afterDay) 'Gray'
                Add-L ('             last run: {0}' -f $(if ($c.lastRun) { "$($c.lastRun) - $($c.lastResult)" } else { 'not yet (it runs once a day at night)' })) 'DarkGray'
            } else {
                Add-L 'CLEAN-UP  : month-end clean-up is OFF (nothing is ever deleted)' 'DarkGray'
            }
        }
        Add-L (Get-TaskText) 'DarkGray'
    }

    Add-L '' 'Gray'
    Add-L ('-- FILES IN THE WATCHED FOLDER, NOT UPLOADED YET ' + ('-' * 51)) 'DarkGray'
    $files = if ($s) { @($s.files) } else { @() }
    if ($files.Count -eq 0) {
        Add-L '  (none - when a new file is saved it appears here, then is uploaded)' 'Gray'
    } else {
        Add-L ('  {0,-34} {1,10}  {2,-16}  {3,-9}  {4}' -f 'FILE', 'SIZE', 'FILE DATE', 'STATE', 'DETAIL') 'DarkGray'
        foreach ($e in ($files | Select-Object -First $MaxFiles)) {
            $n = [string]$e.name; if ($n.Length -gt 34) { $n = $n.Substring(0, 31) + '...' }
            $c = switch ($e.state) { 'uploading' { 'Cyan' } 'waiting' { 'Yellow' } 'locked' { 'Yellow' } 'retry' { 'Red' } default { 'Green' } }
            Add-L ('  {0,-34} {1,7:N1} MB  {2:yyyy-MM-dd HH:mm}  {3,-9}  {4}' -f $n, $e.sizeMB, [datetime]$e.modified, $e.state, $e.detail) $c
        }
        if ($files.Count -gt $MaxFiles) { Add-L ('  ... and {0} more' -f ($files.Count - $MaxFiles)) 'Gray' }
    }

    Add-L '' 'Gray'
    $logFile = $null
    if (Test-Path -LiteralPath $logDir) { $logFile = Get-ChildItem -LiteralPath $logDir -Filter 'upload-*.log' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1 }
    Add-L ('-- LATEST LOG LINES ({0}) {1}' -f $(if ($logFile) { $logFile.Name } else { 'no log yet' }), ('-' * 60)) 'DarkGray'
    if ($logFile) {
        try {
            foreach ($line in @(Get-Content -LiteralPath $logFile.FullName -Tail $MaxLog -ErrorAction Stop)) {
                $c = if ($line -match '\[ERROR\]') { 'Red' } elseif ($line -match '\[WARN\]') { 'Yellow' } elseif ($line -match 'Archived|Moved') { 'Green' } else { 'Gray' }
                Add-L ('  ' + $line) $c
            }
        } catch { Add-L '  (log is busy, will show on the next refresh)' 'Gray' }
    }
    if ($interactive) {
        Add-L '' 'Gray'
        Add-L 'Refreshes every second. Close with Ctrl+C. If the screen freezes after you click in it, press Enter (Windows pauses a console while text is selected).' 'DarkGray'
    }
    return $f.ToArray()
}

if (-not $interactive) {
    foreach ($l in (Get-Frame 10 12)) { $l[0] }
    return
}

try { $Host.UI.RawUI.WindowTitle = 'PDB Archiver - live state' } catch { }
try { Clear-Host; [Console]::CursorVisible = $false } catch { }
try {
    while ($true) {
        $raw = $Host.UI.RawUI
        $width = [Math]::Max(60, $raw.WindowSize.Width - 1)
        $height = $raw.WindowSize.Height
        $frame = Get-Frame ([Math]::Min(8, [Math]::Max(2, $height - 30))) ([Math]::Max(3, $height - 26))
        $raw.CursorPosition = New-Object System.Management.Automation.Host.Coordinates(0, 0)
        $n = 0
        foreach ($l in $frame) {
            if ($n -ge $height - 2) { break }
            $t = [string]$l[0]
            if ($t.Length -gt $width) { $t = $t.Substring(0, $width) }
            Write-Host $t.PadRight($width) -ForegroundColor $l[1]
            $n++
        }
        for (; $n -lt $height - 2; $n++) { Write-Host (' ' * $width) }
        $raw.CursorPosition = New-Object System.Management.Automation.Host.Coordinates(0, 0)
        Start-Sleep -Seconds $RefreshSeconds
    }
} finally {
    try { [Console]::CursorVisible = $true } catch { }
}
