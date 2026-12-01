#+----------------------------------------------------------------------------------+
#| PSSync.psm1 - PSSync Directory Synchronization Module                            |
#+----------------------------------------------------------------------------------+
#| Purpose:                                                                         |
#| A PowerShell directory synchronization utility modeled on rsync. It makes a      |
#| destination directory tree match a source tree: missing and newer files are      |
#| copied, every copy is verified with SHA-256, and, with -Mirror, anything on the  |
#| destination that is no longer in the source is removed.                          |
#|                                                                                  |
#| What It Does:                                                                    |
#| - Walks the source and destination trees, including hidden and system items.     |
#| - Applies rsync-style exclusion patterns from a text file (-ExcludeFrom).        |
#| - Builds a complete plan (create, copy, update, leave alone, delete) before      |
#|   changing anything.                                                             |
#| - Copies files missing from the destination and updates files whose source is    |
#|   newer (by LastWriteTimeUtc).                                                   |
#| - Hashes each source file while copying it, then hashes the destination copy and |
#|   compares the two.                                                              |
#| - Gives verified copies the source creation and last-write times.                |
#| - With -Mirror, deletes destination-only files and directories, deepest first.   |
#| - With -DeleteExcluded (requires -Mirror), also deletes destination items that   |
#|   match an exclusion pattern.                                                    |
#| - With -MaxDelete, refuses to delete anything when a run would delete more than  |
#|   the limit.                                                                     |
#| - Supports -WhatIf previews and -ChangesOnly output, and reports a final         |
#|   summary.                                                                       |
#| - With -Verbose, writes COPYING, PROGRESS and VERIFYING lines for each transfer. |
#|                                                                                  |
#| What It Does Not Do:                                                             |
#| - Does not compare file contents to decide what to copy; only timestamps are     |
#|   compared.                                                                      |
#| - Does not copy NTFS permissions, alternate data streams, or file attributes.    |
#| - Does not follow a file that is open for writing by another program; such files |
#|   are deferred to the next run.                                                  |
#| - Does not take Volume Shadow Copy snapshots or image disks.                     |
#| - Does not keep old versions; the destination is a single current copy.          |
#|                                                                                  |
#| How It Works:                                                                    |
#| Both trees are enumerated once into memory and indexed by relative path, so      |
#| planning makes no further file-system calls per item. The plan is then either    |
#| reported (-WhatIf) or executed. Each copy uses buffered .NET streams, hashing    |
#| the bytes as they are read so the source is read only once.                      |
#|                                                                                  |
#| Requirements:                                                                    |
#| - Windows PowerShell 5.1 or later (PowerShell 7 also works).                     |
#| - Read access to the source and read/write access to the destination.            |
#| - Pester 3.4.0 to run the included tests.                                        |
#|                                                                                  |
#| Restrictions:                                                                    |
#| - Windows PowerShell 5.1 cannot open paths of 260 characters or more; such files |
#|   are reported as errors.                                                        |
#| - The destination cannot be the source or inside it.                             |
#| - A file and a directory with the same relative path on the two sides is a       |
#|   conflict and stops the run before any change.                                  |
#|                                                                                  |
#| Exported Commands:                                                               |
#| - PSSync                                                                         |
#|                                                                                  |
#| Security:                                                                        |
#| Uses SHA-256 (a FIPS-approved algorithm) for verification; MD5 and SHA-1 are not |
#| used. PSSync does not claim FIPS 140 certification.                              |
#+----------------------------------------------------------------------------------+

Set-StrictMode -Version Latest


#+----------------------------------------------------------------------------------+
#| Get-PSSyncRelativePath - Returns A Path Relative To A Root                       |
#+----------------------------------------------------------------------------------+
#| Purpose:                                                                         |
#| Works out the path of a file or directory relative to a root directory, so       |
#| source and destination items can be matched by the same key.                     |
#|                                                                                  |
#| Responsibilities:                                                                |
#| - Normalizes the root so it ends with one separator.                             |
#| - Checks that the item is inside the root.                                       |
#| - Returns the part of the path after the root.                                   |
#|                                                                                  |
#| Inputs:                                                                          |
#| SourcePath As String                                                             |
#| - The root directory.                                                            |
#|                                                                                  |
#| FilePath As String                                                               |
#| - The full path of the file or directory.                                        |
#|                                                                                  |
#| Outputs:                                                                         |
#| Returns the relative path as a string, without a leading separator.              |
#|                                                                                  |
#| State Changes:                                                                   |
#| - None.                                                                          |
#|                                                                                  |
#| Usage:                                                                           |
#| $RelativePath = Get-PSSyncRelativePath $SourcePath $tmpFile.FullName             |
#|                                                                                  |
#| Error Handling:                                                                  |
#| Throws a terminating error if FilePath is not beneath SourcePath.                |
#|                                                                                  |
#| Limitations:                                                                     |
#| - Comparison is case-insensitive, as on Windows.                                 |
#| - Both paths must use the same form (both mapped-drive or both UNC).             |
#+----------------------------------------------------------------------------------+
function Get-PSSyncRelativePath
{
    param(
        [Parameter(Mandatory = $true)]
        [string]$SourcePath,

        [Parameter(Mandatory = $true)]
        [string]$FilePath
    )

    $NormalizedSourcePath = $SourcePath.TrimEnd('\') + '\'
    $NormalizedFilePath = $FilePath

    if ($NormalizedFilePath.StartsWith($NormalizedSourcePath, [System.StringComparison]::OrdinalIgnoreCase))
    {
        return $NormalizedFilePath.Substring($NormalizedSourcePath.Length)
    }

    throw "The file path is not located within the specified root directory: $FilePath"
}

#+----------------------------------------------------------------------------------+
#| ConvertTo-PSSyncGlobRegex - Converts A Glob Pattern To A Regex                   |
#+----------------------------------------------------------------------------------+
#| Purpose:                                                                         |
#| Turns one rsync-style glob pattern into the equivalent regular expression text.  |
#|                                                                                  |
#| Responsibilities:                                                                |
#| - Escapes regex special characters.                                              |
#| - Converts ** to "any number of path components".                                |
#| - Converts * to "anything within one component" and ? to "one character".        |
#|                                                                                  |
#| Inputs:                                                                          |
#| Pattern As String                                                                |
#| - The glob, already stripped of any leading / and trailing /.                    |
#|                                                                                  |
#| Outputs:                                                                         |
#| Returns the regex text without ^ and $ anchors; the caller adds them.            |
#|                                                                                  |
#| State Changes:                                                                   |
#| - None.                                                                          |
#|                                                                                  |
#| Limitations:                                                                     |
#| - Character classes such as [abc] are matched literally, not as sets.            |
#| - Paths are compared with / separators; callers convert \ to /.                  |
#+----------------------------------------------------------------------------------+
function ConvertTo-PSSyncGlobRegex
{
    param([Parameter(Mandatory = $true)][string]$Pattern)

    $Regex = [System.Text.RegularExpressions.Regex]::Escape($Pattern.Replace('\', '/'))
    $Regex = $Regex.Replace('\*\*/', '(?:.*/)?')
    $Regex = $Regex.Replace('\*\*', '.*')
    $Regex = $Regex.Replace('\*', '[^/]*')
    $Regex = $Regex.Replace('\?', '[^/]')
    return $Regex
}

#+----------------------------------------------------------------------------------+
#| Test-PSSyncExcludedPath - Tests A Path Against The Exclusion Patterns            |
#+----------------------------------------------------------------------------------+
#| Purpose:                                                                         |
#| Decides whether one file or directory matches any exclusion pattern.             |
#|                                                                                  |
#| Responsibilities:                                                                |
#| - Skips blank lines and # comments.                                              |
#| - Treats a leading / as "anchored to the root" and a trailing / as "directories  |
#|   only".                                                                         |
#| - Matches a pattern without a / against each path component, at any depth.       |
#| - Matches a pattern with a / against the whole relative path.                    |
#|                                                                                  |
#| Inputs:                                                                          |
#| RelativePath As String                                                           |
#| - The item path relative to the tree root.                                       |
#|                                                                                  |
#| Patterns As IEnumerable                                                          |
#| - The lines of the exclusion file (may be empty).                                |
#|                                                                                  |
#| IsDirectory As Boolean                                                           |
#| - True when the item is a directory.                                             |
#|                                                                                  |
#| Outputs:                                                                         |
#| Returns $true when the item is excluded, otherwise $false.                       |
#|                                                                                  |
#| State Changes:                                                                   |
#| - None.                                                                          |
#|                                                                                  |
#| Limitations:                                                                     |
#| - Matching is case-insensitive.                                                  |
#| - There is no "include" (!) pattern to re-include something excluded.            |
#|                                                                                  |
#| Design Notes:                                                                    |
#| A directory that matches is excluded with everything in it, because the tree     |
#| walk never enters it.                                                            |
#+----------------------------------------------------------------------------------+
function Test-PSSyncExcludedPath
{
    param(
        [Parameter(Mandatory = $true)][string]$RelativePath,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][System.Collections.IEnumerable]$Patterns,
        [Parameter(Mandatory = $true)][bool]$IsDirectory
    )

    $NormalizedPath = $RelativePath.Replace('\', '/')
    $PathParts = @($NormalizedPath -split '/')

    foreach ($RawPattern in $Patterns)
    {
        $Pattern = ([string]$RawPattern).Trim().Replace('\', '/')
        if ([string]::IsNullOrWhiteSpace($Pattern) -or $Pattern.StartsWith('#'))
        {
            continue
        }

        $RootAnchored = $Pattern.StartsWith('/')
        if ($RootAnchored)
        {
            $Pattern = $Pattern.Substring(1)
        }
        $DirectoryOnly = $Pattern.EndsWith('/')
        if ($DirectoryOnly)
        {
            $Pattern = $Pattern.TrimEnd('/')
        }
        if ([string]::IsNullOrWhiteSpace($Pattern))
        {
            continue
        }

        $HasSlash = $Pattern.Contains('/')
        $GlobRegex = ConvertTo-PSSyncGlobRegex -Pattern $Pattern
        $RegexOptions = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant

        if (-not $HasSlash -and -not $RootAnchored)
        {
            for ($lp = 0; $lp -lt $PathParts.Count; $lp = $lp + 1)
            {
                if ([System.Text.RegularExpressions.Regex]::IsMatch($PathParts[$lp], ('^' + $GlobRegex + '$'), $RegexOptions))
                {
                    $IsMatchedPartDirectory = ($lp -lt ($PathParts.Count - 1)) -or $IsDirectory
                    if ($DirectoryOnly -and -not $IsMatchedPartDirectory)
                    {
                        continue
                    }
                    if ($IsMatchedPartDirectory -or $lp -eq ($PathParts.Count - 1))
                    {
                        return $true
                    }
                }
            }
            continue
        }

        $CandidatePaths = @($NormalizedPath)
        if ($IsDirectory -or $DirectoryOnly)
        {
            $CandidatePaths = $CandidatePaths + ($NormalizedPath + '/')
        }

        $Suffix = ''
        if ($DirectoryOnly)
        {
            $Suffix = '(?:/.*)?'
        }
        foreach ($CandidatePath in $CandidatePaths)
        {
            if ([System.Text.RegularExpressions.Regex]::IsMatch($CandidatePath, ('^' + $GlobRegex + $Suffix + '$'), $RegexOptions))
            {
                return $true
            }
        }
    }

    return $false
}

#+----------------------------------------------------------------------------------+
#| Get-PSSyncTree - Enumerates A Directory Tree                                     |
#+----------------------------------------------------------------------------------+
#| Purpose:                                                                         |
#| Walks a directory tree once and returns its files and directories, leaving out   |
#| anything excluded.                                                               |
#|                                                                                  |
#| Responsibilities:                                                                |
#| - Lists hidden and system items as well as normal ones.                          |
#| - Skips excluded items and does not walk into excluded directories.              |
#| - Writes EXCLUDED lines and a PROGRESS line every 100 items.                     |
#| - Optionally collects the excluded items (for -DeleteExcluded).                  |
#|                                                                                  |
#| Inputs:                                                                          |
#| RootPath As String                                                               |
#| - The directory to walk.                                                         |
#|                                                                                  |
#| ExclusionPatterns As IEnumerable                                                 |
#| - Exclusion pattern lines (may be empty).                                        |
#|                                                                                  |
#| TreeLabel As String                                                              |
#| - SOURCE or DESTINATION, used in messages.                                       |
#|                                                                                  |
#| CollectExcluded As Switch                                                        |
#| - Also return the excluded files and top-level excluded directories.             |
#|                                                                                  |
#| Outputs:                                                                         |
#| Returns an object with Files, Directories, ExcludedCount and ExcludedItems       |
#| (empty unless CollectExcluded is given).                                         |
#|                                                                                  |
#| State Changes:                                                                   |
#| - None. Read only.                                                               |
#|                                                                                  |
#| Error Handling:                                                                  |
#| A directory that cannot be read throws a terminating error, which stops the run  |
#| before any change.                                                               |
#|                                                                                  |
#| Limitations:                                                                     |
#| - Junctions and symbolic links to directories are followed like normal           |
#|   directories.                                                                   |
#+----------------------------------------------------------------------------------+
function Get-PSSyncTree
{
    param(
        [Parameter(Mandatory = $true)][string]$RootPath,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][System.Collections.IEnumerable]$ExclusionPatterns,
        [Parameter(Mandatory = $true)][string]$TreeLabel,
        [switch]$CollectExcluded
    )

    $ExcludedItems = New-Object 'System.Collections.Generic.List[System.IO.FileSystemInfo]'
    $Files = New-Object 'System.Collections.Generic.List[System.IO.FileInfo]'
    $Directories = New-Object 'System.Collections.Generic.List[System.IO.DirectoryInfo]'
    $PendingDirectories = New-Object 'System.Collections.Generic.Stack[string]'
    $PendingDirectories.Push($RootPath)
    $ExcludedCount = 0
    $VisitedCount = 0

    while ($PendingDirectories.Count -gt 0)
    {
        $CurrentDirectory = $PendingDirectories.Pop()
        foreach ($Item in Get-ChildItem -LiteralPath $CurrentDirectory -Force -ErrorAction Stop)
        {
            $VisitedCount = $VisitedCount + 1
            if (($VisitedCount % 100) -eq 0)
            {
                Write-Progress -Activity 'PSSync' -Status ("Enumerating {0}: {1} items" -f $TreeLabel, $VisitedCount)
                Write-Host ("PROGRESS: Enumerated {0} tree items: {1}" -f $TreeLabel, $VisitedCount)
            }

            $RelativePath = Get-PSSyncRelativePath -SourcePath $RootPath -FilePath $Item.FullName
            if (Test-PSSyncExcludedPath -RelativePath $RelativePath -Patterns $ExclusionPatterns -IsDirectory ([bool]$Item.PSIsContainer))
            {
                $ExcludedCount = $ExcludedCount + 1
                Write-Host ("EXCLUDED {0}: {1}" -f $TreeLabel, $RelativePath)
                if ($CollectExcluded)
                {
                    $ExcludedItems.Add([System.IO.FileSystemInfo]$Item)
                }
                continue
            }

            if ($Item.PSIsContainer)
            {
                $Directories.Add([System.IO.DirectoryInfo]$Item)
                $PendingDirectories.Push($Item.FullName)
            }
            else
            {
                $Files.Add([System.IO.FileInfo]$Item)
            }
        }
    }

    return [PSCustomObject]@{
        Files = $Files
        Directories = $Directories
        ExcludedCount = $ExcludedCount
        ExcludedItems = $ExcludedItems
    }
}


#+----------------------------------------------------------------------------------+
#| Get-PSSyncFileHash - Calculates The SHA-256 Hash Of A File                       |
#+----------------------------------------------------------------------------------+
#| Purpose:                                                                         |
#| Returns the SHA-256 hash of a file for transfer verification.                    |
#|                                                                                  |
#| Responsibilities:                                                                |
#| - Opens the file read-only (others may still read it).                           |
#| - Hashes the whole file.                                                         |
#| - Releases the file and the hash object.                                         |
#|                                                                                  |
#| Inputs:                                                                          |
#| FilePath As String                                                               |
#| - The full path of the file.                                                     |
#|                                                                                  |
#| Outputs:                                                                         |
#| Returns the hash as 64 upper-case hexadecimal characters.                        |
#|                                                                                  |
#| State Changes:                                                                   |
#| - None.                                                                          |
#|                                                                                  |
#| Error Handling:                                                                  |
#| File access errors are thrown to the caller.                                     |
#|                                                                                  |
#| Limitations:                                                                     |
#| - Reads the entire file, so large files take time.                               |
#+----------------------------------------------------------------------------------+
function Get-PSSyncFileHash
{
    param(
        [Parameter(Mandatory = $true)]
        [string]$FilePath
    )

    $FileStream = $null
    $HashAlgorithm = $null

    try
    {
        $FileStream = [System.IO.File]::Open(
            $FilePath,
            [System.IO.FileMode]::Open,
            [System.IO.FileAccess]::Read,
            [System.IO.FileShare]::Read
        )

        $HashAlgorithm = [System.Security.Cryptography.SHA256]::Create()
        $HashBytes = $HashAlgorithm.ComputeHash($FileStream)

        return ([System.BitConverter]::ToString($HashBytes)).Replace("-", "").ToUpperInvariant()
    }
    finally
    {
        #+----------------------------------------------------------------------------------+
        #| PowerShell comparison note: $null is intentionally placed on the left side of    |
        #| these comparisons. This avoids collection comparison behavior and is the         |
        #| recommended PowerShell form, even though traditional coding practice often puts  |
        #| the known value on the left.                                                     |
        #+----------------------------------------------------------------------------------+
        if ($null -ne $HashAlgorithm)
        {
            $HashAlgorithm.Dispose()
        }

        if ($null -ne $FileStream)
        {
            $FileStream.Dispose()
        }
    }
}

#+----------------------------------------------------------------------------------+
#| Test-PSSyncFileTransient - Tests Whether An Error Is Temporary                   |
#+----------------------------------------------------------------------------------+
#| Purpose:                                                                         |
#| Decides whether a file error is the kind that should be retried on the next run  |
#| (deferred) rather than counted as an error.                                      |
#|                                                                                  |
#| Responsibilities:                                                                |
#| - Checks the exception and its inner exceptions.                                 |
#| - Recognizes "file not found", "path not found", "in use by another process" and |
#|   lock violations.                                                               |
#|                                                                                  |
#| Inputs:                                                                          |
#| Exception As Exception                                                           |
#| - The error that occurred.                                                       |
#|                                                                                  |
#| Outputs:                                                                         |
#| Returns $true for a temporary error, otherwise $false.                           |
#|                                                                                  |
#| State Changes:                                                                   |
#| - None.                                                                          |
#|                                                                                  |
#| Limitations:                                                                     |
#| - Relies on Windows error codes and English message text.                        |
#+----------------------------------------------------------------------------------+
function Test-PSSyncFileTransient
{
    param([Parameter(Mandatory = $true)][System.Exception]$Exception)

    $CurrentException = $Exception
    while ($null -ne $CurrentException)
    {
        $NativeErrorCode = $CurrentException.HResult -band 0xFFFF
        if ($NativeErrorCode -eq 2 -or $NativeErrorCode -eq 3 -or $NativeErrorCode -eq 32 -or $NativeErrorCode -eq 33)
        {
            return $true
        }

        if ($CurrentException.Message -match 'being used by another process|used by another process|could not find (a part of )?(the )?path|could not find file')
        {
            return $true
        }

        $CurrentException = $CurrentException.InnerException
    }

    return $false
}


#+----------------------------------------------------------------------------------+
#| Test-PSSyncHashing - Runs The SHA-256 Self-Test                                  |
#+----------------------------------------------------------------------------------+
#| Purpose:                                                                         |
#| Confirms SHA-256 hashing works correctly before a run is allowed to change the   |
#| destination.                                                                     |
#|                                                                                  |
#| Responsibilities:                                                                |
#| - Writes a temporary file containing "abc".                                      |
#| - Hashes it with Get-PSSyncFileHash.                                             |
#| - Compares the result with the published SHA-256 value for "abc".                |
#| - Removes the temporary file.                                                    |
#|                                                                                  |
#| Inputs:                                                                          |
#| None.                                                                            |
#|                                                                                  |
#| Outputs:                                                                         |
#| Returns $true when the self-test passes.                                         |
#|                                                                                  |
#| State Changes:                                                                   |
#| - Creates and deletes one temporary file in the user's temp folder.              |
#|                                                                                  |
#| Error Handling:                                                                  |
#| Throws a terminating error, before any synchronization change, if hashing is     |
#| unavailable or wrong.                                                            |
#|                                                                                  |
#| Limitations:                                                                     |
#| - Proves the hashing code works; it cannot predict later file access problems.   |
#+----------------------------------------------------------------------------------+
function Test-PSSyncHashing
{
    $TestFilePath = Join-Path -Path ([System.IO.Path]::GetTempPath()) `
        -ChildPath ("PSSync_SHA256_{0}.tmp" -f [System.Guid]::NewGuid().ToString("N"))
    $ExpectedHash = "BA7816BF8F01CFEA414140DE5DAE2223B00361A396177A9CB410FF61F20015AD"
    $TestBytes = [System.Text.Encoding]::ASCII.GetBytes("abc")

    try
    {
        [System.IO.File]::WriteAllBytes($TestFilePath, $TestBytes)

        $ActualHash = Get-PSSyncFileHash $TestFilePath

        if ($ActualHash -ne $ExpectedHash)
        {
            throw "PSSync SHA-256 self-test failed. Expected $ExpectedHash but received $ActualHash."
        }

        return $true
    }
    catch
    {
        throw "PSSync SHA-256 verification is unavailable or failed its self-test. " +
            "No synchronization changes have been made. $($_.Exception.Message)"
    }
    finally
    {
        if (Test-Path -LiteralPath $TestFilePath)
        {
            Remove-Item -LiteralPath $TestFilePath -Force -WhatIf:$false -ErrorAction SilentlyContinue
        }
    }
}


#+----------------------------------------------------------------------------------+
#| Copy-PSSyncFile - Copies And Verifies One File                                   |
#+----------------------------------------------------------------------------------+
#| Purpose:                                                                         |
#| Copies one file to the destination and proves the copy is identical to the       |
#| source.                                                                          |
#|                                                                                  |
#| Responsibilities:                                                                |
#| - Copies with buffered .NET streams, hashing the source bytes as they are read.  |
#| - Opens the destination in a way that also replaces hidden files (dot-files on   |
#|   NAS shares).                                                                   |
#| - Checks the source size and last-write time did not change during the copy.     |
#| - Hashes the destination and compares it with the source hash.                   |
#| - Gives the destination the source creation and last-write times.                |
#| - With -Verbose, writes COPYING/UPDATING, PROGRESS (about every 10 seconds) and  |
#|   VERIFYING lines.                                                               |
#|                                                                                  |
#| Inputs:                                                                          |
#| SourceFile As FileInfo                                                           |
#| - The source file.                                                               |
#|                                                                                  |
#| DestinationFilePath As String                                                    |
#| - The full destination path.                                                     |
#|                                                                                  |
#| Operation As String                                                              |
#| - "Copying" or "Updating", used in progress output.                              |
#|                                                                                  |
#| Outputs:                                                                         |
#| Returns $true when the copy is complete and verified. Returns $false when the    |
#| source changed during the copy (deferred; $script:LastCopyWasDeferred is $true)  |
#| or when the hashes differ (an error).                                            |
#|                                                                                  |
#| State Changes:                                                                   |
#| - Creates or replaces the destination file.                                      |
#| - When deferred, sets the destination time to 1970 so the next run copies it     |
#|   again.                                                                         |
#| - Never modifies the source.                                                     |
#|                                                                                  |
#| Error Handling:                                                                  |
#| File access errors are thrown to the caller, which decides between error and     |
#| deferral.                                                                        |
#|                                                                                  |
#| Limitations:                                                                     |
#| - Reads the source once and the destination once.                                |
#| - Does not copy attributes, permissions or alternate data streams.               |
#+----------------------------------------------------------------------------------+
function Copy-PSSyncFile
{
    param(
        [Parameter(Mandatory = $true)]
        [System.IO.FileInfo]$SourceFile,

        [Parameter(Mandatory = $true)]
        [string]$DestinationFilePath,

        [Parameter(Mandatory = $true)]
        [string]$Operation
    )

    $BUFFER_SIZE = 1048576
    $VERBOSE_PROGRESS_SECONDS = 10
    $BytesCopied = [int64]0
    $SourceStream = $null
    $DestinationStream = $null
    $HashAlgorithm = $null
    $SourceHash = ''
    $script:LastCopyWasDeferred = $false

    $SourceFile.Refresh()
    $SourceLength = $SourceFile.Length
    $SourceLastWriteTimeUtc = $SourceFile.LastWriteTimeUtc
    $SourceCreationTimeUtc = $SourceFile.CreationTimeUtc

    $ProgressTimer = [System.Diagnostics.Stopwatch]::StartNew()
    Write-Verbose ("{0}: {1} ({2} bytes)" -f $Operation.ToUpperInvariant(), $SourceFile.FullName, $SourceLength)

    try
    {
        $SourceStream = [System.IO.File]::Open(
            $SourceFile.FullName,
            [System.IO.FileMode]::Open,
            [System.IO.FileAccess]::Read,
            [System.IO.FileShare]::Read
        )

        #+----------------------------------------------------------------------------------+
        #| OpenOrCreate and then truncate, rather than FileMode Create: Windows refuses to  |
        #| replace an existing file that is hidden or system with Create ("Access denied"). |
        #| Many NAS shares mark files whose names start with a dot as hidden, so Create     |
        #| fails on the second copy of files such as .gitignore. Truncating the opened file |
        #| replaces its contents without that check.                                        |
        #+----------------------------------------------------------------------------------+
        $DestinationStream = [System.IO.File]::Open(
            $DestinationFilePath,
            [System.IO.FileMode]::OpenOrCreate,
            [System.IO.FileAccess]::Write,
            [System.IO.FileShare]::None
        )
        $DestinationStream.SetLength(0)

        $HashAlgorithm = [System.Security.Cryptography.SHA256]::Create()
        $Buffer = New-Object byte[] $BUFFER_SIZE
        $BytesRead = 0

        do
        {
            $BytesRead = $SourceStream.Read($Buffer, 0, $Buffer.Length)

            if ($BytesRead -gt 0)
            {
                $DestinationStream.Write($Buffer, 0, $BytesRead)
                [void]$HashAlgorithm.TransformBlock($Buffer, 0, $BytesRead, $null, 0)
                $BytesCopied = $BytesCopied + $BytesRead

                if ($SourceLength -gt 0)
                {
                    $PercentComplete = [int](($BytesCopied / $SourceLength) * 100)
                }
                else
                {
                    $PercentComplete = 100
                }

                Write-Progress -Activity "PSSync" `
                    -Status "$Operation`: $($SourceFile.Name) - $([math]::Round($BytesCopied / 1MB, 1)) MB / $([math]::Round($SourceLength / 1MB, 1)) MB" `
                    -PercentComplete $PercentComplete

                if ($ProgressTimer.Elapsed.TotalSeconds -ge $VERBOSE_PROGRESS_SECONDS)
                {
                    Write-Verbose ("PROGRESS: {0} {1}: {2:N1} MB / {3:N1} MB ({4}%)" -f $Operation, $SourceFile.FullName, ($BytesCopied / 1MB), ($SourceLength / 1MB), $PercentComplete)
                    $ProgressTimer.Restart()
                }
            }
        }
        while ($BytesRead -gt 0)

        [void]$HashAlgorithm.TransformFinalBlock((New-Object byte[] 0), 0, 0)
        $SourceHash = ([System.BitConverter]::ToString($HashAlgorithm.Hash)).Replace("-", "").ToUpperInvariant()
        $DestinationStream.Flush()
    }
    finally
    {
        if ($null -ne $HashAlgorithm)
        {
            $HashAlgorithm.Dispose()
        }

        if ($null -ne $DestinationStream)
        {
            $DestinationStream.Dispose()
        }

        if ($null -ne $SourceStream)
        {
            $SourceStream.Dispose()
        }
    }

    #+----------------------------------------------------------------------------------+
    #| The source must be exactly as it was when the copy started.                      |
    #+----------------------------------------------------------------------------------+
    $SourceFile.Refresh()
    if ($SourceFile.Length -ne $SourceLength -or $BytesCopied -ne $SourceLength -or $SourceFile.LastWriteTimeUtc -ne $SourceLastWriteTimeUtc)
    {
        $script:LastCopyWasDeferred = $true
        try
        {
            [System.IO.File]::SetLastWriteTimeUtc($DestinationFilePath, (New-Object DateTime 1970, 1, 1, 0, 0, 0, ([DateTimeKind]::Utc)))
        }
        catch
        {
            Write-Host "WARNING: Could not mark the incomplete destination for retry: $DestinationFilePath"
        }
        Write-Host "DEFERRED TRANSIENT FILE: $($SourceFile.FullName); source changed during synchronization. It will be retried on the next run."
        return $false
    }

    Write-Progress -Activity "PSSync" -Status "Verifying destination: $($SourceFile.Name)" -PercentComplete 100
    Write-Verbose ("VERIFYING: {0} ({1} bytes)" -f $SourceFile.FullName, $SourceLength)

    $DestinationHash = Get-PSSyncFileHash $DestinationFilePath

    if ($DestinationHash -ne $SourceHash)
    {
        Write-Host "ERROR: Destination verification failed: $DestinationFilePath"
        return $false
    }

    [System.IO.File]::SetCreationTimeUtc(
        $DestinationFilePath,
        $SourceCreationTimeUtc
    )

    [System.IO.File]::SetLastWriteTimeUtc(
        $DestinationFilePath,
        $SourceLastWriteTimeUtc
    )

    return $true
}


#+----------------------------------------------------------------------------------+
#| PSSync - Synchronizes A Destination Directory With A Source                      |
#+----------------------------------------------------------------------------------+
#| Purpose:                                                                         |
#| The exported command. Makes a destination tree match a source tree, verifying    |
#| every transferred file.                                                          |
#|                                                                                  |
#| Responsibilities:                                                                |
#| - Validates the source, the destination and the option combination.              |
#| - Runs the SHA-256 self-test.                                                    |
#| - Enumerates both trees, applying exclusions.                                    |
#| - Builds the full plan, then reports it (-WhatIf) or executes it.                |
#| - Reports each change and a final summary.                                       |
#|                                                                                  |
#| Inputs:                                                                          |
#| Source As String                                                                 |
#| - The source directory.                                                          |
#|                                                                                  |
#| Destination As String                                                            |
#| - The destination directory; created if missing.                                 |
#|                                                                                  |
#| Mirror As Switch                                                                 |
#| - Delete destination-only files and directories.                                 |
#|                                                                                  |
#| ExcludeFrom As String                                                            |
#| - Text file of exclusion patterns.                                               |
#|                                                                                  |
#| DeleteExcluded As Switch                                                         |
#| - With -Mirror, also delete destination items that match an exclusion.           |
#|                                                                                  |
#| MaxDelete As Integer                                                             |
#| - Safety limit: if more than this many items would be deleted, delete none and   |
#|   report an error. 0 means no limit.                                             |
#|                                                                                  |
#| ChangesOnly As Switch                                                            |
#| - Do not list unchanged files.                                                   |
#|                                                                                  |
#| WhatIf, Verbose                                                                  |
#| - Standard PowerShell common parameters.                                         |
#|                                                                                  |
#| Outputs:                                                                         |
#| Writes one line per change (COPIED, UPDATED, DELETED and so on), then a summary  |
#| block with counts. Returns nothing to the pipeline.                              |
#|                                                                                  |
#| State Changes:                                                                   |
#| - Creates, copies, updates and (with -Mirror) deletes destination items.         |
#| - With -WhatIf, changes nothing.                                                 |
#| - Never modifies the source.                                                     |
#|                                                                                  |
#| Usage:                                                                           |
#| PSSync "C:\Source" "D:\Destination"                                              |
#| PSSync "C:\Source" "D:\Destination" -Mirror -WhatIf                              |
#| PSSync "C:\Source" "D:\Destination" -Mirror -ExcludeFrom .\Exclusions.txt        |
#|     -DeleteExcluded                                                              |
#|                                                                                  |
#| Error Handling:                                                                  |
#| Validation errors and unreadable directories stop the run before any change.     |
#| Individual file failures are reported, counted in Errors, and the run continues. |
#| Temporary failures are counted as deferred. Exceeding -MaxDelete skips all       |
#| deletions and counts as one error.                                               |
#|                                                                                  |
#| Limitations:                                                                     |
#| - Decides what to copy by LastWriteTimeUtc only.                                 |
#| - See the module header for further restrictions.                                |
#|                                                                                  |
#| Design Notes:                                                                    |
#| The # lines just inside the function are the help shown by Get-Help PSSync.      |
#| They are plain # lines, not a box, because Get-Help only recognizes its          |
#| .SYNOPSIS / .PARAMETER keywords at the start of a comment line.                  |
#+----------------------------------------------------------------------------------+
function PSSync
{
    # .SYNOPSIS
    # Synchronizes files and directories from a source directory to a destination directory.
    #
    # .DESCRIPTION
    # PSSync synchronizes missing and newer source files to a destination directory.
    # It can optionally remove destination-only files and directories with -Mirror.
    #
    # PSSync uses LastWriteTimeUtc to determine whether an existing destination file
    # needs to be transferred. Files that are copied or updated are verified using
    # SHA-256 after transfer. Successful transfers also preserve the source
    # CreationTimeUtc and LastWriteTimeUtc values at the destination.
    #
    # .PARAMETER Source
    # The source directory to synchronize.
    #
    # .PARAMETER Destination
    # The destination directory to synchronize.
    #
    # .PARAMETER Mirror
    # Removes destination-only files and directories.
    #
    # .PARAMETER ChangesOnly
    # Suppresses per-item messages for files that require no action.
    #
    # .PARAMETER ExcludeFrom
    # Text file containing glob patterns for paths excluded from source and
    # destination enumeration. Excluded destination content is preserved in Mirror mode
    # unless -DeleteExcluded is also given.
    #
    # .PARAMETER MaxDelete
    # Safety limit for -Mirror. If the run would delete more than this many files and
    # directories (including -DeleteExcluded items), nothing is deleted, an error is
    # reported, and copies and updates still go ahead. 0 or omitted means no limit.
    #
    # .PARAMETER DeleteExcluded
    # Requires -Mirror. Deletes destination files and directories that match an
    # exclusion pattern (excluded directories are deleted with their contents),
    # like rsync's --delete-excluded. Use -WhatIf first to see what would be deleted.
    #
    # .EXAMPLE
    # PSSync "C:\Source" "D:\Destination"
    #
    # .EXAMPLE
    # PSSync "C:\Source" "D:\Destination" -Mirror
    #
    # .EXAMPLE
    # PSSync "C:\Source" "D:\Destination" -Mirror -WhatIf
    #
    # .EXAMPLE
    # PSSync "C:\Source" "D:\Destination" -ChangesOnly
    #
    # .EXAMPLE
    # PSSync "C:\Source" "D:\Destination" -Mirror -ExcludeFrom ".\Exclusions.txt" -DeleteExcluded -WhatIf
    #
    # .NOTES
    # PSSync performs a SHA-256 self-test before synchronization modifies the
    # destination. PSSync does not claim FIPS 140 certification or compliance.

   [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory = $true, Position = 0)]
        [string]$Source,

        [Parameter(Mandatory = $true, Position = 1)]
        [string]$Destination,

        [Parameter()]
        [switch]$Mirror,
        [switch]$ChangesOnly,

        [Parameter()]
        [string]$ExcludeFrom,

        [Parameter()]
        [switch]$DeleteExcluded,

        [Parameter()]
        [int]$MaxDelete = 0

    )

    $SourcePath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Source)
    $DestinationPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Destination)

    $CopiedCount = 0
    $UpdatedCount = 0
    $UnchangedCount = 0
    $DeletedFileCount = 0
    $DeletedDirectoryCount = 0
    $DeletedExcludedCount = 0
    $CreatedDirectoryCount = 0
    $ErrorCount = 0
    $DeferredFileCount = 0
    $DeferredRelativePaths = @{}

    $WouldCopyCount = 0
    $WouldUpdateCount = 0
    $WouldLeaveAloneCount = 0
    $WouldDeleteFileCount = 0
    $WouldDeleteDirectoryCount = 0
    $WouldCreateDirectoryCount = 0
    $WouldDeleteExcludedCount = 0

    if ($DeleteExcluded -and -not $Mirror)
    {
        throw "-DeleteExcluded can only be used together with -Mirror."
    }

    if ($MaxDelete -lt 0)
    {
        throw "-MaxDelete cannot be negative."
    }

    $SourceExists = Test-Path -LiteralPath $SourcePath -PathType Container

    if (-not $SourceExists)
    {
        throw "The source directory does not exist: $SourcePath"
    }

    $SourcePathWithSeparator = $SourcePath.TrimEnd('\') + '\'

    if ($DestinationPath.Equals($SourcePath, [System.StringComparison]::OrdinalIgnoreCase))
    {
        throw "The source and destination directories cannot be the same: $SourcePath"
    }

    if ($DestinationPath.StartsWith($SourcePathWithSeparator, [System.StringComparison]::OrdinalIgnoreCase))
    {
        throw "The destination directory cannot be located inside the source directory: $DestinationPath"
    }

    $DestinationExists = Test-Path -LiteralPath $DestinationPath -PathType Container

    if (-not (Test-PSSyncHashing))
    {
        throw "PSSync SHA-256 verification self-test failed."
    }

    #+----------------------------------------------------------------------------------+
    #| Enumerate Source                                                                 |
    #+----------------------------------------------------------------------------------+

    $ExclusionPatterns = @()
    if (-not [string]::IsNullOrWhiteSpace($ExcludeFrom))
    {
        $ExcludeFilePath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ExcludeFrom)
        if (-not (Test-Path -LiteralPath $ExcludeFilePath -PathType Leaf))
        {
            throw "The exclusion file does not exist: $ExcludeFilePath"
        }
        $ExclusionPatterns = @(Get-Content -LiteralPath $ExcludeFilePath -ErrorAction Stop)
        Write-Host ("Exclusion file: {0} ({1} rule lines)" -f $ExcludeFilePath, $ExclusionPatterns.Count)
    }

    Write-Progress -Activity "PSSync" -Status "Enumerating source tree..."
    $SourceTree = Get-PSSyncTree -RootPath $SourcePath -ExclusionPatterns $ExclusionPatterns -TreeLabel 'SOURCE'
    $SourceFiles = $SourceTree.Files
    $SourceDirectories = $SourceTree.Directories
    $ExcludedCount = [int]$SourceTree.ExcludedCount
    Write-Progress -Activity "PSSync" -Status ("Enumerating source tree... {0} files, {1} directories" -f $SourceFiles.Count, $SourceDirectories.Count)

    #+----------------------------------------------------------------------------------+
    #| Enumerate Destination                                                            |
    #+----------------------------------------------------------------------------------+
    $DestinationFiles = New-Object 'System.Collections.Generic.List[System.IO.FileInfo]'
    $DestinationDirectories = New-Object 'System.Collections.Generic.List[System.IO.DirectoryInfo]'
    $ExcludedToDelete = New-Object 'System.Collections.Generic.List[System.IO.FileSystemInfo]'

    if ($DestinationExists)
    {
        Write-Progress -Activity "PSSync" -Status "Enumerating destination tree..."
        $DestinationTree = Get-PSSyncTree -RootPath $DestinationPath -ExclusionPatterns $ExclusionPatterns -TreeLabel 'DESTINATION' -CollectExcluded:$DeleteExcluded
        $DestinationFiles = $DestinationTree.Files
        $DestinationDirectories = $DestinationTree.Directories
        $ExcludedToDelete = $DestinationTree.ExcludedItems
        $ExcludedCount = $ExcludedCount + [int]$DestinationTree.ExcludedCount
        Write-Progress -Activity "PSSync" -Status ("Enumerating destination tree... {0} files, {1} directories" -f $DestinationFiles.Count, $DestinationDirectories.Count)
    }

    #+----------------------------------------------------------------------------------+
    #| Determine Workload                                                               |
    #+----------------------------------------------------------------------------------+
    $TotalFileCount = $SourceFiles.Count + $DestinationFiles.Count
    $TotalDirectoryCount = $SourceDirectories.Count + $DestinationDirectories.Count

    Write-Progress -Activity "PSSync" -Status "Determining workload..."
    Start-Sleep -Milliseconds 100

    #+----------------------------------------------------------------------------------+
    #| Synchronization Plan                                                             |
    #+----------------------------------------------------------------------------------+
    #+----------------------------------------------------------------------------------+
    #| Plan lists. Generic lists grow in place; a PowerShell array is copied in full    |
    #| every time an item is added, which gets slower and slower on large trees.        |
    #+----------------------------------------------------------------------------------+
    $DirectoriesToCreate = New-Object 'System.Collections.Generic.List[string]'
    $FilesToCopy = New-Object 'System.Collections.Generic.List[object]'
    $FilesToUpdate = New-Object 'System.Collections.Generic.List[object]'
    $FilesToLeaveAlone = New-Object 'System.Collections.Generic.List[string]'
    $FilesToDelete = New-Object 'System.Collections.Generic.List[object]'
    $DirectoriesToDelete = New-Object 'System.Collections.Generic.List[object]'

    #+----------------------------------------------------------------------------------+
    #| Lookup tables, keyed by relative path (case-insensitive, as on Windows and SMB   |
    #| shares). Built once from the trees already enumerated, so the plan never has to  |
    #| ask the source or destination (often a NAS over the network) about each item     |
    #| again.                                                                           |
    #+----------------------------------------------------------------------------------+
    $SourceFileSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $SourceDirectorySet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $DestinationFileMap = [System.Collections.Generic.Dictionary[string, System.IO.FileInfo]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $DestinationDirectorySet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($tmpFile in $SourceFiles)
    {
        [void]$SourceFileSet.Add((Get-PSSyncRelativePath $SourcePath $tmpFile.FullName))
    }

    foreach ($tmpDirectory in $SourceDirectories)
    {
        [void]$SourceDirectorySet.Add((Get-PSSyncRelativePath $SourcePath $tmpDirectory.FullName))
    }

    foreach ($tmpFile in $DestinationFiles)
    {
        $DestinationFileMap[(Get-PSSyncRelativePath $DestinationPath $tmpFile.FullName)] = $tmpFile
    }

    foreach ($tmpDirectory in $DestinationDirectories)
    {
        [void]$DestinationDirectorySet.Add((Get-PSSyncRelativePath $DestinationPath $tmpDirectory.FullName))
    }

    $AnalyzedFileCount = 0
    $AnalyzedDirectoryCount = 0
    $TotalAnalysisItemCount = $SourceFiles.Count + $SourceDirectories.Count + $DestinationFiles.Count

    if ($Mirror)
    {
        $TotalAnalysisItemCount = $TotalAnalysisItemCount + $DestinationDirectories.Count
    }

    $AnalysisUpdateInterval = 100

    #+----------------------------------------------------------------------------------+
    #| File / Directory Conflict Detection                                              |
    #+----------------------------------------------------------------------------------+
    Write-Progress -Activity "PSSync" -Status "Checking for file/directory conflicts..."

    foreach ($tmpFile in $SourceFiles)
    {
        $RelativePath = Get-PSSyncRelativePath $SourcePath $tmpFile.FullName

        if ($DestinationDirectorySet.Contains($RelativePath))
        {
            Write-Progress -Activity "PSSync" -Completed
            throw "File/directory conflict at relative path: $RelativePath"
        }
    }

    foreach ($tmpDirectory in $SourceDirectories)
    {
        $RelativePath = Get-PSSyncRelativePath $SourcePath $tmpDirectory.FullName

        if ($DestinationFileMap.ContainsKey($RelativePath))
        {
            Write-Progress -Activity "PSSync" -Completed
            throw "File/directory conflict at relative path: $RelativePath"
        }
    }

    #+----------------------------------------------------------------------------------+
    #| Build Synchronization Plan                                                       |
    #+----------------------------------------------------------------------------------+
    Write-Progress -Activity "PSSync" -Status "Analyzing source and destination..." -PercentComplete 0

    if (-not $DestinationExists)
    {
        $DirectoriesToCreate.Add($DestinationPath)
    }

    foreach ($tmpDirectory in $SourceDirectories)
    {
        $RelativePath = Get-PSSyncRelativePath $SourcePath $tmpDirectory.FullName
        $DestinationDirectoryPath = Join-Path -Path $DestinationPath -ChildPath $RelativePath
        $DestinationDirectoryExists = $DestinationDirectorySet.Contains($RelativePath)

        if (-not $DestinationDirectoryExists)
        {
            $DirectoriesToCreate.Add($DestinationDirectoryPath)
        }

        $AnalyzedDirectoryCount = $AnalyzedDirectoryCount + 1

        if (($AnalyzedDirectoryCount % $AnalysisUpdateInterval) -eq 0)
        {
            $AnalyzedItemCount = $AnalyzedFileCount + $AnalyzedDirectoryCount

            if ($TotalAnalysisItemCount -gt 0)
            {
                $PercentComplete = [int](($AnalyzedItemCount / $TotalAnalysisItemCount) * 100)
            }
            else
            {
                $PercentComplete = 100
            }

            Write-Progress -Activity "PSSync" -Status "Analyzing source and destination... Directories: $AnalyzedDirectoryCount / $TotalDirectoryCount" -PercentComplete $PercentComplete
            Write-Host ("PROGRESS: Analyzed source directories: {0} / {1}" -f $AnalyzedDirectoryCount, $TotalDirectoryCount)
        }
    }

    foreach ($tmpFile in $SourceFiles)
    {
        $RelativePath = Get-PSSyncRelativePath $SourcePath $tmpFile.FullName
        $DestinationFilePath = Join-Path -Path $DestinationPath -ChildPath $RelativePath

        #+----------------------------------------------------------------------------------+
        #| The source hash is no longer calculated here. It is calculated while the file is |
        #| copied, so unchanged files are never read and new or newer files are read only   |
        #| once.                                                                            |
        #+----------------------------------------------------------------------------------+
        if (-not $DestinationFileMap.ContainsKey($RelativePath))
        {
            $FilesToCopy.Add([PSCustomObject]@{
                SourceFile = $tmpFile
                RelativePath = $RelativePath
            })
        }
        else
        {
            $DestinationFile = $DestinationFileMap[$RelativePath]
            $SourceIsNewer = $tmpFile.LastWriteTimeUtc -gt $DestinationFile.LastWriteTimeUtc

            if ($SourceIsNewer)
            {
                $FilesToUpdate.Add([PSCustomObject]@{
                    SourceFile = $tmpFile
                    DestinationFilePath = $DestinationFilePath
                    RelativePath = $RelativePath
                })
            }
            else
            {
                $FilesToLeaveAlone.Add($RelativePath)
            }
        }

        $AnalyzedFileCount = $AnalyzedFileCount + 1

        if (($AnalyzedFileCount % $AnalysisUpdateInterval) -eq 0)
        {
            $AnalyzedItemCount = $AnalyzedFileCount + $AnalyzedDirectoryCount

            if ($TotalAnalysisItemCount -gt 0)
            {
                $PercentComplete = [int](($AnalyzedItemCount / $TotalAnalysisItemCount) * 100)
            }
            else
            {
                $PercentComplete = 100
            }

            Write-Progress -Activity "PSSync" -Status "Analyzing source and destination... Files: $AnalyzedFileCount / $TotalFileCount" -PercentComplete $PercentComplete
            Write-Host ("PROGRESS: Analyzed files: {0} / {1}" -f $AnalyzedFileCount, $TotalFileCount)
        }
    }

    foreach ($tmpFile in $DestinationFiles)
    {
        $RelativePath = Get-PSSyncRelativePath $DestinationPath $tmpFile.FullName
        $SourceFileExists = $SourceFileSet.Contains($RelativePath)

        if ($DeferredRelativePaths.ContainsKey($RelativePath))
        {
            Write-Host ("PRESERVED DEFERRED DESTINATION: {0}" -f $RelativePath)
        }
        elseif (-not $SourceFileExists)
        {
            $FilesToDelete.Add($tmpFile)
        }

        $AnalyzedFileCount = $AnalyzedFileCount + 1

        if (($AnalyzedFileCount % $AnalysisUpdateInterval) -eq 0)
        {
            $AnalyzedItemCount = $AnalyzedFileCount + $AnalyzedDirectoryCount

            if ($TotalAnalysisItemCount -gt 0)
            {
                $PercentComplete = [int](($AnalyzedItemCount / $TotalAnalysisItemCount) * 100)
            }
            else
            {
                $PercentComplete = 100
            }

            Write-Progress -Activity "PSSync" -Status "Analyzing source and destination... Files: $AnalyzedFileCount / $TotalFileCount" -PercentComplete $PercentComplete
            Write-Host ("PROGRESS: Analyzed files: {0} / {1}" -f $AnalyzedFileCount, $TotalFileCount)
        }
    }

    if ($Mirror)
    {
        $SortedDestinationDirectories = @(
            $DestinationDirectories |
                Sort-Object @{ Expression = { $_.FullName.Length }; Descending = $true }
        )

        foreach ($tmpDirectory in $SortedDestinationDirectories)
        {
            $RelativePath = Get-PSSyncRelativePath $DestinationPath $tmpDirectory.FullName
            $SourceDirectoryExists = $SourceDirectorySet.Contains($RelativePath)

            if (-not $SourceDirectoryExists)
            {
                $DirectoriesToDelete.Add($tmpDirectory)
            }

            $AnalyzedDirectoryCount = $AnalyzedDirectoryCount + 1

            if (($AnalyzedDirectoryCount % $AnalysisUpdateInterval) -eq 0)
            {
                $AnalyzedItemCount = $AnalyzedFileCount + $AnalyzedDirectoryCount

                if ($TotalAnalysisItemCount -gt 0)
                {
                    $PercentComplete = [int](($AnalyzedItemCount / $TotalAnalysisItemCount) * 100)
                }
                else
                {
                    $PercentComplete = 100
                }

                Write-Progress -Activity "PSSync" -Status "Analyzing source and destination... Directories: $AnalyzedDirectoryCount / $TotalDirectoryCount" -PercentComplete $PercentComplete
                Write-Host ("PROGRESS: Analyzed destination directories: {0} / {1}" -f $AnalyzedDirectoryCount, $TotalDirectoryCount)
            }
        }
    }

    Write-Progress -Activity "PSSync" -Status "Analysis complete." -PercentComplete 100

    #+----------------------------------------------------------------------------------+
    #| -MaxDelete safety limit: count everything -Mirror would delete. If that is more  |
    #| than the limit, no deletions are made at all (copies and updates still are), and |
    #| the run reports an error so the caller knows to look. A large deletion is usually |
    #| a mistake upstream, such as a folder that was moved, emptied, or not mounted.    |
    #+----------------------------------------------------------------------------------+
    $PlannedDeleteCount = 0
    if ($Mirror)
    {
        $PlannedDeleteCount = $FilesToDelete.Count + $DirectoriesToDelete.Count + $ExcludedToDelete.Count
    }
    $DeleteLimitExceeded = ($MaxDelete -gt 0) -and ($PlannedDeleteCount -gt $MaxDelete)
    $DeleteLimitMessage = "Delete limit exceeded: this run would delete $PlannedDeleteCount files and directories; the limit (-MaxDelete) is $MaxDelete. No files or directories were deleted."
    Start-Sleep -Milliseconds 100
    Write-Progress -Activity "PSSync" -Completed

    #+----------------------------------------------------------------------------------+
    #| WhatIf Reporting                                                                 |
    #+----------------------------------------------------------------------------------+
    if ($WhatIfPreference)
    {
        foreach ($tmpDirectory in $DirectoriesToCreate)
        {
            Write-Host "WOULD CREATE DIRECTORY: $tmpDirectory"
            $WouldCreateDirectoryCount = $WouldCreateDirectoryCount + 1
        }

        foreach ($tmpFile in $FilesToCopy)
        {
            $RelativePath = $tmpFile.RelativePath
            Write-Host "WOULD COPY: $RelativePath"
            $WouldCopyCount = $WouldCopyCount + 1
        }

        foreach ($tmpFile in $FilesToUpdate)
        {
            Write-Host "WOULD UPDATE: $($tmpFile.RelativePath)"
            $WouldUpdateCount = $WouldUpdateCount + 1
        }

        foreach ($RelativePath in $FilesToLeaveAlone)
        {
            if (-not $ChangesOnly)
            {
                Write-Host "WOULD LEAVE ALONE: $RelativePath"
            }

            $WouldLeaveAloneCount = $WouldLeaveAloneCount + 1
        }

        if ($Mirror)
        {
            foreach ($tmpItem in $ExcludedToDelete)
            {
                $RelativePath = Get-PSSyncRelativePath $DestinationPath $tmpItem.FullName
                if ($tmpItem -is [System.IO.DirectoryInfo])
                {
                    Write-Host "WOULD DELETE EXCLUDED DIRECTORY: $RelativePath"
                }
                else
                {
                    Write-Host "WOULD DELETE EXCLUDED: $RelativePath"
                }
                $WouldDeleteExcludedCount = $WouldDeleteExcludedCount + 1
            }

            foreach ($tmpFile in $FilesToDelete)
            {
                $RelativePath = Get-PSSyncRelativePath $DestinationPath $tmpFile.FullName
                Write-Host "WOULD DELETE: $RelativePath"
                $WouldDeleteFileCount = $WouldDeleteFileCount + 1
            }

            foreach ($tmpDirectory in $DirectoriesToDelete)
            {
                $RelativePath = Get-PSSyncRelativePath $DestinationPath $tmpDirectory.FullName
                Write-Host "WOULD DELETE DIRECTORY: $RelativePath"
                $WouldDeleteDirectoryCount = $WouldDeleteDirectoryCount + 1
            }
        }

        Write-Host ""
        Write-Host "PSSync WhatIf Complete"
        Write-Host "------------------------------"
        Write-Host "Would Copy:             $WouldCopyCount"
        Write-Host "Would Update:           $WouldUpdateCount"
        Write-Host "Would Leave Alone:      $WouldLeaveAloneCount"
        Write-Host "Would Delete Files:     $WouldDeleteFileCount"
        Write-Host "Would Delete Dirs:      $WouldDeleteDirectoryCount"
        Write-Host "Would Delete Excluded:  $WouldDeleteExcludedCount"
        if ($DeleteLimitExceeded)
        {
            Write-Host "Would Stop Deletions:   $PlannedDeleteCount planned, limit $MaxDelete"
        }
        Write-Host "Would Create Dirs:      $WouldCreateDirectoryCount"
        Write-Host "Would Defer Transient:  $DeferredFileCount"
        Write-Host "Excluded Items:         $ExcludedCount"
        Write-Host "------------------------------"
        Write-Host "Source:                 $SourcePath"
        Write-Host "Destination:            $DestinationPath"

        return
    }

    #+----------------------------------------------------------------------------------+
    #| Directory Creation                                                               |
    #+----------------------------------------------------------------------------------+
    $TotalExecutionOperationCount = $DirectoriesToCreate.Count + $FilesToCopy.Count + $FilesToUpdate.Count + $FilesToLeaveAlone.Count + $FilesToDelete.Count + $DirectoriesToDelete.Count + $ExcludedToDelete.Count
    $CompletedExecutionOperationCount = 0

    if ($TotalExecutionOperationCount -gt 0)
    {
        Write-Progress -Activity "PSSync" -Status "Synchronizing..." -PercentComplete 0
    }

    foreach ($DirectoryPath in $DirectoriesToCreate)
    {
        try
        {
            New-Item -ItemType Directory -Path $DirectoryPath -Force -ErrorAction Stop | Out-Null
            $CreatedDirectoryCount = $CreatedDirectoryCount + 1
            $CompletedExecutionOperationCount = $CompletedExecutionOperationCount + 1
            Write-Progress -Activity "PSSync" -Status "Created directory: $DirectoryPath" -PercentComplete ([int](($CompletedExecutionOperationCount / $TotalExecutionOperationCount) * 100))
            Write-Host "CREATED DIRECTORY: $DirectoryPath"
        }
        catch
        {
            $ErrorCount = $ErrorCount + 1
            Write-Host "ERROR: Unable to create directory: $DirectoryPath"
        }
    }

    #+----------------------------------------------------------------------------------+
    #| File Copying                                                                     |
    #+----------------------------------------------------------------------------------+
    foreach ($tmpFile in $FilesToCopy)
    {
        $RelativePath = $tmpFile.RelativePath
        $DestinationFilePath = Join-Path -Path $DestinationPath -ChildPath $RelativePath

        try
        {
            $Verified = Copy-PSSyncFile -SourceFile $tmpFile.SourceFile -DestinationFilePath $DestinationFilePath -Operation "Copying"

            if ($Verified)
            {
                $CopiedCount = $CopiedCount + 1
                Write-Host "COPIED: $RelativePath"
            }
            elseif ($script:LastCopyWasDeferred)
            {
                $DeferredFileCount = $DeferredFileCount + 1
                $DeferredRelativePaths[$RelativePath] = $true
            }
            else
            {
                $ErrorCount = $ErrorCount + 1
            }

            $CompletedExecutionOperationCount = $CompletedExecutionOperationCount + 1
            Write-Progress -Activity "PSSync" -Status "Completed: $RelativePath" -PercentComplete ([int](($CompletedExecutionOperationCount / $TotalExecutionOperationCount) * 100))
        }
        catch
        {
            $CompletedExecutionOperationCount = $CompletedExecutionOperationCount + 1
            Write-Progress -Activity "PSSync" -Status "Failed: $RelativePath" -PercentComplete ([int](($CompletedExecutionOperationCount / $TotalExecutionOperationCount) * 100))

            #+----------------------------------------------------------------------------------+
            #| A file that is locked or disappeared (for example in use by another program) is  |
            #| deferred to the next run, not an error.                                          |
            #+----------------------------------------------------------------------------------+
            #+----------------------------------------------------------------------------------+
            #| Windows PowerShell 5.1 cannot open a path of MAX_PATH (260) characters or more.  |
            #| That is permanent, so it is an error, not a deferred file that would be skipped  |
            #| every run.                                                                       |
            #+----------------------------------------------------------------------------------+
            if ($DestinationFilePath.Length -ge 260 -or $tmpFile.SourceFile.FullName.Length -ge 260)
            {
                $ErrorCount = $ErrorCount + 1
                Write-Host ("ERROR: Path too long (260 or more characters) to copy file: {0}; destination path is {1} characters" -f $RelativePath, $DestinationFilePath.Length)
            }
            elseif (Test-PSSyncFileTransient -Exception $_.Exception)
            {
                $DeferredFileCount = $DeferredFileCount + 1
                $DeferredRelativePaths[$RelativePath] = $true
                Write-Host ("DEFERRED TRANSIENT FILE: {0}; {1}" -f $RelativePath, $_.Exception.Message)
            }
            else
            {
                $ErrorCount = $ErrorCount + 1
                Write-Host ("ERROR: Unable to copy file: {0}; {1}" -f $RelativePath, $_.Exception.Message)
            }
        }
    }

    #+----------------------------------------------------------------------------------+
    #| File Updates                                                                     |
    #+----------------------------------------------------------------------------------+
    foreach ($tmpFile in $FilesToUpdate)
    {
        try
        {
            $Verified = Copy-PSSyncFile -SourceFile $tmpFile.SourceFile -DestinationFilePath $tmpFile.DestinationFilePath -Operation "Updating"

            if ($Verified)
            {
                $UpdatedCount = $UpdatedCount + 1
                Write-Host "UPDATED: $($tmpFile.RelativePath)"
            }
            elseif ($script:LastCopyWasDeferred)
            {
                $DeferredFileCount = $DeferredFileCount + 1
                $DeferredRelativePaths[$tmpFile.RelativePath] = $true
            }
            else
            {
                $ErrorCount = $ErrorCount + 1
            }

            $CompletedExecutionOperationCount = $CompletedExecutionOperationCount + 1
            Write-Progress -Activity "PSSync" -Status "Completed: $($tmpFile.RelativePath)" -PercentComplete ([int](($CompletedExecutionOperationCount / $TotalExecutionOperationCount) * 100))
        }
        catch
        {
            $CompletedExecutionOperationCount = $CompletedExecutionOperationCount + 1
            Write-Progress -Activity "PSSync" -Status "Failed: $($tmpFile.RelativePath)" -PercentComplete ([int](($CompletedExecutionOperationCount / $TotalExecutionOperationCount) * 100))

            #+----------------------------------------------------------------------------------+
            #| Windows PowerShell 5.1 cannot open a path of MAX_PATH (260) characters or more.  |
            #| That is permanent, so it is an error, not a deferred file that would be skipped  |
            #| every run.                                                                       |
            #+----------------------------------------------------------------------------------+
            if ($tmpFile.DestinationFilePath.Length -ge 260 -or $tmpFile.SourceFile.FullName.Length -ge 260)
            {
                $ErrorCount = $ErrorCount + 1
                Write-Host ("ERROR: Path too long (260 or more characters) to update file: {0}; destination path is {1} characters" -f $tmpFile.RelativePath, $tmpFile.DestinationFilePath.Length)
            }
            elseif (Test-PSSyncFileTransient -Exception $_.Exception)
            {
                $DeferredFileCount = $DeferredFileCount + 1
                $DeferredRelativePaths[$tmpFile.RelativePath] = $true
                Write-Host ("DEFERRED TRANSIENT FILE: {0}; {1}" -f $tmpFile.RelativePath, $_.Exception.Message)
            }
            else
            {
                $ErrorCount = $ErrorCount + 1
                Write-Host ("ERROR: Unable to update file: {0}; {1}" -f $tmpFile.RelativePath, $_.Exception.Message)
            }
        }
    }

    #+----------------------------------------------------------------------------------+
    #| Unchanged Files                                                                  |
    #+----------------------------------------------------------------------------------+
    foreach ($RelativePath in $FilesToLeaveAlone)
    {
        $UnchangedCount = $UnchangedCount + 1

        if (-not $ChangesOnly)
        {
            Write-Host "UNCHANGED: $RelativePath"
        }

        $CompletedExecutionOperationCount = $CompletedExecutionOperationCount + 1
        Write-Progress -Activity "PSSync" -Status "Unchanged: $RelativePath" -PercentComplete ([int](($CompletedExecutionOperationCount / $TotalExecutionOperationCount) * 100))
    }

    #+----------------------------------------------------------------------------------+
    #| Mirror File Deletion                                                             |
    #+----------------------------------------------------------------------------------+
    if ($Mirror -and $DeleteLimitExceeded)
    {
        $ErrorCount = $ErrorCount + 1
        Write-Host "ERROR: $DeleteLimitMessage"
    }
    elseif ($Mirror)
    {
        #+----------------------------------------------------------------------------------+
        #| -DeleteExcluded: remove excluded destination items first, so a destination-only  |
        #| directory that held only excluded items is empty when the directory deletions    |
        #| below run.                                                                       |
        #+----------------------------------------------------------------------------------+
        foreach ($tmpItem in $ExcludedToDelete)
        {
            $RelativePath = Get-PSSyncRelativePath $DestinationPath $tmpItem.FullName
            $IsExcludedDirectory = $tmpItem -is [System.IO.DirectoryInfo]

            try
            {
                if ($IsExcludedDirectory)
                {
                    Remove-Item -LiteralPath $tmpItem.FullName -Recurse -Force -ErrorAction Stop
                    Write-Host "DELETED EXCLUDED DIRECTORY: $RelativePath"
                }
                else
                {
                    Remove-Item -LiteralPath $tmpItem.FullName -Force -ErrorAction Stop
                    Write-Host "DELETED EXCLUDED: $RelativePath"
                }
                $DeletedExcludedCount = $DeletedExcludedCount + 1
            }
            catch
            {
                $ErrorCount = $ErrorCount + 1
                Write-Host ("ERROR: Unable to delete excluded item: {0}; {1}" -f $RelativePath, $_.Exception.Message)
            }

            $CompletedExecutionOperationCount = $CompletedExecutionOperationCount + 1
            Write-Progress -Activity "PSSync" -Status "Deleted excluded: $RelativePath" -PercentComplete ([int](($CompletedExecutionOperationCount / $TotalExecutionOperationCount) * 100))
        }

        foreach ($tmpFile in $FilesToDelete)
        {
            $RelativePath = Get-PSSyncRelativePath $DestinationPath $tmpFile.FullName

            try
            {
                Remove-Item -LiteralPath $tmpFile.FullName -Force -ErrorAction Stop
                $DeletedFileCount = $DeletedFileCount + 1
                $CompletedExecutionOperationCount = $CompletedExecutionOperationCount + 1
                Write-Progress -Activity "PSSync" -Status "Deleted: $RelativePath" -PercentComplete ([int](($CompletedExecutionOperationCount / $TotalExecutionOperationCount) * 100))
                Write-Host "DELETED: $RelativePath"
            }
            catch
            {
                $ErrorCount = $ErrorCount + 1
                Write-Host "ERROR: Unable to delete file: $RelativePath"
            }
        }

        foreach ($tmpDirectory in $DirectoriesToDelete)
        {
            $RelativePath = Get-PSSyncRelativePath $DestinationPath $tmpDirectory.FullName

            try
            {
                Remove-Item -LiteralPath $tmpDirectory.FullName -Force -ErrorAction Stop
                $DeletedDirectoryCount = $DeletedDirectoryCount + 1
                $CompletedExecutionOperationCount = $CompletedExecutionOperationCount + 1
                Write-Progress -Activity "PSSync" -Status "Deleted directory: $RelativePath" -PercentComplete ([int](($CompletedExecutionOperationCount / $TotalExecutionOperationCount) * 100))
                Write-Host "DELETED DIRECTORY: $RelativePath"
            }
            catch
            {
                $ErrorCount = $ErrorCount + 1
                Write-Host "ERROR: Unable to delete directory: $RelativePath"
            }
        }
    }
    else
    {
        foreach ($tmpFile in $FilesToDelete)
        {
            $RelativePath = Get-PSSyncRelativePath $DestinationPath $tmpFile.FullName
            Write-Host "EXTRANEOUS: $RelativePath"

            $CompletedExecutionOperationCount = $CompletedExecutionOperationCount + 1
            Write-Progress -Activity "PSSync" -Status "Retained extraneous file: $RelativePath" -PercentComplete ([int](($CompletedExecutionOperationCount / $TotalExecutionOperationCount) * 100))
        }
    }

    if ($TotalExecutionOperationCount -gt 0)
    {
        Write-Progress -Activity "PSSync" -Status "Synchronization complete." -PercentComplete 100
        Start-Sleep -Milliseconds 100
        Write-Progress -Activity "PSSync" -Completed
    }

    #+----------------------------------------------------------------------------------+
    #| Final Summary                                                                    |
    #+----------------------------------------------------------------------------------+
    Write-Host ""
    Write-Host "PSSync Complete"
    Write-Host "------------------------------"
    Write-Host "Copied:              $CopiedCount"
    Write-Host "Updated:             $UpdatedCount"
    Write-Host "Unchanged:           $UnchangedCount"
    Write-Host "Deleted Files:       $DeletedFileCount"
    Write-Host "Deleted Directories: $DeletedDirectoryCount"
    Write-Host "Deleted Excluded:    $DeletedExcludedCount"
    Write-Host "Errors:              $ErrorCount"
    Write-Host "Deferred Files:      $DeferredFileCount"
    Write-Host "Excluded Items:      $ExcludedCount"
    Write-Host "------------------------------"
    Write-Host "Source:              $SourcePath"
    Write-Host "Destination:         $DestinationPath"
}

Export-ModuleMember -Function PSSync
