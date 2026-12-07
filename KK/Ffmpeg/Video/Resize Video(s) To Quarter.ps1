#PWSH
$SelectedFiles = $env:Selected_Files -split "`r`n"
$SelectedFiles | ForEach-Object {
    $curFilePath = $_.Trim()
    $curExtension = [System.IO.Path]::GetExtension($curFilePath).ToLower()
    $curOutputPath = Join-Path -Path (Split-Path -Parent $curFilePath) -ChildPath "$([System.IO.Path]::GetFileName($curFilePath) -replace $curExtension, "_quarter$curExtension")"
    Start-Process -FilePath "ffmpeg.exe" -ArgumentList "-i", "`"$curFilePath`"", "-vf", "scale=round(iw*0.25/2)*2:round(ih*0.25/2)*2", "-c:a", "copy", "`"$curOutputPath`"" -NoNewWindow -Wait
}