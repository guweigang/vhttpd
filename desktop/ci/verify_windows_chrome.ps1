param([Parameter(Mandatory=$true)][int]$DesktopProcessId, [Parameter(Mandatory=$true)][string]$OutputDirectory)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class WorkbenchChrome {
    [StructLayout(LayoutKind.Sequential)] public struct Rect { public int Left, Top, Right, Bottom; }
    [StructLayout(LayoutKind.Sequential)] struct ItemInfo {
        public uint Size, Mask, Type, State, Id;
        public IntPtr Submenu, Checked, Unchecked, Data, Text;
        public uint Length;
        public IntPtr Bitmap;
    }
    [DllImport("user32.dll")] public static extern int GetMenuItemCount(IntPtr menu);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] static extern bool GetMenuItemInfo(IntPtr menu, uint item, bool position, ref ItemInfo info);
    public static bool IsOwnerDrawn(IntPtr menu) {
        var item = new ItemInfo { Size = (uint)Marshal.SizeOf<ItemInfo>(), Mask = 0x100 };
        return GetMenuItemInfo(menu, 0, true, ref item) && (item.Type & 0x100) != 0;
    }
    [DllImport("dwmapi.dll")] public static extern int DwmGetWindowAttribute(IntPtr window, uint attribute, out int value, uint size);
    [DllImport("user32.dll")] public static extern IntPtr GetMenu(IntPtr window);
    [DllImport("user32.dll")] public static extern IntPtr GetSubMenu(IntPtr menu, int position);
    [DllImport("user32.dll")] public static extern uint GetMenuItemID(IntPtr menu, int position);
    [DllImport("user32.dll")] public static extern uint GetMenuState(IntPtr menu, uint position, uint flags);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] static extern int GetMenuString(IntPtr menu, uint position, StringBuilder text, int count, uint flags);
    [DllImport("user32.dll")] public static extern bool GetMenuItemRect(IntPtr owner, IntPtr menu, uint position, out Rect bounds);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr window, out Rect bounds);
    [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr window, uint message, IntPtr wparam, IntPtr lparam);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern IntPtr SendMessage(IntPtr window, uint message, IntPtr wparam, string setting);
    public static int Find(IntPtr menu, string title) {
        var text = new StringBuilder(256);
        for (uint i = 0; i < GetMenuItemCount(menu); ++i)
            if (GetMenuString(menu, i, text, text.Capacity, 0x400) > 0 && text.ToString() == title) return (int)i;
        return -1;
    }
}
'@
$window = (Get-Process -Id $DesktopProcessId).MainWindowHandle
if ($window -eq [IntPtr]::Zero) { throw 'Missing packaged Workbench window' }

function Get-AppearanceMenu {
    $bar = [WorkbenchChrome]::GetMenu($window)
    $view = [WorkbenchChrome]::GetSubMenu($bar, 3)
    $index = [WorkbenchChrome]::Find($view, '外观')
    if ($index -lt 0) { $index = [WorkbenchChrome]::Find($view, 'Appearance') }
    if ($index -lt 0) { throw 'Missing native Appearance submenu' }
    return [WorkbenchChrome]::GetSubMenu($view, $index)
}

function Find-Theme($menu, $theme) {
    $index = [WorkbenchChrome]::Find($menu, $theme)
    if ($index -ge 0) { return $index }
    return [WorkbenchChrome]::Find($menu, @{'跟随系统'='Follow system'; '浅色'='Light'; '深色'='Dark'}[$theme])
}

function Choose-Theme($theme) {
    $menu = Get-AppearanceMenu
    $index = Find-Theme $menu $theme
    if ($index -lt 0) { throw "Missing Appearance item: $theme" }
    $command = [WorkbenchChrome]::GetMenuItemID($menu, $index)
    if (![WorkbenchChrome]::PostMessage($window, 0x111, [IntPtr]$command, [IntPtr]::Zero)) {
        throw "Could not select Appearance item: $theme"
    }
}

# DWM caption color overrides are available on Windows 11 and newer.
$canOverrideCaption = [Environment]::OSVersion.Version.Build -ge 22000
function Assert-Chrome($name, $theme, [bool]$dark) {
    $deadline = (Get-Date).AddSeconds(10)
    do {
        Start-Sleep -Milliseconds 150
        $bar = [WorkbenchChrome]::GetMenu($window)
        $first = New-Object WorkbenchChrome+Rect
        $bounds = New-Object WorkbenchChrome+Rect
        if (![WorkbenchChrome]::GetMenuItemRect($window, $bar, 0, [ref]$first) -or
            ![WorkbenchChrome]::GetWindowRect($window, [ref]$bounds)) { continue }

        $left = [Math]::Max(0, $first.Left)
        $top = [Math]::Max(0, $bounds.Top)
        $width = [Math]::Min(480, $bounds.Right - $left - 10)
        $height = $first.Bottom - $top
        if ($width -lt 300 -or $height -lt 20) { continue }
        $image = New-Object Drawing.Bitmap $width, $height
        $graphics = [Drawing.Graphics]::FromImage($image)
        try {
            $graphics.CopyFromScreen($left, $top, 0, 0, $image.Size)
            $caption = $image.GetPixel(220, $first.Top - $top - 8)
            $menu = $image.GetPixel(2, $first.Top - $top + 3)
            $tail = $image.GetPixel($width - 8, $first.Top - $top + 3)
            $appearance = Get-AppearanceMenu
            $selection = Find-Theme $appearance $theme
            $checked = $selection -ge 0 -and
                (([WorkbenchChrome]::GetMenuState($appearance, $selection, 0x400) -band 8) -ne 0)
            $ownerDrawn = [WorkbenchChrome]::IsOwnerDrawn($bar)
            $captionMatches = ($caption.GetBrightness() -lt 0.4) -eq $dark
            $dwmDark = 0
            $dwmResult = [WorkbenchChrome]::DwmGetWindowAttribute($window, 20, [ref]$dwmDark, 4)
            if (!$canOverrideCaption) {
                # Older DWM versions let the OS decide the frame color. Check
                # the native opt-in and continue to verify the menu pixels.
                $captionMatches = $dwmResult -eq 0 -and ($dwmDark -ne 0) -eq $dark
            }
            $image.Save("$OutputDirectory/chrome-$name.png", [Drawing.Imaging.ImageFormat]::Png)
            if ($checked -and $ownerDrawn -eq $dark -and
                $captionMatches -and
                ($menu.GetBrightness() -lt 0.4) -eq $dark -and
                ($tail.GetBrightness() -lt 0.4) -eq $dark) {
                if (!$canOverrideCaption) {
                    Write-Host "PASS: $name DWM frame preference, menu item and menu strip."
                } else {
                    Write-Host "PASS: $name title bar, menu item and menu strip use the selected appearance."
                }
                return
            }
        } finally {
            $graphics.Dispose()
            $image.Dispose()
        }
    } while ((Get-Date) -lt $deadline)
    throw "$name chrome did not match appearance: selected=$checked ownerDrawn=$ownerDrawn caption=$caption DWM result=$dwmResult opt-in=$dwmDark menu=$menu tail=$tail"
}

$key = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize'
if (!(Test-Path $key)) { New-Item -Path $key | Out-Null }
$old = (Get-Item -Path $key).GetValue('AppsUseLightTheme', $null)
function Set-SystemAppTheme([int]$light) {
    New-ItemProperty -Path $key -Name AppsUseLightTheme -Value $light -PropertyType DWord -Force | Out-Null
    [void][WorkbenchChrome]::SendMessage($window, 0x1a, [IntPtr]::Zero, 'ImmersiveColorSet')
}
try {
    Set-SystemAppTheme 1
    Choose-Theme '深色'
    Assert-Chrome 'dark' '深色' $true
    Set-SystemAppTheme 0
    Choose-Theme '浅色'
    Assert-Chrome 'light' '浅色' $false
    Choose-Theme '跟随系统'
    Assert-Chrome 'system-dark' '跟随系统' $true
    Set-SystemAppTheme 1
    Assert-Chrome 'system-light' '跟随系统' $false
} finally {
    if ($null -eq $old) { Remove-ItemProperty -Path $key -Name AppsUseLightTheme }
    else { Set-ItemProperty -Path $key -Name AppsUseLightTheme -Value $old }
    [void][WorkbenchChrome]::SendMessage($window, 0x1a, [IntPtr]::Zero, 'ImmersiveColorSet')
}
