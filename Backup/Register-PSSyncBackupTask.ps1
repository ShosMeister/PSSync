#+----------------------------------------------------------------------------------+
#| Register-PSSyncBackupTask.ps1 - Deploys And Schedules The Nightly Backup         |
#+----------------------------------------------------------------------------------+
#| Purpose:                                                                         |
#| Copies the reviewed backup scripts and PSSync module from the development folder |
#| to the synced deployment folder, and registers the Task Scheduler task that runs |
#| that deployed copy nightly.                                                      |
#|                                                                                  |
#| What It Does:                                                                    |
#| - Checks the settings file, the NAS credential and the email setup, and refuses  |
#|   to continue if any is missing or incomplete.                                   |
#| - Requires the config folder to be <NextcloudArchiveRoot>\Config.                |
#| - Copies the Backup scripts to <NextcloudArchiveRoot>\Scripts\Backup and         |
#|   PSSync.psm1/.psd1 to <NextcloudArchiveRoot>\Scripts.                           |
#| - Creates or replaces the task: daily at StartTime, as the current account, only |
#|   while signed in, with highest privileges.                                      |
#| - Points the task at the deployed Invoke-PSSyncBackup.ps1 with -ConfigDirectory. |
#|                                                                                  |
#| What It Does Not Do:                                                             |
#| - Does not run the backup.                                                       |
#| - Does not store any Windows password with the task.                             |
#| - Does not change the development copy.                                          |
#|                                                                                  |
#| Inputs:                                                                          |
#| -StartTime        Daily start time, HH:mm (default 02:00).                       |
#| -TaskName         Task name (default PSSync NAS Backup).                         |
#| -ConfigDirectory  The config folder; must be <NextcloudArchiveRoot>\Config.      |
#|                                                                                  |
#| Outputs:                                                                         |
#| Writes the registered task, the deployed runner path, and how to start a test    |
#| run.                                                                             |
#|                                                                                  |
#| Requirements:                                                                    |
#| - An elevated Windows PowerShell 5.1 window.                                     |
#| - Run from the development repository (it copies from the folders beside it).    |
#| - Settings and credential files created first (see Backup\README.md).            |
#|                                                                                  |
#| Restrictions:                                                                    |
#| - Run it again after every change you want the nightly job to use; until then    |
#|   the task keeps running the previous deployed copy.                             |
#| - The task runs only while the account is signed in; a missed run starts at the  |
#|   next sign-in.                                                                  |
#+----------------------------------------------------------------------------------+
[CmdletBinding()]
param(
    [ValidatePattern('^([01]\d|2[0-3]):[0-5]\d$')]
    [string]$StartTime = '02:00',

    [string]$TaskName = 'PSSync NAS Backup',

    #+----------------------------------------------------------------------------------+
    #| Folder holding Backup.Settings.psd1 and the encrypted credential files. The task |
    #| is registered to pass this folder to the backup.                                 |
    #+----------------------------------------------------------------------------------+
    [string]$ConfigDirectory = (Join-Path $PSScriptRoot 'Config')
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$ConfigRoot = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ConfigDirectory)
$SettingsPath = Join-Path $ConfigRoot 'Backup.Settings.psd1'
$NasCredentialPath = Join-Path $ConfigRoot 'nas-credential.xml'
$DevelopmentRunnerPath = Join-Path $PSScriptRoot 'Invoke-PSSyncBackup.ps1'
$CurrentTaskUser = '{0}\{1}' -f $env:USERDOMAIN, $env:USERNAME

if (-not (Test-Path -LiteralPath $SettingsPath -PathType Leaf)) {
    throw "Configure the settings file first: $SettingsPath (see Setup in Backup\README.md)"
}
$LocalSettings = Import-PowerShellDataFile -Path $SettingsPath
$NextcloudArchiveRoot = [string]$LocalSettings.NextcloudArchiveRoot
if ([string]::IsNullOrWhiteSpace($NextcloudArchiveRoot)) {
    throw 'NextcloudArchiveRoot is required; the scheduled task must run from the deployed Nextcloud script copy.'
}

$ExpectedConfigRoot = [System.IO.Path]::GetFullPath((Join-Path $NextcloudArchiveRoot 'Config')).TrimEnd([char]92)
$ActualConfigRoot = [System.IO.Path]::GetFullPath($ConfigRoot).TrimEnd([char]92)
if (-not [string]::Equals($ActualConfigRoot, $ExpectedConfigRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
    throw "ConfigDirectory must be the Nextcloud Config folder: $ExpectedConfigRoot"
}

$NasCredentialName = [string]$LocalSettings.NasCredentialFile
if ([string]::IsNullOrWhiteSpace($NasCredentialName)) {
    $NasCredentialPath = Join-Path $ConfigRoot 'nas-credential.xml'
}
elseif ([System.IO.Path]::IsPathRooted($NasCredentialName)) {
    $NasCredentialPath = $NasCredentialName
}
else {
    $NasCredentialPath = Join-Path $ConfigRoot $NasCredentialName
}
if (-not (Test-Path -LiteralPath $NasCredentialPath -PathType Leaf)) {
    throw "The encrypted NAS credential file is missing: $NasCredentialPath"
}
#+----------------------------------------------------------------------------------+
#| The failure email must be set up before the task is registered, so a scheduled   |
#| backup can never fail silently. The checks are the same ones the backup itself   |
#| logs at the start of every run.                                                  |
#+----------------------------------------------------------------------------------+
$BackupScriptAst = [System.Management.Automation.Language.Parser]::ParseFile($DevelopmentRunnerPath, [ref]$null, [ref]$null)
$EmailCheckFunction = $BackupScriptAst.Find({ param($Node) $Node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $Node.Name -eq 'Get-EmailSetupProblems' }, $true)
. ([scriptblock]::Create($EmailCheckFunction.Extent.Text))
$EmailProblems = @(Get-EmailSetupProblems -EmailSettings $LocalSettings['Email'] -ConfigRoot $ConfigRoot)
if ($EmailProblems.Count -gt 0)
{
    throw ('Set up the failure email before registering the task: {0}. See "Email setup" in Backup\README.md.' -f ($EmailProblems -join '; '))
}

$RepositoryRoot = Split-Path -Parent $PSScriptRoot
$ArchiveScriptRoot = Join-Path $NextcloudArchiveRoot 'Scripts'
$ArchiveBackupDirectory = Join-Path $ArchiveScriptRoot 'Backup'
New-Item -ItemType Directory -Path $ArchiveBackupDirectory -Force -ErrorAction Stop | Out-Null
Get-ChildItem -LiteralPath $PSScriptRoot -File -ErrorAction Stop | Copy-Item -Destination $ArchiveBackupDirectory -Force -ErrorAction Stop
Copy-Item -LiteralPath (Join-Path $RepositoryRoot 'PSSync.psm1') -Destination $ArchiveScriptRoot -Force -ErrorAction Stop
Copy-Item -LiteralPath (Join-Path $RepositoryRoot 'PSSync.psd1') -Destination $ArchiveScriptRoot -Force -ErrorAction Stop
$TaskRunnerPath = Join-Path $ArchiveBackupDirectory 'Invoke-PSSyncBackup.ps1'
if (-not (Test-Path -LiteralPath $TaskRunnerPath -PathType Leaf)) {
    throw "The deployed Nextcloud runner is missing: $TaskRunnerPath"
}

#+----------------------------------------------------------------------------------+
#| The task runs only while this account is signed in (interactive logon), in the   |
#| signed-in desktop session. That lets the backup ask classic Outlook to close     |
#| normally, and lets the Nextcloud client upload the live log while the job runs.  |
#| No Windows password is stored with the task. If the account is not signed in at  |
#| the scheduled time, the run is skipped and starts at the next sign-in            |
#| (StartWhenAvailable).                                                            |
#+----------------------------------------------------------------------------------+
$RegisteredUser = $CurrentTaskUser
$Principal = New-ScheduledTaskPrincipal -UserId $CurrentTaskUser -LogonType Interactive -RunLevel Highest
$PowerShellExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$Action = New-ScheduledTaskAction -Execute $PowerShellExe -Argument ('-NoProfile -NonInteractive -ExecutionPolicy RemoteSigned -File "{0}" -ConfigDirectory "{1}"' -f $TaskRunnerPath, $ConfigRoot.TrimEnd([char]92)) -WorkingDirectory $ArchiveScriptRoot
$Trigger = New-ScheduledTaskTrigger -Daily -At ([datetime]::ParseExact($StartTime, 'HH:mm', [Globalization.CultureInfo]::InvariantCulture))
$TaskSettings = New-ScheduledTaskSettingsSet -StartWhenAvailable -WakeToRun -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Hours 36)
$TaskDescription = 'Nightly mirrored PSSync backup from the static Nextcloud script copy, with live Nextcloud logs and failure email.'

Register-ScheduledTask -TaskName $TaskName -Action $Action -Trigger $Trigger -Settings $TaskSettings -Principal $Principal -Description $TaskDescription -Force -ErrorAction Stop | Out-Null

Write-Host ("Registered task '{0}' for {1} at {2} daily." -f $TaskName, $RegisteredUser, $StartTime)
Write-Host ("Task runner deployed to: {0}" -f $TaskRunnerPath)
Write-Host ("Run once interactively first: Start-ScheduledTask -TaskName '{0}'" -f $TaskName)
