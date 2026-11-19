<#
.SYNOPSIS
    Settings, test and control window for the PDB Archiver (no command line needed).

.DESCRIPTION
    Settings tab : choose the folder to watch, the Supabase details and the behaviour; saves config.json / secrets.json.
    Test it tab  : step-by-step checks and test uploads, so you can trust the setup before relying on it.
    Run it tab   : install / remove the background task and watch recent activity.

    The upload tests run Upload-ToSupabase.ps1 itself, so a passing test means the real program works the same way.
    Test uploads are stored under "_tests/" in the bucket so they are easy to find and delete.
    Start it with Archiver-Setup.bat. -Headless builds the window without showing it (automated tests only).
#>
[CmdletBinding()]
param(
    [string]$ConfigPath,
    [string]$SecretsPath,
    [switch]$Headless
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
if (-not $Headless) {
    try {
        Add-Type -Namespace Native -Name Dpi -MemberDefinition '[System.Runtime.InteropServices.DllImport("user32.dll")] public static extern bool SetProcessDPIAware();'
        [void][Native.Dpi]::SetProcessDPIAware()      # sharp text on high-DPI screens
    } catch { }
}
try { [System.Windows.Forms.Application]::EnableVisualStyles() } catch { }

# $PSScriptRoot is empty inside a param() default on some Windows PowerShell builds, so the defaults are set here.
$root      = if ($PSScriptRoot) { $PSScriptRoot } elseif ($PSCommandPath) { Split-Path -Parent $PSCommandPath } else { (Get-Location).Path }
if (-not $ConfigPath)  { $ConfigPath  = Join-Path $root 'config.json' }
if (-not $SecretsPath) { $SecretsPath = Join-Path $root 'secrets.json' }
$uploader  = Join-Path $root 'Upload-ToSupabase.ps1'
$installer = Join-Path $root 'Install-Archiver.ps1'
$taskName  = 'PDB Supabase Archiver'
$installResult = Join-Path $root 'install-result.txt'
$tick      = [string][char]0x2714
$cross     = [string][char]0x2718
$cleanupSql = "delete from public.pdb_files where storage_path like '_tests/%';"
$green = [System.Drawing.Color]::FromArgb(0, 128, 0)
$red   = [System.Drawing.Color]::FromArgb(192, 0, 0)
$amber = [System.Drawing.Color]::FromArgb(176, 96, 0)
$gray  = [System.Drawing.Color]::DimGray

$script:cfg = $null
$script:secretsLocked = $false
$script:run = $null
$script:lastMessage = ''

$afterChoices = @(
    @{ Key = 'MoveToSent'; Text = 'Move the original to another folder (choose it below)' },
    @{ Key = 'Delete';     Text = 'Delete the original' },
    @{ Key = 'Keep';       Text = 'Leave the original where it is' }
)
$modeChoices = @(
    @{ Key = 'auto';      Text = 'Automatic (resumable for big files)' },
    @{ Key = 'resumable'; Text = 'Always resumable' },
    @{ Key = 'standard';  Text = 'Always standard (one request)' }
)
$hintRules = @(
    @('Invalid login credentials|invalid_grant|invalid_credentials', 'The uploader email or password typed on the Settings tab is wrong, or that user does not exist in this project (Supabase > Authentication > Users). This test uses what is typed in this window, not what the background program has saved: tick "Show" next to the password to check it.'),
    @('Email not confirmed', 'The uploader user is not confirmed. Re-create it in Authentication > Users with Auto Confirm User ticked.'),
    @('row-level security', 'Supabase refused the write. Run supabase-setup.sql in the SQL Editor, and make sure the email inside its policies is the same as the uploader email here.'),
    @('Bucket not found', 'The bucket does not exist. Run supabase-setup.sql, or create a private bucket with exactly this name.'),
    @('exceeded the maximum allowed size|Payload too large|HTTP 413', 'The file is bigger than the Storage upload size limit. Raise it in Supabase > Storage > Settings > Upload file size limit.'),
    @('PGRST205|Could not find the table|relation .* does not exist', 'The table was not found. Run supabase-setup.sql, and check the table name on the Settings tab.'),
    @('Invalid API key|No API key', 'Supabase did not accept the publishable key. Copy it again from Project Settings > API Keys.'),
    @('could not be resolved|Unable to connect|timed out|actively refused|No such host', 'This PC cannot reach Supabase. Check the internet connection and the project URL.'),
    @('delete permission is missing|refused every deletion|not in your Supabase project yet', 'The clean-up needs the updated supabase-setup.sql: open Supabase > SQL Editor, paste the whole file and run it (it is safe to run again), then repeat step 2.')
)

# ---------------------------------------------------------------- small helpers

function Read-JsonFile([string]$Path) {
    # $null = no such file, $false = file exists but cannot be read (locked down or not valid JSON)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    try { return (Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json) } catch { return $false }
}

function Write-JsonFile([string]$Path, $Object) {
    [IO.File]::WriteAllText($Path, ($Object | ConvertTo-Json -Depth 4), (New-Object System.Text.UTF8Encoding($false)))
}

function Get-Setting($Obj, [string]$Name, $Default) {
    if ($Obj -and $Obj -isnot [bool] -and $null -ne $Obj.$Name -and "$($Obj.$Name)" -ne '') { return $Obj.$Name }
    return $Default
}

function Show-Message([string]$Text, [string]$Title = 'PDB Archiver', [string]$Icon = 'Information') {
    if ($Headless) { $script:lastMessage = $Text; return }
    [void][System.Windows.Forms.MessageBox]::Show($form, $Text, $Title, 'OK', $Icon)
}

function Confirm-Action([string]$Text) {
    if ($Headless) { $script:lastMessage = $Text; return $true }
    return ([System.Windows.Forms.MessageBox]::Show($form, $Text, 'PDB Archiver', 'YesNo', 'Question') -eq [System.Windows.Forms.DialogResult]::Yes)
}

function Invoke-Safe([scriptblock]$Block) {
    try { & $Block } catch { Show-Message "Something went wrong:`n$($_.Exception.Message)" 'PDB Archiver' 'Error' }
}

function New-Ctl([string]$Type, $Parent, [int]$X, [int]$Y, [int]$W, [int]$H, [string]$Text = '') {
    $c = New-Object "System.Windows.Forms.$Type"
    $c.Location = New-Object System.Drawing.Point($X, $Y)
    $c.Size = New-Object System.Drawing.Size($W, $H)
    if ($Text) { $c.Text = $Text }
    if ($Type -eq 'Label') { $c.TextAlign = 'MiddleLeft' }
    $Parent.Controls.Add($c)
    return $c
}

function New-Num($Parent, [int]$X, [int]$Y, [int]$Min, [int]$Max, [int]$Value) {
    $n = New-Ctl NumericUpDown $Parent $X $Y 72 24
    $n.Minimum = $Min; $n.Maximum = $Max; $n.Value = $Value
    return $n
}

function Set-Num($Num, $Value) {
    $Num.Value = [Math]::Min($Num.Maximum, [Math]::Max($Num.Minimum, [decimal]$Value))
}

function Select-Choice($Combo, $Choices, [string]$Key) {
    $keys = @($Choices | ForEach-Object { $_.Key })
    $Combo.SelectedIndex = [Math]::Max(0, [Array]::IndexOf($keys, $Key))
}

# ---------------------------------------------------------------- the window

$form = New-Object System.Windows.Forms.Form
$form.Text = 'PDB Archiver - settings and tests'
$form.AutoScaleDimensions = New-Object System.Drawing.SizeF(96, 96)
$form.AutoScaleMode = 'Dpi'
$form.Font = New-Object System.Drawing.Font('Segoe UI', 9.5)
$form.ClientSize = New-Object System.Drawing.Size(900, 760)
$form.MinimumSize = New-Object System.Drawing.Size(920, 800)
$form.StartPosition = 'CenterScreen'

$tabs = New-Object System.Windows.Forms.TabControl
$tabs.Dock = 'Fill'
$form.Controls.Add($tabs)
$tabSettings = New-Object System.Windows.Forms.TabPage('  1. Settings  ')
$tabTest     = New-Object System.Windows.Forms.TabPage('  2. Test it  ')
$tabRun      = New-Object System.Windows.Forms.TabPage('  3. Run it  ')
$tabClean    = New-Object System.Windows.Forms.TabPage('  4. Month-end clean-up  ')
foreach ($t in $tabSettings, $tabTest, $tabRun, $tabClean) { $t.Padding = New-Object System.Windows.Forms.Padding(6); [void]$tabs.TabPages.Add($t) }

# ----- Settings tab
$pnlSet = New-Object System.Windows.Forms.Panel
$pnlSet.Dock = 'Fill'; $pnlSet.AutoScroll = $true
$tabSettings.Controls.Add($pnlSet)
$pnlSetBottom = New-Object System.Windows.Forms.Panel
$pnlSetBottom.Dock = 'Bottom'; $pnlSetBottom.Height = 52
$tabSettings.Controls.Add($pnlSetBottom)

$g1 = New-Ctl GroupBox $pnlSet 4 4 852 236 'A. Where does the nightly file arrive on this PC?'
[void](New-Ctl Label $g1 14 30 180 24 'Folder to watch:')
$txtSource = New-Ctl TextBox $g1 196 29 560 24
$btnBrowse = New-Ctl Button $g1 764 27 76 28 'Browse...'
$lblSrcHint = New-Ctl Label $g1 196 58 640 22
[void](New-Ctl Label $g1 14 90 180 24 'File name pattern:')
$txtPattern = New-Ctl TextBox $g1 196 89 160 24
$lblPatHint = New-Ctl Label $g1 364 90 470 24 '* means any characters, e.g. *.pdb. Use * alone to take every file.'
$lblPatHint.ForeColor = $gray
[void](New-Ctl Label $g1 14 124 180 24 'After a successful upload:')
$cmbAfter = New-Ctl ComboBox $g1 196 123 400 24
$cmbAfter.DropDownStyle = 'DropDownList'
foreach ($c in $afterChoices) { [void]$cmbAfter.Items.Add($c.Text) }
[void](New-Ctl Label $g1 14 158 180 24 'Move the original to:')
$txtMoveTo = New-Ctl TextBox $g1 196 157 560 24
$btnBrowseMove = New-Ctl Button $g1 764 155 76 28 'Browse...'
$lblMoveHint = New-Ctl Label $g1 196 186 640 40 "Empty = a folder named 'Sent' inside the watched folder. Any other folder on a local disk works too, but not the watched folder itself. Only used when 'Move the original' is chosen."
$lblMoveHint.ForeColor = $gray

$g2 = New-Ctl GroupBox $pnlSet 4 246 852 266 'B. Supabase (where the files are stored)'
[void](New-Ctl Label $g2 14 28 180 24 'Project URL:')
$txtUrl = New-Ctl TextBox $g2 196 27 640 24
[void](New-Ctl Label $g2 14 60 180 24 'Publishable key:')
$txtKey = New-Ctl TextBox $g2 196 59 640 24
[void](New-Ctl Label $g2 14 92 180 24 'Uploader email:')
$txtEmail = New-Ctl TextBox $g2 196 91 330 24
[void](New-Ctl Label $g2 14 124 180 24 'Uploader password:')
$txtPass = New-Ctl TextBox $g2 196 123 330 24
$txtPass.UseSystemPasswordChar = $true
$chkShow = New-Ctl CheckBox $g2 536 123 110 24 'Show'
[void](New-Ctl Label $g2 14 156 180 24 'Storage bucket:')
$txtBucket = New-Ctl TextBox $g2 196 155 330 24
[void](New-Ctl Label $g2 14 188 180 24 'Folder inside the bucket:')
$txtPrefix = New-Ctl TextBox $g2 196 187 330 24
$lblPrefixHint = New-Ctl Label $g2 536 188 300 24 'Optional, e.g. fuel-station-1'
$lblPrefixHint.ForeColor = $gray
[void](New-Ctl Label $g2 14 220 180 24 'Table for file details:')
$txtTable = New-Ctl TextBox $g2 196 219 330 24

$g3 = New-Ctl GroupBox $pnlSet 4 518 852 134 'C. Advanced (the defaults are fine)'
[void](New-Ctl Label $g3 14 28 200 24 'Look for new files every')
$numPoll = New-Num $g3 220 27 1 3600 30
[void](New-Ctl Label $g3 298 28 70 24 'seconds')
[void](New-Ctl Label $g3 14 62 200 24 'File must be unchanged for')
$numStable = New-Num $g3 220 61 0 3600 30
[void](New-Ctl Label $g3 298 62 70 24 'seconds')
[void](New-Ctl Label $g3 14 96 200 24 'Retry a failed upload after')
$numRetry = New-Num $g3 220 95 1 1440 5
[void](New-Ctl Label $g3 298 96 70 24 'minutes')
[void](New-Ctl Label $g3 440 28 150 24 'Upload method')
$cmbMode = New-Ctl ComboBox $g3 596 27 240 24
$cmbMode.DropDownStyle = 'DropDownList'
foreach ($c in $modeChoices) { [void]$cmbMode.Items.Add($c.Text) }
[void](New-Ctl Label $g3 440 62 150 24 'Resumable above')
$numResumable = New-Num $g3 596 61 1 512000 6
[void](New-Ctl Label $g3 674 62 40 24 'MB')

$btnSave = New-Ctl Button $pnlSetBottom 10 8 150 36 'Save settings'
$btnReload = New-Ctl Button $pnlSetBottom 170 8 150 36 'Reload from disk'
$lblSaved = New-Ctl Label $pnlSetBottom 332 8 520 36
$lblSaved.ForeColor = $gray

# ----- Test tab
$txtOut = New-Object System.Windows.Forms.TextBox
$txtOut.Multiline = $true; $txtOut.ReadOnly = $true; $txtOut.ScrollBars = 'Vertical'; $txtOut.Dock = 'Fill'
$txtOut.Font = New-Object System.Drawing.Font('Consolas', 9.5)
$txtOut.BackColor = [System.Drawing.Color]::White
$tabTest.Controls.Add($txtOut)
$pnlTestBottom = New-Object System.Windows.Forms.Panel
$pnlTestBottom.Dock = 'Bottom'; $pnlTestBottom.Height = 46
$tabTest.Controls.Add($pnlTestBottom)
$pnlTestTop = New-Object System.Windows.Forms.Panel
$pnlTestTop.Dock = 'Top'; $pnlTestTop.Height = 340
$tabTest.Controls.Add($pnlTestTop)

$lblIntro = New-Ctl Label $pnlTestTop 8 4 850 46 "Run the steps in order. They use what is currently typed on the Settings tab (no need to save first). Test uploads go into the folder '_tests/' of your bucket so they are easy to find and delete."
$btnTestLogin    = New-Ctl Button $pnlTestTop 8 56 250 32 '1. Test login and connection'
[void](New-Ctl Label $pnlTestTop 268 56 590 32 'Checks the project address, the key, the uploader email and password.')
$btnCheckFolder  = New-Ctl Button $pnlTestTop 8 94 250 32 '2. Check my folder'
[void](New-Ctl Label $pnlTestTop 268 94 590 32 'Lists the files this folder would upload. Changes nothing.')
$btnSendMsg      = New-Ctl Button $pnlTestTop 8 132 250 32 '3. Send a test message'
$txtMsg = New-Ctl TextBox $pnlTestTop 268 136 580 24 'Hello from the PDB Archiver setup window'
$btnSendLarge    = New-Ctl Button $pnlTestTop 8 170 250 32 '4. Send a large test file'
$numLargeMb = New-Num $pnlTestTop 268 174 7 512000 8
[void](New-Ctl Label $pnlTestTop 346 170 510 32 'MB of random data. Checks big-file (resumable) upload. Stays in the archive.')
$btnDry          = New-Ctl Button $pnlTestTop 8 208 250 32 '5. Preview my real upload'
[void](New-Ctl Label $pnlTestTop 268 208 590 32 'Dry run: shows what would be uploaded from your folder. Sends nothing.')
$btnReal         = New-Ctl Button $pnlTestTop 8 246 250 32 '6. Upload my real files once'
[void](New-Ctl Label $pnlTestTop 268 246 590 32 'Really uploads the files now. The originals stay where they are.')
$lblVerdict = New-Ctl Label $pnlTestTop 8 286 850 30
$lblVerdict.Font = New-Object System.Drawing.Font('Segoe UI', 11, [System.Drawing.FontStyle]::Bold)
$lblVerdict.ForeColor = $gray
$progress = New-Ctl ProgressBar $pnlTestTop 8 320 850 8
$progress.Style = 'Marquee'; $progress.MarqueeAnimationSpeed = 30; $progress.Visible = $false

$btnCopy   = New-Ctl Button $pnlTestBottom 8 6 130 32 'Copy output'
$btnClear  = New-Ctl Button $pnlTestBottom 146 6 100 32 'Clear'
$btnSql    = New-Ctl Button $pnlTestBottom 254 6 200 32 'Copy test clean-up SQL'
$btnDash   = New-Ctl Button $pnlTestBottom 462 6 220 32 'Open Supabase dashboard'
$testButtons = @($btnTestLogin, $btnCheckFolder, $btnSendMsg, $btnSendLarge, $btnDry, $btnReal)

# ----- Run tab
$txtAct = New-Object System.Windows.Forms.TextBox
$txtAct.Multiline = $true; $txtAct.ReadOnly = $true; $txtAct.ScrollBars = 'Vertical'; $txtAct.Dock = 'Fill'
$txtAct.Font = New-Object System.Drawing.Font('Consolas', 9.5)
$txtAct.BackColor = [System.Drawing.Color]::White
$tabRun.Controls.Add($txtAct)
$pnlRunTop = New-Object System.Windows.Forms.Panel
$pnlRunTop.Dock = 'Top'; $pnlRunTop.Height = 178
$tabRun.Controls.Add($pnlRunTop)

[void](New-Ctl Label $pnlRunTop 8 8 150 28 'Background task:')
$lblTask = New-Ctl Label $pnlRunTop 160 8 690 28
$lblTask.Font = New-Object System.Drawing.Font('Segoe UI', 10.5, [System.Drawing.FontStyle]::Bold)
$btnInstall = New-Ctl Button $pnlRunTop 8 44 270 36 'Install / update background task'
$btnRemove  = New-Ctl Button $pnlRunTop 286 44 160 36 'Remove task'
$btnRefresh = New-Ctl Button $pnlRunTop 454 44 100 36 'Refresh'
$btnLogs    = New-Ctl Button $pnlRunTop 562 44 170 36 'Open logs folder'
$btnLive    = New-Ctl Button $pnlRunTop 740 44 120 36 'Live console'
$lblRunNote = New-Ctl Label $pnlRunTop 8 88 850 62 "Installing makes the program start by itself every time this PC turns on (nobody needs to log in) and keep running; a watchdog restarts it within 5 minutes if it ever stops. Windows asks for administrator permission. Afterwards the password file is locked to administrators: to change settings later, right-click Archiver-Setup.bat and choose Run as administrator."
$lblActHead = New-Ctl Label $pnlRunTop 8 152 850 22 'Recent activity from the log:'

# ----- Month-end clean-up tab
$txtOutC = New-Object System.Windows.Forms.TextBox
$txtOutC.Multiline = $true; $txtOutC.ReadOnly = $true; $txtOutC.ScrollBars = 'Vertical'; $txtOutC.Dock = 'Fill'
$txtOutC.Font = New-Object System.Drawing.Font('Consolas', 9.5)
$txtOutC.BackColor = [System.Drawing.Color]::White
$tabClean.Controls.Add($txtOutC)
$pnlCleanBottom = New-Object System.Windows.Forms.Panel
$pnlCleanBottom.Dock = 'Bottom'; $pnlCleanBottom.Height = 46
$tabClean.Controls.Add($pnlCleanBottom)
$pnlCleanTop = New-Object System.Windows.Forms.Panel
$pnlCleanTop.Dock = 'Top'; $pnlCleanTop.Height = 410
$tabClean.Controls.Add($pnlCleanTop)

$lblCleanIntro = New-Ctl Label $pnlCleanTop 8 4 850 84 "At the end of every month, keep only the FIRST and the LAST file of that month and delete the files in between, to save space. It only touches finished months: the current month, months with 2 files or fewer, and your watched folder are never touched. Deleting cannot be undone. It stays OFF until you tick a box below, so try the three steps first."
$chkCleanSupabase = New-Ctl CheckBox $pnlCleanTop 8 92 850 24 'Clean up Supabase: keep only the first and the last file of each finished month'
$chkCleanLocal = New-Ctl CheckBox $pnlCleanTop 8 118 850 24 'Clean up the folder the originals are moved to, the same way (only files this program moved there)'
[void](New-Ctl Label $pnlCleanTop 8 146 250 24 'Clean a month from day')
$numCleanDay = New-Num $pnlCleanTop 262 145 1 28 2
[void](New-Ctl Label $pnlCleanTop 340 146 510 24 'of the next month (gives the last file of the month time to arrive)')
$btnSaveClean = New-Ctl Button $pnlCleanTop 8 178 150 34 'Save settings'
$lblSavedClean = New-Ctl Label $pnlCleanTop 166 178 690 34
$lblSavedClean.ForeColor = $gray
$lblCleanTry = New-Ctl Label $pnlCleanTop 8 220 850 24 'Try it in this order (steps 1 and 2 delete nothing that matters; step 3 really deletes):'
$lblCleanTry.Font = New-Object System.Drawing.Font('Segoe UI', 9.5, [System.Drawing.FontStyle]::Bold)
$btnCleanPreview = New-Ctl Button $pnlCleanTop 8 250 300 32 '1. Preview what would be deleted'
[void](New-Ctl Label $pnlCleanTop 318 250 540 32 'For every finished month: which two files stay and what would go. Deletes nothing.')
$btnCleanTest = New-Ctl Button $pnlCleanTop 8 288 300 32 '2. Test the clean-up on Supabase (safe)'
[void](New-Ctl Label $pnlCleanTop 318 288 540 32 'Uses 3 tiny made-up files: proves deleting works and the first/last files are protected.')
$btnCleanNow = New-Ctl Button $pnlCleanTop 8 326 300 32 '3. Run the clean-up now'
[void](New-Ctl Label $pnlCleanTop 318 326 540 32 'Really deletes, for the boxes ticked above. It also runs by itself once a day at night.')
$lblVerdictC = New-Ctl Label $pnlCleanTop 8 366 850 30
$lblVerdictC.Font = New-Object System.Drawing.Font('Segoe UI', 11, [System.Drawing.FontStyle]::Bold)
$lblVerdictC.ForeColor = $gray
$progressC = New-Ctl ProgressBar $pnlCleanTop 8 398 850 8
$progressC.Style = 'Marquee'; $progressC.MarqueeAnimationSpeed = 30; $progressC.Visible = $false
$btnCopyC = New-Ctl Button $pnlCleanBottom 8 6 130 32 'Copy output'
$btnClearC = New-Ctl Button $pnlCleanBottom 146 6 100 32 'Clear'
$cleanButtons = @($btnCleanPreview, $btnCleanTest, $btnCleanNow)

# ---------------------------------------------------------------- output helpers

# Two tabs show test output (Test it, Month-end clean-up); the "panel" says which one the running action writes to.
$script:panel = @{ Out = $txtOut; Verdict = $lblVerdict; Progress = $progress }
function Use-Panel([string]$Name) {
    $script:panel = if ($Name -eq 'clean') { @{ Out = $txtOutC; Verdict = $lblVerdictC; Progress = $progressC } } else { @{ Out = $txtOut; Verdict = $lblVerdict; Progress = $progress } }
}

function Add-Output([string]$Text) {
    # The uploader's output ends lines with LF only; Windows text boxes need CR+LF to start a new line.
    if ($Text) { $script:panel.Out.AppendText(($Text -replace "(?<!`r)`n", "`r`n")) }
}
function Add-Line([string]$Text) { $script:panel.Out.AppendText($Text + [Environment]::NewLine) }

function Set-Verdict([string]$Kind, [string]$Text) {
    $script:panel.Verdict.Text = $Text
    $script:panel.Verdict.ForeColor = switch ($Kind) { 'ok' { $green } 'fail' { $red } 'warn' { $amber } default { $gray } }
}

function Get-Hint([string]$Text) {
    foreach ($r in $hintRules) { if ($Text -match $r[0]) { return $r[1] } }
    return $null
}

function Add-Hint([string]$Text) {
    $h = Get-Hint $Text
    if ($h) { Add-Line "HINT: $h" }
}

function Get-ErrorText($ErrorRecord) {
    $status = 0
    if ($ErrorRecord.Exception.Response) { $status = [int]$ErrorRecord.Exception.Response.StatusCode }
    $body = ''
    if ($ErrorRecord.ErrorDetails -and $ErrorRecord.ErrorDetails.Message) { $body = $ErrorRecord.ErrorDetails.Message }
    elseif ($ErrorRecord.Exception.Response) {
        # Windows PowerShell does not always fill ErrorDetails; Supabase's explanation is then only in the response stream.
        try { $body = (New-Object IO.StreamReader($ErrorRecord.Exception.Response.GetResponseStream())).ReadToEnd() } catch { }
    }
    $text = $ErrorRecord.Exception.Message
    if ($status) { $text = "HTTP $status - $text" }
    return ("$text $body").Trim()
}

function Set-Busy([bool]$Busy) {
    foreach ($b in ($testButtons + $cleanButtons)) { $b.Enabled = -not $Busy }
    $script:panel.Progress.Visible = $Busy
}

# ---------------------------------------------------------------- settings: load / validate / save

function Get-Pattern { $p = $txtPattern.Text.Trim(); if ($p) { return $p } else { return '*' } }
function Get-AfterKey { return $afterChoices[[Math]::Max(0, $cmbAfter.SelectedIndex)].Key }
function Get-ModeKey { return $modeChoices[[Math]::Max(0, $cmbMode.SelectedIndex)].Key }

function Import-FormValues {
    $loaded = Read-JsonFile $ConfigPath
    $script:cfg = if ($loaded -is [bool]) { $null } else { $loaded }
    $sec = Read-JsonFile $SecretsPath
    $script:secretsLocked = ($sec -is [bool])
    if ($sec -is [bool]) { $sec = $null }

    $src = [string](Get-Setting $script:cfg 'SourceFolder' '')
    $txtSource.Text   = if ($src -match 'CHANGE-ME') { '' } else { $src }
    $txtPattern.Text  = [string](Get-Setting $script:cfg 'FilePattern' '*.pdb')
    Select-Choice $cmbAfter $afterChoices ([string](Get-Setting $script:cfg 'AfterUpload' 'MoveToSent'))
    $txtMoveTo.Text   = [string](Get-Setting $script:cfg 'MoveFolder' '')
    $txtUrl.Text      = [string](Get-Setting $script:cfg 'SupabaseUrl' '')
    $txtKey.Text      = [string](Get-Setting $script:cfg 'PublishableKey' '')
    $txtBucket.Text   = [string](Get-Setting $script:cfg 'Bucket' 'pdb-archive')
    $txtPrefix.Text   = [string](Get-Setting $script:cfg 'PathPrefix' '')
    $txtTable.Text    = [string](Get-Setting $script:cfg 'MetadataTable' 'pdb_files')
    $txtEmail.Text    = [string](Get-Setting $sec 'UploaderEmail' '')
    $pw               = [string](Get-Setting $sec 'UploaderPassword' '')
    $txtPass.Text     = if ($pw -match '^CHANGE-ME$') { '' } else { $pw }
    Set-Num $numPoll       (Get-Setting $script:cfg 'PollSeconds' 30)
    Set-Num $numStable     (Get-Setting $script:cfg 'StableSeconds' 30)
    Set-Num $numRetry      (Get-Setting $script:cfg 'RetryMinutes' 5)
    Set-Num $numResumable  (Get-Setting $script:cfg 'ResumableAboveMB' 6)
    $chkCleanSupabase.Checked = [bool](Get-Setting $script:cfg 'CleanupSupabase' $false)
    $chkCleanLocal.Checked    = [bool](Get-Setting $script:cfg 'CleanupLocal' $false)
    Set-Num $numCleanDay   (Get-Setting $script:cfg 'CleanupAfterDay' 2)
    Update-AfterUi
    Select-Choice $cmbMode $modeChoices ([string](Get-Setting $script:cfg 'UploadMode' 'auto'))
    $lblSaved.Text = if ($script:secretsLocked) { 'The saved password is locked to administrators, so it is not shown. Leave the password empty to keep it.' } else { '' }
    Update-FolderHint
}

function Update-AfterUi {
    # the "move to" folder only matters when the original is moved
    $move = ((Get-AfterKey) -eq 'MoveToSent')
    $txtMoveTo.Enabled = $move
    $btnBrowseMove.Enabled = $move
}

function Test-Form {
    $p = @()
    if (-not $txtSource.Text.Trim()) { $p += 'Choose the folder to watch.' }
    if ($txtUrl.Text.Trim() -notmatch '^https?://\S+$') { $p += 'The Supabase project URL must start with https://' }
    if (-not $txtKey.Text.Trim()) { $p += 'Enter the publishable key.' }
    if (-not $txtBucket.Text.Trim()) { $p += 'Enter the bucket name.' }
    if (-not $txtTable.Text.Trim()) { $p += 'Enter the table name.' }
    if ((Get-AfterKey) -eq 'MoveToSent' -and $txtMoveTo.Text.Trim() -and $txtSource.Text.Trim()) {
        $a = try { [IO.Path]::GetFullPath($txtSource.Text.Trim()).TrimEnd('\') } catch { $txtSource.Text.Trim() }
        $b = try { [IO.Path]::GetFullPath($txtMoveTo.Text.Trim()).TrimEnd('\') } catch { $txtMoveTo.Text.Trim() }
        if ($a -ieq $b) { $p += 'The folder to move the originals to must be a different folder than the folder to watch.' }
    }
    if (-not $script:secretsLocked) {
        if (-not $txtEmail.Text.Trim()) { $p += 'Enter the uploader email.' }
        if (-not $txtPass.Text) { $p += 'Enter the uploader password.' }
    }
    return $p
}

function Get-FormConfig {
    $c = [ordered]@{
        SourceFolder         = $txtSource.Text.Trim()
        FilePattern          = (Get-Pattern)
        SupabaseUrl          = $txtUrl.Text.Trim().TrimEnd('/')
        PublishableKey       = $txtKey.Text.Trim()
        Bucket               = $txtBucket.Text.Trim()
        PathPrefix           = $txtPrefix.Text.Trim().Trim('/', '\')
        MetadataTable        = $txtTable.Text.Trim()
        AfterUpload          = (Get-AfterKey)
        MoveFolder           = $txtMoveTo.Text.Trim()
        UploadMode           = (Get-ModeKey)
        ResumableAboveMB     = [int]$numResumable.Value
        CleanupSupabase      = [bool]$chkCleanSupabase.Checked
        CleanupLocal         = [bool]$chkCleanLocal.Checked
        CleanupAfterDay      = [int]$numCleanDay.Value
        CleanupHour          = [int](Get-Setting $script:cfg 'CleanupHour' 4)
        ChunkTimeoutSeconds  = [int](Get-Setting $script:cfg 'ChunkTimeoutSeconds' 300)
        PollSeconds          = [int]$numPoll.Value
        StableSeconds        = [int]$numStable.Value
        RetryMinutes         = [int]$numRetry.Value
        UploadTimeoutMinutes = [int](Get-Setting $script:cfg 'UploadTimeoutMinutes' 60)
        HeartbeatMinutes     = [double](Get-Setting $script:cfg 'HeartbeatMinutes' 60)
        LogFolder            = [string](Get-Setting $script:cfg 'LogFolder' '')
    }
    $host2 = [string](Get-Setting $script:cfg 'StorageHost' '')
    if ($host2) { $c['StorageHost'] = $host2 }
    $stateFolder = [string](Get-Setting $script:cfg 'StateFolder' '')
    if ($stateFolder) { $c['StateFolder'] = $stateFolder }
    return $c
}

function Save-Settings {
    $problems = @(Test-Form)
    if ($problems.Count) {
        Show-Message ("Please fix:`n- " + ($problems -join "`n- ")) 'Cannot save' 'Warning'
        return $false
    }
    if (-not (Test-Path -LiteralPath $txtSource.Text.Trim() -PathType Container)) {
        if (-not (Confirm-Action "This folder does not exist on this PC:`n$($txtSource.Text.Trim())`n`nSave anyway? (Fine when you are preparing settings for another PC.)")) { return $false }
    }
    $wasS = [bool](Get-Setting $script:cfg 'CleanupSupabase' $false)
    $wasL = [bool](Get-Setting $script:cfg 'CleanupLocal' $false)
    if (($chkCleanSupabase.Checked -and -not $wasS) -or ($chkCleanLocal.Checked -and -not $wasL)) {
        if (-not (Confirm-Action "You are switching ON the month-end clean-up.`n`nFrom now on, once a day at night, it PERMANENTLY DELETES files: in every finished month all but the first and the last file.`n`nHave you tried steps 1 and 2 on the 'Month-end clean-up' tab?`n`nSwitch it on?")) { return $false }
    }
    try {
        Write-JsonFile $ConfigPath (Get-FormConfig)
        if ($txtPass.Text) {
            $sec = [ordered]@{ UploaderEmail = $txtEmail.Text.Trim(); UploaderPassword = $txtPass.Text }
            $old = Read-JsonFile $SecretsPath
            if ($old -and $old -isnot [bool]) {
                # keep any other entries that were in the file (for example a GitHubToken), only the login is replaced
                foreach ($p in $old.PSObject.Properties) { if ($p.Name -notin 'UploaderEmail', 'UploaderPassword') { $sec[$p.Name] = $p.Value } }
            }
            Write-JsonFile $SecretsPath $sec
            $script:secretsLocked = $false
        }
    } catch [System.UnauthorizedAccessException] {
        Show-Message "Windows did not allow this window to write the settings files (they may be locked to administrators). Close it, right-click Archiver-Setup.bat and choose Run as administrator." 'Cannot save' 'Warning'
        return $false
    } catch {
        Show-Message "Could not save: $($_.Exception.Message)" 'Cannot save' 'Warning'
        return $false
    }
    $loaded = Read-JsonFile $ConfigPath
    if ($loaded -isnot [bool]) { $script:cfg = $loaded }
    $lblSaved.ForeColor = $green
    $lblSaved.Text = "$tick Saved at $(Get-Date -Format 'HH:mm:ss'). The background program restarts by itself within 5 minutes to use the new settings."
    $lblSavedClean.ForeColor = $green
    $lblSavedClean.Text = $lblSaved.Text
    return $true
}

function Update-FolderHint {
    $src = $txtSource.Text.Trim()
    if (-not $src) { $lblSrcHint.Text = 'Choose the folder where the nightly file is saved.'; $lblSrcHint.ForeColor = $gray; return }
    if (-not (Test-Path -LiteralPath $src -PathType Container)) { $lblSrcHint.Text = "$cross This folder was not found on this PC."; $lblSrcHint.ForeColor = $red; return }
    try {
        $files = @(Get-ChildItem -LiteralPath $src -Filter (Get-Pattern) -File -ErrorAction Stop)
        if ($files.Count -eq 0) {
            $lblSrcHint.Text = "$tick Folder found. No files match right now (normal if the file only arrives at night)."; $lblSrcHint.ForeColor = $gray
        } else {
            $n = $files | Sort-Object LastWriteTime -Descending | Select-Object -First 1
            $lblSrcHint.Text = "$tick Folder found. $($files.Count) matching file(s); newest: $($n.Name), $([math]::Round($n.Length / 1MB, 1)) MB, $($n.LastWriteTime.ToString('yyyy-MM-dd HH:mm'))"
            $lblSrcHint.ForeColor = $green
        }
    } catch { $lblSrcHint.Text = "$cross Cannot read this folder: $($_.Exception.Message)"; $lblSrcHint.ForeColor = $red }
}

# ---------------------------------------------------------------- tests that run inside the window

function Test-LoginFields {
    $p = @()
    if ($txtUrl.Text.Trim() -notmatch '^https?://\S+$') { $p += 'The project URL is missing or does not start with https://.' }
    if (-not $txtKey.Text.Trim()) { $p += 'The publishable key is missing.' }
    if (-not $txtEmail.Text.Trim()) { $p += 'The uploader email is missing.' }
    if (-not $txtPass.Text) { $p += 'The uploader password is missing (type it on the Settings tab).' }
    return $p
}

function Test-FileReadable([string]$Path) {
    try { $fs = [IO.File]::Open($Path, 'Open', 'Read', 'Read'); $fs.Close(); return $true } catch { return $false }
}

function Invoke-LoginTest {
    Use-Panel 'test'
    Add-Line '=== 1. Login and connection ==='
    $problems = @(Test-LoginFields)
    if ($problems.Count) { Add-Line ("[FAIL] " + ($problems -join ' ')); Set-Verdict 'fail' "$cross Fill in the Settings tab first"; return }
    $url = $txtUrl.Text.Trim().TrimEnd('/'); $key = $txtKey.Text.Trim()
    $oldCursor = $form.Cursor; $form.Cursor = 'WaitCursor'
    try {
        try {
            Invoke-WebRequest -UseBasicParsing -Uri "$url/auth/v1/settings" -Headers @{ apikey = $key } -TimeoutSec 20 | Out-Null
            Add-Line "[ OK ] Project reachable and the key is accepted: $url"
        } catch {
            $msg = Get-ErrorText $_
            Add-Line "[FAIL] Could not reach the project: $msg"
            # Every Supabase project answers on this address, so a 404 here can only mean the project URL itself is wrong.
            if ($msg -match 'HTTP 404') { Add-Line 'HINT: Supabase did not recognise that address. The project URL must be exactly https://<project-ref>.supabase.co with nothing after .co: copy it from Supabase > Project Settings > API > Project URL (not the address of a dashboard page).' }
            else { Add-Hint $msg }
            Set-Verdict 'fail' "$cross Cannot reach the project"; return
        }
        try {
            $body = [Text.Encoding]::UTF8.GetBytes((@{ email = $txtEmail.Text.Trim(); password = $txtPass.Text } | ConvertTo-Json))
            $resp = Invoke-RestMethod -Method Post -Uri "$url/auth/v1/token?grant_type=password" -Headers @{ apikey = $key } -ContentType 'application/json' -Body $body -TimeoutSec 20
            if (-not $resp.access_token) { throw 'no access token was returned' }
            Add-Line "[ OK ] Signed in as $($txtEmail.Text.Trim())"
        } catch {
            $msg = Get-ErrorText $_
            Add-Line "[FAIL] Sign-in failed: $msg"; Add-Hint $msg
            Set-Verdict 'fail' "$cross Sign-in failed"; return
        }
        Add-Line 'Next: step 3 checks that the bucket, the table and the permissions let the uploader store data.'
        Set-Verdict 'ok' "$tick Connection and login work"
    } finally { $form.Cursor = $oldCursor }
}

function Invoke-FolderCheck {
    Use-Panel 'test'
    Add-Line '=== 2. Check my folder ==='
    $src = $txtSource.Text.Trim(); $pat = Get-Pattern
    if (-not $src) { Add-Line '[FAIL] No folder chosen yet (Settings tab).'; Set-Verdict 'fail' "$cross Choose a folder first"; return }
    if (-not (Test-Path -LiteralPath $src -PathType Container)) { Add-Line "[FAIL] Folder not found on this PC: $src"; Set-Verdict 'fail' "$cross Folder not found"; return }
    Add-Line "[ OK ] Folder exists: $src"
    try { $files = @(Get-ChildItem -LiteralPath $src -Filter $pat -File -ErrorAction Stop | Sort-Object LastWriteTime -Descending) }
    catch { Add-Line "[FAIL] Cannot read the folder: $($_.Exception.Message)"; Set-Verdict 'fail' "$cross Cannot read the folder"; return }
    $sent = Join-Path $src 'Sent'
    $sentCount = if (Test-Path -LiteralPath $sent) { @(Get-ChildItem -LiteralPath $sent -File -ErrorAction SilentlyContinue).Count } else { 0 }
    if ($files.Count -eq 0) {
        Add-Line "[WARN] No files match '$pat' right now. Normal during the day if the file only arrives at night."
        if ($sentCount) { Add-Line "       The 'Sent' folder holds $sentCount already uploaded file(s)." }
        Set-Verdict 'warn' '! Folder is fine, but no matching files at the moment'; return
    }
    $stable = [int]$numStable.Value
    foreach ($f in ($files | Select-Object -First 10)) {
        $note = ''
        if (((Get-Date) - $f.LastWriteTime).TotalSeconds -lt $stable) { $note = '  <- changed in the last ' + $stable + ' s, would wait' }
        elseif (-not (Test-FileReadable $f.FullName)) { $note = '  <- in use by another program, would wait' }
        Add-Line ('   {0}  {1,9:N1} MB  {2}{3}' -f $f.LastWriteTime.ToString('yyyy-MM-dd HH:mm'), ($f.Length / 1MB), $f.Name, $note)
    }
    if ($files.Count -gt 10) { Add-Line "   ... and $($files.Count - 10) more" }
    if ($sentCount) { Add-Line "   ('Sent' folder holds $sentCount already uploaded file(s).)" }
    $total = ($files | Measure-Object Length -Sum).Sum
    Set-Verdict 'ok' ("$tick Folder OK: {0} matching file(s), {1:N1} MB in total" -f $files.Count, ($total / 1MB))
}

# ---------------------------------------------------------------- tests that run the real uploader script

function New-TempWorkDir {
    $d = Join-Path ([IO.Path]::GetTempPath()) ('pdb-archiver-test-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    [void](New-Item -ItemType Directory -Path $d -Force)
    return $d
}

function New-RandomFile([string]$Path, [int]$Mb) {
    $rng = New-Object System.Security.Cryptography.RNGCryptoServiceProvider
    $buf = New-Object byte[] (1MB)
    $fs = [IO.File]::Create($Path)
    try { for ($i = 0; $i -lt $Mb; $i++) { $rng.GetBytes($buf); $fs.Write($buf, 0, $buf.Length) } } finally { $fs.Close(); $rng.Dispose() }
}

function Start-UploaderRun([string]$Title, $Cfg, $Secrets, [string[]]$Flags, [string]$TmpDir, [scriptblock]$OnDone, $Context = $null) {
    if ($script:run) { return }
    $cfgFile = Join-Path $TmpDir 'config.json'; $secFile = Join-Path $TmpDir 'secrets.json'
    $out = Join-Path $TmpDir 'out.txt'; $err = Join-Path $TmpDir 'err.txt'
    Write-JsonFile $cfgFile $Cfg
    if ($Secrets) { Write-JsonFile $secFile $Secrets }
    Add-Line "=== $Title ==="
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$uploader`"", '-ConfigPath', "`"$cfgFile`"", '-SecretsPath', "`"$secFile`"") + $Flags
    $p = Start-Process powershell.exe -ArgumentList $argList -RedirectStandardOutput $out -RedirectStandardError $err -WindowStyle Hidden -PassThru
    $null = $p.Handle     # keeps the exit code available after the process ends
    $script:run = @{ Proc = $p; Out = $out; Err = $err; Pos = 0L; Tmp = $TmpDir; OnDone = $OnDone; Context = $Context; Text = (New-Object System.Text.StringBuilder) }
    Set-Busy $true
    Set-Verdict 'info' 'Running...'
    $timer.Start()
}

function Read-NewText([string]$Path, [long]$From) {
    try {
        $fs = [IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite')
        try {
            if ($fs.Length -le $From) { return @{ Text = ''; Pos = $From } }
            $null = $fs.Seek($From, 'Begin')
            $buf = New-Object byte[] ($fs.Length - $From)
            $n = $fs.Read($buf, 0, $buf.Length)
            return @{ Text = [Text.Encoding]::UTF8.GetString($buf, 0, $n); Pos = $From + $n }
        } finally { $fs.Close() }
    } catch { return @{ Text = ''; Pos = $From } }
}

function Update-RunOutput {
    $r = $script:run
    if (-not $r) { $timer.Stop(); return }
    $res = Read-NewText $r.Out $r.Pos
    if ($res.Text) { Add-Output $res.Text; [void]$r.Text.Append($res.Text) }
    $r.Pos = $res.Pos
    if (-not $r.Proc.HasExited) { return }
    $res = Read-NewText $r.Out $r.Pos
    if ($res.Text) { Add-Output $res.Text; [void]$r.Text.Append($res.Text) }
    $errText = ''
    try { $errText = (Get-Content -LiteralPath $r.Err -Raw -ErrorAction SilentlyContinue) } catch { }
    if ($errText -and $errText.Trim()) { Add-Line "[error output] $($errText.Trim())"; [void]$r.Text.Append($errText) }
    $timer.Stop()
    $script:run = $null
    Set-Busy $false
    $code = $r.Proc.ExitCode
    try { & $r.OnDone $code $r.Text.ToString() $r.Context } catch { Add-Line "Window error: $($_.Exception.Message)" }
    try { Remove-Item -LiteralPath $r.Tmp -Recurse -Force -ErrorAction Stop } catch { }
    Add-Line ''
}

function Complete-UploadTest([int]$Code, [string]$Text, [string]$What, [bool]$IsTestData) {
    $m = [regex]::Match($Text, 'Archived (.+?) -> (\S+) \(([\d,]+) bytes')
    if ($Code -eq 0 -and $m.Success) {
        $how = if ($Text -match '\(([\d.,]+) MB, (resumable|standard)\)') { $Matches[2] } else { 'standard' }
        Set-Verdict 'ok' "$tick $What stored in Supabase (method: $how)"
        Add-Line "Stored as: $($m.Groups[2].Value)"
        Add-Line 'A row describing it was added to the table. Check it in Supabase > Storage and Table Editor.'
        if ($IsTestData) { Add-Line "This test data stays in the archive (the uploader login cannot delete). Use 'Copy test clean-up SQL' when you want it gone." }
    } else {
        Set-Verdict 'fail' "$cross $What was NOT stored - see the messages above"
        Add-Hint $Text
    }
}

function Get-TestConfig([string]$SourceDir, [string]$Pattern, [string]$After, [string]$Prefix, [int]$StableSeconds) {
    $c = Get-FormConfig
    $c.SourceFolder = $SourceDir; $c.FilePattern = $Pattern; $c.AfterUpload = $After; $c.PathPrefix = $Prefix; $c.StableSeconds = $StableSeconds
    return $c
}

function Invoke-SendTest([bool]$Large) {
    Use-Panel 'test'
    $problems = @(Test-LoginFields)
    if ($problems.Count) { Add-Line ('[FAIL] ' + ($problems -join ' ')); Set-Verdict 'fail' "$cross Fill in the Settings tab first"; return }
    $tmp = New-TempWorkDir; $src = Join-Path $tmp 'src'; [void](New-Item -ItemType Directory -Path $src)
    if ($Large) {
        $mb = [int]$numLargeMb.Value
        $file = Join-Path $src 'TEST_large.bin'          # the uploader adds the date and a short hash to the stored name
        Add-Line "Creating $mb MB of random test data..."
        New-RandomFile $file $mb
        $title = "4. Large test file ($mb MB)"; $what = "The $mb MB test file"
    } else {
        $file = Join-Path $src 'TEST_message.txt'
        $lines = @('PDB Archiver test message', "Sent: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')", "From PC: $env:COMPUTERNAME", "Windows user: $env:USERNAME", "Message: $($txtMsg.Text)")
        [IO.File]::WriteAllLines($file, $lines)
        $title = '3. Test message'; $what = 'The test message'
    }
    (Get-Item $file).LastWriteTime = (Get-Date).AddSeconds(-2)
    $cfgObj = Get-TestConfig $src 'TEST_*' 'Delete' '_tests' 0
    Start-UploaderRun $title $cfgObj (Get-SecretsObject) @('-Once') $tmp { param($code, $text, $ctx) Complete-UploadTest $code $text $ctx.What $true } @{ What = $what }
}

function Get-SecretsObject { return [ordered]@{ UploaderEmail = $txtEmail.Text.Trim(); UploaderPassword = $txtPass.Text } }

function Get-RealFiles {
    $src = $txtSource.Text.Trim()
    if (-not $src -or -not (Test-Path -LiteralPath $src -PathType Container)) { return $null }
    return @(Get-ChildItem -LiteralPath $src -Filter (Get-Pattern) -File)
}

function Invoke-DryRun {
    Use-Panel 'test'
    $files = Get-RealFiles
    if ($null -eq $files) { Add-Line '[FAIL] Choose an existing folder first (Settings tab).'; Set-Verdict 'fail' "$cross Folder not found"; return }
    $tmp = New-TempWorkDir
    $cfgObj = Get-TestConfig $txtSource.Text.Trim() (Get-Pattern) (Get-AfterKey) $txtPrefix.Text.Trim().Trim('/', '\') ([int]$numStable.Value)
    Start-UploaderRun '5. Preview (dry run - nothing is sent)' $cfgObj $null @('-DryRun') $tmp { param($code, $text, $ctx)
        $n = ([regex]::Matches($text, '\[dry run\] would upload')).Count
        if ($code -eq 0 -and $n -gt 0) { Set-Verdict 'ok' "$tick Dry run: $n file(s) would be uploaded. Nothing was sent." }
        elseif ($code -eq 0) { Set-Verdict 'warn' '! Nothing to upload right now (no matching file, or it is still changing / in use).' }
        else { Set-Verdict 'fail' "$cross Dry run failed - see the messages above" }
    }
}

function Invoke-RealOnce {
    Use-Panel 'test'
    $problems = @(Test-LoginFields)
    if ($problems.Count) { Add-Line ('[FAIL] ' + ($problems -join ' ')); Set-Verdict 'fail' "$cross Fill in the Settings tab first"; return }
    $files = Get-RealFiles
    if ($null -eq $files) { Add-Line '[FAIL] Choose an existing folder first (Settings tab).'; Set-Verdict 'fail' "$cross Folder not found"; return }
    if ($files.Count -eq 0) { Add-Line "[WARN] No files match '$(Get-Pattern)' in the folder right now."; Set-Verdict 'warn' '! No files to upload right now'; return }
    $mb = [math]::Round((($files | Measure-Object Length -Sum).Sum) / 1MB, 1)
    if (-not (Confirm-Action "This really uploads $($files.Count) file(s) ($mb MB) from:`n$($txtSource.Text.Trim())`nto your Supabase archive.`n`nThe originals stay where they are (nothing is moved or deleted). Files that are still being written are skipped.`n`nContinue?")) { return }
    $tmp = New-TempWorkDir
    $cfgObj = Get-TestConfig $txtSource.Text.Trim() (Get-Pattern) 'Keep' $txtPrefix.Text.Trim().Trim('/', '\') ([int]$numStable.Value)
    Start-UploaderRun '6. Real upload, one pass (originals are kept)' $cfgObj (Get-SecretsObject) @('-Once') $tmp { param($code, $text, $ctx)
        $n = ([regex]::Matches($text, 'Archived .+ -> ')).Count
        if ($code -eq 0 -and $n -gt 0) { Set-Verdict 'ok' "$tick Uploaded $n file(s). The originals were left in place." }
        elseif ($code -eq 0) { Set-Verdict 'warn' '! Nothing was uploaded (files may still be changing or in use - try again in a minute).' }
        else { Set-Verdict 'fail' "$cross Upload failed - see the messages above"; Add-Hint $text }
    }
}

# ---------------------------------------------------------------- run tab

# ---------------------------------------------------------------- month-end clean-up tab

function Get-EffectiveMoveFolder {
    if ($txtMoveTo.Text.Trim()) { return $txtMoveTo.Text.Trim() }
    return (Join-Path $txtSource.Text.Trim() 'Sent')
}

function Complete-CleanupRun([int]$Code, [string]$Text, [string]$Mode) {
    $sum = [regex]::Match($Text, 'Clean-up summary[^:]*: (.+)')
    $summary = if ($sum.Success) { $sum.Groups[1].Value.Trim() } else { '' }
    if ($Mode -eq 'selftest') {
        if ($Code -eq 0 -and $Text -match 'Clean-up self-test: PASSED') {
            Set-Verdict 'ok' "$tick The clean-up works on your Supabase project and the first/last files are protected"
            Add-Line 'Next: step 1 shows what it would do to your real files; then you can tick a box above and Save.'
        } else { Set-Verdict 'fail' "$cross The clean-up test failed - see the messages above"; Add-Hint $Text }
        return
    }
    if ($Code -eq 0) {
        if ($Mode -eq 'preview') { Set-Verdict 'ok' "$tick Preview: $summary. Nothing was deleted." }
        else { Set-Verdict 'ok' "$tick Clean-up done: $summary" }
    } else {
        Set-Verdict 'fail' "$cross The clean-up did not finish - see the messages above"
        Add-Hint $Text
    }
}

function Invoke-CleanupRun([string]$Mode) {
    Use-Panel 'clean'
    $problems = @(Test-LoginFields)
    if ($problems.Count) { Add-Line ('[FAIL] ' + ($problems -join ' ')); Set-Verdict 'fail' "$cross Fill in the Settings tab first"; return }
    if ($Mode -eq 'now') {
        if (-not ($chkCleanSupabase.Checked -or $chkCleanLocal.Checked)) { Add-Line '[WARN] Tick at least one of the two boxes above first.'; Set-Verdict 'warn' '! Nothing is switched on'; return }
        $what = @()
        if ($chkCleanSupabase.Checked) { $what += 'in Supabase (the bucket)' }
        if ($chkCleanLocal.Checked) { $what += "in the folder $(Get-EffectiveMoveFolder)" }
        if (-not (Confirm-Action ("This PERMANENTLY DELETES files " + ($what -join ' and ') + ".`n`nIn every finished month with more than 2 files, only the first and the last file stay. This cannot be undone.`n`nTip: run step 1 (preview) first.`n`nDelete now?"))) { return }
    }
    $tmp = New-TempWorkDir
    $flag = switch ($Mode) { 'preview' { '-CleanupPreview' } 'selftest' { '-CleanupSelfTest' } default { '-CleanupNow' } }
    $title = switch ($Mode) { 'preview' { '1. Preview (nothing is deleted)' } 'selftest' { '2. Safe test of the clean-up on Supabase' } default { '3. Clean-up now' } }
    Start-UploaderRun $title (Get-FormConfig) (Get-SecretsObject) @($flag) $tmp { param($code, $text, $ctx) Complete-CleanupRun $code $text $ctx.Mode } @{ Mode = $Mode }
}

function Get-LogDirectory {
    $lf = [string](Get-Setting $script:cfg 'LogFolder' '')
    if ($lf) { return $lf } else { return (Join-Path $root 'logs') }
}

function Read-InstallResult {
    # install-result.txt is written by Install-Archiver.ps1: line 1 = OK / FAILED / REMOVED, line 2 = time, line 3 = details.
    if (-not (Test-Path -LiteralPath $installResult)) { return $null }
    try {
        $l = @(Get-Content -LiteralPath $installResult)
        if ($l.Count -lt 3) { return $null }
        return @{ Status = $l[0].Trim(); When = $l[1].Trim(); Message = (($l[2..($l.Count - 1)]) -join ' ').Trim() }
    } catch { return $null }
}

function Update-TaskStatus {
    $text = 'Not installed'; $color = $gray
    try {
        $t = Get-ScheduledTask -TaskName $taskName -ErrorAction Stop
        if ($t.State -eq 'Running') { $text = 'Installed and running'; $color = $green }
        elseif ($t.State -eq 'Disabled') { $text = 'Installed but disabled in Windows Task Scheduler'; $color = $red }
        else { $text = "Installed, currently $($t.State) (starts at boot and within 5 minutes if stopped)"; $color = $amber }
    } catch {
        # Windows may hide a task that an administrator created from a normal (non-administrator) window,
        # so fall back on what the installer itself reported.
        $r = Read-InstallResult
        if ($r -and $r.Status -eq 'OK') { $text = "Installed at $($r.When) (live state cannot be read from this window)"; $color = $green }
        elseif ($r -and $r.Status -eq 'FAILED') { $text = 'Last install attempt failed (click Install for details)'; $color = $red }
    }
    $lblTask.Text = $text; $lblTask.ForeColor = $color
}

function Get-StateDirectory {
    $sf = [string](Get-Setting $script:cfg 'StateFolder' '')
    if ($sf) { return $sf } else { return (Join-Path $root 'state') }
}

function Get-LiveSummary {
    # state\status.json is rewritten by the running program about once a second.
    $f = Join-Path (Get-StateDirectory) 'status.json'
    if (-not (Test-Path -LiteralPath $f)) { return @{ Text = 'Live: no status yet - the program is not running (or is an older version)'; Color = $gray } }
    try { $s = Get-Content -LiteralPath $f -Raw | ConvertFrom-Json } catch { return @{ Text = 'Live: status is being updated...'; Color = $gray } }
    $age = ((Get-Date) - [datetime]$s.updatedAt).TotalSeconds
    $alive = [bool](Get-Process -Id ([int]$s.pid) -ErrorAction SilentlyContinue)
    $limit = [Math]::Max(120, 6 * [int]$s.pollSeconds)
    $act = [string]$s.activity; if ($act.Length -gt 90) { $act = $act.Substring(0, 90) + '...' }
    if ($alive -and $age -le $limit) { return @{ Text = ('Live: RUNNING (updated {0:N0} s ago) - {1}' -f $age, $act); Color = $green } }
    if ($alive) { return @{ Text = ('Live: NOT RESPONDING - no update for {0:N0} min' -f ($age / 60)); Color = $amber } }
    return @{ Text = ('Live: NOT RUNNING - last update {0:N0} min ago' -f ($age / 60)); Color = $red }
}

function Update-Activity {
    $txt = 'No activity logged yet. Once the program has run, its log lines (uploads, heartbeats, errors) appear here.'
    try {
        $dir = Get-LogDirectory
        if (Test-Path -LiteralPath $dir) {
            $f = Get-ChildItem -LiteralPath $dir -Filter 'upload-*.log' -File | Sort-Object LastWriteTime -Descending | Select-Object -First 1
            if ($f) { $txt = (Get-Content -LiteralPath $f.FullName -Tail 60) -join [Environment]::NewLine }
        }
    } catch { $txt = "Could not read the log: $($_.Exception.Message)" }
    if ($txtAct.Text -ne $txt) { $txtAct.Text = $txt; $txtAct.SelectionStart = $txtAct.TextLength; $txtAct.ScrollToCaret() }
    $live = Get-LiveSummary
    $lblActHead.Text = $live.Text
    $lblActHead.ForeColor = $live.Color
}

function Invoke-Installer([string[]]$Extra) {
    Remove-Item -LiteralPath $installResult -Force -ErrorAction SilentlyContinue     # so an old result is never mistaken for this one
    try {
        Start-Process powershell.exe -Verb RunAs -Wait -ArgumentList (@('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$installer`"") + $Extra)
        return $true
    } catch { Show-Message "Not done: $($_.Exception.Message)" 'PDB Archiver' 'Warning'; return $false }
}

# ---------------------------------------------------------------- wiring

$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 300
$timer.Add_Tick({ Invoke-Safe { Update-RunOutput } })
$actTimer = New-Object System.Windows.Forms.Timer
$actTimer.Interval = 2000
$actTimer.Add_Tick({ if ($tabs.SelectedTab -eq $tabRun) { Update-Activity } })
$actTimer.Start()
$tabs.Add_SelectedIndexChanged({ if ($tabs.SelectedTab -eq $tabRun) { Update-TaskStatus; Update-Activity } })

$chkShow.Add_CheckedChanged({ $txtPass.UseSystemPasswordChar = -not $chkShow.Checked })
$txtSource.Add_Leave({ Update-FolderHint })
$txtPattern.Add_Leave({ Update-FolderHint })
$btnBrowse.Add_Click({ Invoke-Safe {
    $d = New-Object System.Windows.Forms.FolderBrowserDialog
    $d.Description = 'Choose the folder where the nightly file is saved'
    $d.ShowNewFolderButton = $false
    if ($txtSource.Text.Trim() -and (Test-Path -LiteralPath $txtSource.Text.Trim())) { $d.SelectedPath = $txtSource.Text.Trim() }
    if ($d.ShowDialog($form) -eq [System.Windows.Forms.DialogResult]::OK) { $txtSource.Text = $d.SelectedPath; Update-FolderHint }
} })
$btnSave.Add_Click({ Invoke-Safe { [void](Save-Settings) } })
$btnBrowseMove.Add_Click({ Invoke-Safe {
    $d = New-Object System.Windows.Forms.FolderBrowserDialog
    $d.Description = 'Choose the folder the originals are moved to after the upload'
    $d.ShowNewFolderButton = $true
    if ($txtMoveTo.Text.Trim() -and (Test-Path -LiteralPath $txtMoveTo.Text.Trim())) { $d.SelectedPath = $txtMoveTo.Text.Trim() }
    if ($d.ShowDialog($form) -eq [System.Windows.Forms.DialogResult]::OK) { $txtMoveTo.Text = $d.SelectedPath }
} })
$cmbAfter.Add_SelectedIndexChanged({ Update-AfterUi })
$btnSaveClean.Add_Click({ Invoke-Safe { [void](Save-Settings) } })
$btnCleanPreview.Add_Click({ Invoke-Safe { Invoke-CleanupRun 'preview' } })
$btnCleanTest.Add_Click({ Invoke-Safe { Invoke-CleanupRun 'selftest' } })
$btnCleanNow.Add_Click({ Invoke-Safe { Invoke-CleanupRun 'now' } })
$btnCopyC.Add_Click({ Invoke-Safe { if ($txtOutC.Text) { [System.Windows.Forms.Clipboard]::SetText($txtOutC.Text) } } })
$btnClearC.Add_Click({ $txtOutC.Clear(); Use-Panel 'clean'; Set-Verdict 'info' '' })
$btnReload.Add_Click({ Invoke-Safe { Import-FormValues } })

$btnTestLogin.Add_Click({ Invoke-Safe { Invoke-LoginTest } })
$btnCheckFolder.Add_Click({ Invoke-Safe { Invoke-FolderCheck } })
$btnSendMsg.Add_Click({ Invoke-Safe { Invoke-SendTest $false } })
$btnSendLarge.Add_Click({ Invoke-Safe { Invoke-SendTest $true } })
$btnDry.Add_Click({ Invoke-Safe { Invoke-DryRun } })
$btnReal.Add_Click({ Invoke-Safe { Invoke-RealOnce } })
$btnCopy.Add_Click({ Invoke-Safe { if ($txtOut.Text) { [System.Windows.Forms.Clipboard]::SetText($txtOut.Text) } } })
$btnClear.Add_Click({ $txtOut.Clear(); Use-Panel 'test'; Set-Verdict 'info' '' })
$btnSql.Add_Click({ Invoke-Safe {
    [System.Windows.Forms.Clipboard]::SetText($cleanupSql)
    Add-Line "Copied. Paste it in Supabase > SQL Editor to remove the test rows:  $cleanupSql"
    Add-Line "Also delete the '_tests' folder inside your bucket in Supabase > Storage."
} })
$btnDash.Add_Click({ Invoke-Safe {
    if ($txtUrl.Text.Trim() -match '^https://([a-z0-9]+)\.supabase\.co') { Start-Process "https://supabase.com/dashboard/project/$($Matches[1])" }
    else { Show-Message 'Type your Supabase project URL on the Settings tab first.' }
} })

$btnRefresh.Add_Click({ Invoke-Safe { Update-TaskStatus; Update-Activity } })
$btnLogs.Add_Click({ Invoke-Safe {
    $dir = Get-LogDirectory
    [void](New-Item -ItemType Directory -Path $dir -Force)
    Start-Process explorer.exe $dir
} })
$btnLive.Add_Click({ Invoke-Safe {
    $exe = Join-Path $root 'PdbArchiver-Live.exe'
    $bat = Join-Path $root 'Archiver-Live.bat'
    $target = if (Test-Path -LiteralPath $exe) { $exe } else { $bat }
    if (-not (Test-Path -LiteralPath $target)) { Show-Message 'PdbArchiver-Live.exe (or Archiver-Live.bat) was not found next to this program.' 'PDB Archiver' 'Warning'; return }
    Start-Process -FilePath $target -WorkingDirectory $root
} })
$btnInstall.Add_Click({ Invoke-Safe {
    if (-not (Save-Settings)) { return }
    if (-not (Confirm-Action "Install the background task now?`n`nIt will start by itself every time this PC turns on and keep watching:`n$($txtSource.Text.Trim())`n`nWindows will ask for administrator permission.")) { return }
    if (-not (Invoke-Installer @())) { Update-TaskStatus; return }
    Update-TaskStatus
    $r = Read-InstallResult
    if ($r -and $r.Status -eq 'OK') { Show-Message "Done. $($r.Message)" }
    elseif ($r) { Show-Message "The installation did not work:`n`n$($r.Message)" 'PDB Archiver' 'Warning' }
    else { Show-Message 'The installer did not report back. Open PowerShell as administrator, go to the program folder and run .\Install-Archiver.ps1 to see what happens.' 'PDB Archiver' 'Warning' }
} })
$btnRemove.Add_Click({ Invoke-Safe {
    if (-not (Confirm-Action 'Remove the background task? New files will no longer be uploaded automatically.')) { return }
    [void](Invoke-Installer @('-Remove'))
    Update-TaskStatus
    $r = Read-InstallResult
    if ($r -and $r.Status -eq 'FAILED') { Show-Message "The task could not be removed:`n`n$($r.Message)" 'PDB Archiver' 'Warning' }
} })

$form.Add_FormClosing({
    if ($script:run) { try { $script:run.Proc.Kill() } catch { } }
})

Import-FormValues
Update-TaskStatus
Update-Activity
if (-not $Headless) { [void]$form.ShowDialog() }
