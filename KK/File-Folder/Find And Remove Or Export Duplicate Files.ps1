#PWSH
<#
.SYNOPSIS
    Finds duplicate files in the active OneCommander directory non-recursively using Get-FileHash.
.DESCRIPTION
    Reads the directory path from $env:Current_Dir (or -Directory), scans top-level files
    non-recursively, computes file hashes via Get-FileHash, and groups matching duplicates.
    Allows the user to remove duplicate files (Keep Oldest, Keep Newest, or manual selection
    via Out-GridView) and/or export matched duplicate groups grouped by FileHash to JSON.
.PARAMETER Directory
    Target directory to scan non-recursively. Defaults to $env:Current_Dir.
.PARAMETER Algorithm
    Hash algorithm passed to Get-FileHash. Defaults to SHA256.
.PARAMETER Action
    Execution mode: Prompt (interactive), KeepOldest, KeepNewest, or ExportJson.
.PARAMETER ExportJsonPath
    Optional destination path for JSON export (bypasses SaveFileDialog/prompt).
.PARAMETER Force
    Skips final deletion confirmation prompt when removing duplicate files.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [string]$Directory = $env:Current_Dir,

    [Parameter(Mandatory = $false)]
    [ValidateSet('SHA256', 'SHA1', 'SHA384', 'SHA512', 'MD5')]
    [string]$Algorithm = 'SHA256',

    [Parameter(Mandatory = $false)]
    [ValidateSet('Prompt', 'KeepOldest', 'KeepNewest', 'ExportJson')]
    [string]$Action = 'Prompt',

    [Parameter(Mandatory = $false)]
    [string]$ExportJsonPath,

    [Parameter(Mandatory = $false)]
    [switch]$Force
)

function Format-ByteSize {
    param([int64]$Bytes)

    if ($Bytes -ge 1GB) { return ('{0:N2} GB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N2} MB' -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ('{0:N2} KB' -f ($Bytes / 1KB)) }
    return "$Bytes B"
}

function Show-DuplicateSummary {
    param(
        [string]$TargetDirectory,
        [string]$HashAlgorithm,
        [int]$TotalScanned,
        [object[]]$DuplicateGroups
    )

    $redundantCount = [int](($DuplicateGroups | Measure-Object -Property Count -Sum).Sum - $DuplicateGroups.Count)
    $reclaimableBytes = [int64]0
    foreach ($grp in $DuplicateGroups) {
        $reclaimableBytes += [int64]$grp.Group[0].Length * ($grp.Count - 1)
    }

    Write-Host ''
    Write-Host '=== Duplicate File Scan Summary ===' -ForegroundColor Cyan
    Write-Host "Directory        : $TargetDirectory (non-recursive)"
    Write-Host "Algorithm        : $HashAlgorithm"
    Write-Host "Files Scanned    : $TotalScanned"
    Write-Host "Duplicate Groups : $($DuplicateGroups.Count)" -ForegroundColor Yellow
    Write-Host "Redundant Files  : $redundantCount" -ForegroundColor Yellow
    Write-Host "Reclaimable Size : $(Format-ByteSize -Bytes $reclaimableBytes)" -ForegroundColor Yellow
    Write-Host ''

    $groupIndex = 1
    foreach ($grp in $DuplicateGroups) {
        $fileSize = Format-ByteSize -Bytes $grp.Group[0].Length
        Write-Host ("[{0}] Hash: {1}  ({2} files, {3} each)" -f $groupIndex, $grp.Name, $grp.Count, $fileSize) -ForegroundColor White
        $sortedMembers = $grp.Group | Sort-Object -Property CreationTime, LastWriteTime, Name
        foreach ($member in $sortedMembers) {
            Write-Host ("    - {0}  (Modified: {1:yyyy-MM-dd HH:mm:ss})" -f $member.Name, $member.LastWriteTime) -ForegroundColor Gray
        }
        $groupIndex++
    }
    Write-Host ''
}

function Resolve-ExportPath {
    param(
        [string]$TargetDirectory,
        [string]$DestinationPath
    )

    $defaultFileName = "DuplicateFiles_$(Get-Date -Format 'yyyyMMdd_HHmmss').json"

    if (-not [string]::IsNullOrWhiteSpace($DestinationPath)) {
        return $DestinationPath.Trim().Trim('"')
    }

    if ([System.Threading.Thread]::CurrentThread.GetApartmentState() -eq [System.Threading.ApartmentState]::STA) {
        Add-Type -AssemblyName System.Windows.Forms
        $owner = $null
        $sfd = $null
        try {
            $owner = New-Object System.Windows.Forms.Form
            $owner.TopMost = $true
            $owner.ShowInTaskbar = $false

            $sfd = New-Object System.Windows.Forms.SaveFileDialog
            $sfd.Title = 'Save Duplicate File Matches As JSON'
            $sfd.Filter = 'JSON Files (*.json)|*.json|All Files (*.*)|*.*'
            $sfd.DefaultExt = 'json'
            $sfd.AddExtension = $true
            $sfd.InitialDirectory = $TargetDirectory
            $sfd.FileName = $defaultFileName

            if ($sfd.ShowDialog($owner) -eq [System.Windows.Forms.DialogResult]::OK) {
                return $sfd.FileName
            }
            return $null
        }
        finally {
            if ($null -ne $sfd) { $sfd.Dispose() }
            if ($null -ne $owner) { $owner.Dispose() }
        }
    }

    $defaultFullPath = Join-Path -Path $TargetDirectory -ChildPath $defaultFileName
    $entered = Read-Host -Prompt "Enter JSON output path (press Enter for '$defaultFullPath')"
    if ([string]::IsNullOrWhiteSpace($entered)) {
        return $defaultFullPath
    }
    return $entered.Trim().Trim('"')
}

function Export-DuplicateMatchesJson {
    param(
        [object[]]$DuplicateGroups,
        [string]$TargetDirectory,
        [string]$HashAlgorithm,
        [int]$TotalScanned,
        [string]$DestinationPath
    )

    $chosenPath = Resolve-ExportPath -TargetDirectory $TargetDirectory -DestinationPath $DestinationPath
    if ([string]::IsNullOrWhiteSpace($chosenPath)) {
        Write-Host 'JSON export cancelled.' -ForegroundColor Cyan
        return
    }

    if ([System.IO.Path]::IsPathRooted($chosenPath)) {
        $fullOutPath = [System.IO.Path]::GetFullPath($chosenPath)
    }
    else {
        $fullOutPath = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine((Get-Location).ProviderPath, $chosenPath))
    }

    $parentDir = Split-Path -Path $fullOutPath -Parent
    if (-not [string]::IsNullOrWhiteSpace($parentDir) -and -not (Test-Path -LiteralPath $parentDir -PathType Container)) {
        $null = New-Item -Path $parentDir -ItemType Directory -Force
    }

    $groupsByHash = [ordered]@{}
    foreach ($grp in $DuplicateGroups) {
        $groupFiles = @(
            $grp.Group |
                Sort-Object -Property CreationTime, LastWriteTime, Name |
                ForEach-Object {
                    [ordered]@{
                        Name          = $_.Name
                        FullName      = $_.FullName
                        Length        = $_.Length
                        CreationTime  = $_.CreationTime.ToString('o')
                        LastWriteTime = $_.LastWriteTime.ToString('o')
                    }
                }
        )
        $groupsByHash[$grp.Name] = [ordered]@{
            FileHash      = $grp.Name
            Algorithm     = $HashAlgorithm
            Count         = $grp.Count
            FileSizeBytes = $grp.Group[0].Length
            Files         = $groupFiles
        }
    }

    $payload = [ordered]@{
        Directory           = $TargetDirectory
        Algorithm           = $HashAlgorithm
        ScannedAt           = (Get-Date).ToString('o')
        TotalFilesScanned   = $TotalScanned
        DuplicateGroupCount = $DuplicateGroups.Count
        DuplicateFileCount  = [int](($DuplicateGroups | Measure-Object -Property Count -Sum).Sum - $DuplicateGroups.Count)
        MatchesByFileHash   = $groupsByHash
    }

    $json = $payload | ConvertTo-Json -Depth 6
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($fullOutPath, $json, $utf8NoBom)

    Write-Host "Exported duplicate matches grouped by file hash to: $fullOutPath" -ForegroundColor Green
}

function Get-SortedGroupItems {
    param(
        [object[]]$GroupItems,
        [ValidateSet('KeepOldest', 'KeepNewest')]
        [string]$Strategy
    )

    if ($Strategy -eq 'KeepOldest') {
        return @(
            $GroupItems | Sort-Object -Property `
                CreationTime, `
                LastWriteTime, `
                @{ Expression = { $_.Name.Length } }, `
                FullName
        )
    }

    return @(
        $GroupItems | Sort-Object -Property `
            @{ Expression = 'LastWriteTime'; Descending = $true }, `
            @{ Expression = 'CreationTime'; Descending = $true }, `
            @{ Expression = { $_.Name.Length } }, `
            FullName
    )
}

function Select-FilesForRemovalByStrategy {
    param(
        [object[]]$DuplicateGroups,
        [ValidateSet('KeepOldest', 'KeepNewest')]
        [string]$Strategy
    )

    $toKeep = New-Object 'System.Collections.Generic.List[object]'
    $toRemove = New-Object 'System.Collections.Generic.List[object]'

    foreach ($grp in $DuplicateGroups) {
        $sorted = Get-SortedGroupItems -GroupItems $grp.Group -Strategy $Strategy
        [void]$toKeep.Add($sorted[0])
        for ($i = 1; $i -lt $sorted.Count; $i++) {
            [void]$toRemove.Add($sorted[$i])
        }
    }

    return [PSCustomObject]@{
        Keep   = @($toKeep.ToArray())
        Remove = @($toRemove.ToArray())
    }
}

function Select-FilesForRemovalManually {
    param([object[]]$DuplicateGroups)

    $rows = New-Object 'System.Collections.Generic.List[object]'
    $groupNumber = 1
    foreach ($grp in $DuplicateGroups) {
        $sorted = Get-SortedGroupItems -GroupItems $grp.Group -Strategy 'KeepOldest'
        foreach ($item in $sorted) {
            [void]$rows.Add([PSCustomObject]@{
                GroupNumber   = $groupNumber
                Hash          = $item.Hash
                Name          = $item.Name
                Size          = Format-ByteSize -Bytes $item.Length
                CreationTime  = $item.CreationTime
                LastWriteTime = $item.LastWriteTime
                FullName      = $item.FullName
            })
        }
        $groupNumber++
    }

    $picked = @($rows.ToArray() | Out-GridView -Title 'Select Duplicate File(s) To DELETE (Hold Ctrl to multi-select)' -OutputMode Multiple)
    if ($picked.Count -eq 0) {
        Write-Host 'No files selected for deletion.' -ForegroundColor Cyan
        return $null
    }

    $selectedSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($row in $picked) {
        [void]$selectedSet.Add($row.FullName)
    }

    $allSelectedGroups = New-Object 'System.Collections.Generic.List[object]'
    foreach ($grp in $DuplicateGroups) {
        $selectedInGroup = @($grp.Group | Where-Object { $selectedSet.Contains($_.FullName) })
        if ($selectedInGroup.Count -ge $grp.Count) {
            [void]$allSelectedGroups.Add($grp)
        }
    }

    if ($allSelectedGroups.Count -gt 0) {
        Write-Warning "All copies were selected for deletion in $($allSelectedGroups.Count) duplicate group(s)."
        $guardChoices = [System.Management.Automation.Host.ChoiceDescription[]]@(
            (New-Object System.Management.Automation.Host.ChoiceDescription '&Keep One Automatically', 'Keep the oldest copy in each fully selected group and delete the rest.'),
            (New-Object System.Management.Automation.Host.ChoiceDescription '&Cancel', 'Abort deletion without removing any files.')
        )
        $guardDecision = $host.UI.PromptForChoice(
            'All Copies Selected',
            'You selected every copy in one or more duplicate groups. Keep 1 oldest copy per group automatically?',
            $guardChoices,
            0
        )
        if ($guardDecision -ne 0) {
            Write-Host 'Deletion cancelled.' -ForegroundColor Cyan
            return $null
        }

        foreach ($grp in $allSelectedGroups) {
            $oldest = (Get-SortedGroupItems -GroupItems $grp.Group -Strategy 'KeepOldest')[0]
            [void]$selectedSet.Remove($oldest.FullName)
        }
    }

    $toKeep = New-Object 'System.Collections.Generic.List[object]'
    $toRemove = New-Object 'System.Collections.Generic.List[object]'
    foreach ($grp in $DuplicateGroups) {
        foreach ($item in $grp.Group) {
            if ($selectedSet.Contains($item.FullName)) {
                [void]$toRemove.Add($item)
            }
            else {
                [void]$toKeep.Add($item)
            }
        }
    }

    if ($toRemove.Count -eq 0) {
        Write-Host 'No files remaining to delete.' -ForegroundColor Cyan
        return $null
    }

    return [PSCustomObject]@{
        Keep   = @($toKeep.ToArray())
        Remove = @($toRemove.ToArray())
    }
}

function Remove-DuplicateFiles {
    param(
        [object[]]$DuplicateGroups,
        [ValidateSet('Prompt', 'KeepOldest', 'KeepNewest')]
        [string]$RemovalMode = 'Prompt',
        [switch]$SkipConfirm
    )

    $effectiveMode = $RemovalMode
    if ($RemovalMode -eq 'Prompt') {
        $modeChoices = [System.Management.Automation.Host.ChoiceDescription[]]@(
            (New-Object System.Management.Automation.Host.ChoiceDescription 'Keep &Oldest', 'Keep the oldest copy in each duplicate group and remove newer copies.'),
            (New-Object System.Management.Automation.Host.ChoiceDescription 'Keep &Newest', 'Keep the newest copy in each duplicate group and remove older copies.'),
            (New-Object System.Management.Automation.Host.ChoiceDescription '&Select Manually (Out-GridView)', 'Pick exact duplicate files to delete in Out-GridView.'),
            (New-Object System.Management.Automation.Host.ChoiceDescription '&Cancel', 'Do not delete any files.')
        )
        $modeChoice = $host.UI.PromptForChoice(
            'Duplicate Removal Mode',
            'Choose how to select duplicate files for removal:',
            $modeChoices,
            0
        )
        switch ($modeChoice) {
            0 { $effectiveMode = 'KeepOldest' }
            1 { $effectiveMode = 'KeepNewest' }
            2 { $effectiveMode = 'Manual' }
            default {
                Write-Host 'Duplicate removal cancelled.' -ForegroundColor Cyan
                return
            }
        }
    }

    if ($effectiveMode -eq 'Manual') {
        $plan = Select-FilesForRemovalManually -DuplicateGroups $DuplicateGroups
    }
    else {
        $plan = Select-FilesForRemovalByStrategy -DuplicateGroups $DuplicateGroups -Strategy $effectiveMode
    }

    if ($null -eq $plan -or $plan.Remove.Count -eq 0) {
        return
    }

    $bytesToFree = [int64]0
    foreach ($item in $plan.Remove) {
        $bytesToFree += $item.Length
    }
    $freedDisplay = Format-ByteSize -Bytes $bytesToFree

    Write-Host ''
    Write-Host '=== Deletion Preview ===' -ForegroundColor Yellow
    Write-Host 'Files to KEEP:' -ForegroundColor Green
    foreach ($k in $plan.Keep) {
        Write-Host "  [KEEP]   $($k.Name)  (Modified: $($k.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss')))" -ForegroundColor Green
    }
    Write-Host 'Files to DELETE:' -ForegroundColor Red
    foreach ($r in $plan.Remove) {
        Write-Host "  [DELETE] $($r.Name)  ($(Format-ByteSize -Bytes $r.Length), Modified: $($r.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss')))" -ForegroundColor Red
    }
    Write-Host "Total to delete: $($plan.Remove.Count) file(s) ($freedDisplay)" -ForegroundColor Yellow
    Write-Host ''

    if (-not $SkipConfirm) {
        $confirmChoices = [System.Management.Automation.Host.ChoiceDescription[]]@(
            (New-Object System.Management.Automation.Host.ChoiceDescription '&Yes', 'Permanently delete the listed duplicate files.'),
            (New-Object System.Management.Automation.Host.ChoiceDescription '&No', 'Cancel without deleting any files.')
        )
        $confirm = $host.UI.PromptForChoice(
            'Confirm File Deletion',
            "Permanently delete $($plan.Remove.Count) duplicate file(s) ($freedDisplay)?",
            $confirmChoices,
            1
        )
        if ($confirm -ne 0) {
            Write-Host 'Deletion cancelled.' -ForegroundColor Cyan
            return
        }
    }

    $deletedCount = 0
    $freedBytes = [int64]0
    $errorCount = 0

    foreach ($item in $plan.Remove) {
        try {
            Remove-Item -LiteralPath $item.FullName -Force -ErrorAction Stop
            $deletedCount++
            $freedBytes += $item.Length
            Write-Host "Deleted: $($item.FullName)" -ForegroundColor DarkGray
        }
        catch {
            $errorCount++
            Write-Warning "Failed to delete '$($item.FullName)': $($_.Exception.Message)"
        }
    }

    Write-Host ''
    if ($errorCount -eq 0) {
        Write-Host "Removed $deletedCount duplicate file(s), freeing $(Format-ByteSize -Bytes $freedBytes)." -ForegroundColor Green
    }
    else {
        Write-Host "Removed $deletedCount duplicate file(s) ($(Format-ByteSize -Bytes $freedBytes)), with $errorCount error(s)." -ForegroundColor Yellow
    }
}

# --- Main Execution ---

if (-not [string]::IsNullOrWhiteSpace($Directory)) {
    $Directory = $Directory.Trim().Trim('"').Trim()
}

if ([string]::IsNullOrWhiteSpace($Directory)) {
    Write-Error 'No directory was specified: $env:Current_Dir is not set and -Directory was not provided.'
    exit 1
}

if (-not (Test-Path -LiteralPath $Directory -PathType Container)) {
    Write-Error "Directory not found: '$Directory'"
    exit 1
}

$resolvedDir = (Get-Item -LiteralPath $Directory -Force).FullName

# Non-recursive top-level file enumeration only
$files = @(Get-ChildItem -LiteralPath $resolvedDir -File)
if ($files.Count -lt 2) {
    Write-Host "Found $($files.Count) file(s) in '$resolvedDir'. At least 2 files are required to check for duplicates." -ForegroundColor Green
    exit 0
}

$hashedFiles = New-Object 'System.Collections.Generic.List[object]'
$totalFiles = $files.Count
$index = 0

foreach ($file in $files) {
    $index++
    $percent = [int](($index * 100) / $totalFiles)
    Write-Progress -Activity "Checking for duplicate files ($Algorithm)" -Status "$($file.Name) ($index / $totalFiles)" -PercentComplete $percent

    try {
        $hashObj = Get-FileHash -LiteralPath $file.FullName -Algorithm $Algorithm -ErrorAction Stop
        [void]$hashedFiles.Add([PSCustomObject]@{
            Hash          = $hashObj.Hash
            Algorithm     = $hashObj.Algorithm
            Name          = $file.Name
            FullName      = $file.FullName
            Length        = [int64]$file.Length
            CreationTime  = $file.CreationTime
            LastWriteTime = $file.LastWriteTime
        })
    }
    catch {
        Write-Warning "Skipping '$($file.Name)': $($_.Exception.Message)"
    }
}
Write-Progress -Activity "Checking for duplicate files ($Algorithm)" -Completed

$duplicateGroups = @(
    $hashedFiles |
        Group-Object -Property Hash |
        Where-Object { $_.Count -gt 1 } |
        Sort-Object -Property @{ Expression = { ($_.Group[0].Length * ($_.Count - 1)) }; Descending = $true }, Name
)

if ($duplicateGroups.Count -eq 0) {
    Write-Host "Scanned $($hashedFiles.Count) file(s) in '$resolvedDir'. No duplicate files found." -ForegroundColor Green
    exit 0
}

Show-DuplicateSummary -TargetDirectory $resolvedDir -HashAlgorithm $Algorithm -TotalScanned $hashedFiles.Count -DuplicateGroups $duplicateGroups

switch ($Action) {
    'ExportJson' {
        Export-DuplicateMatchesJson `
            -DuplicateGroups $duplicateGroups `
            -TargetDirectory $resolvedDir `
            -HashAlgorithm $Algorithm `
            -TotalScanned $hashedFiles.Count `
            -DestinationPath $ExportJsonPath
    }
    'KeepOldest' {
        Remove-DuplicateFiles -DuplicateGroups $duplicateGroups -RemovalMode 'KeepOldest' -SkipConfirm:$Force
    }
    'KeepNewest' {
        Remove-DuplicateFiles -DuplicateGroups $duplicateGroups -RemovalMode 'KeepNewest' -SkipConfirm:$Force
    }
    'Prompt' {
        $actionChoices = [System.Management.Automation.Host.ChoiceDescription[]]@(
            (New-Object System.Management.Automation.Host.ChoiceDescription '&Remove Duplicates', 'Choose duplicate files to delete.'),
            (New-Object System.Management.Automation.Host.ChoiceDescription '&Export JSON', 'Export matched duplicate groups grouped by file hash as JSON.'),
            (New-Object System.Management.Automation.Host.ChoiceDescription '&Both (Export & Remove)', 'Export matches to JSON first, then remove duplicate files.'),
            (New-Object System.Management.Automation.Host.ChoiceDescription '&Cancel', 'Exit without making changes.')
        )
        $selectedAction = $host.UI.PromptForChoice(
            'Duplicate Files Found',
            'Choose an action for the detected duplicate files:',
            $actionChoices,
            1
        )
        switch ($selectedAction) {
            0 {
                Remove-DuplicateFiles -DuplicateGroups $duplicateGroups -RemovalMode 'Prompt' -SkipConfirm:$Force
            }
            1 {
                Export-DuplicateMatchesJson `
                    -DuplicateGroups $duplicateGroups `
                    -TargetDirectory $resolvedDir `
                    -HashAlgorithm $Algorithm `
                    -TotalScanned $hashedFiles.Count `
                    -DestinationPath $ExportJsonPath
            }
            2 {
                Export-DuplicateMatchesJson `
                    -DuplicateGroups $duplicateGroups `
                    -TargetDirectory $resolvedDir `
                    -HashAlgorithm $Algorithm `
                    -TotalScanned $hashedFiles.Count `
                    -DestinationPath $ExportJsonPath
                Remove-DuplicateFiles -DuplicateGroups $duplicateGroups -RemovalMode 'Prompt' -SkipConfirm:$Force
            }
            default {
                Write-Host 'No changes made.' -ForegroundColor Cyan
            }
        }
    }
}
