#PWSH
$SelectedFiles = $env:Selected_Files -split "`r`n"
$SelectedFiles | ForEach-Object {
    $curFilePath = $_.Trim()
    $curExtension = [System.IO.Path]::GetExtension($curFilePath).ToLower()
    $curOutputPath = Join-Path -Path (Split-Path -Parent $curFilePath) -ChildPath "$([System.IO.Path]::GetFileName($curFilePath) -replace $curExtension, "_half$curExtension")"
    if ($curExtension -eq ".gif") {
    Start-Process -FilePath "ffmpeg.exe" -ArgumentList "-i", "`"$curFilePath`"", "-vf", "scale=iw*0.25:ih*0.25:flags=lanczos,split[s0][s1];[s0]palettegen[p];[s1][p]paletteuse", "`"$curOutputPath`"" -NoNewWindow -Wait
    }
    else {
        Start-Process -FilePath "ffmpeg.exe" -ArgumentList "-i", "`"$curFilePath`"", "-vf", "scale=iw*0.25:ih*0.25", "`"$curOutputPath`"" -NoNewWindow -Wait
    }
}