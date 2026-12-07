#PWSH

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

$rawFiles = $env:Selected_Files
$SelectedFiles = @(
    $rawFiles -split "`n" |
    ForEach-Object { $_.Trim() } |
    Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
)
$Script:OutputDirectory = ""

function New-ThemedButton {
    <#
    .SYNOPSIS
        Creates a flat dark-themed WinForms button with consistent styling.
    #>
    param(
        [string]$Text,
        [System.Drawing.Point]$Location,
        [System.Drawing.Size]$Size,
        [System.Windows.Forms.AnchorStyles]$Anchor,
        [System.Drawing.Color]$BackColor,
        [System.Drawing.Color]$ForeColor
    )

    $button = New-Object System.Windows.Forms.Button
    $button.Text = $Text
    $button.Location = $Location
    $button.Size = $Size
    $button.Anchor = $Anchor
    $button.UseVisualStyleBackColor = $false
    $button.BackColor = $BackColor
    $button.ForeColor = $ForeColor
    $button.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    return $button
}

function New-MediaCategoryTab {
    <#
    .SYNOPSIS
        Creates a dark-themed TabPage containing a Desired Output Format label and textbox.
    #>
    param(
        [string]$Title,
        [string]$FormatExamples,
        [System.Drawing.Color]$PageBackColor,
        [System.Drawing.Color]$InputBackColor,
        [System.Drawing.Color]$TextColor
    )

    $tabPage = New-Object System.Windows.Forms.TabPage
    $tabPage.Text = $Title
    # UseVisualStyleBackColor must be $false so WinForms honors BackColor instead of painting a white page.
    $tabPage.UseVisualStyleBackColor = $false
    $tabPage.BackColor = $PageBackColor
    $tabPage.ForeColor = $TextColor

    $formatLabel = New-Object System.Windows.Forms.Label
    $formatLabel.Location = New-Object System.Drawing.Point(16, 16)
    $formatLabel.AutoSize = $true
    $formatLabel.Text = "Desired Output Format (e.g. $FormatExamples):"

    $formatTextBox = New-Object System.Windows.Forms.TextBox
    $formatTextBox.Location = New-Object System.Drawing.Point(16, 40)
    $formatTextBox.Size = New-Object System.Drawing.Size(260, 26)
    $formatTextBox.BackColor = $InputBackColor
    $formatTextBox.ForeColor = $TextColor
    $formatTextBox.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle

    $tabPage.Controls.Add($formatLabel)
    $tabPage.Controls.Add($formatTextBox)

    return [PSCustomObject]@{
        TabPage       = $tabPage
        FormatTextBox = $formatTextBox
    }
}

function Add-AudioEncodingSection {
    <#
    .SYNOPSIS
        Adds CBR vs VBR audio bitrate controls to the Music TabPage.
    #>
    param(
        [System.Windows.Forms.TabPage]$TabPage,
        [System.Drawing.Color]$PanelBackColor,
        [System.Drawing.Color]$InputBackColor,
        [System.Drawing.Color]$TextColor
    )

    $sectionLabel = New-Object System.Windows.Forms.Label
    $sectionLabel.Location = New-Object System.Drawing.Point(16, 80)
    $sectionLabel.AutoSize = $true
    $sectionLabel.Text = "Audio Bitrate Mode:"

    # Use a bordered Panel instead of GroupBox so EnableVisualStyles() does not override title text colors.
    $audioPanel = New-Object System.Windows.Forms.Panel
    $audioPanel.Location = New-Object System.Drawing.Point(16, 104)
    $audioPanel.Size = New-Object System.Drawing.Size(548, 116)
    $audioPanel.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
    $audioPanel.BackColor = $PanelBackColor
    $audioPanel.Anchor = (
        [System.Windows.Forms.AnchorStyles]::Top -bor
        [System.Windows.Forms.AnchorStyles]::Left -bor
        [System.Windows.Forms.AnchorStyles]::Right
    )

    $cbrRadioButton = New-Object System.Windows.Forms.RadioButton
    $cbrRadioButton.Location = New-Object System.Drawing.Point(14, 16)
    $cbrRadioButton.AutoSize = $true
    $cbrRadioButton.Text = "CBR (Constant Bitrate)"
    $cbrRadioButton.Checked = $true
    $cbrRadioButton.ForeColor = $TextColor
    $cbrRadioButton.UseVisualStyleBackColor = $false
    $cbrRadioButton.BackColor = $PanelBackColor

    $cbrRateLabel = New-Object System.Windows.Forms.Label
    $cbrRateLabel.Location = New-Object System.Drawing.Point(210, 18)
    $cbrRateLabel.AutoSize = $true
    $cbrRateLabel.Text = "Bitrate (e.g. 192k):"
    $cbrRateLabel.Enabled = $true

    $cbrRateTextBox = New-Object System.Windows.Forms.TextBox
    $cbrRateTextBox.Location = New-Object System.Drawing.Point(350, 15)
    $cbrRateTextBox.Size = New-Object System.Drawing.Size(140, 26)
    $cbrRateTextBox.Text = "192k"
    $cbrRateTextBox.BackColor = $InputBackColor
    $cbrRateTextBox.ForeColor = $TextColor
    $cbrRateTextBox.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
    $cbrRateTextBox.Enabled = $true

    $vbrRadioButton = New-Object System.Windows.Forms.RadioButton
    $vbrRadioButton.Location = New-Object System.Drawing.Point(14, 64)
    $vbrRadioButton.AutoSize = $true
    $vbrRadioButton.Text = "VBR (Variable Bitrate)"
    $vbrRadioButton.Checked = $false
    $vbrRadioButton.ForeColor = $TextColor
    $vbrRadioButton.UseVisualStyleBackColor = $false
    $vbrRadioButton.BackColor = $PanelBackColor

    $vbrQualityLabel = New-Object System.Windows.Forms.Label
    $vbrQualityLabel.Location = New-Object System.Drawing.Point(210, 66)
    $vbrQualityLabel.AutoSize = $true
    $vbrQualityLabel.Text = "VBR Quality (0-9):"
    $vbrQualityLabel.Enabled = $false

    $vbrQualityComboBox = New-Object System.Windows.Forms.ComboBox
    $vbrQualityComboBox.Location = New-Object System.Drawing.Point(350, 62)
    $vbrQualityComboBox.Size = New-Object System.Drawing.Size(180, 26)
    $vbrQualityComboBox.DropDownStyle = [System.Windows.Forms.ComboBoxStyle]::DropDownList
    $vbrQualityComboBox.BackColor = $InputBackColor
    $vbrQualityComboBox.ForeColor = $TextColor
    $vbrQualityComboBox.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $vbrQualityComboBox.Enabled = $false
    [void]$vbrQualityComboBox.Items.AddRange(@(
        "0 (Best Quality)",
        "1",
        "2 (High - Recommended)",
        "3",
        "4 (Medium)",
        "5",
        "6",
        "7",
        "8",
        "9 (Smallest File)"
    ))
    $vbrQualityComboBox.SelectedIndex = 2

    $updateAudioMode = {
        $isCbr = $cbrRadioButton.Checked
        $cbrRateLabel.Enabled = $isCbr
        $cbrRateTextBox.Enabled = $isCbr
        $vbrQualityLabel.Enabled = -not $isCbr
        $vbrQualityComboBox.Enabled = -not $isCbr
    }.GetNewClosure()

    $cbrRadioButton.Add_CheckedChanged($updateAudioMode)
    $vbrRadioButton.Add_CheckedChanged($updateAudioMode)

    $audioPanel.Controls.AddRange(@(
        $cbrRadioButton,
        $cbrRateLabel,
        $cbrRateTextBox,
        $vbrRadioButton,
        $vbrQualityLabel,
        $vbrQualityComboBox
    ))

    $TabPage.Controls.Add($sectionLabel)
    $TabPage.Controls.Add($audioPanel)

    return [PSCustomObject]@{
        Panel              = $audioPanel
        CbrRadioButton     = $cbrRadioButton
        VbrRadioButton     = $vbrRadioButton
        CbrRateTextBox     = $cbrRateTextBox
        VbrQualityComboBox = $vbrQualityComboBox
    }
}

function Add-ResizeOptionsSection {
    <#
    .SYNOPSIS
        Adds Enable Resize plus Scale Factor vs Set Dimensions controls to an Image or Video TabPage.
    #>
    param(
        [System.Windows.Forms.TabPage]$TabPage,
        [System.Drawing.Color]$PanelBackColor,
        [System.Drawing.Color]$InputBackColor,
        [System.Drawing.Color]$TextColor
    )

    $enableResizeCheckBox = New-Object System.Windows.Forms.CheckBox
    $enableResizeCheckBox.Location = New-Object System.Drawing.Point(16, 80)
    $enableResizeCheckBox.AutoSize = $true
    $enableResizeCheckBox.Text = "Enable Resize"
    $enableResizeCheckBox.Checked = $false
    $enableResizeCheckBox.ForeColor = $TextColor
    $enableResizeCheckBox.UseVisualStyleBackColor = $false
    $enableResizeCheckBox.BackColor = $PanelBackColor

    $resizePanel = New-Object System.Windows.Forms.Panel
    $resizePanel.Location = New-Object System.Drawing.Point(16, 106)
    $resizePanel.Size = New-Object System.Drawing.Size(548, 114)
    $resizePanel.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
    $resizePanel.BackColor = $PanelBackColor
    $resizePanel.Anchor = (
        [System.Windows.Forms.AnchorStyles]::Top -bor
        [System.Windows.Forms.AnchorStyles]::Left -bor
        [System.Windows.Forms.AnchorStyles]::Right
    )
    $resizePanel.Enabled = $false

    $factorRadioButton = New-Object System.Windows.Forms.RadioButton
    $factorRadioButton.Location = New-Object System.Drawing.Point(14, 16)
    $factorRadioButton.AutoSize = $true
    $factorRadioButton.Text = "Scale by Factor"
    $factorRadioButton.Checked = $true
    $factorRadioButton.ForeColor = $TextColor
    $factorRadioButton.UseVisualStyleBackColor = $false
    $factorRadioButton.BackColor = $PanelBackColor

    $factorLabel = New-Object System.Windows.Forms.Label
    $factorLabel.Location = New-Object System.Drawing.Point(185, 18)
    $factorLabel.AutoSize = $true
    $factorLabel.Text = "Factor (e.g. 0.5, 2):"
    $factorLabel.Enabled = $true

    $factorTextBox = New-Object System.Windows.Forms.TextBox
    $factorTextBox.Location = New-Object System.Drawing.Point(330, 15)
    $factorTextBox.Size = New-Object System.Drawing.Size(100, 26)
    $factorTextBox.Text = "0.5"
    $factorTextBox.BackColor = $InputBackColor
    $factorTextBox.ForeColor = $TextColor
    $factorTextBox.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
    $factorTextBox.Enabled = $true

    $dimensionsRadioButton = New-Object System.Windows.Forms.RadioButton
    $dimensionsRadioButton.Location = New-Object System.Drawing.Point(14, 62)
    $dimensionsRadioButton.AutoSize = $true
    $dimensionsRadioButton.Text = "Set Dimensions"
    $dimensionsRadioButton.Checked = $false
    $dimensionsRadioButton.ForeColor = $TextColor
    $dimensionsRadioButton.UseVisualStyleBackColor = $false
    $dimensionsRadioButton.BackColor = $PanelBackColor

    $widthLabel = New-Object System.Windows.Forms.Label
    $widthLabel.Location = New-Object System.Drawing.Point(185, 64)
    $widthLabel.AutoSize = $true
    $widthLabel.Text = "W:"
    $widthLabel.Enabled = $false

    $widthTextBox = New-Object System.Windows.Forms.TextBox
    $widthTextBox.Location = New-Object System.Drawing.Point(214, 61)
    $widthTextBox.Size = New-Object System.Drawing.Size(80, 26)
    $widthTextBox.Text = "1920"
    $widthTextBox.BackColor = $InputBackColor
    $widthTextBox.ForeColor = $TextColor
    $widthTextBox.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
    $widthTextBox.Enabled = $false

    $heightLabel = New-Object System.Windows.Forms.Label
    $heightLabel.Location = New-Object System.Drawing.Point(304, 64)
    $heightLabel.AutoSize = $true
    $heightLabel.Text = "x  H:"
    $heightLabel.Enabled = $false

    $heightTextBox = New-Object System.Windows.Forms.TextBox
    $heightTextBox.Location = New-Object System.Drawing.Point(350, 61)
    $heightTextBox.Size = New-Object System.Drawing.Size(80, 26)
    $heightTextBox.Text = "1080"
    $heightTextBox.BackColor = $InputBackColor
    $heightTextBox.ForeColor = $TextColor
    $heightTextBox.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
    $heightTextBox.Enabled = $false

    $aspectHintLabel = New-Object System.Windows.Forms.Label
    $aspectHintLabel.Location = New-Object System.Drawing.Point(438, 64)
    $aspectHintLabel.AutoSize = $true
    $aspectHintLabel.Text = "(-1 = auto)"
    $aspectHintLabel.Enabled = $false

    $updateResizeState = {
        $resizePanel.Enabled = $enableResizeCheckBox.Checked
        $useFactor = $factorRadioButton.Checked
        $factorLabel.Enabled = $useFactor
        $factorTextBox.Enabled = $useFactor
        $widthLabel.Enabled = -not $useFactor
        $widthTextBox.Enabled = -not $useFactor
        $heightLabel.Enabled = -not $useFactor
        $heightTextBox.Enabled = -not $useFactor
        $aspectHintLabel.Enabled = -not $useFactor
    }.GetNewClosure()

    $enableResizeCheckBox.Add_CheckedChanged($updateResizeState)
    $factorRadioButton.Add_CheckedChanged($updateResizeState)
    $dimensionsRadioButton.Add_CheckedChanged($updateResizeState)

    $resizePanel.Controls.AddRange(@(
        $factorRadioButton,
        $factorLabel,
        $factorTextBox,
        $dimensionsRadioButton,
        $widthLabel,
        $widthTextBox,
        $heightLabel,
        $heightTextBox,
        $aspectHintLabel
    ))

    $TabPage.Controls.Add($enableResizeCheckBox)
    $TabPage.Controls.Add($resizePanel)

    return [PSCustomObject]@{
        EnableResizeCheckBox  = $enableResizeCheckBox
        Panel                 = $resizePanel
        FactorRadioButton     = $factorRadioButton
        DimensionsRadioButton = $dimensionsRadioButton
        FactorTextBox         = $factorTextBox
        WidthTextBox          = $widthTextBox
        HeightTextBox         = $heightTextBox
    }
}

function Resolve-TabFfmpegArguments {
    <#
    .SYNOPSIS
        Validates the active tab's options and builds the corresponding ffmpeg output arguments.
    #>
    param(
        [string]$Category,
        [PSCustomObject]$AudioControls,
        [PSCustomObject]$ResizeControls,
        [string]$OutputFormat = ""
    )

    if ($Category -eq "Music") {
        if ($AudioControls.CbrRadioButton.Checked) {
            $rawRate = $AudioControls.CbrRateTextBox.Text.Trim()
            if ($rawRate -notmatch '^\d+(\.\d+)?[kKmM]?$') {
                return @{
                    IsValid      = $false
                    ErrorMessage = "Please enter a valid CBR bitrate (e.g. 192k or 320k)."
                    Arguments    = @()
                }
            }
            # Append 'k' to bare numbers so ffmpeg interprets them as kbps rather than bps.
            $normalizedRate = if ($rawRate -match '\d$') { "${rawRate}k" } else { $rawRate.ToLowerInvariant() }
            return @{
                IsValid      = $true
                ErrorMessage = ""
                Arguments    = @("-b:a", $normalizedRate)
            }
        }

        $vbrQuality = ($AudioControls.VbrQualityComboBox.SelectedItem.ToString() -split '\s+')[0]
        return @{
            IsValid      = $true
            ErrorMessage = ""
            Arguments    = @("-q:a", $vbrQuality)
        }
    }

    if ($Category -in @("Image", "Video")) {
        $isGif = $OutputFormat.Trim().TrimStart('.') -ieq "gif"
        $gifFilterSuffix = if ($isGif) { ":flags=lanczos,split[s0][s1];[s0]palettegen[p];[s1][p]paletteuse" } else { "" }

        if (-not $ResizeControls.EnableResizeCheckBox.Checked) {
            if ($isGif) {
                return @{
                    IsValid      = $true
                    ErrorMessage = ""
                    Arguments    = @("-vf", "`"scale=iw:ih${gifFilterSuffix}`"")
                }
            }
            return @{ IsValid = $true; ErrorMessage = ""; Arguments = @() }
        }

        if ($ResizeControls.FactorRadioButton.Checked) {
            $rawFactor = $ResizeControls.FactorTextBox.Text.Trim()
            [double]$factor = 0
            $parsed = [double]::TryParse(
                $rawFactor,
                [System.Globalization.NumberStyles]::Float,
                [System.Globalization.CultureInfo]::InvariantCulture,
                [ref]$factor
            )
            if (-not $parsed -or $factor -le 0) {
                return @{
                    IsValid      = $false
                    ErrorMessage = "Please enter a positive numeric scale factor (e.g. 0.5 or 2)."
                    Arguments    = @()
                }
            }

            $f = $factor.ToString([System.Globalization.CultureInfo]::InvariantCulture)
            $scale = if ($Category -eq "Video") {
                # Round scaled dimensions down to even pixel counts for yuv420p/libx264 compatibility.
                "scale=trunc(iw*${f}/2)*2:trunc(ih*${f}/2)*2"
            } else {
                "scale=iw*${f}:ih*${f}"
            }
            return @{
                IsValid      = $true
                ErrorMessage = ""
                Arguments    = @("-vf", "`"${scale}${gifFilterSuffix}`"")
            }
        }

        $w = $ResizeControls.WidthTextBox.Text.Trim()
        $h = $ResizeControls.HeightTextBox.Text.Trim()
        if ([string]::IsNullOrWhiteSpace($w) -and -not [string]::IsNullOrWhiteSpace($h)) {
            $w = "-1"
        }
        if ([string]::IsNullOrWhiteSpace($h) -and -not [string]::IsNullOrWhiteSpace($w)) {
            $h = "-1"
        }

        if ($w -notmatch '^(-1|-2|[1-9]\d*)$' -or $h -notmatch '^(-1|-2|[1-9]\d*)$' -or ($w -notmatch '^[1-9]\d*$' -and $h -notmatch '^[1-9]\d*$')) {
            return @{
                IsValid      = $false
                ErrorMessage = "Please enter valid pixel dimensions (positive integers, or -1 on one axis to preserve aspect ratio)."
                Arguments    = @()
            }
        }

        if ($Category -eq "Video") {
            if ($w -eq "-1") { $w = "-2" }
            if ($h -eq "-1") { $h = "-2" }
        }

        return @{
            IsValid      = $true
            ErrorMessage = ""
            Arguments    = @("-vf", "`"scale=${w}:${h}${gifFilterSuffix}`"")
        }
    }

    return @{ IsValid = $true; ErrorMessage = ""; Arguments = @() }
}

# Dark theme palette matching repo WinForms conventions
$formBackColor = [System.Drawing.Color]::FromArgb(40, 44, 52)
$surfaceBackColor = [System.Drawing.Color]::FromArgb(32, 34, 39)
$buttonBackColor = [System.Drawing.Color]::FromArgb(52, 57, 68)
$textForeColor = [System.Drawing.Color]::White

# Main Form
$mainForm = New-Object System.Windows.Forms.Form
$mainForm.Text = "Convert Selected File(s)"
$mainForm.ClientSize = New-Object System.Drawing.Size(620, 580)
$mainForm.MinimumSize = New-Object System.Drawing.Size(560, 540)
$mainForm.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
$mainForm.AutoScaleMode = [System.Windows.Forms.AutoScaleMode]::Dpi
$mainForm.BackColor = $formBackColor
$mainForm.ForeColor = $textForeColor
$mainForm.Font = New-Object System.Drawing.Font("Segoe UI", 9.5)

# Selected Files section
$filesLabel = New-Object System.Windows.Forms.Label
$filesLabel.Location = New-Object System.Drawing.Point(16, 14)
$filesLabel.AutoSize = $true
$filesLabel.Text = "Selected Files ($($SelectedFiles.Count)):"

$selectedFilesListBox = New-Object System.Windows.Forms.ListBox
$selectedFilesListBox.Location = New-Object System.Drawing.Point(16, 38)
$selectedFilesListBox.Size = New-Object System.Drawing.Size(588, 130)
$selectedFilesListBox.IntegralHeight = $false
$selectedFilesListBox.HorizontalScrollbar = $true
$selectedFilesListBox.BackColor = $surfaceBackColor
$selectedFilesListBox.ForeColor = $textForeColor
$selectedFilesListBox.Anchor = (
    [System.Windows.Forms.AnchorStyles]::Top -bor
    [System.Windows.Forms.AnchorStyles]::Left -bor
    [System.Windows.Forms.AnchorStyles]::Right
)
foreach ($file in $SelectedFiles) {
    [void]$selectedFilesListBox.Items.Add($file)
}

# Output Directory section
$outputDirHeaderLabel = New-Object System.Windows.Forms.Label
$outputDirHeaderLabel.Location = New-Object System.Drawing.Point(16, 180)
$outputDirHeaderLabel.AutoSize = $true
$outputDirHeaderLabel.Text = "Output Directory:"

$folderBrowserDialog = New-Object System.Windows.Forms.FolderBrowserDialog
$folderBrowserDialog.Description = "Select Output Directory"
$folderBrowserDialog.ShowNewFolderButton = $true

$browseFolderButton = New-ThemedButton `
    -Text "Browse..." `
    -Location (New-Object System.Drawing.Point(16, 204)) `
    -Size (New-Object System.Drawing.Size(104, 30)) `
    -Anchor ([System.Windows.Forms.AnchorStyles]::Top -bor [System.Windows.Forms.AnchorStyles]::Left) `
    -BackColor $buttonBackColor `
    -ForeColor $textForeColor

$outputDirLabel = New-Object System.Windows.Forms.Label
$outputDirLabel.Location = New-Object System.Drawing.Point(128, 204)
$outputDirLabel.Size = New-Object System.Drawing.Size(476, 30)
$outputDirLabel.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
$outputDirLabel.BackColor = $surfaceBackColor
$outputDirLabel.ForeColor = $textForeColor
$outputDirLabel.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
$outputDirLabel.AutoEllipsis = $true
$outputDirLabel.Anchor = (
    [System.Windows.Forms.AnchorStyles]::Top -bor
    [System.Windows.Forms.AnchorStyles]::Left -bor
    [System.Windows.Forms.AnchorStyles]::Right
)
$outputDirLabel.Text = if ($Script:OutputDirectory) { $Script:OutputDirectory } else { "No folder selected" }

$browseFolderButton.Add_Click({
    if (-not [string]::IsNullOrWhiteSpace($Script:OutputDirectory) -and (Test-Path -LiteralPath $Script:OutputDirectory)) {
        $folderBrowserDialog.SelectedPath = $Script:OutputDirectory
    }
    if ($folderBrowserDialog.ShowDialog($mainForm) -eq [System.Windows.Forms.DialogResult]::OK) {
        $Script:OutputDirectory = $folderBrowserDialog.SelectedPath
        $outputDirLabel.Text = $Script:OutputDirectory
    }
})

# Category TabControl (Music, Image, Video)
$mediaTabControl = New-Object System.Windows.Forms.TabControl
$mediaTabControl.Location = New-Object System.Drawing.Point(16, 248)
$mediaTabControl.Size = New-Object System.Drawing.Size(588, 270)
$mediaTabControl.Anchor = (
    [System.Windows.Forms.AnchorStyles]::Top -bor
    [System.Windows.Forms.AnchorStyles]::Bottom -bor
    [System.Windows.Forms.AnchorStyles]::Left -bor
    [System.Windows.Forms.AnchorStyles]::Right
)

$musicTabInfo = New-MediaCategoryTab -Title "Music" -FormatExamples "mp3, flac, wav" -PageBackColor $surfaceBackColor -InputBackColor $formBackColor -TextColor $textForeColor
$musicTab = $musicTabInfo.TabPage
$musicFormatTextBox = $musicTabInfo.FormatTextBox
$musicAudioControls = Add-AudioEncodingSection -TabPage $musicTab -PanelBackColor $surfaceBackColor -InputBackColor $formBackColor -TextColor $textForeColor

$imageTabInfo = New-MediaCategoryTab -Title "Image" -FormatExamples "png, jpg, webp" -PageBackColor $surfaceBackColor -InputBackColor $formBackColor -TextColor $textForeColor
$imageTab = $imageTabInfo.TabPage
$imageFormatTextBox = $imageTabInfo.FormatTextBox
$imageResizeControls = Add-ResizeOptionsSection -TabPage $imageTab -PanelBackColor $surfaceBackColor -InputBackColor $formBackColor -TextColor $textForeColor

$videoTabInfo = New-MediaCategoryTab -Title "Video" -FormatExamples "mp4, mkv, webm" -PageBackColor $surfaceBackColor -InputBackColor $formBackColor -TextColor $textForeColor
$videoTab = $videoTabInfo.TabPage
$videoFormatTextBox = $videoTabInfo.FormatTextBox
$videoResizeControls = Add-ResizeOptionsSection -TabPage $videoTab -PanelBackColor $surfaceBackColor -InputBackColor $formBackColor -TextColor $textForeColor

$formatTextBoxes = @{
    Music = $musicFormatTextBox
    Image = $imageFormatTextBox
    Video = $videoFormatTextBox
}

$resizeControlsByTab = @{
    Image = $imageResizeControls
    Video = $videoResizeControls
}

[void]$mediaTabControl.TabPages.Add($musicTab)
[void]$mediaTabControl.TabPages.Add($imageTab)
[void]$mediaTabControl.TabPages.Add($videoTab)

# Bottom Action Buttons
$bottomRightAnchor = [System.Windows.Forms.AnchorStyles]::Bottom -bor [System.Windows.Forms.AnchorStyles]::Right

$convertButton = New-ThemedButton `
    -Text "Convert" `
    -Location (New-Object System.Drawing.Point(408, 532)) `
    -Size (New-Object System.Drawing.Size(94, 32)) `
    -Anchor $bottomRightAnchor `
    -BackColor $buttonBackColor `
    -ForeColor $textForeColor

$closeButton = New-ThemedButton `
    -Text "Close" `
    -Location (New-Object System.Drawing.Point(510, 532)) `
    -Size (New-Object System.Drawing.Size(94, 32)) `
    -Anchor $bottomRightAnchor `
    -BackColor $buttonBackColor `
    -ForeColor $textForeColor

$convertButton.Add_Click({
    if ($SelectedFiles.Count -eq 0) {
        [void][System.Windows.Forms.MessageBox]::Show($mainForm, "No files were selected to convert.", "Missing Files", "OK", "Warning")
        return
    }
    if ([string]::IsNullOrWhiteSpace($Script:OutputDirectory) -or -not (Test-Path -LiteralPath $Script:OutputDirectory)) {
        [void][System.Windows.Forms.MessageBox]::Show($mainForm, "Please choose a valid output directory first.", "Missing Output Directory", "OK", "Warning")
        return
    }

    $activeCategory = $mediaTabControl.SelectedTab.Text
    $requestedFormat = $formatTextBoxes[$activeCategory].Text.Trim().TrimStart('.')
    [bool]$keepFormat = [string]::IsNullOrWhiteSpace($requestedFormat)

    $resolved = Resolve-TabFfmpegArguments `
        -Category $activeCategory `
        -AudioControls $musicAudioControls `
        -ResizeControls $resizeControlsByTab[$activeCategory] `
        -OutputFormat $requestedFormat
    if (-not $resolved.IsValid) {
        [void][System.Windows.Forms.MessageBox]::Show($mainForm, $resolved.ErrorMessage, "Invalid Option", "OK", "Warning")
        return
    }

    foreach ($file in $SelectedFiles) {
        $curFilePath = $file.Trim()
        $curFileName = [System.IO.Path]::GetFileNameWithoutExtension($curFilePath)
        $outputFormat = if ($keepFormat) {
            [System.IO.Path]::GetExtension($curFilePath).TrimStart('.')
        } else {
            $requestedFormat
        }
        $fileResolved = if ($keepFormat) {
            Resolve-TabFfmpegArguments `
                -Category $activeCategory `
                -AudioControls $musicAudioControls `
                -ResizeControls $resizeControlsByTab[$activeCategory] `
                -OutputFormat $outputFormat
        } else {
            $resolved
        }
        $curOutputPath = Join-Path -Path $Script:OutputDirectory -ChildPath "$curFileName.$outputFormat"
        $ffmpegArgs = @("-y", "-i", "`"$curFilePath`"") + $fileResolved.Arguments + @("`"$curOutputPath`"")
        Start-Process -FilePath "ffmpeg.exe" -ArgumentList $ffmpegArgs -NoNewWindow -Wait
    }

    $mainForm.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $mainForm.Close()
})

$closeButton.Add_Click({
    $mainForm.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $mainForm.Close()
})

$mainForm.AcceptButton = $convertButton
$mainForm.CancelButton = $closeButton

$mainForm.Controls.AddRange(@(
    $filesLabel,
    $selectedFilesListBox,
    $outputDirHeaderLabel,
    $browseFolderButton,
    $outputDirLabel,
    $mediaTabControl,
    $convertButton,
    $closeButton
))

[void]$mainForm.ShowDialog()
