using System.Text.RegularExpressions;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Documents;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Media.Imaging;
using System.Windows.Threading;

namespace Wortfang;

/// <summary>
/// The in-game overlay: a frozen picture of the screen with every recognised word clickable.
/// </summary>
public partial class OverlayWindow : Window
{
    private static readonly Brush NormalFill = Frozen("#12FFFFFF");
    private static readonly Brush SavedFill = Frozen("#33F5B84B");
    private static readonly Brush SavedLine = Frozen("#F5B84B");
    private static readonly Brush HoverFill = Frozen("#595AB4FF");
    private static readonly Brush HoverLine = Frozen("#8CCBFF");
    private static readonly Brush SelectedFill = Frozen("#7A3F9BEA");
    private static readonly Brush SelectedLine = Frozen("#FFFFFF");
    private static readonly Brush Amber = Frozen("#F5B84B");
    private static readonly Brush Muted = Frozen("#A9B1C4");
    private static readonly Brush Subtle = Frozen("#8C94A8");
    private static readonly Brush Soft = Frozen("#D5DAE6");
    private static readonly Brush Warn = Frozen("#FF9E8A");

    private Capture _cap;
    private readonly bool _testMode;
    private readonly TaskCompletionSource _ready = new();

    private ScreenText? _text;
    private Border?[] _boxes = Array.Empty<Border?>();
    private Rect[] _rects = Array.Empty<Rect>();
    private int _hover = -1;
    private int _dragStart = -1;
    private (int para, int a, int b)? _sel;
    private Rect _anchor;
    private Rect _paraRect;
    private int _request;
    private bool _closing;
    private bool _restoreForeground = true;
    private bool _bitmapDisposed;
    private bool _reading = true;         // the screen is being read; a refresh has to wait
    private bool _emptyClick;             // the mouse went down on empty space, with "click empty space to close" on
    private bool _typed;                  // the card shows a word typed into the lookup box, not one clicked on screen
    private DateTime _shownAt = DateTime.UtcNow;

    // What the card currently shows
    private string _curText = "";
    private string _curSentence = "";
    private string _curSentenceTr = "";
    private string _curBaseTr = "";
    private string _curBase = "";         // dictionary form, when the clicked word is an inflected one
    private string _curBaseArticle = "";  // der/die/das of that dictionary form
    private string _curArticle = "";      // der/die/das of the clicked word itself
    private TranslationResult? _curResult;
    private VocabEntry? _savedEntry;
    private VocabEntry? _savedSentence;

    /// <summary>Completes once the screen has been read and the word boxes are up.</summary>
    public Task Ready => _ready.Task;

    public OverlayWindow(Capture cap, bool testMode = false)
    {
        _cap = cap;
        _testMode = testMode;
        InitializeComponent();

        Shot.Source = ScreenCapture.ToBitmapSource(cap.Bitmap);
        DimRect.Opacity = App.Settings.Dim;
        Hint.Text = $"Click a word  ·  drag for a phrase  ·  S save word  ·  Shift+S save sentence  ·  P listen  ·  R refresh  ·  "
            + (App.Settings.CloseOnEmptyClick ? "Esc or a click on empty space closes" : $"Esc or {App.HotkeyText} to close");
        SpeakBtn.Visibility = Speaker.VoicesFor(App.Settings.SourceLang).Count > 0 ? Visibility.Visible : Visibility.Collapsed;
        UpdateListButton();

        Width = cap.Width;
        Height = cap.Height;
        if (testMode)
        {
            Topmost = false;
            ShowActivated = false;
            Left = -30000;
            Top = 0;
        }
        else
        {
            Left = cap.X;
            Top = cap.Y;
        }

        WordLayer.MouseMove += WordLayer_MouseMove;
        WordLayer.MouseLeftButtonDown += WordLayer_MouseLeftButtonDown;
        WordLayer.MouseLeftButtonUp += WordLayer_MouseLeftButtonUp;
        WordLayer.MouseLeave += (_, _) => { if (_dragStart < 0) SetHover(-1); };
        WordLayer.SizeChanged += (_, _) => { if (_text != null) BuildBoxes(); };
        MouseRightButtonUp += (_, _) => CloseOverlay();
        Loaded += async (_, _) =>
        {
            _shownAt = DateTime.UtcNow;
            if (!_testMode) Native.ForceForeground(new WindowInteropHelper(this).Handle);
            await ReadScreenAsync();
        };
        Closing += (_, _) => _closing = true;
        Closed += OnClosed;
        Deactivated += (_, _) =>
        {
            if (_testMode || _closing) return;
            if ((DateTime.UtcNow - _shownAt).TotalMilliseconds < 800)
            {
                // Focus bounced back to the game while we were still opening: take it again instead of vanishing.
                Dispatcher.BeginInvoke(DispatcherPriority.Background, () =>
                {
                    if (!_closing) Native.ForceForeground(new WindowInteropHelper(this).Handle);
                });
                return;
            }
            // If the player alt-tabs away, don't leave a frozen picture of the game on top of everything.
            Dispatcher.BeginInvoke(CloseOverlay);
        };
    }

    private static Brush Frozen(string hex)
    {
        var b = new SolidColorBrush((Color)ColorConverter.ConvertFromString(hex));
        b.Freeze();
        return b;
    }

    protected override void OnSourceInitialized(EventArgs e)
    {
        base.OnSourceInitialized(e);
        if (_testMode) return;
        // Place the window in physical pixels so it covers the monitor exactly at any display scaling.
        var hwnd = new WindowInteropHelper(this).Handle;
        Native.SetWindowPos(hwnd, Native.HWND_TOPMOST, _cap.X, _cap.Y, _cap.Width, _cap.Height, Native.SWP_NOACTIVATE);
    }

    public void CloseOverlay()
    {
        if (_closing) return;
        _closing = true;
        Close();
    }

    private void OnClosed(object? sender, EventArgs e)
    {
        _request++;
        DisposeBitmap();
        if (!_testMode && _restoreForeground && _cap.Foreground != IntPtr.Zero && Native.IsWindow(_cap.Foreground))
            Native.SetForegroundWindow(_cap.Foreground);
    }

    private void DisposeBitmap()
    {
        if (_bitmapDisposed) return;
        _bitmapDisposed = true;
        _cap.Bitmap.Dispose();
    }

    // ───────────────────────── Reading the screen ─────────────────────────

    private async Task ReadScreenAsync()
    {
        try
        {
            var lines = await Task.Run(() => OcrService.ReadScreenAsync(_cap.Bitmap, App.Settings.SourceLang, App.Settings.OcrScale));
            if (_closing) return;
            _text = ScreenText.Build(lines);
            BuildBoxes();

            int count = _text.Paragraphs.Sum(p => p.Tokens.Count(t => t.Clickable));
            Status.Text = count == 0 ? "No text found on this screen" : $"{count} words found";
            if (!_testMode)
                WordLayer.BeginAnimation(OpacityProperty, new DoubleAnimation(0, 1, TimeSpan.FromMilliseconds(140)));
        }
        catch (Exception ex)
        {
            Status.Text = ex.Message;
            Status.Foreground = Warn;
            Status.MaxWidth = 520;
            Status.TextWrapping = TextWrapping.Wrap;
        }
        finally
        {
            DisposeBitmap();
            _reading = false;
            RefreshBtn.IsEnabled = true;
            _ready.TrySetResult();
        }
    }

    /// <summary>
    /// Takes a new picture of the screen and reads it again, for when the game or video has moved on. The overlay
    /// turns invisible for a moment so the screen underneath can be photographed; it keeps the keyboard throughout.
    /// </summary>
    private async Task RefreshAsync()
    {
        if (_reading || _closing || _testMode) return;
        _reading = true;
        RefreshBtn.IsEnabled = false;

        HideCard();
        if (_dragStart >= 0) { _dragStart = -1; WordLayer.ReleaseMouseCapture(); }
        _hover = -1;
        _text = null;
        _boxes = Array.Empty<Border?>();
        _rects = Array.Empty<Rect>();
        WordLayer.Children.Clear();
        Status.Text = "Reading the screen…";
        Status.Foreground = Brushes.White;

        var hwnd = new WindowInteropHelper(this).Handle;
        bool cloaked = Native.Cloak(hwnd, true);
        if (!cloaked) Native.SetWindowPos(hwnd, Native.HWND_TOPMOST, -32000, -32000, _cap.Width, _cap.Height, Native.SWP_NOACTIVATE);
        try
        {
            await Task.Delay(150); // a few frames, so what is underneath is fully drawn
            if (_closing) return;
            _cap = ScreenCapture.Regrab(_cap);
            _bitmapDisposed = false;
            Shot.Source = ScreenCapture.ToBitmapSource(_cap.Bitmap);
        }
        catch (Exception ex)
        {
            Status.Text = "Couldn't capture the screen: " + ex.Message;
            Status.Foreground = Warn;
            _reading = false;
            RefreshBtn.IsEnabled = true;
            return;
        }
        finally
        {
            if (cloaked) Native.Cloak(hwnd, false);
            else Native.SetWindowPos(hwnd, Native.HWND_TOPMOST, _cap.X, _cap.Y, _cap.Width, _cap.Height, Native.SWP_NOACTIVATE);
        }
        await ReadScreenAsync();
    }

    private void BuildBoxes()
    {
        if (_text == null || WordLayer.ActualWidth <= 0) return;
        WordLayer.Children.Clear();
        double sx = WordLayer.ActualWidth / _cap.Width, sy = WordLayer.ActualHeight / _cap.Height;
        int n = _text.Words.Count;
        _boxes = new Border?[n];
        _rects = new Rect[n];

        foreach (var w in _text.Words)
        {
            if (!TokenOf(w).Clickable) continue;
            // Use the line's height for every word in it, so a row of boxes sits level.
            var r = new Rect(w.Px.X * sx - 3, w.LineTop * sy - 3, w.Px.Width * sx + 6, (w.LineBottom - w.LineTop) * sy + 6);
            var box = new Border { Width = r.Width, Height = r.Height, CornerRadius = new CornerRadius(4), IsHitTestVisible = false };
            Canvas.SetLeft(box, r.X);
            Canvas.SetTop(box, r.Y);
            _rects[w.Index] = r;
            _boxes[w.Index] = box;
            StyleBox(w.Index);
            WordLayer.Children.Add(box);
        }
        if (_sel != null) { _anchor = AnchorOfSelection(); _paraRect = RectOfParagraph(_sel.Value.para); PositionCard(); }
        PlaceBar();
    }

    /// <summary>Keeps the status bar and the lookup box off the game's text: at the top normally, at the bottom if text sits there.</summary>
    private void PlaceBar()
    {
        const double edge = 16;
        LookupBar.Margin = new Thickness(edge);
        foreach (var bar in new FrameworkElement[] { Bar, LookupBar })
        {
            bar.VerticalAlignment = VerticalAlignment.Top;
            if (!CoversText(bar)) continue;
            bar.VerticalAlignment = VerticalAlignment.Bottom;
            if (CoversText(bar)) bar.VerticalAlignment = VerticalAlignment.Top;
        }

        // On a narrow screen the two would run into each other: stack them.
        if (LookupBar.VerticalAlignment == Bar.VerticalAlignment && BoundsOf(LookupBar).IntersectsWith(BoundsOf(Bar)))
        {
            double past = edge + Bar.ActualHeight + 8;
            LookupBar.Margin = Bar.VerticalAlignment == VerticalAlignment.Top
                ? new Thickness(edge, past, edge, edge)
                : new Thickness(edge, edge, edge, past);
        }
        if (_typed) { _anchor = _paraRect = BoundsOf(LookupBar); PositionCard(); }
    }

    private Rect BoundsOf(FrameworkElement element)
    {
        Root.UpdateLayout();
        return element.TransformToAncestor(Root).TransformBounds(new Rect(element.RenderSize));
    }

    private bool CoversText(FrameworkElement element)
    {
        var area = BoundsOf(element);
        area.Inflate(6, 6);
        for (int i = 0; i < _rects.Length; i++)
            if (_boxes[i] != null && _rects[i].IntersectsWith(area)) return true;
        return false;
    }

    private Rect RectOfParagraph(int para)
    {
        var r = Rect.Empty;
        if (_text == null) return r;
        foreach (var t in _text.Paragraphs[para].Tokens)
            foreach (int wi in t.Words)
                if (_boxes[wi] != null) r.Union(_rects[wi]);
        return r;
    }

    private Token TokenOf(WordBox w) => _text!.Paragraphs[w.Para].Tokens[w.Token];

    private bool IsSelected(WordBox w) =>
        _sel is { } s && w.Para == s.para && w.Token >= s.a && w.Token <= s.b;

    private void StyleBox(int i)
    {
        var box = _boxes[i];
        if (box == null) return;
        var w = _text!.Words[i];
        if (IsSelected(w))
        {
            box.Background = SelectedFill; box.BorderBrush = SelectedLine; box.BorderThickness = new Thickness(1.5);
        }
        else if (i == _hover)
        {
            box.Background = HoverFill; box.BorderBrush = HoverLine; box.BorderThickness = new Thickness(1);
        }
        else if (App.Vocab.Contains(TokenOf(w).Clean))
        {
            box.Background = SavedFill; box.BorderBrush = SavedLine; box.BorderThickness = new Thickness(0, 0, 0, 2);
        }
        else
        {
            box.Background = NormalFill; box.BorderBrush = null; box.BorderThickness = new Thickness(0);
        }
    }

    private void RestyleAll()
    {
        for (int i = 0; i < _boxes.Length; i++) StyleBox(i);
    }

    // ───────────────────────── Mouse ─────────────────────────

    private int HitWord(Point p)
    {
        for (int i = 0; i < _rects.Length; i++)
            if (_boxes[i] != null && _rects[i].Contains(p)) return i;
        return -1;
    }

    private void SetHover(int i)
    {
        if (i == _hover) return;
        int old = _hover;
        _hover = i;
        if (old >= 0) StyleBox(old);
        if (i >= 0) StyleBox(i);
        WordLayer.Cursor = i >= 0 ? Cursors.Hand : Cursors.Arrow;
    }

    private void SetSelection((int para, int a, int b)? sel)
    {
        if (sel.Equals(_sel)) return;
        _sel = sel;
        RestyleAll();
    }

    private void WordLayer_MouseMove(object sender, MouseEventArgs e)
    {
        if (_text == null) return;
        int i = HitWord(e.GetPosition(WordLayer));
        if (_dragStart >= 0)
        {
            var start = _text.Words[_dragStart];
            if (i >= 0 && _text.Words[i].Para == start.Para)
            {
                int t = _text.Words[i].Token;
                SetSelection((start.Para, Math.Min(start.Token, t), Math.Max(start.Token, t)));
            }
            return;
        }
        SetHover(i);
    }

    private void WordLayer_MouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        if (_text == null) return;
        int i = HitWord(e.GetPosition(WordLayer));
        HideCard();
        if (LookupBox.IsKeyboardFocusWithin) Keyboard.Focus(this);
        if (i < 0)
        {
            // Close on release, not here: otherwise the game underneath would get the second half of this click.
            if (App.Settings.CloseOnEmptyClick) { _emptyClick = true; WordLayer.CaptureMouse(); }
            return;
        }
        var w = _text.Words[i];
        _dragStart = i;
        SetSelection((w.Para, w.Token, w.Token));
        WordLayer.CaptureMouse();
    }

    private void WordLayer_MouseLeftButtonUp(object sender, MouseButtonEventArgs e)
    {
        if (_emptyClick)
        {
            _emptyClick = false;
            WordLayer.ReleaseMouseCapture();
            CloseOverlay();
            return;
        }
        if (_dragStart < 0) return;
        _dragStart = -1;
        WordLayer.ReleaseMouseCapture();
        if (_sel != null) _ = ShowCardAsync();
    }

    // ───────────────────────── Keyboard ─────────────────────────

    protected override void OnPreviewKeyDown(KeyEventArgs e)
    {
        base.OnPreviewKeyDown(e);
        bool typing = LookupBox.IsKeyboardFocusWithin;
        switch (e.Key)
        {
            case Key.Escape:
                if (Card.Visibility == Visibility.Visible) HideCard(); else CloseOverlay();
                e.Handled = true;
                break;
            case Key.Tab:
                if (typing) Keyboard.Focus(this);
                else { LookupBox.Focus(); LookupBox.SelectAll(); }
                e.Handled = true;
                break;
            case Key.Enter when typing:
                _ = LookupTypedAsync();
                e.Handled = true;
                break;
            case var _ when typing:
                break; // letters belong to the box, not to the S, P and R shortcuts
            case Key.R or Key.F5:
                _ = RefreshAsync();
                e.Handled = true;
                break;
            case Key.S or Key.Enter when Card.Visibility == Visibility.Visible:
                if (Keyboard.Modifiers.HasFlag(ModifierKeys.Shift)) ToggleSaveSentence(); else ToggleSave();
                e.Handled = true;
                break;
            case Key.P or Key.Space when Card.Visibility == Visibility.Visible:
                _ = SpeakAsync();
                e.Handled = true;
                break;
        }
    }

    // ───────────────────────── The translation card ─────────────────────────

    private void HideCard()
    {
        _request++;
        _typed = false;
        Card.Visibility = Visibility.Collapsed;
        SetSelection(null);
    }

    // ───────────────────────── Typing a word ─────────────────────────

    /// <summary>Looks up what is in the lookup box. Pressing Enter again on the same word saves it, like Enter on a clicked word.</summary>
    private async Task LookupTypedAsync()
    {
        string raw = LookupBox.Text.Trim();
        bool single = !raw.Any(char.IsWhiteSpace);
        string query = single ? ScreenText.CleanWord(raw) : raw;
        if (query.Length == 0) return;
        if (_typed && Card.Visibility == Visibility.Visible && string.Equals(query, _curText, StringComparison.OrdinalIgnoreCase))
        {
            ToggleSave();
            return;
        }

        SetSelection(null);
        _typed = true;
        var box = BoundsOf(LookupBar);
        await PresentAsync(query, single, "", new List<Run>(), box, box);
    }

    private void LookupBox_TextChanged(object sender, TextChangedEventArgs e)
    {
        bool empty = LookupBox.Text.Length == 0;
        LookupHint.Visibility = empty ? Visibility.Visible : Visibility.Collapsed;
        LookupClear.Visibility = empty ? Visibility.Hidden : Visibility.Visible;
    }

    private void LookupClear_Click(object sender, RoutedEventArgs e)
    {
        LookupBox.Clear();
        if (_typed) HideCard();
        LookupBox.Focus();
    }

    private Rect AnchorOfSelection()
    {
        var r = Rect.Empty;
        if (_text == null || _sel is not { } s) return r;
        var tokens = _text.Paragraphs[s.para].Tokens;
        for (int t = s.a; t <= s.b; t++)
            foreach (int wi in tokens[t].Words)
                if (_boxes[wi] != null) r.Union(_rects[wi]);
        return r;
    }

    private async Task ShowCardAsync()
    {
        if (_text == null || _sel is not { } s) return;
        var tokens = _text.Paragraphs[s.para].Tokens;
        bool single = s.a == s.b;
        string query = single ? tokens[s.a].Clean : ScreenText.CleanWord(_text.Join(s.para, s.a, s.b));
        if (query.Length == 0) { HideCard(); return; }

        var (sa, sb) = _text.SentenceRange(s.para, s.a, s.b);
        bool inSentence = sb - sa > s.b - s.a;
        string sentence = inSentence ? _text.Join(s.para, sa, sb) : "";
        var runs = new List<Run>();
        for (int t = sa; inSentence && t <= sb; t++)
        {
            var run = new Run(tokens[t].Text + (t < sb ? " " : ""));
            if (t >= s.a && t <= s.b) { run.Foreground = Amber; run.FontWeight = FontWeights.SemiBold; }
            runs.Add(run);
        }

        _typed = false;
        await PresentAsync(query, single, sentence, runs, AnchorOfSelection(), RectOfParagraph(s.para));
    }

    /// <summary>Fills the card for a word or phrase, places it next to <paramref name="anchor"/> and fetches the translations.</summary>
    private async Task PresentAsync(string query, bool single, string sentence, List<Run> sentenceRuns, Rect anchor, Rect paraRect)
    {
        bool hasContext = sentence.Length > 0;
        int req = ++_request;
        _curText = query;
        _curSentence = sentence;
        _curSentenceTr = "";
        _curBaseTr = "";
        _curBase = "";
        _curBaseArticle = "";
        _curArticle = "";
        _curResult = null;
        _savedEntry = null;
        _savedSentence = null;

        RenderWord();
        RenderLemma();
        CardTrans.Text = "…";
        CardTrans.Foreground = (Brush)FindResource("Accent");
        CardTrans.FontSize = 19;
        CardDict.Children.Clear();
        HideDefinition();

        CardContext.Visibility = hasContext ? Visibility.Visible : Visibility.Collapsed;
        CardSentence.Inlines.Clear();
        if (hasContext)
        {
            CardSentence.Inlines.AddRange(sentenceRuns);
            CardSentenceTr.Text = "…";
        }

        UpdateSaveButton();
        _anchor = anchor;
        _paraRect = paraRect;
        Card.Visibility = Visibility.Visible;
        Card.UpdateLayout();
        PositionCard();

        var wordTask = single ? App.Translator.TranslateWordAsync(query) : App.Translator.TranslateAsync(query);
        var sentenceTask = hasContext ? App.Translator.TranslateAsync(sentence) : null;
        // Written like an ordinary noun ("Kragen"), the article can be looked up straight away. Capitals
        // ("FEHLSCHLAG") and a typed "kragen" hide whether it is a noun; that waits for the dictionary form.
        bool asWritten = single && char.IsUpper(query[0]) && !Translator.IsAllCaps(query);
        if (asWritten) _ = ShowArticleAsync(query, req);

        try
        {
            var r = await wordTask;
            if (req != _request) return;
            _curResult = r;
            if (r.Text.Length > 0) SetDefinable(CardTrans, r.Text); else CardTrans.Text = "—";
            bool hasBase = !string.IsNullOrEmpty(r.BaseForm) && !string.Equals(r.BaseForm, query, StringComparison.OrdinalIgnoreCase);
            if (hasBase && _curBase.Length == 0) SetBase(r.BaseForm!, req);
            if (single && !asWritten)
            {
                bool noun = r.BaseForm is { Length: > 0 } dictionaryForm ? char.IsUpper(dictionaryForm[0]) : Translator.IsAllCaps(query);
                if (noun)
                {
                    // Show a typed noun the way it is spelled ("kragen" → "Kragen"), unless it is already on the list as typed.
                    if (_typed && !hasBase && !App.Vocab.Contains(query))
                    {
                        _curText = r.BaseForm!;
                        RenderWord();
                        UpdateSaveButton();
                    }
                    _ = ShowArticleAsync(Translator.TitleCase(query), req);
                }
            }
            foreach (var group in r.Dict.Take(3))
            {
                var line = new TextBlock { FontSize = 13.5, TextWrapping = TextWrapping.Wrap, Margin = new Thickness(0, 2, 0, 0), Foreground = Soft };
                line.Inlines.Add(new Run(group.Pos + "   ") { Foreground = Muted, FontStyle = FontStyles.Italic });
                for (int i = 0; i < group.Terms.Count; i++)
                {
                    if (i > 0) line.Inlines.Add(new Run(", "));
                    AddDefinable(line, group.Terms[i]);
                }
                CardDict.Children.Add(line);
            }
            if (r.Offline)
                CardDict.Children.Add(new TextBlock
                {
                    Text = "from your offline dictionary",
                    FontSize = 11.5,
                    Foreground = Subtle,
                    Margin = new Thickness(0, 6, 0, 0),
                });
            if (_savedEntry is { Translation.Length: 0 })
            {
                _savedEntry.Translation = r.Text;
                SyncSavedEntry();
            }
        }
        catch (Exception ex)
        {
            if (req != _request) return;
            CardTrans.Text = ex is TranslatorBusyException
                ? "The translation service is limiting requests from your connection right now. Try again in a few minutes."
                : "Couldn't reach the translator. Check your internet connection.";
            CardTrans.Foreground = Warn;
            CardTrans.FontSize = 14;
        }

        if (sentenceTask != null)
        {
            try
            {
                var sr = await sentenceTask;
                if (req != _request) return;
                _curSentenceTr = sr.Text;
                CardSentenceTr.Text = sr.Text;
                if (_savedEntry is { ContextTranslation.Length: 0 })
                {
                    _savedEntry.ContextTranslation = sr.Text;
                    App.Vocab.Save();
                }
                if (_savedSentence is { Translation.Length: 0 })
                {
                    _savedSentence.Translation = sr.Text;
                    App.Vocab.Save();
                }
            }
            catch (Exception)
            {
                if (req != _request) return;
                CardSentenceTr.Text = _curResult?.Offline == true ? "Whole sentences need the online translator." : "";
            }
        }
    }

    private void RenderWord()
    {
        CardWord.Inlines.Clear();
        if (_curArticle.Length > 0)
            CardWord.Inlines.Add(new Run(_curArticle + " ") { Foreground = Subtle, FontWeight = FontWeights.Normal, FontSize = 17 });
        CardWord.Inlines.Add(new Run(_curText));
    }

    private void RenderLemma()
    {
        if (_curBase.Length == 0)
        {
            CardLemma.Visibility = Visibility.Collapsed;
            return;
        }
        string article = _curBaseArticle.Length > 0 ? _curBaseArticle + " " : "";
        CardLemma.Inlines.Clear();
        CardLemma.Inlines.Add(new Run($"base form: {article}{_curBase}"));
        if (_curBaseTr.Length > 0)
        {
            CardLemma.Inlines.Add(new Run("  =  "));
            AddDefinable(CardLemma, _curBaseTr);
        }
        CardLemma.Visibility = Visibility.Visible;
    }

    // ───────────────────────── Definitions of the translation ─────────────────────────

    private int _defRequest;

    private void SetDefinable(TextBlock block, string text)
    {
        block.Inlines.Clear();
        AddDefinable(block, text);
    }

    /// <summary>
    /// Adds a piece of translation to the card with each of its words clickable: a click explains the word, for the
    /// times when the translation is itself a word you don't know ("elegy"). Only when translating into English.
    /// </summary>
    private void AddDefinable(TextBlock block, string term)
    {
        if (!Translator.CanDefine)
        {
            block.Inlines.Add(new Run(term));
            return;
        }
        // Labels such as "[Br.]" and placeholders such as "sb." are not words to look up.
        string phrase = Regex.Replace(Regex.Replace(term, @"\[[^\]]*\]", " "), @"\s+", " ").Trim();
        int words = phrase.Count(c => c == ' ') + 1;
        foreach (Match piece in Regex.Matches(term, @"\[[^\]]*\]|[\p{L}][\p{L}\p{M}'’-]*|[^\p{L}\[]+|\["))
        {
            string value = piece.Value;
            bool word = char.IsLetter(value[0]) && value.Length > 1 && !value.EndsWith('.') && !(piece.Index + piece.Length < term.Length && term[piece.Index + piece.Length] == '.' && value.Length <= 3);
            var run = new Run(value);
            if (word)
            {
                run.Cursor = Cursors.Hand;
                run.ToolTip = "Click to see what this word means";
                run.MouseEnter += (_, _) => run.TextDecorations = TextDecorations.Underline;
                run.MouseLeave += (_, _) => run.TextDecorations = null;
                // A short phrase is tried whole first ("station house"), then the word that was clicked.
                string? whole = words is 2 or 3 && phrase != value ? phrase : null;
                run.MouseLeftButtonUp += (_, e) =>
                {
                    e.Handled = true;
                    _ = ShowDefinitionAsync(value, whole);
                };
            }
            block.Inlines.Add(run);
        }
    }

    private void HideDefinition()
    {
        _defRequest++;
        CardDef.Visibility = Visibility.Collapsed;
        CardDefBody.Children.Clear();
    }

    private async Task ShowDefinitionAsync(string word, string? phrase)
    {
        int req = ++_defRequest, card = _request;
        void Message(string text)
        {
            CardDefBody.Children.Clear();
            CardDefBody.Children.Add(new TextBlock { Text = text, FontSize = 13, Foreground = Muted, TextWrapping = TextWrapping.Wrap });
            CardDef.Visibility = Visibility.Visible;
        }

        Message($"Looking up “{word}”…");
        TranslationResult? found;
        try
        {
            found = phrase != null ? await App.Translator.DefineAsync(phrase) : null;
            found ??= await App.Translator.DefineAsync(word);
        }
        catch (Exception ex) when (ex is System.Net.Http.HttpRequestException or TaskCanceledException or System.Text.Json.JsonException)
        {
            if (req == _defRequest && card == _request) Message("Couldn't reach the dictionary. Check your internet connection.");
            return;
        }
        if (req != _defRequest || card != _request) return;
        if (found == null) { Message($"No definition found for “{word}”."); return; }

        CardDefBody.Children.Clear();
        var head = new TextBlock { FontSize = 14, TextWrapping = TextWrapping.Wrap };
        head.Inlines.Add(new Run(found.BaseForm ?? word) { Foreground = Brushes.White, FontWeight = FontWeights.SemiBold });
        if (found.Text.Length > 0) head.Inlines.Add(new Run($"   {word}: {found.Text}") { Foreground = Subtle, FontSize = 12 });
        var close = new TextBlock
        {
            Text = "\uE711", FontFamily = (FontFamily)FindResource("Icons"), FontSize = 10, Foreground = Subtle, Cursor = Cursors.Hand,
            Padding = new Thickness(6, 3, 0, 3), VerticalAlignment = VerticalAlignment.Top, ToolTip = "Hide the definition",
        };
        close.MouseLeftButtonUp += (_, e) => { e.Handled = true; HideDefinition(); };
        var top = new DockPanel();
        DockPanel.SetDock(close, Dock.Right);
        top.Children.Add(close);
        top.Children.Add(head);
        CardDefBody.Children.Add(top);

        foreach (var group in found.Dict.Take(2))
        {
            if (group.Pos.Length > 0)
                CardDefBody.Children.Add(new TextBlock { Text = group.Pos, FontSize = 12, FontStyle = FontStyles.Italic, Foreground = Muted, Margin = new Thickness(0, 5, 0, 0) });
            int n = 0;
            foreach (var definition in group.Terms.Take(group == found.Dict[0] ? 3 : 2))
            {
                var line = new TextBlock { FontSize = 13, TextWrapping = TextWrapping.Wrap, Foreground = Soft, Margin = new Thickness(0, 2, 0, 0) };
                if (group.Terms.Count > 1) line.Inlines.Add(new Run($"{++n}.  ") { Foreground = Subtle });
                line.Inlines.Add(new Run(definition));
                CardDefBody.Children.Add(line);
            }
        }
        CardDefBody.Children.Add(new TextBlock { Text = "from Wiktionary", FontSize = 11, Foreground = Subtle, Margin = new Thickness(0, 6, 0, 0) });
        CardDef.Visibility = Visibility.Visible;
    }

    /// <summary>Clicks a word of the translation, for the self-test, and reports what the card then says about it.</summary>
    public async Task<string> SimulateDefineAsync(string word)
    {
        await ShowDefinitionAsync(word, null);
        return string.Join(" | ", CardDefBody.Children.OfType<DockPanel>().SelectMany(d => d.Children.OfType<TextBlock>())
            .Concat(CardDefBody.Children.OfType<TextBlock>())
            .Select(t => t.Inlines.Count > 0 ? string.Concat(t.Inlines.OfType<Run>().Select(r => r.Text)) : t.Text)
            .Where(t => t.Length > 0 && t != "\uE711"));
    }

    private void SetBase(string baseForm, int req)
    {
        if (string.Equals(baseForm, _curBase, StringComparison.OrdinalIgnoreCase)) return;
        _curBase = baseForm;
        _curBaseTr = "";
        RenderLemma();
        _ = ShowBaseFormMeaningAsync(baseForm, req);
    }

    /// <summary>An inflected form on its own often translates oddly ("verschollenen" → "lost ones"); the dictionary form says it better.</summary>
    private async Task ShowBaseFormMeaningAsync(string baseForm, int req)
    {
        try
        {
            var r = await App.Translator.TranslateAsync(baseForm);
            if (req != _request || _curBase != baseForm) return;
            if (r.Text.Length == 0 || string.Equals(r.Text, baseForm, StringComparison.OrdinalIgnoreCase)) return;
            _curBaseTr = r.Text;
            RenderLemma();
            SyncSavedEntry();
        }
        catch
        {
            // The card already shows the base form itself; its meaning is a bonus.
        }
    }

    /// <summary>Looks up der/die/das. For "Klöstern" the article belongs to the base form ("das Kloster"), so it goes on that line.</summary>
    private async Task ShowArticleAsync(string word, int req)
    {
        try
        {
            var info = await App.Translator.ArticleAsync(word);
            if (req != _request || info == null) return;
            if (info.BaseForm == null)
            {
                _curArticle = info.Article;
                RenderWord();
            }
            else
            {
                SetBase(info.BaseForm, req);
                _curBaseArticle = info.Article;
                RenderLemma();
            }
            SyncSavedEntry();
        }
        catch
        {
            // No article is fine; the translation does not depend on it.
        }
    }

    private void SyncSavedEntry()
    {
        if (_savedEntry == null) return;
        _savedEntry.Article = _curArticle;
        _savedEntry.BaseForm = _curBase.Length > 0 ? _curBase : _curResult?.BaseForm;
        _savedEntry.Details = CurrentDetails();
        App.Vocab.Save();
    }

    private string CurrentDetails()
    {
        var parts = new List<string>();
        if (_curBase.Length > 0)
        {
            string article = _curBaseArticle.Length > 0 ? _curBaseArticle + " " : "";
            parts.Add(_curBaseTr.Length > 0 ? $"{article}{_curBase} = {_curBaseTr}" : $"{article}{_curBase}");
        }
        if (_curResult != null)
            parts.AddRange(_curResult.Dict.Take(3).Select(g => $"{g.Pos}: {string.Join(", ", g.Terms)}"));
        return string.Join("; ", parts);
    }

    private void PositionCard()
    {
        if (Card.Visibility != Visibility.Visible || _anchor.IsEmpty) return;
        const double gap = 12, edge = 12, tooFar = 320;
        double W = Root.ActualWidth, H = Root.ActualHeight;
        double w = Card.ActualWidth > 0 ? Card.ActualWidth : Card.Width, h = Card.ActualHeight;
        double x = Math.Clamp(_anchor.Left, edge, Math.Max(edge, W - w - edge));
        double y;

        // First choice: just outside the paragraph, so the lines around the word stay readable.
        var para = _paraRect.IsEmpty ? _anchor : _paraRect;
        double belowPara = para.Bottom + gap, abovePara = para.Top - gap - h;
        double belowDist = belowPara + h <= H - edge ? belowPara - _anchor.Bottom : double.MaxValue;
        double aboveDist = abovePara >= edge ? _anchor.Top - (abovePara + h) : double.MaxValue;

        if (Math.Min(belowDist, aboveDist) <= tooFar)
        {
            y = belowDist <= aboveDist ? belowPara : abovePara;
        }
        else if (para.Right + gap + w <= W - edge || para.Left - gap - w >= edge)
        {
            // Beside the paragraph, level with the word.
            x = para.Right + gap + w <= W - edge ? para.Right + gap : para.Left - gap - w;
            y = Math.Clamp(_anchor.Top - 16, edge, Math.Max(edge, H - h - edge));
        }
        else
        {
            // A wall of text: sit directly under (or over) the word itself.
            double below = _anchor.Bottom + gap, above = _anchor.Top - gap - h;
            y = below + h <= H - edge ? below : above >= edge ? above : Math.Max(edge, H - h - edge);
        }

        Canvas.SetLeft(Card, x);
        Canvas.SetTop(Card, y);
    }

    private void Card_SizeChanged(object sender, SizeChangedEventArgs e) => PositionCard();

    private void UpdateSaveButton()
    {
        bool saved = App.Vocab.Contains(_curText);
        SaveIcon.Text = saved ? "\uE735" : "\uE734";
        SaveIcon.Foreground = saved ? Amber : Brushes.White;
        SaveBtn.ToolTip = saved ? "Saved. Click to remove it (S)" : "Save to your word list (S)";

        bool sentenceSaved = _curSentence.Length > 0 && App.Vocab.Contains(_curSentence);
        SaveSentenceIcon.Text = sentenceSaved ? "\uE735" : "\uE734";
        SaveSentenceIcon.Foreground = sentenceSaved ? Amber : Brushes.White;
        SaveSentenceBtn.ToolTip = sentenceSaved ? "Sentence saved. Click to remove it (Shift+S)" : "Save the whole sentence (Shift+S)";
    }

    /// <summary>Puts the whole sentence on the list as an entry of its own (the word entry keeps it as context either way).</summary>
    private void ToggleSaveSentence()
    {
        if (Card.Visibility != Visibility.Visible || _curSentence.Length == 0) return;
        if (App.Vocab.Contains(_curSentence))
        {
            App.Vocab.Remove(_curSentence);
            _savedSentence = null;
        }
        else
        {
            _savedSentence = new VocabEntry
            {
                Word = _curSentence,
                Lang = App.Settings.SourceLang,
                Translation = _curSentenceTr,
                Source = _cap.SourceTitle,
                Added = DateTime.Now,
            };
            App.Vocab.Add(_savedSentence);
        }
        UpdateSaveButton();
        UpdateListButton();
    }

    private void UpdateListButton() => ListBtnText.Text = $"Word list ({App.Vocab.Items.Count})";

    private void ToggleSave()
    {
        if (Card.Visibility != Visibility.Visible || _curText.Length == 0) return;
        if (App.Vocab.Contains(_curText))
        {
            App.Vocab.Remove(_curText);
            _savedEntry = null;
        }
        else
        {
            _savedEntry = new VocabEntry
            {
                Word = _curText,
                Lang = App.Settings.SourceLang,
                Article = _curArticle,
                BaseForm = _curBase.Length > 0 ? _curBase : _curResult?.BaseForm,
                Translation = _curResult?.Text ?? "",
                Details = CurrentDetails(),
                Context = _curSentence,
                ContextTranslation = _curSentenceTr,
                Source = _cap.SourceTitle,
                Added = DateTime.Now,
            };
            App.Vocab.Add(_savedEntry);
        }
        UpdateSaveButton();
        UpdateListButton();
        RestyleAll();
    }

    private async Task SpeakAsync()
    {
        try { await Speaker.SpeakAsync(_curText); }
        catch { /* no voice available: stay silent */ }
    }

    private void SaveBtn_Click(object sender, RoutedEventArgs e) => ToggleSave();
    private void SaveSentenceBtn_Click(object sender, RoutedEventArgs e) => ToggleSaveSentence();
    private void SpeakBtn_Click(object sender, RoutedEventArgs e) => _ = SpeakAsync();
    private void CloseBtn_Click(object sender, RoutedEventArgs e) => CloseOverlay();
    private void RefreshBtn_Click(object sender, RoutedEventArgs e) => _ = RefreshAsync();

    private void ListBtn_Click(object sender, RoutedEventArgs e)
    {
        _restoreForeground = false;
        CloseOverlay();
        ((App)Application.Current).ShowMain();
    }

    // ───────────────────────── Self-test helpers ─────────────────────────

    /// <summary>Selects words by their text, as if the player had clicked (or dragged from first to last).</summary>
    public async Task<bool> SimulateSelectAsync(string first, string? last, bool save, bool saveSentence = false)
    {
        if (_text == null) return false;
        var start = _text.Words.FirstOrDefault(w => string.Equals(TokenOf(w).Clean, first, StringComparison.OrdinalIgnoreCase));
        if (start == null) return false;
        int a = start.Token, b = a;
        if (last != null)
        {
            var end = _text.Words.FirstOrDefault(w => w.Para == start.Para && w.Token >= a && string.Equals(TokenOf(w).Clean, last, StringComparison.OrdinalIgnoreCase));
            if (end == null) return false;
            b = end.Token;
        }
        SetSelection((start.Para, a, b));
        await ShowCardAsync();
        if (save && !App.Vocab.Contains(_curText)) ToggleSave();
        if (saveSentence && !App.Vocab.Contains(_curSentence)) ToggleSaveSentence();
        return true;
    }

    /// <summary>Types into the lookup box and presses Enter.</summary>
    public async Task SimulateTypeAsync(string text, bool save)
    {
        LookupBox.Text = text;
        await LookupTypedAsync();
        if (save && !App.Vocab.Contains(_curText)) ToggleSave();
    }

    /// <summary>Presses and releases the left mouse button on the word layer, wherever the pointer happens to be.</summary>
    public void SimulateClick()
    {
        foreach (var routed in new[] { MouseLeftButtonDownEvent, MouseLeftButtonUpEvent })
            WordLayer.RaiseEvent(new MouseButtonEventArgs(Mouse.PrimaryDevice, Environment.TickCount, MouseButton.Left) { RoutedEvent = routed });
    }

    public string DescribeText()
    {
        if (_text == null) return "(nothing read)";
        var sb = new System.Text.StringBuilder();
        for (int p = 0; p < _text.Paragraphs.Count; p++)
            sb.AppendLine($"[{p}] {_text.Join(p, 0, _text.Paragraphs[p].Tokens.Count - 1)}");
        return sb.ToString();
    }

    public void SaveSnapshot(string path)
    {
        Root.UpdateLayout();
        var rtb = new RenderTargetBitmap((int)Root.ActualWidth, (int)Root.ActualHeight, 96, 96, PixelFormats.Pbgra32);
        rtb.Render(Root);
        var enc = new PngBitmapEncoder();
        enc.Frames.Add(BitmapFrame.Create(rtb));
        using var fs = File.Create(path);
        enc.Save(fs);
    }
}
