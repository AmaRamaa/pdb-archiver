# PDB Archiver

Watches the folder where the nightly file is saved and moves every new file into a private **Supabase Storage** bucket,
plus one row per file in a database table. Works for any file type. Big files are uploaded in resumable chunks.
Nothing is ever deleted from Supabase unless you switch on the optional **month-end clean-up** (see below).

```
nightly file saved on disk -> unchanged for 30 s -> upload to Supabase -> row added -> original moved to another folder / deleted / left alone
```

## How it works

**It is a polling watcher, not an event listener.** The program runs all the time in the background. Every 30 seconds it looks in the
folder, does what is needed, and goes back to sleep. (Think "wait for the file, check again, repeat", not "Windows rings a bell".)

Why polling and not a listener (Windows file-system events)?
- Events can be missed (busy disk, event buffer overflow) and never fire for a file that arrived while the program or the PC was off.
  Polling just looks at what is in the folder, so it always catches up.
- A file being written produces a burst of events and no "finished" signal. Polling decides by looking at the file itself.
- The cost is a delay of about 30-60 seconds, which does not matter for a file that arrives at 1 AM.

**What happens to a file**
1. A new file appears (about 1 AM). Each check ignores it until it has been **unchanged for 30 seconds** and **no other program has it open**.
2. The program computes its SHA-256 fingerprint and picks a name: `[folder/]year/month/name_date-time_hash.ext`.
   The same file name every night is fine: each night gets its own name, nothing is overwritten.
3. It uploads the file. Up to 6 MB: one request. Larger: **resumable upload** in 6 MB chunks. If the connection drops or the PC restarts, it
   continues from where it stopped (the unfinished upload is remembered in `state\`, valid for 24 hours) instead of starting again.
4. It adds a row to the table: name, stored path, size, SHA-256, the file's own timestamp, PC name.
5. Only when the upload **and** the row both succeeded is the original dealt with (your choice, next section).
6. One line goes to `logs\upload-YYYY-MM.log`.

**When something goes wrong** the local file is never touched until the upload is confirmed.
| Situation | What happens |
|---|---|
| Internet or Supabase down | File stays; retried every 5 minutes; logged as an error |
| Connection drops mid-upload | Carries on from the last finished chunk |
| PC restarts or loses power mid-upload | After boot, resumes from the saved position (within 24 h), otherwise starts that file again |
| Same file seen twice (crash before the move) | Recognised by its fingerprint, not stored twice |
| File still being written / locked | Skipped, checked again 30 seconds later |
| Login token expires during a long upload | Renewed automatically |
| Wrong password / policy missing / size limit | Logged with Supabase's reason; the window's Test tab explains it in plain words |
| Folder's disk missing | Waits and says so once in the log, continues when the disk is back |
| Settings or program files changed (edited, updated, new zip copied over) | The running copy ends itself; the watchdog starts it again within 5 minutes with the new files |
| A new file is found | The log says "Found ..." with the time it will be uploaded; a locked file is reported as "open in another program" |

## After an upload: move, delete or leave the original

Settings tab > *After a successful upload*:
- **Move the original to another folder** (default): any folder on a local disk that you choose with *Browse*. Empty = a folder named `Sent`
  inside the watched folder. It must not be the watched folder itself (the program refuses that: the files would look new and upload over and over).
  A file that arrives twice under the same name never overwrites: the second one gets a short suffix.
- **Delete the original**: removed only after Supabase has confirmed the upload and the table row.
- **Leave the original where it is.**

`config.json`: `AfterUpload` (`MoveToSent` / `Delete` / `Keep`) and `MoveFolder`.

## Month-end clean-up (optional, off by default)

To save space, at the end of every month only the **first and the last file of that month** are kept; the files in between are deleted.
It can do this in **Supabase** and in the **folder the originals were moved to** (only files this program moved there).

**The rule** (the same for both): for every *finished* month that has **more than 2 files**, keep the earliest and the latest file (by the
file's own date) and delete the rest. Never touched: the current month, a month that has just ended until day 2 of the next month (so its last
file has time to arrive; the day is a setting), months with 1-2 files, test data (`_tests/`), files of a month while one of that month's files
is still waiting to be uploaded, and your watched folder. A second folder inside the bucket is cleaned as its own series.

**Safety design.** The uploader's login still cannot delete arbitrary files. The rule runs **on the server** (`pdb_prune_plan` in
`supabase-setup.sql`) and the only delete permission the login gets is "delete what that rule lists". So even a leaked password could never delete
a first or last file, the current month or anything else. The program only asks the server for the plan and deletes what it lists. Every
deletion is recorded in the table (`pruned_at`) and in the log. Files you remove by hand are never retried.

**Switching it on** (tab 4 of the settings window, *Month-end clean-up*):
1. Run the updated `supabase-setup.sql` in Supabase > SQL Editor (safe to run again).
2. Step **1. Preview**: shows for every finished month which two files stay and what would go. Deletes nothing.
3. Step **2. Test the clean-up on Supabase (safe)**: stores 3 tiny made-up files for a month long ago, deletes the middle one, and proves the first and
   last files cannot be deleted. It leaves two tiny `selftest_*` files under `_prunetest/`.
4. Tick the box(es), Save (it asks you to confirm). From then on it runs by itself **once a day, after 04:00**, when nothing is waiting to be uploaded.
   Step **3. Run the clean-up now** does the same immediately.

Local clean-up only applies when originals are *moved* to a folder. Command line: `Upload-ToSupabase.ps1 -CleanupPreview | -CleanupNow | -CleanupSelfTest`.
`config.json`: `CleanupSupabase`, `CleanupLocal`, `CleanupAfterDay` (default 2), `CleanupHour` (default 4). The live console shows the last result.

## Always on, from power-on, for weeks

- **Starts with the PC:** the installer registers a Windows scheduled task that runs as SYSTEM at every boot, so nobody needs to log in.
- **Never stopped by Windows:** the task has no run-time limit (Windows would otherwise stop a task after 72 hours).
- **Watchdog:** a second trigger tries to start it every 5 minutes. While it runs, the extra starts are ignored; if it ever died, it is back
  within 5 minutes.
- **Proof of life:** once an hour the log gets a line like `Heartbeat: running for 612.0 h, 73,440 folder checks, 27 file(s) archived,
  0 failure(s), memory 76 MB`. The Run tab of the window shows it live.
- **Tested for long runs:** an accelerated test made 335,679 folder checks (27 days at one check per 30 s is 77,760) with new files arriving
  throughout: no failures, memory flat at about 76 MB, no growth in open handles.
- **Keep the PC awake:** nothing can run while Windows sleeps. Windows Settings > System > Power > set Sleep to **Never** (when plugged in).
  After a reboot or Windows update it starts again by itself.

## Updating the other PC

The program lives in a git repository. Updates go **from the development PC to the other PC** like this:

1. **Development PC:** change things, then run `Publish-Update.ps1 -Message "what changed"`. It checks every script for errors, commits
   everything and pushes it to GitHub (the repository named in `update.json`).
2. **The other PC:** double-click **`PdbArchiver-Update.exe`** (or `Update-Archiver.bat`). It
   - asks GitHub for the newest commit and compares it with `version.json`;
   - downloads it as a zip (**git does not need to be installed**) and checks every script for errors **before touching anything**;
   - backs up the files it is about to replace into `backup\` (the newest 5 are kept);
   - copies the new program files. **Never replaced:** `config.json`, `secrets.json`, `update.json`, `logs\`, `state\`, `backup\`. Settings that a new version
     introduces are added to `config.json` with safe defaults; your values stay;
   - rebuilds the `.exe` launchers on that PC if their source changed;
   - tells you what, if anything, you still have to do (for example *run the new supabase-setup.sql*).
   The background program notices that its files changed and restarts itself within 5 minutes: no reinstall needed (only if the message says the
   task setup changed).
3. Something wrong? `Update-Archiver.ps1 -Rollback` puts the previous files back. `-Check` only reports whether an update is available.
   `-Source <folder or .zip>` updates without internet (USB stick).

`update.json` holds `{ "Repo": "owner/name", "Branch": "main" }`. The repository (`AmaRamaa/pdb-archiver`) is **private**, so the other PC needs a
**read-only token**, saved once as the first line of a file named `github-token.txt` next to `Update-Archiver.ps1`. That file is never replaced or
published by an update. (It is not `secrets.json` because the installer locks that file to administrators, so a normal user's updater could not read it.)
Create the token once, on github.com signed in as the owner:
1. Settings > Developer settings > Personal access tokens > *Fine-grained tokens* > *Generate new token*.
2. *Repository access*: **Only select repositories** > `pdb-archiver`. *Permissions* > Repository permissions > **Contents: Read-only**, nothing else. Pick an expiry
   (when it expires, the updater says "refused": make a new token and replace the line).
3. Copy the token (GitHub shows it once) into `github-token.txt`. It also works as the `PDB_GITHUB_TOKEN` environment variable.

Only update from a repository you control: an update replaces scripts that run on that PC (the background program runs as SYSTEM). The first time, copy the
whole folder over once (zip); after that the updater does the rest.

## If a program does not open

- `PdbArchiver-Setup.exe` (settings window), `PdbArchiver-Live.exe` (live console) and `PdbArchiver-Update.exe` (updater) are small launchers for the `.ps1`
  scripts next to them. If something is wrong they say what instead of closing silently. The `.bat` files do the same job.
- **Extract the whole zip first** (right-click the zip > Extract All). Starting a program from inside the zip does not work: the scripts next to it are missing.
- **"Windows protected your PC"** appears for any program that is not code-signed. Choose *More info* > *Run anyway*. To avoid it, right-click the
  zip > Properties > tick *Unblock* > OK *before* extracting.
- **Antivirus removed an .exe?** Right-click `Build-Launchers.ps1` > *Run with PowerShell*: it rebuilds all three from the source in `launchers\` with the
  C# compiler that is part of Windows. Or right-click the `.ps1` of the program > *Run with PowerShell*.
- The scripts do not use `$PSScriptRoot` in parameter defaults: on some Windows PowerShell versions that value is empty there, and a script
  started with no arguments (double-click, launcher, background task) stopped immediately.

## Seeing what it is doing (live console)

Double-click **PdbArchiver-Live.exe** (or `Archiver-Live.bat`, or the *Live console* button on the Run tab). It stays open and redraws every second:

```
STATUS    : RUNNING  - updated 1 s ago, checks the folder every 30 s
ACTIVITY  : Uploading NIGHTLY231020260000.pdb: 53% (72 of 136 MB)
WATCHING  : D:\Backups   (*.pdb)   after upload: MoveToSent
LAST UPLOAD / LAST ERROR / CLEAN-UP / FILES IN THE WATCHED FOLDER, NOT UPLOADED YET / LATEST LOG LINES
```

The running program writes `state\status.json` about once a second; the console only reads it. Status colours: **RUNNING** (green),
**NOT RESPONDING** (yellow: the process exists but has not updated for minutes), **NOT RUNNING** (red: it ended; the watchdog restarts it
within 5 minutes), **NO STATUS YET** (it never started, or it is an older version of the program, or it runs from another folder).

Each file waiting in the folder has a state: **waiting** (not unchanged for 30 s yet; the detail says how long, or that the file's date is in
the *future*, which keeps it waiting until that time has passed), **locked** (open in another program), **uploading** (with percent, or
"connection problem at 12 MB - next attempt 2 of 3"), **retry** (failed; shows the next try time and the last error).

**A new file was saved but nothing appeared in Supabase? Look at the console:**
1. *NO STATUS YET* or *NOT RUNNING*: the background task is not running. Settings window > Run it > Install, then check again.
2. *RUNNING* but the file is not listed: compare the *WATCHING* line with the folder the file was saved in, and check the name matches the pattern.
3. Listed as *waiting*: give it a minute (a 137 MB file takes about 30 s to upload after the 30 s wait). A date in the future: fix the PC clock or the file date.
4. *locked*: another program still has the file open. It is uploaded as soon as that program lets go.
5. *retry*: read the last error (internet, wrong password, size limit, missing policy).
6. The file is identical to one already uploaded: nothing new appears, by design. The log says `storage: exists, row: exists`.

## Setup

**Once, in Supabase (on your own computer)**
1. Dashboard > SQL Editor > run [supabase-setup.sql](supabase-setup.sql) (private bucket `pdb-archive`, table `pdb_files`, insert-only access, and the
   month-end clean-up rule). Safe to run again; run it again after an update that says so.
2. Authentication > Users > Add user: `pdb-uploader@example.com`, a long random password, **Auto Confirm User** ticked.
3. Storage > Settings > **Upload file size limit**: set it above your biggest file (Pro allows up to 500 GB, but with the organization's *spend cap* ON
   the maximum is lower: turn the cap off to allow the full limit).

The uploader login can add files and rows, and delete only what the month-end rule allows. Never put the `sb_secret_...` key on the other PC.

**On the PC where the file is saved**
1. Copy this whole folder to that PC, e.g. `C:\PdbArchiver`.
2. Double-click **PdbArchiver-Setup.exe** (or `Archiver-Setup.bat`). It opens the settings window:
   - **1. Settings**: Browse to the folder the file lands in, choose what happens to the original, check the Supabase details, type the uploader password, Save.
   - **2. Test it**: run the six steps in order (login, folder, test message, large test file, dry run, real upload with originals kept).
     Test uploads go under `_tests/` in the bucket. "Copy test clean-up SQL" gives you the statement that removes the test rows.
   - **3. Run it**: *Install / update background task* (asks for administrator permission). The status line then shows "Installed and running".
   - **4. Month-end clean-up**: optional, see above.
3. To change settings later: change them in the window and Save; the running program restarts itself within 5 minutes with them.
   After installing, the password file is locked to administrators, so open the window with right-click > Run as administrator to change it.
4. If *Install* reports a problem, the window shows the exact reason (the installer writes it to `install-result.txt`, together with the
   Windows and PowerShell versions). Usual causes: the administrator prompt was refused, `secrets.json` does not exist yet (press Save first),
   or the PC runs a Windows older than 8. If the installer succeeded but the Run tab cannot read the task (Windows hides tasks created by an
   administrator from a normal window), it shows "Installed at ..." based on the installer's report; open the window as administrator for live state.

Command-line alternative: copy `config.example.json` to `config.json` and edit it, copy `secrets.example.json` to `secrets.json`, run
`Upload-ToSupabase.ps1 -DryRun`, then `-Once`, then `Install-Archiver.ps1` in an administrator PowerShell (`-Remove` uninstalls).

## Files

| File | Purpose |
|---|---|
| `Archiver-Setup.bat` / `Archiver-Setup.ps1` | The settings, test and control window |
| `Upload-ToSupabase.ps1` | The program that runs in the background (the window's tests run this same script) |
| `Archiver-Live.bat` / `Archiver-Live.ps1` | The live state console (reads `state\status.json` and the log) |
| `Update-Archiver.bat` / `Update-Archiver.ps1` | Pulls the newest version onto this PC (see "Updating the other PC") |
| `PdbArchiver-Setup.exe`, `-Live.exe`, `-Update.exe` | Double-click launchers for the three programs above, with clear error messages |
| `launchers\`, `Build-Launchers.ps1` | Source of the .exe files, and a script that rebuilds them on your own PC with the C# compiler built into Windows |
| `Install-Archiver.ps1` | Registers / removes the start-at-boot task |
| `config.json`, `secrets.json`, `github-token.txt` | Settings of this PC (never replaced by an update); the uploader password lives only in `secrets.json`; `github-token.txt` is the read-only token for the private update repository |
| `config.example.json`, `update.json` | A settings template with every option; the repository the updater pulls from |
| `supabase-setup.sql` | Supabase setup (bucket, table, permissions, month-end clean-up rule); safe to run again |
| `Publish-Update.ps1` | Development PC only: check, commit and push a new version |
| `logs\`, `state\`, `backup\`, `version.json`, `install-result.txt` | Created while running: log files, unfinished-upload and live state, files replaced by the updater, installed version, installer's last result |

`config.json` options not in the window: `PathPrefix` (folder inside the bucket), `UploadMode` (`auto` / `resumable` / `standard`), `ResumableAboveMB`,
`PollSeconds`, `StableSeconds`, `RetryMinutes`, `HeartbeatMinutes` (0 = off), `LogFolder`, `StateFolder`.

## Things to know

- **Storage adds up.** Every night is kept as a full copy unless you use the month-end clean-up. At about 137 MB a night that is roughly 50 GB a year,
  and more if the file keeps growing. Pro includes 100 GB, then about $0.02 per GB per month (with the spend cap ON, uploads stop at the included amount).
- **The PC's disk fills too** if you keep originals in the moved-to folder: use "Delete the original" or the local month-end clean-up.
- The source folder must be on a local disk (the background task runs as SYSTEM and cannot see mapped network drives).
- Upload success is confirmed by Supabase's response; the SHA-256 is stored in the table so a file can be re-checked later.
