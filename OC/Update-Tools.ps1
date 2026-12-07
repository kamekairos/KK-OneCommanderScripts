param (
    [Parameter(Mandatory = $true,
        HelpMessage = 'Skipping ADB Install If True')]
        [System.Boolean]
        $SkipADB,
    [Parameter(Mandatory = $true,
        HelpMessage = 'Skip Appt2.exe Install If True')]
    [System.Boolean]
    $SkipAAPT2,
    [Parameter(Mandatory = $true,
        HelpMessage = 'Skip FFMpeg Install If True')]
    [System.Boolean]
    $SkipFFMpeg
)

Invoke-WebRequest -Uri https://github.com/aria2/aria2/releases/download/release-1.37.0/aria2-1.37.0-win-64bit-build1.zip -OutFile "$env:TEMP\aria2.zip"
Expand-Archive -Path "$env:TEMP\aria2.zip" -DestinationPath "$env:TEMP\aria2" -Force
Get-Item -Path "$env:TEMP\aria2\*\aria2c.exe" | Copy-Item -Destination "$PSScriptRoot\Tools\" -Force

if (-not $SkipADB) {
    Write-Host "Installing ADB..."
    $platformToolsUpdateUrl = "https://dl.google.com/android/repository/platform-tools-latest-windows.zip"
& $PSScriptRoot\Tools\aria2c.exe $platformToolsUpdateUrl -d "$env:TEMP\" -o "platform-tools.zip"
Expand-Archive -Path "$env:TEMP\platform-tools.zip" -DestinationPath "$env:TEMP" -Force
Get-ChildItem -Path "$env:TEMP\platform-tools\*adb*" | Copy-Item -Destination "$PSScriptRoot\Tools\" -Force
}
else {
    Write-Host "Skipping ADB Install..."
}

if (-not $SkipAAPT2) {
    Write-Host "Installing AAPT2..."
    $AAPT2TarUrl = "https://android.googlesource.com/platform/prebuilts/sdk/+archive/refs/heads/main/tools/windows/bin.tar.gz"
& $PSScriptRoot\Tools\aria2c.exe $AAPT2TarUrl -d "$env:TEMP\" -o "prebuilttools.tar.gz"
New-Item -Path "$env:TEMP\prebuilttools" -ItemType Directory -Force | Out-Null
tar -xzf "$env:TEMP\prebuilttools.tar.gz" -C "$env:TEMP\prebuilttools\"
Get-ChildItem -Path "$env:TEMP\prebuilttools\aapt2.exe" | Copy-Item -Destination "$PSScriptRoot\Tools\aapt2.exe" -Force
}
else {
    Write-Host "Skipping AAPT2 Install..."
}

if (-not $SkipFFMpeg) {
    Write-Host "Installing FFMpeg..."
    $FFMpegUrl = "https://github.com/GyanD/codexffmpeg/releases/download/2026-12-03-git-979c397ce7/ffmpeg-2026-12-03-git-979c397ce7-full_build.zip"
& $PSScriptRoot\Tools\aria2c.exe $FFMpegUrl -d "$env:TEMP\" -o "ffmpeg.zip"
Expand-Archive -Path "$env:TEMP\ffmpeg.zip" -DestinationPath "$env:TEMP\ffmpeg" -Force
Get-ChildItem -Path "$env:TEMP\ffmpeg\*\bin\*" | Copy-Item -Destination "$PSScriptRoot\Tools\" -Force
}
else {
    Write-Host "Skipping FFMpeg Install..."
}
if (-not $SkipNETSDKRef) {
    Write-Host "Installing .NET SDK Reference..."
    $NETSDKRefUpdateUrl = "https://www.nuget.org/api/v2/package/Microsoft.Windows.SDK.NET.Ref"
& $PSScriptRoot\Tools\aria2c.exe $NETSDKRefUpdateUrl -d "$env:TEMP\" -o "Microsoft.Windows.SDK.NET.Ref.zip"
Expand-Archive -Path "$env:TEMP\Microsoft.Windows.SDK.NET.Ref.zip" -DestinationPath "$env:TEMP\Microsoft.Windows.SDK.NET.Ref\" -Force
Get-ChildItem -Path "$env:TEMP\Microsoft.Windows.SDK.NET.Ref\lib\net*\Microsoft.Windows.SDK.NET.dll" | Copy-Item -Destination "$PSScriptRoot\Tools\" -Force
Get-ChildItem -Path "$env:TEMP\Microsoft.Windows.SDK.NET.Ref\lib\net*\WinRT.Runtime.dll" | Copy-Item -Destination "$PSScriptRoot\Tools\" -Force
}
else {
    Write-Host "Skipping .NET SDK Reference Install..."
}

$SystemEnvRegKey = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey("Environment", $true)
$PathRaw = $SystemEnvRegKey.GetValue('PATH', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
if ($PathRaw -notlike "*$PSScriptRoot\Tools*") {
    $SystemEnvRegKey.SetValue("PATH", $PathRaw + ";$PSScriptRoot\Tools", [Microsoft.Win32.RegistryValueKind]::ExpandString)
}
$SystemEnvRegKey.Close()


