<#
.SYNOPSIS
    Updates the PDB Archiver on this PC to the newest version from the project's GitHub repository.

.DESCRIPTION
    Settings: update.json next to this file: { "Repo": "owner/name", "Branch": "main" }.
    For a private repository save a read-only token (one line) in a file named github-token.txt next to this script
    (or in the PDB_GITHUB_TOKEN environment variable; secrets.json also works, but it is locked once the background task is installed).

    What it does:
      1. asks GitHub for the newest commit of the branch and compares it with version.json (what is installed now);
      2. downloads that version as a zip and checks every .ps1 in it for syntax errors BEFORE touching anything;
      3. copies the program files it is about to replace into backup\<date-time>\ (the newest 5 backups are kept);
      4. copies the new program files over the old ones. NEVER overwritten: config.json, secrets.json, update.json, logs, state, backup.
         Settings that a new version introduces are added to config.json with safe defaults; your values are kept;
      5. rebuilds the .exe launchers (with the C# compiler that is part of Windows) when their source changed;
      6. says what changed and what, if anything, you still have to do.
    The background program notices that its program file changed and restarts itself within 5 minutes: no reinstall needed.

    -Check     only report whether an update is available (exit code 2 = yes, 0 = up to date)
    -Rollback  put the files of the newest backup back
    -Source    update from a folder or a .zip file instead of GitHub (offline, USB stick)
    -Force     copy everything even if the installed version looks current
#>
[CmdletBinding()]
param(
    [switch]$Check,
    [switch]$Rollback,
    [switch]$Force,
    [string]$Source,
    [string]$ProgramFolder,
    [string]$ApiBase = 'https://api.github.com'
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch { }
Add-Type -AssemblyName System.IO.Compression.FileSystem

# $PSScriptRoot is empty inside a param() default on some Windows PowerShell builds, so the folder is worked out here.
$here = if ($PSScriptRoot) { $PSScriptRoot } elseif ($PSCommandPath) { Split-Path -Parent $PSCommandPath } else { (Get-Location).Path }
$root = if ($ProgramFolder) { $ProgramFolder.TrimEnd('\') } else { $here }

# Files and folders that belong to THIS PC and are never replaced by an update.
$keepNames = @('config.json', 'secrets.json', 'github-token.txt', 'install-result.txt', 'version.json', 'update.json')
$keepDirs  = @('logs', 'state', 'backup', 'Sent', '.git')
$devOnly   = @('Publish-Update.ps1')      # only useful on the development PC; never copied to the other PC
$required  = @('Upload-ToSupabase.ps1', 'Archiver-Setup.ps1', 'Archiver-Live.ps1', 'Install-Archiver.ps1', 'Update-Archiver.ps1')

function Say([string]$Text, [string]$Color = 'Gray') { Write-Host $Text -ForegroundColor $Color }

function Test-UserOwned([string]$Rel) {
    $first = ($Rel -split '[\\/]')[0]
    if (($Rel -notmatch '[\\/]') -and ($keepNames -contains $Rel)) { return $true }
    if ($keepDirs -contains $first) { return $true }
    if ($Rel -like '*.zip') { return $true }
    if ($Rel -like '.git*') { return $true }
    if ($devOnly -contains $Rel) { return $true }
    return $false
}

function Resolve-ContentRoot([string]$Dir) {
    # A GitHub download (and most zips) puts everything inside one top folder; look inside it when the program files are not at the top.
    $Dir = $Dir.TrimEnd('\')
    if (Test-Path -LiteralPath (Join-Path $Dir 'Upload-ToSupabase.ps1')) { return $Dir }
    $kids = @(Get-ChildItem -LiteralPath $Dir)
    if ($kids.Count -eq 1 -and $kids[0].PSIsContainer -and (Test-Path -LiteralPath (Join-Path $kids[0].FullName 'Upload-ToSupabase.ps1'))) { return $kids[0].FullName }
    return $Dir
}

function Read-Json([string]$Path) {
    try { return (Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json) } catch { return $null }
}

function Get-ContentHash([string]$Path) {
    # .bat files must have Windows (CRLF) line endings, so they are compared in that form (GitHub may deliver them with LF only).
    if ($Path -like '*.bat') {
        $t = [IO.File]::ReadAllText($Path) -replace "`r`n", "`n" -replace "`n", "`r`n"
        return [BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes($t)))
    }
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
}

function Write-Json([string]$Path, $Object) {
    [IO.File]::WriteAllText($Path, ($Object | ConvertTo-Json -Depth 4), (New-Object System.Text.UTF8Encoding($false)))
}

function Get-Status($ErrorRecord) {
    if ($ErrorRecord.Exception.Response) { return [int]$ErrorRecord.Exception.Response.StatusCode }
    return 0
}

function Invoke-GitHub([string]$ApiPath, [string]$OutFile) {
    $h = @{ 'User-Agent' = 'PdbArchiverUpdater'; Accept = 'application/vnd.github+json' }
    if ($script:token) { $h['Authorization'] = "Bearer $($script:token)" }
    $uri = "$ApiBase$ApiPath"
    try {
        if ($OutFile) { Invoke-WebRequest -UseBasicParsing -Uri $uri -Headers $h -OutFile $OutFile -TimeoutSec 900; return }
        return (Invoke-RestMethod -Uri $uri -Headers $h -TimeoutSec 60)
    } catch {
        $s = Get-Status $_
        if ($s -eq 404) { throw "GitHub says 'not found' for $uri. Check Repo and Branch in update.json. If the repository is private, save a read-only token (one line) in a file named github-token.txt next to Update-Archiver.ps1." }
        if ($s -eq 401 -or $s -eq 403) { throw "GitHub refused the request (HTTP $s): the token is wrong or expired, or too many requests were made. Wait a few minutes and try again." }
        if ($s -eq 0) { throw "Could not reach GitHub ($($_.Exception.Message)). Check this PC's internet connection." }
        throw "GitHub answered HTTP $s for $uri : $($_.Exception.Message)"
    }
}

function Backup-Files($Changes, [string]$Why) {
    # The files that are about to be replaced go to backup\<date-time>\ so a bad update can be taken back with -Rollback.
    $stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
    $bk = Join-Path $root "backup\$stamp"
    $n = 0
    foreach ($c in $Changes) {
        if ($c.State -ne 'changed') { continue }
        $to = Join-Path $bk $c.Rel
        [void](New-Item -ItemType Directory -Path (Split-Path -Parent $to) -Force)
        Copy-Item -LiteralPath $c.Dest -Destination $to -Force
        $n++
    }
    $v = Join-Path $root 'version.json'
    if (Test-Path -LiteralPath $v) { [void](New-Item -ItemType Directory -Path $bk -Force); Copy-Item -LiteralPath $v -Destination (Join-Path $bk 'version.json') -Force }
    if ($n -gt 0 -or (Test-Path -LiteralPath $bk)) { Set-Content -LiteralPath (Join-Path $bk 'WHY.txt') $Why -Encoding ASCII }
    $old = @(Get-ChildItem -LiteralPath (Join-Path $root 'backup') -Directory -ErrorAction SilentlyContinue | Sort-Object Name -Descending | Select-Object -Skip 5)
    foreach ($d in $old) { Remove-Item -LiteralPath $d.FullName -Recurse -Force -ErrorAction SilentlyContinue }
    return $(if ($n -gt 0) { $bk } else { $null })
}

function Copy-Changes($Changes) {
    # Update-Archiver.ps1 itself goes last. A file that is open in another program (for example a window that is showing) is skipped and reported.
    $skipped = @()
    foreach ($c in @($Changes | Sort-Object { if ($_.Rel -eq 'Update-Archiver.ps1') { 1 } else { 0 } }, Rel)) {
        try {
            [void](New-Item -ItemType Directory -Path (Split-Path -Parent $c.Dest) -Force)
            Copy-Item -LiteralPath $c.Src -Destination $c.Dest -Force
            if ($c.Dest -like '*.bat') {
                $t = [IO.File]::ReadAllText($c.Dest) -replace "`r`n", "`n" -replace "`n", "`r`n"
                [IO.File]::WriteAllText($c.Dest, $t, (New-Object System.Text.UTF8Encoding $false))
            }
        } catch {
            $skipped += $c.Rel
            Say "  could not replace $($c.Rel): $($_.Exception.Message)" 'Yellow'
        }
    }
    return $skipped
}

try {
    Say ''
    Say "PDB Archiver updater - program folder: $root" 'White'

    # ---------------------------------------------------------------- rollback
    if ($Rollback) {
        $bk = @(Get-ChildItem -LiteralPath (Join-Path $root 'backup') -Directory -ErrorAction SilentlyContinue | Sort-Object Name -Descending | Select-Object -First 1)
        if (-not $bk) { throw 'There is no backup to go back to (the backup folder is empty).' }
        $changes = @()
        foreach ($f in Get-ChildItem -LiteralPath $bk[0].FullName -Recurse -File) {
            $rel = $f.FullName.Substring($bk[0].FullName.Length).TrimStart('\', '/')
            if ($rel -in 'WHY.txt', 'version.json') { continue }
            $dest = Join-Path $root $rel
            $changes += [pscustomobject]@{ Rel = $rel; Src = $f.FullName; Dest = $dest; State = $(if (Test-Path -LiteralPath $dest) { 'changed' } else { 'new' }) }
        }
        [void](Backup-Files $changes 'taken just before a rollback')
        $skipped = Copy-Changes $changes
        $bv = Join-Path $bk[0].FullName 'version.json'
        if (Test-Path -LiteralPath $bv) { Copy-Item -LiteralPath $bv -Destination (Join-Path $root 'version.json') -Force }
        Say "Rolled back $($changes.Count - $skipped.Count) file(s) to the version in backup\$($bk[0].Name)." 'Green'
        Say 'The background program restarts by itself within 5 minutes and uses the restored version.'
        exit 0
    }

    $installed = Read-Json (Join-Path $root 'version.json')
    $installedText = if ($installed -and $installed.sha) { "$(([string]$installed.sha).Substring(0, [Math]::Min(7, ([string]$installed.sha).Length))) from $($installed.updatedAt)" } else { 'unknown (not installed through the updater yet)' }
    Say "Installed now : $installedText"

    $tmp = Join-Path ([IO.Path]::GetTempPath()) ('pdb-update-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    [void](New-Item -ItemType Directory -Path $tmp -Force)
    try {
        $content = $null
        $remote = $null

        if ($Source) {
            if (-not (Test-Path -LiteralPath $Source)) { throw "The source '$Source' does not exist." }
            $srcPath = (Resolve-Path -LiteralPath $Source).Path
            if (Test-Path -LiteralPath $srcPath -PathType Leaf) {
                $x = Join-Path $tmp 'x'
                [IO.Compression.ZipFile]::ExtractToDirectory($srcPath, $x)
                $content = Resolve-ContentRoot $x
            } else { $content = Resolve-ContentRoot $srcPath }
            $remote = [pscustomobject]@{ sha = ''; date = (Get-Date).ToString('o'); message = "from $Source" }
            Say "Update source : $Source"
        } else {
            $cfg = Read-Json (Join-Path $root 'update.json')
            if (-not $cfg -or -not $cfg.Repo -or "$($cfg.Repo)" -match 'CHANGE-ME') { throw 'update.json is missing or has no Repo. It must look like: { "Repo": "owner/name", "Branch": "main" }' }
            $repo = [string]$cfg.Repo
            $branch = if ($cfg.Branch) { [string]$cfg.Branch } else { 'main' }
            # A private repository needs a read-only token. Looked for in: the PDB_GITHUB_TOKEN environment variable, then the file
            # github-token.txt next to this script (first line; it is never locked, unlike secrets.json), then secrets.json.
            $script:token = $env:PDB_GITHUB_TOKEN
            $tokenFrom = if ($script:token) { 'the PDB_GITHUB_TOKEN environment variable' } else { '' }
            $tokenFile = Join-Path $root 'github-token.txt'
            if (-not $script:token -and (Test-Path -LiteralPath $tokenFile)) {
                $lines = @(Get-Content -LiteralPath $tokenFile -ErrorAction SilentlyContinue | Where-Object { $_ -and $_.Trim() -and $_.Trim() -notmatch '^#' })
                if ($lines.Count) { $script:token = $lines[0].Trim(); $tokenFrom = 'github-token.txt' }
            }
            if (-not $script:token) {
                $sec = Read-Json (Join-Path $root 'secrets.json')      # a normal user cannot read it once the installer has locked it
                if ($sec -and $sec.GitHubToken) { $script:token = [string]$sec.GitHubToken; $tokenFrom = 'secrets.json' }
            }
            Say "Update source : GitHub $repo ($branch)$(if ($script:token) { ", using the token from $tokenFrom" })"

            $c = Invoke-GitHub "/repos/$repo/commits/$branch"
            $remote = [pscustomobject]@{ sha = [string]$c.sha; date = [string]$c.commit.committer.date; message = ([string]$c.commit.message -split "`n")[0] }
            Say "Newest on GitHub: $($remote.sha.Substring(0, 7)) - $($remote.message)"
            $isCurrent = ($installed -and $installed.sha -eq $remote.sha)
            if ($Check) {
                if ($isCurrent) { Say 'You have the newest version.' 'Green'; exit 0 }
                Say 'An update is available. Run Update-Archiver to install it.' 'Yellow'; exit 2
            }
            if ($isCurrent -and -not $Force) { Say 'Already up to date. Nothing to do.' 'Green'; exit 0 }

            Say 'Downloading ...'
            $zip = Join-Path $tmp 'new.zip'
            Invoke-GitHub "/repos/$repo/zipball/$branch" $zip
            $x = Join-Path $tmp 'x'
            [IO.Compression.ZipFile]::ExtractToDirectory($zip, $x)
            $content = Resolve-ContentRoot $x
        }

        # ---------------------------------------------------------------- check the new version before touching anything
        $missing = @($required | Where-Object { -not (Test-Path -LiteralPath (Join-Path $content $_)) })
        if ($missing.Count) { throw "The downloaded version is incomplete (missing: $($missing -join ', ')). Nothing was changed." }
        $broken = @()
        foreach ($f in Get-ChildItem -LiteralPath $content -Recurse -File -Filter *.ps1) {
            $errs = $null; $tok = $null
            [void][System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$tok, [ref]$errs)
            if ($errs.Count) { $broken += "$($f.Name) line $($errs[0].Extent.StartLineNumber): $($errs[0].Message)" }
        }
        if ($broken.Count) { throw "The downloaded version has script errors, so it was NOT installed:`n  $($broken -join "`n  ")" }

        # ---------------------------------------------------------------- what would change
        $changes = @()
        foreach ($f in Get-ChildItem -LiteralPath $content -Recurse -File) {
            $rel = $f.FullName.Substring($content.Length).TrimStart('\', '/')
            if (Test-UserOwned $rel) { continue }
            $dest = Join-Path $root $rel
            $state = if (-not (Test-Path -LiteralPath $dest)) { 'new' } elseif ((Get-ContentHash $f.FullName) -ne (Get-ContentHash $dest)) { 'changed' } else { 'same' }
            if ($state -ne 'same') { $changes += [pscustomobject]@{ Rel = $rel; Src = $f.FullName; Dest = $dest; State = $state } }
        }
        $exampleNow = Read-Json (Join-Path $content 'config.example.json')
        $curCfg = Read-Json (Join-Path $root 'config.json')
        $newKeys = @()
        if ($exampleNow) {
            foreach ($p in $exampleNow.PSObject.Properties) { if (-not $curCfg -or -not ($curCfg.PSObject.Properties.Name -contains $p.Name)) { $newKeys += $p.Name } }
        }

        if ($changes.Count -eq 0 -and $newKeys.Count -eq 0 -and -not $Force) {
            Say 'The program files are already identical to the newest version. Nothing to copy.' 'Green'
            if ($remote.sha) { Write-Json (Join-Path $root 'version.json') ([ordered]@{ sha = $remote.sha; date = $remote.date; message = $remote.message; updatedAt = (Get-Date).ToString('yyyy-MM-dd HH:mm'); source = $(if ($Source) { $Source } else { 'github' }) }) }
            exit 0
        }
        Say "$($changes.Count) file(s) to update: $((@($changes | ForEach-Object { $_.Rel + $(if ($_.State -eq 'new') { ' (new)' } else { '' }) }) -join ', '))"

        # ---------------------------------------------------------------- back up, copy, merge settings, rebuild launchers
        $bk = Backup-Files $changes "before updating to $($remote.sha) $($remote.message)"
        if ($bk) { Say "Backup of the old files: $bk" }
        $skipped = @(Copy-Changes $changes)

        $added = @()
        if ($exampleNow) {
            if (-not $curCfg) {
                Copy-Item -LiteralPath (Join-Path $content 'config.example.json') -Destination (Join-Path $root 'config.json') -Force
                Say 'Created config.json from the example: open the settings window and fill it in.' 'Yellow'
            } elseif ($newKeys.Count) {
                foreach ($k in $newKeys) { $curCfg | Add-Member -NotePropertyName $k -NotePropertyValue $exampleNow.$k; $added += $k }
                Write-Json (Join-Path $root 'config.json') $curCfg
                Say "New settings added to config.json with their defaults (your values were not changed): $($added -join ', ')"
            }
        }
        if (-not (Test-Path -LiteralPath (Join-Path $root 'update.json')) -and (Test-Path -LiteralPath (Join-Path $content 'update.json'))) {
            Copy-Item -LiteralPath (Join-Path $content 'update.json') -Destination (Join-Path $root 'update.json') -Force
        }

        $launcherChanged = @($changes | Where-Object { $_.Rel -like 'launchers\*' -or $_.Rel -like 'launchers/*' }).Count -gt 0
        $exeMissing = @('PdbArchiver-Setup.exe', 'PdbArchiver-Live.exe', 'PdbArchiver-Update.exe' | Where-Object { -not (Test-Path -LiteralPath (Join-Path $root $_)) }).Count -gt 0
        if (($launcherChanged -or $exeMissing) -and (Test-Path -LiteralPath (Join-Path $root 'Build-Launchers.ps1'))) {
            Say 'Rebuilding the .exe launchers ...'
            try { & (Join-Path $root 'Build-Launchers.ps1') -NoPause 2>&1 | ForEach-Object { Say "  $_" 'DarkGray' } } catch { Say "  could not rebuild the launchers ($($_.Exception.Message)); the .bat files still work." 'Yellow' }
        }

        if ($remote.sha) {
            Write-Json (Join-Path $root 'version.json') ([ordered]@{ sha = $remote.sha; date = $remote.date; message = $remote.message; updatedAt = (Get-Date).ToString('yyyy-MM-dd HH:mm'); source = $(if ($Source) { $Source } else { 'github' }) })
        }

        # ---------------------------------------------------------------- report
        Say ''
        if ($skipped.Count) {
            Say "Updated, but $($skipped.Count) file(s) could not be replaced because they are in use: $($skipped -join ', '). Close the PDB Archiver windows and run the updater again." 'Yellow'
        } else {
            Say "Updated $($changes.Count) file(s) to: $(if ($remote.sha) { $remote.sha.Substring(0, 7) + ' - ' })$($remote.message)" 'Green'
        }
        $sqlChanged = @($changes | Where-Object { $_.Rel -eq 'supabase-setup.sql' }).Count -gt 0
        $installChanged = @($changes | Where-Object { $_.Rel -eq 'Install-Archiver.ps1' }).Count -gt 0
        if ($sqlChanged) { Say 'TO DO: the Supabase SQL changed. Open Supabase > SQL Editor, paste supabase-setup.sql and run it (it is safe to run again).' 'Yellow' }
        if ($installChanged) { Say 'TO DO: the background task setup changed. Open the settings window > Run it > Install / update (needs administrator permission).' 'Yellow' }
        if (-not $sqlChanged -and -not $installChanged) { Say 'Nothing else to do. The background program restarts by itself within 5 minutes and uses the new version.' }
        else { Say 'The background program restarts by itself within 5 minutes and uses the new files.' }
        Say 'Something wrong with the new version? Run:  Update-Archiver.ps1 -Rollback' 'DarkGray'
        exit $(if ($skipped.Count) { 1 } else { 0 })
    } finally {
        Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
} catch {
    Say ''
    Say "UPDATE FAILED: $($_.Exception.Message)" 'Red'
    Say 'Nothing was changed unless a message above says otherwise.' 'Red'
    exit 1
}
