#PWSH
<#
.SYNOPSIS
    Lists installed Android packages via ADB and resolves human-readable common app names via AAPT2.
.DESCRIPTION
    Connects to an Android device (via OC\SharedScripts\Get-ADBDevice.ps1 when available, or
    directly via adb.exe), enumerates Third-Party, System, or Both package scopes across device
    user profiles, and resolves each package's localized human-readable common name using
    aapt2.exe dump badging.

    To avoid pulling gigabytes of full APKs across USB/Wi-Fi, the scanner streams only
    AndroidManifest.xml and resources.arsc from device RAM via `adb exec-out`, builds a tiny
    temporary APK in %TEMP%, runs `aapt2.exe dump badging`, caches results keyed by package
    path, size, and mtime, and falls back to full `adb pull` or ADB-only metadata if needed.

    Provides a dark-themed multi-select WinForms GUI with Out-GridView, CSV/JSON export,
    APK/Split-APK pulling, sideloading/installing, uninstalling (standard or `--user` debloat),
    restoring uninstalled system apps, clearing data/cache, enabling/disabling, force-stopping,
    launching, App Info, permissions/dumpsys inspection, and Wireless ADB pairing/connecting.
.PARAMETER InitialScope
    Initial package scope to load: ThirdParty, System, or Both. Defaults to ThirdParty.
.PARAMETER DeviceSerial
    Optional explicit ADB device serial or IP:Port to target instead of prompting/auto-selecting.
.PARAMETER IncludeEmulator
    Includes Android emulators when locating a device.
.PARAMETER AdbOnly
    Skips aapt2.exe label extraction and uses pure ADB package metadata only.
.PARAMETER BypassCache
    Ignores cached common names and re-reads APK badging from the device.
.PARAMETER NoGui
    Runs headlessly without opening the WinForms GUI; supports -ExportCsvPath, -ExportJsonPath,
    and -PassThru.
.PARAMETER ExportCsvPath
    Optional CSV destination path when running with -NoGui.
.PARAMETER ExportJsonPath
    Optional JSON destination path when running with -NoGui.
.PARAMETER PassThru
    Emits package record objects to the PowerShell pipeline when running with -NoGui.
.PARAMETER SelfTestGui
    Launches the WinForms GUI in automated verification mode, checks layout and interactions,
    and exits automatically.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [ValidateSet('ThirdParty', 'System', 'Both')]
    [string]$InitialScope = 'ThirdParty',

    [Parameter(Mandatory = $false)]
    [string]$DeviceSerial,

    [Parameter(Mandatory = $false)]
    [switch]$IncludeEmulator,

    [Parameter(Mandatory = $false)]
    [switch]$AdbOnly,

    [Parameter(Mandatory = $false)]
    [switch]$BypassCache,

    [Parameter(Mandatory = $false)]
    [switch]$NoGui,

    [Parameter(Mandatory = $false)]
    [string]$ExportCsvPath,

    [Parameter(Mandatory = $false)]
    [string]$ExportJsonPath,

    [Parameter(Mandatory = $false)]
    [switch]$PassThru,

    [Parameter(Mandatory = $false)]
    [switch]$SelfTestGui
)

$ErrorActionPreference = 'Stop'

#region Path & Tool Resolution

function Resolve-KKPaths {
    <#
    .SYNOPSIS
        Resolves OneCommander/KK helper scripts, Tools folder executables, default output directory, and cache path.
    #>
    $scriptRoot = $PSScriptRoot
    $candidateUserResources = New-Object 'System.Collections.Generic.List[string]'

    if (-not [string]::IsNullOrWhiteSpace($env:OC_SCRIPTS_DIR)) {
        $parent = Split-Path -Path $env:OC_SCRIPTS_DIR -Parent
        if (-not [string]::IsNullOrWhiteSpace($parent)) {
            [void]$candidateUserResources.Add($parent)
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($scriptRoot)) {
        # Installed path: <UserResources>\Scripts\KK\Android -> up 3 = <UserResources>
        $installedUR = Split-Path -Path (Split-Path -Path (Split-Path -Path $scriptRoot -Parent) -Parent) -Parent
        if (-not [string]::IsNullOrWhiteSpace($installedUR)) {
            [void]$candidateUserResources.Add($installedUR)
        }
    }

    try {
        $ocProc = Get-Process -Name 'OneCommander' -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($ocProc -and -not [string]::IsNullOrWhiteSpace($ocProc.Path)) {
            $ocDir = Split-Path -Path $ocProc.Path -Parent
            [void]$candidateUserResources.Add((Join-Path -Path $ocDir -ChildPath 'UserResources'))
        }
    }
    catch {}

    $repoRoot = $null
    if (-not [string]::IsNullOrWhiteSpace($scriptRoot)) {
        $possibleRepoRoot = Split-Path -Path (Split-Path -Path $scriptRoot -Parent) -Parent
        if (Test-Path -LiteralPath (Join-Path -Path $possibleRepoRoot -ChildPath 'OC') -PathType Container) {
            $repoRoot = $possibleRepoRoot
        }
    }

    # Resolve Get-ADBDevice.ps1
    $adbDeviceScript = $null
    $adbScriptCandidates = New-Object 'System.Collections.Generic.List[string]'
    foreach ($ur in $candidateUserResources) {
        [void]$adbScriptCandidates.Add((Join-Path -Path $ur -ChildPath 'KK\SharedScripts\Get-ADBDevice.ps1'))
    }
    if ($repoRoot) {
        [void]$adbScriptCandidates.Add((Join-Path -Path $repoRoot -ChildPath 'OC\SharedScripts\Get-ADBDevice.ps1'))
    }
    foreach ($cand in $adbScriptCandidates) {
        if (-not [string]::IsNullOrWhiteSpace($cand) -and (Test-Path -LiteralPath $cand -PathType Leaf)) {
            $adbDeviceScript = (Get-Item -LiteralPath $cand).FullName
            break
        }
    }

    # Resolve Tools folders
    $toolsDirs = New-Object 'System.Collections.Generic.List[string]'
    foreach ($ur in $candidateUserResources) {
        $t = Join-Path -Path $ur -ChildPath 'KK\Tools'
        if (Test-Path -LiteralPath $t -PathType Container) {
            [void]$toolsDirs.Add((Get-Item -LiteralPath $t).FullName)
        }
    }
    if ($repoRoot) {
        $repoTools = Join-Path -Path $repoRoot -ChildPath 'OC\Tools'
        if (Test-Path -LiteralPath $repoTools -PathType Container) {
            [void]$toolsDirs.Add((Get-Item -LiteralPath $repoTools).FullName)
        }
    }

    function Find-ToolExecutable {
        param(
            [string[]]$Names,
            [string[]]$SearchDirs,
            [switch]$PreferSearchDirs
        )

        if ($PreferSearchDirs) {
            foreach ($dir in $SearchDirs) {
                foreach ($name in $Names) {
                    $p = Join-Path -Path $dir -ChildPath $name
                    if (Test-Path -LiteralPath $p -PathType Leaf) {
                        return (Get-Item -LiteralPath $p).FullName
                    }
                }
            }
        }

        $cmd = Get-Command -Name $Names -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($cmd) {
            if (-not [string]::IsNullOrWhiteSpace($cmd.Source)) { return $cmd.Source }
            if (-not [string]::IsNullOrWhiteSpace($cmd.Path)) { return $cmd.Path }
        }

        foreach ($dir in $SearchDirs) {
            foreach ($name in $Names) {
                $p = Join-Path -Path $dir -ChildPath $name
                if (Test-Path -LiteralPath $p -PathType Leaf) {
                    return (Get-Item -LiteralPath $p).FullName
                }
            }
        }

        return $null
    }

    $adbExe = Find-ToolExecutable -Names @('adb.exe', 'adb') -SearchDirs $toolsDirs.ToArray()
    $aapt2Exe = Find-ToolExecutable -Names @('aapt2.exe', 'aapt2') -SearchDirs $toolsDirs.ToArray() -PreferSearchDirs

    # Default output directory for dialogs
    $defaultOutputDir = $null
    if (-not [string]::IsNullOrWhiteSpace($env:CURRENT_DIR) -and (Test-Path -LiteralPath $env:CURRENT_DIR -PathType Container)) {
        $defaultOutputDir = (Get-Item -LiteralPath $env:CURRENT_DIR).FullName
    }
    else {
        $downloads = Join-Path -Path ([Environment]::GetFolderPath('UserProfile')) -ChildPath 'Downloads'
        if (Test-Path -LiteralPath $downloads -PathType Container) {
            $defaultOutputDir = $downloads
        }
        else {
            $defaultOutputDir = (Get-Location).Path
        }
    }

    # Cache path: store in UserResources\KK\Export when installed, otherwise in %TEMP% so git repo stays clean
    $isGitRepo = $repoRoot -and (Test-Path -LiteralPath (Join-Path -Path $repoRoot -ChildPath '.git'))
    $cachePath = $null
    if (-not $isGitRepo) {
        foreach ($ur in $candidateUserResources) {
            $exportDir = Join-Path -Path $ur -ChildPath 'KK\Export'
            if (Test-Path -LiteralPath (Join-Path -Path $ur -ChildPath 'KK') -PathType Container) {
                if (-not (Test-Path -LiteralPath $exportDir -PathType Container)) {
                    $null = New-Item -Path $exportDir -ItemType Directory -Force
                }
                $cachePath = Join-Path -Path $exportDir -ChildPath 'AndroidAppLabelCache.json'
                break
            }
        }
    }
    if ([string]::IsNullOrWhiteSpace($cachePath)) {
        $tempDir = Join-Path -Path $env:TEMP -ChildPath 'KK-OneCommanderScripts'
        if (-not (Test-Path -LiteralPath $tempDir -PathType Container)) {
            $null = New-Item -Path $tempDir -ItemType Directory -Force
        }
        $cachePath = Join-Path -Path $tempDir -ChildPath 'AndroidAppLabelCache.json'
    }

    return [PSCustomObject]@{
        GetAdbDeviceScript = $adbDeviceScript
        AdbExe             = $adbExe
        Aapt2Exe           = $aapt2Exe
        ToolsDirs          = @($toolsDirs.ToArray())
        DefaultOutputDir   = $defaultOutputDir
        CacheFilePath      = $cachePath
    }
}

#endregion Path & Tool Resolution

#region Process Execution Helpers

function Format-WindowsArgument {
    <#
    .SYNOPSIS
        Escapes an argument string for Windows CreateProcess command-line parsing.
    #>
    param([string]$Value)

    if ($null -eq $Value -or $Value.Length -eq 0) {
        return '""'
    }
    if ($Value -notmatch '[\s"&|<>^()]') {
        return $Value
    }

    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('"')
    $backslashCount = 0
    foreach ($ch in $Value.ToCharArray()) {
        if ($ch -eq '\') {
            $backslashCount++
        }
        elseif ($ch -eq '"') {
            if ($backslashCount -gt 0) {
                [void]$sb.Append('\', $backslashCount * 2)
                $backslashCount = 0
            }
            [void]$sb.Append('\"')
        }
        else {
            if ($backslashCount -gt 0) {
                [void]$sb.Append('\', $backslashCount)
                $backslashCount = 0
            }
            [void]$sb.Append($ch)
        }
    }
    if ($backslashCount -gt 0) {
        [void]$sb.Append('\', $backslashCount * 2)
    }
    [void]$sb.Append('"')
    return $sb.ToString()
}

function Invoke-ExternalProcess {
    <#
    .SYNOPSIS
        Executes a CLI process with UTF-8 stdout/stderr capture, optional stdin payload, and timeout protection.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$Executable,

        [Parameter(Mandatory = $false)]
        [string[]]$Arguments = @(),

        [Parameter(Mandatory = $false)]
        [int]$TimeoutMs = 30000,

        [Parameter(Mandatory = $false)]
        [string]$StdInText
    )

    $escapedArgs = foreach ($arg in $Arguments) {
        Format-WindowsArgument -Value $arg
    }
    $argString = $escapedArgs -join ' '

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $Executable
    $psi.Arguments = $argString
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
    if ($PSBoundParameters.ContainsKey('StdInText') -and $null -ne $StdInText) {
        $psi.RedirectStandardInput = $true
    }

    $proc = $null
    try {
        $proc = New-Object System.Diagnostics.Process
        $proc.StartInfo = $psi
        [void]$proc.Start()

        $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
        $stderrTask = $proc.StandardError.ReadToEndAsync()

        if ($psi.RedirectStandardInput) {
            $inBytes = [System.Text.Encoding]::UTF8.GetBytes($StdInText)
            $proc.StandardInput.BaseStream.Write($inBytes, 0, $inBytes.Length)
            $proc.StandardInput.BaseStream.Flush()
            $proc.StandardInput.Close()
        }

        if (-not $proc.WaitForExit($TimeoutMs)) {
            try { [void]$proc.Kill() } catch {}
            return [PSCustomObject]@{
                TimedOut = $true
                ExitCode = -1
                StdOut   = ''
                StdErr   = "Timed out after ${TimeoutMs}ms."
            }
        }

        $proc.WaitForExit()
        $stdout = $stdoutTask.GetAwaiter().GetResult()
        $stderr = $stderrTask.GetAwaiter().GetResult()

        return [PSCustomObject]@{
            TimedOut = $false
            ExitCode = $proc.ExitCode
            StdOut   = if ($null -eq $stdout) { '' } else { $stdout }
            StdErr   = if ($null -eq $stderr) { '' } else { $stderr }
        }
    }
    catch {
        return [PSCustomObject]@{
            TimedOut = $false
            ExitCode = -1
            StdOut   = ''
            StdErr   = $_.Exception.Message
        }
    }
    finally {
        if ($null -ne $proc) {
            $proc.Dispose()
        }
    }
}

#endregion Process Execution Helpers

#region Device & Package Discovery Logic

function Resolve-TargetAdbDevice {
    <#
    .SYNOPSIS
        Resolves the target Android device using OC\SharedScripts\Get-ADBDevice.ps1 or direct adb fallback.
    #>
    param(
        [string]$AdbExe,
        [string]$GetAdbDeviceScript,
        [string]$ExplicitSerial,
        [switch]$IncludeEmulator,
        [switch]$NoPrompt
    )

    if (-not [string]::IsNullOrWhiteSpace($ExplicitSerial)) {
        $stateRes = Invoke-ExternalProcess -Executable $AdbExe -Arguments @('-s', $ExplicitSerial, 'get-state') -TimeoutMs 8000
        if (-not $stateRes.TimedOut -and $stateRes.ExitCode -eq 0 -and $stateRes.StdOut.Trim() -eq 'device') {
            $method = if ($ExplicitSerial -match '^emulator-\d+$') { 'Emulator' } elseif ($ExplicitSerial -match ':\d+$') { 'TCPIP' } else { 'USB' }
            return [PSCustomObject]@{
                Serial           = $ExplicitSerial
                ConnectionMethod = $method
                State            = 'device'
                Model            = $null
                AdbPath          = $AdbExe
            }
        }
        return $null
    }

    if (-not [string]::IsNullOrWhiteSpace($GetAdbDeviceScript) -and (Test-Path -LiteralPath $GetAdbDeviceScript -PathType Leaf)) {
        . $GetAdbDeviceScript
        $dev = Get-ADBDevice -AdbPath $AdbExe -AsObject -IncludeEmulator:$IncludeEmulator -NoPrompt:$NoPrompt
        if ($dev) {
            return $dev
        }
    }

    # Direct fallback if Get-ADBDevice.ps1 was absent or returned null
    $devRes = Invoke-ExternalProcess -Executable $AdbExe -Arguments @('devices', '-l') -TimeoutMs 8000
    if ($devRes.ExitCode -eq 0) {
        foreach ($line in ($devRes.StdOut -split '\r?\n')) {
            $trimmed = $line.Trim()
            if ($trimmed -match '^(?<Serial>\S+)\s+device(?:\s+(?<Meta>.*))?$') {
                $serial = $Matches['Serial']
                if (-not $IncludeEmulator -and $serial -match '^emulator-\d+$') { continue }
                $meta = if ($Matches['Meta']) { $Matches['Meta'] } else { '' }
                $model = if ($meta -match '(?:^|\s)model:(?<v>\S+)') { $Matches['v'] } else { $null }
                $method = if ($serial -match '^emulator-\d+$') { 'Emulator' } elseif ($serial -match ':\d+$') { 'TCPIP' } else { 'USB' }
                return [PSCustomObject]@{
                    Serial           = $serial
                    ConnectionMethod = $method
                    State            = 'device'
                    Model            = $model
                    AdbPath          = $AdbExe
                }
            }
        }
    }

    return $null
}

function Get-DeviceMetadataAndUsers {
    <#
    .SYNOPSIS
        Queries device model, Android release, SDK, locale, and multi-user profiles in one ADB call.
    #>
    param(
        [string]$AdbExe,
        [string]$Serial
    )

    $cmd = 'echo "MODEL:$(getprop ro.product.model)"; echo "REL:$(getprop ro.build.version.release)"; echo "SDK:$(getprop ro.build.version.sdk)"; echo "LOC:$(getprop persist.sys.locale)"; echo "LOC2:$(getprop ro.product.locale)"; echo "USERS_BEGIN"; pm list users 2>/dev/null; echo "USERS_END"'
    $res = Invoke-ExternalProcess -Executable $AdbExe -Arguments @('-s', $Serial, 'shell', $cmd) -TimeoutMs 10000

    $model = ''
    $release = ''
    $sdk = ''
    $locale = ''
    $users = New-Object 'System.Collections.Generic.List[object]'
    $inUsers = $false

    if (-not $res.TimedOut -and $res.ExitCode -eq 0) {
        foreach ($rawLine in ($res.StdOut -split '\r?\n')) {
            $line = $rawLine.Trim()
            if ($line.StartsWith('MODEL:')) { $model = $line.Substring(6).Trim() }
            elseif ($line.StartsWith('REL:')) { $release = $line.Substring(4).Trim() }
            elseif ($line.StartsWith('SDK:')) { $sdk = $line.Substring(4).Trim() }
            elseif ($line.StartsWith('LOC:') -and [string]::IsNullOrWhiteSpace($locale)) { $locale = $line.Substring(4).Trim() }
            elseif ($line.StartsWith('LOC2:') -and [string]::IsNullOrWhiteSpace($locale)) { $locale = $line.Substring(5).Trim() }
            elseif ($line -eq 'USERS_BEGIN') { $inUsers = $true }
            elseif ($line -eq 'USERS_END') { $inUsers = $false }
            elseif ($inUsers -and $line -match 'UserInfo\{(?<Id>\d+):(?<Name>[^:}]+)') {
                $uid = [int]$Matches['Id']
                $uname = $Matches['Name'].Trim()
                $display = "User $uid ($uname)"
                $obj = [PSCustomObject]@{
                    Id      = $uid
                    Name    = $uname
                    Display = $display
                }
                [void]($obj | Add-Member -MemberType ScriptMethod -Name 'ToString' -Value { return $this.Display } -Force)
                [void]$users.Add($obj)
            }
        }
    }

    if ($users.Count -eq 0) {
        $defaultUser = [PSCustomObject]@{ Id = 0; Name = 'Owner'; Display = 'User 0 (Owner)' }
        [void]($defaultUser | Add-Member -MemberType ScriptMethod -Name 'ToString' -Value { return $this.Display } -Force)
        [void]$users.Add($defaultUser)
    }

    if ([string]::IsNullOrWhiteSpace($locale)) {
        $locale = 'en-US'
    }

    return [PSCustomObject]@{
        Model   = $model
        Release = $release
        Sdk     = $sdk
        Locale  = $locale
        Users   = @($users.ToArray())
    }
}

function Get-FriendlyInstallerName {
    param(
        [string]$Installer,
        [string]$PackageType
    )

    if ([string]::IsNullOrWhiteSpace($Installer) -or $Installer -eq 'null') {
        if ($PackageType -eq 'System') { return 'System ROM' }
        return 'Sideloaded / ADB'
    }

    switch ($Installer.Trim().ToLowerInvariant()) {
        'com.android.vending' { return 'Google Play Store' }
        'org.fdroid.fdroid' { return 'F-Droid' }
        'com.looker.droidify' { return 'Droid-ify (F-Droid)' }
        'nya.kitsunyan.foxydroid' { return 'Foxy Droid (F-Droid)' }
        'com.aurora.store' { return 'Aurora Store' }
        'com.amazon.venezia' { return 'Amazon Appstore' }
        'com.sec.android.app.samsungapps' { return 'Galaxy Store' }
        'com.google.android.packageinstaller' { return 'Package Installer (Sideload)' }
        'com.android.packageinstaller' { return 'Package Installer (Sideload)' }
        default { return $Installer.Trim() }
    }
}

function ConvertFrom-PmPackageLine {
    <#
    .SYNOPSIS
        Parses a line from `pm list packages -f [-i] [-U] [--show-versioncode]`, handling base64 `==` in modern paths.
    #>
    param([string]$Line)

    $trimmed = $Line.Trim()
    if (-not $trimmed.StartsWith('package:')) {
        return $null
    }

    $rest = $trimmed.Substring(8)
    $verCode = ''
    $installer = ''
    $uid = ''

    if ($rest -match '^(?<Body>.+?)(?:\s+versionCode:(?<VC>\S+))?(?:\s+installer=(?<Inst>\S+))?(?:\s+uid:(?<Uid>\S+))?\s*$') {
        $body = $Matches['Body']
        if ($Matches['VC']) { $verCode = $Matches['VC'] }
        if ($Matches['Inst']) { $installer = $Matches['Inst'] }
        if ($Matches['Uid']) { $uid = $Matches['Uid'] }
    }
    else {
        $body = $rest
    }

    $lastEq = $body.LastIndexOf('=')
    if ($lastEq -gt 0) {
        $apkPath = $body.Substring(0, $lastEq)
        $pkgName = $body.Substring($lastEq + 1).Trim()
    }
    else {
        $apkPath = ''
        $pkgName = $body.Trim()
    }

    if ([string]::IsNullOrWhiteSpace($pkgName)) {
        return $null
    }

    return [PSCustomObject]@{
        PackageName = $pkgName
        ApkPath     = $apkPath
        VersionCode = $verCode
        Installer   = if ($installer -eq 'null') { '' } else { $installer }
        Uid         = $uid
    }
}

function Invoke-PmListPackagesWithFallback {
    param(
        [string]$AdbExe,
        [string]$Serial,
        [int]$UserId,
        [string]$TypeFlag,
        [switch]$IncludeUninstalled
    )

    $extra = if ($IncludeUninstalled) { '-u ' } else { '' }
    $attempts = @(
        "pm list packages --user $UserId $TypeFlag ${extra}-f -i -U --show-versioncode",
        "pm list packages --user $UserId $TypeFlag ${extra}-f -i",
        "pm list packages $TypeFlag ${extra}-f"
    )

    foreach ($cmd in $attempts) {
        $res = Invoke-ExternalProcess -Executable $AdbExe -Arguments @('-s', $Serial, 'shell', $cmd) -TimeoutMs 20000
        $combined = "$($res.StdOut)`n$($res.StdErr)"
        if (-not $res.TimedOut -and $res.ExitCode -eq 0 -and $combined -notmatch '(?i)Unknown option|Error:\s*Unknown') {
            return @($res.StdOut -split '\r?\n' | Where-Object { $_ -match '^package:' })
        }
    }

    return @()
}

function Get-AdbRawPackageRecords {
    <#
    .SYNOPSIS
        Enumerates installed (and optionally uninstalled) packages via ADB, including disabled states and APK sizes.
    #>
    param(
        [string]$AdbExe,
        [string]$Serial,
        [int]$UserId = 0,
        [ValidateSet('ThirdParty', 'System', 'Both')]
        [string]$Scope = 'ThirdParty',
        [switch]$IncludeUninstalled
    )

    $disabledSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $disRes = Invoke-ExternalProcess -Executable $AdbExe -Arguments @('-s', $Serial, 'shell', "pm list packages --user $UserId -d") -TimeoutMs 12000
    if ($disRes.ExitCode -ne 0) {
        $disRes = Invoke-ExternalProcess -Executable $AdbExe -Arguments @('-s', $Serial, 'shell', 'pm list packages -d') -TimeoutMs 12000
    }
    foreach ($dLine in ($disRes.StdOut -split '\r?\n')) {
        if ($dLine.Trim() -match '^package:(\S+)') {
            [void]$disabledSet.Add($Matches[1])
        }
    }

    $partitions = switch ($Scope) {
        'ThirdParty' { @(@{ Flag = '-3'; Type = 'ThirdParty' }) }
        'System' { @(@{ Flag = '-s'; Type = 'System' }) }
        'Both' { @(@{ Flag = '-s'; Type = 'System' }, @{ Flag = '-3'; Type = 'ThirdParty' }) }
    }

    $byPackage = @{}

    foreach ($part in $partitions) {
        $activeLines = Invoke-PmListPackagesWithFallback -AdbExe $AdbExe -Serial $Serial -UserId $UserId -TypeFlag $part.Flag
        foreach ($line in $activeLines) {
            $parsed = ConvertFrom-PmPackageLine -Line $line
            if ($null -eq $parsed) { continue }
            $state = if ($disabledSet.Contains($parsed.PackageName)) { 'Disabled' } else { 'Enabled' }
            $byPackage[$parsed.PackageName] = [PSCustomObject]@{
                PackageName = $parsed.PackageName
                ApkPath     = $parsed.ApkPath
                PackageType = $part.Type
                State       = $state
                VersionCode = $parsed.VersionCode
                Installer   = $parsed.Installer
                Uid         = $parsed.Uid
            }
        }

        if ($IncludeUninstalled) {
            $allLines = Invoke-PmListPackagesWithFallback -AdbExe $AdbExe -Serial $Serial -UserId $UserId -TypeFlag $part.Flag -IncludeUninstalled
            foreach ($line in $allLines) {
                $parsed = ConvertFrom-PmPackageLine -Line $line
                if ($null -eq $parsed) { continue }
                if (-not $byPackage.ContainsKey($parsed.PackageName)) {
                    $byPackage[$parsed.PackageName] = [PSCustomObject]@{
                        PackageName = $parsed.PackageName
                        ApkPath     = $parsed.ApkPath
                        PackageType = $part.Type
                        State       = 'Uninstalled'
                        VersionCode = $parsed.VersionCode
                        Installer   = $parsed.Installer
                        Uid         = $parsed.Uid
                    }
                }
            }
        }
    }

    # Batch stat APK sizes and mtimes in one ADB shell call for cache keys and size reporting
    $apkStats = @{}
    $uniquePaths = @(
        $byPackage.Values |
        Where-Object { -not [string]::IsNullOrWhiteSpace($_.ApkPath) } |
        Select-Object -ExpandProperty ApkPath -Unique
    )
    if ($uniquePaths.Count -gt 0) {
        $stdinPayload = ($uniquePaths -join "`n") + "`n"
        $statRes = Invoke-ExternalProcess `
            -Executable $AdbExe `
            -Arguments @('-s', $Serial, 'shell', "tr '\n' '\0' | xargs -0 stat -c '%n|%s|%Y' 2>/dev/null") `
            -TimeoutMs 20000 `
            -StdInText $stdinPayload

        if (-not $statRes.TimedOut -and -not [string]::IsNullOrWhiteSpace($statRes.StdOut)) {
            foreach ($sLine in ($statRes.StdOut -split '\r?\n')) {
                if ($sLine -match '^(?<Path>.+)\|(?<Size>\d+)\|(?<Mtime>\d+)\s*$') {
                    $apkStats[$Matches['Path']] = [PSCustomObject]@{
                        SizeBytes = [long]$Matches['Size']
                        Mtime     = $Matches['Mtime']
                    }
                }
            }
        }
    }

    $records = New-Object 'System.Collections.Generic.List[object]'
    foreach ($entry in $byPackage.Values) {
        $sizeBytes = [long]0
        $mtime = '0'
        if (-not [string]::IsNullOrWhiteSpace($entry.ApkPath) -and $apkStats.ContainsKey($entry.ApkPath)) {
            $sizeBytes = $apkStats[$entry.ApkPath].SizeBytes
            $mtime = $apkStats[$entry.ApkPath].Mtime
        }
        $cacheKey = "$($entry.PackageName)|$($entry.ApkPath)|$sizeBytes|$mtime"

        [void]$records.Add([PSCustomObject]@{
            PackageName      = $entry.PackageName
            BaseApkPath      = $entry.ApkPath
            PackageType      = $entry.PackageType
            State            = $entry.State
            VersionCode      = $entry.VersionCode
            Installer        = $entry.Installer
            InstallerDisplay = (Get-FriendlyInstallerName -Installer $entry.Installer -PackageType $entry.PackageType)
            Uid              = $entry.Uid
            BaseApkSizeBytes = $sizeBytes
            BaseApkSizeMB    = [Math]::Round(($sizeBytes / 1MB), 2)
            ApkMtimeEpoch    = $mtime
            CacheKey         = $cacheKey
        })
    }

    return @($records.ToArray())
}

function Add-PackageToStringMethod {
    param([PSCustomObject]$PackageObject)

    $toStringScript = {
        $name = if ([string]::IsNullOrWhiteSpace($this.CommonName)) { $this.PackageName } else { $this.CommonName }
        $shortName = if ($name.Length -gt 32) { $name.Substring(0, 29) + '...' } else { $name }
        $shortPkg = if ($this.PackageName.Length -gt 40) { $this.PackageName.Substring(0, 37) + '...' } else { $this.PackageName }
        $typeTag = if ($this.PackageType -eq 'System') { 'System' } else { '3rd-Party' }
        $verTag = if (-not [string]::IsNullOrWhiteSpace($this.VersionName)) { " | v$($this.VersionName)" } else { '' }
        $stateTag = if ($this.State -ne 'Enabled') { " | $($this.State.ToUpperInvariant())" } else { '' }
        return ('{0,-32}  |  {1,-40}  [{2}{3}{4}]' -f $shortName, $shortPkg, $typeTag, $verTag, $stateTag)
    }

    [void]($PackageObject | Add-Member -MemberType ScriptMethod -Name 'ToString' -Value $toStringScript -Force)
    return $PackageObject
}

function New-ResolvedPackageObject {
    param(
        [PSCustomObject]$RawRecord,
        [string]$CommonName,
        [string]$VersionName,
        [string]$VersionCode,
        [string]$MinSdk,
        [string]$TargetSdk,
        [string]$LaunchableActivity,
        [string]$LabelSource
    )

    $finalCommon = if ([string]::IsNullOrWhiteSpace($CommonName)) { $RawRecord.PackageName } else { $CommonName }
    $finalVerCode = if (-not [string]::IsNullOrWhiteSpace($VersionCode)) { $VersionCode } else { $RawRecord.VersionCode }

    $obj = [PSCustomObject]@{
        CommonName         = $finalCommon
        PackageName        = $RawRecord.PackageName
        PackageType        = $RawRecord.PackageType
        State              = $RawRecord.State
        VersionName        = $VersionName
        VersionCode        = $finalVerCode
        BaseApkSizeMB      = $RawRecord.BaseApkSizeMB
        BaseApkSizeBytes   = $RawRecord.BaseApkSizeBytes
        Installer          = $RawRecord.Installer
        InstallerDisplay   = $RawRecord.InstallerDisplay
        MinSdk             = $MinSdk
        TargetSdk          = $TargetSdk
        Uid                = $RawRecord.Uid
        LaunchableActivity = $LaunchableActivity
        IsLaunchable       = (-not [string]::IsNullOrWhiteSpace($LaunchableActivity))
        BaseApkPath        = $RawRecord.BaseApkPath
        LabelSource        = $LabelSource
        CacheKey           = $RawRecord.CacheKey
    }

    return (Add-PackageToStringMethod -PackageObject $obj)
}

function Import-LabelCache {
    param([string]$CacheFilePath)

    $cache = @{}
    if ([string]::IsNullOrWhiteSpace($CacheFilePath) -or -not (Test-Path -LiteralPath $CacheFilePath -PathType Leaf)) {
        return $cache
    }

    try {
        $raw = Get-Content -LiteralPath $CacheFilePath -Raw -Encoding UTF8
        if ([string]::IsNullOrWhiteSpace($raw)) { return $cache }
        $parsed = $raw | ConvertFrom-Json
        if ($null -ne $parsed) {
            foreach ($prop in $parsed.PSObject.Properties) {
                $cache[$prop.Name] = $prop.Value
            }
        }
    }
    catch {}

    return $cache
}

function Save-LabelCache {
    param(
        [string]$CacheFilePath,
        [hashtable]$Cache
    )

    if ([string]::IsNullOrWhiteSpace($CacheFilePath)) { return }
    try {
        $dir = Split-Path -Path $CacheFilePath -Parent
        if (-not [string]::IsNullOrWhiteSpace($dir) -and -not (Test-Path -LiteralPath $dir -PathType Container)) {
            $null = New-Item -Path $dir -ItemType Directory -Force
        }
        $Cache | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $CacheFilePath -Encoding UTF8
    }
    catch {}
}

$Script:Aapt2WorkerScript = {
    param(
        [PSCustomObject]$RawRecord,
        [string]$AdbExe,
        [string]$Aapt2Exe,
        [string]$Serial,
        [string]$DeviceLocale,
        [System.Collections.Concurrent.ConcurrentQueue[object]]$ResultQueue,
        [hashtable]$SyncState
    )

    if ($SyncState.Cancel) {
        return
    }

    try {
        Add-Type -AssemblyName System.IO.Compression -ErrorAction SilentlyContinue
        Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction SilentlyContinue
    }
    catch {}

    function Invoke-WorkerProc {
        param(
            [string]$Exe,
            [string]$ArgString,
            [int]$TimeoutMs,
            [switch]$BinaryStdOut
        )

        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $Exe
        $psi.Arguments = $ArgString
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        if (-not $BinaryStdOut) {
            $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
        }
        $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8

        $proc = $null
        try {
            $proc = New-Object System.Diagnostics.Process
            $proc.StartInfo = $psi
            [void]$proc.Start()

            if ($BinaryStdOut) {
                $ms = New-Object System.IO.MemoryStream
                $copyTask = $proc.StandardOutput.BaseStream.CopyToAsync($ms)
                $errTask = $proc.StandardError.ReadToEndAsync()
                if (-not $proc.WaitForExit($TimeoutMs)) {
                    try { [void]$proc.Kill() } catch {}
                    $ms.Dispose()
                    return [PSCustomObject]@{ ExitCode = -1; Bytes = [byte[]]@(); StdOut = ''; StdErr = 'Timeout' }
                }
                $proc.WaitForExit()
                $null = $copyTask.GetAwaiter().GetResult()
                $err = $errTask.GetAwaiter().GetResult()
                $bytes = $ms.ToArray()
                $ms.Dispose()
                return [PSCustomObject]@{ ExitCode = $proc.ExitCode; Bytes = $bytes; StdOut = ''; StdErr = $err }
            }
            else {
                $outTask = $proc.StandardOutput.ReadToEndAsync()
                $errTask = $proc.StandardError.ReadToEndAsync()
                if (-not $proc.WaitForExit($TimeoutMs)) {
                    try { [void]$proc.Kill() } catch {}
                    return [PSCustomObject]@{ ExitCode = -1; Bytes = [byte[]]@(); StdOut = ''; StdErr = 'Timeout' }
                }
                $proc.WaitForExit()
                return [PSCustomObject]@{
                    ExitCode = $proc.ExitCode
                    Bytes    = [byte[]]@()
                    StdOut   = $outTask.GetAwaiter().GetResult()
                    StdErr   = $errTask.GetAwaiter().GetResult()
                }
            }
        }
        catch {
            return [PSCustomObject]@{ ExitCode = -1; Bytes = [byte[]]@(); StdOut = ''; StdErr = $_.Exception.Message }
        }
        finally {
            if ($null -ne $proc) { $proc.Dispose() }
        }
    }

    function Format-WorkerArg {
        param([string]$Val)
        if ($null -eq $Val -or $Val.Length -eq 0) { return '""' }
        if ($Val -notmatch '[\s"&|<>^()]') { return $Val }
        return '"' + ($Val -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1') + '"'
    }

    function Parse-Aapt2Dump {
        param(
            [string]$DumpText,
            [string]$FallbackPkg,
            [string]$TargetLocale
        )

        $verName = ''
        $verCode = ''
        $minSdk = ''
        $targetSdk = ''
        $launchAct = ''
        $launchLabel = ''
        $defaultLabel = $null
        $labelsByLoc = @{}

        foreach ($rawLine in ($DumpText -split '\r?\n')) {
            $line = $rawLine.Trim()
            if ($line -match "^package:\s+name='[^']*'\s+versionCode='(?<VC>[^']*)'\s+versionName='(?<VN>[^']*)'") {
                $verCode = $Matches['VC']
                $verName = $Matches['VN']
            }
            elseif ($line -match "^sdkVersion:'(?<Min>[^']*)'") {
                $minSdk = $Matches['Min']
            }
            elseif ($line -match "^targetSdkVersion:'(?<Tgt>[^']*)'") {
                $targetSdk = $Matches['Tgt']
            }
            elseif ($line -match "^launchable-activity:\s+name='(?<Act>[^']*)'(?:\s+label='(?<Lbl>(?:\\.|[^'])*)')?") {
                if ([string]::IsNullOrWhiteSpace($launchAct)) {
                    $launchAct = $Matches['Act']
                    if ($Matches['Lbl']) {
                        $launchLabel = ($Matches['Lbl'] -replace "\\'", "'" -replace '\\\\', '\')
                    }
                }
            }
            elseif ($line -match "^application-label:'(?<Val>(?:\\.|[^'])*)'$") {
                $defaultLabel = ($Matches['Val'] -replace "\\'", "'" -replace '\\\\', '\')
            }
            elseif ($line -match "^application-label-(?<Loc>[A-Za-z0-9_-]+):'(?<Val>(?:\\.|[^'])*)'$") {
                $locKey = $Matches['Loc']
                $locVal = ($Matches['Val'] -replace "\\'", "'" -replace '\\\\', '\')
                if (-not [string]::IsNullOrWhiteSpace($locVal) -and -not $labelsByLoc.ContainsKey($locKey)) {
                    $labelsByLoc[$locKey] = $locVal
                }
            }
        }

        $chosen = $null
        $normLocale = if ($TargetLocale) { $TargetLocale.Replace('_', '-') } else { '' }
        $langOnly = if ($normLocale -match '^([A-Za-z]+)') { $Matches[1] } else { '' }

        if (-not [string]::IsNullOrWhiteSpace($normLocale) -and $labelsByLoc.ContainsKey($normLocale)) {
            $chosen = $labelsByLoc[$normLocale]
        }
        elseif (-not [string]::IsNullOrWhiteSpace($langOnly) -and $labelsByLoc.ContainsKey($langOnly)) {
            $chosen = $labelsByLoc[$langOnly]
        }
        elseif (-not [string]::IsNullOrWhiteSpace($defaultLabel)) {
            $chosen = $defaultLabel
        }
        else {
            foreach ($fallbackLoc in @('en-US', 'en', 'en-GB')) {
                if ($labelsByLoc.ContainsKey($fallbackLoc)) {
                    $chosen = $labelsByLoc[$fallbackLoc]
                    break
                }
            }
        }

        if ([string]::IsNullOrWhiteSpace($chosen) -and -not [string]::IsNullOrWhiteSpace($launchLabel)) {
            $chosen = $launchLabel
        }
        if ([string]::IsNullOrWhiteSpace($chosen) -and $labelsByLoc.Count -gt 0) {
            $chosen = @($labelsByLoc.Values)[0]
        }
        if ([string]::IsNullOrWhiteSpace($chosen)) {
            $chosen = $FallbackPkg
        }

        return [PSCustomObject]@{
            HasPackageLine     = (-not [string]::IsNullOrWhiteSpace($verCode) -or -not [string]::IsNullOrWhiteSpace($defaultLabel) -or $labelsByLoc.Count -gt 0)
            CommonName         = $chosen
            VersionName        = $verName
            VersionCode        = $verCode
            MinSdk             = $minSdk
            TargetSdk          = $targetSdk
            LaunchableActivity = $launchAct
        }
    }

    $apkPath = $RawRecord.BaseApkPath
    $parsed = $null
    $labelSource = 'ADB-Only'

    if (-not [string]::IsNullOrWhiteSpace($apkPath) -and -not [string]::IsNullOrWhiteSpace($Aapt2Exe)) {
        $escapedApk = $apkPath.Replace("'", "'\''")
        $remoteCmd = "printf 'M_BEGIN\n'; unzip -p '$escapedApk' AndroidManifest.xml 2>/dev/null | base64 2>/dev/null; printf '\nM_END\n'; unzip -p '$escapedApk' resources.arsc 2>/dev/null | gzip -1"
        $argStr = (Format-WorkerArg '-s') + ' ' + (Format-WorkerArg $Serial) + ' ' + (Format-WorkerArg 'exec-out') + ' ' + (Format-WorkerArg $remoteCmd)

        $streamRes = Invoke-WorkerProc -Exe $AdbExe -ArgString $argStr -TimeoutMs 30000 -BinaryStdOut
        $bytes = $streamRes.Bytes
        $latin1 = [System.Text.Encoding]::GetEncoding('ISO-8859-1')
        $rawStr = if ($bytes.Length -gt 16) { $latin1.GetString($bytes) } else { '' }
        $endIdx = if ($rawStr.StartsWith("M_BEGIN`n", [System.StringComparison]::Ordinal)) {
            $rawStr.IndexOf("`nM_END`n", 8, [System.StringComparison]::Ordinal)
        } else { -1 }

        $tmpMiniZip = $null
        if ($endIdx -gt 8) {
            $b64Text = $rawStr.Substring(8, $endIdx - 8)
            $gzStart = $endIdx + 7
            if (-not [string]::IsNullOrWhiteSpace($b64Text)) {
                try {
                    $manifestBytes = [Convert]::FromBase64String($b64Text)
                    $arscBytes = [byte[]]@()
                    if ($bytes.Length -gt $gzStart) {
                        try {
                            $gzIn = [System.IO.MemoryStream]::new($bytes, $gzStart, ($bytes.Length - $gzStart), $false)
                            $gz = New-Object System.IO.Compression.GZipStream($gzIn, [System.IO.Compression.CompressionMode]::Decompress)
                            $arscOut = New-Object System.IO.MemoryStream
                            $gz.CopyTo($arscOut)
                            $gz.Dispose()
                            $gzIn.Dispose()
                            $arscBytes = $arscOut.ToArray()
                            $arscOut.Dispose()
                        }
                        catch {}
                    }

                    if ($manifestBytes.Length -gt 0) {
                        $tmpMiniZip = Join-Path -Path $env:TEMP -ChildPath ('kk_mini_' + [guid]::NewGuid().ToString('N') + '.apk')
                        $fs = [System.IO.File]::Create($tmpMiniZip)
                        $za = New-Object System.IO.Compression.ZipArchive($fs, [System.IO.Compression.ZipArchiveMode]::Create)
                        $e1 = $za.CreateEntry('AndroidManifest.xml', [System.IO.Compression.CompressionLevel]::NoCompression)
                        $s1 = $e1.Open(); $s1.Write($manifestBytes, 0, $manifestBytes.Length); $s1.Close()
                        if ($arscBytes.Length -gt 0) {
                            $e2 = $za.CreateEntry('resources.arsc', [System.IO.Compression.CompressionLevel]::NoCompression)
                            $s2 = $e2.Open(); $s2.Write($arscBytes, 0, $arscBytes.Length); $s2.Close()
                        }
                        $za.Dispose()
                        $fs.Close()

                        $aaptRes = Invoke-WorkerProc -Exe $Aapt2Exe -ArgString ("dump badging " + (Format-WorkerArg $tmpMiniZip)) -TimeoutMs 60000
                        if ($aaptRes.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($aaptRes.StdOut)) {
                            $candidate = Parse-Aapt2Dump -DumpText $aaptRes.StdOut -FallbackPkg $RawRecord.PackageName -TargetLocale $DeviceLocale
                            if ($candidate.HasPackageLine) {
                                $parsed = $candidate
                                $labelSource = 'AAPT2 (Stream)'
                            }
                        }
                    }
                }
                catch {}
                finally {
                    if ($tmpMiniZip -and (Test-Path -LiteralPath $tmpMiniZip)) {
                        Remove-Item -LiteralPath $tmpMiniZip -Force -ErrorAction SilentlyContinue
                    }
                }
            }
        }

        # Fallback: full adb pull -> aapt2 dump badging
        if (($null -eq $parsed -or -not $parsed.HasPackageLine) -and -not $SyncState.Cancel) {
            $tmpFullApk = Join-Path -Path $env:TEMP -ChildPath ('kk_full_' + [guid]::NewGuid().ToString('N') + '.apk')
            try {
                $pullArgs = (Format-WorkerArg '-s') + ' ' + (Format-WorkerArg $Serial) + ' pull ' + (Format-WorkerArg $apkPath) + ' ' + (Format-WorkerArg $tmpFullApk)
                $pullRes = Invoke-WorkerProc -Exe $AdbExe -ArgString $pullArgs -TimeoutMs 35000
                if ($pullRes.ExitCode -eq 0 -and (Test-Path -LiteralPath $tmpFullApk -PathType Leaf)) {
                    $aaptFull = Invoke-WorkerProc -Exe $Aapt2Exe -ArgString ("dump badging " + (Format-WorkerArg $tmpFullApk)) -TimeoutMs 45000
                    if ($aaptFull.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($aaptFull.StdOut)) {
                        $candidateFull = Parse-Aapt2Dump -DumpText $aaptFull.StdOut -FallbackPkg $RawRecord.PackageName -TargetLocale $DeviceLocale
                        if ($candidateFull.HasPackageLine) {
                            $parsed = $candidateFull
                            $labelSource = 'AAPT2 (Full Pull)'
                        }
                    }
                }
            }
            catch {}
            finally {
                if (Test-Path -LiteralPath $tmpFullApk) {
                    Remove-Item -LiteralPath $tmpFullApk -Force -ErrorAction SilentlyContinue
                }
            }
        }
    }

    if ($null -eq $parsed) {
        $parsed = [PSCustomObject]@{
            CommonName         = $RawRecord.PackageName
            VersionName        = ''
            VersionCode        = $RawRecord.VersionCode
            MinSdk             = ''
            TargetSdk          = ''
            LaunchableActivity = ''
        }
        $labelSource = if ($RawRecord.State -eq 'Uninstalled') { 'ADB (Uninstalled)' } else { 'ADB-Only Fallback' }
    }

    $ResultQueue.Enqueue([PSCustomObject]@{
        RawRecord          = $RawRecord
        CommonName         = $parsed.CommonName
        VersionName        = $parsed.VersionName
        VersionCode        = $parsed.VersionCode
        MinSdk             = $parsed.MinSdk
        TargetSdk          = $parsed.TargetSdk
        LaunchableActivity = $parsed.LaunchableActivity
        LabelSource        = $labelSource
    })
}

function Resolve-PackagesSynchronously {
    <#
    .SYNOPSIS
        Headless synchronous resolver for -NoGui mode, sharing the exact same RunspacePool & cache pipeline.
    #>
    param(
        [object[]]$RawRecords,
        [string]$AdbExe,
        [string]$Aapt2Exe,
        [string]$Serial,
        [string]$DeviceLocale,
        [string]$CacheFilePath,
        [switch]$UseAdbOnly,
        [switch]$NoCache
    )

    $cache = Import-LabelCache -CacheFilePath $CacheFilePath
    $resolved = New-Object 'System.Collections.Generic.List[object]'
    $uncached = New-Object 'System.Collections.Generic.List[object]'

    foreach ($rec in $RawRecords) {
        if (-not $NoCache -and $cache.ContainsKey($rec.CacheKey)) {
            $c = $cache[$rec.CacheKey]
            [void]$resolved.Add((New-ResolvedPackageObject `
                -RawRecord $rec `
                -CommonName $c.CommonName `
                -VersionName $c.VersionName `
                -VersionCode $c.VersionCode `
                -MinSdk $c.MinSdk `
                -TargetSdk $c.TargetSdk `
                -LaunchableActivity $c.LaunchableActivity `
                -LabelSource 'Cache'))
        }
        elseif ($UseAdbOnly -or [string]::IsNullOrWhiteSpace($Aapt2Exe) -or [string]::IsNullOrWhiteSpace($rec.BaseApkPath)) {
            [void]$resolved.Add((New-ResolvedPackageObject `
                -RawRecord $rec `
                -CommonName $rec.PackageName `
                -VersionName '' `
                -VersionCode $rec.VersionCode `
                -MinSdk '' `
                -TargetSdk '' `
                -LaunchableActivity '' `
                -LabelSource 'ADB-Only'))
        }
        else {
            [void]$uncached.Add($rec)
        }
    }

    if ($uncached.Count -gt 0) {
        $queue = New-Object 'System.Collections.Concurrent.ConcurrentQueue[object]'
        $syncState = [hashtable]::Synchronized(@{ Cancel = $false })
        $pool = [runspacefactory]::CreateRunspacePool(1, 6)
        $pool.Open()
        $handles = New-Object 'System.Collections.Generic.List[object]'

        try {
            foreach ($rec in $uncached) {
                $ps = [powershell]::Create().AddScript($Script:Aapt2WorkerScript)
                [void]$ps.AddArgument($rec).AddArgument($AdbExe).AddArgument($Aapt2Exe).AddArgument($Serial).AddArgument($DeviceLocale).AddArgument($queue).AddArgument($syncState)
                $ps.RunspacePool = $pool
                [void]$handles.Add([PSCustomObject]@{ PS = $ps; Async = $ps.BeginInvoke() })
            }

            foreach ($h in $handles) {
                $null = $h.PS.EndInvoke($h.Async)
                $h.PS.Dispose()
            }

            $item = $null
            while ($queue.TryDequeue([ref]$item)) {
                $pkgObj = New-ResolvedPackageObject `
                    -RawRecord $item.RawRecord `
                    -CommonName $item.CommonName `
                    -VersionName $item.VersionName `
                    -VersionCode $item.VersionCode `
                    -MinSdk $item.MinSdk `
                    -TargetSdk $item.TargetSdk `
                    -LaunchableActivity $item.LaunchableActivity `
                    -LabelSource $item.LabelSource
                [void]$resolved.Add($pkgObj)

                if ($item.LabelSource -like 'AAPT2*') {
                    $cache[$item.RawRecord.CacheKey] = [PSCustomObject]@{
                        CommonName         = $item.CommonName
                        VersionName        = $item.VersionName
                        VersionCode        = $item.VersionCode
                        MinSdk             = $item.MinSdk
                        TargetSdk          = $item.TargetSdk
                        LaunchableActivity = $item.LaunchableActivity
                    }
                }
            }

            if (-not $UseAdbOnly) {
                Save-LabelCache -CacheFilePath $CacheFilePath -Cache $cache
            }
        }
        finally {
            $pool.Close()
            $pool.Dispose()
        }
    }

    return @($resolved.ToArray() | Sort-Object -Property CommonName, PackageName)
}

function Get-ExportProjectedObjects {
    param([object[]]$Packages)

    return @(
        $Packages | Select-Object `
            CommonName,
            PackageName,
            PackageType,
            State,
            VersionName,
            VersionCode,
            BaseApkSizeMB,
            BaseApkSizeBytes,
            InstallerDisplay,
            Installer,
            MinSdk,
            TargetSdk,
            Uid,
            IsLaunchable,
            LaunchableActivity,
            BaseApkPath,
            LabelSource
    )
}

function Export-PackagesToCsv {
    param(
        [object[]]$Packages,
        [string]$FilePath
    )

    $csvParams = @{
        LiteralPath = $FilePath
        Encoding    = 'UTF8'
    }
    if ($PSVersionTable.PSVersion.Major -lt 6) {
        $csvParams['NoTypeInformation'] = $true
    }
    Get-ExportProjectedObjects -Packages $Packages | Export-Csv @csvParams
}

#endregion Device & Package Discovery Logic

#region Bootstrap & Headless (-NoGui) Mode

$Paths = Resolve-KKPaths
if ([string]::IsNullOrWhiteSpace($Paths.AdbExe)) {
    $msg = 'adb.exe was not found on PATH or in OneCommander KK\Tools. Please run Update-Tools.ps1 or Install.ps1 first.'
    if ($NoGui) {
        throw $msg
    }
    Add-Type -AssemblyName System.Windows.Forms
    [void][System.Windows.Forms.MessageBox]::Show($msg, 'ADB Not Found', 'OK', 'Error')
    exit 1
}

$InitialDevice = Resolve-TargetAdbDevice `
    -AdbExe $Paths.AdbExe `
    -GetAdbDeviceScript $Paths.GetAdbDeviceScript `
    -ExplicitSerial $DeviceSerial `
    -IncludeEmulator:$IncludeEmulator `
    -NoPrompt:($NoGui -or $SelfTestGui)

if ($null -eq $InitialDevice) {
    $msg = 'No authorized Android device was detected over USB or Wireless ADB. Connect a device with USB Debugging (or Wireless Debugging) enabled and retry.'
    if ($NoGui -or $SelfTestGui) {
        throw $msg
    }
    Add-Type -AssemblyName System.Windows.Forms
    [void][System.Windows.Forms.MessageBox]::Show($msg, 'No Android Device Connected', 'OK', 'Warning')
    exit 1
}

if ($NoGui) {
    $meta = Get-DeviceMetadataAndUsers -AdbExe $Paths.AdbExe -Serial $InitialDevice.Serial
    $rawRecords = Get-AdbRawPackageRecords `
        -AdbExe $Paths.AdbExe `
        -Serial $InitialDevice.Serial `
        -UserId $meta.Users[0].Id `
        -Scope $InitialScope

    $results = Resolve-PackagesSynchronously `
        -RawRecords $rawRecords `
        -AdbExe $Paths.AdbExe `
        -Aapt2Exe $Paths.Aapt2Exe `
        -Serial $InitialDevice.Serial `
        -DeviceLocale $meta.Locale `
        -CacheFilePath $Paths.CacheFilePath `
        -UseAdbOnly:$AdbOnly `
        -NoCache:$BypassCache

    $projected = Get-ExportProjectedObjects -Packages $results

    if (-not [string]::IsNullOrWhiteSpace($ExportCsvPath)) {
        $csvDir = Split-Path -Path $ExportCsvPath -Parent
        if (-not [string]::IsNullOrWhiteSpace($csvDir) -and -not (Test-Path -LiteralPath $csvDir)) {
            $null = New-Item -Path $csvDir -ItemType Directory -Force
        }
        Export-PackagesToCsv -Packages $results -FilePath $ExportCsvPath
    }

    if (-not [string]::IsNullOrWhiteSpace($ExportJsonPath)) {
        $jsonDir = Split-Path -Path $ExportJsonPath -Parent
        if (-not [string]::IsNullOrWhiteSpace($jsonDir) -and -not (Test-Path -LiteralPath $jsonDir)) {
            $null = New-Item -Path $jsonDir -ItemType Directory -Force
        }
        $projected | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $ExportJsonPath -Encoding UTF8
    }

    if ($PassThru) {
        $results
    }
    elseif ([string]::IsNullOrWhiteSpace($ExportCsvPath) -and [string]::IsNullOrWhiteSpace($ExportJsonPath)) {
        $results | Select-Object CommonName, PackageName, PackageType, State, VersionName, BaseApkSizeMB, InstallerDisplay
    }
    exit 0
}

#endregion Bootstrap & Headless (-NoGui) Mode

#region WinForms GUI

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

# Dark theme palette matching repo WinForms conventions
$ClrFormBg       = [System.Drawing.Color]::FromArgb(30, 33, 40)
$ClrSurfaceBg    = [System.Drawing.Color]::FromArgb(40, 44, 52)
$ClrInputBg      = [System.Drawing.Color]::FromArgb(24, 26, 31)
$ClrButtonBg     = [System.Drawing.Color]::FromArgb(52, 57, 68)
$ClrAccentBlue   = [System.Drawing.Color]::FromArgb(56, 114, 184)
$ClrAccentDanger = [System.Drawing.Color]::FromArgb(148, 52, 52)
$ClrAccentWarn   = [System.Drawing.Color]::FromArgb(135, 95, 38)
$ClrAccentGreen  = [System.Drawing.Color]::FromArgb(45, 118, 72)
$ClrText         = [System.Drawing.Color]::FromArgb(240, 243, 248)
$ClrMutedText    = [System.Drawing.Color]::FromArgb(165, 175, 190)

$FontUi      = New-Object System.Drawing.Font('Segoe UI', 9.25)
$FontUiBold  = New-Object System.Drawing.Font('Segoe UI', 9.25, [System.Drawing.FontStyle]::Bold)
$FontMono    = New-Object System.Drawing.Font('Consolas', 9.5)
$FontMonoSm  = New-Object System.Drawing.Font('Consolas', 8.75)

# Application state
$Script:Paths               = $Paths
$Script:ActiveDevice        = $InitialDevice
$Script:DeviceMeta          = Get-DeviceMetadataAndUsers -AdbExe $Paths.AdbExe -Serial $InitialDevice.Serial
$Script:CurrentUserId       = $Script:DeviceMeta.Users[0].Id
$Script:LoadedScope         = $InitialScope
$Script:PackageMap          = @{}   # PackageName -> resolved package object (per active user)
$Script:LabelCache          = if ($BypassCache) { @{} } else { Import-LabelCache -CacheFilePath $Paths.CacheFilePath }
$Script:IsScanning          = $false
$Script:SuppressFilterEvent = $false
$Script:SuppressSelectSync  = $false
$Script:ActiveRunspacePool  = $null
$Script:ActiveHandles       = $null
$Script:ActiveQueue         = $null
$Script:ActiveSyncState     = $null
$Script:ScanTotalCount      = 0
$Script:ScanDoneCount       = 0
$Script:PendingScanAfter    = $false

function New-DarkButton {
    param(
        [string]$Text,
        [System.Drawing.Color]$BackColor = $ClrButtonBg,
        [int]$Height = 28,
        [int]$Width = 0
    )

    $btn = New-Object System.Windows.Forms.Button
    $btn.Text = $Text
    $btn.UseVisualStyleBackColor = $false
    $btn.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $btn.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(72, 79, 94)
    $btn.FlatAppearance.BorderSize = 1
    $btn.BackColor = $BackColor
    $btn.ForeColor = $ClrText
    $btn.Font = $FontUi
    $btn.Height = $Height
    if ($Width -gt 0) { $btn.Width = $Width }
    $btn.Margin = New-Object System.Windows.Forms.Padding(3)
    return $btn
}

function New-DarkCheckBox {
    param(
        [string]$Text,
        [bool]$Checked = $false,
        [System.Drawing.Color]$BackColor = $ClrSurfaceBg
    )

    $cb = New-Object System.Windows.Forms.CheckBox
    $cb.Text = $Text
    $cb.Checked = $Checked
    $cb.AutoSize = $true
    $cb.UseVisualStyleBackColor = $false
    $cb.BackColor = $BackColor
    $cb.ForeColor = $ClrText
    $cb.Font = $FontUi
    $cb.Margin = New-Object System.Windows.Forms.Padding(4, 5, 6, 3)
    return $cb
}

function Write-ActionLog {
    param(
        [string]$Message,
        [string]$Level = 'INFO'
    )

    $ts = (Get-Date).ToString('HH:mm:ss')
    $line = "[$ts] [$Level] $Message"
    if ($null -ne $Script:LogTextBox -and -not $Script:LogTextBox.IsDisposed) {
        $Script:LogTextBox.AppendText($line + [Environment]::NewLine)
        $Script:LogTextBox.SelectionStart = $Script:LogTextBox.TextLength
        $Script:LogTextBox.ScrollToCaret()
    }
}

function Get-SafeFileName {
    param([string]$Name)
    $invalid = [System.IO.Path]::GetInvalidFileNameChars()
    $pattern = '[{0}]' -f [regex]::Escape(-join $invalid)
    $clean = ([regex]::Replace($Name, $pattern, '_')).Trim()
    if ([string]::IsNullOrWhiteSpace($clean)) { return 'app' }
    return $clean
}

function Show-DarkConfirmDialog {
    param(
        [string]$Title,
        [string]$Headline,
        [string]$DetailsText,
        [string]$ConfirmButtonText = 'Proceed',
        [System.Drawing.Color]$ConfirmColor = $ClrAccentDanger,
        [string[]]$OptionLabels = @(),
        [bool[]]$OptionDefaults = @()
    )

    $dlg = New-Object System.Windows.Forms.Form
    try {
        $dlg.Text = $Title
        $dlg.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterParent
        $dlg.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedDialog
        $dlg.MaximizeBox = $false
        $dlg.MinimizeBox = $false
        $dlg.ClientSize = New-Object System.Drawing.Size(560, (310 + ($OptionLabels.Count * 28)))
        $dlg.BackColor = $ClrFormBg
        $dlg.ForeColor = $ClrText
        $dlg.Font = $FontUi

        $root = New-Object System.Windows.Forms.TableLayoutPanel
        $root.Dock = [System.Windows.Forms.DockStyle]::Fill
        $root.Padding = New-Object System.Windows.Forms.Padding(14)
        $root.ColumnCount = 1
        $root.RowCount = 4
        [void]$root.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
        [void]$root.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
        [void]$root.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
        [void]$root.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))

        $lbl = New-Object System.Windows.Forms.Label
        $lbl.Text = $Headline
        $lbl.Font = $FontUiBold
        $lbl.AutoSize = $true
        $lbl.MaximumSize = New-Object System.Drawing.Size(528, 0)
        $lbl.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 8)
        [void]$root.Controls.Add($lbl, 0, 0)

        $tb = New-Object System.Windows.Forms.TextBox
        $tb.Multiline = $true
        $tb.ReadOnly = $true
        $tb.ScrollBars = [System.Windows.Forms.ScrollBars]::Vertical
        $tb.Dock = [System.Windows.Forms.DockStyle]::Fill
        $tb.BackColor = $ClrInputBg
        $tb.ForeColor = $ClrText
        $tb.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
        $tb.Font = $FontMonoSm
        $tb.Text = $DetailsText
        [void]$root.Controls.Add($tb, 0, 1)

        $optPanel = New-Object System.Windows.Forms.FlowLayoutPanel
        $optPanel.FlowDirection = [System.Windows.Forms.FlowDirection]::TopDown
        $optPanel.WrapContents = $false
        $optPanel.AutoSize = $true
        $optPanel.Dock = [System.Windows.Forms.DockStyle]::Fill
        $optPanel.Padding = New-Object System.Windows.Forms.Padding(0, 8, 0, 4)

        $optBoxes = New-Object 'System.Collections.Generic.List[object]'
        for ($i = 0; $i -lt $OptionLabels.Count; $i++) {
            $def = if ($i -lt $OptionDefaults.Count) { $OptionDefaults[$i] } else { $false }
            $cb = New-DarkCheckBox -Text $OptionLabels[$i] -Checked $def -BackColor $ClrFormBg
            [void]$optPanel.Controls.Add($cb)
            [void]$optBoxes.Add($cb)
        }
        [void]$root.Controls.Add($optPanel, 0, 2)

        $btnBar = New-Object System.Windows.Forms.FlowLayoutPanel
        $btnBar.FlowDirection = [System.Windows.Forms.FlowDirection]::RightToLeft
        $btnBar.AutoSize = $true
        $btnBar.Dock = [System.Windows.Forms.DockStyle]::Fill
        $btnBar.Padding = New-Object System.Windows.Forms.Padding(0, 8, 0, 0)

        $cancelBtn = New-DarkButton -Text 'Cancel' -Width 100 -Height 30
        $cancelBtn.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
        $okBtn = New-DarkButton -Text $ConfirmButtonText -BackColor $ConfirmColor -Width 150 -Height 30
        $okBtn.DialogResult = [System.Windows.Forms.DialogResult]::OK

        [void]$btnBar.Controls.Add($cancelBtn)
        [void]$btnBar.Controls.Add($okBtn)
        [void]$root.Controls.Add($btnBar, 0, 3)

        $dlg.Controls.Add($root)
        $dlg.AcceptButton = $okBtn
        $dlg.CancelButton = $cancelBtn

        $res = $dlg.ShowDialog($Script:MainForm)
        $optionStates = @($optBoxes | ForEach-Object { $_.Checked })
        return [PSCustomObject]@{
            Confirmed = ($res -eq [System.Windows.Forms.DialogResult]::OK)
            Options   = $optionStates
        }
    }
    finally {
        if ($null -ne $dlg) { $dlg.Dispose() }
    }
}

function Show-WirelessAdbDialog {
    $dlg = New-Object System.Windows.Forms.Form
    try {
        $dlg.Text = 'Wireless ADB Connect & Pair'
        $dlg.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterParent
        $dlg.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedDialog
        $dlg.MaximizeBox = $false
        $dlg.MinimizeBox = $false
        $dlg.ClientSize = New-Object System.Drawing.Size(520, 360)
        $dlg.BackColor = $ClrFormBg
        $dlg.ForeColor = $ClrText
        $dlg.Font = $FontUi

        $root = New-Object System.Windows.Forms.TableLayoutPanel
        $root.Dock = [System.Windows.Forms.DockStyle]::Fill
        $root.Padding = New-Object System.Windows.Forms.Padding(12)
        $root.ColumnCount = 1
        $root.RowCount = 5
        [void]$root.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
        [void]$root.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
        [void]$root.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
        [void]$root.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
        [void]$root.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))

        $mdnsLbl = New-Object System.Windows.Forms.Label
        $mdnsLbl.Text = 'Discovered mDNS Wireless Debugging Services (double-click to fill IP:Port):'
        $mdnsLbl.AutoSize = $true
        [void]$root.Controls.Add($mdnsLbl, 0, 0)

        $mdnsList = New-Object System.Windows.Forms.ListBox
        $mdnsList.Dock = [System.Windows.Forms.DockStyle]::Fill
        $mdnsList.BackColor = $ClrInputBg
        $mdnsList.ForeColor = $ClrText
        $mdnsList.Font = $FontMonoSm
        $mdnsList.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
        [void]$root.Controls.Add($mdnsList, 0, 1)

        $loadMdns = {
            $mdnsList.Items.Clear()
            $res = Invoke-ExternalProcess -Executable $Script:Paths.AdbExe -Arguments @('mdns', 'services') -TimeoutMs 6000
            foreach ($line in ($res.StdOut -split '\r?\n')) {
                $t = $line.Trim()
                if ($t -and $t -notmatch '^List of discovered' -and -not $t.StartsWith('*')) {
                    [void]$mdnsList.Items.Add($t)
                }
            }
            if ($mdnsList.Items.Count -eq 0) {
                [void]$mdnsList.Items.Add('(No mDNS services currently advertised - enter IP:Port manually)')
            }
        }
        & $loadMdns

        $formGrid = New-Object System.Windows.Forms.TableLayoutPanel
        $formGrid.Dock = [System.Windows.Forms.DockStyle]::Fill
        $formGrid.AutoSize = $true
        $formGrid.ColumnCount = 3
        $formGrid.RowCount = 2
        [void]$formGrid.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Absolute, 115)))
        [void]$formGrid.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
        [void]$formGrid.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Absolute, 130)))

        $lblEp = New-Object System.Windows.Forms.Label
        $lblEp.Text = 'IP:Port:'
        $lblEp.Anchor = [System.Windows.Forms.AnchorStyles]::Left
        $lblEp.AutoSize = $true
        $txtEp = New-Object System.Windows.Forms.TextBox
        $txtEp.Dock = [System.Windows.Forms.DockStyle]::Fill
        $txtEp.BackColor = $ClrInputBg
        $txtEp.ForeColor = $ClrText
        $txtEp.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
        $btnConnect = New-DarkButton -Text 'adb connect' -BackColor $ClrAccentBlue
        $btnConnect.Dock = [System.Windows.Forms.DockStyle]::Fill

        $lblCode = New-Object System.Windows.Forms.Label
        $lblCode.Text = 'Pairing Code:'
        $lblCode.Anchor = [System.Windows.Forms.AnchorStyles]::Left
        $lblCode.AutoSize = $true
        $txtCode = New-Object System.Windows.Forms.TextBox
        $txtCode.Dock = [System.Windows.Forms.DockStyle]::Fill
        $txtCode.BackColor = $ClrInputBg
        $txtCode.ForeColor = $ClrText
        $txtCode.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
        $btnPair = New-DarkButton -Text 'adb pair'
        $btnPair.Dock = [System.Windows.Forms.DockStyle]::Fill

        [void]$formGrid.Controls.Add($lblEp, 0, 0)
        [void]$formGrid.Controls.Add($txtEp, 1, 0)
        [void]$formGrid.Controls.Add($btnConnect, 2, 0)
        [void]$formGrid.Controls.Add($lblCode, 0, 1)
        [void]$formGrid.Controls.Add($txtCode, 1, 1)
        [void]$formGrid.Controls.Add($btnPair, 2, 1)
        [void]$root.Controls.Add($formGrid, 0, 2)

        $statusLbl = New-Object System.Windows.Forms.Label
        $statusLbl.Text = 'Tip: Enable Developer Options -> Wireless debugging on your device.'
        $statusLbl.ForeColor = $ClrMutedText
        $statusLbl.AutoSize = $true
        $statusLbl.MaximumSize = New-Object System.Drawing.Size(490, 0)
        $statusLbl.Padding = New-Object System.Windows.Forms.Padding(0, 6, 0, 6)
        [void]$root.Controls.Add($statusLbl, 0, 3)

        $bottomBar = New-Object System.Windows.Forms.FlowLayoutPanel
        $bottomBar.FlowDirection = [System.Windows.Forms.FlowDirection]::RightToLeft
        $bottomBar.Dock = [System.Windows.Forms.DockStyle]::Fill
        $bottomBar.AutoSize = $true
        $btnClose = New-DarkButton -Text 'Close' -Width 95
        $btnClose.DialogResult = [System.Windows.Forms.DialogResult]::OK
        $btnRescanMdns = New-DarkButton -Text 'Refresh mDNS' -Width 120
        $btnTcpIp = New-DarkButton -Text 'Enable tcpip 5555 (USB)' -Width 165
        [void]$bottomBar.Controls.Add($btnClose)
        [void]$bottomBar.Controls.Add($btnRescanMdns)
        [void]$bottomBar.Controls.Add($btnTcpIp)
        [void]$root.Controls.Add($bottomBar, 0, 4)

        $mdnsList.Add_DoubleClick({
            $sel = [string]$mdnsList.SelectedItem
            if ($sel -match '(\d{1,3}(?:\.\d{1,3}){3}:\d+|\[[0-9a-fA-F:.%]+\]:\d+)') {
                $txtEp.Text = $Matches[1]
            }
        })

        $btnRescanMdns.Add_Click($loadMdns)

        $btnConnect.Add_Click({
            $ep = $txtEp.Text.Trim()
            if ([string]::IsNullOrWhiteSpace($ep)) { return }
            $res = Invoke-ExternalProcess -Executable $Script:Paths.AdbExe -Arguments @('connect', $ep) -TimeoutMs 10000
            $out = ("$($res.StdOut) $($res.StdErr)").Trim()
            $statusLbl.Text = $out
            Write-ActionLog "adb connect $ep -> $out"
        })

        $btnPair.Add_Click({
            $ep = $txtEp.Text.Trim()
            $code = $txtCode.Text.Trim()
            if ([string]::IsNullOrWhiteSpace($ep) -or [string]::IsNullOrWhiteSpace($code)) {
                $statusLbl.Text = 'Enter both IP:Port and Pairing Code.'
                return
            }
            $res = Invoke-ExternalProcess -Executable $Script:Paths.AdbExe -Arguments @('pair', $ep, $code) -TimeoutMs 10000
            $out = ("$($res.StdOut) $($res.StdErr)").Trim()
            $statusLbl.Text = $out
            Write-ActionLog "adb pair $ep -> $out"
        })

        $btnTcpIp.Add_Click({
            $res = Invoke-ExternalProcess -Executable $Script:Paths.AdbExe -Arguments @('-s', $Script:ActiveDevice.Serial, 'tcpip', '5555') -TimeoutMs 8000
            $out = ("$($res.StdOut) $($res.StdErr)").Trim()
            $statusLbl.Text = if ($out) { $out } else { 'ADB TCP/IP mode enabled on port 5555.' }
            Write-ActionLog "adb tcpip 5555 -> $($statusLbl.Text)"
        })

        $dlg.Controls.Add($root)
        $dlg.CancelButton = $btnClose
        [void]$dlg.ShowDialog($Script:MainForm)
    }
    finally {
        if ($null -ne $dlg) { $dlg.Dispose() }
    }
}

function Show-PermissionsDumpsysDialog {
    param([PSCustomObject]$Package)

    $serial = $Script:ActiveDevice.Serial
    $uid = $Script:CurrentUserId
    $pkg = $Package.PackageName

    $pathRes = Invoke-ExternalProcess -Executable $Script:Paths.AdbExe -Arguments @('-s', $serial, 'shell', "pm path --user $uid $pkg 2>/dev/null || pm path $pkg") -TimeoutMs 8000
    $dumpRes = Invoke-ExternalProcess -Executable $Script:Paths.AdbExe -Arguments @('-s', $serial, 'shell', "dumpsys package $pkg") -TimeoutMs 15000
    $statsRes = Invoke-ExternalProcess -Executable $Script:Paths.AdbExe -Arguments @('-s', $serial, 'shell', "cmd package get-package-storage-stats --user $uid $pkg 2>/dev/null") -TimeoutMs 8000

    $apkPaths = @($pathRes.StdOut -split '\r?\n' | Where-Object { $_ -match '^package:' } | ForEach-Object { $_.Trim() -replace '^package:', '' })
    $dumpText = $dumpRes.StdOut

    # Parse granted/denied runtime permissions
    $permRecords = New-Object 'System.Collections.Generic.List[object]'
    $seenPerms = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $section = ''
    foreach ($rawLine in ($dumpText -split '\r?\n')) {
        $line = $rawLine.Trim()
        if ($line -match '^requested permissions:$') { $section = 'requested'; continue }
        if ($line -match '^install permissions:$') { $section = 'install'; continue }
        if ($line -match '^runtime permissions:$') { $section = 'runtime'; continue }
        if ($line -match '^(?:User \d+:|Packages:|Hidden system packages:|Queries:|Dexopt state:|Compiler stats:)') {
            if ($line -notmatch '^User \d+:') { $section = '' }
            continue
        }

        if ($section -eq 'runtime' -and $line -match '^(?<Name>[A-Za-z0-9_.]+):\s*granted=(?<Granted>true|false)(?:,\s*flags=\[(?<Flags>[^\]]*)\])?') {
            $pName = $Matches['Name']
            [void]$seenPerms.Add($pName)
            [void]$permRecords.Add([PSCustomObject]@{
                Permission = $pName
                Scope      = 'Runtime'
                Granted    = $Matches['Granted']
                Flags      = if ($Matches['Flags']) { $Matches['Flags'] } else { '' }
            })
        }
        elseif ($section -eq 'install' -and $line -match '^(?<Name>[A-Za-z0-9_.]+):\s*granted=(?<Granted>true|false)') {
            $pName = $Matches['Name']
            if ($seenPerms.Add($pName)) {
                [void]$permRecords.Add([PSCustomObject]@{
                    Permission = $pName
                    Scope      = 'Install'
                    Granted    = $Matches['Granted']
                    Flags      = ''
                })
            }
        }
    }

    $summaryLines = New-Object 'System.Collections.Generic.List[string]'
    [void]$summaryLines.Add("Common Name   : $($Package.CommonName)")
    [void]$summaryLines.Add("Package Name  : $pkg")
    [void]$summaryLines.Add("Type / State  : $($Package.PackageType) / $($Package.State)")
    [void]$summaryLines.Add("Version       : $($Package.VersionName) (code $($Package.VersionCode))")
    [void]$summaryLines.Add("Installer     : $($Package.InstallerDisplay) ($($Package.Installer))")
    [void]$summaryLines.Add("APK Paths ($($apkPaths.Count)):")
    foreach ($ap in $apkPaths) {
        [void]$summaryLines.Add("  - $ap")
    }
    if (-not [string]::IsNullOrWhiteSpace($statsRes.StdOut) -and $statsRes.StdOut -notmatch '(?i)Unknown|Exception') {
        [void]$summaryLines.Add('')
        [void]$summaryLines.Add('Storage Stats:')
        [void]$summaryLines.Add($statsRes.StdOut.Trim())
    }
    [void]$summaryLines.Add('')
    [void]$summaryLines.Add("Parsed Permissions ($($permRecords.Count)):")
    foreach ($pr in ($permRecords | Sort-Object Scope, Granted, Permission)) {
        [void]$summaryLines.Add(("  [{0,-7}] granted={1,-5}  {2}" -f $pr.Scope, $pr.Granted, $pr.Permission))
    }

    $dlg = New-Object System.Windows.Forms.Form
    try {
        $dlg.Text = "Package Details & Permissions - $($Package.CommonName) ($pkg)"
        $dlg.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterParent
        $dlg.ClientSize = New-Object System.Drawing.Size(820, 600)
        $dlg.MinimumSize = New-Object System.Drawing.Size(640, 440)
        $dlg.BackColor = $ClrFormBg
        $dlg.ForeColor = $ClrText
        $dlg.Font = $FontUi

        $root = New-Object System.Windows.Forms.TableLayoutPanel
        $root.Dock = [System.Windows.Forms.DockStyle]::Fill
        $root.Padding = New-Object System.Windows.Forms.Padding(12)
        $root.ColumnCount = 1
        $root.RowCount = 2
        [void]$root.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
        [void]$root.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))

        $tabs = New-Object System.Windows.Forms.TabControl
        $tabs.Dock = [System.Windows.Forms.DockStyle]::Fill

        $tabSummary = New-Object System.Windows.Forms.TabPage
        $tabSummary.Text = 'Summary & Permissions'
        $tabSummary.UseVisualStyleBackColor = $false
        $tabSummary.BackColor = $ClrSurfaceBg
        $tabSummary.ForeColor = $ClrText
        $tbSum = New-Object System.Windows.Forms.TextBox
        $tbSum.Multiline = $true
        $tbSum.ReadOnly = $true
        $tbSum.ScrollBars = [System.Windows.Forms.ScrollBars]::Both
        $tbSum.WordWrap = $false
        $tbSum.Dock = [System.Windows.Forms.DockStyle]::Fill
        $tbSum.BackColor = $ClrInputBg
        $tbSum.ForeColor = $ClrText
        $tbSum.Font = $FontMonoSm
        $tbSum.Text = ($summaryLines -join [Environment]::NewLine)
        [void]$tabSummary.Controls.Add($tbSum)

        $tabRaw = New-Object System.Windows.Forms.TabPage
        $tabRaw.Text = 'Full dumpsys package'
        $tabRaw.UseVisualStyleBackColor = $false
        $tabRaw.BackColor = $ClrSurfaceBg
        $tabRaw.ForeColor = $ClrText
        $tbRaw = New-Object System.Windows.Forms.TextBox
        $tbRaw.Multiline = $true
        $tbRaw.ReadOnly = $true
        $tbRaw.ScrollBars = [System.Windows.Forms.ScrollBars]::Both
        $tbRaw.WordWrap = $false
        $tbRaw.Dock = [System.Windows.Forms.DockStyle]::Fill
        $tbRaw.BackColor = $ClrInputBg
        $tbRaw.ForeColor = $ClrText
        $tbRaw.Font = $FontMonoSm
        $tbRaw.Text = $dumpText
        [void]$tabRaw.Controls.Add($tbRaw)

        [void]$tabs.TabPages.Add($tabSummary)
        [void]$tabs.TabPages.Add($tabRaw)
        [void]$root.Controls.Add($tabs, 0, 0)

        $btnBar = New-Object System.Windows.Forms.FlowLayoutPanel
        $btnBar.FlowDirection = [System.Windows.Forms.FlowDirection]::RightToLeft
        $btnBar.Dock = [System.Windows.Forms.DockStyle]::Fill
        $btnBar.AutoSize = $true
        $btnBar.Padding = New-Object System.Windows.Forms.Padding(0, 8, 0, 0)

        $btnClose = New-DarkButton -Text 'Close' -Width 95
        $btnClose.DialogResult = [System.Windows.Forms.DialogResult]::OK
        $btnGrid = New-DarkButton -Text 'Permissions Out-GridView' -Width 175
        $btnGrantAll = New-DarkButton -Text 'Grant Missing Runtime Perms' -BackColor $ClrAccentGreen -Width 200
        $btnCopyDump = New-DarkButton -Text 'Copy dumpsys' -Width 120

        $btnGrid.Add_Click({
            try {
                if ($permRecords.Count -eq 0) {
                    [void][System.Windows.Forms.MessageBox]::Show($dlg, 'No parsed permissions found for this package.', 'No Permissions', 'OK', 'Information')
                    return
                }
                $permRecords | Sort-Object Scope, Granted, Permission | Out-GridView -Title "Permissions: $($Package.CommonName) ($pkg)" -Wait
            }
            catch {
                [void][System.Windows.Forms.MessageBox]::Show($dlg, "Out-GridView failed: $($_.Exception.Message)", 'Error', 'OK', 'Error')
            }
        })

        $btnGrantAll.Add_Click({
            $gr = Invoke-ExternalProcess -Executable $Script:Paths.AdbExe -Arguments @('-s', $serial, 'shell', "cmd package grant --user $uid --all-permissions $pkg") -TimeoutMs 10000
            $msg = ("$($gr.StdOut) $($gr.StdErr)").Trim()
            if ($gr.ExitCode -eq 0 -and -not ($msg -match '(?i)Exception|Error')) {
                Write-ActionLog "Granted all missing runtime permissions to $pkg." 'OK'
                [void][System.Windows.Forms.MessageBox]::Show($dlg, "Runtime permissions granted for $pkg.", 'Permissions Granted', 'OK', 'Information')
            }
            else {
                Write-ActionLog "Grant permissions for $pkg failed: $msg" 'WARN'
                [void][System.Windows.Forms.MessageBox]::Show($dlg, "Could not grant permissions: $msg", 'Permission Warning', 'OK', 'Warning')
            }
        })

        $btnCopyDump.Add_Click({
            [System.Windows.Forms.Clipboard]::SetText($dumpText)
            Write-ActionLog "Copied dumpsys package output for $pkg to clipboard."
        })

        [void]$btnBar.Controls.Add($btnClose)
        [void]$btnBar.Controls.Add($btnCopyDump)
        [void]$btnBar.Controls.Add($btnGrid)
        [void]$btnBar.Controls.Add($btnGrantAll)
        [void]$root.Controls.Add($btnBar, 0, 1)

        $dlg.Controls.Add($root)
        $dlg.CancelButton = $btnClose
        [void]$dlg.ShowDialog($Script:MainForm)
    }
    finally {
        if ($null -ne $dlg) { $dlg.Dispose() }
    }
}

# Build Main Form
$Script:MainForm = New-Object System.Windows.Forms.Form
$Script:MainForm.Text = 'Android Installed Apps & ADB Package Manager'
$Script:MainForm.ClientSize = New-Object System.Drawing.Size(1180, 820)
$Script:MainForm.MinimumSize = New-Object System.Drawing.Size(1020, 700)
$Script:MainForm.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
$Script:MainForm.AutoScaleMode = [System.Windows.Forms.AutoScaleMode]::Dpi
$Script:MainForm.BackColor = $ClrFormBg
$Script:MainForm.ForeColor = $ClrText
$Script:MainForm.Font = $FontUi

$MainTable = New-Object System.Windows.Forms.TableLayoutPanel
$MainTable.Dock = [System.Windows.Forms.DockStyle]::Fill
$MainTable.Padding = New-Object System.Windows.Forms.Padding(10)
$MainTable.ColumnCount = 1
$MainTable.RowCount = 5
[void]$MainTable.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
[void]$MainTable.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
[void]$MainTable.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 30)))
[void]$MainTable.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
[void]$MainTable.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 118)))

# --- Row 0: Device & User Bar ---
$DeviceBar = New-Object System.Windows.Forms.TableLayoutPanel
$DeviceBar.Dock = [System.Windows.Forms.DockStyle]::Fill
$DeviceBar.AutoSize = $true
$DeviceBar.BackColor = $ClrSurfaceBg
$DeviceBar.Padding = New-Object System.Windows.Forms.Padding(8, 5, 8, 5)
$DeviceBar.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 6)
$DeviceBar.ColumnCount = 2
$DeviceBar.RowCount = 1
[void]$DeviceBar.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
[void]$DeviceBar.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))

$Script:DeviceInfoLabel = New-Object System.Windows.Forms.Label
$Script:DeviceInfoLabel.AutoSize = $true
$Script:DeviceInfoLabel.Anchor = [System.Windows.Forms.AnchorStyles]::Left
$Script:DeviceInfoLabel.Font = $FontUiBold
$Script:DeviceInfoLabel.ForeColor = $ClrText

$DeviceRightFlow = New-Object System.Windows.Forms.FlowLayoutPanel
$DeviceRightFlow.AutoSize = $true
$DeviceRightFlow.WrapContents = $false
$DeviceRightFlow.FlowDirection = [System.Windows.Forms.FlowDirection]::LeftToRight
$DeviceRightFlow.Anchor = [System.Windows.Forms.AnchorStyles]::Right

$userLbl = New-Object System.Windows.Forms.Label
$userLbl.Text = 'Android User:'
$userLbl.AutoSize = $true
$userLbl.Margin = New-Object System.Windows.Forms.Padding(4, 7, 2, 0)

$Script:UserComboBox = New-Object System.Windows.Forms.ComboBox
$Script:UserComboBox.DropDownStyle = [System.Windows.Forms.ComboBoxStyle]::DropDownList
$Script:UserComboBox.Width = 140
$Script:UserComboBox.BackColor = $ClrInputBg
$Script:UserComboBox.ForeColor = $ClrText
$Script:UserComboBox.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
$Script:UserComboBox.Margin = New-Object System.Windows.Forms.Padding(2, 3, 8, 2)

$Script:EmulatorCheckBox = New-DarkCheckBox -Text 'Include Emulators' -Checked $IncludeEmulator.IsPresent -BackColor $ClrSurfaceBg
$Script:SwitchDeviceBtn = New-DarkButton -Text 'Switch / Reconnect' -Width 138
$Script:WirelessAdbBtn = New-DarkButton -Text 'Wireless ADB...' -Width 118

[void]$DeviceRightFlow.Controls.AddRange(@($userLbl, $Script:UserComboBox, $Script:EmulatorCheckBox, $Script:SwitchDeviceBtn, $Script:WirelessAdbBtn))
[void]$DeviceBar.Controls.Add($Script:DeviceInfoLabel, 0, 0)
[void]$DeviceBar.Controls.Add($DeviceRightFlow, 1, 0)
[void]$MainTable.Controls.Add($DeviceBar, 0, 0)

# --- Row 1: Scope Toggles, Options, Search & Filter ---
$ControlsBar = New-Object System.Windows.Forms.TableLayoutPanel
$ControlsBar.Dock = [System.Windows.Forms.DockStyle]::Fill
$ControlsBar.AutoSize = $true
$ControlsBar.BackColor = $ClrSurfaceBg
$ControlsBar.Padding = New-Object System.Windows.Forms.Padding(8, 5, 8, 6)
$ControlsBar.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 6)
$ControlsBar.ColumnCount = 1
$ControlsBar.RowCount = 2
[void]$ControlsBar.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
[void]$ControlsBar.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))

# Sub-row 1A: Scope toggles + scan options
$ScopeRow = New-Object System.Windows.Forms.TableLayoutPanel
$ScopeRow.Dock = [System.Windows.Forms.DockStyle]::Fill
$ScopeRow.AutoSize = $true
$ScopeRow.ColumnCount = 3
$ScopeRow.RowCount = 1
[void]$ScopeRow.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))
[void]$ScopeRow.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
[void]$ScopeRow.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))

$ScopeTogglePanel = New-Object System.Windows.Forms.FlowLayoutPanel
$ScopeTogglePanel.AutoSize = $true
$ScopeTogglePanel.WrapContents = $false
$ScopeTogglePanel.FlowDirection = [System.Windows.Forms.FlowDirection]::LeftToRight

$scopeCaption = New-Object System.Windows.Forms.Label
$scopeCaption.Text = 'Package Scope:'
$scopeCaption.Font = $FontUiBold
$scopeCaption.AutoSize = $true
$scopeCaption.Margin = New-Object System.Windows.Forms.Padding(2, 7, 6, 2)

function New-ScopeToggleRadio {
    param([string]$Text, [bool]$Checked)
    $rb = New-Object System.Windows.Forms.RadioButton
    $rb.Appearance = [System.Windows.Forms.Appearance]::Button
    $rb.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $rb.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(80, 92, 112)
    $rb.UseVisualStyleBackColor = $false
    $rb.Text = $Text
    $rb.Height = 28
    $rb.Width = 104
    $rb.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
    $rb.ForeColor = $ClrText
    $rb.Font = $FontUiBold
    $rb.Checked = $Checked
    $rb.BackColor = if ($Checked) { $ClrAccentBlue } else { $ClrButtonBg }
    $rb.Margin = New-Object System.Windows.Forms.Padding(2)
    return $rb
}

$Script:RbThirdParty = New-ScopeToggleRadio -Text 'Third-Party' -Checked ($InitialScope -eq 'ThirdParty')
$Script:RbSystem     = New-ScopeToggleRadio -Text 'System' -Checked ($InitialScope -eq 'System')
$Script:RbBoth       = New-ScopeToggleRadio -Text 'Both (All)' -Checked ($InitialScope -eq 'Both')
[void]$ScopeTogglePanel.Controls.AddRange(@($scopeCaption, $Script:RbThirdParty, $Script:RbSystem, $Script:RbBoth))

$ScanOptionsFlow = New-Object System.Windows.Forms.FlowLayoutPanel
$ScanOptionsFlow.AutoSize = $true
$ScanOptionsFlow.WrapContents = $false
$ScanOptionsFlow.FlowDirection = [System.Windows.Forms.FlowDirection]::LeftToRight
$ScanOptionsFlow.Margin = New-Object System.Windows.Forms.Padding(12, 1, 0, 0)

$Script:CbIncludeUninstalled = New-DarkCheckBox -Text 'Include Uninstalled (-u)' -Checked $false -BackColor $ClrSurfaceBg
$Script:CbBypassCache        = New-DarkCheckBox -Text 'Bypass Cache' -Checked $BypassCache.IsPresent -BackColor $ClrSurfaceBg
$Script:CbAdbOnly            = New-DarkCheckBox -Text 'ADB-Only (Skip aapt2)' -Checked ($AdbOnly.IsPresent -or [string]::IsNullOrWhiteSpace($Paths.Aapt2Exe)) -BackColor $ClrSurfaceBg
if ([string]::IsNullOrWhiteSpace($Paths.Aapt2Exe)) {
    $Script:CbAdbOnly.Enabled = $false
    $Script:CbAdbOnly.Text = 'ADB-Only (aapt2 missing)'
}
[void]$ScanOptionsFlow.Controls.AddRange(@($Script:CbIncludeUninstalled, $Script:CbBypassCache, $Script:CbAdbOnly))

$Script:ScanBtn = New-DarkButton -Text 'Scan / Refresh' -BackColor $ClrAccentBlue -Width 138 -Height 28
[void]$ScopeRow.Controls.Add($ScopeTogglePanel, 0, 0)
[void]$ScopeRow.Controls.Add($ScanOptionsFlow, 1, 0)
[void]$ScopeRow.Controls.Add($Script:ScanBtn, 2, 0)

# Sub-row 1B: Search + Filter + Sort
$FilterRow = New-Object System.Windows.Forms.TableLayoutPanel
$FilterRow.Dock = [System.Windows.Forms.DockStyle]::Fill
$FilterRow.AutoSize = $true
$FilterRow.Padding = New-Object System.Windows.Forms.Padding(0, 5, 0, 0)
$FilterRow.ColumnCount = 7
$FilterRow.RowCount = 1
[void]$FilterRow.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))
[void]$FilterRow.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
[void]$FilterRow.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))
[void]$FilterRow.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))
[void]$FilterRow.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))
[void]$FilterRow.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))
[void]$FilterRow.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))

$searchLbl = New-Object System.Windows.Forms.Label
$searchLbl.Text = 'Search:'
$searchLbl.AutoSize = $true
$searchLbl.Anchor = [System.Windows.Forms.AnchorStyles]::Left

$Script:SearchTextBox = New-Object System.Windows.Forms.TextBox
$Script:SearchTextBox.Dock = [System.Windows.Forms.DockStyle]::Fill
$Script:SearchTextBox.BackColor = $ClrInputBg
$Script:SearchTextBox.ForeColor = $ClrText
$Script:SearchTextBox.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
$Script:SearchTextBox.Margin = New-Object System.Windows.Forms.Padding(4, 3, 3, 2)

$Script:ClearSearchBtn = New-DarkButton -Text 'X' -Width 30 -Height 25

$filterLbl = New-Object System.Windows.Forms.Label
$filterLbl.Text = 'Filter:'
$filterLbl.AutoSize = $true
$filterLbl.Anchor = [System.Windows.Forms.AnchorStyles]::Left
$filterLbl.Margin = New-Object System.Windows.Forms.Padding(10, 0, 2, 0)

$Script:FilterComboBox = New-Object System.Windows.Forms.ComboBox
$Script:FilterComboBox.DropDownStyle = [System.Windows.Forms.ComboBoxStyle]::DropDownList
$Script:FilterComboBox.Width = 195
$Script:FilterComboBox.BackColor = $ClrInputBg
$Script:FilterComboBox.ForeColor = $ClrText
$Script:FilterComboBox.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
[void]$Script:FilterComboBox.Items.AddRange(@(
    'All States',
    'Enabled Only',
    'Disabled Only',
    'Uninstalled (Debloated)',
    'Launchable Apps Only',
    'Headless / Overlays Only',
    'Google Play Installed',
    'F-Droid Installed',
    'Sideloaded / ADB / Other'
))
$Script:FilterComboBox.SelectedIndex = 0

$sortLbl = New-Object System.Windows.Forms.Label
$sortLbl.Text = 'Sort:'
$sortLbl.AutoSize = $true
$sortLbl.Anchor = [System.Windows.Forms.AnchorStyles]::Left
$sortLbl.Margin = New-Object System.Windows.Forms.Padding(10, 0, 2, 0)

$Script:SortComboBox = New-Object System.Windows.Forms.ComboBox
$Script:SortComboBox.DropDownStyle = [System.Windows.Forms.ComboBoxStyle]::DropDownList
$Script:SortComboBox.Width = 175
$Script:SortComboBox.BackColor = $ClrInputBg
$Script:SortComboBox.ForeColor = $ClrText
$Script:SortComboBox.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
[void]$Script:SortComboBox.Items.AddRange(@(
    'Common Name (A-Z)',
    'Common Name (Z-A)',
    'Package Name (A-Z)',
    'Package Name (Z-A)',
    'APK Size (Largest First)',
    'Target SDK (Oldest First)'
))
$Script:SortComboBox.SelectedIndex = 0

[void]$FilterRow.Controls.Add($searchLbl, 0, 0)
[void]$FilterRow.Controls.Add($Script:SearchTextBox, 1, 0)
[void]$FilterRow.Controls.Add($Script:ClearSearchBtn, 2, 0)
[void]$FilterRow.Controls.Add($filterLbl, 3, 0)
[void]$FilterRow.Controls.Add($Script:FilterComboBox, 4, 0)
[void]$FilterRow.Controls.Add($sortLbl, 5, 0)
[void]$FilterRow.Controls.Add($Script:SortComboBox, 6, 0)

[void]$ControlsBar.Controls.Add($ScopeRow, 0, 0)
[void]$ControlsBar.Controls.Add($FilterRow, 0, 1)
[void]$MainTable.Controls.Add($ControlsBar, 0, 1)

# --- Row 2: Progress & Status ---
$ProgressRow = New-Object System.Windows.Forms.TableLayoutPanel
$ProgressRow.Dock = [System.Windows.Forms.DockStyle]::Fill
$ProgressRow.ColumnCount = 2
$ProgressRow.RowCount = 1
[void]$ProgressRow.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 36)))
[void]$ProgressRow.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 64)))

$Script:ProgressBar = New-Object System.Windows.Forms.ProgressBar
$Script:ProgressBar.Dock = [System.Windows.Forms.DockStyle]::Fill
$Script:ProgressBar.Minimum = 0
$Script:ProgressBar.Maximum = 100
$Script:ProgressBar.Value = 0
$Script:ProgressBar.Margin = New-Object System.Windows.Forms.Padding(0, 3, 8, 3)

$Script:StatusLabel = New-Object System.Windows.Forms.Label
$Script:StatusLabel.Dock = [System.Windows.Forms.DockStyle]::Fill
$Script:StatusLabel.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
$Script:StatusLabel.ForeColor = $ClrMutedText
$Script:StatusLabel.Text = 'Initializing...'

[void]$ProgressRow.Controls.Add($Script:ProgressBar, 0, 0)
[void]$ProgressRow.Controls.Add($Script:StatusLabel, 1, 0)
[void]$MainTable.Controls.Add($ProgressRow, 0, 2)

# --- Row 3: Main Split (Left: ListBox, Right: Inspector & Actions) ---
$SplitTable = New-Object System.Windows.Forms.TableLayoutPanel
$SplitTable.Dock = [System.Windows.Forms.DockStyle]::Fill
$SplitTable.ColumnCount = 2
$SplitTable.RowCount = 1
[void]$SplitTable.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 61)))
[void]$SplitTable.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 39)))

# Left Column: ListBox + Selection Toolbar
$LeftPanel = New-Object System.Windows.Forms.TableLayoutPanel
$LeftPanel.Dock = [System.Windows.Forms.DockStyle]::Fill
$LeftPanel.BackColor = $ClrSurfaceBg
$LeftPanel.Padding = New-Object System.Windows.Forms.Padding(8)
$LeftPanel.Margin = New-Object System.Windows.Forms.Padding(0, 0, 6, 0)
$LeftPanel.ColumnCount = 1
$LeftPanel.RowCount = 3
[void]$LeftPanel.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
[void]$LeftPanel.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
[void]$LeftPanel.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))

$ListToolsFlow = New-Object System.Windows.Forms.FlowLayoutPanel
$ListToolsFlow.Dock = [System.Windows.Forms.DockStyle]::Fill
$ListToolsFlow.AutoSize = $true
$ListToolsFlow.WrapContents = $false

$Script:BtnSelectAll   = New-DarkButton -Text 'Select All' -Width 82 -Height 25
$Script:BtnSelectNone  = New-DarkButton -Text 'Select None' -Width 88 -Height 25
$Script:BtnInvertSel   = New-DarkButton -Text 'Invert' -Width 64 -Height 25
$Script:CbSimpleMulti  = New-DarkCheckBox -Text 'Click-to-Toggle Multi-Select' -Checked $false -BackColor $ClrSurfaceBg
$Script:SelectionBadge = New-Object System.Windows.Forms.Label
$Script:SelectionBadge.Text = 'Selected: 0'
$Script:SelectionBadge.Font = $FontUiBold
$Script:SelectionBadge.ForeColor = [System.Drawing.Color]::FromArgb(125, 185, 255)
$Script:SelectionBadge.AutoSize = $true
$Script:SelectionBadge.Margin = New-Object System.Windows.Forms.Padding(10, 6, 0, 0)

[void]$ListToolsFlow.Controls.AddRange(@($Script:BtnSelectAll, $Script:BtnSelectNone, $Script:BtnInvertSel, $Script:CbSimpleMulti, $Script:SelectionBadge))
[void]$LeftPanel.Controls.Add($ListToolsFlow, 0, 0)

$listHeaderLbl = New-Object System.Windows.Forms.Label
$listHeaderLbl.Text = ('{0,-32}  |  {1,-40}  [Type | Version | State]' -f 'Common Name', 'Package Name')
$listHeaderLbl.Font = $FontMonoSm
$listHeaderLbl.ForeColor = $ClrMutedText
$listHeaderLbl.AutoSize = $true
$listHeaderLbl.Padding = New-Object System.Windows.Forms.Padding(4, 3, 0, 2)
[void]$LeftPanel.Controls.Add($listHeaderLbl, 0, 1)

$Script:PackagesListBox = New-Object System.Windows.Forms.ListBox
$Script:PackagesListBox.Dock = [System.Windows.Forms.DockStyle]::Fill
$Script:PackagesListBox.BackColor = $ClrInputBg
$Script:PackagesListBox.ForeColor = $ClrText
$Script:PackagesListBox.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
$Script:PackagesListBox.Font = $FontMono
$Script:PackagesListBox.IntegralHeight = $false
$Script:PackagesListBox.HorizontalScrollbar = $true
$Script:PackagesListBox.SelectionMode = [System.Windows.Forms.SelectionMode]::MultiExtended
[void]$LeftPanel.Controls.Add($Script:PackagesListBox, 0, 2)

[void]$SplitTable.Controls.Add($LeftPanel, 0, 0)

# Right Column: Details Inspector (Top) + Scrollable Action Groups (Fill)
$RightPanel = New-Object System.Windows.Forms.TableLayoutPanel
$RightPanel.Dock = [System.Windows.Forms.DockStyle]::Fill
$RightPanel.BackColor = $ClrSurfaceBg
$RightPanel.Padding = New-Object System.Windows.Forms.Padding(8)
$RightPanel.Margin = New-Object System.Windows.Forms.Padding(4, 0, 0, 0)
$RightPanel.ColumnCount = 1
$RightPanel.RowCount = 3
[void]$RightPanel.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
[void]$RightPanel.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 128)))
[void]$RightPanel.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))

$inspHeader = New-Object System.Windows.Forms.Label
$inspHeader.Text = 'Selected Package Details'
$inspHeader.Font = $FontUiBold
$inspHeader.AutoSize = $true
$inspHeader.Padding = New-Object System.Windows.Forms.Padding(0, 0, 0, 3)
[void]$RightPanel.Controls.Add($inspHeader, 0, 0)

$Script:InspectorTextBox = New-Object System.Windows.Forms.TextBox
$Script:InspectorTextBox.Multiline = $true
$Script:InspectorTextBox.ReadOnly = $true
$Script:InspectorTextBox.ScrollBars = [System.Windows.Forms.ScrollBars]::Vertical
$Script:InspectorTextBox.Dock = [System.Windows.Forms.DockStyle]::Fill
$Script:InspectorTextBox.BackColor = $ClrInputBg
$Script:InspectorTextBox.ForeColor = $ClrText
$Script:InspectorTextBox.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
$Script:InspectorTextBox.Font = $FontMonoSm
$Script:InspectorTextBox.Text = 'Select one or more packages from the list to inspect metadata or run ADB actions.'
[void]$RightPanel.Controls.Add($Script:InspectorTextBox, 0, 1)

$ActionsScrollPanel = New-Object System.Windows.Forms.Panel
$ActionsScrollPanel.Dock = [System.Windows.Forms.DockStyle]::Fill
$ActionsScrollPanel.AutoScroll = $true
$ActionsScrollPanel.Padding = New-Object System.Windows.Forms.Padding(0, 6, 4, 0)

$ActionsStack = New-Object System.Windows.Forms.TableLayoutPanel
$ActionsStack.Dock = [System.Windows.Forms.DockStyle]::Top
$ActionsStack.AutoSize = $true
$ActionsStack.ColumnCount = 1
$ActionsStack.RowCount = 4

function New-ActionGroupCard {
    param([string]$Title)

    $card = New-Object System.Windows.Forms.TableLayoutPanel
    $card.Dock = [System.Windows.Forms.DockStyle]::Top
    $card.AutoSize = $true
    $card.BackColor = $ClrFormBg
    $card.Padding = New-Object System.Windows.Forms.Padding(6)
    $card.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 6)
    $card.ColumnCount = 1
    $card.RowCount = 2

    $hdr = New-Object System.Windows.Forms.Label
    $hdr.Text = $Title
    $hdr.Font = $FontUiBold
    $hdr.ForeColor = [System.Drawing.Color]::FromArgb(145, 190, 245)
    $hdr.AutoSize = $true
    $hdr.Margin = New-Object System.Windows.Forms.Padding(2, 0, 0, 4)

    $grid = New-Object System.Windows.Forms.TableLayoutPanel
    $grid.Dock = [System.Windows.Forms.DockStyle]::Top
    $grid.AutoSize = $true
    $grid.ColumnCount = 2
    [void]$grid.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 50)))
    [void]$grid.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 50)))

    [void]$card.Controls.Add($hdr, 0, 0)
    [void]$card.Controls.Add($grid, 0, 1)

    return [PSCustomObject]@{ Card = $card; Grid = $grid }
}

# Group 1: View & Export
$grpView = New-ActionGroupCard -Title 'View, Grid & Export'
$Script:BtnGridView  = New-DarkButton -Text 'Open Out-GridView' -BackColor $ClrAccentBlue
$Script:BtnCopyInfo  = New-DarkButton -Text 'Copy Name + Pkg'
$Script:BtnExportCsv = New-DarkButton -Text 'Export CSV...'
$Script:BtnExportJson = New-DarkButton -Text 'Export JSON...'
$Script:BtnGridView.Dock   = [System.Windows.Forms.DockStyle]::Fill
$Script:BtnCopyInfo.Dock   = [System.Windows.Forms.DockStyle]::Fill
$Script:BtnExportCsv.Dock  = [System.Windows.Forms.DockStyle]::Fill
$Script:BtnExportJson.Dock = [System.Windows.Forms.DockStyle]::Fill
$Script:CbExportSelectedOnly = New-DarkCheckBox -Text 'Scope GridView/Export to Selected Only' -Checked $false -BackColor $ClrFormBg
[void]$grpView.Grid.Controls.Add($Script:BtnGridView, 0, 0)
[void]$grpView.Grid.Controls.Add($Script:BtnCopyInfo, 1, 0)
[void]$grpView.Grid.Controls.Add($Script:BtnExportCsv, 0, 1)
[void]$grpView.Grid.Controls.Add($Script:BtnExportJson, 1, 1)
[void]$grpView.Grid.Controls.Add($Script:CbExportSelectedOnly, 0, 2)
$grpView.Grid.SetColumnSpan($Script:CbExportSelectedOnly, 2)

# Group 2: APK Pull & Sideload
$grpApk = New-ActionGroupCard -Title 'APK Pull & Sideload'
$Script:BtnPullApks   = New-DarkButton -Text 'Pull APK(s) to Folder...' -BackColor $ClrAccentGreen
$Script:BtnInstallApk = New-DarkButton -Text 'Install / Sideload APK...'
$Script:BtnPullApks.Dock   = [System.Windows.Forms.DockStyle]::Fill
$Script:BtnInstallApk.Dock = [System.Windows.Forms.DockStyle]::Fill
$Script:CbIncludeSplits = New-DarkCheckBox -Text 'Include All Split APKs when Pulling' -Checked $true -BackColor $ClrFormBg
[void]$grpApk.Grid.Controls.Add($Script:BtnPullApks, 0, 0)
[void]$grpApk.Grid.Controls.Add($Script:BtnInstallApk, 1, 0)
[void]$grpApk.Grid.Controls.Add($Script:CbIncludeSplits, 0, 1)
$grpApk.Grid.SetColumnSpan($Script:CbIncludeSplits, 2)

# Group 3: Uninstall & System Debloat
$grpUninstall = New-ActionGroupCard -Title 'Uninstall & System Debloat'
$Script:BtnUninstall       = New-DarkButton -Text 'Uninstall Selected...' -BackColor $ClrAccentDanger
$Script:BtnRestoreSystem   = New-DarkButton -Text 'Restore Uninstalled (--user)'
$Script:BtnUninstallUpdate = New-DarkButton -Text 'Uninstall System Updates'
$Script:BtnUninstall.Dock       = [System.Windows.Forms.DockStyle]::Fill
$Script:BtnRestoreSystem.Dock   = [System.Windows.Forms.DockStyle]::Fill
$Script:BtnUninstallUpdate.Dock = [System.Windows.Forms.DockStyle]::Fill
[void]$grpUninstall.Grid.Controls.Add($Script:BtnUninstall, 0, 0)
[void]$grpUninstall.Grid.Controls.Add($Script:BtnRestoreSystem, 1, 0)
[void]$grpUninstall.Grid.Controls.Add($Script:BtnUninstallUpdate, 0, 1)
$grpUninstall.Grid.SetColumnSpan($Script:BtnUninstallUpdate, 2)

# Group 4: Package State, Storage & Diagnostics
$grpState = New-ActionGroupCard -Title 'Package State, Storage & Device'
$Script:BtnClearCache = New-DarkButton -Text 'Clear Cache'
$Script:BtnClearData  = New-DarkButton -Text 'Clear Data...' -BackColor $ClrAccentWarn
$Script:BtnDisablePkg = New-DarkButton -Text 'Disable Package'
$Script:BtnEnablePkg  = New-DarkButton -Text 'Enable Package'
$Script:BtnForceStop  = New-DarkButton -Text 'Force Stop'
$Script:BtnLaunchApp  = New-DarkButton -Text 'Launch App'
$Script:BtnAppInfo    = New-DarkButton -Text 'App Info on Phone'
$Script:BtnPermsDump  = New-DarkButton -Text 'Permissions & dumpsys...'
foreach ($b in @($Script:BtnClearCache, $Script:BtnClearData, $Script:BtnDisablePkg, $Script:BtnEnablePkg, $Script:BtnForceStop, $Script:BtnLaunchApp, $Script:BtnAppInfo, $Script:BtnPermsDump)) {
    $b.Dock = [System.Windows.Forms.DockStyle]::Fill
}
[void]$grpState.Grid.Controls.Add($Script:BtnClearCache, 0, 0)
[void]$grpState.Grid.Controls.Add($Script:BtnClearData, 1, 0)
[void]$grpState.Grid.Controls.Add($Script:BtnDisablePkg, 0, 1)
[void]$grpState.Grid.Controls.Add($Script:BtnEnablePkg, 1, 1)
[void]$grpState.Grid.Controls.Add($Script:BtnForceStop, 0, 2)
[void]$grpState.Grid.Controls.Add($Script:BtnLaunchApp, 1, 2)
[void]$grpState.Grid.Controls.Add($Script:BtnAppInfo, 0, 3)
[void]$grpState.Grid.Controls.Add($Script:BtnPermsDump, 1, 3)

[void]$ActionsStack.Controls.Add($grpView.Card, 0, 0)
[void]$ActionsStack.Controls.Add($grpApk.Card, 0, 1)
[void]$ActionsStack.Controls.Add($grpUninstall.Card, 0, 2)
[void]$ActionsStack.Controls.Add($grpState.Card, 0, 3)
[void]$ActionsScrollPanel.Controls.Add($ActionsStack)
[void]$RightPanel.Controls.Add($ActionsScrollPanel, 0, 2)
[void]$SplitTable.Controls.Add($RightPanel, 1, 0)
[void]$MainTable.Controls.Add($SplitTable, 0, 3)

# --- Row 4: Action Log Console ---
$LogPanel = New-Object System.Windows.Forms.TableLayoutPanel
$LogPanel.Dock = [System.Windows.Forms.DockStyle]::Fill
$LogPanel.BackColor = $ClrSurfaceBg
$LogPanel.Padding = New-Object System.Windows.Forms.Padding(8, 4, 8, 6)
$LogPanel.Margin = New-Object System.Windows.Forms.Padding(0, 6, 0, 0)
$LogPanel.ColumnCount = 1
$LogPanel.RowCount = 2
[void]$LogPanel.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
[void]$LogPanel.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))

$LogHdrTable = New-Object System.Windows.Forms.TableLayoutPanel
$LogHdrTable.Dock = [System.Windows.Forms.DockStyle]::Fill
$LogHdrTable.AutoSize = $true
$LogHdrTable.ColumnCount = 2
[void]$LogHdrTable.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
[void]$LogHdrTable.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))

$logLbl = New-Object System.Windows.Forms.Label
$logLbl.Text = 'ADB Action Log'
$logLbl.Font = $FontUiBold
$logLbl.AutoSize = $true
$logLbl.Anchor = [System.Windows.Forms.AnchorStyles]::Left

$logBtnFlow = New-Object System.Windows.Forms.FlowLayoutPanel
$logBtnFlow.AutoSize = $true
$logBtnFlow.WrapContents = $false
$Script:BtnCopyLog  = New-DarkButton -Text 'Copy Log' -Width 80 -Height 22
$Script:BtnClearLog = New-DarkButton -Text 'Clear' -Width 60 -Height 22
[void]$logBtnFlow.Controls.AddRange(@($Script:BtnCopyLog, $Script:BtnClearLog))
[void]$LogHdrTable.Controls.Add($logLbl, 0, 0)
[void]$LogHdrTable.Controls.Add($logBtnFlow, 1, 0)

$Script:LogTextBox = New-Object System.Windows.Forms.TextBox
$Script:LogTextBox.Multiline = $true
$Script:LogTextBox.ReadOnly = $true
$Script:LogTextBox.ScrollBars = [System.Windows.Forms.ScrollBars]::Vertical
$Script:LogTextBox.Dock = [System.Windows.Forms.DockStyle]::Fill
$Script:LogTextBox.BackColor = $ClrInputBg
$Script:LogTextBox.ForeColor = $ClrText
$Script:LogTextBox.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
$Script:LogTextBox.Font = $FontMonoSm

[void]$LogPanel.Controls.Add($LogHdrTable, 0, 0)
[void]$LogPanel.Controls.Add($Script:LogTextBox, 0, 1)
[void]$MainTable.Controls.Add($LogPanel, 0, 4)

$Script:MainForm.Controls.Add($MainTable)

# Context Menu for ListBox
$ListContextMenu = New-Object System.Windows.Forms.ContextMenuStrip
$ctxCopy = $ListContextMenu.Items.Add('Copy Common Name + Package Name')
$ctxGrid = $ListContextMenu.Items.Add('Open in Out-GridView')
$ctxPull = $ListContextMenu.Items.Add('Pull APK(s) to Folder...')
$ctxInfo = $ListContextMenu.Items.Add('Open App Info on Phone')
$ctxPerms = $ListContextMenu.Items.Add('Permissions & dumpsys...')
$ctxStop = $ListContextMenu.Items.Add('Force Stop')
$ctxLaunch = $ListContextMenu.Items.Add('Launch App')
$ctxUninstall = $ListContextMenu.Items.Add('Uninstall Selected...')
$Script:PackagesListBox.ContextMenuStrip = $ListContextMenu

#region GUI Helper & Controller Functions

function Get-ActiveScope {
    if ($Script:RbSystem.Checked) { return 'System' }
    if ($Script:RbBoth.Checked) { return 'Both' }
    return 'ThirdParty'
}

function Update-ScopeToggleVisuals {
    $Script:RbThirdParty.BackColor = if ($Script:RbThirdParty.Checked) { $ClrAccentBlue } else { $ClrButtonBg }
    $Script:RbSystem.BackColor     = if ($Script:RbSystem.Checked) { $ClrAccentBlue } else { $ClrButtonBg }
    $Script:RbBoth.BackColor       = if ($Script:RbBoth.Checked) { $ClrAccentBlue } else { $ClrButtonBg }
}

function Update-DeviceBarUi {
    $m = if (-not [string]::IsNullOrWhiteSpace($Script:DeviceMeta.Model)) { $Script:DeviceMeta.Model } elseif ($Script:ActiveDevice.Model) { $Script:ActiveDevice.Model } else { 'Android Device' }
    $rel = if (-not [string]::IsNullOrWhiteSpace($Script:DeviceMeta.Release)) { " | Android $($Script:DeviceMeta.Release) (SDK $($Script:DeviceMeta.Sdk))" } else { '' }
    $aaptNote = if ([string]::IsNullOrWhiteSpace($Script:Paths.Aapt2Exe)) { ' | [aapt2 missing]' } else { '' }
    $Script:DeviceInfoLabel.Text = "Device: $m ($($Script:ActiveDevice.Serial)) [$($Script:ActiveDevice.ConnectionMethod)$rel]$aaptNote"

    $Script:SuppressFilterEvent = $true
    try {
        $Script:UserComboBox.Items.Clear()
        foreach ($u in $Script:DeviceMeta.Users) {
            [void]$Script:UserComboBox.Items.Add($u)
        }
        if ($Script:UserComboBox.Items.Count -gt 0) {
            $Script:UserComboBox.SelectedIndex = 0
            $Script:CurrentUserId = $Script:UserComboBox.SelectedItem.Id
        }
    }
    finally {
        $Script:SuppressFilterEvent = $false
    }
}

function Get-SelectedPackageObjects {
    return @($Script:PackagesListBox.SelectedItems | ForEach-Object { $_ })
}

function Get-VisiblePackageObjects {
    $items = New-Object 'System.Collections.Generic.List[object]'
    foreach ($it in $Script:PackagesListBox.Items) {
        [void]$items.Add($it)
    }
    return @($items.ToArray())
}

function Update-InspectorAndActionState {
    $selected = Get-SelectedPackageObjects
    $count = $selected.Count
    $Script:SelectionBadge.Text = "Selected: $count"

    $needsSelectionButtons = @(
        $Script:BtnCopyInfo, $Script:BtnPullApks, $Script:BtnUninstall,
        $Script:BtnRestoreSystem, $Script:BtnUninstallUpdate,
        $Script:BtnClearCache, $Script:BtnClearData, $Script:BtnDisablePkg,
        $Script:BtnEnablePkg, $Script:BtnForceStop, $Script:BtnLaunchApp,
        $Script:BtnAppInfo, $Script:BtnPermsDump
    )
    foreach ($b in $needsSelectionButtons) {
        $b.Enabled = ($count -gt 0)
    }

    if ($count -eq 0) {
        $Script:InspectorTextBox.Text = 'No package selected. Click or Ctrl/Shift-click rows on the left (or enable Click-to-Toggle Multi-Select).'
        return
    }

    if ($count -eq 1) {
        $p = $selected[0]
        $lines = @(
            "Common Name : $($p.CommonName)",
            "Package     : $($p.PackageName)",
            "Type/State  : $($p.PackageType) | $($p.State) | Source: $($p.LabelSource)",
            "Version     : $($p.VersionName) (code $($p.VersionCode)) | SDK: min $($p.MinSdk) / target $($p.TargetSdk)",
            "Installer   : $($p.InstallerDisplay) | Size: $($p.BaseApkSizeMB) MB | UID: $($p.Uid)",
            "Activity    : $(if ($p.LaunchableActivity) { $p.LaunchableActivity } else { '(No launcher activity)' })",
            "Base APK    : $($p.BaseApkPath)"
        )
        $Script:InspectorTextBox.Text = ($lines -join [Environment]::NewLine)
        return
    }

    $sysCount = @($selected | Where-Object { $_.PackageType -eq 'System' }).Count
    $tpCount = $count - $sysCount
    $totalMb = [Math]::Round((($selected | Measure-Object -Property BaseApkSizeMB -Sum).Sum), 2)
    $preview = @($selected | Select-Object -First 8 | ForEach-Object { "  - $($_.CommonName) ($($_.PackageName))" })
    if ($count -gt 8) {
        $preview += "  ... and $($count - 8) more"
    }
    $Script:InspectorTextBox.Text = (@(
        "Multiple Packages Selected: $count  (Third-Party: $tpCount | System: $sysCount | Combined Base APK: $totalMb MB)",
        'Selection Preview:'
    ) + $preview) -join [Environment]::NewLine
}

function Apply-FilterAndSort {
    $scope = Get-ActiveScope
    $showUninstalled = $Script:CbIncludeUninstalled.Checked
    $query = $Script:SearchTextBox.Text.Trim()
    $filterChoice = [string]$Script:FilterComboBox.SelectedItem
    $sortChoice = [string]$Script:SortComboBox.SelectedItem

    $prevSelectedPkgs = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($sel in $Script:PackagesListBox.SelectedItems) {
        [void]$prevSelectedPkgs.Add($sel.PackageName)
    }

    $candidates = New-Object 'System.Collections.Generic.List[object]'
    $scopeTotal = 0

    foreach ($pkg in $Script:PackageMap.Values) {
        if ($scope -eq 'ThirdParty' -and $pkg.PackageType -ne 'ThirdParty') { continue }
        if ($scope -eq 'System' -and $pkg.PackageType -ne 'System') { continue }
        if (-not $showUninstalled -and $pkg.State -eq 'Uninstalled') { continue }
        $scopeTotal++

        switch ($filterChoice) {
            'Enabled Only' { if ($pkg.State -ne 'Enabled') { continue } }
            'Disabled Only' { if ($pkg.State -ne 'Disabled') { continue } }
            'Uninstalled (Debloated)' { if ($pkg.State -ne 'Uninstalled') { continue } }
            'Launchable Apps Only' { if (-not $pkg.IsLaunchable) { continue } }
            'Headless / Overlays Only' { if ($pkg.IsLaunchable) { continue } }
            'Google Play Installed' { if ($pkg.Installer -ne 'com.android.vending') { continue } }
            'F-Droid Installed' { if ($pkg.Installer -notin @('org.fdroid.fdroid', 'com.looker.droidify', 'nya.kitsunyan.foxydroid')) { continue } }
            'Sideloaded / ADB / Other' {
                if ($pkg.PackageType -eq 'System' -or $pkg.Installer -in @('com.android.vending', 'org.fdroid.fdroid', 'com.looker.droidify', 'nya.kitsunyan.foxydroid')) { continue }
            }
        }

        if (-not [string]::IsNullOrWhiteSpace($query)) {
            $hit = ($pkg.CommonName -like "*$query*") -or
                   ($pkg.PackageName -like "*$query*") -or
                   ($pkg.InstallerDisplay -like "*$query*") -or
                   ($pkg.BaseApkPath -like "*$query*")
            if (-not $hit) { continue }
        }

        [void]$candidates.Add($pkg)
    }

    $sorted = switch ($sortChoice) {
        'Common Name (Z-A)' { $candidates | Sort-Object -Property @{ Expression = 'CommonName'; Descending = $true }, PackageName }
        'Package Name (A-Z)' { $candidates | Sort-Object -Property PackageName }
        'Package Name (Z-A)' { $candidates | Sort-Object -Property @{ Expression = 'PackageName'; Descending = $true } }
        'APK Size (Largest First)' { $candidates | Sort-Object -Property @{ Expression = 'BaseApkSizeBytes'; Descending = $true }, CommonName }
        'Target SDK (Oldest First)' {
            $candidates | Sort-Object -Property @{ Expression = { if ($_.TargetSdk -match '^\d+$') { [int]$_.TargetSdk } else { 9999 } } }, CommonName
        }
        default { $candidates | Sort-Object -Property CommonName, PackageName }
    }
    $sortedArr = @($sorted)

    $Script:SuppressSelectSync = $true
    $Script:PackagesListBox.BeginUpdate()
    try {
        $Script:PackagesListBox.Items.Clear()
        if ($sortedArr.Count -gt 0) {
            $Script:PackagesListBox.Items.AddRange([object[]]$sortedArr)
            for ($i = 0; $i -lt $sortedArr.Count; $i++) {
                if ($prevSelectedPkgs.Contains($sortedArr[$i].PackageName)) {
                    $Script:PackagesListBox.SetSelected($i, $true)
                }
            }
        }
    }
    finally {
        $Script:PackagesListBox.EndUpdate()
        $Script:SuppressSelectSync = $false
    }

    if (-not $Script:IsScanning) {
        $Script:StatusLabel.Text = "Ready | Scope ($scope): $scopeTotal package(s) loaded | Showing: $($sortedArr.Count)"
    }
    Update-InspectorAndActionState
}

function Stop-ActiveScan {
    param([switch]$GracefulWait)

    $Script:PollTimer.Stop()
    if ($null -ne $Script:ActiveSyncState) {
        $Script:ActiveSyncState.Cancel = $true
    }
    if ($null -ne $Script:ActiveHandles) {
        foreach ($h in $Script:ActiveHandles) {
            try {
                if ($GracefulWait -and $h.Async.IsCompleted) {
                    $null = $h.PS.EndInvoke($h.Async)
                }
                else {
                    $null = $h.PS.Stop()
                }
            }
            catch {}
            try { $h.PS.Dispose() } catch {}
        }
        $Script:ActiveHandles = $null
    }
    if ($null -ne $Script:ActiveRunspacePool) {
        try { $Script:ActiveRunspacePool.Close() } catch {}
        try { $Script:ActiveRunspacePool.Dispose() } catch {}
        $Script:ActiveRunspacePool = $null
    }
    $Script:IsScanning = $false
    $Script:ScanBtn.Text = 'Scan / Refresh'
    $Script:ScanBtn.BackColor = $ClrAccentBlue
}

$Script:PollTimer = New-Object System.Windows.Forms.Timer
$Script:PollTimer.Interval = 60

$Script:PollTimer.Add_Tick({
    if (-not $Script:IsScanning) {
        $Script:PollTimer.Stop()
        return
    }

    $drained = 0
    $item = $null
    while ($drained -lt 20 -and $null -ne $Script:ActiveQueue -and $Script:ActiveQueue.TryDequeue([ref]$item)) {
        $pkgObj = New-ResolvedPackageObject `
            -RawRecord $item.RawRecord `
            -CommonName $item.CommonName `
            -VersionName $item.VersionName `
            -VersionCode $item.VersionCode `
            -MinSdk $item.MinSdk `
            -TargetSdk $item.TargetSdk `
            -LaunchableActivity $item.LaunchableActivity `
            -LabelSource $item.LabelSource

        $Script:PackageMap[$pkgObj.PackageName] = $pkgObj
        if ($item.LabelSource -like 'AAPT2*') {
            $Script:LabelCache[$item.RawRecord.CacheKey] = [PSCustomObject]@{
                CommonName         = $item.CommonName
                VersionName        = $item.VersionName
                VersionCode        = $item.VersionCode
                MinSdk             = $item.MinSdk
                TargetSdk          = $item.TargetSdk
                LaunchableActivity = $item.LaunchableActivity
            }
        }
        $Script:ScanDoneCount++
        $drained++
    }

    $pct = if ($Script:ScanTotalCount -gt 0) {
        [Math]::Min(100, [int](($Script:ScanDoneCount * 100) / $Script:ScanTotalCount))
    } else { 100 }
    $Script:ProgressBar.Value = $pct
    $Script:StatusLabel.Text = "Resolving common app names via aapt2... $($Script:ScanDoneCount) / $($Script:ScanTotalCount)"

    $allDone = $true
    if ($null -ne $Script:ActiveHandles) {
        foreach ($h in $Script:ActiveHandles) {
            if (-not $h.Async.IsCompleted) {
                $allDone = $false
                break
            }
        }
    }

    if ($allDone -and $Script:ActiveQueue.IsEmpty) {
        Stop-ActiveScan -GracefulWait
        Save-LabelCache -CacheFilePath $Script:Paths.CacheFilePath -Cache $Script:LabelCache
        $Script:ProgressBar.Value = 100
        Write-ActionLog "Scan complete ($($Script:ScanDoneCount) resolved via aapt2, total loaded: $($Script:PackageMap.Count))." 'OK'
        Apply-FilterAndSort
    }
    elseif ($drained -gt 0 -and ($Script:ScanDoneCount % 15 -eq 0)) {
        Apply-FilterAndSort
    }
})

function Start-PackageScan {
    param([switch]$ForceRescan)

    if ($Script:IsScanning) {
        Stop-ActiveScan
        Write-ActionLog 'Scan cancelled by user.' 'WARN'
    }

    $scope = Get-ActiveScope
    $noCache = $Script:CbBypassCache.Checked
    $adbOnlyMode = $Script:CbAdbOnly.Checked -or [string]::IsNullOrWhiteSpace($Script:Paths.Aapt2Exe)
    $includeUninst = $Script:CbIncludeUninstalled.Checked

    if ($ForceRescan) {
        $Script:PackageMap.Clear()
    }
    $Script:LabelCache = Import-LabelCache -CacheFilePath $Script:Paths.CacheFilePath

    $Script:IsScanning = $true
    $Script:StatusLabel.Text = "Querying ADB package list ($scope, User $($Script:CurrentUserId))..."
    $Script:ProgressBar.Value = 5
    $Script:StatusLabel.Refresh()
    $Script:ProgressBar.Refresh()

    try {
        $rawRecords = Get-AdbRawPackageRecords `
            -AdbExe $Script:Paths.AdbExe `
            -Serial $Script:ActiveDevice.Serial `
            -UserId $Script:CurrentUserId `
            -Scope $scope `
            -IncludeUninstalled:$includeUninst
    }
    catch {
        $Script:IsScanning = $false
        throw
    }

    $uncached = New-Object 'System.Collections.Generic.List[object]'
    $cachedHits = 0

    foreach ($rec in $rawRecords) {
        if (-not $ForceRescan -and $Script:PackageMap.ContainsKey($rec.PackageName) -and -not $noCache) {
            $existing = $Script:PackageMap[$rec.PackageName]
            if ($existing.CacheKey -eq $rec.CacheKey -and ($adbOnlyMode -or $existing.LabelSource -ne 'ADB-Only')) {
                $existing.State = $rec.State
                continue
            }
        }

        if (-not $noCache -and $Script:LabelCache.ContainsKey($rec.CacheKey)) {
            $c = $Script:LabelCache[$rec.CacheKey]
            $Script:PackageMap[$rec.PackageName] = New-ResolvedPackageObject `
                -RawRecord $rec `
                -CommonName $c.CommonName `
                -VersionName $c.VersionName `
                -VersionCode $c.VersionCode `
                -MinSdk $c.MinSdk `
                -TargetSdk $c.TargetSdk `
                -LaunchableActivity $c.LaunchableActivity `
                -LabelSource 'Cache'
            $cachedHits++
        }
        elseif ($adbOnlyMode -or [string]::IsNullOrWhiteSpace($rec.BaseApkPath)) {
            $Script:PackageMap[$rec.PackageName] = New-ResolvedPackageObject `
                -RawRecord $rec `
                -CommonName $rec.PackageName `
                -VersionName '' `
                -VersionCode $rec.VersionCode `
                -MinSdk '' `
                -TargetSdk '' `
                -LaunchableActivity '' `
                -LabelSource 'ADB-Only'
        }
        else {
            [void]$uncached.Add($rec)
        }
    }

    if ($uncached.Count -eq 0) {
        $Script:IsScanning = $false
        Apply-FilterAndSort
        $Script:ProgressBar.Value = 100
        Write-ActionLog "Loaded $($rawRecords.Count) package(s) ($cachedHits from cache, mode=$(if ($adbOnlyMode) {'ADB-Only'} else {'Cache/AAPT2'}))." 'OK'
        return
    }

    Apply-FilterAndSort

    Write-ActionLog "Enumerated $($rawRecords.Count) package(s) ($cachedHits cached); resolving $($uncached.Count) via aapt2..."
    $Script:IsScanning = $true
    $Script:ScanTotalCount = $uncached.Count
    $Script:ScanDoneCount = 0
    $Script:ProgressBar.Value = 0
    $Script:ScanBtn.Text = 'Cancel Scan'
    $Script:ScanBtn.BackColor = $ClrAccentDanger

    $Script:ActiveQueue = New-Object 'System.Collections.Concurrent.ConcurrentQueue[object]'
    $Script:ActiveSyncState = [hashtable]::Synchronized(@{ Cancel = $false })
    $Script:ActiveRunspacePool = [runspacefactory]::CreateRunspacePool(1, 6)
    $Script:ActiveRunspacePool.Open()
    $Script:ActiveHandles = New-Object 'System.Collections.Generic.List[object]'

    foreach ($rec in $uncached) {
        $ps = [powershell]::Create().AddScript($Script:Aapt2WorkerScript)
        [void]$ps.AddArgument($rec).AddArgument($Script:Paths.AdbExe).AddArgument($Script:Paths.Aapt2Exe).AddArgument($Script:ActiveDevice.Serial).AddArgument($Script:DeviceMeta.Locale).AddArgument($Script:ActiveQueue).AddArgument($Script:ActiveSyncState)
        $ps.RunspacePool = $Script:ActiveRunspacePool
        [void]$Script:ActiveHandles.Add([PSCustomObject]@{ PS = $ps; Async = $ps.BeginInvoke() })
    }

    $Script:PollTimer.Start()
}

function Ensure-ScopeAndScan {
    Update-ScopeToggleVisuals
    $scope = Get-ActiveScope
    $hasThird = $false
    $hasSys = $false
    foreach ($v in $Script:PackageMap.Values) {
        if ($v.PackageType -eq 'ThirdParty') { $hasThird = $true }
        elseif ($v.PackageType -eq 'System') { $hasSys = $true }
        if ($hasThird -and $hasSys) { break }
    }

    $needsFetch = ($scope -eq 'ThirdParty' -and -not $hasThird) -or
                  ($scope -eq 'System' -and -not $hasSys) -or
                  ($scope -eq 'Both' -and (-not $hasThird -or -not $hasSys))

    if ($needsFetch) {
        Start-PackageScan
    }
    else {
        Apply-FilterAndSort
    }
}

function Get-ExportTargetPackages {
    if ($Script:CbExportSelectedOnly.Checked) {
        $sel = Get-SelectedPackageObjects
        if ($sel.Count -eq 0) {
            [void][System.Windows.Forms.MessageBox]::Show($Script:MainForm, "No packages are selected. Select one or more rows, or uncheck 'Scope GridView/Export to Selected Only'.", 'Nothing Selected', 'OK', 'Information')
            return @()
        }
        return $sel
    }
    $vis = Get-VisiblePackageObjects
    if ($vis.Count -eq 0) {
        [void][System.Windows.Forms.MessageBox]::Show($Script:MainForm, 'No packages are currently visible to view or export.', 'Empty List', 'OK', 'Information')
        return @()
    }
    return $vis
}

#endregion GUI Helper & Controller Functions

#region Event Handlers

$Script:RbThirdParty.Add_CheckedChanged({
    if ($Script:RbThirdParty.Checked) { Ensure-ScopeAndScan }
})
$Script:RbSystem.Add_CheckedChanged({
    if ($Script:RbSystem.Checked) { Ensure-ScopeAndScan }
})
$Script:RbBoth.Add_CheckedChanged({
    if ($Script:RbBoth.Checked) { Ensure-ScopeAndScan }
})

$Script:ScanBtn.Add_Click({
    if ($Script:IsScanning) {
        Stop-ActiveScan
        Write-ActionLog 'Scan cancelled by user.' 'WARN'
        Apply-FilterAndSort
    }
    else {
        Start-PackageScan -ForceRescan
    }
})

$Script:CbIncludeUninstalled.Add_CheckedChanged({ Start-PackageScan })
$Script:CbAdbOnly.Add_CheckedChanged({
    if (-not $Script:CbAdbOnly.Checked) { Start-PackageScan }
})

$Script:UserComboBox.Add_SelectedIndexChanged({
    if ($Script:SuppressFilterEvent) { return }
    if ($null -ne $Script:UserComboBox.SelectedItem) {
        $Script:CurrentUserId = $Script:UserComboBox.SelectedItem.Id
        Write-ActionLog "Switched target Android profile to $($Script:UserComboBox.SelectedItem.Display)."
        Start-PackageScan -ForceRescan
    }
})

$Script:SwitchDeviceBtn.Add_Click({
    if ($Script:IsScanning) { Stop-ActiveScan }
    $newDev = Resolve-TargetAdbDevice `
        -AdbExe $Script:Paths.AdbExe `
        -GetAdbDeviceScript $Script:Paths.GetAdbDeviceScript `
        -IncludeEmulator:$Script:EmulatorCheckBox.Checked
    if ($null -eq $newDev) {
        [void][System.Windows.Forms.MessageBox]::Show($Script:MainForm, 'No working Android device was found.', 'Device Switch Failed', 'OK', 'Warning')
        return
    }
    $Script:ActiveDevice = $newDev
    $Script:DeviceMeta = Get-DeviceMetadataAndUsers -AdbExe $Script:Paths.AdbExe -Serial $newDev.Serial
    Update-DeviceBarUi
    Write-ActionLog "Connected to $($newDev.Serial) [$($newDev.ConnectionMethod)]." 'OK'
    Start-PackageScan -ForceRescan
})

$Script:WirelessAdbBtn.Add_Click({
    Show-WirelessAdbDialog
    $Script:SwitchDeviceBtn.PerformClick()
})

$Script:SearchTextBox.Add_TextChanged({ Apply-FilterAndSort })
$Script:ClearSearchBtn.Add_Click({ $Script:SearchTextBox.Clear(); $Script:SearchTextBox.Focus() })
$Script:FilterComboBox.Add_SelectedIndexChanged({ Apply-FilterAndSort })
$Script:SortComboBox.Add_SelectedIndexChanged({ Apply-FilterAndSort })

$Script:PackagesListBox.Add_SelectedIndexChanged({
    if (-not $Script:SuppressSelectSync) {
        Update-InspectorAndActionState
    }
})

$Script:PackagesListBox.Add_KeyDown({
    param($sender, $e)
    if ($e.Control -and $e.KeyCode -eq [System.Windows.Forms.Keys]::A) {
        $Script:BtnSelectAll.PerformClick()
        $e.SuppressKeyPress = $true
    }
})

$Script:BtnSelectAll.Add_Click({
    $Script:SuppressSelectSync = $true
    $Script:PackagesListBox.BeginUpdate()
    try {
        for ($i = 0; $i -lt $Script:PackagesListBox.Items.Count; $i++) {
            $Script:PackagesListBox.SetSelected($i, $true)
        }
    }
    finally {
        $Script:PackagesListBox.EndUpdate()
        $Script:SuppressSelectSync = $false
    }
    Update-InspectorAndActionState
})

$Script:BtnSelectNone.Add_Click({
    $Script:PackagesListBox.ClearSelected()
    Update-InspectorAndActionState
})

$Script:BtnInvertSel.Add_Click({
    $Script:SuppressSelectSync = $true
    $Script:PackagesListBox.BeginUpdate()
    try {
        for ($i = 0; $i -lt $Script:PackagesListBox.Items.Count; $i++) {
            $Script:PackagesListBox.SetSelected($i, -not $Script:PackagesListBox.GetSelected($i))
        }
    }
    finally {
        $Script:PackagesListBox.EndUpdate()
        $Script:SuppressSelectSync = $false
    }
    Update-InspectorAndActionState
})

$Script:CbSimpleMulti.Add_CheckedChanged({
    $prev = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($s in $Script:PackagesListBox.SelectedItems) { [void]$prev.Add($s.PackageName) }
    $Script:SuppressSelectSync = $true
    try {
        $Script:PackagesListBox.SelectionMode = if ($Script:CbSimpleMulti.Checked) {
            [System.Windows.Forms.SelectionMode]::MultiSimple
        } else {
            [System.Windows.Forms.SelectionMode]::MultiExtended
        }
        for ($i = 0; $i -lt $Script:PackagesListBox.Items.Count; $i++) {
            if ($prev.Contains($Script:PackagesListBox.Items[$i].PackageName)) {
                $Script:PackagesListBox.SetSelected($i, $true)
            }
        }
    }
    finally {
        $Script:SuppressSelectSync = $false
    }
    Update-InspectorAndActionState
})

$Script:BtnGridView.Add_Click({
    $targets = Get-ExportTargetPackages
    if ($targets.Count -eq 0) { return }
    try {
        $picked = Get-ExportProjectedObjects -Packages $targets |
            Out-GridView -Title "Installed Android Apps ($($targets.Count)) - Select rows & click OK to sync ListBox selection" -OutputMode Multiple
        if ($picked) {
            $pickedSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
            foreach ($row in @($picked)) { [void]$pickedSet.Add($row.PackageName) }
            $Script:SuppressSelectSync = $true
            $Script:PackagesListBox.BeginUpdate()
            try {
                $Script:PackagesListBox.ClearSelected()
                for ($i = 0; $i -lt $Script:PackagesListBox.Items.Count; $i++) {
                    if ($pickedSet.Contains($Script:PackagesListBox.Items[$i].PackageName)) {
                        $Script:PackagesListBox.SetSelected($i, $true)
                    }
                }
            }
            finally {
                $Script:PackagesListBox.EndUpdate()
                $Script:SuppressSelectSync = $false
            }
            Update-InspectorAndActionState
            Write-ActionLog "Synced $($pickedSet.Count) selection(s) from Out-GridView." 'OK'
        }
    }
    catch {
        Write-ActionLog "Out-GridView failed: $($_.Exception.Message)" 'ERR'
        [void][System.Windows.Forms.MessageBox]::Show($Script:MainForm, "Out-GridView failed: $($_.Exception.Message)", 'Out-GridView Error', 'OK', 'Error')
    }
})

$Script:BtnCopyInfo.Add_Click({
    $sel = Get-SelectedPackageObjects
    if ($sel.Count -eq 0) { return }
    $lines = $sel | ForEach-Object { "$($_.CommonName)`t$($_.PackageName)`t$($_.VersionName)`t$($_.State)" }
    [System.Windows.Forms.Clipboard]::SetText(($lines -join [Environment]::NewLine))
    Write-ActionLog "Copied $($sel.Count) package row(s) to clipboard." 'OK'
})

$Script:BtnExportCsv.Add_Click({
    $targets = Get-ExportTargetPackages
    if ($targets.Count -eq 0) { return }
    $sfd = New-Object System.Windows.Forms.SaveFileDialog
    try {
        $sfd.Title = 'Export Package List as CSV'
        $sfd.Filter = 'CSV Files (*.csv)|*.csv|All Files (*.*)|*.*'
        $sfd.InitialDirectory = $Script:Paths.DefaultOutputDir
        $modelSafe = Get-SafeFileName -Name ($Script:DeviceMeta.Model)
        $sfd.FileName = "AndroidApps_${modelSafe}_$(Get-ActiveScope)_$(Get-Date -Format 'yyyyMMdd_HHmmss').csv"
        if ($sfd.ShowDialog($Script:MainForm) -eq [System.Windows.Forms.DialogResult]::OK) {
            Export-PackagesToCsv -Packages $targets -FilePath $sfd.FileName
            Write-ActionLog "Exported $($targets.Count) row(s) to CSV: $($sfd.FileName)" 'OK'
            [void][System.Windows.Forms.MessageBox]::Show($Script:MainForm, "Exported $($targets.Count) package(s) to:`n$($sfd.FileName)", 'CSV Export Complete', 'OK', 'Information')
        }
    }
    finally { $sfd.Dispose() }
})

$Script:BtnExportJson.Add_Click({
    $targets = Get-ExportTargetPackages
    if ($targets.Count -eq 0) { return }
    $sfd = New-Object System.Windows.Forms.SaveFileDialog
    try {
        $sfd.Title = 'Export Package List as JSON'
        $sfd.Filter = 'JSON Files (*.json)|*.json|All Files (*.*)|*.*'
        $sfd.InitialDirectory = $Script:Paths.DefaultOutputDir
        $modelSafe = Get-SafeFileName -Name ($Script:DeviceMeta.Model)
        $sfd.FileName = "AndroidApps_${modelSafe}_$(Get-ActiveScope)_$(Get-Date -Format 'yyyyMMdd_HHmmss').json"
        if ($sfd.ShowDialog($Script:MainForm) -eq [System.Windows.Forms.DialogResult]::OK) {
            Get-ExportProjectedObjects -Packages $targets | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $sfd.FileName -Encoding UTF8
            Write-ActionLog "Exported $($targets.Count) row(s) to JSON: $($sfd.FileName)" 'OK'
            [void][System.Windows.Forms.MessageBox]::Show($Script:MainForm, "Exported $($targets.Count) package(s) to:`n$($sfd.FileName)", 'JSON Export Complete', 'OK', 'Information')
        }
    }
    finally { $sfd.Dispose() }
})

$Script:BtnPullApks.Add_Click({
    $sel = Get-SelectedPackageObjects
    if ($sel.Count -eq 0) { return }

    $fbd = New-Object System.Windows.Forms.FolderBrowserDialog
    try {
        $fbd.Description = "Choose destination folder to save $($sel.Count) selected APK(s)"
        $fbd.ShowNewFolderButton = $true
        $fbd.SelectedPath = $Script:Paths.DefaultOutputDir
        if ($fbd.ShowDialog($Script:MainForm) -ne [System.Windows.Forms.DialogResult]::OK) { return }

        $destRoot = $fbd.SelectedPath
        $includeSplits = $Script:CbIncludeSplits.Checked
        $serial = $Script:ActiveDevice.Serial
        $uid = $Script:CurrentUserId
        $okCount = 0
        $failCount = 0

        $Script:ProgressBar.Value = 0
        for ($i = 0; $i -lt $sel.Count; $i++) {
            $pkg = $sel[$i]
            $Script:StatusLabel.Text = "Pulling ($($i + 1)/$($sel.Count)): $($pkg.CommonName)..."
            $Script:StatusLabel.Refresh()
            $Script:ProgressBar.Refresh()

            $pathRes = Invoke-ExternalProcess -Executable $Script:Paths.AdbExe -Arguments @('-s', $serial, 'shell', "pm path --user $uid $($pkg.PackageName) 2>/dev/null || pm path $($pkg.PackageName)") -TimeoutMs 10000
            $remotePaths = @($pathRes.StdOut -split '\r?\n' | Where-Object { $_ -match '^package:' } | ForEach-Object { $_.Trim() -replace '^package:', '' })
            if ($remotePaths.Count -eq 0 -and -not [string]::IsNullOrWhiteSpace($pkg.BaseApkPath)) {
                $remotePaths = @($pkg.BaseApkPath)
            }

            if ($remotePaths.Count -eq 0) {
                Write-ActionLog "No APK path found on device for $($pkg.PackageName)." 'WARN'
                $failCount++
                continue
            }

            $safeLabel = Get-SafeFileName -Name $pkg.CommonName
            $baseTitle = if ($pkg.CommonName -ne $pkg.PackageName) { "$safeLabel ($($pkg.PackageName))" } else { $pkg.PackageName }

            if ($includeSplits -and $remotePaths.Count -gt 1) {
                $pkgDir = Join-Path -Path $destRoot -ChildPath $baseTitle
                $null = New-Item -Path $pkgDir -ItemType Directory -Force
                $splitOk = $true
                foreach ($rp in $remotePaths) {
                    $leaf = Split-Path -Path $rp -Leaf
                    $localApk = Join-Path -Path $pkgDir -ChildPath $leaf
                    $pullRes = Invoke-ExternalProcess -Executable $Script:Paths.AdbExe -Arguments @('-s', $serial, 'pull', $rp, $localApk) -TimeoutMs 60000
                    if ($pullRes.ExitCode -ne 0) {
                        $splitOk = $false
                        Write-ActionLog "Failed pulling split $rp -> $($pullRes.StdErr) $($pullRes.StdOut)" 'ERR'
                    }
                }
                if ($splitOk) {
                    $okCount++
                    Write-ActionLog "Pulled $($remotePaths.Count) split APK(s) for $($pkg.PackageName) -> $pkgDir" 'OK'
                } else { $failCount++ }
            }
            else {
                $localApk = Join-Path -Path $destRoot -ChildPath "$baseTitle.apk"
                $pullRes = Invoke-ExternalProcess -Executable $Script:Paths.AdbExe -Arguments @('-s', $serial, 'pull', $remotePaths[0], $localApk) -TimeoutMs 60000
                if ($pullRes.ExitCode -eq 0) {
                    $okCount++
                    Write-ActionLog "Pulled $($pkg.PackageName) -> $localApk" 'OK'
                }
                else {
                    $failCount++
                    Write-ActionLog "Pull failed for $($pkg.PackageName): $($pullRes.StdErr) $($pullRes.StdOut)" 'ERR'
                }
            }

            $Script:ProgressBar.Value = [int]((($i + 1) * 100) / $sel.Count)
        }

        $Script:StatusLabel.Text = "Pull complete: $okCount succeeded, $failCount failed."
        $openChoice = [System.Windows.Forms.MessageBox]::Show($Script:MainForm, "Pulled $okCount package(s) ($failCount failed) to:`n$destRoot`n`nOpen destination folder now?", 'APK Pull Complete', 'YesNo', 'Information')
        if ($openChoice -eq [System.Windows.Forms.DialogResult]::Yes) {
            Start-Process 'explorer.exe' -ArgumentList "`"$destRoot`""
        }
    }
    finally { $fbd.Dispose() }
})

$Script:BtnInstallApk.Add_Click({
    $ofd = New-Object System.Windows.Forms.OpenFileDialog
    try {
        $ofd.Title = 'Select APK (or multiple Split APKs for one app) to Install'
        $ofd.Filter = 'Android Packages (*.apk)|*.apk|All Files (*.*)|*.*'
        $ofd.Multiselect = $true
        $ofd.InitialDirectory = $Script:Paths.DefaultOutputDir
        if (-not [string]::IsNullOrWhiteSpace($env:Selected_Files)) {
            $firstApk = ($env:Selected_Files -split '\r?\n' | Where-Object { $_ -match '\.apk$' } | Select-Object -First 1)
            if ($firstApk -and (Test-Path -LiteralPath $firstApk -PathType Leaf)) {
                $ofd.InitialDirectory = Split-Path -Path $firstApk -Parent
                $ofd.FileName = Split-Path -Path $firstApk -Leaf
            }
        }
        if ($ofd.ShowDialog($Script:MainForm) -ne [System.Windows.Forms.DialogResult]::OK) { return }

        $files = @($ofd.FileNames)
        $isMultiple = ($files.Count -gt 1)
        $confirm = Show-DarkConfirmDialog `
            -Title 'Install APK(s) via ADB' `
            -Headline ("Install $($files.Count) APK file(s)" + $(if ($isMultiple) { ' as a single Split-APK bundle (install-multiple)?' } else { '?' })) `
            -DetailsText ($files -join [Environment]::NewLine) `
            -ConfirmButtonText 'Install' `
            -ConfirmColor $ClrAccentGreen `
            -OptionLabels @(
                'Replace existing app (-r)',
                'Grant all runtime permissions (-g)',
                'Allow test packages (-t)',
                'Allow version downgrade (-d)'
            ) `
            -OptionDefaults @($true, $false, $false, $false)

        if (-not $confirm.Confirmed) { return }

        $adbArgs = New-Object 'System.Collections.Generic.List[string]'
        [void]$adbArgs.Add('-s'); [void]$adbArgs.Add($Script:ActiveDevice.Serial)
        [void]$adbArgs.Add($(if ($isMultiple) { 'install-multiple' } else { 'install' }))
        [void]$adbArgs.Add('--user'); [void]$adbArgs.Add([string]$Script:CurrentUserId)
        if ($confirm.Options[0]) { [void]$adbArgs.Add('-r') }
        if ($confirm.Options[1]) { [void]$adbArgs.Add('-g') }
        if ($confirm.Options[2]) { [void]$adbArgs.Add('-t') }
        if ($confirm.Options[3]) { [void]$adbArgs.Add('-d') }
        foreach ($f in $files) { [void]$adbArgs.Add($f) }

        $Script:StatusLabel.Text = 'Installing APK(s) on device...'
        $Script:StatusLabel.Refresh()
        $res = Invoke-ExternalProcess -Executable $Script:Paths.AdbExe -Arguments $adbArgs.ToArray() -TimeoutMs 120000
        $out = ("$($res.StdOut) $($res.StdErr)").Trim()
        if ($res.ExitCode -eq 0 -and $out -match '(?i)Success') {
            Write-ActionLog "Install succeeded: $out" 'OK'
            [void][System.Windows.Forms.MessageBox]::Show($Script:MainForm, "Installation succeeded:`n$out", 'Install Complete', 'OK', 'Information')
            Start-PackageScan
        }
        else {
            Write-ActionLog "Install failed: $out" 'ERR'
            [void][System.Windows.Forms.MessageBox]::Show($Script:MainForm, "Installation failed:`n$out", 'Install Failed', 'OK', 'Error')
        }
    }
    finally { $ofd.Dispose() }
})

$Script:BtnUninstall.Add_Click({
    $sel = Get-SelectedPackageObjects
    if ($sel.Count -eq 0) { return }

    $hasSystem = @($sel | Where-Object { $_.PackageType -eq 'System' }).Count -gt 0
    $listText = ($sel | ForEach-Object { "[$($_.PackageType)] $($_.CommonName)  ($($_.PackageName))" }) -join [Environment]::NewLine
    $warnNote = if ($hasSystem) {
        "WARNING: Selection includes SYSTEM package(s). Using '--user $($Script:CurrentUserId)' safely debloats system apps for the current user without root (recoverable via Restore)."
    } else {
        "Confirm uninstalling $($sel.Count) package(s) from $($Script:ActiveDevice.Serial):"
    }

    $confirm = Show-DarkConfirmDialog `
        -Title 'Confirm Package Uninstall' `
        -Headline $warnNote `
        -DetailsText $listText `
        -ConfirmButtonText "Uninstall ($($sel.Count))" `
        -ConfirmColor $ClrAccentDanger `
        -OptionLabels @(
            'Keep app data & cache (-k)',
            "Uninstall for User $($Script:CurrentUserId) only (--user $($Script:CurrentUserId))"
        ) `
        -OptionDefaults @($false, $hasSystem)

    if (-not $confirm.Confirmed) { return }

    $keepData = $confirm.Options[0]
    $userOnly = $confirm.Options[1]
    $serial = $Script:ActiveDevice.Serial
    $uid = $Script:CurrentUserId
    $ok = 0; $fail = 0

    foreach ($pkg in $sel) {
        $argsList = New-Object 'System.Collections.Generic.List[string]'
        [void]$argsList.Add('-s'); [void]$argsList.Add($serial)
        if ($userOnly -or $pkg.PackageType -eq 'System') {
            $cmdParts = @('pm', 'uninstall')
            if ($keepData) { $cmdParts += '-k' }
            $cmdParts += @('--user', [string]$uid, $pkg.PackageName)
            [void]$argsList.Add('shell')
            [void]$argsList.Add(($cmdParts -join ' '))
        }
        else {
            [void]$argsList.Add('uninstall')
            if ($keepData) { [void]$argsList.Add('-k') }
            [void]$argsList.Add($pkg.PackageName)
        }

        $res = Invoke-ExternalProcess -Executable $Script:Paths.AdbExe -Arguments $argsList.ToArray() -TimeoutMs 25000
        $out = ("$($res.StdOut) $($res.StdErr)").Trim()
        if ($res.ExitCode -eq 0 -and $out -match '(?i)Success') {
            $ok++
            Write-ActionLog "Uninstalled $($pkg.PackageName): $out" 'OK'
            if ($userOnly -or $keepData -or $pkg.PackageType -eq 'System') {
                $pkg.State = 'Uninstalled'
            }
            else {
                $Script:PackageMap.Remove($pkg.PackageName)
            }
        }
        else {
            $fail++
            Write-ActionLog "Uninstall failed for $($pkg.PackageName): $out" 'ERR'
        }
    }

    Apply-FilterAndSort
    [void][System.Windows.Forms.MessageBox]::Show($Script:MainForm, "Uninstall finished: $ok succeeded, $fail failed.", 'Uninstall Complete', 'OK', $(if ($fail -gt 0) { 'Warning' } else { 'Information' }))
})

$Script:BtnRestoreSystem.Add_Click({
    $sel = Get-SelectedPackageObjects
    if ($sel.Count -eq 0) { return }

    $ok = 0; $fail = 0
    foreach ($pkg in $sel) {
        $res = Invoke-ExternalProcess -Executable $Script:Paths.AdbExe -Arguments @('-s', $Script:ActiveDevice.Serial, 'shell', "cmd package install-existing --user $($Script:CurrentUserId) $($pkg.PackageName)") -TimeoutMs 15000
        $out = ("$($res.StdOut) $($res.StdErr)").Trim()
        if ($res.ExitCode -eq 0 -and $out -match '(?i)installed') {
            $ok++
            $pkg.State = 'Enabled'
            Write-ActionLog "Restored $($pkg.PackageName) for User $($Script:CurrentUserId): $out" 'OK'
        }
        else {
            $fail++
            Write-ActionLog "Restore failed for $($pkg.PackageName): $out" 'ERR'
        }
    }
    Apply-FilterAndSort
    [void][System.Windows.Forms.MessageBox]::Show($Script:MainForm, "Restore complete: $ok succeeded, $fail failed.", 'Restore Uninstalled Apps', 'OK', 'Information')
})

$Script:BtnUninstallUpdate.Add_Click({
    $sel = Get-SelectedPackageObjects
    if ($sel.Count -eq 0) { return }

    $sysTargets = @($sel | Where-Object { $_.PackageType -eq 'System' })
    if ($sysTargets.Count -eq 0) {
        [void][System.Windows.Forms.MessageBox]::Show($Script:MainForm, 'Select one or more System packages to revert updates back to their /system factory APK.', 'System Package Required', 'OK', 'Information')
        return
    }
    $conf = [System.Windows.Forms.MessageBox]::Show($Script:MainForm, "Revert installed updates for $($sysTargets.Count) system package(s) back to factory ROM version?", 'Uninstall System Updates', 'YesNo', 'Warning')
    if ($conf -ne [System.Windows.Forms.DialogResult]::Yes) { return }

    foreach ($pkg in $sysTargets) {
        $res = Invoke-ExternalProcess -Executable $Script:Paths.AdbExe -Arguments @('-s', $Script:ActiveDevice.Serial, 'shell', "pm uninstall-system-updates $($pkg.PackageName)") -TimeoutMs 20000
        $out = ("$($res.StdOut) $($res.StdErr)").Trim()
        Write-ActionLog "pm uninstall-system-updates $($pkg.PackageName) -> $out"
    }
    Start-PackageScan -ForceRescan
})

$Script:BtnClearCache.Add_Click({
    $sel = Get-SelectedPackageObjects
    if ($sel.Count -eq 0) { return }

    $ok = 0; $secDenied = $false; $fail = 0
    foreach ($pkg in $sel) {
        $res = Invoke-ExternalProcess -Executable $Script:Paths.AdbExe -Arguments @('-s', $Script:ActiveDevice.Serial, 'shell', "cmd package clear --user $($Script:CurrentUserId) --cache-only $($pkg.PackageName)") -TimeoutMs 15000
        $out = ("$($res.StdOut) $($res.StdErr)").Trim()
        if ($res.ExitCode -eq 0 -and $out -match '(?i)Success') {
            $ok++
            Write-ActionLog "Cleared cache for $($pkg.PackageName)." 'OK'
        }
        elseif ($out -match '(?i)SecurityException|not allowed|permission') {
            $secDenied = $true
            $fail++
            Write-ActionLog "Per-app --cache-only denied by Android without root for $($pkg.PackageName): $out" 'WARN'
        }
        else {
            $fail++
            Write-ActionLog "Clear cache failed for $($pkg.PackageName): $out" 'ERR'
        }
    }

    if ($secDenied -and $ok -eq 0) {
        $trimChoice = [System.Windows.Forms.MessageBox]::Show(
            $Script:MainForm,
            "Android restricted per-app 'pm clear --cache-only' on this non-root device.`n`nWould you like to run device-wide 'pm trim-caches 999G' instead (safely trims cached files across apps without root), or open App Info on phone?",
            'Cache Clear Restriction',
            'YesNo',
            'Question'
        )
        if ($trimChoice -eq [System.Windows.Forms.DialogResult]::Yes) {
            $tr = Invoke-ExternalProcess -Executable $Script:Paths.AdbExe -Arguments @('-s', $Script:ActiveDevice.Serial, 'shell', 'pm trim-caches 999G') -TimeoutMs 30000
            Write-ActionLog "pm trim-caches 999G -> Exit=$($tr.ExitCode) $($tr.StdOut.Trim()) $($tr.StdErr.Trim())" 'OK'
        }
    }
    else {
        [void][System.Windows.Forms.MessageBox]::Show($Script:MainForm, "Clear cache finished: $ok succeeded, $fail failed.", 'Clear Cache', 'OK', 'Information')
    }
})

$Script:BtnClearData.Add_Click({
    $sel = Get-SelectedPackageObjects
    if ($sel.Count -eq 0) { return }
    $listText = ($sel | ForEach-Object { "$($_.CommonName) ($($_.PackageName))" }) -join [Environment]::NewLine
    $confirm = Show-DarkConfirmDialog `
        -Title 'Confirm Clear App Data' `
        -Headline "PERMANENTLY erase all app data, accounts, settings, and caches for $($sel.Count) package(s)?" `
        -DetailsText $listText `
        -ConfirmButtonText "Clear Data ($($sel.Count))" `
        -ConfirmColor $ClrAccentWarn

    if (-not $confirm.Confirmed) { return }

    $ok = 0; $fail = 0
    foreach ($pkg in $sel) {
        $res = Invoke-ExternalProcess -Executable $Script:Paths.AdbExe -Arguments @('-s', $Script:ActiveDevice.Serial, 'shell', "pm clear --user $($Script:CurrentUserId) $($pkg.PackageName)") -TimeoutMs 15000
        $out = ("$($res.StdOut) $($res.StdErr)").Trim()
        if ($res.ExitCode -eq 0 -and $out -match '(?i)Success') {
            $ok++
            Write-ActionLog "Cleared data for $($pkg.PackageName)." 'OK'
        }
        else {
            $fail++
            Write-ActionLog "Clear data failed for $($pkg.PackageName): $out" 'ERR'
        }
    }
    [void][System.Windows.Forms.MessageBox]::Show($Script:MainForm, "Clear data finished: $ok succeeded, $fail failed.", 'Clear Data', 'OK', $(if ($fail -gt 0) { 'Warning' } else { 'Information' }))
})

$Script:BtnDisablePkg.Add_Click({
    $sel = Get-SelectedPackageObjects
    if ($sel.Count -eq 0) { return }
    $hasSystem = @($sel | Where-Object { $_.PackageType -eq 'System' }).Count -gt 0
    if ($hasSystem) {
        $c = [System.Windows.Forms.MessageBox]::Show($Script:MainForm, "Selection includes System package(s). Disabling critical system packages may cause instability.`n`nContinue disabling $($sel.Count) package(s)?", 'Confirm Disable', 'YesNo', 'Warning')
        if ($c -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    }

    $ok = 0; $fail = 0
    foreach ($pkg in $sel) {
        $res = Invoke-ExternalProcess -Executable $Script:Paths.AdbExe -Arguments @('-s', $Script:ActiveDevice.Serial, 'shell', "pm disable-user --user $($Script:CurrentUserId) $($pkg.PackageName)") -TimeoutMs 12000
        $out = ("$($res.StdOut) $($res.StdErr)").Trim()
        if ($res.ExitCode -eq 0 -and $out -match '(?i)new state:\s*disabled') {
            $ok++
            $pkg.State = 'Disabled'
            Write-ActionLog "Disabled $($pkg.PackageName): $out" 'OK'
        }
        else {
            $fail++
            Write-ActionLog "Disable failed for $($pkg.PackageName): $out" 'ERR'
        }
    }
    Apply-FilterAndSort
    Write-ActionLog "Disable summary: $ok succeeded, $fail failed."
})

$Script:BtnEnablePkg.Add_Click({
    $sel = Get-SelectedPackageObjects
    if ($sel.Count -eq 0) { return }
    $ok = 0; $fail = 0
    foreach ($pkg in $sel) {
        $res = Invoke-ExternalProcess -Executable $Script:Paths.AdbExe -Arguments @('-s', $Script:ActiveDevice.Serial, 'shell', "pm enable --user $($Script:CurrentUserId) $($pkg.PackageName)") -TimeoutMs 12000
        $out = ("$($res.StdOut) $($res.StdErr)").Trim()
        if ($res.ExitCode -eq 0 -and $out -match '(?i)new state:\s*enabled') {
            $ok++
            $pkg.State = 'Enabled'
            Write-ActionLog "Enabled $($pkg.PackageName): $out" 'OK'
        }
        else {
            $fail++
            Write-ActionLog "Enable failed for $($pkg.PackageName): $out" 'ERR'
        }
    }
    Apply-FilterAndSort
    Write-ActionLog "Enable summary: $ok succeeded, $fail failed."
})

$Script:BtnForceStop.Add_Click({
    $sel = Get-SelectedPackageObjects
    if ($sel.Count -eq 0) { return }
    foreach ($pkg in $sel) {
        $res = Invoke-ExternalProcess -Executable $Script:Paths.AdbExe -Arguments @('-s', $Script:ActiveDevice.Serial, 'shell', "am force-stop --user $($Script:CurrentUserId) $($pkg.PackageName)") -TimeoutMs 10000
        Write-ActionLog "am force-stop $($pkg.PackageName) (exit=$($res.ExitCode))"
    }
})

$Script:BtnLaunchApp.Add_Click({
    $sel = Get-SelectedPackageObjects
    if ($sel.Count -eq 0) { return }
    foreach ($pkg in $sel) {
        $launched = $false
        $component = if (-not [string]::IsNullOrWhiteSpace($pkg.LaunchableActivity)) {
            "$($pkg.PackageName)/$($pkg.LaunchableActivity)"
        }
        else {
            $resAct = Invoke-ExternalProcess -Executable $Script:Paths.AdbExe -Arguments @('-s', $Script:ActiveDevice.Serial, 'shell', "cmd package resolve-activity --brief --user $($Script:CurrentUserId) -a android.intent.action.MAIN -c android.intent.category.LAUNCHER $($pkg.PackageName)") -TimeoutMs 8000
            @($resAct.StdOut -split '\r?\n' | Where-Object { $_ -match '/' } | Select-Object -Last 1)[0]
        }

        if (-not [string]::IsNullOrWhiteSpace($component)) {
            $st = Invoke-ExternalProcess -Executable $Script:Paths.AdbExe -Arguments @('-s', $Script:ActiveDevice.Serial, 'shell', "am start --user $($Script:CurrentUserId) -n $($component.Trim())") -TimeoutMs 10000
            if ($st.ExitCode -eq 0 -and "$($st.StdOut) $($st.StdErr)" -notmatch '(?i)Error:') {
                $launched = $true
                Write-ActionLog "Launched $($pkg.PackageName) ($($component.Trim()))." 'OK'
            }
        }
        if (-not $launched) {
            $mk = Invoke-ExternalProcess -Executable $Script:Paths.AdbExe -Arguments @('-s', $Script:ActiveDevice.Serial, 'shell', "monkey -p $($pkg.PackageName) -c android.intent.category.LAUNCHER 1") -TimeoutMs 10000
            if ($mk.ExitCode -eq 0 -and $mk.StdOut -match 'Events injected:\s*1') {
                Write-ActionLog "Launched $($pkg.PackageName) via monkey launcher." 'OK'
            }
            else {
                Write-ActionLog "Could not launch $($pkg.PackageName): no launcher activity." 'WARN'
            }
        }
    }
})

$Script:BtnAppInfo.Add_Click({
    $sel = Get-SelectedPackageObjects
    if ($sel.Count -eq 0) { return }
    $pkg = $sel[0]
    $res = Invoke-ExternalProcess -Executable $Script:Paths.AdbExe -Arguments @('-s', $Script:ActiveDevice.Serial, 'shell', "am start --user $($Script:CurrentUserId) -a android.settings.APPLICATION_DETAILS_SETTINGS -d package:$($pkg.PackageName)") -TimeoutMs 10000
    Write-ActionLog "Opened App Info on phone for $($pkg.PackageName) (exit=$($res.ExitCode))."
})

$Script:BtnPermsDump.Add_Click({
    $sel = Get-SelectedPackageObjects
    if ($sel.Count -eq 0) { return }
    Show-PermissionsDumpsysDialog -Package $sel[0]
})

$Script:BtnCopyLog.Add_Click({
    if (-not [string]::IsNullOrWhiteSpace($Script:LogTextBox.Text)) {
        [System.Windows.Forms.Clipboard]::SetText($Script:LogTextBox.Text)
    }
})
$Script:BtnClearLog.Add_Click({ $Script:LogTextBox.Clear() })

# Wire context menu items to buttons
$ctxCopy.Add_Click({ $Script:BtnCopyInfo.PerformClick() })
$ctxGrid.Add_Click({ $Script:BtnGridView.PerformClick() })
$ctxPull.Add_Click({ $Script:BtnPullApks.PerformClick() })
$ctxInfo.Add_Click({ $Script:BtnAppInfo.PerformClick() })
$ctxPerms.Add_Click({ $Script:BtnPermsDump.PerformClick() })
$ctxStop.Add_Click({ $Script:BtnForceStop.PerformClick() })
$ctxLaunch.Add_Click({ $Script:BtnLaunchApp.PerformClick() })
$ctxUninstall.Add_Click({ $Script:BtnUninstall.PerformClick() })

$Script:MainForm.Add_FormClosing({
    Stop-ActiveScan
})

#endregion Event Handlers

# Initial setup & self-test hook
Update-DeviceBarUi
Update-ScopeToggleVisuals
Update-InspectorAndActionState
Write-ActionLog "Connected to $($Script:ActiveDevice.Serial) [$($Script:ActiveDevice.ConnectionMethod)]. ADB=$($Script:Paths.AdbExe); AAPT2=$($Script:Paths.Aapt2Exe)"

if ($SelfTestGui) {
    $Script:SelfTestTimer = New-Object System.Windows.Forms.Timer
    $Script:SelfTestTimer.Interval = 250
    $Script:SelfTestStage = 0
    $Script:SelfTestFailure = $null
    $Script:SelfTestPassed = $false

    $Script:SelfTestTimer.Add_Tick({
        try {
            if ($Script:SelfTestStage -eq 0) {
                if ($Script:IsScanning) { return }
                $tpCount = $Script:PackagesListBox.Items.Count
                if ($tpCount -le 0) {
                    throw "Expected Third-Party ListBox items > 0, got $tpCount"
                }

                # 1. Verify layout sibling controls do not overlap inside any container
                $containersToAudit = @($MainTable, $DeviceBar, $ControlsBar, $ScopeRow, $FilterRow, $ProgressRow, $SplitTable, $LeftPanel, $RightPanel, $ActionsStack, $grpView.Grid, $grpApk.Grid, $grpUninstall.Grid, $grpState.Grid, $LogPanel)
                foreach ($cont in $containersToAudit) {
                    $kids = @($cont.Controls | Where-Object { $_.Visible })
                    for ($a = 0; $a -lt $kids.Count; $a++) {
                        if ($kids[$a].Width -le 0 -or $kids[$a].Height -le 0) {
                            throw "Zero-sized control '$($kids[$a].Name)/$($kids[$a].Text)' inside container"
                        }
                        for ($b = $a + 1; $b -lt $kids.Count; $b++) {
                            $ra = $kids[$a].Bounds
                            $rb = $kids[$b].Bounds
                            if ($ra.IntersectsWith($rb)) {
                                throw "Control overlap detected: '$($kids[$a].Text)' ($ra) overlaps '$($kids[$b].Text)' ($rb)"
                            }
                        }
                    }
                }

                # 2. Exercise multi-select in ListBox & inspector sync
                $Script:PackagesListBox.ClearSelected()
                $Script:PackagesListBox.SetSelected(0, $true)
                if ($Script:PackagesListBox.Items.Count -gt 1) {
                    $Script:PackagesListBox.SetSelected(1, $true)
                }
                if ($Script:PackagesListBox.SelectedItems.Count -lt [Math]::Min(2, $Script:PackagesListBox.Items.Count)) {
                    throw "Multi-select assertion failed: SelectedItems.Count=$($Script:PackagesListBox.SelectedItems.Count)"
                }
                if ($Script:InspectorTextBox.Text -notmatch 'Multiple Packages Selected: 2') {
                    throw "Inspector did not reflect multi-selection: $($Script:InspectorTextBox.Text)"
                }

                # 3. Exercise Search filter and Clear
                $fullCount = $Script:PackagesListBox.Items.Count
                $Script:SearchTextBox.Text = 'proton'
                if ($Script:PackagesListBox.Items.Count -ge $fullCount) {
                    throw "Search filter 'proton' did not narrow list (count=$($Script:PackagesListBox.Items.Count), full=$fullCount)"
                }
                $Script:ClearSearchBtn.PerformClick()
                if ($Script:PackagesListBox.Items.Count -ne $fullCount) {
                    throw "Clear search did not restore full list ($($Script:PackagesListBox.Items.Count) vs $fullCount)"
                }

                # 4. Exercise Sort dropdown + Click-to-Toggle Multi-Select checkbox
                $Script:SortComboBox.SelectedIndex = 4
                $Script:CbSimpleMulti.Checked = $true
                if ($Script:PackagesListBox.SelectionMode -ne [System.Windows.Forms.SelectionMode]::MultiSimple) {
                    throw 'SelectionMode did not toggle to MultiSimple'
                }

                [Console]::Out.WriteLine("SELFTEST_STAGE0_OK: ThirdPartyCount=$tpCount LayoutAuditContainers=$($containersToAudit.Count)")

                # 5. Switch scope to System and wait for async scan completion
                $Script:SelfTestStage = 1
                $Script:RbSystem.Checked = $true
                return
            }

            if ($Script:SelfTestStage -eq 1) {
                if ($Script:IsScanning) { return }
                $sysCount = $Script:PackagesListBox.Items.Count
                if ($sysCount -le 0) {
                    throw "Expected System ListBox items > 0, got $sysCount"
                }
                $nonSys = @($Script:PackagesListBox.Items | Where-Object { $_.PackageType -ne 'System' })
                if ($nonSys.Count -gt 0) {
                    throw "System scope contained $($nonSys.Count) non-System item(s)!"
                }
                [Console]::Out.WriteLine("SELFTEST_STAGE1_OK: SystemCount=$sysCount")

                # 6. Switch scope to Both
                $Script:SelfTestStage = 2
                $Script:RbBoth.Checked = $true
                return
            }

            if ($Script:SelfTestStage -eq 2) {
                if ($Script:IsScanning) { return }
                $bothCount = $Script:PackagesListBox.Items.Count
                if ($bothCount -le 0) {
                    throw "Expected Both ListBox items > 0, got $bothCount"
                }
                $tpInBoth = @($Script:PackagesListBox.Items | Where-Object { $_.PackageType -eq 'ThirdParty' }).Count
                $sysInBoth = @($Script:PackagesListBox.Items | Where-Object { $_.PackageType -eq 'System' }).Count
                if ($tpInBoth -le 0 -or $sysInBoth -le 0) {
                    throw "Both scope missing partitions: ThirdParty=$tpInBoth System=$sysInBoth"
                }
                $Script:BtnSelectAll.PerformClick()
                $allSel = $Script:PackagesListBox.SelectedItems.Count
                if ($allSel -ne $bothCount) {
                    throw "Select All failed: $allSel vs $bothCount"
                }
                $Script:BtnSelectNone.PerformClick()
                if ($Script:PackagesListBox.SelectedItems.Count -ne 0) {
                    throw "Select None failed: $($Script:PackagesListBox.SelectedItems.Count)"
                }
                $Script:SelfTestPassed = $true
                [Console]::Out.WriteLine("SELFTEST_GUI_PASSED: BothCount=$bothCount (ThirdParty=$tpInBoth, System=$sysInBoth) SelectAllChecked=$allSel")
                $Script:SelfTestTimer.Stop()
                $Script:MainForm.Close()
            }
        }
        catch {
            $Script:SelfTestFailure = $_.Exception.Message
            $Script:SelfTestTimer.Stop()
            $Script:MainForm.Close()
        }
    })
}

$Script:MainForm.Add_Shown({
    Start-PackageScan
    if ($SelfTestGui) {
        $Script:SelfTestTimer.Start()
    }
})

[void]$Script:MainForm.ShowDialog()

if ($SelfTestGui -and (-not $Script:SelfTestPassed -or -not [string]::IsNullOrWhiteSpace($Script:SelfTestFailure))) {
    throw "SelfTestGui failed: $($Script:SelfTestFailure)"
}
