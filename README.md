# Detta

Push-to-talk dictation for macOS. Hold **⌃Space** (or Fn, or any shortcut you set), speak,
let go: the text lands at your cursor in whatever app you are in, already cleaned up in the
style that app calls for. Italian, English and mixed sentences work without switching anything.

Istruzioni in italiano: [LEGGIMI.md](LEGGIMI.md).

## Install

1. Download `Detta.zip` from the [latest release](https://github.com/francescovaglia/detta/releases/latest),
   unzip it and drag **Detta.app** into Applications. It is signed and notarized by Apple, so it
   opens without warnings.
2. Open it. A microphone icon appears in the menu bar; Detta has no window of its own.
3. Grant the two permissions macOS asks for, both required:
   - **Microphone**, to hear you;
   - **Accessibility** (System Settings › Privacy & Security › Accessibility, turn on Detta),
     for the shortcut and to type into other apps.

   Their state is shown in Detta › Settings › General.
4. That is all you need to start: with no keys at all, your Mac transcribes on its own and the
   words go in as you said them. Add the free keys below when you want the cleanup pass, Scribe
   and the more accurate transcription.

Requires macOS 26 or later.

## Keys

Both keys are optional. They are pasted in **Detta › Settings › General** and stored in the
macOS keychain, never in a file. They are your own accounts: Detta has no server of its own.

| | Transcription | Cleanup pass | Scribe (⌥) |
| --- | --- | --- | --- |
| No keys | Apple, on your Mac | no, words as heard | no |
| Groq | Apple or Groq | yes | yes |
| Groq + ElevenLabs | ElevenLabs, live | yes | yes |

### Groq (free, recommended)

Groq runs the cleanup pass (punctuation, filler words, the style each app calls for) and Scribe,
and transcribes whenever the Mac cannot.

1. Sign up at [console.groq.com](https://console.groq.com).
2. Open [API Keys](https://console.groq.com/keys) and click **Create API Key**. Give it any name.
3. Copy the key right away: it starts with `gsk_` and Groq shows it only once.
4. Paste it into **Groq API Key** in Detta's settings.

The free tier is enough for everyday dictation. If you hit its limits, Detta shows the error in
the menu bar menu.

### ElevenLabs (optional, recommended)

ElevenLabs Scribe transcribes while you are still speaking, so the text appears almost as soon as
you let go, with better punctuation. Groq stays as the fallback and still does the cleanup.

1. Sign up at [elevenlabs.io](https://elevenlabs.io). Scribe is billed at about $0.22 per hour
   of speech; check their pricing page for what the free plan covers.
2. Open [API Keys](https://elevenlabs.io/app/settings/api-keys) and create a key.
3. Restrict it to **Speech to Text** only. That is all Detta uses, and a narrow key is safer if
   it ever leaks.
4. Copy it (it starts with `sk_`) and paste it into **ElevenLabs API Key** in Detta's settings.
5. Set **Transcribe** to **ElevenLabs Scribe, live**. Without this step the key is not used.

## Settings worth knowing

All in Settings › General:

- **Transcribe**: who turns speech into text.
  - *ElevenLabs Scribe, live*: fastest and most accurate, needs the ElevenLabs key.
  - *Apple, on this Mac*: free, offline, a little less accurate. Used automatically when there
    is no key.
  - *Groq Whisper*: uploads after you let go, the slower path.
  - *Parakeet, on this Mac*: fast and offline, downloads about 600 MB the first time.
- **Spoken Language**: leave it on *Detect automatically* if you mix languages. Pinning one
  bends speech in another language towards it.
- **Rewrite in apps without their own rule**: off types the transcript as heard, which is
  faster; on tidies punctuation and filler words everywhere. Apps with a rule (Mail, Slack,
  the terminal) are always tidied, and the rules are in Settings › Prompts.
- **Microphone**: pick the input if the default one is not the one you speak into.

## Shortcuts

Every shortcut in Settings › General › Shortcuts works the same way, and you can record more
(⌃Space and Fn together, a function key, anything with ⌃, ⌥ or ⌘):

| Do | To |
| --- | --- |
| Hold | dictate while held |
| Tap | keep recording until the next press |
| Add ⌥ | Scribe: say an instruction ("reply that I'll be there at eight") and the answer is typed |
| Add ⌘ | verbatim: the words as spoken, no cleanup |
| esc | throw the recording away |

macOS puts ⌃Space on "Select the previous input source" and can put Fn on emoji or dictation.
If a shortcut does nothing, turn those off in System Settings › Keyboard.

The last five dictations are in the menu bar icon under **Recent**, one click to copy.

## Privacy and cost

Audio goes to Groq or ElevenLabs with your own keys, and the text you dictate, with a little of
the text around your cursor, goes to Groq for the cleanup pass. Nothing goes anywhere else.
Settings › General › Transcribe can keep transcription on the Mac instead (Apple's speech
analyzer, or Parakeet through [FluidAudio](https://github.com/FluidInference/FluidAudio)),
at some cost in accuracy. On the free tiers, everyday dictation costs nothing.

## How it works

1. **Key down** captures the frontmost app through the Accessibility API: bundle identifier,
   selected text or the focused field's contents, and the page URL when the app is a browser.
   Recording starts in the same breath, so the lookup costs nothing in wall-clock time.
2. **Key up** stops the 16 kHz mono capture and uploads the WAV to Groq's Whisper endpoint.
3. The raw transcript goes to the chat endpoint with the system prompt mapped to that bundle id
   (or URL fragment), plus the surrounding text for tone and continuity.
4. The result is inserted through `AXUIElementSetAttributeValue` on `kAXSelectedTextAttribute`,
   which writes at the caret without touching the clipboard. Apps that refuse it fall back to a
   ⌘V paste with the previous clipboard restored afterwards.

If the style pass fails, the raw transcript is inserted anyway. Losing the words is worse than
losing the polish.

## Build from source

```sh
make check          # self-checks, no Xcode project needed
make run            # build and open a debug copy
```

Needs Xcode 26. Change the signing team in Detta › Signing & Capabilities to your own, or it
will not build. The Groq key lives in the keychain, never in UserDefaults.

## Per-app styles

Settings › Prompts edits the rules. They resolve in this order:

1. longest matching **URL fragment** (`mail.google.com` beats `google.com`),
2. **bundle identifier** (`com.tinyspeck.slackmacgap`),
3. the default prompt (grammar, punctuation, filler removal, nothing else).

Rules are stored as JSON at
`~/Library/Application Support/Detta/style-rules.json` and can be edited by hand.

## License

MIT, see [LICENSE](LICENSE).
