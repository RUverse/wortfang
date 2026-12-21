using System.Diagnostics;
using System.Text;
using System.Windows;

namespace Wortfang;

/// <summary>
/// Headless checks used while developing (never needed for normal use):
///   --test-overlay image.png out.png [--click Wort] [--to Wort] [--type Wort] [--empty-click] [--save] [--report file]
///   --test-ocr image.png report.txt [--find Wort,Wort]
///   --test-dict report.txt [--archive file.tar.xz] [--words Wort,Wort]
/// --test-overlay also takes --define word (click a word of the translation) and --offline, which answers from the downloaded dictionary only.
///   --test-main out.png [--tab n]
///   --test-capture report.txt
///   --test-mouse-hotkey report.txt
/// Combine with --data folder to keep test data away from the real word list.
/// </summary>
internal static class SelfTest
{
    public static async Task<int> RunAsync(string[] args)
    {
        string? Arg(string name, int offset = 1)
        {
            int i = Array.IndexOf(args, name);
            return i >= 0 && i + offset < args.Length ? args[i + offset] : null;
        }

        string errorPath = Path.Combine(App.DataDir, "selftest-error.txt");
        try
        {
            if (args.Contains("--test-overlay"))
            {
                string image = Arg("--test-overlay")!, output = Arg("--test-overlay", 2)!;
                Translator.ForceOffline = args.Contains("--offline");
                var bmp = ScreenCapture.LoadFile(image);
                var cap = new Capture(bmp, 0, 0, bmp.Width, bmp.Height, "Self-test", IntPtr.Zero);
                var sw = Stopwatch.StartNew();
                var overlay = new OverlayWindow(cap, testMode: true);
                overlay.Show();
                await overlay.Ready;
                long ocrMs = sw.ElapsedMilliseconds;

                var report = new StringBuilder();
                report.AppendLine($"read in {ocrMs} ms");
                report.AppendLine(overlay.DescribeText());

                if (Arg("--click") is { } click)
                {
                    bool found = await overlay.SimulateSelectAsync(click, Arg("--to"), args.Contains("--save"), args.Contains("--save-sentence"));
                    report.AppendLine($"select '{click}': {(found ? "ok" : "NOT FOUND")}");
                }
                if (Arg("--type") is { } typed)
                {
                    await overlay.SimulateTypeAsync(typed, args.Contains("--save"));
                    report.AppendLine($"typed '{typed}'");
                }
                if (args.Contains("--empty-click"))
                {
                    // The test window sits far off screen, so the pointer is never over a word: this is a click on empty space.
                    bool closed = false;
                    overlay.Closed += (_, _) => closed = true;
                    overlay.SimulateClick();
                    await Task.Delay(300);
                    report.AppendLine($"empty click: {(closed ? "overlay closed" : "overlay still open")}");
                    if (closed)
                    {
                        if (Arg("--report") is { } earlyReport) File.WriteAllText(earlyReport, report.ToString(), Encoding.UTF8);
                        return 0;
                    }
                }
                await Task.Delay(2500); // let the article and base-form lookups land
                if (Arg("--define") is { } define)
                    report.AppendLine($"define '{define}': {await overlay.SimulateDefineAsync(define)}");
                overlay.SaveSnapshot(output);
                if (Arg("--report") is { } reportPath) File.WriteAllText(reportPath, report.ToString(), Encoding.UTF8);
                overlay.Close();
                return 0;
            }

            if (args.Contains("--test-dict"))
            {
                // Installs a FreeDict archive (or downloads the dictionary) into the data folder and looks words up:
                //   --test-dict report.txt [--archive file.tar.xz] [--words a,b,c]
                string reportPath = Arg("--test-dict")!;
                string sl = App.Settings.SourceLang, tl = App.Settings.TargetLang;
                var dict = App.Translator.Offline;
                var report = new StringBuilder();
                var steps = new Progress<string>(_ => { });
                var sw = Stopwatch.StartNew();
                if (Arg("--archive") is { } archive)
                    await dict.InstallFromArchiveAsync(archive, OfflineDictionary.PairFor(sl, tl)!, "test", 0, steps, CancellationToken.None);
                else if (dict.Installed(sl, tl) == null)
                    await dict.InstallAsync(sl, tl, steps, CancellationToken.None);
                report.AppendLine($"install: {sw.ElapsedMilliseconds} ms");

                sw.Restart();
                var info = dict.Installed(sl, tl);
                report.AppendLine($"load: {sw.ElapsedMilliseconds} ms, {info?.Headwords} headwords, edition {info?.Edition}");
                foreach (var word in (Arg("--words") ?? "").Split(',', StringSplitOptions.RemoveEmptyEntries))
                {
                    sw.Restart();
                    var r = dict.Lookup(word, sl, tl);
                    var article = dict.Article(word, sl, tl);
                    long ms = sw.ElapsedMilliseconds;
                    string art = article == null ? "" : article.BaseForm == null ? $"[{article.Article}] " : $"[{article.Article} {article.BaseForm}] ";
                    report.AppendLine(r == null
                        ? $"{word}: (not found) {art}({ms} ms)"
                        : $"{word}: {art}{r.Text} | base: {r.BaseForm} | {string.Join("; ", r.Dict.Select(g => $"{g.Pos}: {string.Join(", ", g.Terms)}"))} ({ms} ms)");
                }
                File.WriteAllText(reportPath, report.ToString(), Encoding.UTF8);
                return 0;
            }

            if (args.Contains("--test-ocr"))
            {
                // Compares ways of reading one image: --test-ocr image report.txt [--find word,word]
                string image = Arg("--test-ocr")!, reportPath = Arg("--test-ocr", 2)!;
                var targets = (Arg("--find") ?? "").Split(',', StringSplitOptions.RemoveEmptyEntries);
                using var bmp = ScreenCapture.LoadFile(image);
                var report = new StringBuilder($"image {bmp.Width}x{bmp.Height}\n");

                async Task Try(string name, System.Drawing.Bitmap b, double scale)
                {
                    var sw = Stopwatch.StartNew();
                    var lines = await Task.Run(() => OcrService.RecognizeAsync(b, App.Settings.SourceLang, scale));
                    var words = lines.SelectMany(l => l.Words).Select(w => w.Text).ToList();
                    var found = targets.Where(t => words.Any(w => w.Contains(t, StringComparison.OrdinalIgnoreCase)));
                    report.AppendLine($"{name,-18} {words.Count,4} words {sw.ElapsedMilliseconds,5} ms   found: {string.Join(", ", found)}");
                    if (args.Contains("--words")) report.AppendLine("      " + string.Join(" ", words));
                }

                foreach (double scale in new[] { 1.0, 1.5, 2.0 }) await Try($"single pass x{scale}", bmp, scale);

                var timer = Stopwatch.StartNew();
                var merged = await Task.Run(() => OcrService.ReadScreenAsync(bmp, App.Settings.SourceLang, App.Settings.OcrScale));
                var all = merged.SelectMany(l => l.Words).Select(w => w.Text).ToList();
                var hits = targets.Where(t => all.Any(w => w.Contains(t, StringComparison.OrdinalIgnoreCase)));
                report.AppendLine($"{"merged passes",-18} {all.Count,4} words {timer.ElapsedMilliseconds,5} ms   found: {string.Join(", ", hits)}");
                var text = ScreenText.Build(merged);
                for (int i = 0; i < text.Paragraphs.Count; i++)
                    report.AppendLine($"   [{i}] {text.Join(i, 0, text.Paragraphs[i].Tokens.Count - 1)}");
                File.WriteAllText(reportPath, report.ToString(), Encoding.UTF8);
                return 0;
            }

            if (args.Contains("--test-main"))
            {
                string output = Arg("--test-main")!;
                var window = new MainWindow
                {
                    WindowStartupLocation = WindowStartupLocation.Manual, Left = -30000, Top = 0, ShowActivated = false, ShowInTaskbar = false,
                };
                window.Show();
                await Task.Delay(900);
                window.SaveSnapshot(output, int.Parse(Arg("--tab") ?? "0"));
                await Task.Delay(100);
                return 0;
            }

            if (args.Contains("--test-mouse-hotkey"))
            {
                // Makes the "forward" side button the hotkey, presses it by software and counts what arrives.
                string reportPath = Arg("--test-mouse-hotkey")!;
                var app = (App)Application.Current;
                int presses = 0;
                app.HotkeyPressedForTest = () => presses++;
                App.Settings.HotkeyModifiers = 0;
                App.Settings.HotkeyVk = Native.VK_XBUTTON2;
                bool hooked = app.RegisterHotkey();
                if (hooked)
                {
                    for (int i = 0; i < 2; i++)
                    {
                        Native.ClickSideButton(2);
                        await Task.Delay(250);
                    }
                }
                app.UnregisterHotkey();
                File.WriteAllText(reportPath, $"hotkey: {App.HotkeyText}\nhooked: {hooked}\npresses seen: {presses} of 2\n", Encoding.UTF8);
                return hooked && presses == 2 ? 0 : 1;
            }

            if (args.Contains("--test-capture"))
            {
                string reportPath = Arg("--test-capture")!;
                var sw = Stopwatch.StartNew();
                var cap = ScreenCapture.Grab();
                long grabMs = sw.ElapsedMilliseconds;

                long sum = 0;
                int samples = 0;
                for (int y = 0; y < cap.Height; y += 40)
                    for (int x = 0; x < cap.Width; x += 40)
                    {
                        var c = cap.Bitmap.GetPixel(x, y);
                        sum += (c.R + c.G + c.B) / 3;
                        samples++;
                    }

                sw.Restart();
                var lines = await Task.Run(() => OcrService.ReadScreenAsync(cap.Bitmap, App.Settings.SourceLang, App.Settings.OcrScale));
                long ocrMs = sw.ElapsedMilliseconds;
                File.WriteAllText(reportPath,
                    $"monitor {cap.Width}x{cap.Height} at {cap.X},{cap.Y}\ngrab {grabMs} ms, average brightness {sum / Math.Max(1, samples)} (0 would mean a black capture)\n" +
                    $"ocr {ocrMs} ms, {lines.Count} lines, {lines.Sum(l => l.Words.Count)} words\n");
                cap.Bitmap.Dispose();
                return 0;
            }

            return 2;
        }
        catch (Exception ex)
        {
            File.WriteAllText(errorPath, ex.ToString());
            return 1;
        }
    }
}
