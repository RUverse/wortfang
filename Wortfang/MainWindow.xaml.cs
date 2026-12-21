using System.ComponentModel;
using System.Diagnostics;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Data;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;

namespace Wortfang;

/// <summary>Word list, practice cards and settings. Closing it only hides it; the app lives in the tray.</summary>
public partial class MainWindow : Window
{
    private static readonly KeyValuePair<double, string>[] Scales =
    {
        new(0, "Automatic"), new(1, "Normal (fastest)"), new(1.5, "Enlarged 1.5×"), new(2, "Enlarged 2× (small text)"),
    };

    private readonly ICollectionView _view;
    private readonly Random _rng = new();
    private bool _loading = true;
    private bool _capturingHotkey;
    private VocabEntry? _card;

    private static App TheApp => (App)Application.Current;

    public MainWindow()
    {
        InitializeComponent();

        _view = CollectionViewSource.GetDefaultView(App.Vocab.Items);
        _view.Filter = Matches;
        _view.SortDescriptions.Add(new SortDescription(nameof(VocabEntry.Added), ListSortDirection.Descending));
        WordGrid.ItemsSource = _view;
        App.Vocab.Items.CollectionChanged += (_, _) => RefreshCounts();

        // Languages Windows cannot read yet stay selectable, so the hint can explain how to add them.
        SourceBox.ItemsSource = Languages.Learnable
            .Select(l => new KeyValuePair<string, string>(l.Code, OcrService.IsLanguageAvailable(l.Code) ? l.Name : $"{l.Name}  (not installed)"))
            .ToList();
        SourceBox.SelectedValue = App.Settings.SourceLang;
        LangBox.ItemsSource = Languages.Targets;
        LangBox.SelectedValue = App.Settings.TargetLang;
        ScaleBox.ItemsSource = Scales;
        ScaleBox.SelectedValue = App.Settings.OcrScale;
        if (ScaleBox.SelectedIndex < 0) ScaleBox.SelectedIndex = 0;

        ApplySourceLanguage();

        EmptyClickBox.IsChecked = App.Settings.CloseOnEmptyClick;
        DimSlider.Value = App.Settings.Dim;
        DimText.Text = $"{App.Settings.Dim:P0}";
        DataPathText.Text = App.DataDir;

        RefreshHotkeyTexts();
        RefreshCounts();
        RefreshDictionary();
        _loading = false;
    }

    protected override void OnClosing(CancelEventArgs e)
    {
        if (App.Quitting || Application.Current.Dispatcher.HasShutdownStarted) return;
        // Keep running in the tray so the hotkey keeps working.
        if (_capturingHotkey) EndHotkeyCapture();
        e.Cancel = true;
        Hide();
        TheApp.NotifyHiddenToTray();
    }

    /// <summary>Everything that depends on the language being learned: sample line, voices, and the "can't read it" warning.</summary>
    private void ApplySourceLanguage()
    {
        string code = App.Settings.SourceLang;
        SampleText.Text = Languages.Get(code).Sample;

        var voices = Speaker.VoicesFor(code);
        VoiceBox.ItemsSource = voices;
        VoiceBox.SelectedItem = voices.Contains(App.Settings.Voice ?? "") ? App.Settings.Voice : voices.FirstOrDefault();
        VoiceBox.IsEnabled = voices.Count > 0;

        bool readable = OcrService.IsLanguageAvailable(code);
        SourceHint.Text = readable ? "The language your game is in." : Languages.MissingOcrHelp(code);
        SourceHint.Foreground = readable ? (TryFindResource("TextFillColorSecondaryBrush") as Brush ?? Brushes.Gray) : WarningText.Foreground;
        if (readable) HideWarning(_ocrWarning);
        else ShowWarning(_ocrWarning = Languages.MissingOcrHelp(code));
        RefreshDictionary();
    }

    private string _ocrWarning = "";

    private void HideWarning(string text)
    {
        if (text.Length > 0 && WarningText.Text == text) WarningText.Visibility = Visibility.Collapsed;
    }

    private void ShowWarning(string text)
    {
        WarningText.Text = text;
        WarningText.Visibility = Visibility.Visible;
    }

    public void ShowHotkeyProblem() =>
        ShowWarning($"The hotkey {App.HotkeyText} is already used by another program. Pick a different one under Settings.");

    private void TryOverlay_Click(object sender, RoutedEventArgs e) => TheApp.DelayedOverlay();

    // ───────────────────────── Word list ─────────────────────────

    private bool Matches(object item)
    {
        var q = SearchBox.Text.Trim();
        if (q.Length == 0) return true;
        var e = (VocabEntry)item;
        return e.Word.Contains(q, StringComparison.OrdinalIgnoreCase)
               || e.Translation.Contains(q, StringComparison.OrdinalIgnoreCase)
               || e.Context.Contains(q, StringComparison.OrdinalIgnoreCase);
    }

    private void RefreshCounts()
    {
        int n = App.Vocab.Items.Count;
        CountText.Text = n == 1 ? "1 word" : $"{n} words";
        EmptyState.Visibility = n == 0 ? Visibility.Visible : Visibility.Collapsed;
        if (Tabs.SelectedIndex == 1) RefreshPractice();
    }

    private void SearchBox_TextChanged(object sender, TextChangedEventArgs e)
    {
        if (!_loading) _view.Refresh();
    }

    private void WordGrid_SelectionChanged(object sender, SelectionChangedEventArgs e) =>
        DeleteBtn.IsEnabled = WordGrid.SelectedItems.Count > 0;

    private void WordGrid_CellEditEnding(object? sender, DataGridCellEditEndingEventArgs e) =>
        Dispatcher.BeginInvoke(() => App.Vocab.Save(), DispatcherPriority.Background);

    private void WordGrid_PreviewKeyDown(object sender, KeyEventArgs e)
    {
        if (e.Key == Key.Delete && e.OriginalSource is not TextBox)
        {
            DeleteSelected();
            e.Handled = true;
        }
    }

    private void Delete_Click(object sender, RoutedEventArgs e) => DeleteSelected();

    private void DeleteSelected()
    {
        var selected = WordGrid.SelectedItems.OfType<VocabEntry>().ToList();
        if (selected.Count == 0) return;
        if (selected.Count > 1 &&
            MessageBox.Show(this, $"Remove {selected.Count} words from your list?", "Wortfang", MessageBoxButton.OKCancel) != MessageBoxResult.OK)
            return;
        foreach (var entry in selected) App.Vocab.Remove(entry.Word);
    }

    private void Export_Click(object sender, RoutedEventArgs e)
    {
        if (App.Vocab.Items.Count == 0)
        {
            MessageBox.Show(this, "There is nothing to export yet.", "Wortfang");
            return;
        }
        var dialog = new Microsoft.Win32.SaveFileDialog
        {
            Title = "Export word list",
            FileName = "wortfang-words.txt",
            Filter = "Tab-separated text for Anki (*.txt)|*.txt|All files|*.*",
        };
        if (dialog.ShowDialog(this) != true) return;
        App.Vocab.ExportTsv(dialog.FileName);
        MessageBox.Show(this,
            "Saved. In Anki choose File → Import and pick this file.\nThe columns are: word, translation, sentence, sentence translation.",
            "Wortfang");
    }

    // ───────────────────────── Practice ─────────────────────────

    private void Tabs_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (e.Source == Tabs && Tabs.SelectedIndex == 1) RefreshPractice();
    }

    private void RefreshPractice()
    {
        bool any = App.Vocab.Items.Count > 0;
        PracticeEmpty.Visibility = any ? Visibility.Collapsed : Visibility.Visible;
        PracticePanel.Visibility = any ? Visibility.Visible : Visibility.Collapsed;
        if (any && (_card == null || !App.Vocab.Items.Contains(_card))) NextCard();
    }

    private void NextCard()
    {
        var pool = App.Vocab.Items.Where(i => i != _card || App.Vocab.Items.Count == 1).ToList();
        if (pool.Count == 0) { _card = null; return; }

        // Words you keep missing come up more often.
        var weights = pool.Select(i => Math.Clamp(3 + i.Wrong * 2 - i.Right, 1, 12)).ToList();
        int roll = _rng.Next(weights.Sum());
        int pick = 0;
        while (roll >= weights[pick]) roll -= weights[pick++];
        _card = pool[pick];

        PWord.Inlines.Clear();
        if (_card.ArticlePrefix.Length > 0)
            PWord.Inlines.Add(new System.Windows.Documents.Run(_card.ArticlePrefix) { FontSize = 22, FontWeight = FontWeights.Normal, Foreground = PContext.Foreground });
        PWord.Inlines.Add(new System.Windows.Documents.Run(_card.Word));
        PContext.Text = _card.Context;
        PContext.Visibility = _card.Context.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
        PAnswer.Visibility = Visibility.Hidden;
        ShowAnswerBtn.Visibility = Visibility.Visible;
        MissedBtn.Visibility = KnewBtn.Visibility = Visibility.Collapsed;

        int known = App.Vocab.Items.Count(i => i.Right > i.Wrong);
        PracticeStats.Text = $"{App.Vocab.Items.Count} words on your list  ·  {known} you usually know";
    }

    private void ShowAnswer_Click(object sender, RoutedEventArgs e)
    {
        if (_card == null) return;
        PTrans.Text = _card.Translation.Length > 0 ? _card.Translation : "—";
        var details = _card.Details;
        if (!string.IsNullOrEmpty(_card.BaseForm) && !string.Equals(_card.BaseForm, _card.Word, StringComparison.OrdinalIgnoreCase))
            details = $"base form: {_card.BaseForm}" + (details.Length > 0 ? "   ·   " + details : "");
        PDetails.Text = details;
        PContextTr.Text = _card.ContextTranslation;
        PAnswer.Visibility = Visibility.Visible;
        ShowAnswerBtn.Visibility = Visibility.Collapsed;
        MissedBtn.Visibility = KnewBtn.Visibility = Visibility.Visible;
    }

    private void Knew_Click(object sender, RoutedEventArgs e) => Grade(true);
    private void Missed_Click(object sender, RoutedEventArgs e) => Grade(false);

    private void Grade(bool knew)
    {
        if (_card == null) return;
        if (knew) _card.Right++; else _card.Wrong++;
        App.Vocab.Save();
        NextCard();
    }

    // ───────────────────────── Settings ─────────────────────────

    private void RefreshHotkeyTexts()
    {
        HeaderHotkey.Text = App.HotkeyText;
        HotkeyBox.Text = App.HotkeyText;
        ResetHotkeyBtn.IsEnabled = _capturingHotkey
            || App.Settings.HotkeyModifiers != AppSettings.DefaultHotkeyModifiers || App.Settings.HotkeyVk != AppSettings.DefaultHotkeyVk;
    }

    private void ResetHotkey_Click(object sender, RoutedEventArgs e)
    {
        _capturingHotkey = false;
        var previous = (App.Settings.HotkeyModifiers, App.Settings.HotkeyVk);
        App.Settings.HotkeyModifiers = AppSettings.DefaultHotkeyModifiers;
        App.Settings.HotkeyVk = AppSettings.DefaultHotkeyVk;
        if (TheApp.RegisterHotkey())
        {
            App.Settings.Save();
            WarningText.Visibility = Visibility.Collapsed;
            EndHotkeyCapture($"Back to the default, {App.HotkeyText}.");
        }
        else
        {
            (App.Settings.HotkeyModifiers, App.Settings.HotkeyVk) = previous;
            EndHotkeyCapture("The default is taken by another program right now, so your hotkey was kept.");
        }
    }

    private void EmptyClickBox_Changed(object sender, RoutedEventArgs e)
    {
        if (_loading) return;
        App.Settings.CloseOnEmptyClick = EmptyClickBox.IsChecked == true;
        App.Settings.Save();
    }

    private void ChangeHotkey_Click(object sender, RoutedEventArgs e)
    {
        if (_capturingHotkey) { EndHotkeyCapture(); return; }
        _capturingHotkey = true;
        TheApp.UnregisterHotkey();
        HotkeyBox.Text = "Press keys or a mouse button…";
        ResetHotkeyBtn.IsEnabled = true;
        ChangeHotkeyBtn.Content = "Cancel";
        HotkeyHint.Text = "Hold Ctrl, Alt or Shift and press a key. A single F-key, a mouse side button or the middle button works too.";
    }

    private void EndHotkeyCapture(string? hint = null)
    {
        _capturingHotkey = false;
        bool ok = TheApp.RegisterHotkey();
        ChangeHotkeyBtn.Content = "Change…";
        HotkeyHint.Text = hint ?? (ok
            ? "Pick something your game doesn't use. The same keys close the overlay again."
            : "That combination is taken by another program. Please choose a different one.");
        RefreshHotkeyTexts();
    }

    protected override void OnPreviewKeyDown(KeyEventArgs e)
    {
        if (!_capturingHotkey)
        {
            base.OnPreviewKeyDown(e);
            return;
        }

        e.Handled = true;
        var key = e.Key == Key.System ? e.SystemKey : e.Key;
        if (key is Key.LeftCtrl or Key.RightCtrl or Key.LeftAlt or Key.RightAlt or Key.LeftShift or Key.RightShift
            or Key.LWin or Key.RWin or Key.ImeProcessed or Key.DeadCharProcessed or Key.None)
            return;
        if (key == Key.Escape) { EndHotkeyCapture(); return; }

        uint mods = 0;
        var held = Keyboard.Modifiers;
        if (held.HasFlag(ModifierKeys.Control)) mods |= Native.MOD_CONTROL;
        if (held.HasFlag(ModifierKeys.Alt)) mods |= Native.MOD_ALT;
        if (held.HasFlag(ModifierKeys.Shift)) mods |= Native.MOD_SHIFT;

        bool standalone = key is >= Key.F1 and <= Key.F24 or Key.Pause or Key.Scroll or Key.Insert or Key.Home or Key.End or Key.PageUp or Key.PageDown;
        if (mods == 0 && !standalone)
        {
            HotkeyHint.Text = "A plain key would get in the way of typing. Hold Ctrl, Alt or Shift with it.";
            return;
        }

        ApplyHotkey(mods, KeyInterop.VirtualKeyFromKey(key));
    }

    /// <summary>A side or middle mouse button can be the hotkey too, with or without Ctrl, Alt or Shift.</summary>
    protected override void OnPreviewMouseDown(MouseButtonEventArgs e)
    {
        int vk = e.ChangedButton switch
        {
            MouseButton.XButton1 => Native.VK_XBUTTON1,
            MouseButton.XButton2 => Native.VK_XBUTTON2,
            MouseButton.Middle => Native.VK_MBUTTON,
            _ => 0, // left and right clicks stay ordinary clicks, so Cancel still works
        };
        if (!_capturingHotkey || vk == 0)
        {
            base.OnPreviewMouseDown(e);
            return;
        }

        e.Handled = true;
        uint mods = 0;
        var held = Keyboard.Modifiers;
        if (held.HasFlag(ModifierKeys.Control)) mods |= Native.MOD_CONTROL;
        if (held.HasFlag(ModifierKeys.Alt)) mods |= Native.MOD_ALT;
        if (held.HasFlag(ModifierKeys.Shift)) mods |= Native.MOD_SHIFT;
        ApplyHotkey(mods, vk);
    }

    private void ApplyHotkey(uint mods, int vk)
    {
        var previous = (App.Settings.HotkeyModifiers, App.Settings.HotkeyVk);
        App.Settings.HotkeyModifiers = mods;
        App.Settings.HotkeyVk = vk;
        _capturingHotkey = false;
        if (TheApp.RegisterHotkey())
        {
            App.Settings.Save();
            WarningText.Visibility = Visibility.Collapsed;
            EndHotkeyCapture(App.IsMouseHotkey(vk)
                ? "While Wortfang runs, this mouse button only opens and closes the overlay; other programs no longer see it."
                : null);
        }
        else
        {
            (App.Settings.HotkeyModifiers, App.Settings.HotkeyVk) = previous;
            EndHotkeyCapture("That combination is taken by another program, so the old hotkey was kept.");
        }
    }

    private void SourceBox_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_loading || SourceBox.SelectedValue is not string lang) return;
        App.Settings.SourceLang = lang;
        // Translating a language into itself helps nobody: move the other box out of the way.
        if (App.Settings.TargetLang == lang)
        {
            App.Settings.TargetLang = lang == "en" ? "de" : "en";
            _loading = true;
            LangBox.SelectedValue = App.Settings.TargetLang;
            _loading = false;
        }
        App.Settings.Save();
        _loading = true;
        ApplySourceLanguage();
        _loading = false;
    }

    private void LangBox_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_loading || LangBox.SelectedValue is not string lang) return;
        if (lang == App.Settings.SourceLang)
        {
            // Same as the language being learned: keep the previous choice.
            _loading = true;
            LangBox.SelectedValue = App.Settings.TargetLang;
            _loading = false;
            return;
        }
        App.Settings.TargetLang = lang;
        App.Settings.Save();
        RefreshDictionary();
    }

    private void ScaleBox_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_loading || ScaleBox.SelectedValue is not double scale) return;
        App.Settings.OcrScale = scale;
        App.Settings.Save();
    }

    private void VoiceBox_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_loading || VoiceBox.SelectedItem is not string voice) return;
        App.Settings.Voice = voice;
        App.Settings.Save();
    }

    private async void TestVoice_Click(object sender, RoutedEventArgs e)
    {
        var sample = Languages.Get(App.Settings.SourceLang).Sample.Trim('„', '“', '”', '«', '»', ' ');
        int stop = sample.IndexOfAny(new[] { '.', '!', '?' });
        try { await Speaker.SpeakAsync(stop > 0 ? sample[..(stop + 1)] : sample); }
        catch { /* no voice installed */ }
    }

    private void DimSlider_ValueChanged(object sender, RoutedPropertyChangedEventArgs<double> e)
    {
        if (_loading) return;
        App.Settings.Dim = Math.Round(DimSlider.Value, 2);
        DimText.Text = $"{App.Settings.Dim:P0}";
        App.Settings.Save();
    }

    // ───────────────────────── Offline dictionary ─────────────────────────

    private CancellationTokenSource? _dictionaryDownload;

    private static string PairName =>
        $"{Languages.NameOf(App.Settings.SourceLang)} → {Languages.Targets.FirstOrDefault(t => t.Key == App.Settings.TargetLang).Value ?? App.Settings.TargetLang}";

    private void RefreshDictionary()
    {
        if (_dictionaryDownload != null) return; // a download is reporting its own progress
        var info = App.Translator.Offline.Installed(App.Settings.SourceLang, App.Settings.TargetLang);
        DictBtn.IsEnabled = true;
        if (info != null)
        {
            DictBtn.Content = "Remove";
            DictStatus.Text = $"{PairName} is installed ({info.Headwords:N0} entries, from FreeDict). Single words now work without the internet, "
                              + "and when the online translator refuses. Whole sentences still need it.";
        }
        else
        {
            DictBtn.Content = "Download";
            DictStatus.Text = $"Get a free {PairName} dictionary from FreeDict, so single words work without the internet "
                              + "and when the online translator refuses. Whole sentences still need it.";
        }
    }

    private async void DictBtn_Click(object sender, RoutedEventArgs e)
    {
        if (_dictionaryDownload != null) { _dictionaryDownload.Cancel(); return; }
        string source = App.Settings.SourceLang, target = App.Settings.TargetLang;
        var dictionary = App.Translator.Offline;

        if (dictionary.Installed(source, target) != null)
        {
            try { dictionary.Remove(source, target); }
            catch (Exception ex) { DictStatus.Text = "Couldn't remove it: " + ex.Message; return; }
            RefreshDictionary();
            return;
        }

        string? problem = null;
        _dictionaryDownload = new CancellationTokenSource();
        DictBtn.Content = "Cancel";
        try
        {
            await dictionary.InstallAsync(source, target, new Progress<string>(step => DictStatus.Text = step), _dictionaryDownload.Token);
        }
        catch (OperationCanceledException) { }
        catch (Exception ex)
        {
            problem = ex is InvalidOperationException or InvalidDataException
                ? ex.Message
                : "Couldn't download the dictionary. Check your internet connection and try again.";
        }
        finally
        {
            _dictionaryDownload.Dispose();
            _dictionaryDownload = null;
        }
        RefreshDictionary();
        if (problem != null) DictStatus.Text = problem;
    }

    private void OpenData_Click(object sender, RoutedEventArgs e)
    {
        try { Process.Start(new ProcessStartInfo("explorer.exe", $"\"{App.DataDir}\"") { UseShellExecute = true }); }
        catch { }
    }

    // ───────────────────────── Self-test helper ─────────────────────────

    public void SaveSnapshot(string path, int tab)
    {
        Tabs.SelectedIndex = tab;
        UpdateLayout();
        var root = (FrameworkElement)Content;
        var rtb = new RenderTargetBitmap((int)ActualWidth, (int)ActualHeight, 96, 96, PixelFormats.Pbgra32);
        var visual = new DrawingVisual();
        using (var dc = visual.RenderOpen())
        {
            dc.DrawRectangle(new SolidColorBrush(Color.FromRgb(0x20, 0x20, 0x20)), null, new Rect(0, 0, ActualWidth, ActualHeight));
            dc.DrawRectangle(new VisualBrush(root) { Stretch = Stretch.None, AlignmentX = AlignmentX.Left, AlignmentY = AlignmentY.Top }, null,
                new Rect(root.Margin.Left, root.Margin.Top, root.ActualWidth, root.ActualHeight));
        }
        rtb.Render(visual);
        var enc = new PngBitmapEncoder();
        enc.Frames.Add(BitmapFrame.Create(rtb));
        using var fs = File.Create(path);
        enc.Save(fs);
    }
}
