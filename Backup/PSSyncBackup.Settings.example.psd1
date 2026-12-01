#+----------------------------------------------------------------------------------+
#| PSSyncBackup.Settings.example.psd1 - Example Backup Settings                     |
#+----------------------------------------------------------------------------------+
#| Purpose:                                                                         |
#| Example settings for Invoke-PSSyncBackup.ps1. Copy this file into your config    |
#| folder as Backup.Settings.psd1 and edit the copy; the copy holds your own NAS,   |
#| folder and email details and is never stored in the repository. Passwords are    |
#| never in this file: they are in the encrypted credential files in the same       |
#| folder (see Backup\README.md).                                                   |
#|                                                                                  |
#| Settings:                                                                        |
#| NasShareRoot                                                                     |
#| - NAS SMB share that holds the backup folders, as a UNC path. Required.          |
#|                                                                                  |
#| NasCredentialFile                                                                |
#| - Encrypted NAS credential file: a name in the config folder, or a full path.    |
#|   Default: nas-credential.xml.                                                   |
#|                                                                                  |
#| ExclusionFile                                                                    |
#| - Exclusion patterns file: relative to the Backup folder, or a full path.        |
#|   Default: PSSyncBackup.Exclusions.txt beside the script.                        |
#|                                                                                  |
#| DeleteExcluded                                                                   |
#| - $true: also delete NAS copies of anything the exclusion file matches. $false:  |
#|   leave them. Default: $false.                                                   |
#|                                                                                  |
#| MaxDeletes                                                                       |
#| - 0: no limit. 1 or more: if one job would delete more than this many files and  |
#|   folders, it deletes none, still copies, and the run fails (failure email).     |
#|   Override once with -IgnoreDeleteLimit. Default: 0.                             |
#|                                                                                  |
#| DeleteAlertCount                                                                 |
#| - 0: off. 1 or more: email the list of deleted items when a run deletes this     |
#|   many or more, even if it succeeded. Default: 0.                                |
#|                                                                                  |
#| MissedRunAlertDays                                                               |
#| - 0: off. 1 or more: a check task emails a warning when no backup has succeeded  |
#|   for this many days. Register the task again after changing it. Default: 0.     |
#|                                                                                  |
#| NextcloudArchiveRoot                                                             |
#| - Synced folder (Nextcloud, OneDrive and so on) for the deployed scripts, the    |
#|   Config folder and the live logs. Required for the scheduled task. '' (manual   |
#|   runs only): log locally.                                                       |
#|                                                                                  |
#| LogDirectory                                                                     |
#| - Log folder: a name under NextcloudArchiveRoot, or a full path. Default: Logs.  |
#|                                                                                  |
#| LogFlushSeconds                                                                  |
#| - 1 or more: seconds between log file writes during a run; job start/end, errors |
#|   and large file transfers are written at once. Default: 10.                     |
#|                                                                                  |
#| LogRetentionDays                                                                 |
#| - 1 or more: delete logs older than this many days. Default: 10.                 |
#|                                                                                  |
#| LogsToKeep                                                                       |
#| - 0: no count limit. 1 or more: keep only this many newest logs. Used together   |
#|   with LogRetentionDays; a log is deleted if either limit says so. Default: 0.   |
#|                                                                                  |
#| CloseOutlook                                                                     |
#| - $true: close classic Outlook (OUTLOOK.EXE) before the backup so its PST files  |
#|   can be copied; asked normally first, ended after 2 minutes. $false: leave it   |
#|   running. Default: $true.                                                       |
#|                                                                                  |
#| Jobs                                                                             |
#| - One entry per drive or folder: Name (shown in the log and email), Source       |
#|   (local drive or folder), Destination (folder name under NasShareRoot; it must  |
#|   already exist). At least one job.                                              |
#|                                                                                  |
#| Email Settings:                                                                  |
#| SendOn                                                                           |
#| - 'Failure': email only when a live run fails, with the log attached. 'Always':  |
#|   also email a summary after every successful live run. Default: 'Failure'.      |
#|   Deletion alerts and missed-run warnings are sent either way when turned on.    |
#|                                                                                  |
#| SmtpServer                                                                       |
#| - Outgoing mail server, for example smtp.gmail.com. Required.                    |
#|                                                                                  |
#| Port                                                                             |
#| - 1 to 65535; usually 587 (STARTTLS). Default: 587.                              |
#|                                                                                  |
#| UseSsl                                                                           |
#| - $true for port 587 or 465; $false only for a server without encryption.        |
#|   Default: $true.                                                                |
#|                                                                                  |
#| From                                                                             |
#| - Sender address; usually the account you log in to the mail server with.        |
#|   Required.                                                                      |
#|                                                                                  |
#| To                                                                               |
#| - One address, or several separated by ; or ,. Required.                         |
#|                                                                                  |
#| CredentialFile                                                                   |
#| - Encrypted SMTP login file in the config folder. '': the server needs no login. |
#|   Default: email-credential.xml.                                                 |
#|                                                                                  |
#| SubjectPrefix                                                                    |
#| - Start of the failure email subject. Default: PSSync backup FAILED.             |
#|                                                                                  |
#| SuccessSubjectPrefix                                                             |
#| - Start of the success email subject. Default: PSSync backup succeeded.          |
#|                                                                                  |
#| Credentials:                                                                     |
#| The two credential files hold the NAS login and the SMTP (email) login. They are |
#| encrypted by Windows (DPAPI) and can only be read by the Windows account that    |
#| created them, on the PC where they were created. Create them in Windows          |
#| PowerShell 5.1, signed in as the account that runs the scheduled task, and save  |
#| them in the config folder beside this file:                                      |
#|                                                                                  |
#| $ConfigRoot = 'C:\Users\YourName\Nextcloud\PSSyncBackup\Config'                  |
#|                                                                                  |
#| NAS login (needs read/write access to NasShareRoot):                             |
#| Get-Credential -Message 'NAS user name and password' | Export-Clixml (Join-Path  |
#|     $ConfigRoot 'nas-credential.xml')                                            |
#|                                                                                  |
#| Email login (skip if the mail server needs none and CredentialFile is ''). Many  |
#| providers need an app password here, not your normal password:                   |
#| Get-Credential -Message 'SMTP user name and password' | Export-Clixml (Join-Path |
#|     $ConfigRoot 'email-credential.xml')                                          |
#|                                                                                  |
#| Create them again after changing either password, rebuilding the PC, or          |
#| switching Windows accounts. Use the names set in NasCredentialFile and           |
#| Email.CredentialFile if you changed them.                                        |
#|                                                                                  |
#| Restrictions:                                                                    |
#| - example.com values are placeholders; the backup warns, and the task            |
#|   registration refuses, until they are replaced.                                 |
#| - Never put a password in this file.                                             |
#+----------------------------------------------------------------------------------+
@{
    NasShareRoot = '\\NAS-NAME\BackupShare'
    NasCredentialFile = 'nas-credential.xml'
    ExclusionFile = '.\PSSyncBackup.Exclusions.txt'
    DeleteExcluded = $true
    MaxDeletes = 0
    DeleteAlertCount = 0
    MissedRunAlertDays = 0

    NextcloudArchiveRoot = 'C:\Users\YourName\Nextcloud\PSSyncBackup'
    LogDirectory = 'Logs'
    LogFlushSeconds = 10
    LogRetentionDays = 10
    LogsToKeep = 0
    CloseOutlook = $true

    Jobs = @(
        @{
            Name = 'Drive D'
            Source = 'D:\'
            Destination = 'Windows_D'
        }
        @{
            Name = 'Drive E'
            Source = 'E:\'
            Destination = 'Windows_E'
        }
    )

    Email = @{
        SendOn = 'Failure'
        SmtpServer = 'smtp.example.com'
        Port = 587
        UseSsl = $true
        From = 'backup-sender@example.com'
        To = 'you@example.com'
        CredentialFile = 'email-credential.xml'
        SubjectPrefix = 'PSSync backup FAILED'
        SuccessSubjectPrefix = 'PSSync backup succeeded'
    }
}
