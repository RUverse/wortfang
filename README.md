# Wortfang

**Improve your German with the games and videos that interest you.**

Press a hotkey and every word on your screen becomes clickable. Click one to see what it means, in the sentence you found it in, and save it for later. No switching to a translator.

Wortfang reads the screen itself, so it works on whatever is showing: any game, YouTube subtitles, a film, a website, a PDF. Nothing has to support it.

![The overlay on a game dialogue: the clicked word with its article, translation and sentence](docs/overlay.jpg)

## Who it is for

Wortfang is for learners who already know some German and want to get better by using it. If you can follow a simple sentence but keep running into words you don't know, it lets you play a game or watch a video you actually care about without the lookups killing the fun.

It does not teach German from zero. It has no lessons and no grammar course; it only makes real German easier to read.

## What you get

- **Click a word** for its translation, other meanings, dictionary form and, for nouns, its article (*der*, *die*, *das*).
- **See the sentence translated too**, so you can tell which meaning applies here.
- **Drag across words** to translate a phrase, such as an idiom or a separable verb.
- **Type a word** into the box at the top left when the game draws it in a way the reader can't pick up.
- **Hear it** read aloud.
- **Don't know the English word either?** Click it on the card for its definition (when translating into English).
- **Keep working offline**: download a free dictionary in Settings and single words still translate without the internet.
- **Save words and sentences** to a list, then practise them as flashcards or export them to Anki. Saved words are highlighted the next time they appear.

## Get started

**Download it** from the [latest release](https://github.com/RUverse/wortfang/releases/latest): an `.exe` for Windows 10 or 11 and a `.dmg` for macOS 14 or later. The release page says how to get past the warning each system shows for an unsigned app. Or build it yourself:

### Windows

You need Windows 10 or 11 with German added as a language, and the [.NET 9 SDK](https://dotnet.microsoft.com/download/dotnet/9.0) to build.

```powershell
./tools/build.ps1 -Publish
```

This produces `app/Wortfang.exe`. Run it; it lives in the system tray.

### macOS

You need macOS 14 (Sonoma) or later, and Xcode or its Command Line Tools to build.

```sh
macos/tools/build-app.sh
```

This produces `macos/app/Wortfang.app`. Move it to Applications and open it; it lives in the menu bar. The first time you open the overlay, macOS asks whether Wortfang may see your screen: turn it on under **System Settings → Privacy & Security → Screen & System Audio Recording**, then quit and reopen Wortfang.

The build is signed ad hoc, not by a registered developer. If you download it instead of building it, macOS refuses to open it at first: try once, then choose **Open Anyway** under **System Settings → Privacy & Security**.

### Using it

1. Open something in German: a game, or a video with German subtitles.
2. Press **Alt + T** (**⌥T** on a Mac). The screen freezes and the words light up.
3. Click a word. **S** saves it, **Shift + S** saves the sentence, **P** reads it aloud.
4. If the screen has moved on, press **R** to read it again without leaving the overlay.
5. Press **Esc** or the hotkey again to go back.

The hotkey can be changed in Settings. It can also be a side or middle mouse button; on a Mac that needs one more permission, under **System Settings → Privacy & Security → Accessibility**.

On Windows, use **Borderless** or **Windowed** display mode in a game. In a video, pause first, so it doesn't play on while you read.

## Other languages

German is what Wortfang was built for, but under **Settings** you can also learn English, French, Spanish, Italian, Portuguese, Dutch, Polish, Russian or Turkish, and translate into the language you know best. Windows must be able to read the language you are learning: add it under **Windows Settings → Time & language → Language & region**. On a Mac, text recognition for these languages comes with macOS; Settings marks any your version can't read. Noun articles are German only.

## Good to know

- **Exclusive fullscreen games do not work on Windows.** Windows minimises a game in that mode when another window appears. On a Mac the overlay also opens over full-screen games and videos.
- **Nothing is paused for you.** The game or video keeps running behind the frozen picture, so pause it, or open the overlay during dialogue or in a menu.
- **Some streaming services block screen capture.** Netflix and similar services can show up as a black picture, depending on the browser. In that case there is nothing for Wortfang to read.
- **A word on its own can translate oddly.** Trust the sentence translation, or drag across the phrase.
- **Privacy:** reading the screen happens on your computer. Only the word you click and its sentence are sent to Google Translate, and German nouns to German Wiktionary for the article. If Google refuses, the same text goes to MyMemory instead, and an English word you click for its definition goes to English Wiktionary. There is no account and no telemetry.
- **The translator is unofficial.** Wortfang uses Google Translate's free web endpoint, which can change or limit requests without notice. When it limits you, Wortfang switches to a second Google route and then to MyMemory, whose answers are plainer: no dictionary form and no other meanings.
- **Offline dictionary.** Settings can download a dictionary from [FreeDict](https://freedict.org) (German–English is about 20 MB, over 500,000 entries). It answers single words and set phrases when the online translator can't; whole sentences still need the internet. The dictionary is downloaded to your computer and is not part of this repository; it keeps its own licence, which is saved next to it.
- **Your words** are stored in `%APPDATA%\Wortfang\wordlist.json` on Windows and `~/Library/Application Support/Wortfang/wordlist.json` on a Mac. The file is the same on both, so you can copy your list across.

## Development

The Windows app is a single WPF app in [`Wortfang/`](Wortfang). `./tools/run-tests.ps1` runs the overlay against a generated mock game screen; it needs German text recognition and an internet connection.

The Mac app is a Swift package in [`macos/`](macos): AppKit and SwiftUI, with Vision for text recognition and ScreenCaptureKit for the screenshot. `swift test --package-path macos` runs the unit tests; `macos/tools/run-tests.sh` runs the same mock-screen checks as the Windows script (`--ocr-only` skips the ones that need the internet). Reading order, sentences, the translator and the offline dictionary live in [`macos/Sources/WortfangCore`](macos/Sources/WortfangCore), ported from `ScreenText.cs`, `Translator.cs` and `OfflineDictionary.cs`; a change to one should go to the other.

To offer another language, add a line to [`Languages.cs`](Wortfang/Languages.cs) and to [`Languages.swift`](macos/Sources/WortfangCore/Languages.swift).

To publish a release, push a version tag such as `v0.1.0`: [`release.yml`](.github/workflows/release.yml) builds the `.exe` and the `.dmg` and attaches them.

## Licence

[MIT](LICENSE). Translations come from Google Translate, with [MyMemory](https://mymemory.translated.net) as a fallback; Wortfang is not affiliated with either. Noun articles come from [German Wiktionary](https://de.wiktionary.org) (CC BY-SA 4.0). Offline dictionaries come from [FreeDict](https://freedict.org); the German–English one is based on [Ding](https://dict.tu-chemnitz.de) (GPL).
