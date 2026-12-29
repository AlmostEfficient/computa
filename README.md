# Computa

Native Swift 6 / macOS 15 menu-bar prototype. Open `Computa.xcodeproj`, select the Computa scheme, and run. Signing team is configured as `V5W4LV96XX`. Regenerate the project with `xcodegen generate` after adding source files.

Open **Permissions** before the first capture. Hold Right Option to capture; release to finish. You can also start dictation from **Diagnostics**. Choose a built-in or wired input in macOS settings first: Bluetooth input is rejected before the engine is prepared.

Gemini is the default provider. Its API key is stored in macOS Keychain, outside the source and app bundle. The key from `~/Projects/twitter/.env` has been imported on this Mac. Allow Computa’s Keychain access prompt on first use.

To import or replace the key:

```sh
swift scripts/import-gemini-key.swift /path/to/.env
```

The personal build requests a single-use token directly from Google, then sends audio directly over the authenticated Live connection. A distributed build still needs an authenticated backend to issue tokens instead of provisioning a personal key on every Mac.

Endpoints:

- Token: `https://generativelanguage.googleapis.com/v1beta/auth_tokens`
- Live: `wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContentConstrained`
- Model: `gemini-3.5-transcribe-live`

Computa pastes into the frontmost app and restores the clipboard unless it changed. If secure input is active it copies the transcript for manual paste. Private, temporary, promised or oversized clipboard items (over 8 MiB in total) block both actions. Copy the result from History when ready.

Choose **Visualizer** in the main window to [preview Midnight, Bloom and Mist](docs/visualizer.jpg). The menu also lets you switch styles.

## Dictation cleanup

Turn on **Clean up dictation** in the menu or under **Dictation** to have Gemini remove fillers, smooth out false starts and follow spoken corrections. For example, “Um, meet me Tuesday, no, Wednesday” can become “Meet me Wednesday.” Cleanup can also change formatting and remove deliberate repetitions. It defaults to off and takes effect on the next recording.

Computa requests [Gemini SMART mode](https://aistudio.google.com/api-reference/live#AudioTranscriptionConfig) on the existing transcription stream. Cleanup adds no separate request, local model or audio buffer. History stores only the final text.

See the [cleanup benchmark](bench/cleanup-results.md) for timing, memory and examples.

## Language

Computa defaults to English. It asks Gemini for English and skips results containing non-Latin letters or detected with high confidence as another language. Short guesses in Latin letters can still slip through. Turn on **Multilingual dictation** in the menu or under **Dictation** for automatic detection starting with the next recording.

Under **Dictation**, enter preferred spellings in **Recognition hints** and click **Apply**. Gemini receives these hints when a session opens. A hint can favor “wassup” while still allowing “what’s up” in context. Only the separate local **Vocabulary** rules force replacements.

## Transcript history

Computa saves the latest 500 transcripts to `~/Library/Application Support/Computa/transcripts.jsonl` (one JSON object per line: `id`, `date`, `text`; readable only by your user). Older entries are removed at launch and after each new dictation. You can delete single entries or use **Clear All** in the main window. The menu copies the last, second-to-last, or any of the 12 most recent. Text with nothing visible in it is never inserted, copied or stored.

## Measuring

`-measureOnly YES` disables networking and insertion; `-selfTest N` runs N start/stop cycles through the hotkey path and quits. Cold = first cycle after launch.

```sh
open -W -n .build/xcode/Build/Products/Debug/Computa.app --args -measureOnly YES -selfTest 21
```

First run, 2026-11-14, SteelSeries Alias (USB, 48 kHz), 20 cold + 20 paused: call → first captured sample p50 75 ms / p90 89 ms cold, p50 74 ms / p90 97 ms paused. Raw data in `bench/capture-2026-11-14-steelseries-usb.jsonl`.

## Validation

```sh
swift test
xcodebuild -project Computa.xcodeproj -scheme Computa -configuration Debug CODE_SIGNING_ALLOWED=NO build
swift scripts/summarize.swift
```

Timing JSONL lives in `~/Library/Application Support/Computa/capture.jsonl`. It contains timing metadata, not audio or transcripts (those are in `transcripts.jsonl`, see above). Collect at least 20 independent cold launches and 20 paused trials. The summary reports request-to-start-return and request-to-first-callback percentiles. These are **not** physical key-event or acoustic-onset measurements.

## Implementation boundary

This is an initial foundation, not completion of all phases in PLAN.md. Implemented: native project, explicit permission setup, event tap, prepared/paused sink graph, C atomic single-producer/single-consumer queue, overflow accounting, signposts/JSONL, percentile summary, Gemini and Deepgram cloud adapters, and focus-checked insertion.

Still required before routine dictation use:

- Device-change and sleep/wake invalidation, automatic wired/built-in selection, per-chunk timestamps, and acoustic cross-correlation harness. Timing now starts at the key tap callback.
- Partial-result UI, cancellation, bounded session duration/backlog, and authenticated token refresh. Streaming now sends 16 kHz PCM16 from a pre-warmed Gemini session (refreshed every 4 min and after wake), and a failed stream is replayed whole through a fresh session. Neither the warm path nor the replay has been exercised with real speech yet.
- Other provider adapters, labeled corpus, truncated-onset evaluation, and measured provider selection. Gemini is the configured development provider, not a benchmark winner.
- Secure-input handling and verified clipboard-preserving paste across the application matrix.
- Cleanup/vocabulary, optional warm mic and provisional modifier experiments, suspicious-start detection, and offline child process.

No hardware latency, cloud latency, accuracy, RSS, or idle wakeup target has been claimed. Physical microphone tests have not been run. Gemini token issuance, authenticated Live setup, and synthetic-speech transcription through the native Swift adapter have been verified. This is a functional check, not a latency or accuracy benchmark. Permission denial and route changes require retrying setup/relaunching this prototype.

Deepgram wire format reference: https://developers.deepgram.com/reference/speech-to-text/listen-streaming

Gemini references: https://ai.google.dev/gemini-api/docs/live-api/live-transcribe and https://ai.google.dev/gemini-api/docs/live-api/ephemeral-tokens

## Memory and crash investigation — 2026-11-20

The live key-event feed retained 9,848 historical SwiftUI rows although its data array held only 40. The feed now defaults off, uses an eager layout with bounded row identities, and disables itself when settings closes. The isolated 10,000-update check stayed around 16.5 MiB. Subsequent normal use completed 27 dictation starts with a peak process footprint of 68 MiB. Evidence is in `bench/memory-investigation-2026-11-20.txt`.

Temporary memory instrumentation has been removed; existing local diagnostic files are preserved. Raw provider debug output is disabled to avoid logging transcripts and token URLs.

A separate 17:54:56 crash was an executable-page read failure while running from Abundance; system logs show that volume remounting after an unclean unmount at 17:54:57. Run the installed copy at `~/Applications/Computa.app` on the internal drive, rather than the build product on the external volume. The evidence does not identify why the drive disconnected.
