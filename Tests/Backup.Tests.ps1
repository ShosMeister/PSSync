#+----------------------------------------------------------------------------------+
#| Backup.Tests.ps1 - Pester Tests For The Nightly Backup Script                    |
#+----------------------------------------------------------------------------------+
#| Purpose:                                                                         |
#| Automated tests for the helper functions in Backup\Invoke-PSSyncBackup.ps1. The  |
#| functions are loaded from the script without running the backup itself, and each |
#| test works in its own temporary folder.                                          |
#|                                                                                  |
#| What It Covers:                                                                  |
#| - Log retention by age and by count.                                             |
#| - The email setup check.                                                         |
#| - Conversion of PSSync output to log lines.                                      |
#| - The synced log folder setting.                                                 |
#| - Deletion totals for the deletion alert.                                        |
#| - The last-success marker and the -CheckLastRun check.                           |
#| - Writing the live log.                                                          |
#|                                                                                  |
#| What It Does Not Cover:                                                          |
#| - Sending email, mapping the NAS, closing Outlook, or a full backup run; those   |
#|   need the real mail server, NAS and desktop.                                    |
#|                                                                                  |
#| Requirements:                                                                    |
#| - Windows PowerShell 5.1 with Pester 3.4.0.                                      |
#| - Run: Invoke-Pester .\Tests\Backup.Tests.ps1                                    |
#+----------------------------------------------------------------------------------+

#+----------------------------------------------------------------------------------+
#| Loads The Backup Script Functions                                                |
#+----------------------------------------------------------------------------------+
#| Purpose:                                                                         |
#| Reads Invoke-PSSyncBackup.ps1 without running it, defines every function in it,  |
#| and runs its top-level constant and variable assignments so the functions see    |
#| the same script variables as in a real run.                                      |
#|                                                                                  |
#| Design Notes:                                                                    |
#| Assignments that depend on the real run (such as the config folder) may fail     |
#| here; they are skipped, and each test sets what it needs.                        |
#+----------------------------------------------------------------------------------+
$BackupScriptPath = Join-Path -Path $PSScriptRoot -ChildPath "..\Backup\Invoke-PSSyncBackup.ps1"
$BackupScriptAst = [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path $BackupScriptPath).Path, [ref]$null, [ref]$null)
foreach ($Statement in $BackupScriptAst.EndBlock.Statements)
{
    if ($Statement -is [System.Management.Automation.Language.FunctionDefinitionAst] -or
        $Statement -is [System.Management.Automation.Language.AssignmentStatementAst])
    {
        try
        {
            . ([scriptblock]::Create($Statement.Extent.Text))
        }
        catch
        {
        }
    }
}

#+----------------------------------------------------------------------------------+
#| New-BackupTestRoot - Creates A Temporary Test Folder                             |
#+----------------------------------------------------------------------------------+
#| Purpose:                                                                         |
#| Creates an empty, uniquely named folder in the temp directory for one test.      |
#|                                                                                  |
#| Inputs:                                                                          |
#| None.                                                                            |
#|                                                                                  |
#| Outputs:                                                                         |
#| Returns the full path of the new folder.                                         |
#|                                                                                  |
#| State Changes:                                                                   |
#| - Creates one folder under the user's temp directory.                            |
#+----------------------------------------------------------------------------------+
function New-BackupTestRoot
{
    $TestRoot = Join-Path -Path ([System.IO.Path]::GetTempPath()) `
        -ChildPath ("PSSyncBackupTest_" + [System.Guid]::NewGuid().ToString())

    New-Item -ItemType Directory -Path $TestRoot -Force | Out-Null

    return $TestRoot
}

#+----------------------------------------------------------------------------------+
#| Remove-BackupTestRoot - Deletes A Temporary Test Folder                          |
#+----------------------------------------------------------------------------------+
#| Purpose:                                                                         |
#| Deletes a folder created by New-BackupTestRoot, with everything in it.           |
#|                                                                                  |
#| Inputs:                                                                          |
#| TestRoot As String                                                               |
#| - The folder to delete.                                                          |
#|                                                                                  |
#| Outputs:                                                                         |
#| None.                                                                            |
#|                                                                                  |
#| State Changes:                                                                   |
#| - Deletes the folder and its contents if it exists.                              |
#+----------------------------------------------------------------------------------+
function Remove-BackupTestRoot
{
    param(
        [Parameter(Mandatory = $true)]
        [string]$TestRoot
    )

    if (Test-Path -LiteralPath $TestRoot)
    {
        Remove-Item -LiteralPath $TestRoot -Recurse -Force
    }
}

#+----------------------------------------------------------------------------------+
#| New-BackupTestLog - Creates A Dated Test Log File                                |
#+----------------------------------------------------------------------------------+
#| Purpose:                                                                         |
#| Creates a PSSyncBackup-*.log file with a chosen age, for the retention tests.    |
#|                                                                                  |
#| Inputs:                                                                          |
#| Directory As String                                                              |
#| - Folder for the file.                                                           |
#|                                                                                  |
#| Name As String                                                                   |
#| - File name.                                                                     |
#|                                                                                  |
#| DaysOld As Integer                                                               |
#| - How many days ago the file was last written.                                   |
#|                                                                                  |
#| Outputs:                                                                         |
#| None.                                                                            |
#|                                                                                  |
#| State Changes:                                                                   |
#| - Creates the file and sets its last-write time.                                 |
#+----------------------------------------------------------------------------------+
function New-BackupTestLog
{
    param(
        [Parameter(Mandatory = $true)][string]$Directory,
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][int]$DaysOld
    )

    $Path = Join-Path $Directory $Name
    Set-Content -LiteralPath $Path -Value "log"
    (Get-Item -LiteralPath $Path).LastWriteTime = (Get-Date).AddDays(-$DaysOld)
}

Describe "PSSync Backup Script" `
{

    It "Deletes logs older than RetentionDays" `
    {
        $TestRoot = New-BackupTestRoot

        try
        {
            New-BackupTestLog $TestRoot "PSSyncBackup-1.log" 1
            New-BackupTestLog $TestRoot "PSSyncBackup-20.log" 20

            Remove-OldBackupLogs -Directory $TestRoot -RetentionDays 10

            Test-Path (Join-Path $TestRoot "PSSyncBackup-1.log") | Should Be $true
            Test-Path (Join-Path $TestRoot "PSSyncBackup-20.log") | Should Be $false
        }
        finally
        {
            Remove-BackupTestRoot $TestRoot
        }
    }

    It "Keeps only the newest LogsToKeep logs" `
    {
        $TestRoot = New-BackupTestRoot

        try
        {
            for ($lp = 1; $lp -le 5; $lp = $lp + 1)
            {
                New-BackupTestLog $TestRoot ("PSSyncBackup-{0}.log" -f $lp) $lp
            }

            Remove-OldBackupLogs -Directory $TestRoot -RetentionDays 100 -LogsToKeep 2

            Test-Path (Join-Path $TestRoot "PSSyncBackup-1.log") | Should Be $true
            Test-Path (Join-Path $TestRoot "PSSyncBackup-2.log") | Should Be $true
            Test-Path (Join-Path $TestRoot "PSSyncBackup-3.log") | Should Be $false
            Test-Path (Join-Path $TestRoot "PSSyncBackup-5.log") | Should Be $false
        }
        finally
        {
            Remove-BackupTestRoot $TestRoot
        }
    }

    It "Leaves other files in the log folder alone" `
    {
        $TestRoot = New-BackupTestRoot

        try
        {
            New-BackupTestLog $TestRoot "PSSyncBackup-LastSuccess.txt" 50
            New-BackupTestLog $TestRoot "Notes.log" 50

            Remove-OldBackupLogs -Directory $TestRoot -RetentionDays 1 -LogsToKeep 1

            Test-Path (Join-Path $TestRoot "PSSyncBackup-LastSuccess.txt") | Should Be $true
            Test-Path (Join-Path $TestRoot "Notes.log") | Should Be $true
        }
        finally
        {
            Remove-BackupTestRoot $TestRoot
        }
    }

    It "Reports the example email placeholders as not set up" `
    {
        $EmailSettings = @{ SmtpServer = 'smtp.example.com'; From = 'backup-sender@example.com'; To = 'you@example.com'; CredentialFile = '' }

        $Problems = @(Get-EmailSetupProblems -EmailSettings $EmailSettings -ConfigRoot $env:TEMP)

        ($Problems.Count -eq 3) | Should Be $true
    }

    It "Accepts a complete email setup" `
    {
        $EmailSettings = @{ SmtpServer = 'smtp.mail.net'; From = 'a@mail.net'; To = 'b@mail.net'; CredentialFile = ''; SendOn = 'Always' }

        $Problems = @(Get-EmailSetupProblems -EmailSettings $EmailSettings -ConfigRoot $env:TEMP)

        $Problems.Count | Should Be 0
    }

    It "Rejects an unknown Email.SendOn value" `
    {
        $EmailSettings = @{ SmtpServer = 'smtp.mail.net'; From = 'a@mail.net'; To = 'b@mail.net'; CredentialFile = ''; SendOn = 'Sometimes' }

        $Problems = @(Get-EmailSetupProblems -EmailSettings $EmailSettings -ConfigRoot $env:TEMP)

        ($Problems -join ' ') -match 'SendOn' | Should Be $true
    }

    It "Reports a missing SMTP credential file" `
    {
        $TestRoot = New-BackupTestRoot

        try
        {
            $EmailSettings = @{ SmtpServer = 'smtp.mail.net'; From = 'a@mail.net'; To = 'b@mail.net'; CredentialFile = 'email-credential.xml' }

            $Problems = @(Get-EmailSetupProblems -EmailSettings $EmailSettings -ConfigRoot $TestRoot)

            ($Problems -join ' ') -match 'credential' | Should Be $true
        }
        finally
        {
            Remove-BackupTestRoot $TestRoot
        }
    }

    It "Keeps transfer verbose lines and drops other verbose output" `
    {
        $Kept = ConvertTo-BackupMessage -Record ([System.Management.Automation.VerboseRecord]::new('COPYING: D:\big.iso (500 bytes)'))
        $Dropped = ConvertTo-BackupMessage -Record ([System.Management.Automation.VerboseRecord]::new('Performing the operation "Remove File"'))

        $Kept | Should Be 'COPYING: D:\big.iso (500 bytes)'
        $Dropped | Should Be ''
    }

    It "Puts the log folder under NextcloudArchiveRoot" `
    {
        $ArchiveRoot = Join-Path ([System.IO.Path]::GetTempPath()) 'PSSyncBackup'
        $script:Settings = @{ NextcloudArchiveRoot = $ArchiveRoot }
        Get-ArchiveLogDirectory | Should Be (Join-Path $ArchiveRoot 'Logs')

        $script:Settings = @{ NextcloudArchiveRoot = '' }
        Get-ArchiveLogDirectory | Should Be ''
    }

    It "Totals deletions over all jobs" `
    {
        $Results = @(
            [PSCustomObject]@{ DeletedFiles = 3; DeletedDirectories = 1; DeletedExcluded = 2 },
            [PSCustomObject]@{ DeletedFiles = 4; DeletedDirectories = 0; DeletedExcluded = 0 }
        )

        Get-RunDeletionCount -Results $Results | Should Be 10
    }

    It "Writes and reads the last-success marker" `
    {
        $TestRoot = New-BackupTestRoot

        try
        {
            $MarkerPath = Join-Path $TestRoot "PSSyncBackup-LastSuccess.txt"

            Get-LastSuccessTime -Path $MarkerPath | Should Be $null

            Write-LastSuccessMarker -Path $MarkerPath
            $LastSuccess = Get-LastSuccessTime -Path $MarkerPath

            ($LastSuccess -gt (Get-Date).AddMinutes(-1)) | Should Be $true
        }
        finally
        {
            Remove-BackupTestRoot $TestRoot
        }
    }

    It "Finds a recent backup current in -CheckLastRun" `
    {
        $TestRoot = New-BackupTestRoot

        try
        {
            $script:Settings = @{ NextcloudArchiveRoot = $TestRoot; MissedRunAlertDays = 3 }
            Write-LastSuccessMarker -Path (Get-LastSuccessFile)

            Invoke-LastRunCheck | Should Be 0
        }
        finally
        {
            Remove-BackupTestRoot $TestRoot
        }
    }

    It "Turns -CheckLastRun off when MissedRunAlertDays is not set" `
    {
        $script:Settings = @{ NextcloudArchiveRoot = '' }

        Invoke-LastRunCheck | Should Be 0
    }

    It "Writes log lines to the log file" `
    {
        $TestRoot = New-BackupTestRoot

        try
        {
            $script:Settings = @{ NextcloudArchiveRoot = $TestRoot }
            $script:PendingLogLines.Clear()
            Initialize-BackupLog
            Write-BackupLog 'TEST LINE ONE' -Flush

            (Get-Content -LiteralPath $script:LogPath -Raw) -match 'TEST LINE ONE' | Should Be $true
            (Split-Path -Parent $script:LogPath) | Should Be (Join-Path $TestRoot 'Logs')
        }
        finally
        {
            Remove-BackupTestRoot $TestRoot
        }
    }
}
