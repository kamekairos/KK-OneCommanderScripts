# KK-OneCommanderScripts

A collection of PowerShell scripts and GUI utilities for the dual-pane Windows file manager [OneCommander](https://www.onecommander.com/). This script pack adds interactive terminal/script execution (preventing hidden or auto-closing console windows), Windows `PATH` inspection and cleanup, FFmpeg batch media conversion and resizing (both a tabbed GUI and one-click presets), dual-pane file/folder helpers, persistent custom PowerShell directory variables, and Android/ADB app management.

## Repository Layout

Files are split into two main folders during installation so only menu-facing actions appear inside OneCommander:

- **`KK\`** → Installed to `<OneCommander>\UserResources\Scripts\KK`. Contains the categorized script folders that appear directly in OneCommander's **Scripts** menu.
- **`OC\`** → Installed to `<OneCommander>\UserResources\KK`. Contains the tool updater (`Update-Tools.ps1`), shared helper dialogs (`SharedScripts\`), persistent exported data (`Export\CusPSVars.xml`), and auto-installed external tools/libraries (`Tools\`).

---

## Prerequisites

- **Windows 10 / 11**
- **OneCommander (v3+)** — **Must be running** during installation and updates so the scripts can locate your OneCommander directory automatically from the running `OneCommander.exe` process.
- **PowerShell 7+ (`pwsh.exe`)** — Required to execute the `#PWSH` / `#PS7` scripts. Automatically checked and offered via `winget` when installing through `Run.bat` / `Install-PreReqs.ps1`.
- **Windows Terminal (`wt.exe`)** — Recommended and required for `[GUI] - Open Any Shell In Terminal Here.ps1`. Also checked and offered via `winget` when installing through `Run.bat` / `Install-PreReqs.ps1`.
- **CLI Tools (`adb`, `aapt2`, `ffmpeg`)** — Manual installation is **not** required. During setup, for all tools, if a tool is already detected on `PATH` it is skipped; otherwise it is automatically installed to `<OneCommander>\UserResources\KK\Tools` and that folder is added to your User `PATH`.
- **Windows Clipboard History** *(Optional — required for `[GUI] - Rename Selected File With ClipBoard History Item.ps1`)* — Enable under **Settings > System > Clipboard > Clipboard history** (`Win + V`).

---

## Installation Instructions

### First-Time Installation

1. **Clone or download this repository** to any local folder:
   ```powershell
   git clone https://github.com/kamekairos/KK-OneCommanderScripts.git
   cd KK-OneCommanderScripts
   ```
2. **Start OneCommander** and keep it running while installing.
3. **Run `Run.bat`** (double-click `Run.bat`, or run `.\Install-PreReqs.ps1` from PowerShell):
   - `Install-PreReqs.ps1` checks whether **Windows Terminal (`wt.exe`)** and **PowerShell 7+ (`pwsh.exe`)** are installed, prompts to install any missing prerequisites via `winget`, and then automatically invokes `Install.ps1`.
   - *(If you already have PowerShell 7+ and Windows Terminal installed, you can alternatively run `.\Install.ps1` directly.)*
4. **Respond `Yes` when prompted `"Update Tool Utilities and Libraries Now? (Y/N)"`** on a first-time install:
   - Invokes `OC\Update-Tools.ps1` (using `aria2c.exe` to accelerate downloads). **For all tools, if the tool is already detected on `PATH` it is skipped; otherwise it is installed to the `<OneCommander>\UserResources\KK\Tools` folder and that folder is added to your User `PATH`:**
     - **ADB** (`adb.exe` and platform-tools DLLs — skipped if on `PATH`, otherwise installed to `KK\Tools`)
     - **AAPT2** (`aapt2.exe` — skipped if on `PATH`, otherwise installed to `KK\Tools`)
     - **FFmpeg** (`ffmpeg.exe`, `ffplay.exe`, `ffprobe.exe` — skipped if on `PATH`, otherwise installed to `KK\Tools`)
     - **aria2** (`aria2c.exe` — multi-connection downloader installed to `KK\Tools` to speed up archive downloads)
     - **Microsoft Windows SDK .NET Reference** (`Microsoft.Windows.SDK.NET.dll` and `WinRT.Runtime.dll` — WinRT interop assemblies installed to `KK\Tools` for features such as Windows Clipboard History)
5. **What `Install.ps1` configures automatically**:
   - Stops any running `adb.exe` process to avoid file locks, deploys `KK\` → `<OneCommander>\UserResources\Scripts\KK` and `OC\` → `<OneCommander>\UserResources\KK`, and ensures `<OneCommander>\UserResources\KK\Export` exists.
   - Creates or updates `<OneCommander>\Settings\OneCommanderProfile.ps1` to load custom directory variables from `Export\CusPSVars.xml`, and links it into both your **Windows PowerShell 5.1** and **PowerShell 7+** `$PROFILE` files.
   - Removes `-NoProfile` from `<OneCommander>\Settings\ScriptExecutors.json` so scripts launched from OneCommander load your PowerShell profile variables.

### Updating

1. Pull the latest changes from the repository (`git pull`).
2. Ensure **OneCommander is running** (or pass `-UserResourcesPath "<path>"` to `Update.ps1`).
3. Run **`Update.bat`** (or `pwsh -File .\Update.ps1`).
   - Quickly syncs updated files from `KK\` → `<OneCommander>\UserResources\Scripts\KK` and `OC\` → `<OneCommander>\UserResources\KK` without repeating prerequisite checks, profile updates, or tool downloads.

---

## Script Categories & Folder Synopsis

| Category / Folder | Synopsis |
| --- | --- |
| `KK\Android` | Inspect installed Android apps (Third-Party, System, or Both) with common names and run batch ADB actions. |
| `KK\Env Variables` | Inspect, append/prepend to, and deduplicate Windows User and System `PATH` environment variables. |
| `KK\Ffmpeg` | Tabbed GUI converter for Music, Image, and Video files, plus subfolders of one-click presets. |
| `KK\Ffmpeg\Audio` | One-click audio conversions (MP3 and FLAC) saved alongside the selected source files. |
| `KK\Ffmpeg\Images` | One-click batch image downscaling (`_half` and `_quarter`) saved alongside the source files. |
| `KK\Ffmpeg\Video` | One-click batch video downscaling (`_half` and `_quarter`) with audio stream copy. |
| `KK\File-Folder` | Dual-pane transfers/merging, Mark-of-the-Web internet unblocking, and clipboard-history file renaming. |
| `KK\PowerShell` | Persistent custom PowerShell directory variables (`cd $MyDir`) and OneCommander environment diagnostics. |
| `KK\Terminal` | Interactive `.bat`/`.cmd`/`.ps1` execution and a Windows Terminal profile launcher. |

### `KK\Android`

*Inspect installed Android applications (Third-Party, System, or Both) with human-readable app labels and perform batch ADB package actions.*

- **`Get Installed Apps And Info.ps1`** — Dark-themed WinForms & `Out-GridView` utility (also supports `-NoGui` CLI automation) that uses `adb.exe` and `aapt2.exe` to enumerate Third-Party, System, or Both packages across device user profiles, stream manifests/resources for fast cached `aapt2 dump badging` common-name resolution (with an optional ADB-Only mode), and display results in a searchable, sortable, multi-select `ListBox`. Supports **Out-GridView**, **CSV/JSON export**, **Pull APK(s) / Split-APK bundles to a chosen folder**, **Install / Sideload APKs**, **Uninstall** (standard or `--user` system debloat with `-k` option), **Restore Uninstalled System Apps**, **Uninstall System Updates**, **Clear Cache / Trim Caches**, **Clear Data**, **Enable / Disable**, **Force Stop**, **Launch App**, **App Info on Phone**, **Permissions & `dumpsys` inspection**, and **Wireless ADB pair/connect**.
- *(A shared WinForms ADB device serial / `IP:Port` selector helper is also included at `OC\SharedScripts\Get-ADBDevice.ps1`.)*

### `KK\Env Variables`

*Inspect, modify, and clean up Windows User and System `PATH` environment variables directly from OneCommander.*

- **`Add Cur_Directory To PATH.ps1`** — Elevates as Administrator if needed, lets you choose **Top** (prepend) or **Bottom** (append) and **User** or **System** scope, adds OneCommander's active pane directory to `PATH` (preserving unexpanded `%VAR%` tokens), and previews the resulting `PATH` entries in `Out-GridView`.
- **`Display PATH Entries.ps1`** — Prompts for **User**, **System**, or **Both** `PATH` scopes, expands embedded environment variables, and displays the sorted entries in `Out-GridView`.
- **`Display Duplicate PATH Entries.ps1`** — Read-only diagnostic that identifies overlapping paths present in both your User and System `PATH` variables and displays them in `Out-GridView`.
- **`Clean Duplicate PATH Entries.ps1`** — Elevates as Administrator if needed, deduplicates repeated entries within User and System `PATH`s, reports entries that overlap between User and System `PATH`s, and optionally removes those overlaps from your chosen scope.

### `KK\Ffmpeg`

*Batch media conversion, audio transcoding, and image/video scaling powered by `ffmpeg.exe`.*

- **`[GUI] - Convert Selected File(s) To....ps1`** — Dark-themed WinForms converter preloaded with OneCommander's selected files. Select an output directory and configure conversion across three tabs (leaving the output format blank preserves each file's original extension):
  - **Music**: Convert audio formats (e.g., `mp3`, `flac`, `wav`) using **CBR** bitrate (e.g., `192k`, `320k`) or **VBR** quality (`0`–`9`).
  - **Image**: Convert image formats (e.g., `png`, `jpg`, `webp`) with optional **Resize** (**Scale by Factor** or **Set Dimensions** `W x H`, supporting `-1` to preserve aspect ratio).
  - **Video**: Convert video formats (e.g., `mp4`, `mkv`, `webm`) with optional **Resize** (**Scale by Factor** or **Set Dimensions**, automatically rounding to even dimensions / `-2` for codec compatibility).

#### `KK\Ffmpeg\Audio`

*One-click audio conversions written next to the selected source files.*

- **`Convert Selected File(s) To Mp3.ps1`** — Converts or extracts audio (`-vn`) from selected files into highest-quality VBR MP3 (`-q:a 0`).
- **`Convert Selected File(s) To Flac.ps1`** — Encodes selected files using FFmpeg's FLAC lossless codec at compression level `12`. *(Note: currently writes output files with a `.mp3` extension in the script until updated to `.flac`.)*

#### `KK\Ffmpeg\Images`

*One-click batch image downscaling written next to the selected source files.*

- **`Resize Image(s) To Half.ps1`** — Scales selected images to 50% (`0.5x`) width and height with a `_half` filename suffix.
- **`Resize Image(s) To Quarter.ps1`** — Scales selected images to 25% (`0.25x`) width and height with a `_quarter` filename suffix.

#### `KK\Ffmpeg\Video`

*One-click batch video downscaling written next to the selected source files (copies the audio stream with `-c:a copy` and rounds video dimensions to even pixel counts).*

- **`Resize Video(s) To Half.ps1`** — Scales selected videos to 50% resolution with a `_half` filename suffix.
- **`Resize Video(s) To Quarter.ps1`** — Scales selected videos to 25% resolution with a `_quarter` filename suffix.

### `KK\File-Folder`

*Dual-pane file operations, internet Mark-of-the-Web unblocking, and clipboard-assisted renaming.*

- **`Merge Entire Directories From Both Panes Into Single Folder.ps1`** — Opens a destination folder picker and recursively copies the contents of both OneCommander's active pane and inactive (opposite) pane into the chosen folder.
- **`Move Folder Contents To Opposite Pane.ps1`** — Moves all items from the active pane's current directory into the inactive (opposite) pane's directory.
- **`Unblock Files From Internet Entire Folder.ps1`** — Recursively runs `Unblock-File` across every file inside the active pane's directory tree to remove Windows internet download (`Zone.Identifier`) blocks.
- **`Unblock Files From Internet Selected Files.ps1`** — Runs `Unblock-File` on only the selected file(s) in OneCommander.
- **`[GUI] - Rename Selected File With ClipBoard History Item.ps1`** — Reads text entries from Windows Clipboard History (`Win + V`), displays them in a dark-themed picker GUI, strips invalid filename characters, and renames the selected file while keeping its original extension.

### `KK\PowerShell`

*Persistent custom PowerShell path variables synced across shells via `OneCommanderProfile.ps1`, plus OneCommander environment diagnostics.*

- **`Add CurrentDir To PS Default Variables.ps1`** — Prompts for a variable name and saves OneCommander's active directory to `Export\CusPSVars.xml`. Because `OneCommanderProfile.ps1` loads these as global variables at startup, you can jump to saved paths in future PowerShell sessions with `cd $<VarName>`.
- **`List And Optionally Remove Custom PS Variables.ps1`** — Displays all saved custom directory variables in `Out-GridView` and optionally lets you multi-select entries to delete from `CusPSVars.xml`.
- **`Output Env Vars From OC.ps1`** — Prints OneCommander's injected environment variables (`Current_Dir`, `Current_Dir_Inactive`, `Selected_Files`, `Selected_Files_Inactive`, `OC_SCRIPTS_DIR`, `OC_SETTINGS_DIR`, `OC_USERDATA_DIR`) for quick reference and script debugging.

### `KK\Terminal`

*Interactive script launchers that keep console output visible, plus a Windows Terminal profile switcher.*

- **`Execute Batch or Cmd File Interactively.ps1`** — Runs selected `.bat` or `.cmd` file(s) using `cmd /K` so the prompt stays open to inspect output and errors after execution.
- **`Execute PowerShell Script File In Interactive Shell Windows Terminal.ps1`** — Runs selected `.ps1` script(s) using `pwsh.exe -NoExit -File` so the PowerShell 7 session remains interactive after the script completes.
- **`[GUI] - Open Any Shell In Terminal Here.ps1`** — Reads your Windows Terminal `settings.json`, displays installed shell profiles (PowerShell, CMD, WSL, Git Bash, etc.) in a GUI selector, and opens the chosen shell in Windows Terminal at OneCommander's active directory.

---

## Support

- If you have questions or would like to contribute to this script pack, email **kamekairos@gmail.com**.
- Bug reports and feature requests can be posted on the OneCommander Google Group or opened as an issue in this repository.

## License

Licensed under the [MIT License](LICENSE).
