param([Parameter(Mandatory)][int]$ProcessId, [Parameter(Mandatory)][string]$OutputDirectory)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing
Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

public static class WorkbenchLogDrag {
    [StructLayout(LayoutKind.Sequential)]
    public struct Rect { public int Left, Top, Right, Bottom; }
    [StructLayout(LayoutKind.Sequential)]
    public struct Bar {
        public uint Size;
        public Rect Bounds;
        public int Button, ThumbTop, ThumbBottom, Reserved;
        [MarshalAs(UnmanagedType.ByValArray, SizeConst=6)] public uint[] State;
    }
    private delegate bool Visitor(IntPtr hwnd, IntPtr data);
    [DllImport("user32.dll")] private static extern bool EnumChildWindows(IntPtr hwnd, Visitor cb, IntPtr data);
    [DllImport("user32.dll")] private static extern bool IsWindowVisible(IntPtr hwnd);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)]
    private static extern int GetClassNameW(IntPtr hwnd, StringBuilder name, int size);
    [DllImport("user32.dll")] private static extern IntPtr SendMessageTimeoutW(IntPtr hwnd, uint msg, IntPtr wparam,
        IntPtr lparam, uint flags, uint timeout, out IntPtr result);
    [DllImport("user32.dll")] public static extern bool GetScrollBarInfo(IntPtr hwnd, int objectId, ref Bar bar);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hwnd, out Rect rect);
    [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
    [DllImport("user32.dll")] public static extern IntPtr SetThreadDpiAwarenessContext(IntPtr context);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hwnd);
    [DllImport("user32.dll")] public static extern void mouse_event(uint flags, uint x, uint y, uint data, UIntPtr extra);
    [DllImport("user32.dll")] public static extern bool RedrawWindow(IntPtr hwnd, IntPtr rect, IntPtr region, uint flags);

    public static int Query(IntPtr hwnd, uint message) {
        IntPtr value;
        if (SendMessageTimeoutW(hwnd, message, IntPtr.Zero, IntPtr.Zero, 2, 750, out value) == IntPtr.Zero)
            throw new Exception("Workbench native EDIT did not respond within 750 ms");
        return value.ToInt32();
    }

    public static IntPtr Find(IntPtr root) {
        IntPtr result = IntPtr.Zero;
        EnumChildWindows(root, (hwnd, data) => {
            if (!IsWindowVisible(hwnd)) return true;
            var name = new StringBuilder(128);
            GetClassNameW(hwnd, name, name.Capacity);
            // EM_GETLINECOUNT. The search field and other EDITs have a single line.
            if (name.ToString() != "Edit" || Query(hwnd, 0xBA) < 480) return true;
            result = hwnd;
            return false;
        }, IntPtr.Zero);
        return result;
    }
}
'@

function Save-LogFrame($Rect, [string]$Name) {
    $bitmap = [Drawing.Bitmap]::new($Rect.Right - $Rect.Left, $Rect.Bottom - $Rect.Top)
    $graphics = [Drawing.Graphics]::FromImage($bitmap)
    try {
        $graphics.CopyFromScreen($Rect.Left, $Rect.Top, 0, 0, $bitmap.Size)
        $background = $bitmap.GetPixel($bitmap.Width - 1, $bitmap.Height - 1)
        $ink = 0
        for ($y = 0; $y -lt $bitmap.Height; $y += 4) {
            for ($x = 0; $x -lt $bitmap.Width; $x += 4) {
                $pixel = $bitmap.GetPixel($x, $y)
                if ([Math]::Abs([int]$pixel.R - [int]$background.R) -gt 45) { $ink++ }
            }
        }
        if ($ink -lt 30) { throw "$Name did not contain visible log text" }
        $bitmap.Save((Join-Path $OutputDirectory "$Name.png"), [Drawing.Imaging.ImageFormat]::Png)
    } finally {
        $graphics.Dispose()
        $bitmap.Dispose()
    }
}

[WorkbenchLogDrag]::SetThreadDpiAwarenessContext([IntPtr](-4)) | Out-Null
$process = Get-Process -Id $ProcessId
$window = $process.MainWindowHandle
[WorkbenchLogDrag]::SetForegroundWindow($window) | Out-Null
$edit = [WorkbenchLogDrag]::Find($window)
if ($edit -eq [IntPtr]::Zero) { throw 'The native multiline log control did not mount' }
$bar = New-Object WorkbenchLogDrag+Bar
$bar.Size = [Runtime.InteropServices.Marshal]::SizeOf([type][WorkbenchLogDrag+Bar])
if (![WorkbenchLogDrag]::GetScrollBarInfo($edit, -5, [ref]$bar) -or $bar.ThumbBottom -le $bar.ThumbTop) {
    throw 'Log EDIT has no draggable vertical scrollbar'
}
$rect = New-Object WorkbenchLogDrag+Rect
if (![WorkbenchLogDrag]::GetWindowRect($edit, [ref]$rect)) { throw 'Log display bounds unavailable' }
$rect.Left += 8
$rect.Top += 8
$rect.Right = $bar.Bounds.Left - 4
$rect.Bottom = [Math]::Min($rect.Bottom - 8, $rect.Top + 160)
if ($rect.Right -le $rect.Left -or $rect.Bottom -le $rect.Top) { throw 'Log text capture is empty' }

$x = [int](($bar.Bounds.Left + $bar.Bounds.Right) / 2)
$top = $bar.Bounds.Top + $bar.Button
$bottom = $bar.Bounds.Bottom - $bar.Button
$before = [WorkbenchLogDrag]::Query($edit, 0xCE) # EM_GETFIRSTVISIBLELINE
[WorkbenchLogDrag]::SetCursorPos($x, $bar.Bounds.Top + [int](($bar.ThumbTop + $bar.ThumbBottom) / 2)) | Out-Null
[WorkbenchLogDrag]::mouse_event(2, 0, 0, 0, [UIntPtr]::Zero)
try {
    foreach ($fraction in @(0.02, 0.97, 0.04, 0.84, 0.13, 0.72, 0.20, 0.91, 0.36)) {
        [WorkbenchLogDrag]::SetCursorPos($x, [int]($top + ($bottom - $top) * $fraction)) | Out-Null
        Start-Sleep -Milliseconds 18
    }
    Start-Sleep -Milliseconds 90
    Save-LogFrame $rect 'log-during-drag'
} finally {
    [WorkbenchLogDrag]::mouse_event(4, 0, 0, 0, [UIntPtr]::Zero)
}

$clock = [Diagnostics.Stopwatch]::StartNew()
do {
    $after = [WorkbenchLogDrag]::Query($edit, 0xCE)
    if ([Math]::Abs($after - $before) -ge 20) { break }
    Start-Sleep -Milliseconds 20
} while ($clock.ElapsedMilliseconds -lt 750)
if ([Math]::Abs($after - $before) -lt 20) { throw "The rapid drag left the log at line $after (started at $before)" }
$latency = $clock.ElapsedMilliseconds
Save-LogFrame $rect 'log-after-drag'
[WorkbenchLogDrag]::RedrawWindow($edit, [IntPtr]::Zero, [IntPtr]::Zero, 0x105) | Out-Null
Save-LogFrame $rect 'log-repaint-reference'
$reference = (Get-FileHash (Join-Path $OutputDirectory 'log-repaint-reference.png')).Hash
foreach ($frame in @('log-during-drag', 'log-after-drag')) {
    $actual = (Get-FileHash (Join-Path $OutputDirectory "$frame.png")).Hash
    if ($actual -ne $reference) { throw "$frame differs from a clean repaint at the same scrollbar position" }
}
@{first_line_before=$before; first_line_after=$after; release_response_ms=$latency} |
    ConvertTo-Json | Set-Content (Join-Path $OutputDirectory 'log-drag.json')
New-Item -ItemType File (Join-Path $OutputDirectory 'drag-passed') | Out-Null
