#+----------------------------------------------------------------------------------+
#| Publish-PSSyncGallery.ps1 - Publishes PSSync To The PowerShell Gallery           |
#+----------------------------------------------------------------------------------+
#| Purpose:                                                                         |
#| Builds the PowerShell Gallery package from the main files in this repository and |
#| publishes it, so there is only one copy of each file to maintain.                |
#|                                                                                  |
#| What It Does:                                                                    |
#| - Checks the module manifest and reads its version.                              |
#| - Stops if the PowerShell Gallery already has that version or a newer one.       |
#| - Copies an explicit list of files into a temporary PSSync folder: the manifest, |
#|   module, README, LICENSE, the tests, and the five backup scripts.               |
#| - Lists the files and asks you to type YES before anything is published.         |
#| - Asks for the Gallery API key without showing it, publishes, then clears the    |
#|   key and deletes the temporary folder.                                          |
#|                                                                                  |
#| What It Does Not Do:                                                             |
#| - Does not change the version number; edit PSSync.psd1 first.                    |
#| - Does not commit, tag or push to Git.                                           |
#| - Never includes Backup\Config or Backup\Logs (settings, credentials, logs);     |
#|   only the listed files are copied.                                              |
#| - Does not store the API key anywhere.                                           |
#|                                                                                  |
#| Inputs:                                                                          |
#| -WhatIf  Build and list the package, then stop without asking for the key or     |
#| publishing.                                                                      |
#|                                                                                  |
#| Outputs:                                                                         |
#| Writes the version, the package file list, and the Gallery version after         |
#| publishing.                                                                      |
#|                                                                                  |
#| Requirements:                                                                    |
#| - Windows PowerShell 5.1 with PowerShellGet (Publish-Module).                    |
#| - A PowerShell Gallery API key with permission to push PSSync.                   |
#| - Run from anywhere; paths are taken from this script's folder.                  |
#|                                                                                  |
#| Restrictions:                                                                    |
#| - The Gallery does not allow a version to be published twice, or deleted; it can |
#|   only be unlisted.                                                              |
#+----------------------------------------------------------------------------------+
[CmdletBinding(SupportsShouldProcess)]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

#+----------------------------------------------------------------------------------+
#| -WhatIf is remembered and then turned off, so the staging copy still happens in  |
#| a preview; only the publish step is skipped.                                     |
#+----------------------------------------------------------------------------------+
$Preview = [bool]$WhatIfPreference
$WhatIfPreference = $false

$MODULE_NAME = 'PSSync'
$PACKAGE_FILES = @(
    'PSSync.psd1'
    'PSSync.psm1'
    'README.md'
    'LICENSE'
    'Tests\PSSync.Tests.ps1'
    'Tests\Backup.Tests.ps1'
    'Backup\Invoke-PSSyncBackup.ps1'
    'Backup\Register-PSSyncBackupTask.ps1'
    'Backup\PSSyncBackup.Exclusions.txt'
    'Backup\PSSyncBackup.Settings.example.psd1'
    'Backup\README.md'
)

$RepositoryRoot = $PSScriptRoot
$StagingRoot = Join-Path $env:TEMP 'PSSyncPublish'
$StagingModule = Join-Path $StagingRoot $MODULE_NAME

$Manifest = Test-ModuleManifest -Path (Join-Path $RepositoryRoot 'PSSync.psd1')
$Version = $Manifest.Version
Write-Host ('PSSync version in PSSync.psd1: {0}' -f $Version)

$Published = Find-Module -Name $MODULE_NAME -Repository PSGallery -ErrorAction SilentlyContinue
if ($null -ne $Published)
{
    Write-Host ('PSSync version on the PowerShell Gallery: {0}' -f $Published.Version)
    if ([version]$Published.Version -ge $Version)
    {
        throw ('The Gallery already has version {0}. Raise ModuleVersion in PSSync.psd1 first.' -f $Published.Version)
    }
}

if (Test-Path -LiteralPath $StagingRoot)
{
    Remove-Item -LiteralPath $StagingRoot -Recurse -Force
}

foreach ($RelativePath in $PACKAGE_FILES)
{
    $SourcePath = Join-Path $RepositoryRoot $RelativePath
    if (-not (Test-Path -LiteralPath $SourcePath -PathType Leaf))
    {
        throw "Package file is missing: $SourcePath"
    }
    $TargetPath = Join-Path $StagingModule $RelativePath
    New-Item -ItemType Directory -Path (Split-Path -Parent $TargetPath) -Force | Out-Null
    Copy-Item -LiteralPath $SourcePath -Destination $TargetPath -Force
}

Write-Host ''
Write-Host ('Package for PSSync {0}:' -f $Version)
foreach ($RelativePath in $PACKAGE_FILES)
{
    Write-Host ('  {0}' -f $RelativePath)
}
Write-Host ''

if ($Preview)
{
    Write-Host ('Preview only (-WhatIf): nothing published. The package is in {0}' -f $StagingModule)
    return
}

$Answer = Read-Host ('Publish PSSync {0} to the PowerShell Gallery? Type YES to continue' -f $Version)
if ($Answer -cne 'YES')
{
    Remove-Item -LiteralPath $StagingRoot -Recurse -Force
    Write-Host 'Not published.'
    return
}

$GalleryKey = Read-Host 'PowerShell Gallery API key' -AsSecureString
try
{
    Publish-Module -Path $StagingModule -Repository PSGallery -NuGetApiKey ([System.Net.NetworkCredential]::new('', $GalleryKey).Password)
    Write-Host ('Published PSSync {0}.' -f $Version)
}
finally
{
    $GalleryKey = $null
    Remove-Variable -Name GalleryKey -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $StagingRoot -Recurse -Force -ErrorAction SilentlyContinue
}

$Published = Find-Module -Name $MODULE_NAME -Repository PSGallery -ErrorAction SilentlyContinue
if ($null -ne $Published)
{
    Write-Host ('PSSync version on the PowerShell Gallery now: {0}' -f $Published.Version)
}
