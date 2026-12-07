#PWSH
$SelectedFiles = $env:Selected_Files -split "`r`n"
$SelectedFiles | ForEach-Object {
    $curFilePath = $_.Trim()
    $curOutputPath = Join-Path -Path (Split-Path -Parent $curFilePath) -ChildPath "$([System.IO.Path]::GetFileNameWithoutExtension($curFilePath)).mp3"
    Start-Process -FilePath "ffmpeg.exe" -ArgumentList "-i", "`"$curFilePath`"", "-q:a", "0", "-vn", "`"$curOutputPath`"" -NoNewWindow -Wait
}