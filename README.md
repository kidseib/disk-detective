# Disk Detective

**A local Windows storage cleaner with verified cross-drive moves.**

[![Latest release](https://img.shields.io/github/v/release/kidseib/disk-detective?style=flat-square&label=release&color=2f81f7)](https://github.com/kidseib/disk-detective/releases)
[![License: MIT](https://img.shields.io/badge/license-MIT-2ea043?style=flat-square)](LICENSE)
[![Windows checks](https://github.com/kidseib/disk-detective/actions/workflows/windows-check.yml/badge.svg?branch=main)](https://github.com/kidseib/disk-detective/actions/workflows/windows-check.yml)
[![Windows 10 and 11](https://img.shields.io/badge/Windows-10%20%7C%2011-0078D4?style=flat-square&logo=windows&logoColor=white)](#requirements)
[![PowerShell 5.1](https://img.shields.io/badge/PowerShell-5.1-5391FE?style=flat-square&logo=powershell&logoColor=white)](#requirements)
[![No network](https://img.shields.io/badge/network-none-2ea043?style=flat-square)](#privacy)

> **Version 2.0 — CleanMyPC** is the newest version. It is a single-file rewrite that adds an automatic autopilot, a grown-cache mover, whole-drive diagnosis and Windows-level reclaims. Download **`CleanMyPC.zip`**.
>
> The original multi-file app (**1.x**) is unchanged and still in this repository: [Disk Detective 1.x](#disk-detective-1x).

## Quick start

### CleanMyPC 2.0

1. Download `CleanMyPC.zip` — from the [latest release](https://github.com/kidseib/disk-detective/releases/latest) or straight from this repository.
2. Extract the three files into one folder and keep them together.
3. Double-click `Run CleanMyPC.bat`.

There is no installer, no server and no internet connection. Most of it works without administrator rights; the few Windows-level actions ask for permission when you press them.

Windows may show a SmartScreen prompt because the app is not code-signed. Confirm the files came from this repository, then allow it only if you trust it. If PowerShell says scripts are disabled, start it with `Run CleanMyPC.bat` (not by right-clicking the `.ps1`), which sets the policy for that one launch only.

### Disk Detective 1.x

Download `Disk Detective.zip` from this repository (the [v1.0.0 release](https://github.com/kidseib/disk-detective/releases/tag/v1.0.0) has the same app), extract everything, and run `Disk Detective.bat` — or `DiskDetectiveLauncher.exe` if the launcher is in the folder you downloaded.

## What CleanMyPC does

One file, one window, five tabs.

### Clean up

Seventeen known cache locations — browser and GPU shader caches, Windows temporary files, update downloads, crash dumps, package manager caches, and so on. Each is labelled **Safe** (rebuilds itself) or **Careful** (may hold something you want), with what it is and whether it needs administrator rights. Press **Scan**, tick, press **Clean**. Only the contents are deleted and locked files are skipped, so a running program cannot be broken by it.

### Biggest files

Lists the largest individual files on the drive with a verdict beside each one: *Safe - app cache*, *No - installed program*, *Safe - log file*, *Probably keep - unknown*. **Remove safe leftovers** deletes only the rows judged safe. This is the tab for the "what is this 1.6 GB thing" question.

### Why is it full?

Reads the whole drive once and produces a plain-text report: biggest folders, what is inside `AppData\Local` and inside your user profile, the biggest programs, and the space Windows keeps for itself (`Windows.old`, `hiberfil.sys`, `pagefile.sys`, `WinSxS`, the Recycle Bin, System Restore).

Below the report are the three actions that actually give back several GB on a small drive, each running Windows' own tool with your permission:

- **Open Disk Cleanup** — this is what removes `Windows.old`, the previous Windows installation left behind by an upgrade.
- **Squeeze the component store** — `DISM /Online /Cleanup-Image /StartComponentCleanup /ResetBase`, usually 2–8 GB, 10–30 minutes.
- **Turn off hibernation** — deletes `hiberfil.sys`, which is normally about the size of your RAM, and turns off hibernate and Fast Startup.

Nothing is deleted without a confirmation, and `WinSxS` is never touched by hand.

### Move to another drive

Finds cache folders that can live elsewhere and moves the ones you tick: browser caches, shader caches, Unity, npm, pip, NuGet, Gradle, Maven, chat apps, Spotify, VRChat. **Move an app or game folder…** does the same for any folder you pick, such as a game directory or a media folder. **Find Freebuff install…** locates the usual per-user Freebuff Desktop install folder and adds it to the same verified move flow. Freebuff must be closed; its original path becomes a junction, and its updater or uninstaller may not support relocated installs.

A move copies the folder, checks the file count and total bytes, renames the original, creates the junction, checks that the junction resolves, and only then deletes the old copy. Any failure rolls back so the original stays where it was. **Put ticked back on C:** reverses a move.

This is the same move engine as 1.1.0: `robocopy` for the copy and `mklink /J` for the link.

**It refuses** a drive root, `Windows`, `Program Files`, `ProgramData`, `Recovery`, the whole user profile, the `AppData` roots, a folder that is already a link, a move to the same drive, and a destination that is too small or disconnected.

### Autopilot

A Windows scheduled task that runs every two hours and at sign-in, with no window. You set two numbers and a drive:

- **keep at least N GB free** — below that line it cleans the safe categories.
- **move any cache over N GB** — any known cache that grows past that size is moved to the other drive on the next check, even while C: still has room.

Because a moved cache is a junction, the program keeps using the same `C:\...` path and the bytes land on the other drive — permanently, however often it rebuilds that cache. At most two moves per run, and only on the built-in list of caches. It never touches the Careful categories, and it never deletes anything it does not recognise.

The tab shows the last runs and the fill rate it has measured: *"losing about 2.4 GB a day; at that rate the drive is full in roughly 3 days."*

### Diagnostic report

`Send Report.bat` (or `-Diag`) writes `CleanMyPC-report.txt`: Windows build and RAM, every drive and its free space, the whole-drive breakdown, the space Windows keeps, the biggest installed programs, the 40 biggest files with a verdict each, every cache folder it can move, and the app's own settings and run history. It is meant for pasting somewhere when you want help. It contains file and folder names, so review it before sharing it publicly.

## Command line

```powershell
.\CleanMyPC.ps1 -Headless          # list the cache categories and their sizes
.\CleanMyPC.ps1 -Headless -Clean   # empty the safe categories, no window
.\CleanMyPC.ps1 -Headless -Report  # print the whole-drive report
.\CleanMyPC.ps1 -Diag              # write the diagnostic report
.\CleanMyPC.ps1 -Auto              # one autopilot pass, no window
```

## Status

2.0 is new. The delete engine, the space-snapshot maths, the file verdicts, the settings and run history, and the autopilot's decision logic are unit-tested; the window, the scheduled task and real junction moves have **not** been run on Windows yet. If you want the version that has been through releases, use 1.x. If you try 2.0, run it on one small cache first and keep a backup of anything irreplaceable.

## Safety

- Only known, rebuildable locations are cleaned, and only their contents. Locked files are skipped.
- Nothing is offered for deletion from an installed program, `WindowsApps`, or a system folder.
- Moves are copy, verify, link, then delete — with rollback at every step.
- Moving needs a different drive, checks free space first, and refuses protected folders.
- The Windows-level actions are Windows' own tools, run with your permission.
- The app has no telemetry and makes no network requests.

## Privacy

Everything runs on your PC. There is no server, no account and no internet connection; file names and results stay on the computer. Reports are files you choose to create. See [PRIVACY.md](PRIVACY.md).

## Requirements

- Windows 10 or 11
- Windows PowerShell 5.1 (included with Windows)
- .NET Framework 4.8 (included with Windows 10 and 11)

Administrator rights are optional. They are needed only for the Windows Update cache, the font cache, the component store and hibernation.

## Troubleshooting

### Nothing happens when I double-click the `.bat`

Run `Run CleanMyPC.bat` from the folder you extracted, not from inside the zip. If it still does not open, right-click the downloaded zip → **Properties** → tick **Unblock** → **Apply**, then extract again.

### PowerShell says scripts are disabled

Use `Run CleanMyPC.bat`, which sets the policy for that launch only. Do not turn off PowerShell security for the whole PC; if a policy is enforced by an employer or school, ask the person who manages the computer.

### Antivirus flags it

Unsigned PowerShell tools are sometimes flagged for how they behave rather than because a known virus was found. Check the SHA-256 published with the release. If it matches and the report is clean, allow only that file — never disable real-time protection or exclude your whole Downloads folder. If it does not match, delete it and download again.

## Disk Detective 1.x

The original app is not going away and is unchanged by this release:

- `DiskDetective.ps1`, `DiskDetective.Core.ps1`, `DiskDetective.Data.ps1`, `DiskDetective.Tools.ps1`
- `Disk Detective.bat`, `DiskDetectiveLauncher.exe` (built by `build/Build-Release.ps1`), `Disk Detective.zip`
- `HOW TO USE.txt` and `FEATURES.txt` describe it
- the [windows-check workflow](.github/workflows/windows-check.yml) parses and self-tests it on every push

Its features that 2.0 does not have: a visual space map, duplicate finding, quarantine with undo, and a crash-recovery journal for interrupted moves.

The published `Disk Detective 1.0.0.zip` has a clean VirusTotal report (SHA-256 `7b0230650b037e545d15f608b06f0889adbc7c3607e551a7cc9364a57dd7966e`). `2.0` has not been scanned; a fresh release will need its own report.

## Building from source

2.0 is a single script with no build step: it is `CleanMyPC.ps1`, and `CleanMyPC.zip` is the three files zipped.

1.x is built on Windows: install the .NET SDK, then run `.\build\Build-Release.ps1 -Version 1.1.0`. It assembles the release files and writes `dist\Disk Detective 1.1.0.zip`. It does not sign, commit or publish anything.

## Code signing policy

See [CODE_SIGNING.md](CODE_SIGNING.md). Neither app is signed today. A future signed release will be published from this repository and verified the same way.

## AI disclosure

Both apps were built with **Buffy**, the AI coding agent behind **Codebuff**. Buffy wrote and reviewed the application code, tests, documentation and packaging, and prepared the GitHub releases. The project owner directed the work, reviewed the results, and authorized publication.

Neither app uses AI at runtime, calls an AI service, or sends your data anywhere. AI-assisted code can contain mistakes, so review and test it before relying on it for important files.

## Contributors

- **kidseib** — project owner
- **Buffy (Codebuff)** — AI coding agent
- **Freebuff** — cloud development workspace

See [CONTRIBUTORS.md](CONTRIBUTORS.md) for details.

## License

Released under the [MIT License](LICENSE). Copyright © 2026 kidseib.
