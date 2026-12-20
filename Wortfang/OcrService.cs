using System.Runtime.InteropServices;
using System.Runtime.InteropServices.WindowsRuntime;
using Windows.Globalization;
using Windows.Graphics.Imaging;
using Windows.Media.Ocr;
using SD = System.Drawing;
using SDI = System.Drawing.Imaging;
using WRect = System.Windows.Rect;

namespace Wortfang;

public sealed record OcrWordResult(string Text, WRect Rect);
public sealed record OcrLineResult(List<OcrWordResult> Words);

/// <summary>Reads text from a bitmap with the OCR engine built into Windows.</summary>
public static class OcrService
{
    public static bool IsLanguageAvailable(string lang) =>
        OcrEngine.AvailableRecognizerLanguages.Any(l => l.LanguageTag.StartsWith(lang, StringComparison.OrdinalIgnoreCase));

    /// <summary>
    /// Reads the screen several ways at once and merges what each finds. One pass misses things: light text on a
    /// coloured button, a short word on its own line, text in quotes. The passes differ in what they look at:
    /// plain brightness, the brightest colour channel (coloured text, text on saturated backgrounds), the darkest
    /// channel (pale text on colour), and plain brightness again at another size.
    /// </summary>
    /// <param name="scaleSetting">0 = pick automatically; otherwise an upscale factor.</param>
    public static async Task<List<OcrLineResult>> ReadScreenAsync(SD.Bitmap source, string lang, double scaleSetting)
    {
        // Copy the pixels out once: GDI+ bitmaps cannot be read from several threads.
        var rect = new SD.Rectangle(0, 0, source.Width, source.Height);
        var data = source.LockBits(rect, SDI.ImageLockMode.ReadOnly, SDI.PixelFormat.Format32bppArgb);
        byte[] pixels;
        int width = source.Width, height = source.Height, stride = data.Stride;
        try
        {
            pixels = new byte[stride * height];
            Marshal.Copy(data.Scan0, pixels, 0, pixels.Length);
        }
        finally
        {
            source.UnlockBits(data);
        }

        double scale = scaleSetting > 0 ? scaleSetting : Math.Clamp(3000.0 / width, 1.0, 2.0);
        double otherScale = scale < 1.3 ? 1.5 : 1.0;

        Task<List<OcrLineResult>> Pass(Func<byte, byte, byte, byte>? filter, double passScale) => Task.Run(async () =>
        {
            using var bmp = ToBitmap(pixels, width, height, stride, filter);
            return await RecognizeAsync(bmp, lang, passScale);
        });

        var passes = await Task.WhenAll(
            Pass(null, scale),
            Pass((r, g, b) => Math.Max(r, Math.Max(g, b)), scale),
            Pass((r, g, b) => Math.Min(r, Math.Min(g, b)), scale),
            Pass(null, otherScale));
        return Merge(passes);
    }

    private static SD.Bitmap ToBitmap(byte[] pixels, int width, int height, int stride, Func<byte, byte, byte, byte>? filter)
    {
        var bytes = pixels;
        if (filter != null)
        {
            bytes = new byte[pixels.Length];
            for (int i = 0; i < pixels.Length; i += 4)
            {
                byte v = filter(pixels[i + 2], pixels[i + 1], pixels[i]);
                bytes[i] = bytes[i + 1] = bytes[i + 2] = v;
                bytes[i + 3] = 255;
            }
        }
        var bmp = new SD.Bitmap(width, height, SDI.PixelFormat.Format32bppArgb);
        var data = bmp.LockBits(new SD.Rectangle(0, 0, width, height), SDI.ImageLockMode.WriteOnly, SDI.PixelFormat.Format32bppArgb);
        try
        {
            Marshal.Copy(bytes, 0, data.Scan0, bytes.Length);
        }
        finally
        {
            bmp.UnlockBits(data);
        }
        return bmp;
    }

    /// <summary>Keeps everything from the first pass and adds words from the others that fall where nothing was found yet.</summary>
    private static List<OcrLineResult> Merge(IReadOnlyList<List<OcrLineResult>> passes)
    {
        var lines = new List<OcrLineResult>(passes[0]);
        var taken = lines.SelectMany(l => l.Words).Select(w => w.Rect).ToList();

        bool Overlaps(WRect r)
        {
            foreach (var t in taken)
            {
                var i = WRect.Intersect(t, r);
                if (!i.IsEmpty && i.Width * i.Height >= 0.3 * Math.Min(t.Width * t.Height, r.Width * r.Height)) return true;
            }
            return false;
        }

        foreach (var pass in passes.Skip(1))
        {
            foreach (var line in pass)
            {
                // Runs of new words from one line stay together, so they still read as a line.
                var run = new List<OcrWordResult>();
                void Flush()
                {
                    if (run.Count == 0) return;
                    lines.Add(new OcrLineResult(run));
                    taken.AddRange(run.Select(w => w.Rect));
                    run = new List<OcrWordResult>();
                }
                foreach (var word in line.Words)
                {
                    // Extra passes also produce specks read as "I" or "l"; a real find has at least two letters.
                    bool usable = word.Text.Count(char.IsLetter) >= 2 && !Overlaps(word.Rect);
                    if (usable) run.Add(word); else Flush();
                }
                Flush();
            }
        }
        return lines;
    }

    /// <summary>One reading of a bitmap. <paramref name="scaleSetting"/> 0 picks the size automatically.</summary>
    public static async Task<List<OcrLineResult>> RecognizeAsync(SD.Bitmap source, string lang, double scaleSetting)
    {
        var language = OcrEngine.AvailableRecognizerLanguages
            .FirstOrDefault(l => l.LanguageTag.StartsWith(lang, StringComparison.OrdinalIgnoreCase));
        var engine = language != null ? OcrEngine.TryCreateFromLanguage(language) : null;
        if (engine == null)
            throw new InvalidOperationException(Languages.MissingOcrHelp(lang));

        double scale = scaleSetting > 0 ? scaleSetting : Math.Clamp(3000.0 / source.Width, 1.0, 2.0);
        double max = OcrEngine.MaxImageDimension;
        scale = Math.Min(scale, Math.Min(max / source.Width, max / source.Height));

        SD.Bitmap work = source;
        try
        {
            if (Math.Abs(scale - 1.0) > 0.01)
            {
                int w = (int)(source.Width * scale), h = (int)(source.Height * scale);
                work = new SD.Bitmap(w, h, SDI.PixelFormat.Format32bppArgb);
                using var g = SD.Graphics.FromImage(work);
                g.InterpolationMode = SD.Drawing2D.InterpolationMode.HighQualityBicubic;
                g.PixelOffsetMode = SD.Drawing2D.PixelOffsetMode.Half;
                using var attrs = new SDI.ImageAttributes();
                attrs.SetWrapMode(SD.Drawing2D.WrapMode.TileFlipXY);
                g.DrawImage(source, new SD.Rectangle(0, 0, w, h), 0, 0, source.Width, source.Height, SD.GraphicsUnit.Pixel, attrs);
            }
            else
            {
                scale = 1.0;
            }

            using var soft = ToSoftwareBitmap(work);
            var result = await engine.RecognizeAsync(soft);

            var lines = new List<OcrLineResult>();
            foreach (var line in result.Lines)
            {
                var words = new List<OcrWordResult>();
                foreach (var word in line.Words)
                {
                    var r = word.BoundingRect;
                    words.Add(new OcrWordResult(word.Text, new WRect(r.X / scale, r.Y / scale, r.Width / scale, r.Height / scale)));
                }
                if (words.Count > 0) lines.Add(new OcrLineResult(words));
            }
            return lines;
        }
        finally
        {
            if (!ReferenceEquals(work, source)) work.Dispose();
        }
    }

    private static SoftwareBitmap ToSoftwareBitmap(SD.Bitmap bmp)
    {
        var rect = new SD.Rectangle(0, 0, bmp.Width, bmp.Height);
        var data = bmp.LockBits(rect, SDI.ImageLockMode.ReadOnly, SDI.PixelFormat.Format32bppArgb);
        try
        {
            var bytes = new byte[data.Stride * data.Height];
            Marshal.Copy(data.Scan0, bytes, 0, bytes.Length);
            return SoftwareBitmap.CreateCopyFromBuffer(bytes.AsBuffer(), BitmapPixelFormat.Bgra8, bmp.Width, bmp.Height, BitmapAlphaMode.Ignore);
        }
        finally
        {
            bmp.UnlockBits(data);
        }
    }
}
