# Resolve Windows shortcuts and cache icons from installed files.
$ErrorActionPreference = 'SilentlyContinue'
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
Add-Type -AssemblyName System.Drawing
$cache = $env:ZERON_OPEN_IN_ICON_CACHE
if (-not $cache) { $cache = Join-Path ([IO.Path]::GetTempPath()) 'zeron-open-in-icons' }
$cache = [IO.Path]::GetFullPath($cache)
New-Item -ItemType Directory -Path $cache -Force | Out-Null

function Save-AppIcon($source) {
    if (-not $source -or -not (Test-Path -LiteralPath $source -PathType Leaf)) { return }
    $info = Get-Item -LiteralPath $source
    $key = "$($info.FullName.ToLowerInvariant())|$($info.Length)|$($info.LastWriteTimeUtc.Ticks)"
    $isIco = $info.Extension -ieq '.ico'
    if ($isIco) { $key = "ico-bitmap|$key" }
    $hash = [System.Security.Cryptography.SHA256]::Create()
    try { $bytes = $hash.ComputeHash([Text.Encoding]::UTF8.GetBytes($key)) } finally { $hash.Dispose() }
    $file = Join-Path $cache (([BitConverter]::ToString($bytes) -replace '-', '').ToLowerInvariant() + '.png')
    if (-not (Test-Path -LiteralPath $file)) {
        try {
            $bitmap = if ($isIco) {
                # Windows PowerShell's Icon.ToBitmap can corrupt PNG frames embedded in ICO files.
                [System.Drawing.Bitmap]::new($info.FullName)
            } else {
                $icon = [System.Drawing.Icon]::ExtractAssociatedIcon($info.FullName)
                if ($icon) {
                    try { $icon.ToBitmap() } finally { $icon.Dispose() }
                }
            }
            if ($bitmap) {
                try { $bitmap.Save($file, [System.Drawing.Imaging.ImageFormat]::Png) } finally { $bitmap.Dispose() }
            }
        } catch { }
    }
    if (Test-Path -LiteralPath $file -PathType Leaf) { $file }
}

function Read-Target($name, $target, $iconSource) {
    if (-not $target -or [IO.Path]::GetExtension($target) -ine '.exe' -or -not (Test-Path -LiteralPath $target -PathType Leaf)) { return }
    $key = $target.ToLowerInvariant()
    if ($seen.ContainsKey($key)) { return }
    $seen[$key] = $true
    $icon = Save-AppIcon $iconSource
    if (-not $icon) { $icon = Save-AppIcon $target }
    @{ name = $name; path = $target; icon = $icon }
}

$shell = New-Object -ComObject WScript.Shell
$roots = @([Environment]::GetFolderPath('Programs'), [Environment]::GetFolderPath('CommonPrograms')) | Where-Object { $_ -and (Test-Path -LiteralPath $_) }
$seen = @{}
$results = @(Read-Target 'File Explorer' (Join-Path $env:WINDIR 'explorer.exe') $null)
$shortcuts = @(foreach ($root in $roots) {
    foreach ($item in Get-ChildItem -LiteralPath $root -Filter '*.lnk' -Recurse -File) {
        $name = $item.BaseName
        if ($name -match '(?i)\b(uninstall|unins|setup|installer|update|repair|documentation|help|readme)\b') { continue }
        $link = $shell.CreateShortcut($item.FullName)
        $target = [Environment]::ExpandEnvironmentVariables($link.TargetPath)
        $iconLocation = ([string]$link.IconLocation -replace ',[-+]?\d+\s*$', '').Trim('" ')
        $iconSource = [Environment]::ExpandEnvironmentVariables($iconLocation)
        # The WSL MSI's advertised shortcut exposes an icon file as TargetPath.
        # Keep wsl.exe as the launcher so it accepts --cd.
        if ($name -ieq 'WSL' -and [IO.Path]::GetExtension($target) -ieq '.ico') {
            $iconSource = $target
            $target = Join-Path $env:WINDIR 'System32\wsl.exe'
        }
        Read-Target $name $target $iconSource
    }
})
$results += $shortcuts
$commands = [ordered]@{
    'Cursor' = 'cursor.exe'
    'VS Code' = 'code.exe'
    'VS Code Insiders' = 'code-insiders.exe'
    'Windsurf' = 'windsurf.exe'
    'Antigravity' = 'antigravity.exe'
    'Windows Terminal' = 'wt.exe'
    'Git Bash' = 'git-bash.exe'
    'WSL' = 'wsl.exe'
}
foreach ($name in $commands.Keys) {
    $command = Get-Command $commands[$name] -CommandType Application | Select-Object -First 1
    if ($command) {
        $iconSource = $null
        if ($name -eq 'Windows Terminal') {
            $pkg = Get-AppxPackage -Name 'Microsoft.WindowsTerminal*' | Select-Object -First 1
            if ($pkg) {
                $wtExe = Join-Path $pkg.InstallLocation 'WindowsTerminal.exe'
                if (Test-Path -LiteralPath $wtExe -PathType Leaf) { $iconSource = $wtExe }
            }
        }
        $results += @(Read-Target $name $command.Source $iconSource)
    }
}
# Some desktop apps register an executable without installing a Start menu shortcut.
$appPaths = @(
    'HKCU:\Software\Microsoft\Windows\CurrentVersion\App Paths',
    'HKLM:\Software\Microsoft\Windows\CurrentVersion\App Paths',
    'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\App Paths'
)
$registeredNames = @{}
$registeredExecutables = @{}
foreach ($app in $results) {
    $registeredNames[$app.name.Trim()] = $true
    $registeredExecutables[[IO.Path]::GetFileName($app.path)] = $true
}
$results += @(foreach ($root in $appPaths) {
    foreach ($entry in Get-ChildItem -LiteralPath $root) {
        $target = [Environment]::ExpandEnvironmentVariables(([string]$entry.GetValue('')).Trim('" '))
        if (-not [IO.Path]::IsPathRooted($target)) { continue }
        $exe = [IO.Path]::GetFileName($target)
        if ($registeredExecutables.ContainsKey($exe) -or $exe -match '(?i)(helper|host|server|shim|uninstall|update)\.exe$') { continue }
        $file = Get-Item -LiteralPath $target
        if (-not $file -or $file.Extension -ine '.exe') { continue }
        $name = ([string]$file.VersionInfo.FileDescription).Trim() -replace '(?i)\.exe$', ''
        if (-not $name) { $name = $file.BaseName }
        if ($registeredNames.ContainsKey($name) -or $name -match '(?i)\b(component|diagnostics utility|handler|helper|host|server|shim)\b') { continue }
        $app = Read-Target $name $target $null
        if ($app) {
            $registeredNames[$name] = $true
            $registeredExecutables[$exe] = $true
            $app
        }
    }
})
# Keep the file manager and common checkout tools above the other installed apps.
$preferred = @('explorer', 'cursor', 'code', 'code-insiders', 'antigravity', 'windsurf', 'pycharm64', 'idea64', 'devenv', 'wt', 'windowsterminal', 'wsl', 'git-bash', 'cmake-gui')
$results = @($results | Sort-Object -Property @{
    Expression = {
        $stem = [IO.Path]::GetFileNameWithoutExtension($_.path).ToLowerInvariant()
        $rank = [Array]::IndexOf($preferred, $stem)
        if ($rank -ge 0) { $rank } else { $preferred.Count }
    }
}, @{ Expression = { $_.name } })
ConvertTo-Json -InputObject $results -Compress -Depth 3
