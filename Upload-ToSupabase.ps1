<#
.SYNOPSIS
    Watches a folder and moves every new file into Supabase Storage, keeping it there permanently.

.DESCRIPTION
    Every PollSeconds it looks in SourceFolder for files matching FilePattern that have stopped
    changing for StableSeconds and are not locked by the program writing them. For each one it:
      1. Uploads it to the private bucket as <year>/<month>/<name>_<yyyyMMdd_HHmmss>_<hash8><ext>
         (never overwrites: same content again is recognised, same name with new content is kept too).
         Files above ResumableAboveMB are sent in 6 MB chunks (TUS resumable upload): if the connection
         drops, the upload carries on from where it stopped instead of starting again, even after a restart.
      2. Adds a row (name, path, size, SHA-256, timestamps) to the metadata table.
      3. Only after both succeed, deals with the local original (AfterUpload in config.json).
    If Supabase or the internet is down, the file stays put and is retried every RetryMinutes.

    -Once    run a single pass and exit (used for testing)
    -DryRun  show what would be uploaded without sending anything (implies -Once)

    After an upload (AfterUpload in config.json): MoveToSent moves the original into MoveFolder (any folder; default: a "Sent"
    folder inside the watched folder), Delete deletes it, Keep leaves it where it is.

    Month-end clean-up (optional, OFF by default; CleanupSupabase / CleanupLocal in config.json): for every FINISHED month with more
    than 2 files only the first and the last file are kept, in Supabase and in the folder the originals were moved to. Which Supabase
    files may go is decided on the server (pdb_prune_plan in supabase-setup.sql); the uploader account cannot delete anything else.
    -CleanupPreview   show what the clean-up would delete, delete nothing (implies -Once)
    -CleanupNow       run the clean-up now for the parts that are switched on (implies -Once)
    -CleanupSelfTest  prove on the real Supabase project that the clean-up works and that first/last files are protected (implies -Once)
#>
[CmdletBinding()]
param(
    [string]$ConfigPath,
    [string]$SecretsPath,
    [switch]$Once,
    [switch]$DryRun,
    [switch]$CleanupPreview,
    [switch]$CleanupNow,
    [switch]$CleanupSelfTest
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'   # progress bars make Invoke-WebRequest uploads extremely slow in Windows PowerShell
[Threading.Thread]::CurrentThread.CurrentCulture = [Globalization.CultureInfo]::InvariantCulture
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch { }   # so the settings window can read folder names with any letters
try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch { }
if ($DryRun -or $CleanupPreview -or $CleanupNow -or $CleanupSelfTest) { $Once = $true }

# $PSScriptRoot is empty inside a param() default on some Windows PowerShell builds, so the defaults are set here.
$here = if ($PSScriptRoot) { $PSScriptRoot } elseif ($PSCommandPath) { Split-Path -Parent $PSCommandPath } else { (Get-Location).Path }
if (-not $ConfigPath)  { $ConfigPath  = Join-Path $here 'config.json' }
if (-not $SecretsPath) { $SecretsPath = Join-Path $here 'secrets.json' }
$logDir = Join-Path $here 'logs'
$stateDir = Join-Path $here 'state'
$script:failures = 0
$script:passes = 0
$script:archived = 0
$script:activity = 'Starting'            # what the program is doing right now (shown in the live console)
$script:uploading = $null                # @{ Name; Detail } while a file is being sent
$script:lastUpload = $null
$script:lastError = $null
$script:fileStates = @()                 # files currently waiting in the folder, with their state
$script:lastStatusWrite = [datetime]::MinValue
$script:cleanupInfo = $null              # month-end clean-up state shown in the live console
$script:token = $null
$script:tokenAt = [datetime]::MinValue

function Write-Log([string]$Message, [string]$Level = 'INFO') {
    $line = '{0:yyyy-MM-dd HH:mm:ss} [{1}] {2}' -f (Get-Date), $Level, $Message
    Write-Host $line
    try {
        if (-not (Test-Path -LiteralPath $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }
        Add-Content -LiteralPath (Join-Path $logDir ('upload-{0:yyyy-MM}.log' -f (Get-Date))) -Value $line
    } catch { }
}

function Read-JsonFile([string]$Path, [string]$What) {
    try { return Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json }
    catch {
        Write-Log "Cannot read $What ($Path): $($_.Exception.Message) - it must be valid JSON; backslashes must be doubled (C:\\folder)." 'ERROR'
        exit 1
    }
}

$config  = Read-JsonFile $ConfigPath 'config.json'
$secrets = if ($DryRun) { $null } else { Read-JsonFile $SecretsPath 'secrets.json' }

$source        = $config.SourceFolder
$pattern       = $config.FilePattern
$url           = ([string]$config.SupabaseUrl).TrimEnd('/')
$key           = $config.PublishableKey
$bucket        = $config.Bucket
$table         = $config.MetadataTable
$afterUpload   = $config.AfterUpload
$pollSeconds   = [int]$config.PollSeconds
$stableSeconds = [int]$config.StableSeconds
$retryMinutes  = [double]$config.RetryMinutes
$timeoutSec    = [int]([double]$config.UploadTimeoutMinutes * 60)
$uploadMode    = if ($config.UploadMode) { $config.UploadMode } else { 'auto' }
$resumableMb   = if ($null -ne $config.ResumableAboveMB) { [double]$config.ResumableAboveMB } else { 6 }
$resumableMin  = [long]($resumableMb * 1MB)
$chunkTimeout  = if ($config.ChunkTimeoutSeconds) { [int]$config.ChunkTimeoutSeconds } else { 300 }
$chunkRetries  = 3
$tusChunkSize  = 6MB                        # Supabase requires exactly 6 MiB chunks for resumable uploads
if ($config.LogFolder) { $logDir = $config.LogFolder }
if ($config.StateFolder) { $stateDir = $config.StateFolder }
# Optional folder inside the bucket; everything is stored under <PathPrefix>/<year>/<month>/.
$pathPrefix    = if ($config.PathPrefix) { ([string]$config.PathPrefix -replace '[^A-Za-z0-9._/-]', '_').Trim('/') } else { '' }
$heartbeatMin  = if ($null -ne $config.HeartbeatMinutes) { [double]$config.HeartbeatMinutes } else { 60 }   # 0 = no heartbeat line
# AfterUpload = MoveToSent moves the original into this folder (anywhere on a local disk; empty = a "Sent" folder inside the watched folder).
$moveDir         = if ($config.MoveFolder) { [string]$config.MoveFolder } else { Join-Path ([string]$config.SourceFolder) 'Sent' }
# Month-end clean-up, OFF unless switched on: keep only the first and last file of every finished month.
$cleanupSupabase = ($config.CleanupSupabase -eq $true)
$cleanupLocal    = ($config.CleanupLocal -eq $true)
$cleanupAfterDay = if ($config.CleanupAfterDay) { [int]$config.CleanupAfterDay } else { 2 }      # a month is cleaned up from this day of the NEXT month on
$cleanupHour     = if ($null -ne $config.CleanupHour) { [int]$config.CleanupHour } else { 4 }      # ... and not before this hour of the day

# Resumable uploads go to the dedicated storage host that Supabase recommends for large files.
$tusBase = if ($config.StorageHost) { ([string]$config.StorageHost).TrimEnd('/') }
           elseif ($url -match '^https://([a-z0-9]+)\.supabase\.co$') { 'https://{0}.storage.supabase.co' -f $Matches[1] }
           else { $url }
$tusEndpoint = "$tusBase/storage/v1/upload/resumable"

if ($source -match 'CHANGE-ME' -or ($secrets -and "$($secrets.UploaderEmail)$($secrets.UploaderPassword)" -match 'CHANGE-ME')) {
    Write-Log 'config.json / secrets.json still contain CHANGE-ME placeholders. Fill them in first.' 'ERROR'
    exit 1
}
if ($afterUpload -notin 'MoveToSent', 'Delete', 'Keep') {
    Write-Log "AfterUpload must be MoveToSent, Delete or Keep (got '$afterUpload')." 'ERROR'
    exit 1
}
if ($uploadMode -notin 'auto', 'standard', 'resumable') {
    Write-Log "UploadMode must be auto, standard or resumable (got '$uploadMode')." 'ERROR'
    exit 1
}
if ($afterUpload -eq 'MoveToSent') {
    # Moving files into the watched folder itself would make them look new again and upload them over and over.
    $srcFull = try { [IO.Path]::GetFullPath([string]$source).TrimEnd('\') } catch { [string]$source }
    $mvFull  = try { [IO.Path]::GetFullPath($moveDir).TrimEnd('\') } catch { $moveDir }
    if ($srcFull -ieq $mvFull) {
        Write-Log "MoveFolder must be a different folder than the watched folder ($source). Choose another folder in the settings." 'ERROR'
        exit 1
    }
}

function Get-HttpStatus($ErrorRecord) {
    if ($ErrorRecord.Exception.Response) { return [int]$ErrorRecord.Exception.Response.StatusCode }
    return 0
}

function Get-HttpBody($ErrorRecord) {
    if ($ErrorRecord.ErrorDetails -and $ErrorRecord.ErrorDetails.Message) { return $ErrorRecord.ErrorDetails.Message }
    try { return (New-Object IO.StreamReader($ErrorRecord.Exception.Response.GetResponseStream())).ReadToEnd() } catch { return '' }
}

function Update-AccessToken {
    $body = [Text.Encoding]::UTF8.GetBytes((@{ email = $secrets.UploaderEmail; password = $secrets.UploaderPassword } | ConvertTo-Json))
    try {
        $resp = Invoke-RestMethod -Method Post -Uri "$url/auth/v1/token?grant_type=password" -Headers @{ apikey = $key } `
            -ContentType 'application/json' -Body $body -TimeoutSec 60
        $script:token = $resp.access_token
        $script:tokenAt = Get-Date
    } catch {
        throw "Sign-in to Supabase failed (HTTP $(Get-HttpStatus $_)): $($_.Exception.Message) $(Get-HttpBody $_)"
    }
}

function Confirm-AccessToken {
    # Supabase access tokens last 1 hour; renew well before that.
    if (((Get-Date) - $script:tokenAt).TotalMinutes -gt 30) { Update-AccessToken }
}

function Test-DuplicateResponse([int]$Status, [string]$Body) {
    # The object path contains the content hash, so "already exists" means this exact file is already stored.
    return ($Status -eq 409 -or ($Status -eq 400 -and $Body -match 'Duplicate|already exists'))
}

function Send-ToStorage($File, [string]$ObjectPath) {
    $headers = @{ apikey = $key; Authorization = "Bearer $($script:token)"; 'x-upsert' = 'false' }
    try {
        Invoke-WebRequest -UseBasicParsing -Method Post -Uri "$url/storage/v1/object/$bucket/$ObjectPath" -Headers $headers `
            -ContentType 'application/octet-stream' -InFile $File.FullName -TimeoutSec $timeoutSec | Out-Null
        return 'uploaded'
    } catch {
        $status = Get-HttpStatus $_
        $body = Get-HttpBody $_
        if (Test-DuplicateResponse $status $body) { return 'exists' }
        throw "Storage upload failed (HTTP $status): $($_.Exception.Message) $body"
    }
}

function Get-TusHeaders($Extra = @{}) {
    $h = @{ apikey = $key; Authorization = "Bearer $($script:token)"; 'Tus-Resumable' = '1.0.0' }
    foreach ($k in $Extra.Keys) { $h[$k] = $Extra[$k] }
    return $h
}

function Get-TusOffset([string]$UploadUrl) {
    $r = Invoke-WebRequest -UseBasicParsing -Method Head -Uri $UploadUrl -Headers (Get-TusHeaders) -TimeoutSec 60
    return [long](@($r.Headers['Upload-Offset'])[0])
}

function New-TusUpload($File, [string]$ObjectPath) {
    # Returns the upload URL, or $null if this exact object is already stored.
    $pairs = [ordered]@{ bucketName = $bucket; objectName = $ObjectPath; contentType = 'application/octet-stream'; cacheControl = '3600' }
    $meta = ($pairs.GetEnumerator() | ForEach-Object {
        '{0} {1}' -f $_.Key, [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes([string]$_.Value))
    }) -join ','
    $headers = Get-TusHeaders @{ 'Upload-Length' = [string]$File.Length; 'Upload-Metadata' = $meta; 'x-upsert' = 'false' }
    try {
        $r = Invoke-WebRequest -UseBasicParsing -Method Post -Uri $tusEndpoint -Headers $headers -TimeoutSec 60
        $location = [string](@($r.Headers['Location'])[0])
        if (-not $location) { throw 'server did not return an upload URL' }
        return (New-Object System.Uri -ArgumentList ([Uri]$tusEndpoint), $location).AbsoluteUri
    } catch {
        $status = Get-HttpStatus $_
        $body = Get-HttpBody $_
        if (Test-DuplicateResponse $status $body) { return $null }
        throw "Could not start resumable upload (HTTP $status): $($_.Exception.Message) $body"
    }
}

function Send-Resumable($File, [string]$ObjectPath, [string]$Hash) {
    New-Item -ItemType Directory -Path $stateDir -Force | Out-Null
    $stateFile = Join-Path $stateDir "$Hash.json"
    $length = [long]$File.Length
    $uploadUrl = $null
    $offset = 0L

    # An unfinished upload from an earlier attempt (network drop, reboot) is picked up where it stopped.
    if (Test-Path -LiteralPath $stateFile) {
        try {
            $uploadUrl = (Get-Content -LiteralPath $stateFile -Raw | ConvertFrom-Json).UploadUrl
            $offset = Get-TusOffset $uploadUrl
            Write-Log ('Resuming {0} at {1:N1} of {2:N1} MB' -f $File.Name, ($offset / 1MB), ($length / 1MB))
        } catch {
            if ((Get-HttpStatus $_) -notin 404, 410) { throw }
            Write-Log "Saved upload session has expired ($($_.Exception.Message)); starting a new one" 'WARN'
            $uploadUrl = $null
            $offset = 0L
            Remove-Item -LiteralPath $stateFile -Force
        }
    }

    if (-not $uploadUrl) {
        $uploadUrl = New-TusUpload $File $ObjectPath
        if (-not $uploadUrl) {
            Remove-Item -LiteralPath $stateFile -Force -ErrorAction SilentlyContinue
            return 'exists'
        }
        @{ UploadUrl = $uploadUrl; ObjectPath = $ObjectPath } | ConvertTo-Json | Set-Content -LiteralPath $stateFile
        $offset = 0L
    }

    $fs = [IO.File]::Open($File.FullName, 'Open', 'Read', 'Read')
    try {
        $buffer = New-Object byte[] $tusChunkSize
        $fails = 0
        $nextLogAt = [math]::Floor(($offset / $length) * 4) / 4 + 0.25
        while ($offset -lt $length) {
            $null = $fs.Seek($offset, 'Begin')
            $want = [int][math]::Min([long]$tusChunkSize, $length - $offset)
            $read = 0
            while ($read -lt $want) {
                $n = $fs.Read($buffer, $read, $want - $read)
                if ($n -le 0) { break }
                $read += $n
            }
            if ($read -ne $want) { throw 'file became shorter while it was being uploaded' }
            $body = $buffer
            if ($read -ne $tusChunkSize) { $body = New-Object byte[] $read; [Buffer]::BlockCopy($buffer, 0, $body, 0, $read) }

            try {
                $r = Invoke-WebRequest -UseBasicParsing -Method Patch -Uri $uploadUrl -Body $body -ContentType 'application/offset+octet-stream' `
                    -Headers (Get-TusHeaders @{ 'Upload-Offset' = [string]$offset }) -TimeoutSec $chunkTimeout
                $offset = [long](@($r.Headers['Upload-Offset'])[0])
                $fails = 0
                $script:uploading = @{ Name = $File.Name; Detail = ('{0:N0}% ({1:N0} of {2:N0} MB)' -f (100 * $offset / $length), ($offset / 1MB), ($length / 1MB)) }
                $script:activity = 'Uploading {0}: {1}' -f $File.Name, $script:uploading.Detail
                Write-Status
                if (($offset / $length) -ge $nextLogAt -and $offset -lt $length) {
                    Write-Log ('  {0}: {1:N0}% ({2:N0} of {3:N0} MB)' -f $File.Name, (100 * $offset / $length), ($offset / 1MB), ($length / 1MB))
                    $nextLogAt += 0.25
                }
            } catch {
                $fails++
                $status = Get-HttpStatus $_
                $why = "HTTP $status $($_.Exception.Message) $(Get-HttpBody $_)"
                if ($fails -ge $chunkRetries) { throw "Upload stopped at $([math]::Round($offset / 1MB, 1)) MB after $fails failed attempts: $why" }
                Write-Log ('Chunk at {0:N1} MB failed ({1}); retrying' -f ($offset / 1MB), $why) 'WARN'
                $script:uploading = @{ Name = $File.Name; Detail = ('connection problem at {0:N0} MB - next attempt {1} of {2}' -f ($offset / 1MB), ($fails + 1), $chunkRetries) }
                $script:activity = 'Uploading {0}: {1}' -f $File.Name, $script:uploading.Detail
                Write-Status -Force
                Start-Sleep -Seconds (2 * $fails)
                if ($status -in 401, 403) { Update-AccessToken }
                # The server may have kept part of the chunk; ask it where we really are.
                try { $offset = Get-TusOffset $uploadUrl } catch { }
            }
        }
    } finally {
        $fs.Close()
    }

    Remove-Item -LiteralPath $stateFile -Force -ErrorAction SilentlyContinue
    return 'uploaded'
}

function Add-MetadataRow($Row) {
    Confirm-AccessToken
    $headers = @{ apikey = $key; Authorization = "Bearer $($script:token)"; Prefer = 'return=minimal' }
    $body = [Text.Encoding]::UTF8.GetBytes(($Row | ConvertTo-Json))
    try {
        Invoke-WebRequest -UseBasicParsing -Method Post -Uri "$url/rest/v1/$table" -Headers $headers `
            -ContentType 'application/json' -Body $body -TimeoutSec 60 | Out-Null
        return 'inserted'
    } catch {
        $status = Get-HttpStatus $_
        if ($status -eq 409) { return 'exists' }   # unique storage_path: this file was already recorded
        throw "Metadata insert failed (HTTP $status): $($_.Exception.Message) $(Get-HttpBody $_)"
    }
}

function Write-Status([switch]$Force) {
    # Publishes the program's live state to state\status.json for the live console and the settings window.
    if ($Once) { return }
    if (-not $Force -and ((Get-Date) - $script:lastStatusWrite).TotalSeconds -lt 1) { return }
    $script:lastStatusWrite = Get-Date
    try {
        if (-not (Test-Path -LiteralPath $stateDir)) { [void](New-Item -ItemType Directory -Path $stateDir -Force) }
        $files = @(foreach ($e in $script:fileStates) {
            $o = [ordered]@{ name = $e.name; sizeMB = $e.sizeMB; modified = $e.modified; state = $e.state; detail = $e.detail }
            if ($script:uploading -and $e.name -eq $script:uploading.Name) { $o.state = 'uploading'; $o.detail = $script:uploading.Detail }
            $o
        })
        $status = [ordered]@{
            pid           = $PID
            startedAt     = $startedAt.ToString('o')
            updatedAt     = (Get-Date).ToString('o')
            pollSeconds   = $pollSeconds
            stableSeconds = $stableSeconds
            passes        = $script:passes
            archived      = $script:archived
            failures      = $script:failures
            memoryMB      = [math]::Round([Diagnostics.Process]::GetCurrentProcess().PrivateMemorySize64 / 1MB)
            source        = $source
            pattern       = $pattern
            afterUpload   = $afterUpload
            destination   = "$url  bucket '$bucket'$(if ($pathPrefix) { "  folder '$pathPrefix'" })"
            programDated  = (Get-Item -LiteralPath $PSCommandPath).LastWriteTime.ToString('o')
            activity      = $script:activity
            lastUpload    = $script:lastUpload
            lastError     = $script:lastError
            files         = $files
            cleanup       = $script:cleanupInfo
        }
        $tmp = Join-Path $stateDir 'status.json.tmp'
        [IO.File]::WriteAllText($tmp, ($status | ConvertTo-Json -Depth 5), (New-Object System.Text.UTF8Encoding($false)))
        Move-Item -LiteralPath $tmp -Destination (Join-Path $stateDir 'status.json') -Force
    } catch { }
}

function Set-IdleActivity {
    $w = @($script:fileStates | Where-Object { $_.state -eq 'waiting' }).Count
    $l = @($script:fileStates | Where-Object { $_.state -eq 'locked' }).Count
    $r = @($script:fileStates | Where-Object { $_.state -eq 'retry' }).Count
    $script:activity = if ($r) { "Waiting to retry $r failed file(s)" } elseif ($l) { "Waiting: $l file(s) open in another program" } elseif ($w) { "Waiting: $w file(s) still changing" } else { 'Idle - nothing new in the folder' }
}

function Test-FileReadable([string]$Path) {
    # Fails if the program that creates the file still has it open for writing.
    try { $fs = [IO.File]::Open($Path, 'Open', 'Read', 'Read'); $fs.Close(); return $true } catch { return $false }
}

function Invoke-Archive($File) {
    $length   = $File.Length
    $modified = $File.LastWriteTimeUtc
    $when     = $File.LastWriteTime
    $hash     = (Get-FileHash -LiteralPath $File.FullName -Algorithm SHA256).Hash.ToLower()
    $safeBase = $File.BaseName -replace '[^A-Za-z0-9._-]', '_'
    $safeExt  = $File.Extension -replace '[^A-Za-z0-9.]', '_'
    $stamped  = '{0}_{1}_{2}{3}' -f $safeBase, $when.ToString('yyyyMMdd_HHmmss'), $hash.Substring(0, 8), $safeExt
    $objectPath = '{0}/{1}/{2}' -f $when.ToString('yyyy'), $when.ToString('MM'), $stamped
    if ($pathPrefix) { $objectPath = "$pathPrefix/$objectPath" }
    $resumable = ($uploadMode -eq 'resumable') -or ($uploadMode -eq 'auto' -and $length -gt $resumableMin)
    $how = if ($resumable) { 'resumable' } else { 'standard' }

    if ($DryRun) {
        Write-Log ('[dry run] would upload {0} ({1:N1} MB, {2}) to {3}/{4}, then: {5}' -f $File.FullName, ($length / 1MB), $how, $bucket, $objectPath, $afterUpload)
        return
    }

    Confirm-AccessToken
    Write-Log ('Uploading {0} ({1:N1} MB, {2})' -f $File.Name, ($length / 1MB), $how)
    $started = Get-Date
    $script:uploading = @{ Name = $File.Name; Detail = 'starting' }
    $script:activity = "Uploading $($File.Name) ($how)"
    Write-Status -Force
    $stored = if ($resumable) { Send-Resumable $File $objectPath $hash } else { Send-ToStorage $File $objectPath }
    $File.Refresh()
    if ($File.Length -ne $length -or $File.LastWriteTimeUtc -ne $modified) {
        throw 'file changed while it was being uploaded; it will be uploaded again as a new version'
    }

    $row = [ordered]@{
        file_name          = $File.Name
        storage_path       = $objectPath
        size_bytes         = $length
        sha256             = $hash
        source_modified_at = $modified.ToString('o')
        source_pc          = $env:COMPUTERNAME
    }
    $recorded = Add-MetadataRow $row
    Write-Log ('Archived {0} -> {1}/{2} ({3:N0} bytes in {4:N0} s, storage: {5}, row: {6})' -f $File.Name, $bucket, $objectPath, $length, ((Get-Date) - $started).TotalSeconds, $stored, $recorded)

    $script:lastUpload = [ordered]@{
        name    = $File.Name
        at      = (Get-Date).ToString('o')
        path    = "$bucket/$objectPath"
        seconds = [math]::Round(((Get-Date) - $started).TotalSeconds)
        sizeMB  = [math]::Round($length / 1MB, 1)
        storage = $stored
        row     = $recorded
    }

    switch ($afterUpload) {
        'Delete' {
            Remove-Item -LiteralPath $File.FullName -Force
            Write-Log "Removed local original $($File.FullName)"
        }
        'MoveToSent' {
            $sentDir = $moveDir
            New-Item -ItemType Directory -Path $sentDir -Force | Out-Null
            $sentPath = Join-Path $sentDir $stamped
            if (Test-Path -LiteralPath $sentPath) { $sentPath = '{0}.{1}' -f $sentPath, [guid]::NewGuid().ToString('N').Substring(0, 6) }
            Move-Item -LiteralPath $File.FullName -Destination $sentPath
            Write-Log "Moved local original to $sentPath"
        }
    }
}

# ------------------------------------------------------------------ month-end clean-up (optional, off by default)
# Keeps only the first and the last file of every FINISHED month (months with more than 2 files), in Supabase and in the
# folder the originals were moved to. For Supabase the rule lives on the server (pdb_prune_plan in supabase-setup.sql): this code
# only asks for that plan and deletes what it lists, because the uploader account is not allowed to delete anything else.
$script:cleanupLastDay = ''
$script:cleanupRetryAt = [datetime]::MinValue
$script:cleanupLastRun = ''
$script:idleForCleanup = $false
$script:selfTestOk = $true

function Set-CleanupInfo([string]$Result) {
    $script:cleanupInfo = [ordered]@{ supabase = $cleanupSupabase; local = $cleanupLocal; afterDay = $cleanupAfterDay; lastRun = $script:cleanupLastRun; lastResult = $Result }
}

function Get-CleanupCutoff {
    # Only months BEFORE this one (yyyyMM) may be cleaned up. During the first days of a month the month that just ended is
    # still left alone: its last file may not have arrived yet.
    $today = Get-Date
    $first = [datetime]::new($today.Year, $today.Month, 1)
    $cutoff = if ($today.Day -lt $cleanupAfterDay) { $first.AddMonths(-1) } else { $first }
    return [int]$cutoff.ToString('yyyyMM')
}

function Get-PendingMonthMin {
    # Oldest month (yyyyMM) of a file in the watched folder that has not been uploaded yet. That month is not cleaned up while
    # one of its files is still waiting, so the real last file of the month can never be missed.
    if ($afterUpload -eq 'Keep' -or -not (Test-Path -LiteralPath $source)) { return 999999 }
    $m = @(Get-ChildItem -LiteralPath $source -Filter $pattern -File -ErrorAction SilentlyContinue | ForEach-Object { [int]$_.LastWriteTime.ToString('yyyyMM') })
    if ($m.Count -eq 0) { return 999999 }
    return [int](($m | Measure-Object -Minimum).Minimum)
}

function Get-SupabasePlan {
    Confirm-AccessToken
    $headers = @{ apikey = $key; Authorization = "Bearer $($script:token)" }
    try {
        $r = Invoke-RestMethod -Method Post -Uri "$url/rest/v1/rpc/pdb_prune_plan" -Headers $headers -ContentType 'application/json' -Body '{}' -TimeoutSec 120
    } catch {
        $status = Get-HttpStatus $_
        $body = Get-HttpBody $_
        if ($status -eq 404 -or $body -match 'PGRST202|Could not find the function') {
            throw 'The clean-up functions are not in your Supabase project yet. Run the new supabase-setup.sql in the SQL Editor (it is safe to run again), then try again.'
        }
        throw "Could not read the clean-up plan (HTTP $status): $($_.Exception.Message) $body"
    }
    if ($null -eq $r) { return @() }
    return @($r)
}

function Remove-FromStorage([string[]]$Paths) {
    # Storage API bulk delete. It answers with the objects that were really removed; objects the server's policy does not allow
    # the uploader to delete (or that are already gone) are simply not in the answer.
    $headers = @{ apikey = $key; Authorization = "Bearer $($script:token)" }
    $body = [Text.Encoding]::UTF8.GetBytes((@{ prefixes = @($Paths) } | ConvertTo-Json))
    try {
        $r = Invoke-RestMethod -Method Delete -Uri "$url/storage/v1/object/$bucket" -Headers $headers -ContentType 'application/json' -Body $body -TimeoutSec 120
    } catch {
        throw "Storage delete failed (HTTP $(Get-HttpStatus $_)): $($_.Exception.Message) $(Get-HttpBody $_)"
    }
    if ($null -eq $r) { return @() }
    return @($r | ForEach-Object { [string]$_.name })
}

function Set-PrunedRows([string[]]$Paths) {
    # Records in the table that the files were removed (the rows stay as a history).
    $headers = @{ apikey = $key; Authorization = "Bearer $($script:token)" }
    $body = [Text.Encoding]::UTF8.GetBytes((@{ p_paths = @($Paths) } | ConvertTo-Json))
    try {
        return [int](Invoke-RestMethod -Method Post -Uri "$url/rest/v1/rpc/pdb_mark_pruned" -Headers $headers -ContentType 'application/json' -Body $body -TimeoutSec 120)
    } catch {
        throw "Could not record the clean-up in the table (HTTP $(Get-HttpStatus $_)): $($_.Exception.Message) $(Get-HttpBody $_)"
    }
}

function Invoke-SupabaseCleanup([bool]$Preview) {
    $result = [ordered]@{ deleted = 0; planned = 0; bytes = [long]0; skipped = 0 }
    $plan = @(Get-SupabasePlan)
    $cutoff = Get-CleanupCutoff
    $pendingMin = Get-PendingMonthMin
    if ($plan.Count -eq 0) { Write-Log 'Clean-up (Supabase): nothing to do - no finished month has more than 2 files'; return $result }
    foreach ($g in @($plan | Group-Object month | Sort-Object Name)) {
        $m = [int]$g.Name
        $label = '{0}-{1}' -f $g.Name.Substring(0, 4), $g.Name.Substring(4, 2)
        $keepFirst = @($g.Group | Where-Object { $_.action -eq 'keep-first' })[0]
        $keepLast  = @($g.Group | Where-Object { $_.action -eq 'keep-last' })[0]
        $del = @($g.Group | Where-Object { $_.action -eq 'delete' })
        if ($m -ge $cutoff) { Write-Log "Clean-up (Supabase) ${label}: not yet - the month is only cleaned up from day $cleanupAfterDay of the next month"; continue }
        if ($m -ge $pendingMin) { Write-Log "Clean-up (Supabase) ${label}: skipped - a file of that month is still waiting to be uploaded" 'WARN'; $result.skipped += $del.Count; continue }
        $bytes = [long](($del | Measure-Object size_bytes -Sum).Sum)
        Write-Log ('Clean-up (Supabase) {0}: keeps first {1} and last {2}; {3} {4} file(s), {5:N1} MB' -f $label, (Split-Path $keepFirst.storage_path -Leaf), (Split-Path $keepLast.storage_path -Leaf), $(if ($Preview) { 'would delete' } else { 'deleting' }), $del.Count, ($bytes / 1MB))
        $result.planned += $del.Count
        $result.bytes += $bytes
        if ($Preview) { continue }
        for ($i = 0; $i -lt $del.Count; $i += 20) {
            $batch = @($del[$i..([Math]::Min($i + 19, $del.Count - 1))] | ForEach-Object { [string]$_.storage_path })
            $deleted = @(Remove-FromStorage $batch)
            if ($deleted.Count) {
                [void](Set-PrunedRows $deleted)
                $result.deleted += $deleted.Count
                foreach ($p in $deleted) { Write-Log "Clean-up (Supabase) deleted $p" }
            }
            foreach ($p in @($batch | Where-Object { $_ -notin $deleted })) {
                Write-Log "Clean-up (Supabase) NOT deleted (not allowed by the server, or already gone): $p" 'WARN'
                $result.skipped++
            }
        }
    }
    return $result
}

function Invoke-LocalCleanup([bool]$Preview) {
    $result = [ordered]@{ deleted = 0; planned = 0; bytes = [long]0; skipped = 0 }
    if ($afterUpload -ne 'MoveToSent') { Write-Log 'Clean-up (local): only applies when originals are moved to a folder after the upload; nothing to do'; return $result }
    if (-not (Test-Path -LiteralPath $moveDir)) { Write-Log "Clean-up (local): the folder $moveDir does not exist yet; nothing to do"; return $result }
    $cutoff = Get-CleanupCutoff
    $items = @()
    # Only files this program moved there (their name ends with the date/time stamp and hash) are ever touched.
    foreach ($f in @(Get-ChildItem -LiteralPath $moveDir -File)) {
        if ($f.Name -match '_(\d{8}_\d{6})_[0-9a-f]{8}(?:\..*)?$') { $items += [pscustomobject]@{ File = $f; Stamp = $Matches[1]; Month = $Matches[1].Substring(0, 6) } }
    }
    if ($items.Count -eq 0) { Write-Log "Clean-up (local): no files moved by this program in $moveDir; nothing to do"; return $result }
    foreach ($g in @($items | Group-Object Month | Sort-Object Name)) {
        $m = [int]$g.Name
        $label = '{0}-{1}' -f $g.Name.Substring(0, 4), $g.Name.Substring(4, 2)
        if ($g.Count -le 2) { continue }
        if ($m -ge $cutoff) { continue }
        $sorted = @($g.Group | Sort-Object Stamp, @{ Expression = { $_.File.Name } })
        $del = @($sorted[1..($sorted.Count - 2)])
        $bytes = [long](($del | ForEach-Object { $_.File.Length } | Measure-Object -Sum).Sum)
        Write-Log ('Clean-up (local) {0}: keeps first {1} and last {2}; {3} {4} file(s), {5:N1} MB' -f $label, $sorted[0].File.Name, $sorted[-1].File.Name, $(if ($Preview) { 'would delete' } else { 'deleting' }), $del.Count, ($bytes / 1MB))
        $result.planned += $del.Count
        $result.bytes += $bytes
        if ($Preview) { continue }
        foreach ($d in $del) {
            try { Remove-Item -LiteralPath $d.File.FullName -Force; $result.deleted++; Write-Log "Clean-up (local) deleted $($d.File.FullName)" }
            catch { $result.skipped++; Write-Log "Clean-up (local) could not delete $($d.File.FullName): $($_.Exception.Message)" 'WARN' }
        }
    }
    if ($result.planned -eq 0) { Write-Log 'Clean-up (local): nothing to do - no finished month has more than 2 files' }
    return $result
}

function Invoke-Cleanup([bool]$Preview, [bool]$AllParts) {
    # $AllParts: also run the parts that are switched off (used by the preview, which only shows what WOULD happen)
    $out = [ordered]@{ ok = $true; supabase = $null; local = $null }
    $doSupabase = $AllParts -or $cleanupSupabase
    $doLocal    = $AllParts -or $cleanupLocal
    if (-not ($doSupabase -or $doLocal)) { Write-Log 'Clean-up is switched off in the settings; nothing done'; return $out }
    if ($doSupabase) {
        try { $out.supabase = Invoke-SupabaseCleanup $Preview }
        catch {
            $out.ok = $false; $script:failures++
            Write-Log "Clean-up (Supabase) failed: $($_.Exception.Message)" 'ERROR'
            $script:lastError = [ordered]@{ at = (Get-Date).ToString('o'); file = 'clean-up'; message = $_.Exception.Message }
        }
    }
    if ($doLocal) {
        try { $out.local = Invoke-LocalCleanup $Preview }
        catch {
            $out.ok = $false; $script:failures++
            Write-Log "Clean-up (local) failed: $($_.Exception.Message)" 'ERROR'
            $script:lastError = [ordered]@{ at = (Get-Date).ToString('o'); file = 'clean-up'; message = $_.Exception.Message }
        }
    }
    if (-not $Preview -and $out.supabase -and $out.supabase.planned -gt 0 -and $out.supabase.deleted -eq 0 -and $out.supabase.skipped -gt 0) {
        # nothing could be deleted although the server's own plan listed files: the delete permission is missing
        $out.ok = $false; $script:failures++
        Write-Log 'Clean-up (Supabase): the server refused every deletion. Run the new supabase-setup.sql in the SQL Editor (it adds the delete permission), then use "Test the clean-up" in the settings window.' 'ERROR'
    }
    $verb = if ($Preview) { 'would delete' } else { 'deleted' }
    $parts = @()
    if ($out.supabase) { $parts += ('Supabase {0} {1} file(s) ({2:N1} MB){3}' -f $verb, $(if ($Preview) { $out.supabase.planned } else { $out.supabase.deleted }), ($out.supabase.bytes / 1MB), $(if ($out.supabase.skipped) { ", $($out.supabase.skipped) skipped" } else { '' })) }
    if ($out.local)    { $parts += ('local {0} {1} file(s) ({2:N1} MB){3}' -f $verb, $(if ($Preview) { $out.local.planned } else { $out.local.deleted }), ($out.local.bytes / 1MB), $(if ($out.local.skipped) { ", $($out.local.skipped) skipped" } else { '' })) }
    $summary = if ($parts.Count) { $parts -join '; ' } else { 'nothing to do' }
    Write-Log ('Clean-up summary{0}: {1}' -f $(if ($Preview) { ' (preview, nothing was deleted)' } else { '' }), $summary)
    if (-not $Preview) { $script:cleanupLastRun = (Get-Date).ToString('yyyy-MM-dd HH:mm'); Set-CleanupInfo $summary }
    return $out
}

function Read-CleanupLastDay {
    try { return [string](Get-Content -LiteralPath (Join-Path $stateDir 'cleanup.json') -Raw | ConvertFrom-Json).lastDay } catch { return '' }
}

function Save-CleanupLastDay([string]$Day) {
    try {
        if (-not (Test-Path -LiteralPath $stateDir)) { [void](New-Item -ItemType Directory -Path $stateDir -Force) }
        [IO.File]::WriteAllText((Join-Path $stateDir 'cleanup.json'), (@{ lastDay = $Day } | ConvertTo-Json), (New-Object System.Text.UTF8Encoding($false)))
    } catch { }
}

function Test-CleanupDue {
    if (-not ($cleanupSupabase -or $cleanupLocal)) { return $false }
    if (-not $script:idleForCleanup) { return $false }
    $now = Get-Date
    if ($now.Hour -lt $cleanupHour) { return $false }
    if ($script:cleanupLastDay -eq $now.ToString('yyyy-MM-dd')) { return $false }
    if ($script:cleanupRetryAt -gt $now) { return $false }
    return $true
}

function Invoke-ScheduledCleanup {
    $script:activity = 'Month-end clean-up'
    Write-Status -Force
    $r = Invoke-Cleanup $false $false
    if ($r.ok) {
        $script:cleanupLastDay = (Get-Date).ToString('yyyy-MM-dd')
        Save-CleanupLastDay $script:cleanupLastDay
        $script:cleanupRetryAt = [datetime]::MinValue
    } else {
        $script:cleanupRetryAt = (Get-Date).AddHours(1)
    }
    Set-IdleActivity
}

function Write-Step([bool]$Good, [string]$Text) {
    if ($Good) { Write-Log "[ OK ] $Text" } else { Write-Log "[FAIL] $Text" 'ERROR'; $script:selfTestOk = $false }
}

function Invoke-CleanupSelfTest {
    # Proves on the REAL project, with 3 tiny made-up files in a made-up month long ago, that: the server's rule marks first/last
    # as protected, protected files really cannot be deleted by the uploader, and the middle one really can.
    $script:selfTestOk = $true
    Write-Log 'Clean-up self-test: stores 3 tiny files for a made-up month long ago, deletes the middle one, and checks that the first and last cannot be deleted'
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ('pdb-selftest-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    [void](New-Item -ItemType Directory -Path $tmp -Force)
    try {
        Update-AccessToken
        Write-Step $true "Signed in as $($secrets.UploaderEmail)"
        $y = Get-Random -Minimum 1990 -Maximum 2000
        $mo = Get-Random -Minimum 1 -Maximum 13
        $dir = '_prunetest/{0}/{1:D2}' -f $y, $mo
        $days = 1, 15, 28
        $times = '000001', '120000', '235959'
        $paths = @()
        for ($i = 0; $i -lt 3; $i++) {
            $f = Join-Path $tmp "part$i.txt"
            [IO.File]::WriteAllText($f, "PDB Archiver clean-up self-test $([guid]::NewGuid())")
            $h = (Get-FileHash -LiteralPath $f -Algorithm SHA256).Hash.ToLower()
            $stamp = '{0}{1:D2}{2:D2}_{3}' -f $y, $mo, $days[$i], $times[$i]
            $p = '{0}/selftest_{1}_{2}.txt' -f $dir, $stamp, $h.Substring(0, 8)
            $fi = Get-Item -LiteralPath $f
            [void](Send-ToStorage $fi $p)
            [void](Add-MetadataRow ([ordered]@{ file_name = "selftest_$stamp.txt"; storage_path = $p; size_bytes = $fi.Length; sha256 = $h; source_modified_at = (Get-Date).ToUniversalTime().ToString('o'); source_pc = "$env:COMPUTERNAME (clean-up self-test)" }))
            $paths += $p
        }
        Write-Step $true 'Stored 3 tiny test files and their table rows'

        $plan = @(Get-SupabasePlan | Where-Object { $_.storage_path -like "$dir/*" })
        $a1 = @($plan | Where-Object { $_.storage_path -eq $paths[0] })[0].action
        $a2 = @($plan | Where-Object { $_.storage_path -eq $paths[1] })[0].action
        $a3 = @($plan | Where-Object { $_.storage_path -eq $paths[2] })[0].action
        Write-Step (($a1 -eq 'keep-first') -and ($a2 -eq 'delete') -and ($a3 -eq 'keep-last')) "The server's rule marks the 1st file keep-first, the 2nd delete, the 3rd keep-last (it says: $a1 / $a2 / $a3)"

        $removed = @(Remove-FromStorage @($paths[0], $paths[2]))
        Write-Step ($removed.Count -eq 0) $(if ($removed.Count -eq 0) { 'The first and the last file are protected: asking Supabase to delete them removed nothing' } else { 'DANGER: Supabase DELETED a first/last file that should be protected. Do not switch the clean-up on.' })

        $removed = @(Remove-FromStorage @($paths[1]))
        $mid = ($removed -contains $paths[1])
        Write-Step $mid $(if ($mid) { 'The middle file was deleted from the bucket' } else { 'The middle file was NOT deleted: the delete permission is missing. Run the new supabase-setup.sql in the SQL Editor (it adds it), then run this test again.' })
        if ($mid) {
            Write-Step ((Set-PrunedRows @($paths[1])) -eq 1) 'The deletion was recorded in the table'
            $plan2 = @(Get-SupabasePlan | Where-Object { $_.storage_path -like "$dir/*" })
            Write-Step ($plan2.Count -eq 0) 'The made-up month now holds only its first and last file and has left the plan'
        }
        Write-Log "Note: the test leaves two tiny files (selftest_*) and their rows under _prunetest/ in the bucket; they are harmless."
    } catch {
        Write-Step $false "Stopped: $($_.Exception.Message)"
    } finally {
        Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
    return $script:selfTestOk
}

$done = @{}              # files already archived by this process (matters when AfterUpload = Keep)
$retryAt = @{}           # file key -> earliest time to try again after a failure
$foundAt = @{}           # file path -> when "Found ..." was last logged (so waiting files are visible in the log, but not every 30 s)
$lockedAt = @{}          # file path -> when "open in another program" was last logged
$lastFailMsg = @{}       # file key -> why the last attempt failed (shown while it waits to retry)
$sourceMissingLogged = $false

function Invoke-Pass {
    if (-not (Test-Path -LiteralPath $source)) {
        if (-not $script:sourceMissingLogged) { Write-Log "Source folder not found (disk missing?): $source - waiting for it" 'WARN'; $script:sourceMissingLogged = $true }
        $script:fileStates = @()
        $script:activity = "WAITING: the watched folder was not found: $source"
        $script:idleForCleanup = $false
        return
    }
    if ($script:sourceMissingLogged) { Write-Log "Source folder is back: $source"; $script:sourceMissingLogged = $false }

    $now = Get-Date
    $stableCutoff = $now.AddSeconds(-$stableSeconds)
    $pending = @()
    $states = @()
    foreach ($f in @(Get-ChildItem -LiteralPath $source -Filter $pattern -File | Sort-Object LastWriteTime)) {
        $k = '{0}|{1}|{2}' -f $f.FullName, $f.Length, $f.LastWriteTimeUtc.Ticks
        if ($done.ContainsKey($k)) { continue }
        $entry = @{ name = $f.Name; sizeMB = [math]::Round($f.Length / 1MB, 1); modified = $f.LastWriteTime.ToString('o'); state = 'ready'; detail = 'about to upload' }
        $states += $entry
        # Say in the log that a new file was noticed, so "why has it not been uploaded?" can always be answered.
        if (-not $foundAt.ContainsKey($f.FullName) -or ($now - $foundAt[$f.FullName]).TotalHours -ge 6) {
            $foundAt[$f.FullName] = $now
            Write-Log ('Found {0} ({1:N1} MB, modified {2:yyyy-MM-dd HH:mm:ss}); it is uploaded once it has been unchanged for {3} s' -f $f.Name, ($f.Length / 1MB), $f.LastWriteTime, $stableSeconds)
        }
        if ($f.LastWriteTime -gt $stableCutoff) {
            $entry.state = 'waiting'
            $entry.detail = if ($f.LastWriteTime -gt $now) { 'its date is in the FUTURE (check the PC clock or the file date); it waits until that time has passed' } else { 'unchanged for {0:N0} of {1} s' -f ($now - $f.LastWriteTime).TotalSeconds, $stableSeconds }
            continue
        }
        if ($retryAt.ContainsKey($k) -and $retryAt[$k] -gt $now) { $entry.state = 'retry'; $entry.detail = 'next try {0:HH:mm:ss}; last error: {1}' -f $retryAt[$k], $lastFailMsg[$k]; continue }
        if (-not (Test-FileReadable $f.FullName)) {
            $entry.state = 'locked'
            $entry.detail = 'open in another program'
            if (-not $lockedAt.ContainsKey($f.FullName) -or ($now - $lockedAt[$f.FullName]).TotalMinutes -ge 60) {
                $lockedAt[$f.FullName] = $now
                Write-Log "Waiting: $($f.Name) is open in another program; it is uploaded as soon as that program lets go of it" 'WARN'
            }
            continue
        }
        $pending += [pscustomobject]@{ File = $f; Key = $k }
    }
    $script:fileStates = @($states | Select-Object -First 25)
    $script:idleForCleanup = ($states.Count -eq 0)      # the month-end clean-up only runs while nothing is waiting to be uploaded
    if ($pending.Count -eq 0) { Set-IdleActivity; return }

    if (-not $DryRun) {
        try { Update-AccessToken } catch {
            Write-Log $_.Exception.Message 'ERROR'
            $script:lastError = [ordered]@{ at = (Get-Date).ToString('o'); file = ''; message = $_.Exception.Message }
            $script:activity = 'Cannot sign in to Supabase - will retry'
            $script:failures++
            foreach ($p in $pending) { $retryAt[$p.Key] = (Get-Date).AddMinutes($retryMinutes) }
            return
        }
    }

    foreach ($p in $pending) {
        try {
            Invoke-Archive $p.File
            if (-not $DryRun) { $script:archived++ }
            $done[$p.Key] = $true
            $retryAt.Remove($p.Key)
            $script:uploading = $null
        } catch {
            $script:failures++
            $retryAt[$p.Key] = (Get-Date).AddMinutes($retryMinutes)
            Write-Log "FAILED $($p.File.Name): $($_.Exception.Message) (local file untouched, retry in $retryMinutes min)" 'ERROR'
            $msg = $_.Exception.Message
            $lastFailMsg[$p.Key] = if ($msg.Length -gt 140) { $msg.Substring(0, 140) + '...' } else { $msg }
            $script:lastError = [ordered]@{ at = (Get-Date).ToString('o'); file = $p.File.Name; message = $msg }
            $script:uploading = $null
        }
    }
    # Everything that was ready has been handled (uploaded and gone, or failed and waiting to retry).
    $script:fileStates = @($script:fileStates | Where-Object { $_.state -ne 'ready' })
    Set-IdleActivity
}

Set-CleanupInfo 'not run yet'
$script:cleanupLastDay = Read-CleanupLastDay

# One-shot clean-up modes (used by the settings window): preview / run now / self-test, then exit.
if ($CleanupPreview -or $CleanupNow -or $CleanupSelfTest) {
    $okAll = $true
    try {
        if ($CleanupSelfTest) { $okAll = [bool](Invoke-CleanupSelfTest) }
        else { $okAll = [bool](Invoke-Cleanup ([bool]$CleanupPreview) ([bool]$CleanupPreview)).ok }
    } catch { Write-Log $_.Exception.Message 'ERROR'; $okAll = $false }
    if ($CleanupSelfTest) { Write-Log $(if ($okAll) { 'Clean-up self-test: PASSED' } else { 'Clean-up self-test: FAILED' }) $(if ($okAll) { 'INFO' } else { 'ERROR' }) }
    exit $(if ($okAll) { 0 } else { 1 })
}

Write-Log ("Started: watching '{0}' for '{1}' -> {2} (bucket '{3}'), program file dated {4:yyyy-MM-dd HH:mm}{5}" -f $source, $pattern, $url, $bucket, (Get-Item -LiteralPath $PSCommandPath).LastWriteTime, $(if ($DryRun) { ' [dry run]' } else { '' }))

# A background copy that keeps running would otherwise keep the old settings after they are changed or the program is updated.
# When its settings, password file or program file change, it ends itself; the watchdog task starts it again within 5 minutes.
$watchedFiles = @($ConfigPath, $SecretsPath, $PSCommandPath)
function Get-WatchStamp {
    ($watchedFiles | ForEach-Object { try { (Get-Item -LiteralPath $_ -ErrorAction Stop).LastWriteTimeUtc.Ticks } catch { 0 } }) -join '|'
}
$startStamp = Get-WatchStamp

$startedAt = Get-Date
$lastBeat = Get-Date
Write-Status -Force
do {
    try { Invoke-Pass } catch { $script:failures++; Write-Log "Pass failed: $($_.Exception.Message)" 'ERROR' }
    $script:passes++
    Write-Status -Force
    if (-not $Once -and (Test-CleanupDue)) { try { Invoke-ScheduledCleanup } catch { $script:failures++; Write-Log "Clean-up failed: $($_.Exception.Message)" 'ERROR' } }
    if (-not $Once -and (Get-WatchStamp) -ne $startStamp) {
        Write-Log 'Settings or program files changed - restarting so the changes take effect (the watchdog task starts it again within 5 minutes)'
        exit 0
    }
    # One line per hour proving the program is alive (and showing its memory use) in the log.
    if (-not $Once -and $heartbeatMin -gt 0 -and ((Get-Date) - $lastBeat).TotalMinutes -ge $heartbeatMin) {
        $lastBeat = Get-Date
        Write-Log ('Heartbeat: running for {0:N1} h, {1:N0} folder checks, {2} file(s) archived, {3} failure(s), memory {4:N0} MB' -f `
            ((Get-Date) - $startedAt).TotalHours, $script:passes, $script:archived, $script:failures, ([Diagnostics.Process]::GetCurrentProcess().PrivateMemorySize64 / 1MB))
    }
    if (-not $Once) { Start-Sleep -Seconds $pollSeconds }
} while (-not $Once)

if ($Once) {
    if ($script:failures -gt 0) { exit 1 }
    exit 0
}
