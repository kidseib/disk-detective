#requires -version 5.1
<#
    CleanMyPC - a small, careful disk cleanup app for Windows.

    It only ever looks at, and deletes from, a fixed list of temporary and cache
    folders that Windows and your apps rebuild when they need them again. It never
    touches your documents, photos, downloads, save games, installed programs,
    registry or Windows installation.

    Start it by double-clicking "Run CleanMyPC.bat".
    From PowerShell you can also run:

        powershell -ExecutionPolicy Bypass -File .\CleanMyPC.ps1

    Or without any window:

        .\CleanMyPC.ps1 -Headless          # show how much each category holds
        .\CleanMyPC.ps1 -Headless -Clean   # also delete the safe categories
#>

[CmdletBinding()]
param(
    [switch]$Headless,
    [switch]$Clean,
    [switch]$Report,
    [switch]$Auto,
    [switch]$Diag
)

$ErrorActionPreference = 'SilentlyContinue'
$ProgressPreference    = 'SilentlyContinue'
$script:scriptPath     = $MyInvocation.MyCommand.Path


# ------------------------------------------------------------------ helpers ---

function Format-Size {
    param([double]$Bytes)
    if ($Bytes -ge 1TB) { return ('{0:N2} TB' -f ($Bytes / 1TB)) }
    if ($Bytes -ge 1GB) { return ('{0:N2} GB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N1} MB' -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ('{0:N0} KB' -f ($Bytes / 1KB)) }
    return ('{0:N0} B' -f $Bytes)
}

function Get-DriveLetter {
    if ($env:SystemDrive) { return $env:SystemDrive }
    return 'C:'
}

function Get-DriveInfo {
    param([string]$Drive = 'C:')
    try {
        $d = New-Object System.IO.DriveInfo($Drive)
        return [pscustomobject]@{ Total = [int64]$d.TotalSize; Free = [int64]$d.AvailableFreeSpace }
    } catch {
        return [pscustomobject]@{ Total = [int64]0; Free = [int64]0 }
    }
}

function Test-IsAdmin {
    try {
        $identity  = [System.Security.Principal.WindowsIdentity]::GetCurrent()
        $principal = New-Object System.Security.Principal.WindowsPrincipal($identity)
        return $principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch {
        return $false
    }
}

# Turns "%LOCALAPPDATA%\Temp" and "C:\Users\*\AppData\Local\*" into real paths.
function Expand-TargetPaths {
    param([string[]]$Paths)
    foreach ($raw in $Paths) {
        $expanded = [System.Environment]::ExpandEnvironmentVariables($raw)
        foreach ($hit in @(Resolve-Path -Path $expanded -ErrorAction SilentlyContinue)) {
            $hit.ProviderPath
        }
    }
}

# Walks a folder without following junctions, and never throws on locked files.
function Get-TreeInfo {
    param(
        [string]$Root,
        [int64]$MinFileBytes = 0,
        [scriptblock]$Progress
    )

    $bytes = [int64]0
    $count = 0
    $big   = New-Object System.Collections.Generic.List[object]
    $stack = New-Object System.Collections.Generic.Stack[string]
    $stack.Push($Root)

    while ($stack.Count -gt 0) {
        $dir = $stack.Pop()
        $di  = $null
        try { $di = New-Object System.IO.DirectoryInfo($dir) } catch { continue }

        try {
            foreach ($f in $di.EnumerateFiles()) {
                $count++
                try {
                    $len = $f.Length
                    $bytes += $len
                    if ($MinFileBytes -gt 0 -and $len -ge $MinFileBytes) {
                        $big.Add([pscustomobject]@{
                            Path     = $f.FullName
                            Bytes    = $len
                            Modified = $f.LastWriteTime
                        })
                    }
                } catch { }
            }
        } catch { }

        try {
            foreach ($d in $di.EnumerateDirectories()) {
                try {
                    if (($d.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
                } catch { continue }
                $stack.Push($d.FullName)
            }
        } catch { }

        if ($Progress -and $count -gt 0 -and ($count % 4000) -lt 3) { & $Progress $count }
    }

    return [pscustomobject]@{ Bytes = $bytes; Files = $count; Big = $big }
}

function Get-PathBytes {
    param([string]$Path)
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if (-not $item) { return [int64]0 }
    if ($item.PSIsContainer) { return [int64](Get-TreeInfo -Root $Path).Bytes }
    return [int64]$item.Length
}

function Get-TargetBytes {
    param($Target)
    $total = [int64]0
    $seen  = @{}
    foreach ($p in @(Expand-TargetPaths -Paths $Target.Paths)) {
        if ($seen.ContainsKey($p)) { continue }
        $seen[$p] = $true
        $total += Get-PathBytes -Path $p
    }
    return $total
}

# Deletes one category. Locked or protected files are skipped, never forced.
function Remove-Target {
    param($Target)

    $before = Get-TargetBytes -Target $Target

    if ($Target.Special -eq 'RecycleBin') {
        try {
            Clear-RecycleBin -DriveLetter (Get-DriveLetter).TrimEnd(':') -Force -ErrorAction Stop
        } catch {
            try { Clear-RecycleBin -Force -ErrorAction Stop } catch { }
        }
    } else {
        foreach ($p in @(Expand-TargetPaths -Paths $Target.Paths)) {
            $item = Get-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue
            if (-not $item) { continue }

            if ($item.PSIsContainer) {
                if ($Target.KeepFolder) {
                    foreach ($child in @(Get-ChildItem -LiteralPath $p -Force -ErrorAction SilentlyContinue)) {
                        Remove-Item -LiteralPath $child.FullName -Recurse -Force -ErrorAction SilentlyContinue
                    }
                } else {
                    Remove-Item -LiteralPath $p -Recurse -Force -ErrorAction SilentlyContinue
                }
            } else {
                Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue
            }
        }
    }

    $after = Get-TargetBytes -Target $Target
    $freed = $before - $after
    if ($freed -lt 0) { $freed = [int64]0 }

    return [pscustomobject]@{ Freed = [int64]$freed; Before = $before; After = $after }
}


# --------------------------------------------------------------- categories ---

function Get-CleanupTargets {
    $L = '%LOCALAPPDATA%'
    $A = '%APPDATA%'
    $U = '%USERPROFILE%'
    $P = '%ProgramData%'
    $W = 'C:\Windows'

    # Risk 'Safe'   = nothing is lost, everything rebuilds itself.
    # Risk 'Careful'= still temporary, but something small is given up.
    @(
        [pscustomobject]@{
            Id = 'user-temp'
            Name = 'Temporary files (your account)'
            What = 'Scratch files installers and apps leave behind. Nothing here is needed.'
            Risk = 'Safe'; NeedsAdmin = $false; KeepFolder = $true
            Paths = @("$L\Temp")
        },
        [pscustomobject]@{
            Id = 'system-temp'
            Name = 'Temporary files (Windows)'
            What = 'Leftover files from Windows updates and installers.'
            Risk = 'Safe'; NeedsAdmin = $true; KeepFolder = $true
            Paths = @("$W\Temp")
        },
        [pscustomobject]@{
            Id = 'recycle-bin'
            Name = 'Recycle Bin'
            What = 'Files you already deleted. Emptying this only makes it final.'
            Risk = 'Safe'; NeedsAdmin = $false; KeepFolder = $false; Special = 'RecycleBin'
            Paths = @('C:\$Recycle.Bin')
        },
        [pscustomobject]@{
            Id = 'windows-update'
            Name = 'Windows Update downloads'
            What = 'Update files that are already installed. Windows re-downloads if ever needed.'
            Risk = 'Safe'; NeedsAdmin = $true; KeepFolder = $true
            Paths = @("$W\SoftwareDistribution\Download")
        },
        [pscustomobject]@{
            Id = 'delivery-optimisation'
            Name = 'Delivery Optimization cache'
            What = 'Copies of updates Windows shared with other PCs on your network.'
            Risk = 'Safe'; NeedsAdmin = $true; KeepFolder = $true
            Paths = @(
                "$W\SoftwareDistribution\DeliveryOptimization",
                "$W\ServiceProfiles\NetworkService\AppData\Local\Microsoft\Windows\DeliveryOptimization"
            )
        },
        [pscustomobject]@{
            Id = 'windows-old'
            Name = 'Previous Windows installation'
            What = 'The old Windows kept so you can roll back. Usually the biggest win of all.'
            Risk = 'Careful'; NeedsAdmin = $true; KeepFolder = $false
            Paths = @('C:\Windows.old', 'C:\$WINDOWS.~BT', 'C:\$WINDOWS.~WS', 'C:\$GetCurrent')
        },
        [pscustomobject]@{
            Id = 'error-reports'
            Name = 'Error reports and crash dumps'
            What = 'Memory dumps and reports from apps that crashed.'
            Risk = 'Safe'; NeedsAdmin = $false; KeepFolder = $true
            Paths = @(
                "$L\CrashDumps",
                "$L\Microsoft\Windows\WER",
                "$P\Microsoft\Windows\WER",
                "$W\Minidump",
                "$W\MEMORY.DMP"
            )
        },
        [pscustomobject]@{
            Id = 'thumbnails'
            Name = 'Thumbnail and icon cache'
            What = 'Picture previews Explorer caches. They rebuild the next time you browse.'
            Risk = 'Safe'; NeedsAdmin = $false; KeepFolder = $false
            Paths = @(
                "$L\Microsoft\Windows\Explorer\thumbcache_*.db",
                "$L\Microsoft\Windows\Explorer\iconcache_*.db"
            )
        },
        [pscustomobject]@{
            Id = 'browser-cache'
            Name = 'Browser caches'
            What = 'Cached pages and images from Chrome, Edge, Firefox, Brave, Vivaldi, Opera. Logins and bookmarks are not touched.'
            Risk = 'Safe'; NeedsAdmin = $false; KeepFolder = $true
            Paths = @(
                "$L\Google\Chrome\User Data\*\Cache",
                "$L\Google\Chrome\User Data\*\Code Cache",
                "$L\Google\Chrome\User Data\*\GPUCache",
                "$L\Microsoft\Edge\User Data\*\Cache",
                "$L\Microsoft\Edge\User Data\*\Code Cache",
                "$L\Microsoft\Edge\User Data\*\GPUCache",
                "$L\BraveSoftware\Brave-Browser\User Data\*\Cache",
                "$L\BraveSoftware\Brave-Browser\User Data\*\Code Cache",
                "$L\Vivaldi\User Data\*\Cache",
                "$L\Opera Software\Opera Stable\Cache",
                "$L\Mozilla\Firefox\Profiles\*\cache2"
            )
        },
        [pscustomobject]@{
            Id = 'gpu-cache'
            Name = 'Graphics shader caches'
            What = 'Shader code compiled for your graphics card. Games and the driver rebuild it as you play.'
            Risk = 'Safe'; NeedsAdmin = $false; KeepFolder = $true
            Paths = @(
                "$L\D3DSCache",
                "$L\Microsoft\DirectX\ShaderCache",
                "$L\Microsoft\DirectX\D3DSCache",
                "$L\NVIDIA\DXCache",
                "$L\NVIDIA\GLCache",
                "$L\NVIDIA\ComputeCache",
                "$L\AMD\DxCache",
                "$L\AMD\GLCache",
                "$L\Intel\ShaderCache"
            )
        },
        [pscustomobject]@{
            Id = 'app-cache'
            Name = 'Chat and music app caches'
            What = 'Cached pictures, videos and code from Teams, Slack, Discord and Spotify. Nothing you saved is lost.'
            Risk = 'Safe'; NeedsAdmin = $false; KeepFolder = $true
            Paths = @(
                "$A\Microsoft\Teams\Cache",
                "$A\Microsoft\Teams\Code Cache",
                "$A\Microsoft\Teams\GPUCache",
                "$A\Slack\Cache",
                "$A\Slack\Code Cache",
                "$A\discord\Cache",
                "$A\discord\Code Cache",
                "$A\discord\GPUCache",
                "$L\Spotify\Storage"
            )
        },
        [pscustomobject]@{
            Id = 'store-cache'
            Name = 'Microsoft Store app caches'
            What = 'Temporary data kept by Store apps (Photos, Xbox, Teams, WhatsApp and others).'
            Risk = 'Safe'; NeedsAdmin = $false; KeepFolder = $true
            Paths = @(
                "$L\Packages\*\LocalCache",
                "$L\Packages\*\TempState"
            )
        },
        [pscustomobject]@{
            Id = 'dev-cache'
            Name = 'Developer tool caches'
            What = 'Downloaded packages for npm, pip, NuGet, Gradle and Maven. Re-downloaded on your next build.'
            Risk = 'Safe'; NeedsAdmin = $false; KeepFolder = $true
            Paths = @(
                "$L\npm-cache",
                "$L\pip\Cache",
                "$L\Yarn\Cache",
                "$U\.nuget\packages",
                "$U\.gradle\caches",
                "$U\.m2\repository"
            )
        },
        [pscustomobject]@{
            Id = 'inet-cache'
            Name = 'Windows internet cache'
            What = 'Web pages Windows itself keeps for apps and the Start menu.'
            Risk = 'Safe'; NeedsAdmin = $false; KeepFolder = $true
            Paths = @("$L\Microsoft\Windows\INetCache")
        },
        [pscustomobject]@{
            Id = 'windows-logs'
            Name = 'Windows setup and servicing logs'
            What = 'Log files written while Windows installed and updated itself.'
            Risk = 'Safe'; NeedsAdmin = $true; KeepFolder = $true
            Paths = @(
                "$W\Logs\CBS",
                "$W\Logs\DISM",
                "$W\Logs\MoSetup",
                "$W\Logs\WindowsUpdate",
                "$W\Panther"
            )
        },
        [pscustomobject]@{
            Id = 'prefetch'
            Name = 'Prefetch data'
            What = 'Hints Windows uses to open programs faster. The next few launches may be slightly slower.'
            Risk = 'Safe'; NeedsAdmin = $true; KeepFolder = $true
            Paths = @("$W\Prefetch")
        },
        [pscustomobject]@{
            Id = 'font-cache'
            Name = 'Font cache'
            What = 'Compiled copies of installed fonts. Windows rebuilds them automatically.'
            Risk = 'Safe'; NeedsAdmin = $true; KeepFolder = $true
            Paths = @("$W\ServiceProfiles\LocalService\AppData\Local\FontCache")
        }
    )
}


# --------------------------------------------------------------- diagnosis ---

# One pass over the drive, adding every file's size to each folder up to Depth
# levels deep, so "what is using the space" needs only a single walk.
function Get-SpaceSnapshot {
    param(
        [string]$Root = 'C:\',
        [int]$Depth = 5,
        [scriptblock]$Progress
    )

    $sep     = [string][System.IO.Path]::DirectorySeparatorChar
    $rootLen = $Root.Length
    $trimmed = $Root.TrimEnd([char]$sep)
    $buckets = @{}
    $files   = 0
    $big     = New-Object System.Collections.Generic.List[object]
    $stack   = New-Object System.Collections.Generic.Stack[string]
    $stack.Push($Root)

    while ($stack.Count -gt 0) {
        $dir = $stack.Pop()
        $di  = $null
        try { $di = New-Object System.IO.DirectoryInfo($dir) } catch { continue }

        # The folders this one belongs to, worked out once per folder, not per file.
        $ancestors = New-Object System.Collections.Generic.List[string]
        if ($dir.Length -gt $rootLen) {
            $rel = $dir.Substring($rootLen).Trim([char]$sep)
            if ($rel) {
                $parts = $rel.Split([char]$sep)
                $acc   = $trimmed
                $limit = [Math]::Min($Depth, $parts.Length)
                for ($i = 0; $i -lt $limit; $i++) {
                    $acc = $acc + $sep + $parts[$i]
                    [void]$ancestors.Add($acc)
                }
            }
        }

        $sum = [int64]0
        try {
            foreach ($f in $di.EnumerateFiles()) {
                $files++
                try {
                    $len = [int64]$f.Length
                    $sum += $len
                    if ($len -ge 200MB) {
                        $big.Add([pscustomobject]@{
                            Path     = $f.FullName
                            Bytes    = $len
                            Modified = $f.LastWriteTime
                        })
                    }
                } catch { }
            }
        } catch { }

        foreach ($a in $ancestors) {
            if ($buckets.ContainsKey($a)) { $buckets[$a] = [int64]$buckets[$a] + $sum }
            else { $buckets[$a] = $sum }
        }

        try {
            foreach ($d in $di.EnumerateDirectories()) {
                try {
                    if (($d.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
                } catch { continue }
                $stack.Push($d.FullName)
            }
        } catch { }

        if ($Progress -and $files -gt 0 -and ($files % 5000) -lt 4) { & $Progress $files }
    }

    return [pscustomobject]@{ Root = $trimmed; Buckets = $buckets; Files = $files; Big = $big }
}

function Get-BiggestChildren {
    param($Buckets, [string]$Prefix, [int]$Count = 10)
    $sepChar = [System.IO.Path]::DirectorySeparatorChar
    $norm    = $Prefix.TrimEnd($sepChar)
    $items   = foreach ($key in $Buckets.Keys) {
        $parent = [System.IO.Path]::GetDirectoryName($key)
        if (-not $parent) { continue }
        if ($parent.TrimEnd($sepChar) -eq $norm) {
            [pscustomobject]@{ Path = $key; Bytes = [int64]$Buckets[$key] }
        }
    }
    return @($items | Sort-Object Bytes -Descending | Select-Object -First $Count)
}

# Windows' own uninstall list, which carries a size estimate for most programs.
function Get-InstalledPrograms {
    $roots = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
    )
    $apps = New-Object System.Collections.Generic.List[object]
    foreach ($r in $roots) {
        foreach ($item in @(Get-ItemProperty -Path $r -ErrorAction SilentlyContinue)) {
            if (-not $item.DisplayName) { continue }
            $kb = 0
            if ($item.EstimatedSize) { $kb = [int64]$item.EstimatedSize }
            if ($kb -le 0) { continue }
            $apps.Add([pscustomobject]@{ Name = [string]$item.DisplayName; Bytes = [int64]$kb * 1024 })
        }
    }
    return @($apps | Sort-Object Bytes -Descending)
}

function Get-WindowsFacts {
    $facts = [pscustomobject]@{
        Edition       = ''
        Build         = ''
        PendingReboot = $false
        RestoreBytes  = [int64]0
        RestoreKnown  = $false
        Dism          = 'skipped (needs administrator)'
    }

    try {
        $cv = Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction Stop
        $facts.Edition = [string]$cv.ProductName
        $facts.Build   = ('{0}, build {1}' -f $cv.DisplayVersion, $cv.CurrentBuild)
    } catch { }

    try {
        $facts.PendingReboot = (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') -or
                               (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired')
    } catch { }

    try {
        $sum = (Get-CimInstance -ClassName Win32_ShadowStorage -ErrorAction SilentlyContinue |
                Measure-Object -Property UsedSpace -Sum).Sum
        $facts.RestoreKnown = $true
        if ($null -ne $sum) { $facts.RestoreBytes = [int64]$sum }
    } catch { }

    if (Test-IsAdmin) {
        try {
            $raw   = (& dism.exe /Online /Cleanup-Image /CheckHealth 2>&1 | Out-String)
            $text  = @($raw -split "`r?`n" | Where-Object { $_.Trim() })
            if ($text.Count -gt 0) { $facts.Dism = [string]$text[-1] }
        } catch {
            $facts.Dism = 'could not run'
        }
    }

    return $facts
}

# Builds the plain-text report: what is big, what Windows keeps, what to do.
function Get-DiagnosticReport {
    param($Snapshot)

    if (-not $Snapshot) {
        return 'CleanMyPC - the drive could not be read, so there is no space report.'
    }

    $drive = Get-DriveLetter
    $info  = Get-DriveInfo -Drive $drive
    $root  = $Snapshot.Root
    $b     = $Snapshot.Buckets
        if (-not $root) { $root = $drive + '\' }
    if (-not $b)    { $b = @{} }
    # Built by hand on purpose: Join-Path resolves drive letters and returns null
    # when it cannot, and these strings must match the bucket keys exactly.
    $rootKey = $root.TrimEnd('\')
    $sb    = New-Object System.Text.StringBuilder

    $freePct = 0
    if ($info.Total -gt 0) { $freePct = [Math]::Round(($info.Free / $info.Total) * 100, 1) }

    [void]$sb.AppendLine('CleanMyPC - why is my drive full?')
    [void]$sb.AppendLine(('Generated {0} on {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm'), $env:COMPUTERNAME))

    # ---- drives
    [void]$sb.AppendLine()
    [void]$sb.AppendLine('DRIVES')
    [void]$sb.AppendLine(('  {0}  {1} total, {2} free ({3}% free)' -f $drive, (Format-Size $info.Total), (Format-Size $info.Free), $freePct))
    foreach ($d in @([System.IO.DriveInfo]::GetDrives())) {
        if (-not $d.IsReady) { continue }
        if ($d.DriveType -eq [System.IO.DriveType]::NoRootDirectory) { continue }
        $label = $d.Name.TrimEnd([System.IO.Path]::DirectorySeparatorChar)
        if (-not $label) { $label = $d.Name }
        if ($label -eq $drive) { continue }
        try {
            [void]$sb.AppendLine(('  {0}  {1} total, {2} free' -f $label, (Format-Size ([double]$d.TotalSize)), (Format-Size ([double]$d.TotalFreeSpace))))
        } catch { }
    }

    # ---- biggest folders
    $top = @(Get-BiggestChildren -Buckets $b -Prefix $root -Count 12)
    if ($top.Count -gt 0) {
        [void]$sb.AppendLine()
        [void]$sb.AppendLine("BIGGEST FOLDERS IN $root")
        foreach ($t in $top) {
            [void]$sb.AppendLine(('  {0,10}  {1}' -f (Format-Size $t.Bytes), $t.Path))
        }
    }

    # ---- inside AppData\Local
    $localTop = @()
    if ($env:USERPROFILE) {
        $local = Join-Path (Join-Path $env:USERPROFILE 'AppData') 'Local'
        $localTop = @(Get-BiggestChildren -Buckets $b -Prefix $local -Count 10 | Where-Object { $_.Bytes -gt 500MB })
        if ($localTop.Count -gt 0) {
            [void]$sb.AppendLine()
            [void]$sb.AppendLine("WHAT IS INSIDE $local")
            [void]$sb.AppendLine('  (this is where apps keep their own caches and data)')
            foreach ($t in $localTop) {
                [void]$sb.AppendLine(('  {0,10}  {1}' -f (Format-Size $t.Bytes), $t.Path))
            }
        }
    }

    # ---- inside the user profile: downloads, documents, desktop, roaming
    if ($env:USERPROFILE) {
        $userTop = @(Get-BiggestChildren -Buckets $b -Prefix $env:USERPROFILE -Count 12 | Where-Object { $_.Bytes -gt 500MB })
        if ($userTop.Count -gt 0) {
            [void]$sb.AppendLine()
            [void]$sb.AppendLine("WHAT IS INSIDE $($env:USERPROFILE)")
            [void]$sb.AppendLine('  (downloads, documents, desktop, roaming data, and everything else in your profile)')
            foreach ($t in $userTop) {
                [void]$sb.AppendLine(('  {0,10}  {1}' -f (Format-Size $t.Bytes), $t.Path))
            }
        }
    }

    # ---- installed program folders
    $programTop = @()
    foreach ($pf in @(($rootKey + '\Program Files'), ($rootKey + '\Program Files (x86)'))) {
        $kids = @(Get-BiggestChildren -Buckets $b -Prefix $pf -Count 8 | Where-Object { $_.Bytes -gt 1GB })
        if ($kids.Count -gt 0) {
            [void]$sb.AppendLine()
            [void]$sb.AppendLine("BIGGEST PROGRAMS IN $pf")
            foreach ($t in $kids) {
                [void]$sb.AppendLine(('  {0,10}  {1}' -f (Format-Size $t.Bytes), $t.Path))
            }
            $programTop += $kids
        }
    }

    # ---- what Windows keeps for itself
    $woBytes = [int64]0
    $woPath  = $rootKey + '\Windows.old'
    if ($b.ContainsKey($woPath)) { $woBytes = [int64]$b[$woPath] }

    $winsxsBytes = [int64]0
    $winsxsPath  = $rootKey + '\Windows\WinSxS'
    if ($b.ContainsKey($winsxsPath)) { $winsxsBytes = [int64]$b[$winsxsPath] }

    $recycleBytes = [int64]0
    $recyclePath  = $rootKey + '\$Recycle.Bin'
    if ($b.ContainsKey($recyclePath)) { $recycleBytes = [int64]$b[$recyclePath] }

    $systemFile = {
        param($name)
        $item = Get-Item -LiteralPath ($rootKey + '\' + $name) -Force -ErrorAction SilentlyContinue
        if ($item) { return [int64]$item.Length }
        return [int64]0
    }
    $hiberBytes    = & $systemFile 'hiberfil.sys'
    $pagefileBytes = & $systemFile 'pagefile.sys'

    [void]$sb.AppendLine()
    [void]$sb.AppendLine('SPACE WINDOWS KEEPS FOR ITSELF')
    [void]$sb.AppendLine(('  {0,10}  {1}' -f (Format-Size $woBytes),      'Windows.old (your previous Windows installation)'))
    [void]$sb.AppendLine(('  {0,10}  {1}' -f (Format-Size $hiberBytes),   'hiberfil.sys (hibernation and Fast Startup)'))
    [void]$sb.AppendLine(('  {0,10}  {1}' -f (Format-Size $pagefileBytes),'pagefile.sys (virtual memory, leave alone)'))
            [void]$sb.AppendLine(('  {0,10}  {1}' -f (Format-Size $winsxsBytes),  'WinSxS (component store, size overestimated)'))
    [void]$sb.AppendLine(('  {0,10}  {1}' -f (Format-Size $recycleBytes), 'Recycle Bin'))

    $facts = Get-WindowsFacts
    if ($facts.RestoreKnown) {
        [void]$sb.AppendLine(('  {0,10}  {1}' -f (Format-Size $facts.RestoreBytes), 'System Restore (shadow copies)'))
    } else {
        [void]$sb.AppendLine('           ?  System Restore (needs administrator)')
    }

    # ---- installed programs from the registry
    $apps = @(Get-InstalledPrograms | Select-Object -First 12)
    if ($apps.Count -gt 0) {
        [void]$sb.AppendLine()
        [void]$sb.AppendLine('BIGGEST INSTALLED PROGRAMS (Windows own size estimates)')
        [void]$sb.AppendLine('  (the total each program installed, not how much of it is on C:)')
        foreach ($a in $apps) {
            [void]$sb.AppendLine(('  {0,10}  {1}' -f (Format-Size $a.Bytes), $a.Name))
        }
    }

    # ---- health
    [void]$sb.AppendLine()
    [void]$sb.AppendLine('WINDOWS HEALTH')
    if ($facts.Edition) { [void]$sb.AppendLine(('  Version          : {0} {1}' -f $facts.Edition, $facts.Build)) }
    [void]$sb.AppendLine(('  Pending reboot   : {0}' -f $(if ($facts.PendingReboot) { 'YES - an update is waiting for a restart' } else { 'no' })))
    [void]$sb.AppendLine(('  Administrator    : {0}' -f $(if (Test-IsAdmin) { 'yes' } else { 'no - some checks and caches need it' })))
    [void]$sb.AppendLine(('  Component store  : {0}' -f $facts.Dism))

    # ---- advice
    $advice = New-Object System.Collections.Generic.List[string]
    if ($info.Total -gt 0 -and $freePct -lt 10) {
        [void]$advice.Add(('Only {0}% of the drive is free. Windows gets slow and cannot update below about 10%.' -f $freePct))
    }
    if ($info.Total -gt 0 -and $info.Total -le 140GB) {
        [void]$advice.Add(('A {0} drive is very small for Windows 11 plus modern apps. Cleaning will keep filling up again; the lasting fix is a bigger SSD, or moving big folders to another drive. A reinstall would gain you very little.' -f (Format-Size $info.Total)))
    }
    if ($woBytes -gt 3GB) {
        [void]$advice.Add(('Windows.old holds {0}. Remove it from Windows Settings > System > Storage > Temporary files, or from the Clean up tab here.' -f (Format-Size $woBytes)))
    }
    if ($hiberBytes -gt 2GB) {
        [void]$advice.Add(('hiberfil.sys is {0}. In an administrator Command Prompt, "powercfg /h off" removes it (it also turns off Fast Startup).' -f (Format-Size $hiberBytes)))
    }
    if ($winsxsBytes -gt 12GB) {
        [void]$advice.Add(('The component store reports {0} (Windows counts some files twice, so the real figure is lower). In an administrator prompt run: DISM /Online /Cleanup-Image /StartComponentCleanup. Never delete WinSxS by hand.' -f (Format-Size $winsxsBytes)))
    }
    if ($recycleBytes -gt 2GB) {
        [void]$advice.Add(('The Recycle Bin holds {0}. Empty it from the Clean up tab.' -f (Format-Size $recycleBytes)))
    }
    if ($facts.RestoreKnown -and $facts.RestoreBytes -gt 8GB) {
        [void]$advice.Add(('System Restore is using {0}. In an administrator prompt: vssadmin resize shadowstorage /for=C: /on=C: /maxsize=5%' -f (Format-Size $facts.RestoreBytes)))
    }
    if ($facts.PendingReboot) {
        [void]$advice.Add('Windows has an update waiting for a restart. Old update files stay on the drive until you restart.')
    }
    if ($localTop.Count -gt 0 -and $localTop[0].Bytes -gt 5GB) {
        [void]$advice.Add(('{0} is {1}. Run the Clean up tab first; if it stays big, that program stores real data there (caches, models, videos) and its own settings decide how much.' -f $localTop[0].Path, (Format-Size $localTop[0].Bytes)))
    }
    if ($programTop.Count -gt 0) {
        [void]$advice.Add(('{0} is {1} installed. If you do not use it, uninstall it from Settings > Apps.' -f $programTop[0].Path, (Format-Size $programTop[0].Bytes)))
    }
    [void]$advice.Add('Use the Clean up tab for the safe caches, then run this check again to see what is left.')

    [void]$sb.AppendLine()
    [void]$sb.AppendLine('WHAT TO DO NEXT')
    $n = 1
    foreach ($a in $advice) {
        [void]$sb.AppendLine(('  {0}. {1}' -f $n, $a))
        $n++
    }

    [void]$sb.AppendLine()
    [void]$sb.AppendLine(('Read {0:N0} files. This report lists file names and folders; check it before sharing it anywhere public.' -f $Snapshot.Files))

    return $sb.ToString()
}


# Says, for one big file, whether it is a rebuildable leftover or part of an
# installed program. Only the leftovers are ever offered for deletion.
function Get-FileVerdict {
    param([string]$Path)

    $p    = ''
    $name = ''
    if ($Path) {
        $p    = $Path.ToLowerInvariant()
        $name = [System.IO.Path]::GetFileName($p)
    }

    if ($p -match '\\windowsapps\\')            { return @{ Text = 'No - installed app';            Safe = $false } }
    if ($p -match '\\appdata\\local\\packages\\[^\\]+\\localcache\\') { return @{ Text = 'Safe - app cache'; Safe = $true } }
    if ($p -match '\\appdata\\local\\packages\\[^\\]+\\tempstate\\')  { return @{ Text = 'Safe - app cache'; Safe = $true } }
    if ($p -match '\\user data\\[^\\]+\\(cache|code cache|gpucache|shadercache|grshadercache|graphitedawncache|cache2)\\') { return @{ Text = 'Safe - browser cache'; Safe = $true } }
    if ($p -match '\\appdata\\local\\[^\\]+\\cache\\')  { return @{ Text = 'Safe - app cache';       Safe = $true } }
    if ($p -match '\\appdata\\local\\temp\\')          { return @{ Text = 'Safe - temp files';      Safe = $true } }
    if ($p -match '\\appdata\\local\\crashdumps\\')    { return @{ Text = 'Safe - crash dump';      Safe = $true } }
    if ($p -match '\\appdata\\local\\microsoft\\windows\\wer\\') { return @{ Text = 'Safe - error reports'; Safe = $true } }
    if ($p -match '\\windows\\temp\\')                 { return @{ Text = 'Safe - temp files';      Safe = $true } }
    if ($p -match '\\googleupdate\\crx_cache\\')        { return @{ Text = 'Safe - update cache';    Safe = $true } }
    if ($p -match 'ota-artifacts\\')                   { return @{ Text = 'Safe - driver downloads'; Safe = $true } }
    if ($p -match '\\vrchat\\vrchat\\cache-windowsplayer\\') { return @{ Text = 'Safe - app cache';    Safe = $true } }
    if ($p -match '\\softwaredistribution\\download\\') { return @{ Text = 'Safe - update downloads'; Safe = $true } }
    if ($name -match '\.(etl|dmp|tmp|log|old)$')       { return @{ Text = 'Safe - log file';        Safe = $true } }
    if ($p -match '\\programdata\\microsoft\\search\\') { return @{ Text = 'No - search index';     Safe = $false } }
    if ($p -match '\\programdata\\package cache\\')    { return @{ Text = 'No - needed for repairs'; Safe = $false } }
    if ($p -match '^[a-z]:\\program files')            { return @{ Text = 'No - installed program'; Safe = $false } }
    if ($p -match '^[a-z]:\\windows\\')                { return @{ Text = 'No - Windows system file'; Safe = $false } }
    if ($p -match '\\downloads\\' -and $name -match '\.(exe|msi|iso|zip|7z|rar)$') { return @{ Text = 'Probably fine - installer'; Safe = $false } }

    return @{ Text = 'Probably keep - unknown'; Safe = $false }
}


# ------------------------------------------------------- moving a cache -----
#
# A cache folder can live on another drive while every program keeps using the
# same C: path: a Windows junction (a folder link) sends the old path to the new
# place. The rules and the copy-then-verify-then-link-then-delete order are the
# ones from the user's Disk Detective app, so a failed move never loses data.

function Get-LinkState {
    param([string]$Path)
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if (-not $item) { return $null }
    $isLink = $false
    $target = ''
    try {
        if ($item.LinkType) { $isLink = $true }
        if ($item.Target)   { $target = [string]($item.Target | Select-Object -First 1) }
    } catch { }
    return [pscustomobject]@{ IsLink = $isLink; Target = $target }
}

# Cache folders that keep growing but can live anywhere.
function Get-MovableCaches {
    $L = '%LOCALAPPDATA%'
    $A = '%APPDATA%'
    $U = '%USERPROFILE%'

    $groups = @(
        @{ Name = 'Chrome cache';        Paths = @("$L\Google\Chrome\User Data\*\Cache", "$L\Google\Chrome\User Data\*\Code Cache", "$L\Google\Chrome\User Data\*\GPUCache") },
        @{ Name = 'Edge cache';          Paths = @("$L\Microsoft\Edge\User Data\*\Cache", "$L\Microsoft\Edge\User Data\*\Code Cache", "$L\Microsoft\Edge\User Data\*\GPUCache") },
        @{ Name = 'Brave cache';         Paths = @("$L\BraveSoftware\Brave-Browser\User Data\*\Cache", "$L\BraveSoftware\Brave-Browser\User Data\*\Code Cache") },
        @{ Name = 'Vivaldi cache';       Paths = @("$L\Vivaldi\User Data\*\Cache", "$L\Vivaldi\User Data\*\Code Cache", "$L\Vivaldi\User Data\*\GPUCache") },
        @{ Name = 'Firefox cache';       Paths = @("$L\Mozilla\Firefox\Profiles\*\cache2") },
        @{ Name = 'Shader cache';        Paths = @("$L\D3DSCache", "$L\Microsoft\DirectX\ShaderCache", "$L\NVIDIA\DXCache", "$L\NVIDIA\GLCache", "$L\AMD\DxCache", "$L\AMD\GLCache") },
        @{ Name = 'Unity package cache'; Paths = @("$L\Unity\cache") },
        @{ Name = 'npm cache';           Paths = @("$L\npm-cache") },
        @{ Name = 'pip cache';           Paths = @("$L\pip\Cache") },
        @{ Name = 'NuGet packages';      Paths = @("$U\.nuget\packages") },
        @{ Name = 'Gradle cache';        Paths = @("$U\.gradle\caches") },
        @{ Name = 'Maven repository';    Paths = @("$U\.m2\repository") },
        @{ Name = 'Chat app cache';      Paths = @("$A\Microsoft\Teams\Cache", "$A\Microsoft\Teams\Code Cache", "$A\Slack\Cache", "$A\discord\Cache", "$A\discord\Code Cache") },
        @{ Name = 'Spotify cache';       Paths = @("$L\Spotify\Storage") },
        @{ Name = 'VRChat cache';        Paths = @("$U\AppData\LocalLow\VRChat\VRChat\Cache-WindowsPlayer", "$U\AppData\LocalLow\VRChat\VRChat\HTTPCache-WindowsPlayer") }
    )

    $rows = New-Object System.Collections.Generic.List[object]
    foreach ($g in $groups) {
        foreach ($p in @(Expand-TargetPaths -Paths $g.Paths)) {
            $state = Get-LinkState -Path $p
            if (-not $state) { continue }
            $bytes = [int64]0
            if (-not $state.IsLink) { $bytes = Get-PathBytes -Path $p }
            $rows.Add([pscustomobject]@{
                Label  = $g.Name
                Path   = $p
                Bytes  = $bytes
                IsLink = $state.IsLink
                Target = $state.Target
            })
        }
    }
    return @($rows | Sort-Object Bytes -Descending)
}

# Where the folder will live on the other drive, e.g.
# D:\CleanMyPC\C-Users-Error-AppData-Local-npm-cache
function Get-MirrorPath {
    param([string]$Drive, [string]$Source)
    $leaf = $Source -replace '^([A-Za-z]):', '$1'
    $leaf = $leaf -replace '[\\/:*?"<>|]', '-'
    $leaf = $leaf -replace '-{2,}', '-'
    $leaf = $leaf.Trim('-')
    $sep  = [System.IO.Path]::DirectorySeparatorChar
    return ($Drive.TrimEnd($sep, '\', '/') + $sep + 'CleanMyPC' + $sep + $leaf)
}

# Returns $null when the move is allowed, or the reason it is refused.
function Test-MoveAllowed {
    param([string]$Source, [string]$Target)

    if (-not $Source) { return 'No folder was chosen.' }
    if (-not (Test-Path -LiteralPath $Source -PathType Container)) { return 'That folder does not exist.' }

    $sep  = [System.IO.Path]::DirectorySeparatorChar
    $full = [System.IO.Path]::GetFullPath($Source).TrimEnd($sep)
    $root = [System.IO.Path]::GetPathRoot($full)
    if ($root -and ($full.TrimEnd($sep) -eq $root.TrimEnd($sep))) { return 'You cannot move a whole drive.' }

    $info = New-Object System.IO.DirectoryInfo($full)
    if (($info.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        return 'That folder is already a link to another drive.'
    }

    if ($full -match '(?i)^[a-z]:\\Windows(\\|$)')                       { return 'Folders inside Windows cannot be moved.' }
    if ($full -match '(?i)^[a-z]:\\Program Files( \(x86\))?(\\|$)')      { return 'Folders inside Program Files cannot be moved safely.' }
    if ($full -match '(?i)\\AppData$' -or $full -match '(?i)\\AppData\\(Local|Roaming)$') { return 'That is the AppData root, not one app cache.' }
    if ($full -match '(?i)^[a-z]:\\Users\\[^\\]+$')                     { return 'That is a whole user profile.' }
    $srcDrive = ([System.IO.Path]::GetPathRoot($full)).TrimEnd(':')
    $dstDrive = ([System.IO.Path]::GetPathRoot($Target)).TrimEnd(':')
    if ($srcDrive -eq $dstDrive) { return 'The new place must be on a different drive.' }
    if (Test-Path -LiteralPath $Target) { return 'Something already exists at the new place.' }

    foreach ($d in @(Get-ChildItem -LiteralPath $full -Recurse -Force -Directory -ErrorAction SilentlyContinue)) {
        try {
            if (($d.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                return 'That folder contains a link; only plain cache folders can be moved.'
            }
        } catch { }
    }

    $need = Get-PathBytes -Path $full
    try {
        $dst = New-Object System.IO.DriveInfo($dstDrive + ':')
        if (-not $dst.IsReady) { return 'The other drive is not connected right now.' }
        if ($dst.AvailableFreeSpace -lt ($need + 500MB)) {
            return ('The other drive needs {0} free but has {1}.' -f (Format-Size ($need + 500MB)), (Format-Size $dst.AvailableFreeSpace))
        }
    } catch {
        return 'The other drive could not be read (is it connected?).'
    }

    return $null
}

function New-Junction {
    param([string]$Link, [string]$Target)
    $cmd = $env:ComSpec
    if (-not $cmd) { $cmd = 'cmd.exe' }
    try {
        & $cmd /c mklink /J "$Link" "$Target" 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) { return $false }
        return [bool](Test-Path -LiteralPath $Link)
    } catch {
        return $false
    }
}

function Copy-TreeWithRobocopy {
    param([string]$Source, [string]$Destination, [scriptblock]$Status)
    if (-not (Test-Path -LiteralPath $Destination)) { [void][System.IO.Directory]::CreateDirectory($Destination) }
    if ($Status) { & $Status 'Copying with Windows robocopy (long paths, keeps dates)...' }

    $robo = 'robocopy.exe'
    if ($env:WINDIR) {
        $candidate = Join-Path $env:WINDIR 'System32\Robocopy.exe'
        if (Test-Path -LiteralPath $candidate) { $robo = $candidate }
    }

    & $robo $Source $Destination /E /COPY:DAT /DCOPY:T /XJ /R:2 /W:1 /NFL /NDL /NJH /NJS /NP 2>&1 | Out-Null
    $code = $LASTEXITCODE
    if ($code -ge 8) {
        return [pscustomobject]@{ Ok = $false; Message = ('Windows copied what it could but reported a problem (code {0}).' -f $code) }
    }
    return [pscustomobject]@{ Ok = $true; Message = '' }
}

function Move-FolderWithLink {
    param([string]$Source, [string]$Target, [scriptblock]$Status)

    $problem = Test-MoveAllowed -Source $Source -Target $Target
    if ($problem) { return [pscustomobject]@{ Ok = $false; Message = $problem } }

    $before = Get-TreeInfo -Root $Source
    if ($before.Files -eq 0) { return [pscustomobject]@{ Ok = $false; Message = 'That folder is empty; nothing to move.' } }

    $copy = Copy-TreeWithRobocopy -Source $Source -Destination $Target -Status $Status
    if (-not $copy.Ok) { return [pscustomobject]@{ Ok = $false; Message = $copy.Message } }

    $after = Get-TreeInfo -Root $Target
    if ($after.Files -ne $before.Files -or $after.Bytes -ne $before.Bytes) {
        return [pscustomobject]@{ Ok = $false; Message = ('The copy does not match the original ({0} files copied, {1} expected). The original was not touched; the partial copy is at {2}.' -f $after.Files, $before.Files, $Target) }
    }

    if ($Status) { & $Status 'Putting a link in the old place...' }
    $sourceName = [System.IO.Path]::GetFileName($Source)
    $stashName  = $sourceName + '.moving'
    $stash      = Join-Path (Split-Path -Parent $Source) $stashName
    if (Test-Path -LiteralPath $stash) { $stashName = $sourceName + '.moving2'; $stash = Join-Path (Split-Path -Parent $Source) $stashName }

    try {
        Rename-Item -LiteralPath $Source -NewName $stashName -ErrorAction Stop
    } catch {
        return [pscustomobject]@{ Ok = $false; Message = ('The copy is safe at {0}, but the original could not be renamed (is a program using it?). Nothing was changed.' -f $Target) }
    }

    if (-not (New-Junction -Link $Source -Target $Target)) {
        Rename-Item -LiteralPath $stash -NewName $sourceName -ErrorAction SilentlyContinue
        return [pscustomobject]@{ Ok = $false; Message = 'The link could not be created, so the original folder was put back exactly as it was.' }
    }

    $ok = $false
    $check = Get-LinkState -Path $Source
    if ($check -and $check.IsLink) {
        if ($check.Target -eq $Target -or $check.Target -eq ($Target + '\')) { $ok = $true }
    }
    if ($ok) { $ok = [bool](Get-ChildItem -LiteralPath $Source -Force -ErrorAction SilentlyContinue | Select-Object -First 1) }

    if (-not $ok) {
        try { [System.IO.Directory]::Delete($Source, $false) } catch { }
        Rename-Item -LiteralPath $stash -NewName $sourceName -ErrorAction SilentlyContinue
        return [pscustomobject]@{ Ok = $false; Message = 'The link did not work, so the original folder was put back exactly as it was.' }
    }

    if ($Status) { & $Status 'Removing the old copy...' }
    Remove-Item -LiteralPath $stash -Recurse -Force -ErrorAction SilentlyContinue

    $leftover = ''
    if (Test-Path -LiteralPath $stash) { $leftover = $stash }
    return [pscustomobject]@{ Ok = $true; Message = ('Moved to {0} and linked.' -f $Target); Leftover = $leftover }
}

function Restore-FolderFromLink {
    param([string]$Source, [scriptblock]$Status)

    $state = Get-LinkState -Path $Source
    if (-not $state -or -not $state.IsLink) { return [pscustomobject]@{ Ok = $false; Message = 'That is not a link any more.' } }

    $target = $state.Target
    if (-not $target -or -not (Test-Path -LiteralPath $target)) {
        return [pscustomobject]@{ Ok = $false; Message = 'The other location is missing, so there is nothing to bring back.' }
    }

    $before = Get-TreeInfo -Root $target
    $sourceName = [System.IO.Path]::GetFileName($Source)
    $backName   = $sourceName + '.back'
    $back       = Join-Path (Split-Path -Parent $Source) $backName
    if (Test-Path -LiteralPath $back) { Remove-Item -LiteralPath $back -Recurse -Force -ErrorAction SilentlyContinue }

    $copy = Copy-TreeWithRobocopy -Source $target -Destination $back -Status $Status
    if (-not $copy.Ok) { return [pscustomobject]@{ Ok = $false; Message = $copy.Message } }

    $after = Get-TreeInfo -Root $back
    if ($after.Files -ne $before.Files -or $after.Bytes -ne $before.Bytes) {
        return [pscustomobject]@{ Ok = $false; Message = 'The copy back does not match. Nothing was changed.' }
    }

    try { [System.IO.Directory]::Delete($Source, $false) }
    catch { return [pscustomobject]@{ Ok = $false; Message = 'The link could not be removed. Nothing was changed.' } }

    try {
        Rename-Item -LiteralPath $back -NewName $sourceName -ErrorAction Stop
    } catch {
        return [pscustomobject]@{ Ok = $false; Message = ('Your files are at {0} - rename that folder to {1} by hand.' -f $back, $sourceName) }
    }

    Remove-Item -LiteralPath $target -Recurse -Force -ErrorAction SilentlyContinue
    return [pscustomobject]@{ Ok = $true; Message = 'Put back on this drive.' }
}

function Test-WeeklyTask {
    try { return [bool](Get-ScheduledTask -TaskName 'CleanMyPC weekly clean' -ErrorAction Stop) }
    catch { return $false }
}

function Set-WeeklyTask {
    $action  = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument ('-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "{0}" -Headless -Clean' -f $script:scriptPath)
    $trigger = New-ScheduledTaskTrigger -Weekly -DaysOfWeek Sunday -At '03:00'
    Register-ScheduledTask -TaskName 'CleanMyPC weekly clean' -Action $action -Trigger $trigger -Description 'Cleans temp files and caches that Windows and apps rebuild.' -Force | Out-Null
}

function Remove-WeeklyTask {
    Unregister-ScheduledTask -TaskName 'CleanMyPC weekly clean' -Confirm:$false -ErrorAction Stop
}


# -------------------------------------------------------------- autopilot ----
# Settings and a short history live in %LOCALAPPDATA%\CleanMyPC, so the
# scheduled run and the window always agree on the same line and drive.

function Get-AppFolder {
    $dir = ''
    if ($env:LOCALAPPDATA) { $dir = Join-Path $env:LOCALAPPDATA 'CleanMyPC' }
    elseif ($env:TEMP)     { $dir = Join-Path $env:TEMP 'CleanMyPC' }
    else                   { return '' }
    try {
        if (-not (Test-Path -LiteralPath $dir)) { [void][System.IO.Directory]::CreateDirectory($dir) }
    } catch { return '' }
    return $dir
}

function Read-Settings {
    $settings = [pscustomobject]@{
        ThresholdGB = 15
        MoveDrive   = ''
        Autopilot   = $false
        AutoMoveGB  = 1
    }
    $dir = Get-AppFolder
    if (-not $dir) { return $settings }

    $path = Join-Path $dir 'settings.json'
    try {
        if (Test-Path -LiteralPath $path) {
            $raw = Get-Content -LiteralPath $path -Raw -Encoding UTF8 -ErrorAction Stop
            if ($raw -and $raw.Trim()) {
                $data = $raw | ConvertFrom-Json -ErrorAction Stop
                if ($data.ThresholdGB) { $settings.ThresholdGB = [int]$data.ThresholdGB }
                if ($data.MoveDrive)   { $settings.MoveDrive   = [string]$data.MoveDrive }
                if ($null -ne $data.AutoMoveGB) { $settings.AutoMoveGB = [int]$data.AutoMoveGB }
                $settings.Autopilot = [bool]$data.Autopilot
            }
        }
    } catch { }
    return $settings
}

function Save-Settings {
    param($Settings)
    $dir = Get-AppFolder
    if (-not $dir) { return }
    try {
        ($Settings | ConvertTo-Json -Depth 3) | Set-Content -LiteralPath (Join-Path $dir 'settings.json') -Encoding UTF8
    } catch { }
}

function Add-RunRecord {
    param([int64]$FreeBefore, [int64]$FreeAfter, [int64]$Freed, [int]$Moved)
    $dir = Get-AppFolder
    if (-not $dir) { return }
    $record = [pscustomobject]@{
        When       = (Get-Date).ToString('s')
        FreeBefore = $FreeBefore
        FreeAfter  = $FreeAfter
        Freed      = $Freed
        Moved      = $Moved
    }
    try {
        ($record | ConvertTo-Json -Compress) | Add-Content -LiteralPath (Join-Path $dir 'runs.log') -Encoding UTF8
    } catch { }
}

function Get-RunRecords {
    param([int]$Max = 200)
    $dir = Get-AppFolder
    if (-not $dir) { return @() }

    $all = New-Object System.Collections.Generic.List[object]
    try {
        $path = Join-Path $dir 'runs.log'
        if (Test-Path -LiteralPath $path) {
            foreach ($line in @(Get-Content -LiteralPath $path -Encoding UTF8 -ErrorAction SilentlyContinue)) {
                if (-not $line -or -not $line.Trim()) { continue }
                try { $all.Add(($line | ConvertFrom-Json -ErrorAction Stop)) } catch { }
            }
        }
    } catch { }

    $list = $all.ToArray()
    if ($list.Count -gt $Max) { $list = $list[($list.Count - $Max)..($list.Count - 1)] }
    return $list
}

# Straight line through the recorded free-space readings: how fast is it filling?
function Get-FreeTrend {
    $records = @(Get-RunRecords | Where-Object { $null -ne $_.FreeAfter })
    if ($records.Count -lt 2) { return 'not enough history yet; it learns as it runs.' }

    $first = $records[0]
    $last  = $records[$records.Count - 1]
    $inv   = [System.Globalization.CultureInfo]::InvariantCulture
    $t0    = [datetime]::MinValue
    $t1    = [datetime]::MinValue
    $ok    = [datetime]::TryParse([string]$first.When, $inv, [System.Globalization.DateTimeStyles]::None, [ref]$t0)
    if ($ok) {
        $ok = [datetime]::TryParse([string]$last.When, $inv, [System.Globalization.DateTimeStyles]::None, [ref]$t1)
    }
    if (-not $ok) { return 'history could not be read.' }

    $days = ($t1 - $t0).TotalDays
    if ($days -lt 0.5) { return 'not enough history yet; it learns as it runs.' }

    $perDay = ([double]$last.FreeAfter - [double]$first.FreeAfter) / $days
    if ($perDay -ge 0) {
        return ('free space is not falling at the moment ({0} over {1:N1} days).' -f (Format-Size ($perDay * $days)), $days)
    }
    $daysLeft = ([double]$last.FreeAfter) / (-$perDay)
    return ('losing about {0} a day; at that rate the drive is full in roughly {1:N0} days.' -f (Format-Size (-$perDay)), $daysLeft)
}

# The unattended run: only acts when free space is under the line, and only on
# the same safe categories and known cache folders the window uses.
function Invoke-Autopilot {
    $lines    = New-Object System.Collections.Generic.List[string]
    $settings = Read-Settings
    $drive    = Get-DriveLetter
    $info     = Get-DriveInfo -Drive $drive
    $freeBefore = [int64]$info.Free
    $threshold  = [int64]$settings.ThresholdGB * 1GB

    [void]$lines.Add(('{0}  free {1} of {2}  (keep at least {3})' -f (Get-Date -Format 'yyyy-MM-dd HH:mm'), (Format-Size $freeBefore), (Format-Size $info.Total), (Format-Size $threshold)))
    [void]$lines.Add(('Trend: ' + (Get-FreeTrend)))

    $freed = [int64]0
    $moved = 0

    if ($freeBefore -lt $threshold) {
        [void]$lines.Add('Under the line, so cleaning the safe categories:')
        foreach ($t in @(Get-CleanupTargets)) {
            if ($t.Risk -ne 'Safe') { continue }
            $res = Remove-Target -Target $t
            if ($res.Freed -gt 0) {
                $freed += [int64]$res.Freed
                [void]$lines.Add(('  cleaned {0,-38} {1}' -f $t.Name, (Format-Size $res.Freed)))
            }
        }
        [void]$lines.Add(('  cleaned in total: {0}' -f (Format-Size $freed)))
    } else {
        [void]$lines.Add('Enough free space; nothing was cleaned this time.')
    }

    $freeNow = [int64](Get-DriveInfo -Drive $drive).Free

    $tried = @()
    if ($freeNow -lt $threshold -and $settings.MoveDrive) {
        [void]$lines.Add(('Still under the line, so moving one big cache to {0}' -f $settings.MoveDrive))
        $candidates = @(Get-MovableCaches |
            Where-Object { -not $_.IsLink -and $_.Bytes -ge 300MB } |
            Sort-Object Bytes -Descending | Select-Object -First 3)

        foreach ($c in $candidates) {
            $tried += $c.Path
            $target = Get-MirrorPath -Drive $settings.MoveDrive -Source $c.Path
            $res = Move-FolderWithLink -Source $c.Path -Target $target
            if ($res.Ok) {
                $moved++
                [void]$lines.Add(('  moved {0} ({1}) to {2}' -f $c.Path, (Format-Size $c.Bytes), $target))
                break
            }
            [void]$lines.Add(('  skipped {0}: {1}' -f $c.Path, $res.Message))
        }
        $freeNow = [int64](Get-DriveInfo -Drive $drive).Free
    }

    # Grown-cache pass. Whenever a known cache has built up past the size you
    # set, it goes to the other drive now, even while C: still has room. After
    # the junction is in place the program keeps writing to the same C: path and
    # the bytes land over there, however many times it rebuilds that cache.
    $growthLine = [int64]$settings.AutoMoveGB * 1GB
    if ($settings.MoveDrive -and $growthLine -gt 0) {
        $fat = @(Get-MovableCaches |
            Where-Object { -not $_.IsLink -and $_.Bytes -ge $growthLine -and ($tried -notcontains $_.Path) } |
            Sort-Object Bytes -Descending)

        if ($fat.Count -gt 0) {
            [void]$lines.Add(('Caches that have built up past {0}:' -f (Format-Size $growthLine)))
            foreach ($c in $fat) {
                if ($moved -ge 2) {
                    [void]$lines.Add(('  holding {0} back for next time (2 per run is the limit)' -f $c.Label))
                    break
                }
                $target = Get-MirrorPath -Drive $settings.MoveDrive -Source $c.Path
                $res = Move-FolderWithLink -Source $c.Path -Target $target
                if ($res.Ok) {
                    $moved++
                    [void]$lines.Add(('  moved {0} ({1}) to {2}' -f $c.Path, (Format-Size $c.Bytes), $target))
                } else {
                    [void]$lines.Add(('  skipped {0}: {1}' -f $c.Path, $res.Message))
                }
            }
            $freeNow = [int64](Get-DriveInfo -Drive $drive).Free
        }
    }

    [void]$lines.Add(('Finished. Free now {0}.' -f (Format-Size $freeNow)))
    Add-RunRecord -FreeBefore $freeBefore -FreeAfter $freeNow -Freed $freed -Moved $moved

    return [pscustomobject]@{ Lines = $lines; FreeBefore = $freeBefore; FreeAfter = $freeNow; Freed = $freed; Moved = $moved }
}

function Test-AutopilotTask {
    try { return [bool](Get-ScheduledTask -TaskName 'CleanMyPC autopilot' -ErrorAction Stop) }
    catch { return $false }
}

function Set-AutopilotTask {
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument ('-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "{0}" -Auto' -f $script:scriptPath)
    $repeat = New-ScheduledTaskTrigger -Once -At ((Get-Date).AddMinutes(10)) -RepetitionInterval (New-TimeSpan -Hours 2) -RepetitionDuration (New-TimeSpan -Days 3650)
    $logon  = New-ScheduledTaskTrigger -AtLogOn
    Register-ScheduledTask -TaskName 'CleanMyPC autopilot' -Action $action -Trigger @($repeat, $logon) -Description 'Keeps free space above the chosen line: cleans safe caches, and moves a big cache to the other drive when needed.' -Force | Out-Null
}

function Remove-AutopilotTask {
    Unregister-ScheduledTask -TaskName 'CleanMyPC autopilot' -Confirm:$false -ErrorAction Stop
}


# --------------------------------------------------- windows-level reclaim ----

# What Windows itself can give back, measured where it is cheap to measure.
function Get-ReclaimInfo {
    $info = [pscustomobject]@{
        HiberBytes = [int64]0
        HasOld     = $false
        OldBytes   = [int64]0
    }
    $root = (Get-DriveLetter) + '\'

    try {
        $hiber = Get-Item -LiteralPath (Join-Path $root 'hiberfil.sys') -Force -ErrorAction Stop
        $info.HiberBytes = [int64]$hiber.Length
    } catch { }

    try {
        $old = Join-Path $root 'Windows.old'
        if (Test-Path -LiteralPath $old) {
            $info.HasOld = $true
            $info.OldBytes = [int64](Get-PathBytes -Path $old)
        }
    } catch { }

    return $info
}

# These three are the ones that actually give back several GB on a small drive.
# Each one is Windows' own tool, run elevated, so the change is what Windows
# considers supported rather than something this app improvises.
function Start-Elevated {
    param([string]$File, [string]$Arguments)
    $start = @{ FilePath = $File; Verb = 'RunAs'; ErrorAction = 'Stop' }
    if ($Arguments) { $start.ArgumentList = $Arguments }
    Start-Process @start | Out-Null
}

function Start-DiskCleanup {
    Start-Elevated -File 'cleanmgr.exe' -Arguments ('/d ' + (Get-DriveLetter))
}

function Start-ComponentCleanup {
    $command = '/c DISM /Online /Cleanup-Image /StartComponentCleanup /ResetBase & echo. & echo Finished. You can close this window. & pause'
    Start-Elevated -File 'cmd.exe' -Arguments $command
}

function Stop-Hibernation {
    Start-Elevated -File 'powercfg.exe' -Arguments '/h off'
}

# ------------------------------------------------------ moving what you pick ----

# The picker is for the rest of the drive: a game folder, a media folder, an app
# that keeps its data in your profile. Same verified copy-then-link as a cache,
# but it refuses anything Windows or a service needs to stay where it is.
# Find the per-user Freebuff Desktop install without searching the whole disk.
# Older Windows builds have used the malformed Programs@... directory name;
# newer builds may use the normal Programs\\<app> layout.
function Find-FreebuffInstallFolder {
    $local = [string]$env:LOCALAPPDATA
    if (-not $local) { return $null }
    $programs = Join-Path $local 'Programs'
    $candidates = New-Object System.Collections.Generic.List[string]
    [void]$candidates.Add((Join-Path $local 'Programs@codebufffreebuff-desktop'))
    [void]$candidates.Add((Join-Path $programs '@codebufffreebuff-desktop'))
    [void]$candidates.Add((Join-Path $programs 'Freebuff'))
    [void]$candidates.Add((Join-Path $programs 'Freebuff Desktop'))
    if (Test-Path -LiteralPath $programs -PathType Container) {
        foreach ($dir in @(Get-ChildItem -LiteralPath $programs -Directory -Force -ErrorAction SilentlyContinue)) {
            if ($dir.Name -match '(?i)freebuff|codebuff') { [void]$candidates.Add($dir.FullName) }
        }
    }

    $seen = @{}
    foreach ($candidate in $candidates) {
        if (-not $candidate) { continue }
        $full = [System.IO.Path]::GetFullPath($candidate).TrimEnd([char[]]@('\', '/'))
        if ($seen.ContainsKey($full)) { continue }
        $seen[$full] = $true
        $exe = Join-Path $full 'Freebuff.exe'
        if (-not (Test-Path -LiteralPath $exe -PathType Leaf)) { continue }
        $state = Get-LinkState -Path $full
        return [pscustomobject]@{ Path = $full; IsLink = [bool]$state.IsLink; Target = [string]$state.Target }
    }
    return $null
}

function Test-MovePick {
    param([string]$Path, [string]$Drive)

    if (-not $Path) { return 'No folder was chosen.' }
    try {
        if (-not (Test-Path -LiteralPath $Path -PathType Container)) { return 'That is not a folder.' }
    } catch { return 'That folder cannot be read.' }

    $sep  = [System.IO.Path]::DirectorySeparatorChar
    $full = [System.IO.Path]::GetFullPath($Path).TrimEnd($sep)

    if (-not $full.StartsWith($Drive + ':', [System.StringComparison]::OrdinalIgnoreCase)) {
        return ('Pick a folder on {0}; that one is already somewhere else.' -f $Drive)
    }
    if ($full -match '^[a-zA-Z]:$') { return 'Pick a folder, not a whole drive.' }

    $blocked = @(
        ($Drive + ':\Windows'),
        ($Drive + ':\Program Files'),
        ($Drive + ':\Program Files (x86)'),
        ($Drive + ':\ProgramData'),
        ($Drive + ':\$Recycle.Bin'),
        ($Drive + ':\System Volume Information'),
        ($Drive + ':\Recovery'),
        ($Drive + ':\Boot'),
        ($Drive + ':\PerfLogs')
    )
    foreach ($b in $blocked) {
        if ($full -eq $b) { return ('{0} is part of Windows or an installed program; moving it would break things.' -f $b) }
        if ($full.StartsWith($b + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
            return ('{0} is inside {1}. Move the cache or data folder inside it instead, or reinstall the program to the other drive.' -f $full, $b)
        }
    }

    if ($full -match ('^' + [regex]::Escape($Drive + ':\Users') + '\[^\\]+$')) {
        return 'That is your whole user profile. Pick the folders inside it instead.'
    }

    return $null
}


# ------------------------------------------------------------ diagnostics ----

# One paste-able block: the machine, the whole-drive report, the biggest files
# with a verdict each, every cache folder this tool can move, and its own state.
function Get-SupportReport {
    $root  = (Get-DriveLetter) + '\'
    $snap  = @(Get-SpaceSnapshot -Root $root -Depth 5) | Where-Object { $null -ne $_ } | Select-Object -Last 1
    if (-not $snap) {
        $empty = New-Object System.Collections.Generic.List[object]
        $snap  = [pscustomobject]@{ Root = $root; Buckets = @{}; Files = 0; Big = $empty }
    }
    $sb    = New-Object System.Text.StringBuilder

    [void]$sb.AppendLine('##### CleanMyPC diagnostic #####')
    [void]$sb.AppendLine(('When         : {0}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm')))
    [void]$sb.AppendLine(('PowerShell   : {0}' -f $PSVersionTable.PSVersion))
    [void]$sb.AppendLine(('Administrator: {0}' -f $(if (Test-IsAdmin) { 'yes' } else { 'no - some numbers will be missing' })))
    try {
        $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
        [void]$sb.AppendLine(('Windows      : {0} build {1}' -f $os.Caption, $os.BuildNumber))
        [void]$sb.AppendLine(('RAM          : {0}' -f (Format-Size ([int64]$os.TotalVisibleMemorySize * 1KB))))
        [void]$sb.AppendLine(('Installed on : {0}' -f $os.InstallDate))
    } catch {
        [void]$sb.AppendLine('Windows      : could not read (not Windows, or CIM is broken)')
    }
    $info = Get-DriveInfo -Drive (Get-DriveLetter)
    if ($info.Total -gt 0) {
        [void]$sb.AppendLine(('C:           : {0} free of {1}' -f (Format-Size $info.Free), (Format-Size $info.Total)))
    }
    [void]$sb.AppendLine()

    [void]$sb.AppendLine((Get-DiagnosticReport -Snapshot $snap))

    $big = @($snap.Big | Sort-Object Bytes -Descending | Select-Object -First 40)
    if ($big.Count -gt 0) {
        [void]$sb.AppendLine()
        [void]$sb.AppendLine('THE 40 BIGGEST FILES  (size, this tool''s verdict, path)')
        foreach ($f in $big) {
            $v = Get-FileVerdict -Path $f.Path
            [void]$sb.AppendLine(('  {0,10}  {1,-22}  {2}' -f (Format-Size $f.Bytes), $v.Text, $f.Path))
        }
    }

    $caches = @(Get-MovableCaches)
    [void]$sb.AppendLine()
    [void]$sb.AppendLine('CACHE FOLDERS THIS TOOL CAN MOVE')
    if ($caches.Count -eq 0) {
        [void]$sb.AppendLine('  none found')
    } else {
        foreach ($c in $caches) {
            $state = 'on C:'
            if ($c.IsLink) { $state = 'already moved' }
            [void]$sb.AppendLine(('  {0,10}  {1,-20} {2,-13} {3}' -f (Format-Size $c.Bytes), $c.Label, $state, $c.Path))
        }
    }

    [void]$sb.AppendLine()
    [void]$sb.AppendLine('THIS TOOL''S OWN STATE')
    $s = Read-Settings
    [void]$sb.AppendLine(('  settings : keep {0} GB free, move to "{1}", move caches over {2} GB, autopilot {3}' -f $s.ThresholdGB, $s.MoveDrive, $s.AutoMoveGB, $(if ($s.Autopilot) { 'on' } else { 'off' })))
    [void]$sb.AppendLine(('  tasks    : autopilot {0}, weekly clean {1}' -f $(if (Test-AutopilotTask) { 'registered' } else { 'none' }), $(if (Test-WeeklyTask) { 'registered' } else { 'none' })))
    $runs = @(Get-RunRecords -Max 3)
    if ($runs.Count -eq 0) {
        [void]$sb.AppendLine('  runs     : none recorded yet')
    } else {
        foreach ($r in $runs) {
            [void]$sb.AppendLine(('  run      : {0}  free {1} to {2}  cleaned {3}  moved {4}' -f $r.When, (Format-Size ([double]$r.FreeBefore)), (Format-Size ([double]$r.FreeAfter)), (Format-Size ([double]$r.Freed)), $r.Moved))
        }
    }

    [void]$sb.AppendLine()
    [void]$sb.AppendLine('END OF REPORT')
    return $sb.ToString()
}


# ---------------------------------------------------------------- headless ----

if ($Diag) {
    try {
        $text = Get-SupportReport
    } catch {
        $text = ('The diagnostic stopped: ' + $_.Exception.Message + "`r`n`r`n" + $_.ScriptStackTrace)
    }

    $self = $PSCommandPath
    if (-not $self) { $self = $MyInvocation.MyCommand.Path }
    $folder = ''
    if ($self) { $folder = Split-Path -Parent $self }
    if (-not $folder) { $folder = (Get-Location).Path }
    $out = Join-Path $folder 'CleanMyPC-report.txt'

    Write-Output $text
    Write-Output ''
    try {
        Set-Content -LiteralPath $out -Value $text -Encoding UTF8 -ErrorAction Stop
        Write-Output ('Saved to: ' + $out)
    } catch {
        Write-Output 'Could not save the file; copy the text above instead.'
    }
    exit 0
}

if ($Auto) {
    $run = Invoke-Autopilot
    foreach ($line in $run.Lines) { Write-Output $line }
    exit 0
}

if ($Headless) {
    $targets = @(Get-CleanupTargets)
    $total   = [int64]0

    foreach ($t in $targets) {
        $bytes  = Get-TargetBytes -Target $t
        $total += $bytes
        $flag   = if ($t.NeedsAdmin) { 'needs admin' } else { '' }
        Write-Output ('{0,-40} {1,10}  {2,-8} {3}' -f $t.Name, (Format-Size $bytes), $t.Risk, $flag)
    }
    Write-Output ('{0,-40} {1,10}' -f 'TOTAL', (Format-Size $total))

    if ($Report) {
        Write-Output ''
        Write-Output (Get-DiagnosticReport -Snapshot (Get-SpaceSnapshot -Root "$(Get-DriveLetter)\"))
    }

    if ($Clean) {
        foreach ($t in $targets) {
            if ($t.Risk -ne 'Safe') { continue }
            $result = Remove-Target -Target $t
            Write-Output ('cleaned {0,-32} freed {1}' -f $t.Name, (Format-Size $result.Freed))
        }
    }
    exit 0
}


# --------------------------------------------------------------------- GUI ----

try {
    Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
    Add-Type -AssemblyName System.Drawing -ErrorAction Stop
} catch {
    Write-Output 'CleanMyPC needs Windows. Run "Run CleanMyPC.bat" on the PC you want to clean.'
    exit 1
}

[System.Windows.Forms.Application]::EnableVisualStyles()
[System.Windows.Forms.Application]::SetCompatibleTextRenderingDefault($false)

$script:drive   = Get-DriveLetter
$script:targets = @(Get-CleanupTargets)
$script:sizes     = @{}
$script:safeFiles = @()
$script:busy      = $false
$script:isAdmin   = Test-IsAdmin
$script:winW      = 960
$script:winH      = 680

try {

    # Fit the window to the screen, so no button can land below the visible area.
    $work = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
    $script:winW = [int][Math]::Min(960, [Math]::Max(720, $work.Width - 40))
    $script:winH = [int][Math]::Min(680, [Math]::Max(500, $work.Height - 40))

    $script:form = New-Object System.Windows.Forms.Form
    $script:form.Text          = 'CleanMyPC - safe disk cleanup'
    $script:form.AutoScaleMode = 'None'
    $script:form.ClientSize    = New-Object System.Drawing.Size($script:winW, $script:winH)
    $script:form.MinimumSize   = New-Object System.Drawing.Size(700, 470)
    $script:form.StartPosition = 'CenterScreen'
    $script:form.Font          = New-Object System.Drawing.Font('Segoe UI', 9)
    $script:form.BackColor     = [System.Drawing.Color]::FromArgb(245, 246, 248)

    # ---- header: free space -------------------------------------------------
    $header = New-Object System.Windows.Forms.Panel
    $header.Location  = New-Object System.Drawing.Point(0, 0)
    $header.Size      = New-Object System.Drawing.Size($script:winW, 100)
    $header.BackColor = [System.Drawing.Color]::White
    $header.Anchor    = 'Top,Left,Right'
    $script:form.Controls.Add($header)

    $lblDrive = New-Object System.Windows.Forms.Label
    $lblDrive.Text      = "$($script:drive)\ drive"
    $lblDrive.AutoSize  = $true
    $lblDrive.Location  = New-Object System.Drawing.Point(18, 12)
    $lblDrive.Font      = New-Object System.Drawing.Font('Segoe UI', 9, [System.Drawing.FontStyle]::Bold)
    $lblDrive.ForeColor = [System.Drawing.Color]::FromArgb(120, 124, 130)
    $header.Controls.Add($lblDrive)

    $script:lblFree = New-Object System.Windows.Forms.Label
    $script:lblFree.AutoSize = $true
    $script:lblFree.Location = New-Object System.Drawing.Point(14, 28)
    $script:lblFree.Font     = New-Object System.Drawing.Font('Segoe UI', 20, [System.Drawing.FontStyle]::Bold)
    $script:lblFree.ForeColor = [System.Drawing.Color]::FromArgb(28, 30, 34)
    $script:lblFree.Text     = 'Reading drive...'
    $header.Controls.Add($script:lblFree)

    $script:barUsed = New-Object System.Windows.Forms.ProgressBar
    $script:barUsed.Location = New-Object System.Drawing.Point(20, 78)
    $script:barUsed.Size     = New-Object System.Drawing.Size(($script:winW - 300), 8)
    $script:barUsed.Anchor   = 'Top,Left,Right'
    $script:barUsed.Style    = 'Continuous'
    $script:barUsed.Maximum  = 100
    $header.Controls.Add($script:barUsed)

    $script:lblAdmin = New-Object System.Windows.Forms.Label
    $script:lblAdmin.AutoSize  = $false
    $script:lblAdmin.Size      = New-Object System.Drawing.Size(220, 36)
    $script:lblAdmin.Location  = New-Object System.Drawing.Point(($script:winW - 240), 58)
    $script:lblAdmin.Anchor    = 'Top,Right'
    $script:lblAdmin.TextAlign = 'MiddleRight'
    $script:lblAdmin.ForeColor = [System.Drawing.Color]::FromArgb(150, 110, 20)
    $header.Controls.Add($script:lblAdmin)

    $btnElevate = New-Object System.Windows.Forms.Button
    $btnElevate.Text      = 'Restart as administrator'
    $btnElevate.Size      = New-Object System.Drawing.Size(200, 32)
    $btnElevate.Location  = New-Object System.Drawing.Point(($script:winW - 220), 16)
    $btnElevate.Anchor    = 'Top,Right'
    $btnElevate.FlatStyle = 'System'
    $btnElevate.Add_Click({
        try {
            Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList @(
                '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"{0}"' -f $script:scriptPath)
            )
            $script:form.Close()
        } catch { }
    })
    $header.Controls.Add($btnElevate)

    # ---- tabs ---------------------------------------------------------------
    $tabs = New-Object System.Windows.Forms.TabControl
    $tabs.Location = New-Object System.Drawing.Point(12, 110)
    $tabs.Size     = New-Object System.Drawing.Size(($script:winW - 24), ($script:winH - 184))
    $tabs.Anchor   = 'Top,Bottom,Left,Right'
    $script:form.Controls.Add($tabs)

    $tabClean = New-Object System.Windows.Forms.TabPage
    $tabClean.Text      = '  Clean up  '
    $tabClean.BackColor = [System.Drawing.Color]::White
    $tabClean.Padding   = New-Object System.Windows.Forms.Padding(0)
    [void]$tabs.TabPages.Add($tabClean)

    $tabFiles = New-Object System.Windows.Forms.TabPage
    $tabFiles.Text      = '  Biggest files  '
    $tabFiles.BackColor = [System.Drawing.Color]::White
    [void]$tabs.TabPages.Add($tabFiles)

    $tabWhy = New-Object System.Windows.Forms.TabPage
    $tabWhy.Text      = '  Why is it full?  '
    $tabWhy.BackColor = [System.Drawing.Color]::White
    [void]$tabs.TabPages.Add($tabWhy)

    $tabMove = New-Object System.Windows.Forms.TabPage
    $tabMove.Text      = '  Move to another drive  '
    $tabMove.BackColor = [System.Drawing.Color]::White
    [void]$tabs.TabPages.Add($tabMove)

    $tabAuto = New-Object System.Windows.Forms.TabPage
    $tabAuto.Text      = '  Autopilot  '
    $tabAuto.BackColor = [System.Drawing.Color]::White
    [void]$tabs.TabPages.Add($tabAuto)

    # Layout helpers: every tab gets one table with auto-sizing rows around a
    # single stretching row, so controls are placed by the layout engine and
    # never by hand-computed coordinates.
    function New-GuiStack {
        $panel = New-Object System.Windows.Forms.TableLayoutPanel
        $panel.Dock        = 'Fill'
        $panel.ColumnCount = 1
        $panel.RowCount    = 4
        $panel.Padding     = New-Object System.Windows.Forms.Padding(10, 8, 10, 6)
        [void]$panel.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
        [void]$panel.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
        [void]$panel.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
        [void]$panel.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
        [void]$panel.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
        return $panel
    }

    function New-GuiFlow {
        $panel = New-Object System.Windows.Forms.FlowLayoutPanel
        $panel.AutoSize      = $true
        $panel.AutoSizeMode  = 'GrowAndShrink'
        $panel.FlowDirection = 'LeftToRight'
        $panel.WrapContents  = $false
        $panel.Margin        = New-Object System.Windows.Forms.Padding(0, 0, 0, 6)
        return $panel
    }

    $layoutClean = New-GuiStack
    $flowClean   = New-GuiFlow
    $layoutClean.Controls.Add($flowClean, 0, 1)
    $tabClean.Controls.Add($layoutClean)

    $layoutFiles = New-GuiStack
    $flowFiles   = New-GuiFlow
    $layoutFiles.Controls.Add($flowFiles, 0, 1)
    $tabFiles.Controls.Add($layoutFiles)

    $layoutWhy = New-GuiStack
    $flowWhy   = New-GuiFlow
    $layoutWhy.Controls.Add($flowWhy, 0, 1)
    $tabWhy.Controls.Add($layoutWhy)

    $layoutMove = New-GuiStack
    $flowMove1  = New-GuiFlow
    $flowMove2  = New-GuiFlow
    $layoutMove.Controls.Add($flowMove1, 0, 1)
    $layoutMove.Controls.Add($flowMove2, 0, 3)
    $tabMove.Controls.Add($layoutMove)

    $layoutAuto = New-GuiStack
    $flowAuto1  = New-GuiFlow
    $flowAuto2  = New-GuiFlow
    $layoutAuto.Controls.Add($flowAuto1, 0, 1)
    $layoutAuto.Controls.Add($flowAuto2, 0, 3)
    $tabAuto.Controls.Add($layoutAuto)

    # ---- shared state helpers ----------------------------------------------
    $script:UpdateSelection = {
        $count = 0
        $bytes = [int64]0
        foreach ($item in $script:listTargets.Items) {
            if (-not $item.Checked) { continue }
            $count++
            $id = $item.Tag.Id
            if ($script:sizes.ContainsKey($id)) { $bytes += [int64]$script:sizes[$id] }
        }
        $script:lblSelection.Text = ('{0} of {1} selected   -   {2}' -f $count, $script:listTargets.Items.Count, (Format-Size $bytes))
        $script:btnClean.Enabled  = ($count -gt 0 -and -not $script:busy)
    }

    $script:UpdateHeader = {
        $info = Get-DriveInfo -Drive $script:drive
        if ($info.Total -gt 0) {
            $script:lblFree.Text = '{0} free of {1}' -f (Format-Size $info.Free), (Format-Size $info.Total)
            $used = [int](100 - [Math]::Round(($info.Free / $info.Total) * 100))
            $script:barUsed.Value = [Math]::Min(100, [Math]::Max(0, $used))
        } else {
            $script:lblFree.Text = 'Drive information unavailable'
        }
    }

    $script:SetBusy = {
        param([bool]$IsBusy, [string]$Message)
        $script:busy = $IsBusy
        $script:form.Cursor = if ($IsBusy) {
            [System.Windows.Forms.Cursors]::WaitCursor
        } else {
            [System.Windows.Forms.Cursors]::Default
        }
        if ($Message) { $script:lblStatus.Text = $Message }
        foreach ($b in @($script:btnRescan, $script:btnSelectSafe, $script:btnSelectNone, $script:btnScanBig, $script:btnRemoveSafe, $script:btnDiagnose, $script:btnScanMove, $script:btnMoveNow, $script:btnPutBack, $script:btnWeekly, $script:btnAuto, $script:btnAutoNow, $script:btnAutoLog, $script:numKeep, $script:numAutoMove, $script:cmbAutoDrive, $script:btnPickFolder, $script:btnFreebuff, $script:btnWinCheck, $script:btnWinCleanup, $script:btnWinComponents, $script:btnWinHibernate, $btnElevate)) {
            if ($b) { $b.Enabled = -not $IsBusy }
        }
        $script:btnClean.Enabled = (-not $IsBusy)
        $script:form.Refresh()
        [System.Windows.Forms.Application]::DoEvents()
    }

    # ---- clean up tab ------------------------------------------------------
    $hint = New-Object System.Windows.Forms.Label
    $hint.AutoSize    = $true
    $hint.MaximumSize = New-Object System.Drawing.Size(($script:winW - 60), 0)
    $hint.Margin      = New-Object System.Windows.Forms.Padding(0, 0, 0, 6)
    $hint.ForeColor   = [System.Drawing.Color]::FromArgb(70, 74, 80)
    $hint.Text      = 'Tick what you want gone, then press Clean up. Only the folders listed here are ever touched - your documents, photos, downloads and programs are not.'
    $layoutClean.Controls.Add($hint, 0, 0)

    $script:btnSelectSafe = New-Object System.Windows.Forms.Button
    $script:btnSelectSafe.Text     = 'Tick all safe items'
    $script:btnSelectSafe.Size     = New-Object System.Drawing.Size(150, 34)
    $script:btnSelectSafe.Margin   = New-Object System.Windows.Forms.Padding(0, 0, 8, 0)
    $script:btnSelectSafe.FlatStyle = 'System'
    $script:btnSelectSafe.Add_Click({
        foreach ($i in $script:listTargets.Items) { $i.Checked = ($i.Tag.Risk -eq 'Safe') }
        & $script:UpdateSelection
    })
    $flowClean.Controls.Add($script:btnSelectSafe)

    $script:btnSelectNone = New-Object System.Windows.Forms.Button
    $script:btnSelectNone.Text     = 'Untick all'
    $script:btnSelectNone.Size     = New-Object System.Drawing.Size(110, 34)
    $script:btnSelectNone.Margin   = New-Object System.Windows.Forms.Padding(0, 0, 8, 0)
    $script:btnSelectNone.FlatStyle = 'System'
    $script:btnSelectNone.Add_Click({
        foreach ($i in $script:listTargets.Items) { $i.Checked = $false }
        & $script:UpdateSelection
    })
    $flowClean.Controls.Add($script:btnSelectNone)

    $script:btnRescan = New-Object System.Windows.Forms.Button
    $script:btnRescan.Text     = 'Measure again'
    $script:btnRescan.Size     = New-Object System.Drawing.Size(140, 34)
    $script:btnRescan.Margin   = New-Object System.Windows.Forms.Padding(0, 0, 8, 0)
    $script:btnRescan.FlatStyle = 'System'
    $script:btnRescan.Add_Click({ & $script:ScanCategories })
    $flowClean.Controls.Add($script:btnRescan)

    $script:listTargets = New-Object System.Windows.Forms.ListView
    $script:listTargets.View          = 'Details'
    $script:listTargets.CheckBoxes    = $true
    $script:listTargets.FullRowSelect = $true
    $script:listTargets.HideSelection = $false
    $script:listTargets.HeaderStyle   = 'Nonclickable'
    $script:listTargets.Dock          = 'Fill'
    $script:listTargets.Margin        = New-Object System.Windows.Forms.Padding(0, 0, 0, 4)
    [void]$script:listTargets.Columns.Add('Category', 250)
    [void]$script:listTargets.Columns.Add('What it is', 396)
    [void]$script:listTargets.Columns.Add('Size', 80, [System.Windows.Forms.HorizontalAlignment]::Right)
    [void]$script:listTargets.Columns.Add('Safety', 120)
    $script:listTargets.Add_ItemChecked({ param($sender, $e) & $script:UpdateSelection })
    $layoutClean.Controls.Add($script:listTargets, 0, 2)

    $script:lblSelection = New-Object System.Windows.Forms.Label
    $script:lblSelection.AutoSize  = $false
    $script:lblSelection.Size      = New-Object System.Drawing.Size(640, 24)
    $script:lblSelection.Anchor    = 'Left,Right'
    $script:lblSelection.TextAlign = 'MiddleLeft'
    $script:lblSelection.ForeColor = [System.Drawing.Color]::FromArgb(80, 84, 90)
    $script:lblSelection.Text      = 'Nothing selected'
    $layoutClean.Controls.Add($script:lblSelection, 0, 3)

    $script:btnClean = New-Object System.Windows.Forms.Button
    $script:btnClean.Text      = 'Clean up'
    $script:btnClean.Size      = New-Object System.Drawing.Size(150, 34)
    $script:btnClean.Margin    = New-Object System.Windows.Forms.Padding(0, 0, 8, 0)
    $script:btnClean.FlatStyle = 'Flat'
    $script:btnClean.BackColor = [System.Drawing.Color]::FromArgb(22, 132, 76)
    $script:btnClean.ForeColor = [System.Drawing.Color]::White
    $script:btnClean.Font      = New-Object System.Drawing.Font('Segoe UI', 10, [System.Drawing.FontStyle]::Bold)
    $script:btnClean.Enabled   = $false
    $script:btnClean.Add_Click({ & $script:CleanSelected })
    $flowClean.Controls.Add($script:btnClean)
    $flowClean.Controls.SetChildIndex($script:btnClean, 0)

    # ---- biggest files tab -------------------------------------------------
    $hintFiles = New-Object System.Windows.Forms.Label
    $hintFiles.AutoSize    = $true
    $hintFiles.MaximumSize = New-Object System.Drawing.Size(($script:winW - 60), 0)
    $hintFiles.Margin      = New-Object System.Windows.Forms.Padding(0, 0, 0, 6)
    $hintFiles.ForeColor   = [System.Drawing.Color]::FromArgb(70, 74, 80)
    $hintFiles.Text      = 'When cleaning only frees a little, something big is hiding. This finds every file over 200 MB. Nothing is deleted here - double-click a file to open its folder.'
    $layoutFiles.Controls.Add($hintFiles, 0, 0)

    $script:btnScanBig = New-Object System.Windows.Forms.Button
    $script:btnScanBig.Text      = 'Search for big files'
    $script:btnScanBig.Size      = New-Object System.Drawing.Size(170, 34)
    $script:btnScanBig.Margin    = New-Object System.Windows.Forms.Padding(0, 0, 8, 0)
    $script:btnScanBig.FlatStyle = 'System'
    $script:btnScanBig.Add_Click({ & $script:ScanBigFiles })
    $flowFiles.Controls.Add($script:btnScanBig)

    $script:btnRemoveSafe = New-Object System.Windows.Forms.Button
    $script:btnRemoveSafe.Text      = 'Remove safe leftovers'
    $script:btnRemoveSafe.Size      = New-Object System.Drawing.Size(180, 34)
    $script:btnRemoveSafe.Margin    = New-Object System.Windows.Forms.Padding(0, 0, 8, 0)
    $script:btnRemoveSafe.FlatStyle = 'Flat'
    $script:btnRemoveSafe.BackColor = [System.Drawing.Color]::FromArgb(22, 132, 76)
    $script:btnRemoveSafe.ForeColor = [System.Drawing.Color]::White
    $script:btnRemoveSafe.Font      = New-Object System.Drawing.Font('Segoe UI', 10, [System.Drawing.FontStyle]::Bold)
    $script:btnRemoveSafe.Enabled   = $false
    $script:btnRemoveSafe.Add_Click({ & $script:RemoveSafeFiles })
    $flowFiles.Controls.Add($script:btnRemoveSafe)

    $script:lblFileStatus = New-Object System.Windows.Forms.Label
    $script:lblFileStatus.AutoSize  = $true
    $script:lblFileStatus.Margin    = New-Object System.Windows.Forms.Padding(12, 10, 0, 0)
    $script:lblFileStatus.ForeColor = [System.Drawing.Color]::FromArgb(90, 94, 100)
    $script:lblFileStatus.Text      = 'Not scanned yet.'
    $flowFiles.Controls.Add($script:lblFileStatus)

    $script:listFiles = New-Object System.Windows.Forms.ListView
    $script:listFiles.View          = 'Details'
    $script:listFiles.FullRowSelect = $true
    $script:listFiles.HideSelection = $false
    $script:listFiles.HeaderStyle   = 'Nonclickable'
    $script:listFiles.Dock          = 'Fill'
    $script:listFiles.Margin        = New-Object System.Windows.Forms.Padding(0, 0, 0, 4)
    [void]$script:listFiles.Columns.Add('File', 420)
    [void]$script:listFiles.Columns.Add('Size', 85, [System.Windows.Forms.HorizontalAlignment]::Right)
    [void]$script:listFiles.Columns.Add('Last changed', 90)
    [void]$script:listFiles.Columns.Add('Can you delete it?', 285)
    $script:listFiles.Add_DoubleClick({
        if ($script:listFiles.SelectedItems.Count -eq 0) { return }
        $path = $script:listFiles.SelectedItems[0].Tag
        try { Start-Process -FilePath 'explorer.exe' -ArgumentList ('/select,"{0}"' -f $path) } catch { }
    })
    $layoutFiles.Controls.Add($script:listFiles, 0, 2)

    $script:lblFileNote = New-Object System.Windows.Forms.Label
    $script:lblFileNote.AutoSize    = $true
    $script:lblFileNote.MaximumSize = New-Object System.Drawing.Size(($script:winW - 60), 0)
    $script:lblFileNote.Margin      = New-Object System.Windows.Forms.Padding(0, 4, 0, 0)
    $script:lblFileNote.ForeColor = [System.Drawing.Color]::FromArgb(90, 94, 100)
    $layoutFiles.Controls.Add($script:lblFileNote, 0, 3)

    # ---- why is it full tab ------------------------------------------------
    $hintWhy = New-Object System.Windows.Forms.Label
    $hintWhy.AutoSize    = $true
    $hintWhy.MaximumSize = New-Object System.Drawing.Size(($script:winW - 60), 0)
    $hintWhy.Margin      = New-Object System.Windows.Forms.Padding(0, 0, 0, 6)
    $hintWhy.ForeColor   = [System.Drawing.Color]::FromArgb(70, 74, 80)
    $hintWhy.Text      = 'Reads the whole drive once and writes a plain report: what is big, what Windows keeps for itself, and what to do next. Nothing is changed.'
    $layoutWhy.Controls.Add($hintWhy, 0, 0)

    $script:btnDiagnose = New-Object System.Windows.Forms.Button
    $script:btnDiagnose.Text      = 'Run the check'
    $script:btnDiagnose.Size      = New-Object System.Drawing.Size(170, 34)
    $script:btnDiagnose.Margin    = New-Object System.Windows.Forms.Padding(0, 0, 8, 0)
    $script:btnDiagnose.FlatStyle = 'System'
    $script:btnDiagnose.Add_Click({ & $script:ScanDiagnosis })
    $flowWhy.Controls.Add($script:btnDiagnose)

    $script:lblDiagStatus = New-Object System.Windows.Forms.Label
    $script:lblDiagStatus.AutoSize  = $true
    $script:lblDiagStatus.Margin    = New-Object System.Windows.Forms.Padding(12, 10, 0, 0)
    $script:lblDiagStatus.ForeColor = [System.Drawing.Color]::FromArgb(90, 94, 100)
    $script:lblDiagStatus.Text      = 'Not run yet. A full drive takes a few minutes.'
    $flowWhy.Controls.Add($script:lblDiagStatus)

    $script:txtReport = New-Object System.Windows.Forms.TextBox
    $script:txtReport.Multiline   = $true
    $script:txtReport.ReadOnly    = $true
    $script:txtReport.WordWrap    = $false
    $script:txtReport.ScrollBars  = 'Both'
    $script:txtReport.Font        = New-Object System.Drawing.Font('Consolas', 9)
    $script:txtReport.Dock        = 'Fill'
    $script:txtReport.Margin      = New-Object System.Windows.Forms.Padding(0, 0, 0, 4)
    $script:txtReport.BackColor   = [System.Drawing.Color]::White
    $script:txtReport.BorderStyle = 'FixedSingle'
    $script:txtReport.Text        = "Press 'Run the check'."
    $layoutWhy.Controls.Add($script:txtReport, 0, 2)

    $btnCopyReport = New-Object System.Windows.Forms.Button
    $btnCopyReport.Text      = 'Copy report'
    $btnCopyReport.Size      = New-Object System.Drawing.Size(150, 34)
    $btnCopyReport.Margin    = New-Object System.Windows.Forms.Padding(0, 0, 8, 0)
    $btnCopyReport.FlatStyle = 'System'
    $btnCopyReport.Add_Click({
        if (-not $script:txtReport.Text) { return }
        try {
            Set-Clipboard -Value $script:txtReport.Text -ErrorAction Stop
            $script:lblDiagStatus.Text = 'Copied. Paste it wherever you need it.'
        } catch {
            try {
                $script:txtReport.SelectAll()
                $script:txtReport.Copy()
                $script:lblDiagStatus.Text = 'Copied.'
            } catch { }
        }
    })
    $flowWhy.Controls.Add($btnCopyReport)
    $flowWhy.Controls.SetChildIndex($btnCopyReport, 1)

    $lblWhyNote = New-Object System.Windows.Forms.Label
    $lblWhyNote.AutoSize    = $true
    $lblWhyNote.MaximumSize = New-Object System.Drawing.Size(($script:winW - 60), 0)
    $lblWhyNote.Margin      = New-Object System.Windows.Forms.Padding(0, 4, 0, 0)
    $lblWhyNote.ForeColor = [System.Drawing.Color]::FromArgb(90, 94, 100)
    $lblWhyNote.Text      = 'The report names files and folders, so check it before posting it publicly. Copy it and paste it to me and I will tell you exactly what to remove.'
    $layoutWhy.Controls.Add($lblWhyNote, 0, 3)

    [void]$layoutWhy.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
    [void]$layoutWhy.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
    $layoutWhy.RowCount = 6

    $flowWindows = New-GuiFlow
    $layoutWhy.Controls.Add($flowWindows, 0, 4)

    $lblWindows = New-Object System.Windows.Forms.Label
    $lblWindows.AutoSize = $true
    $lblWindows.Margin   = New-Object System.Windows.Forms.Padding(0, 10, 10, 0)
    $lblWindows.Font     = New-Object System.Drawing.Font('Segoe UI', 9, [System.Drawing.FontStyle]::Bold)
    $lblWindows.Text     = 'Windows can free the big blocks itself:'
    $flowWindows.Controls.Add($lblWindows)

    $script:btnWinCheck = New-Object System.Windows.Forms.Button
    $script:btnWinCheck.Text      = 'Check what it can free'
    $script:btnWinCheck.Size      = New-Object System.Drawing.Size(190, 32)
    $script:btnWinCheck.Margin    = New-Object System.Windows.Forms.Padding(0, 4, 8, 0)
    $script:btnWinCheck.FlatStyle = 'System'
    $script:btnWinCheck.Add_Click({ & $script:CheckWindowsReclaim })
    $flowWindows.Controls.Add($script:btnWinCheck)

    $script:btnWinCleanup = New-Object System.Windows.Forms.Button
    $script:btnWinCleanup.Text      = 'Open Disk Cleanup'
    $script:btnWinCleanup.Size      = New-Object System.Drawing.Size(170, 32)
    $script:btnWinCleanup.Margin    = New-Object System.Windows.Forms.Padding(0, 4, 8, 0)
    $script:btnWinCleanup.FlatStyle = 'System'
    $script:btnWinCleanup.Add_Click({
        try {
            Start-DiskCleanup
            $script:lblWinStatus.Text = 'Disk Cleanup is open. Press "Clean up system files", then tick Previous Windows installation(s) and Windows Update Cleanup.'
        } catch {
            $script:lblWinStatus.Text = 'Windows blocked that, or the admin prompt was cancelled.'
        }
    })
    $flowWindows.Controls.Add($script:btnWinCleanup)

    $script:btnWinComponents = New-Object System.Windows.Forms.Button
    $script:btnWinComponents.Text      = 'Squeeze the component store'
    $script:btnWinComponents.Size      = New-Object System.Drawing.Size(220, 32)
    $script:btnWinComponents.Margin    = New-Object System.Windows.Forms.Padding(0, 4, 8, 0)
    $script:btnWinComponents.FlatStyle = 'System'
    $script:btnWinComponents.Add_Click({
        try {
            Start-ComponentCleanup
            $script:lblWinStatus.Text = 'Running in its own window. It can take 10 to 30 minutes and 2 to 8 GB usually comes back. Note that you will not be able to uninstall already-installed updates afterwards.'
        } catch {
            $script:lblWinStatus.Text = 'Windows blocked that, or the admin prompt was cancelled.'
        }
    })
    $flowWindows.Controls.Add($script:btnWinComponents)

    $script:btnWinHibernate = New-Object System.Windows.Forms.Button
    $script:btnWinHibernate.Text      = 'Turn off hibernation'
    $script:btnWinHibernate.Size      = New-Object System.Drawing.Size(190, 32)
    $script:btnWinHibernate.Margin    = New-Object System.Windows.Forms.Padding(0, 4, 8, 0)
    $script:btnWinHibernate.FlatStyle = 'System'
    $script:btnWinHibernate.Add_Click({
        $answer = [System.Windows.Forms.MessageBox]::Show("This deletes hiberfil.sys, which is usually the size of your RAM, and turns off hibernate and Fast Startup.`n`nDo it?", 'Turn off hibernation', 'YesNo', 'Question')
        if ($answer -ne 'Yes') { return }
        try {
            Stop-Hibernation
            $script:lblWinStatus.Text = 'Hibernation is off and hiberfil.sys is gone. Turn it back on later with: powercfg /h on'
        } catch {
            $script:lblWinStatus.Text = 'Windows blocked that, or the admin prompt was cancelled.'
        }
    })
    $flowWindows.Controls.Add($script:btnWinHibernate)

    $script:lblWinStatus = New-Object System.Windows.Forms.Label
    $script:lblWinStatus.AutoSize    = $true
    $script:lblWinStatus.MaximumSize = New-Object System.Drawing.Size(($script:winW - 60), 0)
    $script:lblWinStatus.Margin      = New-Object System.Windows.Forms.Padding(0, 2, 0, 0)
    $script:lblWinStatus.ForeColor   = [System.Drawing.Color]::FromArgb(90, 94, 100)
    $script:lblWinStatus.Text        = 'Press Check first to see what is actually there.'
    $layoutWhy.Controls.Add($script:lblWinStatus, 0, 5)

    $script:CheckWindowsReclaim = {
        if ($script:busy) { return }
        & $script:SetBusy $true 'Weighing what Windows can give back...'
        try {
            $r = Get-ReclaimInfo
            $parts = @()
            if ($r.HiberBytes -gt 0) { $parts += ('hibernation is holding {0}' -f (Format-Size $r.HiberBytes)) }
            if ($r.HasOld)           { $parts += ('a Windows.old from an upgrade is holding {0}' -f (Format-Size $r.OldBytes)) }
            if ($parts.Count -eq 0)  { $parts += 'nothing obvious from the outside' }
            $script:lblWinStatus.Text = ('Found: ' + ($parts -join '; ') + '. The component store usually gives back 2 to 8 GB on a machine that has taken years of updates.')
        } catch {
            $script:lblWinStatus.Text = ('Could not read that: {0}' -f $_.Exception.Message)
        }
        & $script:SetBusy $false ''
    }

    $script:ScanDiagnosis = {
        if ($script:busy) { return }
        & $script:SetBusy $true 'Reading the whole drive. This is the slow part.'
        $script:txtReport.Text = ''
        $script:lblDiagStatus.Text = 'Starting...'

        $progress = {
            param($seen)
            $script:lblDiagStatus.Text = ('Read {0:N0} files so far...' -f $seen)
            $script:form.Refresh()
            [System.Windows.Forms.Application]::DoEvents()
        }

        $snap = Get-SpaceSnapshot -Root "$($script:drive)\" -Depth 5 -Progress $progress

        $script:lblDiagStatus.Text = 'Writing the report...'
        $script:form.Refresh()
        [System.Windows.Forms.Application]::DoEvents()

        $script:txtReport.Text = Get-DiagnosticReport -Snapshot $snap
        $script:txtReport.SelectionStart  = 0
        $script:txtReport.SelectionLength = 0

        & $script:SetBusy $false ('Read {0:N0} files. Report ready.' -f $snap.Files)
    }

    # ---- move to another drive tab -----------------------------------------
    $hintMove = New-Object System.Windows.Forms.Label
    $hintMove.AutoSize    = $true
    $hintMove.MaximumSize = New-Object System.Drawing.Size(($script:winW - 60), 0)
    $hintMove.Margin      = New-Object System.Windows.Forms.Padding(0, 0, 0, 6)
    $hintMove.ForeColor   = [System.Drawing.Color]::FromArgb(70, 74, 80)
    $hintMove.Text        = 'A cache folder can live on the other drive while programs keep using the same C: path: a Windows junction points the old path at the new place. Do it once per folder and the cache grows over there from then on. The old folder is only removed after the copy has been checked.'
    $layoutMove.Controls.Add($hintMove, 0, 0)

    $script:btnScanMove = New-Object System.Windows.Forms.Button
    $script:btnScanMove.Text      = 'Find caches'
    $script:btnScanMove.Size      = New-Object System.Drawing.Size(140, 34)
    $script:btnScanMove.Margin    = New-Object System.Windows.Forms.Padding(0, 0, 8, 0)
    $script:btnScanMove.FlatStyle = 'System'
    $script:btnScanMove.Add_Click({ & $script:ScanMovables })
    $flowMove1.Controls.Add($script:btnScanMove)

    $lblTo = New-Object System.Windows.Forms.Label
    $lblTo.AutoSize = $true
    $lblTo.Margin   = New-Object System.Windows.Forms.Padding(0, 10, 8, 0)
    $lblTo.Text     = 'Move to:'
    $flowMove1.Controls.Add($lblTo)

    $script:cmbDrive = New-Object System.Windows.Forms.ComboBox
    $script:cmbDrive.DropDownStyle = 'DropDownList'
    $script:cmbDrive.Size          = New-Object System.Drawing.Size(120, 28)
    $script:cmbDrive.Margin        = New-Object System.Windows.Forms.Padding(0, 4, 8, 0)
    $flowMove1.Controls.Add($script:cmbDrive)

    $script:lblMoveStatus = New-Object System.Windows.Forms.Label
    $script:lblMoveStatus.AutoSize  = $true
    $script:lblMoveStatus.Margin    = New-Object System.Windows.Forms.Padding(0, 10, 0, 0)
    $script:lblMoveStatus.ForeColor = [System.Drawing.Color]::FromArgb(90, 94, 100)
    $script:lblMoveStatus.Text      = 'Press Find caches.'
    $flowMove1.Controls.Add($script:lblMoveStatus)

    $script:listMove = New-Object System.Windows.Forms.ListView
    $script:listMove.View          = 'Details'
    $script:listMove.CheckBoxes    = $true
    $script:listMove.FullRowSelect = $true
    $script:listMove.HideSelection = $false
    $script:listMove.HeaderStyle   = 'Nonclickable'
    $script:listMove.Dock          = 'Fill'
    $script:listMove.Margin        = New-Object System.Windows.Forms.Padding(0, 0, 0, 4)
    [void]$script:listMove.Columns.Add('Cache folder', 420)
    [void]$script:listMove.Columns.Add('Size', 85, [System.Windows.Forms.HorizontalAlignment]::Right)
    [void]$script:listMove.Columns.Add('Status', 340)
    $layoutMove.Controls.Add($script:listMove, 0, 2)

    $script:btnPickFolder = New-Object System.Windows.Forms.Button
    $script:btnPickFolder.Text      = 'Move an app or game folder...'
    $script:btnPickFolder.Size      = New-Object System.Drawing.Size(230, 34)
    $script:btnPickFolder.Margin    = New-Object System.Windows.Forms.Padding(0, 0, 8, 0)
    $script:btnPickFolder.FlatStyle = 'System'
    $script:btnPickFolder.Add_Click({
        if ($script:busy) { return }
        $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
        $dlg.Description       = 'Pick a folder on C: to move to the other drive. Close the program that uses it first.'
        $dlg.ShowNewFolderButton = $false
        try { $dlg.SelectedPath = ($script:drive + '\') } catch { }
        if ($dlg.ShowDialog() -ne [System.Windows.Forms.DialogResult]::OK) { return }

        $path = $dlg.SelectedPath
        $refusal = Test-MovePick -Path $path -Drive $script:drive
        if ($refusal) {
            [void][System.Windows.Forms.MessageBox]::Show($refusal, 'That folder cannot move')
            return
        }

        & $script:SetBusy $true 'Measuring that folder...'
        $bytes = [int64]0
        try { $bytes = [int64](Get-PathBytes -Path $path) } catch { }
        & $script:SetBusy $false ''

        $row = [pscustomobject]@{ Label = $path; Path = $path; Bytes = $bytes; IsLink = $false; Target = '' }
        $item = New-Object System.Windows.Forms.ListViewItem($path)
        [void]$item.SubItems.Add((Format-Size $bytes))
        [void]$item.SubItems.Add('You picked this')
        $item.Checked = $true
        $item.Tag     = $row
        [void]$script:listMove.Items.Add($item)
        $script:listMove.EnsureVisible($script:listMove.Items.Count - 1)

        $script:lblMoveStatus.Text = ('Added {0}. Close the program that uses it, then press Move ticked.' -f (Format-Size $bytes))
        $script:btnMoveNow.Enabled = ($script:cmbDrive.Items.Count -gt 0)
    })
    $flowMove2.Controls.Add($script:btnPickFolder)

    $script:btnFreebuff = New-Object System.Windows.Forms.Button
    $script:btnFreebuff.Text      = 'Find Freebuff install...'
    $script:btnFreebuff.Size      = New-Object System.Drawing.Size(205, 34)
    $script:btnFreebuff.Margin    = New-Object System.Windows.Forms.Padding(0, 0, 8, 0)
    $script:btnFreebuff.FlatStyle = 'System'
    $script:btnFreebuff.Add_Click({
        if ($script:busy) { return }
        $found = Find-FreebuffInstallFolder
        if (-not $found) {
            [void][System.Windows.Forms.MessageBox]::Show(
                ('Could not find Freebuff.exe in its usual per-user install folders under {0}. You can still use “Move an app or game folder...” and browse to the install folder.' -f (Join-Path $env:LOCALAPPDATA 'Programs')),
                'Freebuff install not found', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Information)
            return
        }
        foreach ($existing in $script:listMove.Items) {
            if ([string]::Equals([string]$existing.Tag.Path, [string]$found.Path, [System.StringComparison]::OrdinalIgnoreCase)) {
                $script:listMove.EnsureVisible($existing.Index)
                [void][System.Windows.Forms.MessageBox]::Show('Freebuff is already in the move list.', 'Already added')
                return
            }
        }
        $sourceDrive = ([string]$script:drive).TrimEnd(':')
        $refusal = Test-MovePick -Path $found.Path -Drive $sourceDrive
        if ($refusal) {
            [void][System.Windows.Forms.MessageBox]::Show($refusal, 'That folder cannot move')
            return
        }
        & $script:SetBusy $true 'Measuring the Freebuff installation...'
        $bytes = [int64]0
        try { if (-not $found.IsLink) { $bytes = [int64](Get-PathBytes -Path $found.Path) } } catch { }
        & $script:SetBusy $false ''

        $row = [pscustomobject]@{ Label = 'Freebuff Desktop installation'; Path = $found.Path; Bytes = $bytes; IsLink = $found.IsLink; Target = $found.Target; Kind = 'freebuff-install' }
        $item = New-Object System.Windows.Forms.ListViewItem($row.Label)
        [void]$item.SubItems.Add($(if ($found.IsLink) { '-' } else { Format-Size $bytes }))
        [void]$item.SubItems.Add($(if ($found.IsLink) { 'Already linked to ' + $found.Target } else { 'Close Freebuff before moving' }))
        $item.Checked = $true
        $item.Tag = $row
        [void]$script:listMove.Items.Add($item)
        $script:listMove.EnsureVisible($script:listMove.Items.Count - 1)
        $script:lblMoveStatus.Text = $(if ($found.IsLink) { 'Freebuff is already on another drive.' } else { 'Freebuff added. Close Freebuff before moving it.' })
        $script:btnMoveNow.Enabled = ($script:cmbDrive.Items.Count -gt 0)
    })
    $flowMove2.Controls.Add($script:btnFreebuff)

    $script:btnMoveNow = New-Object System.Windows.Forms.Button
    $script:btnMoveNow.Text      = 'Move ticked to the other drive'
    $script:btnMoveNow.Size      = New-Object System.Drawing.Size(250, 34)
    $script:btnMoveNow.Margin    = New-Object System.Windows.Forms.Padding(0, 0, 8, 0)
    $script:btnMoveNow.FlatStyle = 'Flat'
    $script:btnMoveNow.BackColor = [System.Drawing.Color]::FromArgb(22, 132, 76)
    $script:btnMoveNow.ForeColor = [System.Drawing.Color]::White
    $script:btnMoveNow.Font      = New-Object System.Drawing.Font('Segoe UI', 10, [System.Drawing.FontStyle]::Bold)
    $script:btnMoveNow.Enabled   = $false
    $script:btnMoveNow.Add_Click({ & $script:MoveSelected })
    $flowMove2.Controls.Add($script:btnMoveNow)

    $script:btnPutBack = New-Object System.Windows.Forms.Button
    $script:btnPutBack.Text      = 'Put ticked back on C:'
    $script:btnPutBack.Size      = New-Object System.Drawing.Size(190, 34)
    $script:btnPutBack.Margin    = New-Object System.Windows.Forms.Padding(0, 0, 8, 0)
    $script:btnPutBack.FlatStyle = 'System'
    $script:btnPutBack.Add_Click({ & $script:RestoreSelected })
    $flowMove2.Controls.Add($script:btnPutBack)

    $script:btnWeekly = New-Object System.Windows.Forms.Button
    $script:btnWeekly.Text      = 'Set up weekly clean'
    $script:btnWeekly.Size      = New-Object System.Drawing.Size(190, 34)
    $script:btnWeekly.Margin    = New-Object System.Windows.Forms.Padding(0, 0, 8, 0)
    $script:btnWeekly.FlatStyle = 'System'
    $script:btnWeekly.Add_Click({
        try {
            if (Test-WeeklyTask) {
                Remove-WeeklyTask
                $script:btnWeekly.Text = 'Set up weekly clean'
                [void][System.Windows.Forms.MessageBox]::Show('The weekly clean is off.', 'Weekly clean')
            } else {
                Set-WeeklyTask
                $script:btnWeekly.Text = 'Remove weekly clean'
                [void][System.Windows.Forms.MessageBox]::Show("The weekly clean is on: every Sunday at 03:00 it empties the safe categories in the background with no window.`n`nTurn it off any time with this same button.", 'Weekly clean')
            }
        } catch {
            [void][System.Windows.Forms.MessageBox]::Show(('Windows would not let me change the scheduled task: {0}' -f $_.Exception.Message), 'Weekly clean')
        }
    })
    $flowMove2.Controls.Add($script:btnWeekly)

    $script:ScanMovables = {
        if ($script:busy) { return }
        $specialRows = @()
        foreach ($queued in $script:listMove.Items) {
            if ($queued.Tag -and $queued.Tag.Kind -eq 'freebuff-install') { $specialRows += $queued.Tag }
        }
        & $script:SetBusy $true 'Looking for cache folders...'
        $script:listMove.Items.Clear()
        $rows = @(Get-MovableCaches)
        foreach ($r in $rows) {
            $item = New-Object System.Windows.Forms.ListViewItem($r.Label)
            if ($r.IsLink) {
                [void]$item.SubItems.Add('-')
                [void]$item.SubItems.Add(('Already on {0}' -f $r.Target))
                $item.ForeColor = [System.Drawing.Color]::FromArgb(120, 124, 130)
            } else {
                [void]$item.SubItems.Add((Format-Size $r.Bytes))
                [void]$item.SubItems.Add('On this drive')
                $item.Checked = ($r.Bytes -gt 200MB)
            }
            $item.Tag = $r
            [void]$script:listMove.Items.Add($item)
        }
        foreach ($special in $specialRows) {
            $state = Get-LinkState -Path ([string]$special.Path)
            $special.IsLink = [bool]($state -and $state.IsLink)
            $special.Target = if ($special.IsLink) { [string]$state.Target } else { '' }
            $item = New-Object System.Windows.Forms.ListViewItem([string]$special.Label)
            [void]$item.SubItems.Add($(if ($special.IsLink) { '-' } else { Format-Size ([int64]$special.Bytes) }))
            [void]$item.SubItems.Add($(if ($special.IsLink) { 'Already linked to ' + $special.Target } else { 'Close Freebuff before moving' }))
            $item.Checked = $true
            $item.Tag = $special
            [void]$script:listMove.Items.Add($item)
        }
        & $script:SetBusy $false ('Found {0} cache folders. Tick what to move.' -f $rows.Count)
        $script:btnMoveNow.Enabled = ($script:cmbDrive.Items.Count -gt 0)
    }

    $script:MoveSelected = {
        if ($script:busy) { return }
        $drive = ''
        if ($script:cmbDrive.SelectedItem) { $drive = [string]$script:cmbDrive.SelectedItem }
        if (-not $drive) {
            [void][System.Windows.Forms.MessageBox]::Show('Pick the drive to move them to first.', 'No drive chosen')
            return
        }

        $picked = @()
        foreach ($item in $script:listMove.Items) {
            if (-not $item.Checked) { continue }
            if ($item.Tag.IsLink) { continue }
            $picked += $item
        }
        if ($picked.Count -eq 0) {
            [void][System.Windows.Forms.MessageBox]::Show('Tick at least one cache folder first.', 'Nothing ticked')
            return
        }

        $total = [int64]0
        $lines = New-Object System.Collections.Generic.List[string]
        foreach ($item in $picked) {
            $total += [int64]$item.Tag.Bytes
            [void]$lines.Add(('   - {0}   ({1})' -f $item.Tag.Path, (Format-Size $item.Tag.Bytes)))
        }

        $appWarning = ''
        if (@($picked | Where-Object { $_.Tag.Kind -eq 'freebuff-install' }).Count -gt 0) {
            $appWarning = "`n`nFreebuff note: quit Freebuff first. Its old install path will become a junction to the new drive. Keep that drive connected; the app's updater or uninstaller may not support a relocated install."
        }
        $msg = "This copies these folders to $drive, checks the copy, then replaces each old folder with a link:`n`n" + ($lines -join "`n") +
               "`n`nTotal: " + (Format-Size $total) +
               "`n`nClose programs that use these folders first so no file is locked. Continue?" + $appWarning
        $answer = [System.Windows.Forms.MessageBox]::Show(
            $msg, 'Move to another drive',
            [System.Windows.Forms.MessageBoxButtons]::YesNo,
            [System.Windows.Forms.MessageBoxIcon]::Question,
            [System.Windows.Forms.MessageBoxDefaultButton]::Button2)
        if ($answer -ne [System.Windows.Forms.DialogResult]::Yes) { return }

        & $script:SetBusy $true 'Moving...'
        $results = New-Object System.Collections.Generic.List[string]
        foreach ($item in $picked) {
            $source = [string]$item.Tag.Path
            $target = Get-MirrorPath -Drive $drive -Source $source
            $script:lblMoveStatus.Text = ('Moving {0}' -f $source)
            $script:form.Refresh()
            [System.Windows.Forms.Application]::DoEvents()
            try {
                $res = Move-FolderWithLink -Source $source -Target $target -Status {
                    param($m)
                    $script:lblMoveStatus.Text = $m
                    $script:form.Refresh()
                    [System.Windows.Forms.Application]::DoEvents()
                }
            } catch {
                $res = [pscustomobject]@{ Ok = $false; Message = $_.Exception.Message }
            }
            if ($res.Ok) {
                if ($item.Tag.Kind -eq 'freebuff-install') {
                    $item.Tag.IsLink = $true
                    $item.Tag.Target = $target
                    $item.SubItems[2].Text = 'Already linked to ' + $target
                }
                [void]$results.Add("OK    $source  ->  $target")
            } else { [void]$results.Add("FAIL  $source`n      $($res.Message)") }
        }

        & $script:UpdateHeader
        & $script:SetBusy $false 'Finished.'
        & $script:ScanMovables
        [void][System.Windows.Forms.MessageBox]::Show(($results -join "`n`n"), 'Move results', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Information)
    }

    $script:RestoreSelected = {
        if ($script:busy) { return }
        $picked = @()
        foreach ($item in $script:listMove.Items) {
            if ($item.Checked -and $item.Tag.IsLink) { $picked += $item }
        }
        if ($picked.Count -eq 0) {
            [void][System.Windows.Forms.MessageBox]::Show('Tick the rows marked as already on another drive.', 'Nothing to put back')
            return
        }

        $lines = New-Object System.Collections.Generic.List[string]
        foreach ($item in $picked) { [void]$lines.Add('   - ' + [string]$item.Tag.Path) }
        $answer = [System.Windows.Forms.MessageBox]::Show(
            ("This copies these caches back to this drive and removes the links:`n`n" + ($lines -join "`n") + "`n`nContinue?"),
            'Put back on this drive',
            [System.Windows.Forms.MessageBoxButtons]::YesNo,
            [System.Windows.Forms.MessageBoxIcon]::Question,
            [System.Windows.Forms.MessageBoxDefaultButton]::Button2)
        if ($answer -ne [System.Windows.Forms.DialogResult]::Yes) { return }

        & $script:SetBusy $true 'Copying back...'
        $results = New-Object System.Collections.Generic.List[string]
        foreach ($item in $picked) {
            $source = [string]$item.Tag.Path
            $script:lblMoveStatus.Text = ('Copying back {0}' -f $source)
            $script:form.Refresh()
            [System.Windows.Forms.Application]::DoEvents()
            try {
                $res = Restore-FolderFromLink -Source $source -Status {
                    param($m)
                    $script:lblMoveStatus.Text = $m
                    $script:form.Refresh()
                    [System.Windows.Forms.Application]::DoEvents()
                }
            } catch {
                $res = [pscustomobject]@{ Ok = $false; Message = $_.Exception.Message }
            }
            if ($res.Ok) { [void]$results.Add("OK    $source") }
            else { [void]$results.Add("FAIL  $source`n      $($res.Message)") }
        }

        & $script:UpdateHeader
        & $script:SetBusy $false 'Finished.'
        & $script:ScanMovables
        [void][System.Windows.Forms.MessageBox]::Show(($results -join "`n`n"), 'Put back results', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Information)
    }

    # ---- autopilot tab -----------------------------------------------------
    $hintAuto = New-Object System.Windows.Forms.Label
    $hintAuto.AutoSize    = $true
    $hintAuto.MaximumSize = New-Object System.Drawing.Size(($script:winW - 60), 0)
    $hintAuto.Margin      = New-Object System.Windows.Forms.Padding(0, 0, 0, 6)
    $hintAuto.ForeColor   = [System.Drawing.Color]::FromArgb(70, 74, 80)
    $hintAuto.Text        = 'Autopilot checks every 2 hours and when you sign in. Any known cache that has grown past the size you set goes to the other drive straight away, and the junction means it stays there however many times the program rebuilds it. Only when C: also drops below your free-space line does it clean the safe categories. It never touches the Careful categories or anything unknown, and every run is written to the log below.'
    $layoutAuto.Controls.Add($hintAuto, 0, 0)

    $script:btnAuto = New-Object System.Windows.Forms.Button
    $script:btnAuto.Text      = 'Turn on autopilot'
    $script:btnAuto.Size      = New-Object System.Drawing.Size(190, 34)
    $script:btnAuto.Margin    = New-Object System.Windows.Forms.Padding(0, 0, 8, 0)
    $script:btnAuto.FlatStyle = 'Flat'
    $script:btnAuto.BackColor = [System.Drawing.Color]::FromArgb(22, 132, 76)
    $script:btnAuto.ForeColor = [System.Drawing.Color]::White
    $script:btnAuto.Font      = New-Object System.Drawing.Font('Segoe UI', 10, [System.Drawing.FontStyle]::Bold)
    $flowAuto1.Controls.Add($script:btnAuto)

    $lblKeep = New-Object System.Windows.Forms.Label
    $lblKeep.AutoSize = $true
    $lblKeep.Margin   = New-Object System.Windows.Forms.Padding(0, 10, 8, 0)
    $lblKeep.Text     = 'keep at least'
    $flowAuto1.Controls.Add($lblKeep)

    $script:numKeep = New-Object System.Windows.Forms.NumericUpDown
    $script:numKeep.Minimum = 3
    $script:numKeep.Maximum = 100
    $script:numKeep.Value   = 15
    $script:numKeep.Size    = New-Object System.Drawing.Size(70, 28)
    $script:numKeep.Margin  = New-Object System.Windows.Forms.Padding(0, 4, 8, 0)
    $flowAuto1.Controls.Add($script:numKeep)

    $lblGb = New-Object System.Windows.Forms.Label
    $lblGb.AutoSize = $true
    $lblGb.Margin   = New-Object System.Windows.Forms.Padding(0, 10, 8, 0)
    $lblGb.Text     = 'GB free; move big caches to'
    $flowAuto1.Controls.Add($lblGb)

    $script:cmbAutoDrive = New-Object System.Windows.Forms.ComboBox
    $script:cmbAutoDrive.DropDownStyle = 'DropDownList'
    $script:cmbAutoDrive.Size          = New-Object System.Drawing.Size(120, 28)
    $script:cmbAutoDrive.Margin        = New-Object System.Windows.Forms.Padding(0, 4, 8, 0)
    $flowAuto1.Controls.Add($script:cmbAutoDrive)

    $lblMoveOver = New-Object System.Windows.Forms.Label
    $lblMoveOver.AutoSize = $true
    $lblMoveOver.Margin   = New-Object System.Windows.Forms.Padding(0, 10, 8, 0)
    $lblMoveOver.Text     = 'and move any cache over'
    $flowAuto1.Controls.Add($lblMoveOver)

    $script:numAutoMove = New-Object System.Windows.Forms.NumericUpDown
    $script:numAutoMove.Minimum = 0
    $script:numAutoMove.Maximum = 50
    $script:numAutoMove.Value   = 1
    $script:numAutoMove.Size    = New-Object System.Drawing.Size(70, 28)
    $script:numAutoMove.Margin  = New-Object System.Windows.Forms.Padding(0, 4, 8, 0)
    $flowAuto1.Controls.Add($script:numAutoMove)

    $lblMoveOver2 = New-Object System.Windows.Forms.Label
    $lblMoveOver2.AutoSize = $true
    $lblMoveOver2.Margin   = New-Object System.Windows.Forms.Padding(0, 10, 0, 0)
    $lblMoveOver2.Text     = 'GB as soon as it builds (0 = never)'
    $flowAuto1.Controls.Add($lblMoveOver2)

    $script:txtAuto = New-Object System.Windows.Forms.TextBox
    $script:txtAuto.Multiline   = $true
    $script:txtAuto.ReadOnly    = $true
    $script:txtAuto.WordWrap    = $false
    $script:txtAuto.ScrollBars  = 'Both'
    $script:txtAuto.Font        = New-Object System.Drawing.Font('Consolas', 9)
    $script:txtAuto.Dock        = 'Fill'
    $script:txtAuto.Margin      = New-Object System.Windows.Forms.Padding(0, 0, 0, 4)
    $script:txtAuto.BackColor   = [System.Drawing.Color]::White
    $script:txtAuto.BorderStyle = 'FixedSingle'
    $layoutAuto.Controls.Add($script:txtAuto, 0, 2)

    $script:btnAutoNow = New-Object System.Windows.Forms.Button
    $script:btnAutoNow.Text      = 'Run it now'
    $script:btnAutoNow.Size      = New-Object System.Drawing.Size(150, 34)
    $script:btnAutoNow.Margin    = New-Object System.Windows.Forms.Padding(0, 0, 8, 0)
    $script:btnAutoNow.FlatStyle = 'System'
    $script:btnAutoNow.Add_Click({ & $script:RunAutoNow })
    $flowAuto2.Controls.Add($script:btnAutoNow)

    $script:btnAutoLog = New-Object System.Windows.Forms.Button
    $script:btnAutoLog.Text      = 'Refresh'
    $script:btnAutoLog.Size      = New-Object System.Drawing.Size(110, 34)
    $script:btnAutoLog.Margin    = New-Object System.Windows.Forms.Padding(0, 0, 8, 0)
    $script:btnAutoLog.FlatStyle = 'System'
    $script:btnAutoLog.Add_Click({ & $script:RefreshAutoLog })
    $flowAuto2.Controls.Add($script:btnAutoLog)

    $script:lblAutoStatus = New-Object System.Windows.Forms.Label
    $script:lblAutoStatus.AutoSize  = $true
    $script:lblAutoStatus.Margin    = New-Object System.Windows.Forms.Padding(0, 10, 0, 0)
    $script:lblAutoStatus.ForeColor = [System.Drawing.Color]::FromArgb(90, 94, 100)
    $script:lblAutoStatus.Text      = ''
    $flowAuto2.Controls.Add($script:lblAutoStatus)

    $script:loadingAuto = $true

    $script:SaveAutoSettings = {
        if ($script:loadingAuto) { return }
        $drive = ''
        if ($script:cmbAutoDrive.SelectedItem) { $drive = [string]$script:cmbAutoDrive.SelectedItem }
        Save-Settings ([pscustomobject]@{
            ThresholdGB = [int]$script:numKeep.Value
            MoveDrive   = $drive
            AutoMoveGB  = [int]$script:numAutoMove.Value
            Autopilot   = (Test-AutopilotTask)
        })
    }

    $script:RefreshAutoLog = {
        $sb = New-Object System.Text.StringBuilder
        if (Test-AutopilotTask) {
            [void]$sb.AppendLine('Autopilot: ON  (checks every 2 hours and when you sign in)')
        } else {
            [void]$sb.AppendLine('Autopilot: OFF  (nothing runs on its own unless you press a button)')
        }
        [void]$sb.AppendLine(('Keeps at least {0} GB free on {1}.  Trend: {2}' -f $script:numKeep.Value, $script:drive, (Get-FreeTrend)))
        [void]$sb.AppendLine()

        $records = @(Get-RunRecords -Max 12)
        if ($records.Count -eq 0) {
            [void]$sb.AppendLine('No runs recorded yet. Press Run it now once to create the first entry.')
        } else {
            [void]$sb.AppendLine('Recent runs (oldest first):')
            foreach ($r in $records) {
                [void]$sb.AppendLine(('  {0}   free {1} -> {2}   cleaned {3}   moved {4}' -f $r.When, (Format-Size ([double]$r.FreeBefore)), (Format-Size ([double]$r.FreeAfter)), (Format-Size ([double]$r.Freed)), $r.Moved))
            }
        }
        $script:txtAuto.Text = $sb.ToString()
    }

    $script:RunAutoNow = {
        if ($script:busy) { return }
        & $script:SaveAutoSettings
        & $script:SetBusy $true 'Running the autopilot once...'
        try {
            $run = Invoke-Autopilot
            $script:lblAutoStatus.Text = ('Cleaned {0}; free now {1}.' -f (Format-Size $run.Freed), (Format-Size $run.FreeAfter))
        } catch {
            $script:lblAutoStatus.Text = ('It stopped: {0}' -f $_.Exception.Message)
        }
        & $script:UpdateHeader
        & $script:SetBusy $false $script:lblAutoStatus.Text
        & $script:RefreshAutoLog
    }

    $script:btnAuto.Add_Click({
        try {
            if (Test-AutopilotTask) {
                Remove-AutopilotTask
                $script:btnAuto.Text = 'Turn on autopilot'
                $script:lblAutoStatus.Text = 'Autopilot is off.'
            } else {
                Set-AutopilotTask
                $script:btnAuto.Text = 'Turn off autopilot'
                $script:lblAutoStatus.Text = 'Autopilot is on: every 2 hours and at sign-in.'
            }
            & $script:SaveAutoSettings
            & $script:RefreshAutoLog
        } catch {
            [void][System.Windows.Forms.MessageBox]::Show(('Windows would not let me change the scheduled task: {0}' -f $_.Exception.Message), 'Autopilot')
        }
    })

    $script:numKeep.Add_ValueChanged({ & $script:SaveAutoSettings })
    $script:numAutoMove.Add_ValueChanged({ & $script:SaveAutoSettings })
    $script:cmbAutoDrive.Add_SelectedIndexChanged({ & $script:SaveAutoSettings })

    # ---- bottom status bar -------------------------------------------------
    $script:lblStatus = New-Object System.Windows.Forms.Label
    $script:lblStatus.AutoSize  = $false
    $script:lblStatus.Size      = New-Object System.Drawing.Size(($script:winW - 32), 22)
    $script:lblStatus.Location  = New-Object System.Drawing.Point(16, ($script:winH - 64))
    $script:lblStatus.Anchor    = 'Bottom,Left,Right'
    $script:lblStatus.ForeColor = [System.Drawing.Color]::FromArgb(90, 94, 100)
    $script:lblStatus.Text      = 'Ready.'
    $script:form.Controls.Add($script:lblStatus)

    $lblFooter = New-Object System.Windows.Forms.Label
    $lblFooter.AutoSize  = $false
    $lblFooter.Size      = New-Object System.Drawing.Size(($script:winW - 32), 20)
    $lblFooter.Location  = New-Object System.Drawing.Point(16, ($script:winH - 40))
    $lblFooter.Anchor    = 'Bottom,Left,Right'
    $lblFooter.ForeColor = [System.Drawing.Color]::FromArgb(150, 154, 160)
    $lblFooter.Text      = 'CleanMyPC only deletes inside the folders listed in the Clean up tab. Files in use are skipped automatically.'
    $script:form.Controls.Add($lblFooter)

    # ---- category logic ----------------------------------------------------
    $script:ScanCategories = {
        if ($script:busy) { return }
        & $script:SetBusy $true 'Measuring what can be cleaned...'
        $total = [int64]0
        foreach ($item in $script:listTargets.Items) {
            $t = $item.Tag
            $script:lblStatus.Text = "Measuring: $($t.Name)"
            $script:form.Refresh()
            [System.Windows.Forms.Application]::DoEvents()
            $bytes = Get-TargetBytes -Target $t
            $script:sizes[$t.Id] = $bytes
            $item.SubItems[2].Text = Format-Size $bytes
            $total += $bytes
        }
        & $script:SetBusy $false ('Found {0} that can be cleaned. Tick what you want removed.' -f (Format-Size $total))
        & $script:UpdateSelection
    }

    $script:CleanSelected = {
        if ($script:busy) { return }

        $selected = @()
        foreach ($item in $script:listTargets.Items) { if ($item.Checked) { $selected += $item } }
        if ($selected.Count -eq 0) {
            [void][System.Windows.Forms.MessageBox]::Show('Tick at least one category first.', 'Nothing selected')
            return
        }

        $total = [int64]0
        $lines = New-Object System.Collections.Generic.List[string]
        foreach ($item in $selected) {
            $bytes = 0
            if ($script:sizes.ContainsKey($item.Tag.Id)) { $bytes = [int64]$script:sizes[$item.Tag.Id] }
            $total += $bytes
            [void]$lines.Add(('   - {0}   ({1})' -f $item.Text, (Format-Size $bytes)))
        }

        $msg = "This permanently deletes:`n`n" + ($lines -join "`n") +
               "`n`nTotal: " + (Format-Size $total) +
               "`n`nAnything Windows is using right now is skipped. Continue?"
        $answer = [System.Windows.Forms.MessageBox]::Show(
            $msg, 'Clean up',
            [System.Windows.Forms.MessageBoxButtons]::YesNo,
            [System.Windows.Forms.MessageBoxIcon]::Question,
            [System.Windows.Forms.MessageBoxDefaultButton]::Button2)
        if ($answer -ne [System.Windows.Forms.DialogResult]::Yes) { return }

        $freeBefore = (Get-DriveInfo -Drive $script:drive).Free
        & $script:SetBusy $true 'Cleaning...'

        $freed = [int64]0
        foreach ($item in $selected) {
            $t = $item.Tag
            $script:lblStatus.Text = "Cleaning: $($t.Name)"
            $script:form.Refresh()
            [System.Windows.Forms.Application]::DoEvents()
            $result = Remove-Target -Target $t
            $freed += [int64]$result.Freed
            $script:sizes[$t.Id] = [int64]$result.After
            $item.SubItems[2].Text = Format-Size $result.After
        }

        & $script:UpdateHeader
        & $script:SetBusy $false ('Done. Freed {0}.' -f (Format-Size $freed))
        & $script:UpdateSelection

        $freeAfter = (Get-DriveInfo -Drive $script:drive).Free
        $grown = $freeAfter - $freeBefore
        $detail = if ($grown -gt 0) {
            ('Windows now reports {0} more free space.' -f (Format-Size $grown))
        } else {
            ('Free space on {0} is now {1}.' -f $script:drive, (Format-Size $freeAfter))
        }

        [void][System.Windows.Forms.MessageBox]::Show(
            ('Freed {0}.`n`n{1}' -f (Format-Size $freed), $detail),
            'Clean up finished',
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Information)
    }

    $script:ScanBigFiles = {
        if ($script:busy) { return }
        & $script:SetBusy $true 'Scanning the whole drive for large files. This can take a few minutes.'
        $script:listFiles.Items.Clear()
        $script:safeFiles = @()
        $script:btnRemoveSafe.Enabled = $false
        $script:lblFileStatus.Text = 'Scanning...'
        $script:lblFileNote.Text   = ''

        $progress = {
            param($seen)
            $script:lblFileStatus.Text = "Scanned $seen files so far..."
            $script:form.Refresh()
            [System.Windows.Forms.Application]::DoEvents()
        }

        $root = "$($script:drive)\"
        $info = Get-TreeInfo -Root $root -MinFileBytes 200MB -Progress $progress

        $big = @($info.Big | Where-Object {
            $_.Path -notlike '*\WinSxS\*' -and
            $_.Path -notlike '*\System Volume Information\*' -and
            $_.Path -notlike '*\$Recycle.Bin\*' -and
            $_.Path -notlike '*\hiberfil.sys' -and
            $_.Path -notlike '*\pagefile.sys' -and
            $_.Path -notlike '*\swapfile.sys'
        } | Sort-Object Bytes -Descending | Select-Object -First 100)

        $sum     = [int64]0
        $safeSum = [int64]0
        foreach ($f in $big) {
            $sum += [int64]$f.Bytes
            $verdict = Get-FileVerdict -Path $f.Path
            if ($verdict.Safe) { $safeSum += [int64]$f.Bytes }
            $line = New-Object System.Windows.Forms.ListViewItem($f.Path)
            [void]$line.SubItems.Add((Format-Size $f.Bytes))
            [void]$line.SubItems.Add($f.Modified.ToString('yyyy-MM-dd'))
            [void]$line.SubItems.Add($verdict.Text)
            if ($verdict.Safe) {
                $line.ForeColor = [System.Drawing.Color]::FromArgb(20, 110, 60)
                $script:safeFiles += [pscustomobject]@{ Path = $f.Path; Bytes = [int64]$f.Bytes }
            } else {
                $line.ForeColor = [System.Drawing.Color]::FromArgb(120, 124, 130)
            }
            $line.Tag = $f.Path
            [void]$script:listFiles.Items.Add($line)
        }

        $script:lblFileStatus.Text = ('{0} big files, {1} in total. Green rows are leftovers you can delete: {2}.' -f $big.Count, (Format-Size $sum), (Format-Size $safeSum))

        $note = 'Green = a cache, log or download that the owning program rebuilds. Grey = part of an installed program or Windows, so uninstall it or use Windows own tools instead.'
        $managed = @()
        foreach ($name in @('hiberfil.sys', 'pagefile.sys', 'swapfile.sys')) {
            $file = Get-Item -LiteralPath (Join-Path $root $name) -Force -ErrorAction SilentlyContinue
            if ($file) { $managed += ('{0} ({1})' -f $name, (Format-Size ([double]$file.Length))) }
        }
        if ($managed.Count -gt 0) {
            $note += "`nWindows also keeps $($managed -join ', ') at the root of the drive. Those are managed by Windows and are never touched here."
        }
        $script:lblFileNote.Text = $note

        & $script:SetBusy $false ('Scan finished. {0} big files found.' -f $big.Count)
        $script:btnRemoveSafe.Enabled = ($script:safeFiles.Count -gt 0)
    }

    $script:RemoveSafeFiles = {
        if ($script:busy) { return }
        if ($script:safeFiles.Count -eq 0) {
            [void][System.Windows.Forms.MessageBox]::Show('Nothing in this list is safe to delete. The grey rows belong to installed programs or Windows.', 'Nothing to remove')
            return
        }

        $total = [int64]0
        $lines = New-Object System.Collections.Generic.List[string]
        foreach ($s in $script:safeFiles) {
            $total += [int64]$s.Bytes
            [void]$lines.Add(('   - {0}   ({1})' -f $s.Path, (Format-Size $s.Bytes)))
        }

        $msg = "This deletes these leftover files for good:`n`n" + ($lines -join "`n") +
               "`n`nTotal: " + (Format-Size $total) +
               "`n`nThe programs that own them rebuild them when needed. Continue?"
        $answer = [System.Windows.Forms.MessageBox]::Show(
            $msg, 'Remove safe leftovers',
            [System.Windows.Forms.MessageBoxButtons]::YesNo,
            [System.Windows.Forms.MessageBoxIcon]::Question,
            [System.Windows.Forms.MessageBoxDefaultButton]::Button2)
        if ($answer -ne [System.Windows.Forms.DialogResult]::Yes) { return }

        & $script:SetBusy $true 'Removing leftovers...'
        $freed = [int64]0
        $stillThere = @()
        foreach ($s in $script:safeFiles) {
            $script:lblFileStatus.Text = ('Removing {0}' -f $s.Path)
            $script:form.Refresh()
            [System.Windows.Forms.Application]::DoEvents()
            Remove-Item -LiteralPath $s.Path -Force -ErrorAction SilentlyContinue
            if (Test-Path -LiteralPath $s.Path) {
                $stillThere += $s
            } else {
                $freed += [int64]$s.Bytes
            }
        }
        $script:safeFiles = @($stillThere)

        $keep = @{}
        foreach ($s in $script:safeFiles) { $keep[$s.Path] = $true }
        foreach ($item in @($script:listFiles.Items)) {
            $tag = [string]$item.Tag
            if ($keep.ContainsKey($tag)) {
                $item.SubItems[3].Text = 'No - in use or needs admin'
                $item.ForeColor = [System.Drawing.Color]::FromArgb(176, 96, 0)
            } else {
                $script:listFiles.Items.Remove($item)
            }
        }

        & $script:UpdateHeader
        & $script:SetBusy $false ('Removed leftovers. Freed {0}.' -f (Format-Size $freed))
        $script:btnRemoveSafe.Enabled = ($script:safeFiles.Count -gt 0)
        [void][System.Windows.Forms.MessageBox]::Show(
            ('Freed {0}.`n`nIf the drive still fills up, run the Why is it full? check to see what else is big.' -f (Format-Size $freed)),
            'Done',
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Information)
    }

    # ---- populate and show -------------------------------------------------
    foreach ($t in $script:targets) {
        $item = New-Object System.Windows.Forms.ListViewItem($t.Name)
        [void]$item.SubItems.Add($t.What)
        [void]$item.SubItems.Add('-')
        $safety = $t.Risk
        if ($t.NeedsAdmin) { $safety += ' - admin' }
        [void]$item.SubItems.Add($safety)
        if ($t.Risk -ne 'Safe') { $item.ForeColor = [System.Drawing.Color]::FromArgb(176, 96, 0) }
        $item.Tag     = $t
        $item.Checked = ($t.Risk -eq 'Safe')
        [void]$script:listTargets.Items.Add($item)
    }

    $btnElevate.Visible = -not $script:isAdmin
    if (-not $script:isAdmin) {
        $script:lblAdmin.Text = 'Not running as administrator, so the bold system caches may be skipped.'
    }

    $script:moveDrives = @()
    foreach ($d in @([System.IO.DriveInfo]::GetDrives())) {
        if (-not $d.IsReady) { continue }
        if ($d.DriveType -ne [System.IO.DriveType]::Fixed -and $d.DriveType -ne [System.IO.DriveType]::Removable) { continue }
        $letter = $d.Name.TrimEnd([System.IO.Path]::DirectorySeparatorChar)
        if ($letter -eq $script:drive) { continue }
        if ($d.AvailableFreeSpace -lt 1GB) { continue }
        $script:moveDrives += $letter
        [void]$script:cmbDrive.Items.Add($letter)
    }
    if ($script:cmbDrive.Items.Count -gt 0) {
        $script:cmbDrive.SelectedIndex = 0
    } else {
        $script:lblMoveStatus.Text = 'No other drive found.'
    }
    if (Test-WeeklyTask) { $script:btnWeekly.Text = 'Remove weekly clean' }

    $autoSettings = Read-Settings
    foreach ($d in $script:moveDrives) { [void]$script:cmbAutoDrive.Items.Add($d) }
    $script:numKeep.Value = [decimal][Math]::Min(100, [Math]::Max(3, [int]$autoSettings.ThresholdGB))
    $script:numAutoMove.Value = [decimal][Math]::Min(50, [Math]::Max(0, [int]$autoSettings.AutoMoveGB))
    if ($autoSettings.MoveDrive -and $script:cmbAutoDrive.Items.Contains($autoSettings.MoveDrive)) {
        $script:cmbAutoDrive.SelectedItem = $autoSettings.MoveDrive
    } elseif ($script:cmbAutoDrive.Items.Count -gt 0) {
        $script:cmbAutoDrive.SelectedIndex = 0
    }
    $script:loadingAuto = $false
    if (Test-AutopilotTask) { $script:btnAuto.Text = 'Turn off autopilot' }
    & $script:RefreshAutoLog

    & $script:UpdateHeader
    & $script:UpdateSelection

    $script:form.Add_Shown({ & $script:ScanCategories })
    [void]$script:form.ShowDialog()
}
catch {
    $log = Join-Path $env:TEMP 'CleanMyPC-error.log'
    try {
        ((($_ | Out-String) + $_.ScriptStackTrace)) | Set-Content -LiteralPath $log -Encoding UTF8
    } catch { }

    try {
        [void][System.Windows.Forms.MessageBox]::Show(
            ("CleanMyPC hit an error and has to close.`n`n{0}`n`nDetails were saved to:`n{1}" -f $_.Exception.Message, $log),
            'CleanMyPC')
    } catch {
        Write-Output ('CleanMyPC failed: {0}' -f $_.Exception.Message)
    }
    exit 1
}

exit 0
