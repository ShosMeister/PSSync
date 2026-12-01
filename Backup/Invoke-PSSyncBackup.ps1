#+----------------------------------------------------------------------------------+
#| Invoke-PSSyncBackup.ps1 - Nightly PSSync NAS Backup                              |
#+----------------------------------------------------------------------------------+
#| Purpose:                                                                         |
#| Mirrors the configured local drives or folders (for example D:\ and E:\) to      |
#| folders on a NAS SMB share every night, as an emergency-restore copy of this     |
#| PC's data, using the PSSync module.                                              |
#|                                                                                  |
#| What It Does:                                                                    |
#| - Reads its settings and encrypted credentials from the config folder.           |
#| - Writes a live log to a synced folder (Nextcloud) so a run can be watched from  |
#|   any device.                                                                    |
#| - Closes classic Outlook so its PST files can be copied.                         |
#| - Maps the NAS share with the saved NAS credential.                              |
#| - Runs PSSync -Mirror for each job, with the exclusion file and, if set,         |
#|   -DeleteExcluded and a MaxDeletes safety limit.                                 |
#| - Deletes old logs by age and/or count.                                          |
#| - Emails a report: on failure (with the log attached), when a run deletes        |
#|   DeleteAlertCount or more items (with the list), or after every run if          |
#|   Email.SendOn is Always.                                                        |
#| - Records each successful run, so -CheckLastRun can warn by email when backups   |
#|   stop.                                                                          |
#|                                                                                  |
#| What It Does Not Do:                                                             |
#| - Does not image disks or use Volume Shadow Copy; files are copied one by one.   |
#| - Does not keep old versions; the NAS holds one current copy.                    |
#| - Does not back up files that are locked open all night (they are deferred).     |
#| - Does not restart Outlook after closing it.                                     |
#| - Does not deploy itself; Register-PSSyncBackupTask.ps1 does that.               |
#|                                                                                  |
#| How It Runs:                                                                     |
#| Task Scheduler runs the deployed copy of this script in                          |
#| <NextcloudArchiveRoot>\Scripts\Backup, never the development copy, so editing    |
#| the source cannot change the nightly job until it is deliberately redeployed.    |
#| The task runs in the signed-in user's session.                                   |
#|                                                                                  |
#| Inputs:                                                                          |
#| -ConfigDirectory  Folder holding Backup.Settings.psd1 and the credential files.  |
#| Defaults to Config beside this script.                                           |
#| -WhatIf           Preview: PSSync runs with -WhatIf, nothing on the NAS changes, |
#| Outlook is not closed, no email is sent.                                         |
#| -IgnoreDeleteLimit  Lift the MaxDeletes limit for this run only, to allow a      |
#| large deletion you intended.                                                     |
#| -CheckLastRun     Do not back up; email a warning if the last successful backup  |
#| is older than MissedRunAlertDays (used by the check task).                       |
#|                                                                                  |
#| Outputs:                                                                         |
#| Exit code 0 when every job succeeded, 1 when anything failed. The log            |
#| PSSyncBackup-<yyyyMMdd-HHmmss>.log in the synced Logs folder.                    |
#|                                                                                  |
#| Requirements:                                                                    |
#| - Windows PowerShell 5.1.                                                        |
#| - PSSync.psm1 in the folder above this script.                                   |
#| - Backup.Settings.psd1, nas-credential.xml and (for email) email-credential.xml  |
#|   in the config folder, created by the account that runs the task.               |
#| - The NAS reachable and each job's destination folder already present.           |
#|                                                                                  |
#| Restrictions:                                                                    |
#| - Credentials are DPAPI-encrypted: only the account that created them, on this   |
#|   PC, can use them.                                                              |
#| - The synced folder uploads the log only while its sync client is running.       |
#| - Paths of 260 characters or more cannot be copied under PowerShell 5.1 and are  |
#|   reported as errors.                                                            |
#+----------------------------------------------------------------------------------+
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$ConfigDirectory = (Join-Path $PSScriptRoot 'Config'),
    [switch]$IgnoreDeleteLimit,
    [switch]$CheckLastRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

#+----------------------------------------------------------------------------------+
#| -WhatIf is PowerShell's built-in switch. Remember it for PSSync and the Outlook  |
#| step, then turn it off for this script's own housekeeping, so the log file,      |
#| script archive, and NAS drive mapping still work in a preview run.               |
#+----------------------------------------------------------------------------------+
$Preview = [bool]$WhatIfPreference
$WhatIfPreference = $false

$DEFAULT_LOG_FLUSH_SECONDS = 10
$DEFAULT_LOG_RETENTION_DAYS = 10
$OUTLOOK_CLOSE_SECONDS = 120
$LARGE_FILE_BYTES = 100MB
$LOG_WRITE_ATTEMPTS = 5
$LOG_FAILURES_BEFORE_FALLBACK = 6
$IMPORTANT_LOG_PATTERN = 'START JOB:|END JOB:|FAILURE|ERROR:|All configured PSSync jobs completed'
$TRANSFER_START_PATTERN = '^(?:COPYING|UPDATING|VERIFYING): .* \((\d+) bytes\)$'
$VERBOSE_KEEP_PATTERN = '^(?:COPYING|UPDATING|VERIFYING|PROGRESS):'
$SCAN_PROGRESS_PATTERN = '^PROGRESS: (?:Enumerated|Analyzed) '
$SCAN_PROGRESS_SECONDS = 10
$MAX_EMAIL_DELETED_LINES = 500
$LAST_SUCCESS_FILE_NAME = 'PSSyncBackup-LastSuccess.txt'

$ConfigRoot = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ConfigDirectory)
$LocalLogDirectory = Join-Path $PSScriptRoot 'Logs'
$SettingsPath = Join-Path $ConfigRoot 'Backup.Settings.psd1'
$DefaultNasCredentialPath = Join-Path $ConfigRoot 'nas-credential.xml'
$PSSyncModulePath = Join-Path $PSScriptRoot '..\PSSync.psm1'
$DefaultExclusionFilePath = Join-Path $PSScriptRoot 'PSSyncBackup.Exclusions.txt'
$Timestamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$LogFileName = "PSSyncBackup-$Timestamp.log"
$Settings = $null
$LogPath = $null
$LogIsLocalFallback = $false
$LogWriteFailures = 0
$LogFlushSeconds = $DEFAULT_LOG_FLUSH_SECONDS
$LastLogFlush = Get-Date
$PendingLogLines = New-Object 'System.Collections.Generic.List[string]'
$LogEncoding = New-Object System.Text.UTF8Encoding($false)
$TaskResults = New-Object 'System.Collections.Generic.List[object]'
$HadFailure = $false
$NasDriveName = 'PSSyncNAS'
$NasDriveCreated = $false
$DeleteExcludedEnabled = $false
$MaxDeleteLimit = 0
$DeletedItemLines = New-Object 'System.Collections.Generic.List[string]'

#+----------------------------------------------------------------------------------+
#| Get-ArchiveLogDirectory - Returns The Synced Log Folder                          |
#+----------------------------------------------------------------------------------+
#| Purpose:                                                                         |
#| Works out the synced (Nextcloud) folder that holds the backup logs.              |
#|                                                                                  |
#| Inputs:                                                                          |
#| None.                                                                            |
#| - Uses $script:Settings: NextcloudArchiveRoot and LogDirectory (a folder name    |
#|   under the root, or a full path; default Logs).                                 |
#|                                                                                  |
#| Outputs:                                                                         |
#| Returns the folder path, or an empty string when no NextcloudArchiveRoot is set. |
#|                                                                                  |
#| State Changes:                                                                   |
#| - None.                                                                          |
#+----------------------------------------------------------------------------------+
function Get-ArchiveLogDirectory
{
    if ($null -eq $script:Settings)
    {
        return ''
    }

    $ArchiveRoot = [string]$script:Settings.NextcloudArchiveRoot
    if ([string]::IsNullOrWhiteSpace($ArchiveRoot))
    {
        return ''
    }

    $LogDirectoryName = 'Logs'
    if ($script:Settings.ContainsKey('LogDirectory') -and -not [string]::IsNullOrWhiteSpace([string]$script:Settings.LogDirectory))
    {
        $LogDirectoryName = [string]$script:Settings.LogDirectory
    }

    if ([System.IO.Path]::IsPathRooted($LogDirectoryName))
    {
        return $LogDirectoryName
    }

    return (Join-Path $ArchiveRoot $LogDirectoryName)
}

#+----------------------------------------------------------------------------------+
#| New-BackupLogFile - Creates This Run's Log File                                  |
#+----------------------------------------------------------------------------------+
#| Purpose:                                                                         |
#| Creates the log folder if needed and an empty log file for this run.             |
#|                                                                                  |
#| Inputs:                                                                          |
#| Directory As String                                                              |
#| - Folder to hold the log.                                                        |
#|                                                                                  |
#| Outputs:                                                                         |
#| Returns the full path of the log file.                                           |
#|                                                                                  |
#| State Changes:                                                                   |
#| - Creates the folder and the file if they do not exist.                          |
#|                                                                                  |
#| Error Handling:                                                                  |
#| Throws if the folder or file cannot be created.                                  |
#+----------------------------------------------------------------------------------+
function New-BackupLogFile
{
    param(
        [Parameter(Mandatory = $true)][string]$Directory
    )

    New-Item -ItemType Directory -Path $Directory -Force -ErrorAction Stop | Out-Null
    $NewLogPath = Join-Path $Directory $script:LogFileName
    if (-not (Test-Path -LiteralPath $NewLogPath -PathType Leaf))
    {
        New-Item -ItemType File -Path $NewLogPath -Force -ErrorAction Stop | Out-Null
    }

    return $NewLogPath
}

#+----------------------------------------------------------------------------------+
#| Initialize-BackupLog - Chooses Where This Run Logs                               |
#+----------------------------------------------------------------------------------+
#| Purpose:                                                                         |
#| Opens the run's log in the synced folder, or in the local Logs folder if the     |
#| synced folder cannot be used.                                                    |
#|                                                                                  |
#| Inputs:                                                                          |
#| None.                                                                            |
#| - Uses $script:Settings, including the optional LogFlushSeconds.                 |
#|                                                                                  |
#| Outputs:                                                                         |
#| None.                                                                            |
#|                                                                                  |
#| State Changes:                                                                   |
#| - Sets $script:LogPath, $script:LogIsLocalFallback and $script:LogFlushSeconds.  |
#| - Creates the log file.                                                          |
#|                                                                                  |
#| Error Handling:                                                                  |
#| Falls back to the local folder if the synced folder fails; throws only if both   |
#| fail.                                                                            |
#+----------------------------------------------------------------------------------+
function Initialize-BackupLog
{
    if ($null -ne $script:Settings -and $script:Settings.ContainsKey('LogFlushSeconds'))
    {
        $script:LogFlushSeconds = [Math]::Max(1, [int]$script:Settings.LogFlushSeconds)
    }

    $ArchiveLogDirectory = Get-ArchiveLogDirectory
    if (-not [string]::IsNullOrWhiteSpace($ArchiveLogDirectory))
    {
        try
        {
            $script:LogPath = New-BackupLogFile -Directory $ArchiveLogDirectory
            $script:LogIsLocalFallback = $false
            return
        }
        catch
        {
            Write-Host ('WARNING: Could not create the Nextcloud log in {0}; logging locally: {1}' -f $ArchiveLogDirectory, $_.Exception.Message)
        }
    }

    $script:LogPath = New-BackupLogFile -Directory $script:LocalLogDirectory
    $script:LogIsLocalFallback = $true
}

#+----------------------------------------------------------------------------------+
#| Write-BackupLog - Writes One Line To The Log                                     |
#+----------------------------------------------------------------------------------+
#| Purpose:                                                                         |
#| Timestamps a message, shows it on the console, and queues it for the log file.   |
#|                                                                                  |
#| Responsibilities:                                                                |
#| - Writes the queue to the file when LogFlushSeconds has passed.                  |
#| - Writes immediately for -Flush, job start/end, errors and failures, and the     |
#|   start of a large file transfer.                                                |
#|                                                                                  |
#| Inputs:                                                                          |
#| Message As String                                                                |
#| - The text to log (may be empty).                                                |
#|                                                                                  |
#| Flush As Switch                                                                  |
#| - Write the queue to the file now.                                               |
#|                                                                                  |
#| Outputs:                                                                         |
#| None.                                                                            |
#|                                                                                  |
#| State Changes:                                                                   |
#| - Adds to $script:PendingLogLines; may call Save-BackupLog.                      |
#|                                                                                  |
#| Design Notes:                                                                    |
#| Writing in short bursts, not on every line, gives the sync client quiet moments  |
#| in which to upload the file.                                                     |
#+----------------------------------------------------------------------------------+
function Write-BackupLog
{
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Message,
        [switch]$Flush
    )

    $Line = '{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff'), $Message
    Write-Host $Line
    $script:PendingLogLines.Add($Line)

    $FlushNow = $Flush -or ($Message -match $script:IMPORTANT_LOG_PATTERN)
    if (-not $FlushNow -and $Message -match $script:TRANSFER_START_PATTERN)
    {
        $FlushNow = ([int64]$Matches[1] -ge $script:LARGE_FILE_BYTES)
    }

    if ($FlushNow -or ((Get-Date) - $script:LastLogFlush).TotalSeconds -ge $script:LogFlushSeconds)
    {
        Save-BackupLog
    }
}

#+----------------------------------------------------------------------------------+
#| Save-BackupLog - Appends Queued Lines To The Log File                            |
#+----------------------------------------------------------------------------------+
#| Purpose:                                                                         |
#| Writes all queued log lines to the log file.                                     |
#|                                                                                  |
#| Responsibilities:                                                                |
#| - Opens, appends and closes the file each time, shared for read/write/delete so  |
#|   viewers and the sync client are never locked out.                              |
#| - Retries a busy file a few times; keeps the lines queued if it still fails.     |
#| - After several failed flushes, switches to the local log folder.                |
#|                                                                                  |
#| Inputs:                                                                          |
#| None.                                                                            |
#| - Uses $script:PendingLogLines and $script:LogPath.                              |
#|                                                                                  |
#| Outputs:                                                                         |
#| None.                                                                            |
#|                                                                                  |
#| State Changes:                                                                   |
#| - Appends to the log file and clears the queue on success.                       |
#| - Updates $script:LastLogFlush and $script:LogWriteFailures.                     |
#+----------------------------------------------------------------------------------+
function Save-BackupLog
{
    $script:LastLogFlush = Get-Date
    if ($script:PendingLogLines.Count -eq 0 -or $null -eq $script:LogPath)
    {
        return
    }

    $Text = ($script:PendingLogLines -join [Environment]::NewLine) + [Environment]::NewLine
    $Bytes = $script:LogEncoding.GetBytes($Text)
    $LastError = ''

    for ($lp = 1; $lp -le $script:LOG_WRITE_ATTEMPTS; $lp = $lp + 1)
    {
        $Stream = $null
        try
        {
            $Stream = [System.IO.FileStream]::new(
                $script:LogPath,
                [System.IO.FileMode]::Append,
                [System.IO.FileAccess]::Write,
                ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete)
            )
            $Stream.Write($Bytes, 0, $Bytes.Length)
            $Stream.Flush()
            $script:PendingLogLines.Clear()
            $script:LogWriteFailures = 0
            return
        }
        catch
        {
            $LastError = $_.Exception.Message
            Start-Sleep -Milliseconds 200
        }
        finally
        {
            if ($null -ne $Stream)
            {
                $Stream.Dispose()
            }
        }
    }

    $script:LogWriteFailures = $script:LogWriteFailures + 1
    Write-Host ('WARNING: Could not write the log file {0} ({1} failed flushes); {2} lines held for retry: {3}' -f $script:LogPath, $script:LogWriteFailures, $script:PendingLogLines.Count, $LastError)

    if (-not $script:LogIsLocalFallback -and $script:LogWriteFailures -ge $script:LOG_FAILURES_BEFORE_FALLBACK)
    {
        Switch-BackupLogToLocal
    }
}

#+----------------------------------------------------------------------------------+
#| Switch-BackupLogToLocal - Moves Logging To The Local Folder                      |
#+----------------------------------------------------------------------------------+
#| Purpose:                                                                         |
#| Continues logging in the local Logs folder after repeated failures to write the  |
#| synced log.                                                                      |
#|                                                                                  |
#| Inputs:                                                                          |
#| None.                                                                            |
#|                                                                                  |
#| Outputs:                                                                         |
#| None.                                                                            |
#|                                                                                  |
#| State Changes:                                                                   |
#| - Creates a local log file and points $script:LogPath at it.                     |
#| - Sets $script:LogIsLocalFallback.                                               |
#|                                                                                  |
#| Limitations:                                                                     |
#| - Lines already written stay in the synced log; the rest go to the local log,    |
#|   which is copied to the synced folder at the end.                               |
#+----------------------------------------------------------------------------------+
function Switch-BackupLogToLocal
{
    $FailedLogPath = $script:LogPath
    try
    {
        $script:LogPath = New-BackupLogFile -Directory $script:LocalLogDirectory
        $script:LogIsLocalFallback = $true
        $script:LogWriteFailures = 0
        $Line = '{0} WARNING: Could not write the Nextcloud log {1}; continuing in the local log {2}.' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff'), $FailedLogPath, $script:LogPath
        Write-Host $Line
        $script:PendingLogLines.Insert(0, $Line)
        Save-BackupLog
    }
    catch
    {
        $script:LogPath = $FailedLogPath
        Write-Host ('WARNING: Could not create the local fallback log: {0}' -f $_.Exception.Message)
    }
}

#+----------------------------------------------------------------------------------+
#| Copy-LocalLogToNextcloud - Copies A Fallback Log To The Synced Folder            |
#+----------------------------------------------------------------------------------+
#| Purpose:                                                                         |
#| When the run logged locally, copies that log to the synced log folder at the     |
#| end.                                                                             |
#|                                                                                  |
#| Inputs:                                                                          |
#| None.                                                                            |
#|                                                                                  |
#| Outputs:                                                                         |
#| None.                                                                            |
#|                                                                                  |
#| State Changes:                                                                   |
#| - Writes PSSyncBackup-<timestamp>.local.log in the synced log folder, so a       |
#|   partial synced log of the same run is not overwritten.                         |
#|                                                                                  |
#| Error Handling:                                                                  |
#| Throws if the copy fails; the caller logs a warning.                             |
#+----------------------------------------------------------------------------------+
function Copy-LocalLogToNextcloud
{
    if (-not $script:LogIsLocalFallback -or $null -eq $script:LogPath)
    {
        return
    }

    $ArchiveLogDirectory = Get-ArchiveLogDirectory
    if ([string]::IsNullOrWhiteSpace($ArchiveLogDirectory))
    {
        return
    }

    New-Item -ItemType Directory -Path $ArchiveLogDirectory -Force -ErrorAction Stop | Out-Null
    $ArchiveCopyPath = Join-Path $ArchiveLogDirectory ($script:LogFileName -replace '\.log$', '.local.log')
    Copy-Item -LiteralPath $script:LogPath -Destination $ArchiveCopyPath -Force -ErrorAction Stop
}

#+----------------------------------------------------------------------------------+
#| Remove-OldBackupLogs - Deletes Old Log Files                                     |
#+----------------------------------------------------------------------------------+
#| Purpose:                                                                         |
#| Keeps a log folder from growing without limit.                                   |
#|                                                                                  |
#| Responsibilities:                                                                |
#| - Deletes a log older than RetentionDays.                                        |
#| - Deletes a log that is not among the newest LogsToKeep.                         |
#|                                                                                  |
#| Inputs:                                                                          |
#| Directory As String                                                              |
#| - Log folder; ignored if blank or missing.                                       |
#|                                                                                  |
#| RetentionDays As Integer                                                         |
#| - Age in days after which a log is deleted.                                      |
#|                                                                                  |
#| LogsToKeep As Integer                                                            |
#| - Number of newest logs to keep; 0 means no count limit.                         |
#|                                                                                  |
#| Outputs:                                                                         |
#| None.                                                                            |
#|                                                                                  |
#| State Changes:                                                                   |
#| - Deletes PSSyncBackup-*.log files only; nothing else in the folder.             |
#|                                                                                  |
#| Error Handling:                                                                  |
#| Files that cannot be deleted are skipped silently.                               |
#+----------------------------------------------------------------------------------+
function Remove-OldBackupLogs
{
    param(
        [AllowEmptyString()][string]$Directory,
        [Parameter(Mandatory = $true)][int]$RetentionDays,
        [int]$LogsToKeep = 0
    )

    if ([string]::IsNullOrWhiteSpace($Directory) -or -not (Test-Path -LiteralPath $Directory -PathType Container))
    {
        return
    }

    $OldestAllowed = (Get-Date).AddDays(-$RetentionDays)
    $Logs = @(Get-ChildItem -LiteralPath $Directory -Filter 'PSSyncBackup-*.log' -File -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending)

    for ($lp = 0; $lp -lt $Logs.Count; $lp = $lp + 1)
    {
        $TooOld = $Logs[$lp].LastWriteTime -lt $OldestAllowed
        $TooMany = ($LogsToKeep -gt 0) -and ($lp -ge $LogsToKeep)
        if ($TooOld -or $TooMany)
        {
            Remove-Item -LiteralPath $Logs[$lp].FullName -Force -ErrorAction SilentlyContinue
        }
    }
}

#+----------------------------------------------------------------------------------+
#| ConvertTo-BackupMessage - Converts PSSync Output To Log Text                     |
#+----------------------------------------------------------------------------------+
#| Purpose:                                                                         |
#| Turns one record from PSSync's combined output streams into a line of log text.  |
#|                                                                                  |
#| Inputs:                                                                          |
#| Record As Object                                                                 |
#| - An information, verbose, error or other output record.                         |
#|                                                                                  |
#| Outputs:                                                                         |
#| Returns the message text, or an empty string for records to skip.                |
#|                                                                                  |
#| State Changes:                                                                   |
#| - None.                                                                          |
#|                                                                                  |
#| Design Notes:                                                                    |
#| Only COPYING, UPDATING, VERIFYING and PROGRESS verbose lines are kept; verbose   |
#| chatter from cmdlets such as New-Item is dropped.                                |
#+----------------------------------------------------------------------------------+
function ConvertTo-BackupMessage
{
    param(
        [Parameter(Mandatory = $true)][object]$Record
    )

    if ($Record -is [System.Management.Automation.InformationRecord])
    {
        if ($Record.MessageData -is [System.Management.Automation.HostInformationMessage])
        {
            return [string]$Record.MessageData.Message
        }
        return [string]$Record.MessageData
    }

    if ($Record -is [System.Management.Automation.VerboseRecord])
    {
        if ($Record.Message -match $script:VERBOSE_KEEP_PATTERN)
        {
            return [string]$Record.Message
        }
        return ''
    }

    return [string]$Record
}

#+----------------------------------------------------------------------------------+
#| Invoke-BackupJob - Runs PSSync For One Job                                       |
#+----------------------------------------------------------------------------------+
#| Purpose:                                                                         |
#| Mirrors one source to its NAS destination folder and records the result.         |
#|                                                                                  |
#| Responsibilities:                                                                |
#| - Checks the source and destination folders exist.                               |
#| - Runs PSSync with -Mirror, -ChangesOnly, the exclusion file, -Verbose and, if   |
#|   set, -DeleteExcluded and -MaxDelete.                                           |
#| - Keeps every DELETED line for the deletion alert email.                         |
#| - Logs each message as it arrives; thins scan progress to one line every 10      |
#|   seconds and logs transfer lines only for large files.                          |
#| - Reads the counts from PSSync's summary.                                        |
#|                                                                                  |
#| Inputs:                                                                          |
#| Job As Hashtable                                                                 |
#| - Name, Source, and Destination (folder under the NAS share).                    |
#|                                                                                  |
#| PreviewMode As Switch                                                            |
#| - Run PSSync with -WhatIf.                                                       |
#|                                                                                  |
#| Outputs:                                                                         |
#| None returned. Adds a result object to $script:TaskResults.                      |
#|                                                                                  |
#| State Changes:                                                                   |
#| - Changes the NAS destination (unless PreviewMode).                              |
#| - Sets $script:HadFailure when the job fails.                                    |
#|                                                                                  |
#| Error Handling:                                                                  |
#| A job fails if a folder is missing, PSSync reports errors (including the delete  |
#| limit being exceeded), or PSSync ends without its summary. Other jobs still run. |
#+----------------------------------------------------------------------------------+
function Invoke-BackupJob
{
    param(
        [Parameter(Mandatory = $true)][hashtable]$Job,
        [Parameter(Mandatory = $true)][switch]$PreviewMode
    )

    $DestinationPath = '{0}:\{1}' -f $script:NasDriveName, $Job.Destination
    $Status = 'Succeeded'
    $RunSummary = [PSCustomObject]@{
        FoundSummary = $false
        Errors = 0
        DeferredFiles = 0
        Copied = 0
        Updated = 0
        DeletedFiles = 0
        DeletedDirectories = 0
        DeletedExcluded = 0
    }

    #+----------------------------------------------------------------------------------+
    #| PSSync reports scan and analysis progress every 100 items. Only one of those     |
    #| lines is logged every SCAN_PROGRESS_SECONDS, which keeps the log readable and    |
    #| small; every change line is still logged.                                        |
    #+----------------------------------------------------------------------------------+
    $LastScanProgress = [datetime]::MinValue

    Write-BackupLog ('START JOB: {0}; Source={1}; Destination={2}' -f $Job.Name, $Job.Source, $DestinationPath)
    Write-BackupLog 'Mirror mode is ON: destination-only files and directories will be deleted during a live run.'

    try
    {
        if (-not (Test-Path -LiteralPath $Job.Source -PathType Container))
        {
            throw "Source directory is unavailable: $($Job.Source)"
        }

        if (-not (Test-Path -LiteralPath $DestinationPath -PathType Container))
        {
            throw "NAS destination folder is unavailable: $DestinationPath"
        }

        #+----------------------------------------------------------------------------------+
        #| -Verbose turns on PSSync's COPYING / PROGRESS / VERIFYING lines. They are only   |
        #| produced when asked for, so ordinary interactive PSSync runs are unchanged.      |
        #+----------------------------------------------------------------------------------+
        #+----------------------------------------------------------------------------------+
        #| -DeleteExcluded (setting DeleteExcluded = $true) also removes NAS copies of      |
        #| anything that matches the exclusion file.                                        |
        #+----------------------------------------------------------------------------------+
        $PSSyncParameters = @{
            Source = $Job.Source
            Destination = $DestinationPath
            Mirror = $true
            ChangesOnly = $true
            ExcludeFrom = $script:ExclusionFilePath
            DeleteExcluded = $script:DeleteExcludedEnabled
            MaxDelete = $script:MaxDeleteLimit
            Verbose = $true
            WhatIf = [bool]$PreviewMode
        }

        PSSync @PSSyncParameters *>&1 | ForEach-Object `
        {
            $Message = ConvertTo-BackupMessage -Record $_
            if (-not [string]::IsNullOrWhiteSpace($Message))
            {
                if ($Message -match '^Errors:\s*(\d+)\s*$')
                {
                    $RunSummary.FoundSummary = $true
                    $RunSummary.Errors = [int]$Matches[1]
                }
                elseif ($Message -match '^(?:Deferred Files|Would Defer Transient):\s*(\d+)\s*$')
                {
                    $RunSummary.DeferredFiles = [int]$Matches[1]
                }
                elseif ($Message -match '^Copied:\s*(\d+)\s*$')
                {
                    $RunSummary.Copied = [int]$Matches[1]
                }
                elseif ($Message -match '^Updated:\s*(\d+)\s*$')
                {
                    $RunSummary.Updated = [int]$Matches[1]
                }
                elseif ($Message -match '^Deleted Files:\s*(\d+)\s*$')
                {
                    $RunSummary.DeletedFiles = [int]$Matches[1]
                }
                elseif ($Message -match '^(?:Deleted Excluded|Would Delete Excluded):\s*(\d+)\s*$')
                {
                    $RunSummary.DeletedExcluded = [int]$Matches[1]
                }
                elseif ($Message -match '^Deleted Directories:\s*(\d+)\s*$')
                {
                    $RunSummary.DeletedDirectories = [int]$Matches[1]
                }

                #+----------------------------------------------------------------------------------+
                #| COPYING / UPDATING / VERIFYING lines are only logged for large files, where the  |
                #| transfer takes long enough to be worth watching; small files just get their      |
                #| COPIED line.                                                                     |
                #+----------------------------------------------------------------------------------+
                if ($Message -match $script:TRANSFER_START_PATTERN -and [int64]$Matches[1] -lt $script:LARGE_FILE_BYTES)
                {
                    return
                }

                if ($Message -match $script:SCAN_PROGRESS_PATTERN)
                {
                    if (((Get-Date) - $LastScanProgress).TotalSeconds -lt $script:SCAN_PROGRESS_SECONDS)
                    {
                        return
                    }
                    $LastScanProgress = Get-Date
                }

                if (-not $PreviewMode -and $Message -cmatch '^DELETED')
                {
                    $script:DeletedItemLines.Add(('{0}: {1}' -f $Job.Name, $Message))
                }

                Write-BackupLog $Message
            }
        }

        if (-not $PreviewMode -and -not $RunSummary.FoundSummary)
        {
            throw 'PSSync returned without its final error summary; marking this job failed.'
        }

        if ($RunSummary.Errors -gt 0)
        {
            throw "PSSync reported $($RunSummary.Errors) file-system or verification error(s)."
        }
    }
    catch
    {
        $Status = 'Failed'
        $script:HadFailure = $true
        Write-BackupLog ('JOB FAILURE: {0}: {1}' -f $Job.Name, $_.Exception.Message)
    }

    $Result = [PSCustomObject]@{
        Name = $Job.Name
        Source = $Job.Source
        Destination = $DestinationPath
        Status = $Status
        Errors = $RunSummary.Errors
        DeferredFiles = $RunSummary.DeferredFiles
        Copied = $RunSummary.Copied
        Updated = $RunSummary.Updated
        DeletedFiles = $RunSummary.DeletedFiles
        DeletedDirectories = $RunSummary.DeletedDirectories
        DeletedExcluded = $RunSummary.DeletedExcluded
    }

    $script:TaskResults.Add($Result)
    Write-BackupLog ('END JOB: {0}; Status={1}; Copied={2}; Updated={3}; DeletedFiles={4}; DeletedExcluded={5}; PSSyncErrors={6}; DeferredTransientFiles={7}' -f $Result.Name, $Result.Status, $Result.Copied, $Result.Updated, $Result.DeletedFiles, $Result.DeletedExcluded, $Result.Errors, $Result.DeferredFiles)
}

#+----------------------------------------------------------------------------------+
#| Get-EmailSetupProblems - Checks The Email Settings                               |
#+----------------------------------------------------------------------------------+
#| Purpose:                                                                         |
#| Finds out whether the report email is set up, so a missing setup is noticed at   |
#| once rather than on the night a backup fails.                                    |
#|                                                                                  |
#| Responsibilities:                                                                |
#| - SmtpServer, From and To must be filled in and not the example.com              |
#|   placeholders.                                                                  |
#| - SendOn, if present, must be Failure or Always.                                 |
#| - The SMTP credential file must exist when one is configured.                    |
#|                                                                                  |
#| Inputs:                                                                          |
#| EmailSettings As Hashtable                                                       |
#| - The Email section of the settings (may be $null).                              |
#|                                                                                  |
#| ConfigRoot As String                                                             |
#| - Folder holding the credential file.                                            |
#|                                                                                  |
#| Outputs:                                                                         |
#| Returns a list of problem descriptions; empty when email is set up.              |
#|                                                                                  |
#| State Changes:                                                                   |
#| - None.                                                                          |
#|                                                                                  |
#| Usage:                                                                           |
#| Called at the start of every run, and by Register-PSSyncBackupTask.ps1, which    |
#|     refuses to register the task if any problem is found.                        |
#+----------------------------------------------------------------------------------+
function Get-EmailSetupProblems
{
    param(
        [AllowNull()][object]$EmailSettings,
        [Parameter(Mandatory = $true)][string]$ConfigRoot
    )

    $Problems = New-Object 'System.Collections.Generic.List[string]'
    if ($null -eq $EmailSettings)
    {
        $Problems.Add('the Email section is missing from the settings file')
        return $Problems
    }

    foreach ($SettingName in @('SmtpServer', 'From', 'To'))
    {
        $Value = [string]$EmailSettings[$SettingName]
        if ([string]::IsNullOrWhiteSpace($Value))
        {
            $Problems.Add(('Email.{0} is empty' -f $SettingName))
        }
        elseif ($Value -match 'example\.com')
        {
            $Problems.Add(('Email.{0} is still the example value ({1})' -f $SettingName, $Value))
        }
    }

    $SendOn = [string]$EmailSettings['SendOn']
    if (-not [string]::IsNullOrWhiteSpace($SendOn) -and $SendOn -notin @('Failure', 'Always'))
    {
        $Problems.Add(('Email.SendOn is ''{0}''; use ''Failure'' or ''Always''' -f $SendOn))
    }

    $CredentialName = [string]$EmailSettings['CredentialFile']
    if (-not [string]::IsNullOrWhiteSpace($CredentialName))
    {
        $CredentialPath = Join-Path $ConfigRoot $CredentialName
        if (-not (Test-Path -LiteralPath $CredentialPath -PathType Leaf))
        {
            $Problems.Add(('the SMTP credential file is missing: {0}' -f $CredentialPath))
        }
    }

    return $Problems
}

#+----------------------------------------------------------------------------------+
#| Get-RunDeletionCount - Totals The Deletions In A Run                             |
#+----------------------------------------------------------------------------------+
#| Purpose:                                                                         |
#| Adds up everything the jobs deleted from the NAS, for the deletion alert.        |
#|                                                                                  |
#| Inputs:                                                                          |
#| Results As Object[]                                                              |
#| - One result per job (may be empty).                                             |
#|                                                                                  |
#| Outputs:                                                                         |
#| Returns DeletedFiles + DeletedDirectories + DeletedExcluded over all jobs.       |
#|                                                                                  |
#| State Changes:                                                                   |
#| - None.                                                                          |
#+----------------------------------------------------------------------------------+
function Get-RunDeletionCount
{
    param(
        [AllowEmptyCollection()][object[]]$Results = @()
    )

    $Total = 0
    foreach ($Result in $Results)
    {
        $Total = $Total + [int]$Result.DeletedFiles + [int]$Result.DeletedDirectories + [int]$Result.DeletedExcluded
    }
    return $Total
}

#+----------------------------------------------------------------------------------+
#| Send-BackupEmail - Sends A Backup Report Email                                   |
#+----------------------------------------------------------------------------------+
#| Purpose:                                                                         |
#| Emails the result of a run, or a warning that the backup has not run.            |
#|                                                                                  |
#| Responsibilities:                                                                |
#| - Failure: each job's counts, with the zipped log attached.                      |
#| - DeleteAlert: each job's counts and the list of deleted items (sent when a run  |
#|   deletes at least DeleteAlertCount items).                                      |
#| - Success: each job's counts (sent when Email.SendOn is Always).                 |
#| - MissedRun: the time of the last successful backup (sent by -CheckLastRun).     |
#| - Signs in to the SMTP server with the encrypted credential, using TLS.          |
#|                                                                                  |
#| Inputs:                                                                          |
#| EmailSettings As Hashtable                                                       |
#| - The Email section of the settings.                                             |
#|                                                                                  |
#| Kind As String                                                                   |
#| - Failure, DeleteAlert, Success or MissedRun.                                    |
#|                                                                                  |
#| TranscriptPath As String                                                         |
#| - This run's log file (may be empty for MissedRun).                              |
#|                                                                                  |
#| Results As Object[]                                                              |
#| - One result per job (may be empty).                                             |
#|                                                                                  |
#| DeletedLines As String[]                                                         |
#| - The DELETED lines from the run, for DeleteAlert.                               |
#|                                                                                  |
#| Detail As String                                                                 |
#| - Extra text placed under the opening line (used by MissedRun).                  |
#|                                                                                  |
#| Outputs:                                                                         |
#| None.                                                                            |
#|                                                                                  |
#| State Changes:                                                                   |
#| - Creates and deletes a temporary zip of the log in %TEMP% (Failure only).       |
#|                                                                                  |
#| Error Handling:                                                                  |
#| Throws if the email cannot be sent; the caller logs EMAIL FAILURE.               |
#|                                                                                  |
#| Limitations:                                                                     |
#| - At most MAX_EMAIL_DELETED_LINES deleted items are listed; the full list is in  |
#|   the log.                                                                       |
#+----------------------------------------------------------------------------------+
function Send-BackupEmail
{
    param(
        [Parameter(Mandatory = $true)][hashtable]$EmailSettings,
        [ValidateSet('Failure', 'DeleteAlert', 'Success', 'MissedRun')][string]$Kind = 'Failure',
        [AllowEmptyString()][string]$TranscriptPath = '',
        [AllowEmptyCollection()][object[]]$Results = @(),
        [AllowEmptyCollection()][string[]]$DeletedLines = @(),
        [AllowEmptyString()][string]$Detail = ''
    )

    $Smtp = $null
    $Message = $null
    $Attachment = $null
    $ArchivePath = ''
    if (-not [string]::IsNullOrWhiteSpace($TranscriptPath))
    {
        $ArchivePath = Join-Path $env:TEMP ((Split-Path -Leaf $TranscriptPath) + '.zip')
    }

    try
    {
        if ([string]::IsNullOrWhiteSpace([string]$EmailSettings.SmtpServer) -or
            [string]::IsNullOrWhiteSpace([string]$EmailSettings.From) -or
            [string]::IsNullOrWhiteSpace([string]$EmailSettings.To))
        {
            throw 'Email settings are incomplete. Configure SmtpServer, From, and To in Backup.Settings.psd1.'
        }

        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $Smtp = [System.Net.Mail.SmtpClient]::new([string]$EmailSettings.SmtpServer, [int]$EmailSettings.Port)
        $Smtp.EnableSsl = [bool]$EmailSettings.UseSsl
        $Smtp.DeliveryMethod = [System.Net.Mail.SmtpDeliveryMethod]::Network
        $Smtp.UseDefaultCredentials = $false
        $Smtp.Timeout = 30000

        $EmailCredentialName = [string]$EmailSettings.CredentialFile
        if (-not [string]::IsNullOrWhiteSpace($EmailCredentialName))
        {
            $EmailCredentialPath = Join-Path $script:ConfigRoot $EmailCredentialName
            if (-not (Test-Path -LiteralPath $EmailCredentialPath -PathType Leaf))
            {
                throw "SMTP credential file is configured but missing: $EmailCredentialPath"
            }
            $EmailCredential = Import-Clixml -LiteralPath $EmailCredentialPath
            $Smtp.Credentials = $EmailCredential.GetNetworkCredential()
        }

        $Message = New-Object System.Net.Mail.MailMessage
        $Message.From = [System.Net.Mail.MailAddress]::new([string]$EmailSettings.From)
        foreach ($Recipient in ([string]$EmailSettings.To -split '[;,]' | ForEach-Object { $_.Trim() } | Where-Object { $_ }))
        {
            [void]$Message.To.Add($Recipient)
        }

        $DeletedCount = Get-RunDeletionCount -Results $Results
        switch ($Kind)
        {
            'Failure'
            {
                $SubjectPrefix = [string]$EmailSettings.SubjectPrefix
                if ([string]::IsNullOrWhiteSpace($SubjectPrefix))
                {
                    $SubjectPrefix = 'PSSync backup FAILED'
                }
                $Opening = 'The scheduled PSSync backup reported a failure.'
            }
            'DeleteAlert'
            {
                $SubjectPrefix = 'PSSync backup deleted {0} items' -f $DeletedCount
                $Opening = 'The scheduled PSSync backup completed, but deleted {0} files and folders from the NAS. If any of them were deleted by mistake, restore them from another copy before it is overwritten.' -f $DeletedCount
            }
            'Success'
            {
                $SubjectPrefix = [string]$EmailSettings.SuccessSubjectPrefix
                if ([string]::IsNullOrWhiteSpace($SubjectPrefix))
                {
                    $SubjectPrefix = 'PSSync backup succeeded'
                }
                $Opening = 'The scheduled PSSync backup completed successfully.'
            }
            'MissedRun'
            {
                $SubjectPrefix = 'PSSync backup has not run'
                $Opening = 'The scheduled PSSync backup has not completed successfully within the expected time.'
            }
        }
        $Message.Subject = '{0} - {1}' -f $SubjectPrefix, (Get-Date -Format 'yyyy-MM-dd HH:mm')

        $Body = New-Object 'System.Collections.Generic.List[string]'
        $Body.Add($Opening)
        if (-not [string]::IsNullOrWhiteSpace($Detail))
        {
            $Body.Add('')
            $Body.Add($Detail)
        }
        if ($Results.Count -gt 0)
        {
            $Body.Add('')
        }
        foreach ($Result in $Results)
        {
            $Body.Add(('Job: {0}; Status: {1}; Copied: {2}; Updated: {3}; Deleted files: {4}; Deleted directories: {5}; Deleted excluded: {6}; Errors: {7}; Deferred: {8}; Source: {9}; Destination: {10}' -f `
                $Result.Name, $Result.Status, $Result.Copied, $Result.Updated, $Result.DeletedFiles, `
                $Result.DeletedDirectories, $Result.DeletedExcluded, $Result.Errors, $Result.DeferredFiles, $Result.Source, $Result.Destination))
        }
        if ($Kind -eq 'DeleteAlert' -and $DeletedLines.Count -gt 0)
        {
            $Body.Add('')
            $Body.Add('Deleted:')
            $ListedCount = [Math]::Min($DeletedLines.Count, $script:MAX_EMAIL_DELETED_LINES)
            for ($lp = 0; $lp -lt $ListedCount; $lp = $lp + 1)
            {
                $Body.Add($DeletedLines[$lp])
            }
            if ($DeletedLines.Count -gt $ListedCount)
            {
                $Body.Add(('... and {0} more; see the log.' -f ($DeletedLines.Count - $ListedCount)))
            }
        }
        if (-not [string]::IsNullOrWhiteSpace($TranscriptPath))
        {
            $Body.Add('')
            if ($Kind -eq 'Failure')
            {
                $Body.Add("Full log attached: $TranscriptPath")
            }
            else
            {
                $Body.Add("Log: $TranscriptPath")
            }
        }
        $Message.Body = $Body -join [Environment]::NewLine

        if ($Kind -eq 'Failure' -and -not [string]::IsNullOrWhiteSpace($TranscriptPath))
        {
            $AttachmentPath = $TranscriptPath
            try
            {
                Compress-Archive -LiteralPath $TranscriptPath -DestinationPath $ArchivePath -CompressionLevel Optimal -Force -ErrorAction Stop
                $AttachmentPath = $ArchivePath
            }
            catch
            {
                $AttachmentPath = $TranscriptPath
            }

            $Attachment = [System.Net.Mail.Attachment]::new($AttachmentPath)
            [void]$Message.Attachments.Add($Attachment)
        }

        $Smtp.Send($Message)
    }
    finally
    {
        if ($null -ne $Message)
        {
            $Message.Dispose()
        }
        if ($null -ne $Smtp)
        {
            $Smtp.Dispose()
        }
        if (-not [string]::IsNullOrWhiteSpace($ArchivePath) -and (Test-Path -LiteralPath $ArchivePath))
        {
            Remove-Item -LiteralPath $ArchivePath -Force -ErrorAction SilentlyContinue
        }
    }
}

#+----------------------------------------------------------------------------------+
#| Get-LastSuccessFile - Returns The Last-Success Marker Path                       |
#+----------------------------------------------------------------------------------+
#| Purpose:                                                                         |
#| Works out where the "last successful backup" marker file lives.                  |
#|                                                                                  |
#| Inputs:                                                                          |
#| None.                                                                            |
#| - Uses $script:Settings (the synced log folder) and $script:LocalLogDirectory.   |
#|                                                                                  |
#| Outputs:                                                                         |
#| Returns the full path of PSSyncBackup-LastSuccess.txt in the synced log folder,  |
#| or in the local Logs folder when no synced folder is configured.                 |
#|                                                                                  |
#| State Changes:                                                                   |
#| - None.                                                                          |
#|                                                                                  |
#| Design Notes:                                                                    |
#| Keeping the marker beside the logs means it syncs with them and is never removed |
#| by log retention (it does not end in .log).                                      |
#+----------------------------------------------------------------------------------+
function Get-LastSuccessFile
{
    $Directory = Get-ArchiveLogDirectory
    if ([string]::IsNullOrWhiteSpace($Directory))
    {
        $Directory = $script:LocalLogDirectory
    }
    return (Join-Path $Directory $script:LAST_SUCCESS_FILE_NAME)
}

#+----------------------------------------------------------------------------------+
#| Write-LastSuccessMarker - Records A Successful Backup                            |
#+----------------------------------------------------------------------------------+
#| Purpose:                                                                         |
#| Writes the time of this successful live run to the last-success marker file.     |
#|                                                                                  |
#| Inputs:                                                                          |
#| Path As String                                                                   |
#| - The marker file (from Get-LastSuccessFile).                                    |
#|                                                                                  |
#| Outputs:                                                                         |
#| None.                                                                            |
#|                                                                                  |
#| State Changes:                                                                   |
#| - Creates or replaces the marker file with one line: the time in ISO 8601        |
#|   format.                                                                        |
#|                                                                                  |
#| Error Handling:                                                                  |
#| Throws if the file cannot be written; the caller logs a warning.                 |
#+----------------------------------------------------------------------------------+
function Write-LastSuccessMarker
{
    param(
        [Parameter(Mandatory = $true)][string]$Path
    )

    New-Item -ItemType Directory -Path (Split-Path -Parent $Path) -Force -ErrorAction Stop | Out-Null
    Set-Content -LiteralPath $Path -Value (Get-Date).ToString('o') -Encoding ASCII -ErrorAction Stop
}

#+----------------------------------------------------------------------------------+
#| Get-LastSuccessTime - Reads The Last-Success Marker                              |
#+----------------------------------------------------------------------------------+
#| Purpose:                                                                         |
#| Returns when the backup last completed successfully.                             |
#|                                                                                  |
#| Inputs:                                                                          |
#| Path As String                                                                   |
#| - The marker file (from Get-LastSuccessFile).                                    |
#|                                                                                  |
#| Outputs:                                                                         |
#| Returns the time as a DateTime, or $null when the marker is missing or           |
#| unreadable.                                                                      |
#|                                                                                  |
#| State Changes:                                                                   |
#| - None.                                                                          |
#+----------------------------------------------------------------------------------+
function Get-LastSuccessTime
{
    param(
        [Parameter(Mandatory = $true)][string]$Path
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf))
    {
        return $null
    }

    $Text = [string](Get-Content -LiteralPath $Path -TotalCount 1 -ErrorAction SilentlyContinue)
    $Parsed = [datetime]::MinValue
    if ([datetime]::TryParse($Text.Trim(), [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind, [ref]$Parsed))
    {
        return $Parsed
    }
    return $null
}

#+----------------------------------------------------------------------------------+
#| Invoke-LastRunCheck - Emails If The Backup Has Not Run                           |
#+----------------------------------------------------------------------------------+
#| Purpose:                                                                         |
#| Run with -CheckLastRun by the separate check task. Emails a warning when the     |
#| last successful backup is older than MissedRunAlertDays.                         |
#|                                                                                  |
#| Responsibilities:                                                                |
#| - Reads the settings and the last-success marker.                                |
#| - Sends a MissedRun email when the marker is missing or too old.                 |
#| - Writes one status line to the console; writes no log file.                     |
#|                                                                                  |
#| Inputs:                                                                          |
#| None.                                                                            |
#| - Uses $script:Settings (MissedRunAlertDays and Email).                          |
#|                                                                                  |
#| Outputs:                                                                         |
#| Returns 0 when the backup is current or the check is turned off, 1 when a        |
#| warning was sent or could not be sent.                                           |
#|                                                                                  |
#| State Changes:                                                                   |
#| - None, apart from the email.                                                    |
#|                                                                                  |
#| Limitations:                                                                     |
#| - Like the backup task, the check task only runs while you are signed in, so a   |
#|   week away from the PC is reported at the next sign-in.                         |
#+----------------------------------------------------------------------------------+
function Invoke-LastRunCheck
{
    if (-not $script:Settings.ContainsKey('MissedRunAlertDays') -or [int]$script:Settings.MissedRunAlertDays -lt 1)
    {
        Write-Host 'MissedRunAlertDays is not set; the last-run check is turned off.'
        return 0
    }

    $AlertDays = [int]$script:Settings.MissedRunAlertDays
    $MarkerPath = Get-LastSuccessFile
    $LastSuccess = Get-LastSuccessTime -Path $MarkerPath
    if ($null -ne $LastSuccess -and $LastSuccess -gt (Get-Date).AddDays(-$AlertDays))
    {
        Write-Host ('Last successful backup: {0:yyyy-MM-dd HH:mm}. Within {1} days; no email sent.' -f $LastSuccess, $AlertDays)
        return 0
    }

    if ($null -eq $LastSuccess)
    {
        $Detail = 'No record of a successful backup was found ({0}).' -f $MarkerPath
    }
    else
    {
        $Detail = 'The last successful backup finished {0:yyyy-MM-dd HH:mm}, more than {1} days ago.' -f $LastSuccess, $AlertDays
    }
    Write-Host $Detail

    try
    {
        Send-BackupEmail -EmailSettings $script:Settings.Email -Kind 'MissedRun' -Detail $Detail
        Write-Host 'Warning email sent.'
    }
    catch
    {
        Write-Host ('EMAIL FAILURE: {0}' -f $_.Exception.Message)
    }
    return 1
}

#+----------------------------------------------------------------------------------+
#| Close-OutlookClassic - Closes Classic Outlook Before The Backup                  |
#+----------------------------------------------------------------------------------+
#| Purpose:                                                                         |
#| Closes classic Outlook (OUTLOOK.EXE) so its PST files are not changing while     |
#| they are copied.                                                                 |
#|                                                                                  |
#| Responsibilities:                                                                |
#| - Asks each Outlook process to close normally.                                   |
#| - Ends any still running after OUTLOOK_CLOSE_SECONDS, with a warning.            |
#| - Waits briefly for the PST files to be released.                                |
#|                                                                                  |
#| Inputs:                                                                          |
#| PreviewMode As Switch                                                            |
#| - Only log what would happen.                                                    |
#|                                                                                  |
#| Outputs:                                                                         |
#| None. Every step is logged.                                                      |
#|                                                                                  |
#| State Changes:                                                                   |
#| - Closes or ends Outlook. It is not restarted.                                   |
#|                                                                                  |
#| Limitations:                                                                     |
#| - The new Outlook app (olk.exe) is not touched; it does not use PST files.       |
#| - A forced close may make Outlook check its data file the next time it starts.   |
#+----------------------------------------------------------------------------------+
function Close-OutlookClassic
{
    param(
        [Parameter(Mandatory = $true)][switch]$PreviewMode
    )

    $OutlookProcesses = @(Get-Process -Name 'OUTLOOK' -ErrorAction SilentlyContinue)
    if ($OutlookProcesses.Count -eq 0)
    {
        Write-BackupLog 'Classic Outlook is not running.'
        return
    }

    if ($PreviewMode)
    {
        Write-BackupLog ('Classic Outlook is running ({0} process(es)); a live run would close it before the backup.' -f $OutlookProcesses.Count)
        return
    }

    Write-BackupLog ('Classic Outlook is running ({0} process(es)); asking it to close so PST files are not in use.' -f $OutlookProcesses.Count)
    foreach ($OutlookProcess in $OutlookProcesses)
    {
        try
        {
            if (-not $OutlookProcess.CloseMainWindow())
            {
                Write-BackupLog ('Outlook process {0} has no window in this session; it cannot be asked to close normally.' -f $OutlookProcess.Id)
            }
        }
        catch
        {
            Write-BackupLog ('Outlook process {0} could not be asked to close: {1}' -f $OutlookProcess.Id, $_.Exception.Message)
        }
    }

    foreach ($OutlookProcess in $OutlookProcesses)
    {
        try
        {
            if ($OutlookProcess.WaitForExit($script:OUTLOOK_CLOSE_SECONDS * 1000))
            {
                Write-BackupLog ('Outlook process {0} closed normally.' -f $OutlookProcess.Id)
                continue
            }

            Write-BackupLog ('WARNING: Outlook process {0} did not close within {1} seconds; ending it forcefully.' -f $OutlookProcess.Id, $script:OUTLOOK_CLOSE_SECONDS) -Flush
            Stop-Process -Id $OutlookProcess.Id -Force -ErrorAction Stop
            [void]$OutlookProcess.WaitForExit(30000)
            Write-BackupLog ('Outlook process {0} was ended forcefully.' -f $OutlookProcess.Id)
        }
        catch
        {
            Write-BackupLog ('WARNING: Could not close Outlook process {0}: {1}' -f $OutlookProcess.Id, $_.Exception.Message) -Flush
        }
    }

    #+----------------------------------------------------------------------------------+
    #| Give Outlook's PST handles a moment to be released after exit.                   |
    #+----------------------------------------------------------------------------------+
    Start-Sleep -Seconds 5
}

#+----------------------------------------------------------------------------------+
#| -CheckLastRun: run by the separate check task. Loads the settings, checks when   |
#| the backup last succeeded, emails a warning if that is too long ago, and exits   |
#| without running a backup.                                                        |
#+----------------------------------------------------------------------------------+
if ($CheckLastRun)
{
    if (-not (Test-Path -LiteralPath $SettingsPath -PathType Leaf))
    {
        Write-Host "Settings file is missing: $SettingsPath"
        exit 1
    }
    $Settings = Import-PowerShellDataFile -Path $SettingsPath
    exit (Invoke-LastRunCheck)
}

#+----------------------------------------------------------------------------------+
#| Main Body - Runs The Backup                                                      |
#+----------------------------------------------------------------------------------+
#| Purpose:                                                                         |
#| Loads the settings, opens the log, checks the email setup, maps the NAS, closes  |
#| Outlook, and runs each job. The finally block always cleans up, deletes old      |
#| logs, sends the report email and records the log location.                       |
#|                                                                                  |
#| Outputs:                                                                         |
#| Exit code 0 on success, 1 on any failure.                                        |
#+----------------------------------------------------------------------------------+
try
{
    if (-not (Test-Path -LiteralPath $SettingsPath -PathType Leaf))
    {
        throw "Settings file is missing: $SettingsPath. Copy Backup\PSSyncBackup.Settings.example.psd1 there as Backup.Settings.psd1 and edit it (see Setup in Backup\README.md)."
    }

    $Settings = Import-PowerShellDataFile -Path $SettingsPath
    Initialize-BackupLog
    $NextcloudArchiveRoot = [string]$Settings.NextcloudArchiveRoot

    Write-BackupLog 'PSSync Windows backup started.'
    $RunMode = 'Live'
    if ($Preview)
    {
        $RunMode = 'Preview (WhatIf)'
    }
    Write-BackupLog ('Run mode: {0}' -f $RunMode)
    Write-BackupLog ('Windows task account: {0}\{1}' -f $env:USERDOMAIN, $env:USERNAME)
    Write-BackupLog ('NAS share root: {0}' -f $Settings.NasShareRoot)
    Write-BackupLog ('PSSync module: {0}' -f (Resolve-Path -LiteralPath $PSSyncModulePath).Path)

    $ExclusionFileName = ''
    if ($Settings.ContainsKey('ExclusionFile'))
    {
        $ExclusionFileName = [string]$Settings.ExclusionFile
    }
    if ([string]::IsNullOrWhiteSpace($ExclusionFileName))
    {
        $script:ExclusionFilePath = $DefaultExclusionFilePath
    }
    elseif ([System.IO.Path]::IsPathRooted($ExclusionFileName))
    {
        $script:ExclusionFilePath = $ExclusionFileName
    }
    else
    {
        $script:ExclusionFilePath = Join-Path $PSScriptRoot $ExclusionFileName
    }
    if (-not (Test-Path -LiteralPath $script:ExclusionFilePath -PathType Leaf))
    {
        throw "PSSync exclusion file is missing: $script:ExclusionFilePath"
    }
    Write-BackupLog ('Exclusion file: {0}' -f $script:ExclusionFilePath)

    $script:DeleteExcludedEnabled = $Settings.ContainsKey('DeleteExcluded') -and [bool]$Settings.DeleteExcluded
    Write-BackupLog ('Delete excluded items from the NAS: {0}' -f $script:DeleteExcludedEnabled)

    #+----------------------------------------------------------------------------------+
    #| MaxDeletes: no job may delete more than this many items in one run (PSSync       |
    #| -MaxDelete). Run once by hand with -IgnoreDeleteLimit to allow a large, intended |
    #| deletion.                                                                        |
    #+----------------------------------------------------------------------------------+
    if ($Settings.ContainsKey('MaxDeletes') -and [int]$Settings.MaxDeletes -gt 0)
    {
        $script:MaxDeleteLimit = [int]$Settings.MaxDeletes
    }
    if ($IgnoreDeleteLimit)
    {
        $script:MaxDeleteLimit = 0
        Write-BackupLog 'Delete limit: ignored for this run (-IgnoreDeleteLimit).'
    }
    elseif ($script:MaxDeleteLimit -gt 0)
    {
        Write-BackupLog ('Delete limit: {0} items per job (MaxDeletes).' -f $script:MaxDeleteLimit)
    }
    else
    {
        Write-BackupLog 'Delete limit: none.'
    }
    if ($Settings.ContainsKey('DeleteAlertCount') -and [int]$Settings.DeleteAlertCount -gt 0)
    {
        Write-BackupLog ('Deletion alert email: when a run deletes {0} or more items (DeleteAlertCount).' -f [int]$Settings.DeleteAlertCount)
    }

    $EmailProblems = @(Get-EmailSetupProblems -EmailSettings $Settings['Email'] -ConfigRoot $ConfigRoot)
    if ($EmailProblems.Count -eq 0)
    {
        $SendOnText = 'failures only (Failure)'
        if ([string]$Settings.Email['SendOn'] -eq 'Always')
        {
            $SendOnText = 'every run (Always)'
        }
        Write-BackupLog ('Email: set up, to {0}; sends on: {1}' -f $Settings.Email.To, $SendOnText)
    }
    else
    {
        Write-BackupLog ('WARNING: Failure email is NOT set up, so a failed backup will not be reported: {0}. See "Email setup" in Backup\README.md.' -f ($EmailProblems -join '; ')) -Flush
    }

    Import-Module -Name $PSSyncModulePath -Force -ErrorAction Stop

    $NasCredentialName = [string]$Settings.NasCredentialFile
    if ([string]::IsNullOrWhiteSpace($NasCredentialName))
    {
        $NasCredentialPath = $DefaultNasCredentialPath
    }
    elseif ([System.IO.Path]::IsPathRooted($NasCredentialName))
    {
        $NasCredentialPath = $NasCredentialName
    }
    else
    {
        $NasCredentialPath = Join-Path $ConfigRoot $NasCredentialName
    }

    if (-not (Test-Path -LiteralPath $NasCredentialPath -PathType Leaf))
    {
        throw "Encrypted NAS credential file is missing: $NasCredentialPath"
    }

    $NasCredential = Import-Clixml -LiteralPath $NasCredentialPath
    Write-BackupLog ('Using encrypted NAS credential for account: {0}' -f $NasCredential.UserName)

    if (Get-PSDrive -Name $NasDriveName -ErrorAction SilentlyContinue)
    {
        Remove-PSDrive -Name $NasDriveName -Force -ErrorAction Stop
    }

    New-PSDrive -Name $NasDriveName -PSProvider FileSystem -Root ([string]$Settings.NasShareRoot) -Credential $NasCredential -Scope Global -ErrorAction Stop | Out-Null
    $NasDriveCreated = $true
    Get-ChildItem -LiteralPath ('{0}:\' -f $NasDriveName) -Force -ErrorAction Stop | Out-Null

    if (-not $Settings.ContainsKey('CloseOutlook') -or [bool]$Settings.CloseOutlook)
    {
        Close-OutlookClassic -PreviewMode:$Preview
    }

    foreach ($Job in $Settings.Jobs)
    {
        Invoke-BackupJob -Job $Job -PreviewMode:$Preview
    }

    if ($TaskResults.Count -ne $Settings.Jobs.Count)
    {
        $HadFailure = $true
        Write-BackupLog 'RUN FAILURE: One or more configured backup jobs did not produce a result.'
    }
}
catch
{
    $HadFailure = $true
    if ($null -eq $LogPath)
    {
        try
        {
            $LogPath = New-BackupLogFile -Directory $LocalLogDirectory
            $LogIsLocalFallback = $true
        }
        catch
        {
            Write-Host ('WARNING: Could not create any log file: {0}' -f $_.Exception.Message)
        }
    }
    Write-BackupLog ('RUN FAILURE: {0}' -f $_.Exception.Message)
}
finally
{
    if ($NasDriveCreated)
    {
        Remove-PSDrive -Name $NasDriveName -Force -ErrorAction SilentlyContinue
    }

    $RetentionDays = $DEFAULT_LOG_RETENTION_DAYS
    if ($null -ne $Settings -and $Settings.ContainsKey('LogRetentionDays'))
    {
        $RetentionDays = [Math]::Max(1, [int]$Settings.LogRetentionDays)
    }
    $LogsToKeep = 0
    if ($null -ne $Settings -and $Settings.ContainsKey('LogsToKeep') -and [int]$Settings.LogsToKeep -gt 0)
    {
        $LogsToKeep = [int]$Settings.LogsToKeep
    }
    Remove-OldBackupLogs -Directory (Get-ArchiveLogDirectory) -RetentionDays $RetentionDays -LogsToKeep $LogsToKeep
    Remove-OldBackupLogs -Directory $LocalLogDirectory -RetentionDays $RetentionDays -LogsToKeep $LogsToKeep

    if (-not $HadFailure)
    {
        Write-BackupLog 'All configured PSSync jobs completed successfully.'
    }

    #+----------------------------------------------------------------------------------+
    #| Last-success marker: written after every successful live run, for -CheckLastRun. |
    #+----------------------------------------------------------------------------------+
    if (-not $Preview -and -not $HadFailure -and $null -ne $Settings)
    {
        try
        {
            Write-LastSuccessMarker -Path (Get-LastSuccessFile)
        }
        catch
        {
            Write-BackupLog ('WARNING: Could not write the last-success marker: {0}' -f $_.Exception.Message)
        }
    }

    #+----------------------------------------------------------------------------------+
    #| Which email to send (only one per run; preview runs never email):                |
    #| - Failure: any live run failure, with the log attached.                          |
    #| - DeleteAlert: otherwise, when the run deleted DeleteAlertCount or more items.   |
    #| - Success: otherwise, when Email.SendOn is 'Always'.                             |
    #+----------------------------------------------------------------------------------+
    $EmailKind = ''
    if ($null -ne $Settings -and $null -ne $Settings['Email'] -and -not $Preview -and $null -ne $LogPath)
    {
        $SendOn = [string]$Settings.Email['SendOn']
        $DeleteAlertCount = 0
        if ($Settings.ContainsKey('DeleteAlertCount'))
        {
            $DeleteAlertCount = [int]$Settings.DeleteAlertCount
        }
        $RunDeletionCount = Get-RunDeletionCount -Results $TaskResults.ToArray()

        if ($HadFailure)
        {
            $EmailKind = 'Failure'
        }
        elseif ($DeleteAlertCount -gt 0 -and $RunDeletionCount -ge $DeleteAlertCount)
        {
            $EmailKind = 'DeleteAlert'
        }
        elseif ($SendOn -eq 'Always')
        {
            $EmailKind = 'Success'
        }
    }

    if ($EmailKind -ne '')
    {
        Save-BackupLog
        try
        {
            Send-BackupEmail -EmailSettings $Settings.Email -Kind $EmailKind -TranscriptPath $LogPath -Results $TaskResults.ToArray() -DeletedLines $DeletedItemLines.ToArray()
            Write-BackupLog ('{0} email sent.' -f $EmailKind)
        }
        catch
        {
            Write-BackupLog ('EMAIL FAILURE: {0}; Detail={1}' -f $_.Exception.Message, $_.ScriptStackTrace)
        }
    }

    Write-BackupLog ('Log file: {0}' -f $LogPath) -Flush

    try
    {
        Copy-LocalLogToNextcloud
    }
    catch
    {
        Write-Host ('WARNING: Could not copy the local log to Nextcloud: {0}' -f $_.Exception.Message)
    }
}

if ($HadFailure)
{
    exit 1
}

exit 0
