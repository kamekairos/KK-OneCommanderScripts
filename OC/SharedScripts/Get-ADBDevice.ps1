#PWSH
<#
.SYNOPSIS
    Resolves a working attached Android device serial and connection method via ADB.
.DESCRIPTION
    Inspects attached devices from `adb devices -l`, verifying each candidate responds with
    state `device`. Always prefers USB connections over TCP/IP when both are available.
    If no working USB or TCP/IP device is currently attached, queries `adb mdns services`
    to discover connectable wireless debugging services (`_adb-tls-connect._tcp` or `_adb._tcp`),
    connects via `adb connect <ip>:<port>`, and returns the verified working serial.

    Supports both direct script execution (`& "...\OC\SharedScripts\Get-ADBDevice.ps1"`)
    and dot-sourcing (`. "...\OC\SharedScripts\Get-ADBDevice.ps1"; Get-ADBDevice`).
.PARAMETER AdbPath
    Optional path or command name for `adb.exe`. When omitted, resolves `adb` from PATH
    or `<OneCommander>\UserResources\KK\Tools\adb.exe`.
.PARAMETER AsObject
    Returns a PSCustomObject containing Serial, ConnectionMethod, State, Model, Product,
    DeviceName, TransportId, and AdbPath instead of a decorated string.
.PARAMETER NoPrompt
    Suppresses the WinForms selection prompt when multiple working devices exist within the
    selected connection tier, returning the first working device deterministically.
.PARAMETER IncludeEmulator
    Includes local Android emulators (`emulator-<port>`) as a lowest-priority fallback after
    USB and TCP/IP devices. Ignored by default.
.PARAMETER TimeoutMs
    Maximum wait time in milliseconds for each `adb` process invocation. Defaults to 8000.
.PARAMETER MdnsRetryWaitMs
    Milliseconds to wait before retrying `adb mdns services` once if the initial scan finds
    no connectable services. Defaults to 1000.
.OUTPUTS
    System.String (decorated with Serial, ConnectionMethod, State, Model, Product,
    DeviceName, TransportId, and AdbPath properties) by default, or PSCustomObject with
    -AsObject, or $null if no working device is found.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [string]$AdbPath,

    [Parameter(Mandatory = $false)]
    [switch]$AsObject,

    [Parameter(Mandatory = $false)]
    [switch]$NoPrompt,

    [Parameter(Mandatory = $false)]
    [switch]$IncludeEmulator,

    [Parameter(Mandatory = $false)]
    [int]$TimeoutMs = 8000,

    [Parameter(Mandatory = $false)]
    [int]$MdnsRetryWaitMs = 1000
)

$Script:GetADBDeviceScriptRoot = $PSScriptRoot

function Get-ADBDevice {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [string]$AdbPath,

        [Parameter(Mandatory = $false)]
        [switch]$AsObject,

        [Parameter(Mandatory = $false)]
        [switch]$NoPrompt,

        [Parameter(Mandatory = $false)]
        [switch]$IncludeEmulator,

        [Parameter(Mandatory = $false)]
        [int]$TimeoutMs = 8000,

        [Parameter(Mandatory = $false)]
        [int]$MdnsRetryWaitMs = 1000
    )

    $scriptRoot = if ($PSScriptRoot) { $PSScriptRoot } else { $Script:GetADBDeviceScriptRoot }

    function Resolve-AdbExecutable {
        param(
            [string]$ExplicitPath,
            [string]$BaseScriptRoot
        )

        if (-not [string]::IsNullOrWhiteSpace($ExplicitPath)) {
            if (Test-Path -LiteralPath $ExplicitPath -PathType Leaf) {
                return (Get-Item -LiteralPath $ExplicitPath).FullName
            }

            $explicitCmd = Get-Command -Name $ExplicitPath -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($explicitCmd) {
                if (-not [string]::IsNullOrWhiteSpace($explicitCmd.Source)) {
                    return $explicitCmd.Source
                }
                return $explicitCmd.Path
            }

            Write-Error "Specified ADB executable not found: $ExplicitPath"
            return $null
        }

        $pathCmd = Get-Command -Name 'adb.exe', 'adb' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($pathCmd) {
            if (-not [string]::IsNullOrWhiteSpace($pathCmd.Source)) {
                return $pathCmd.Source
            }
            return $pathCmd.Path
        }

        $fallbackCandidates = New-Object 'System.Collections.Generic.List[string]'
        if (-not [string]::IsNullOrWhiteSpace($BaseScriptRoot)) {
            $kkDir = Split-Path -Path $BaseScriptRoot -Parent
            if (-not [string]::IsNullOrWhiteSpace($kkDir)) {
                [void]$fallbackCandidates.Add((Join-Path -Path $kkDir -ChildPath 'Tools\adb.exe'))
            }
        }
        if (-not [string]::IsNullOrWhiteSpace($env:OC_SCRIPTS_DIR)) {
            $userResourcesDir = Split-Path -Path $env:OC_SCRIPTS_DIR -Parent
            if (-not [string]::IsNullOrWhiteSpace($userResourcesDir)) {
                [void]$fallbackCandidates.Add((Join-Path -Path $userResourcesDir -ChildPath 'KK\Tools\adb.exe'))
            }
        }

        foreach ($candidate in $fallbackCandidates) {
            if (Test-Path -LiteralPath $candidate -PathType Leaf) {
                return (Get-Item -LiteralPath $candidate).FullName
            }
        }

        Write-Error 'adb.exe was not found on PATH or in KK\Tools.'
        return $null
    }

    function Format-WindowsArgument {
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

    function Invoke-AdbProcess {
        param(
            [string]$Executable,
            [string[]]$Arguments,
            [int]$TimeoutMilliseconds
        )

        $escapedArgs = @()
        foreach ($arg in $Arguments) {
            $escapedArgs += Format-WindowsArgument -Value $arg
        }
        $argString = $escapedArgs -join ' '

        $ext = [System.IO.Path]::GetExtension($Executable)
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        if ($ext -in @('.cmd', '.bat')) {
            $comSpec = if (-not [string]::IsNullOrWhiteSpace($env:ComSpec)) { $env:ComSpec } else { 'cmd.exe' }
            $psi.FileName = $comSpec
            $psi.Arguments = "/d /s /c `"`"$Executable`" $argString`""
        }
        else {
            $psi.FileName = $Executable
            $psi.Arguments = $argString
        }

        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
        $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8

        $proc = $null
        try {
            $proc = New-Object System.Diagnostics.Process
            $proc.StartInfo = $psi
            [void]$proc.Start()

            $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
            $stderrTask = $proc.StandardError.ReadToEndAsync()

            if (-not $proc.WaitForExit($TimeoutMilliseconds)) {
                try { [void]$proc.Kill() } catch {}
                return [PSCustomObject]@{
                    TimedOut = $true
                    ExitCode = -1
                    StdOut   = ''
                    StdErr   = 'Timed out'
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

    function Get-ConnectionMethodForSerial {
        param(
            [string]$Serial,
            [string]$Meta
        )

        if ($Serial -match '^emulator-\d+$') {
            return 'Emulator'
        }
        if ($Serial -match '(?i)\._adb(?:-[a-z0-9_-]+)?\._tcp\.?$') {
            return 'TCPIP'
        }
        if ($Serial -match '^\[[0-9a-fA-F:.%]+\]:\d+$' -or $Serial -match '^[^:\s]+:\d+$') {
            return 'TCPIP'
        }
        return 'USB'
    }

    function Get-ParsedAdbDevices {
        param(
            [string]$Executable,
            [int]$TimeoutMilliseconds
        )

        $res = Invoke-AdbProcess -Executable $Executable -Arguments @('devices', '-l') -TimeoutMilliseconds $TimeoutMilliseconds
        $combined = "$($res.StdOut)`n$($res.StdErr)"
        $daemonStarted = ($combined -match '(?i)\*\s*daemon\s+(?:not running|started)')

        $devices = New-Object 'System.Collections.Generic.List[object]'
        if ($res.TimedOut -or $res.ExitCode -ne 0) {
            Write-Verbose "adb devices -l failed (ExitCode=$($res.ExitCode), TimedOut=$($res.TimedOut)): $($res.StdErr.Trim())"
            return [PSCustomObject]@{
                Devices           = @()
                DaemonJustStarted = $daemonStarted
            }
        }

        $inDeviceList = $false
        foreach ($rawLine in ($res.StdOut -split '\r?\n')) {
            $trimmed = $rawLine.Trim()
            if ([string]::IsNullOrWhiteSpace($trimmed)) {
                continue
            }
            if ($trimmed.StartsWith('*')) {
                $daemonStarted = $true
                continue
            }
            if ($trimmed -match '^List of devices attached\s*$') {
                $inDeviceList = $true
                continue
            }
            if (-not $inDeviceList) {
                continue
            }

            if ($trimmed -match '^(?<Serial>\S+)\s+(?<Rest>.+?)\s*$') {
                $serial = $Matches['Serial']
                $rest = $Matches['Rest']
                $state = ''
                $meta = ''

                if ($rest -match '^(?<State>no permissions(?:\s+\([^\)]+\))?)(?:\s+(?<Meta>.*))?$') {
                    $state = 'no permissions'
                    $meta = if ($Matches['Meta']) { $Matches['Meta'] } else { '' }
                }
                elseif ($rest -match '^(?<State>\S+)(?:\s+(?<Meta>.*))?$') {
                    $state = $Matches['State']
                    $meta = if ($Matches['Meta']) { $Matches['Meta'] } else { '' }
                }

                $product = if ($meta -match '(?:^|\s)product:(?<v>\S+)') { $Matches['v'] } else { $null }
                $model = if ($meta -match '(?:^|\s)model:(?<v>\S+)') { $Matches['v'] } else { $null }
                $deviceName = if ($meta -match '(?:^|\s)device:(?<v>\S+)') { $Matches['v'] } else { $null }
                $transportId = if ($meta -match '(?:^|\s)transport_id:(?<v>\S+)') { $Matches['v'] } else { $null }

                $connMethod = Get-ConnectionMethodForSerial -Serial $serial -Meta $meta

                [void]$devices.Add([PSCustomObject]@{
                    Serial           = $serial
                    State            = $state
                    ConnectionMethod = $connMethod
                    Model            = $model
                    Product          = $product
                    DeviceName       = $deviceName
                    TransportId      = $transportId
                    AdbPath          = $Executable
                })
            }
        }

        return [PSCustomObject]@{
            Devices           = @($devices.ToArray())
            DaemonJustStarted = $daemonStarted
        }
    }

    function Test-AdbSerialWorking {
        param(
            [string]$Executable,
            [string]$Serial,
            [int]$TimeoutMilliseconds
        )

        $res = Invoke-AdbProcess -Executable $Executable -Arguments @('-s', $Serial, 'get-state') -TimeoutMilliseconds $TimeoutMilliseconds
        return (-not $res.TimedOut -and $res.ExitCode -eq 0 -and $res.StdOut.Trim() -eq 'device')
    }

    function Compress-DuplicateTcpDevices {
        param(
            [string]$Executable,
            [object[]]$Devices,
            [int]$TimeoutMilliseconds,
            [string[]]$PreferredEndpoints = @()
        )

        if ($null -eq $Devices -or @($Devices).Count -le 1) {
            return @($Devices)
        }

        $preferredSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($ep in $PreferredEndpoints) {
            if (-not [string]::IsNullOrWhiteSpace($ep)) {
                [void]$preferredSet.Add($ep)
            }
        }

        $ordered = $Devices | Sort-Object -Property @{
            Expression = {
                if ($preferredSet.Contains($_.Serial)) { 0 }
                elseif ($_.Serial -notmatch '(?i)\._adb(?:-[a-z0-9_-]+)?\._tcp\.?$') { 1 }
                else { 2 }
            }
        }

        $getPropTimeout = [Math]::Min($TimeoutMilliseconds, 3000)
        $seenHardwareSerials = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
        $uniqueDevices = New-Object 'System.Collections.Generic.List[object]'

        foreach ($dev in $ordered) {
            $propRes = Invoke-AdbProcess -Executable $Executable -Arguments @('-s', $dev.Serial, 'shell', 'getprop', 'ro.serialno') -TimeoutMilliseconds $getPropTimeout
            $hwSerial = if (-not $propRes.TimedOut -and $propRes.ExitCode -eq 0) { $propRes.StdOut.Trim() } else { '' }

            if (-not [string]::IsNullOrWhiteSpace($hwSerial)) {
                if ($seenHardwareSerials.Add($hwSerial)) {
                    [void]$uniqueDevices.Add($dev)
                }
            }
            else {
                [void]$uniqueDevices.Add($dev)
            }
        }

        return $uniqueDevices.ToArray()
    }

    function Get-MdnsConnectEndpoints {
        param(
            [string]$Executable,
            [int]$TimeoutMilliseconds
        )

        $mdnsRes = Invoke-AdbProcess -Executable $Executable -Arguments @('mdns', 'services') -TimeoutMilliseconds $TimeoutMilliseconds
        $sawPairingOnly = $false
        $parsed = New-Object 'System.Collections.Generic.List[object]'

        if ($mdnsRes.TimedOut -or $mdnsRes.ExitCode -ne 0) {
            Write-Verbose "adb mdns services failed (ExitCode=$($mdnsRes.ExitCode), TimedOut=$($mdnsRes.TimedOut)): $($mdnsRes.StdErr.Trim())"
            return [PSCustomObject]@{
                Endpoints      = @()
                SawPairingOnly = $false
            }
        }

        foreach ($rawLine in ($mdnsRes.StdOut -split '\r?\n')) {
            $trimmed = $rawLine.Trim()
            if ([string]::IsNullOrWhiteSpace($trimmed) -or $trimmed.StartsWith('*')) {
                continue
            }
            if ($trimmed -match '^List of discovered mdns services\s*$') {
                continue
            }

            if ($trimmed -match '^(?<Instance>.+?)\s+(?<ServiceType>_[A-Za-z0-9_-]+\._tcp\.?)\s+(?<Endpoint>(?:\[[0-9a-fA-F:.%]+\]|\d{1,3}(?:\.\d{1,3}){3}|[A-Za-z0-9.-]+):(?<Port>\d+))\s*$') {
                $svc = $Matches['ServiceType'].TrimEnd('.').ToLowerInvariant()
                if ($svc -eq '_adb-tls-pairing._tcp') {
                    $sawPairingOnly = $true
                    continue
                }

                $rank = if ($svc -eq '_adb-tls-connect._tcp') {
                    1
                }
                elseif ($svc -eq '_adb._tcp') {
                    2
                }
                else {
                    continue
                }

                [void]$parsed.Add([PSCustomObject]@{
                    Instance    = $Matches['Instance'].Trim()
                    ServiceType = $svc
                    Endpoint    = $Matches['Endpoint']
                    Rank        = $rank
                })
            }
        }

        $seenEndpoints = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
        $unique = New-Object 'System.Collections.Generic.List[object]'
        foreach ($item in ($parsed | Sort-Object -Property Rank)) {
            if ($seenEndpoints.Add($item.Endpoint)) {
                [void]$unique.Add($item)
            }
        }

        return [PSCustomObject]@{
            Endpoints      = @($unique.ToArray())
            SawPairingOnly = $sawPairingOnly
        }
    }

    function Select-WinningDevice {
        param(
            [object[]]$Candidates,
            [bool]$SuppressPrompt
        )

        if ($null -eq $Candidates -or @($Candidates).Count -eq 0) {
            return $null
        }
        if (@($Candidates).Count -eq 1 -or $SuppressPrompt -or -not [System.Environment]::UserInteractive) {
            return $Candidates[0]
        }

        Add-Type -AssemblyName System.Windows.Forms
        Add-Type -AssemblyName System.Drawing

        $form = New-Object System.Windows.Forms.Form
        try {
            $form.Text = 'Select Android Device'
            $form.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
            $form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedDialog
            $form.MaximizeBox = $false
            $form.MinimizeBox = $false
            $form.TopMost = $true
            $form.ClientSize = New-Object System.Drawing.Size(480, 270)
            $form.BackColor = [System.Drawing.Color]::FromArgb(24, 24, 24)
            $form.ForeColor = [System.Drawing.Color]::White
            $form.Padding = New-Object System.Windows.Forms.Padding(16)

            $label = New-Object System.Windows.Forms.Label
            $label.Text = 'Multiple working Android devices were found. Select one to use:'
            $label.AutoSize = $false
            $label.Location = New-Object System.Drawing.Point(16, 16)
            $label.Size = New-Object System.Drawing.Size(448, 28)
            $label.ForeColor = [System.Drawing.Color]::White

            $listBox = New-Object System.Windows.Forms.ListBox
            $listBox.Location = New-Object System.Drawing.Point(16, 48)
            $listBox.Size = New-Object System.Drawing.Size(448, 164)
            $listBox.BackColor = [System.Drawing.Color]::FromArgb(38, 38, 38)
            $listBox.ForeColor = [System.Drawing.Color]::White
            $listBox.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
            $listBox.SelectionMode = [System.Windows.Forms.SelectionMode]::One

            foreach ($c in $Candidates) {
                $modelSuffix = if ($c.Model) { " - $($c.Model)" } else { '' }
                [void]$listBox.Items.Add("$($c.Serial)  [$($c.ConnectionMethod)]$modelSuffix")
            }
            if ($listBox.Items.Count -gt 0) {
                $listBox.SelectedIndex = 0
            }

            $okButton = New-Object System.Windows.Forms.Button
            $okButton.Text = 'OK'
            $okButton.DialogResult = [System.Windows.Forms.DialogResult]::OK
            $okButton.Location = New-Object System.Drawing.Point(296, 224)
            $okButton.Size = New-Object System.Drawing.Size(80, 30)
            $okButton.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
            $okButton.BackColor = [System.Drawing.Color]::FromArgb(52, 52, 52)
            $okButton.ForeColor = [System.Drawing.Color]::White

            $cancelButton = New-Object System.Windows.Forms.Button
            $cancelButton.Text = 'Cancel'
            $cancelButton.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
            $cancelButton.Location = New-Object System.Drawing.Point(384, 224)
            $cancelButton.Size = New-Object System.Drawing.Size(80, 30)
            $cancelButton.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
            $cancelButton.BackColor = [System.Drawing.Color]::FromArgb(52, 52, 52)
            $cancelButton.ForeColor = [System.Drawing.Color]::White

            $listBox.Add_DoubleClick({
                if ($listBox.SelectedIndex -ge 0) {
                    $form.DialogResult = [System.Windows.Forms.DialogResult]::OK
                    $form.Close()
                }
            })

            $form.AcceptButton = $okButton
            $form.CancelButton = $cancelButton
            [void]$form.Controls.AddRange(@($label, $listBox, $okButton, $cancelButton))

            $dialogResult = $form.ShowDialog()
            if ($dialogResult -eq [System.Windows.Forms.DialogResult]::OK -and $listBox.SelectedIndex -ge 0) {
                return $Candidates[$listBox.SelectedIndex]
            }
            return $null
        }
        finally {
            if ($null -ne $form) {
                $form.Dispose()
            }
        }
    }

    function Format-DeviceOutput {
        param(
            [PSCustomObject]$Device,
            [bool]$ReturnObject
        )

        Write-Verbose "Selected ADB device '$($Device.Serial)' via $($Device.ConnectionMethod)."

        if ($ReturnObject) {
            return ($Device | Add-Member -MemberType ScriptMethod -Name 'ToString' -Value { return $this.Serial } -Force -PassThru)
        }

        $serialString = [string]$Device.Serial
        $decorated = $serialString |
            Add-Member -NotePropertyName 'Serial' -NotePropertyValue $Device.Serial -Force -PassThru |
            Add-Member -NotePropertyName 'ConnectionMethod' -NotePropertyValue $Device.ConnectionMethod -Force -PassThru |
            Add-Member -NotePropertyName 'State' -NotePropertyValue $Device.State -Force -PassThru |
            Add-Member -NotePropertyName 'Model' -NotePropertyValue $Device.Model -Force -PassThru |
            Add-Member -NotePropertyName 'Product' -NotePropertyValue $Device.Product -Force -PassThru |
            Add-Member -NotePropertyName 'DeviceName' -NotePropertyValue $Device.DeviceName -Force -PassThru |
            Add-Member -NotePropertyName 'TransportId' -NotePropertyValue $Device.TransportId -Force -PassThru |
            Add-Member -NotePropertyName 'AdbPath' -NotePropertyValue $Device.AdbPath -Force -PassThru

        return $decorated
    }

    function Get-WorkingDevicesByMethod {
        param(
            [string]$Executable,
            [object[]]$Devices,
            [string]$Method,
            [int]$TimeoutMilliseconds
        )

        $matching = @($Devices | Where-Object { $_.ConnectionMethod -eq $Method -and $_.State -eq 'device' })
        $working = New-Object 'System.Collections.Generic.List[object]'
        foreach ($dev in $matching) {
            if (Test-AdbSerialWorking -Executable $Executable -Serial $dev.Serial -TimeoutMilliseconds $TimeoutMilliseconds) {
                [void]$working.Add($dev)
            }
        }
        return $working.ToArray()
    }

    # 1. Locate adb.exe
    $adbExe = Resolve-AdbExecutable -ExplicitPath $AdbPath -BaseScriptRoot $scriptRoot
    if ([string]::IsNullOrWhiteSpace($adbExe)) {
        return $null
    }

    # 2. Query attached devices
    $initialScan = Get-ParsedAdbDevices -Executable $adbExe -TimeoutMilliseconds $TimeoutMs
    $initialDevices = $initialScan.Devices

    # Warn if any USB device is attached but not authorized/accessible
    foreach ($u in @($initialDevices | Where-Object { $_.ConnectionMethod -eq 'USB' -and $_.State -in @('unauthorized', 'no permissions') })) {
        Write-Warning "USB ADB device '$($u.Serial)' is '$($u.State)'. Check the device screen to allow USB debugging."
    }

    # 3. Priority 1: Working USB device(s)
    $workingUsb = @(Get-WorkingDevicesByMethod -Executable $adbExe -Devices $initialDevices -Method 'USB' -TimeoutMilliseconds $TimeoutMs)
    if ($workingUsb.Count -gt 0) {
        $winner = Select-WinningDevice -Candidates $workingUsb -SuppressPrompt $NoPrompt.IsPresent
        if ($null -eq $winner) {
            return $null
        }
        return (Format-DeviceOutput -Device $winner -ReturnObject $AsObject.IsPresent)
    }

    # 4. Priority 2A: Existing working TCPIP device(s)
    $workingTcp = @(Get-WorkingDevicesByMethod -Executable $adbExe -Devices $initialDevices -Method 'TCPIP' -TimeoutMilliseconds $TimeoutMs)
    if ($workingTcp.Count -gt 0) {
        if ($workingTcp.Count -gt 1) {
            $workingTcp = @(Compress-DuplicateTcpDevices -Executable $adbExe -Devices $workingTcp -TimeoutMilliseconds $TimeoutMs)
        }
        $winner = Select-WinningDevice -Candidates $workingTcp -SuppressPrompt $NoPrompt.IsPresent
        if ($null -eq $winner) {
            return $null
        }
        return (Format-DeviceOutput -Device $winner -ReturnObject $AsObject.IsPresent)
    }

    # 5. Priority 2B: Discover wireless ADB via `adb mdns services` and connect
    $mdnsCheck = Invoke-AdbProcess -Executable $adbExe -Arguments @('mdns', 'check') -TimeoutMilliseconds $TimeoutMs
    if (-not $mdnsCheck.TimedOut) {
        Write-Verbose ("adb mdns check: " + $mdnsCheck.StdOut.Trim())
    }

    $mdnsDiscovery = Get-MdnsConnectEndpoints -Executable $adbExe -TimeoutMilliseconds $TimeoutMs
    $sawAnyPairing = [bool]$mdnsDiscovery.SawPairingOnly

    if (@($mdnsDiscovery.Endpoints).Count -eq 0 -and $MdnsRetryWaitMs -gt 0) {
        Write-Verbose "No connectable mDNS ADB services found yet; waiting ${MdnsRetryWaitMs}ms before retrying..."
        Start-Sleep -Milliseconds $MdnsRetryWaitMs
        $mdnsRetry = Get-MdnsConnectEndpoints -Executable $adbExe -TimeoutMilliseconds $TimeoutMs
        if ($mdnsRetry.SawPairingOnly) {
            $sawAnyPairing = $true
        }
        $mdnsDiscovery = $mdnsRetry
    }

    $connectedEndpoints = New-Object 'System.Collections.Generic.List[string]'
    foreach ($epObj in @($mdnsDiscovery.Endpoints)) {
        $endpoint = $epObj.Endpoint
        Write-Verbose "Attempting adb connect $endpoint ($($epObj.ServiceType))..."
        $connRes = Invoke-AdbProcess -Executable $adbExe -Arguments @('connect', $endpoint) -TimeoutMilliseconds $TimeoutMs
        $combinedOutput = ("$($connRes.StdOut)`n$($connRes.StdErr)").Trim()
        Write-Verbose "adb connect $endpoint output: $combinedOutput"

        $connOk = (-not $connRes.TimedOut) -and
            ($connRes.ExitCode -eq 0) -and
            ($combinedOutput -match '(?i)\b(connected to|already connected to)\b') -and
            ($combinedOutput -notmatch '(?i)\b(failed to connect|cannot connect|unable to connect|failed to authenticate)\b')

        if ($connOk) {
            for ($attempt = 1; $attempt -le 3; $attempt++) {
                if (Test-AdbSerialWorking -Executable $adbExe -Serial $endpoint -TimeoutMilliseconds $TimeoutMs) {
                    [void]$connectedEndpoints.Add($endpoint)
                    break
                }
                if ($attempt -lt 3) {
                    Start-Sleep -Milliseconds 250
                }
            }
        }
    }

    $latestDevices = $initialDevices
    if (@($mdnsDiscovery.Endpoints).Count -gt 0) {
        $latestScan = Get-ParsedAdbDevices -Executable $adbExe -TimeoutMilliseconds $TimeoutMs
        $latestDevices = $latestScan.Devices

        # Re-check USB first in case a USB connection appeared concurrently
        $workingUsbAfterMdns = @(Get-WorkingDevicesByMethod -Executable $adbExe -Devices $latestDevices -Method 'USB' -TimeoutMilliseconds $TimeoutMs)
        if ($workingUsbAfterMdns.Count -gt 0) {
            $winner = Select-WinningDevice -Candidates $workingUsbAfterMdns -SuppressPrompt $NoPrompt.IsPresent
            if ($null -eq $winner) {
                return $null
            }
            return (Format-DeviceOutput -Device $winner -ReturnObject $AsObject.IsPresent)
        }

        $workingTcpAfterMdns = @(Get-WorkingDevicesByMethod -Executable $adbExe -Devices $latestDevices -Method 'TCPIP' -TimeoutMilliseconds $TimeoutMs)
        if ($workingTcpAfterMdns.Count -gt 0) {
            $preferredArr = $connectedEndpoints.ToArray()
            if ($workingTcpAfterMdns.Count -gt 1) {
                $workingTcpAfterMdns = @(Compress-DuplicateTcpDevices -Executable $adbExe -Devices $workingTcpAfterMdns -TimeoutMilliseconds $TimeoutMs -PreferredEndpoints $preferredArr)
            }

            $winner = Select-WinningDevice -Candidates $workingTcpAfterMdns -SuppressPrompt $NoPrompt.IsPresent
            if ($null -eq $winner) {
                return $null
            }
            return (Format-DeviceOutput -Device $winner -ReturnObject $AsObject.IsPresent)
        }
    }

    # 6. Priority 3: Optional Emulator fallback
    if ($IncludeEmulator) {
        $workingEmulators = @(Get-WorkingDevicesByMethod -Executable $adbExe -Devices $latestDevices -Method 'Emulator' -TimeoutMilliseconds $TimeoutMs)
        if ($workingEmulators.Count -gt 0) {
            $winner = Select-WinningDevice -Candidates $workingEmulators -SuppressPrompt $NoPrompt.IsPresent
            if ($null -eq $winner) {
                return $null
            }
            return (Format-DeviceOutput -Device $winner -ReturnObject $AsObject.IsPresent)
        }
    }

    # 7. Diagnostics when no working device was found
    $nonReadyDevices = @($latestDevices | Where-Object { $_.ConnectionMethod -ne 'Emulator' -and $_.State -ne 'device' })
    if ($sawAnyPairing) {
        Write-Warning 'Only an mDNS pairing service (_adb-tls-pairing._tcp) was discovered. Pair the device first with `adb pair <ip>:<port>` and ensure Wireless Debugging is enabled.'
    }
    elseif ($nonReadyDevices.Count -gt 0) {
        $summary = ($nonReadyDevices | ForEach-Object { "$($_.Serial) ($($_.ConnectionMethod): $($_.State))" }) -join ', '
        Write-Warning "No working Android device found. Non-ready device(s) detected: $summary"
    }
    else {
        Write-Warning 'No working Android device was found over USB or mDNS TCP/IP.'
    }

    return $null
}

if ($MyInvocation.InvocationName -ne '.') {
    Get-ADBDevice @PSBoundParameters
}
