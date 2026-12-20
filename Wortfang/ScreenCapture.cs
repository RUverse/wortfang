using System.Runtime.InteropServices;
using System.Text;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using SD = System.Drawing;
using SDI = System.Drawing.Imaging;

namespace Wortfang;

/// <summary>A frozen picture of one monitor, in physical pixels.</summary>
public sealed record Capture(SD.Bitmap Bitmap, int X, int Y, int Width, int Height, string SourceTitle, IntPtr Foreground);

public static class ScreenCapture
{
    /// <summary>Grabs the monitor the active window (the game) is on.</summary>
    public static Capture Grab()
    {
        var fg = Native.GetForegroundWindow();
        var mon = fg != IntPtr.Zero ? Native.MonitorFromWindow(fg, Native.MONITOR_DEFAULTTONEAREST) : IntPtr.Zero;
        if (mon == IntPtr.Zero)
        {
            Native.GetCursorPos(out var p);
            mon = Native.MonitorFromPoint(p, Native.MONITOR_DEFAULTTONEAREST);
        }

        var mi = new Native.MONITORINFO { cbSize = Marshal.SizeOf<Native.MONITORINFO>() };
        Native.GetMonitorInfo(mon, ref mi);
        int x = mi.rcMonitor.Left, y = mi.rcMonitor.Top;
        int w = mi.rcMonitor.Right - mi.rcMonitor.Left, h = mi.rcMonitor.Bottom - mi.rcMonitor.Top;

        var bmp = new SD.Bitmap(w, h, SDI.PixelFormat.Format32bppArgb);
        using (var g = SD.Graphics.FromImage(bmp))
            g.CopyFromScreen(x, y, 0, 0, new SD.Size(w, h), SD.CopyPixelOperation.SourceCopy);

        return new Capture(bmp, x, y, w, h, TitleOf(fg), fg);
    }

    /// <summary>Photographs the same area again, for a screen that has moved on since <paramref name="old"/> was taken.</summary>
    public static Capture Regrab(Capture old)
    {
        var bmp = new SD.Bitmap(old.Width, old.Height, SDI.PixelFormat.Format32bppArgb);
        using (var g = SD.Graphics.FromImage(bmp))
            g.CopyFromScreen(old.X, old.Y, 0, 0, new SD.Size(old.Width, old.Height), SD.CopyPixelOperation.SourceCopy);
        return old with { Bitmap = bmp };
    }

    private static string TitleOf(IntPtr hwnd)
    {
        if (hwnd == IntPtr.Zero) return "";
        Native.GetWindowThreadProcessId(hwnd, out var pid);
        if (pid == (uint)Environment.ProcessId) return "";
        var sb = new StringBuilder(256);
        Native.GetWindowText(hwnd, sb, sb.Capacity);
        var title = sb.ToString().Trim();
        return title.Length > 60 ? title[..60] : title;
    }

    public static SD.Bitmap LoadFile(string path)
    {
        var frame = BitmapFrame.Create(new Uri(Path.GetFullPath(path)), BitmapCreateOptions.PreservePixelFormat, BitmapCacheOption.OnLoad);
        var src = new FormatConvertedBitmap(frame, PixelFormats.Bgra32, null, 0);
        var bmp = new SD.Bitmap(src.PixelWidth, src.PixelHeight, SDI.PixelFormat.Format32bppArgb);
        var data = bmp.LockBits(new SD.Rectangle(0, 0, bmp.Width, bmp.Height), SDI.ImageLockMode.WriteOnly, SDI.PixelFormat.Format32bppArgb);
        try
        {
            src.CopyPixels(new System.Windows.Int32Rect(0, 0, bmp.Width, bmp.Height), data.Scan0, data.Stride * data.Height, data.Stride);
        }
        finally
        {
            bmp.UnlockBits(data);
        }
        return bmp;
    }

    public static BitmapSource ToBitmapSource(SD.Bitmap bmp)
    {
        var rect = new SD.Rectangle(0, 0, bmp.Width, bmp.Height);
        var data = bmp.LockBits(rect, SDI.ImageLockMode.ReadOnly, SDI.PixelFormat.Format32bppArgb);
        try
        {
            // Bgr32 ignores the alpha channel, which a screen grab leaves undefined.
            var src = BitmapSource.Create(bmp.Width, bmp.Height, 96, 96, PixelFormats.Bgr32, null,
                data.Scan0, data.Stride * data.Height, data.Stride);
            src.Freeze();
            return src;
        }
        finally
        {
            bmp.UnlockBits(data);
        }
    }
}
