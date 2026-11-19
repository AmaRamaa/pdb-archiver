<#
.SYNOPSIS
    Development PC only: checks every script for errors, commits all changes and pushes them, so the other PC can pull them with Update-Archiver.

.DESCRIPTION
    1. Parses every .ps1 and refuses to publish if one has a syntax error (the updater on the other PC would refuse it too).
    2. Commits every change in this folder with your message (config.json, secrets.json, logs and the .exe files are not part of the repository).
    3. Pushes to the remote named "origin". Commits that were made earlier but never pushed are pushed too.
       If there is no remote yet it says how to add one and stops after the commit.

    Publish-Update.ps1 -Message "Add the month-end clean-up"
    -NoPush   commit only
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Message,
    [switch]$NoPush
)

$ErrorActionPreference = 'Stop'
$here = if ($PSScriptRoot) { $PSScriptRoot } elseif ($PSCommandPath) { Split-Path -Parent $PSCommandPath } else { (Get-Location).Path }

function Invoke-Git {
    # git writes harmless warnings (for example about line endings) and its progress to stderr. Windows PowerShell can turn that into an
    # error when the output is redirected, so only the exit code decides whether a git command failed.
    $old = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $out = & git @args 2>&1 } finally { $ErrorActionPreference = $old }
    $script:gitExit = $LASTEXITCODE
    return @($out | ForEach-Object { "$_" })
}

function Push-IfNeeded {
    $remote = @(Invoke-Git remote)
    if ($remote -notcontains 'origin') {
        Write-Host 'No remote named "origin" yet, so nothing was pushed. Create the GitHub repository and connect it once:' -ForegroundColor Yellow
        Write-Host '  gh repo create <name> --private --source . --remote origin --push'
        return
    }
    $ahead = @(Invoke-Git rev-list --count '@{u}..HEAD')
    $count = if ($script:gitExit -eq 0 -and $ahead.Count) { [int]$ahead[0] } else { 1 }     # no upstream yet: push to create it
    if ($count -eq 0) { Write-Host 'GitHub already has everything.' -ForegroundColor Green; return }
    $o = Invoke-Git push -u origin HEAD
    @($o | Where-Object { $_ -notmatch '^warning:' }) | ForEach-Object { Write-Host "  $_" -ForegroundColor DarkGray }
    if ($script:gitExit -ne 0) { throw 'git push failed (see the message above).' }
    Write-Host "Published $count commit(s). On the other PC run PdbArchiver-Update.exe to get them." -ForegroundColor Green
}

try {
    if (-not (Get-Command git -ErrorAction SilentlyContinue)) { throw 'git is not installed on this PC.' }
    Set-Location -LiteralPath $here
    if (-not (Test-Path -LiteralPath (Join-Path $here '.git'))) { throw 'This folder is not a git repository yet (run: git init -b main).' }

    $bad = @()
    foreach ($f in Get-ChildItem -LiteralPath $here -Recurse -File -Filter *.ps1 | Where-Object { $_.FullName -notmatch '\\\.git\\' }) {
        $errs = $null; $tok = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$tok, [ref]$errs)
        if ($errs.Count) { $bad += "$($f.Name) line $($errs[0].Extent.StartLineNumber): $($errs[0].Message)" }
    }
    if ($bad.Count) { throw "Not published: script errors found:`n  $($bad -join "`n  ")" }
    Write-Host 'All scripts parse without errors.' -ForegroundColor Green

    $status = @(Invoke-Git status --porcelain | Where-Object { $_ -and $_ -notmatch '^warning:' })
    if ($script:gitExit -ne 0) { throw "git status failed: $($status -join ' ')" }
    if ($status.Count -gt 0) {
        Write-Host "$($status.Count) changed file(s):"
        $status | ForEach-Object { Write-Host "  $_" }
        $o = Invoke-Git add -A
        if ($script:gitExit -ne 0) { throw "git add failed: $($o -join ' ')" }
        $o = Invoke-Git commit -m $Message
        if ($script:gitExit -ne 0) { throw "git commit failed: $($o -join ' ')" }
        $sha = @(Invoke-Git rev-parse --short HEAD)[0].Trim()
        Write-Host "Committed $sha - $Message" -ForegroundColor Green
    } else {
        Write-Host 'No new changes to commit.'
    }

    if ($NoPush) { Write-Host 'Not pushed (-NoPush).'; exit 0 }
    Push-IfNeeded
} catch {
    Write-Host "FAILED: $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
