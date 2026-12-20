using System.Media;
using Windows.Media.SpeechSynthesis;

namespace Wortfang;

/// <summary>Reads a word aloud with a Windows voice for the language being learned.</summary>
public static class Speaker
{
    private static SpeechSynthesizer? _synth;
    private static SoundPlayer? _player;

    public static List<string> VoicesFor(string lang) =>
        SpeechSynthesizer.AllVoices
            .Where(v => v.Language.StartsWith(lang, StringComparison.OrdinalIgnoreCase))
            .Select(v => v.DisplayName)
            .ToList();

    public static async Task SpeakAsync(string text)
    {
        if (string.IsNullOrWhiteSpace(text)) return;
        var lang = App.Settings.SourceLang;
        var voices = SpeechSynthesizer.AllVoices.Where(v => v.Language.StartsWith(lang, StringComparison.OrdinalIgnoreCase)).ToList();
        var voice = voices.FirstOrDefault(v => v.DisplayName == App.Settings.Voice) ?? voices.FirstOrDefault();
        if (voice == null) return;

        _synth ??= new SpeechSynthesizer();
        _synth.Voice = voice;
        using var stream = await _synth.SynthesizeTextToStreamAsync(text);
        var ms = new MemoryStream();
        await stream.AsStreamForRead().CopyToAsync(ms);
        ms.Position = 0;

        _player?.Stop();
        _player?.Dispose();
        _player = new SoundPlayer(ms);
        _player.Play();
    }
}
