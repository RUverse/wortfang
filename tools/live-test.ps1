# Live check of a running Wortfang: opens and closes the real overlay on your screen a few times and reports
# what Windows sees (size, topmost, keyboard focus).
# -RealKeys presses the actual Alt+T hotkey once instead of posting the hotkey message.
param([int] $Cycles = 4, [switch] $RealKeys)
Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class Live {
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern IntPtr FindWindowEx(IntPtr parent, IntPtr after, string cls, string title);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern IntPtr FindWindow(string cls, string title);
    [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr h, uint msg, IntPtr w, IntPtr l);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
    [DllImport("user32.dll")] public static extern int GetWindowLong(IntPtr h, int idx);
    [DllImport("user32.dll")] public static extern void keybd_event(byte vk, byte scan, uint flags, UIntPtr extra);
    public struct RECT { public int L, T, R, B; }
    public static string Owner(IntPtr h) { uint pid; GetWindowThreadProcessId(h, out pid); try { return System.Diagnostics.Process.GetProcessById((int)pid).ProcessName; } catch { return "?"; } }
    public static void AltT() { keybd_event(0x12, 0, 0, UIntPtr.Zero); keybd_event(0x54, 0, 0, UIntPtr.Zero); keybd_event(0x54, 0, 2, UIntPtr.Zero); keybd_event(0x12, 0, 2, UIntPtr.Zero); }
}
'@
$nul = [NullString]::Value
$msgWin = [Live]::FindWindowEx([IntPtr](-3), [IntPtr]::Zero, $nul, 'WortfangMessages')
if ($msgWin -eq [IntPtr]::Zero) { 'Wortfang is not running'; return }
function Toggle { if ($RealKeys) { [Live]::AltT() } else { [void][Live]::PostMessage($msgWin, 0x0312, [IntPtr]0xB00C, [IntPtr]::Zero) } }
function State {
    $ov = [Live]::FindWindow($nul, 'Wortfang overlay'); $fg = [Live]::GetForegroundWindow()
    if ($ov -eq [IntPtr]::Zero) { return "no overlay; foreground=$([Live]::Owner($fg))" }
    $r = New-Object Live+RECT; [void][Live]::GetWindowRect($ov, [ref]$r)
    "overlay $($r.R-$r.L)x$($r.B-$r.T) topmost=$((([Live]::GetWindowLong($ov,-20)) -band 8) -ne 0) focused=$($fg -eq $ov)"
}
if ([Live]::FindWindow($nul, 'Wortfang overlay') -ne [IntPtr]::Zero) { Toggle; Start-Sleep -Milliseconds 700 }
for ($i = 1; $i -le $Cycles; $i++) {
    Toggle; Start-Sleep -Milliseconds 300; $a = State
    Start-Sleep -Milliseconds 1500; $b = State
    Toggle; Start-Sleep -Milliseconds 700; $c = State
    "cycle ${i}:  +0.3s [$a]   +1.8s [$b]   closed [$c]"
}
$log = Join-Path $env:APPDATA 'Wortfang\error.log'
if (Test-Path $log) { '--- error.log'; Get-Content $log | Select-Object -First 20 } else { 'no errors logged' }
