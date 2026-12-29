# Cleanup and release latency · 14 December 2026

Eight synthetic English clips were sent to Gemini with cleanup off and on. Each pair used the same audio and ran concurrently in separate Swift processes on this Mac. The test used the app's transcriber, English hint, “wassup” spelling hint, 16 kHz mono audio, 100 ms chunks paced in real time, and explicit end of speech. Each connection was ready before audio started.

| Measurement | Off | On |
|---|---:|---:|
| Mean time from final audio send to final text | 428 ms | 483 ms |
| Median | 431 ms | 445 ms |
| Range | 354–490 ms | 369–613 ms |
| Mean peak resident memory, including Swift interpreter | 273.1 MiB | 272.9 MiB |
| Median footprint change during finalization | 0 MiB | 0 MiB |

Cleanup added 54 ms on average using unrounded measurements. It was faster on three of eight clips. The sample is small and the effect varied. No consistent memory increase was visible. These figures include the test runner and cannot establish a zero cost in the installed app. The implementation changes one request option and keeps the existing stream and audio buffer.

The 48 WebSocket pings had a median of 123.5 ms, a mean of 131 ms and a range of 120–212 ms. A ping measures the path to the socket endpoint. It cannot identify where inference ran. Finalization already includes network time.

| Clip | Off (ms) | On (ms) | Result with cleanup |
|---|---:|---:|---|
| Color correction with fillers | 412 | 613 | Make the button green. |
| Tuesday corrected to Thursday | 490 | 421 | Please send the report on Thursday. |
| Repeated start | 436 | 443 | I think we should ship tomorrow. |
| Number preservation | 444 | 428 | Please keep the number 47 unchanged. |
| Filler words | 425 | 446 | Can you send me the file? |
| Alarm time corrected | 483 | 369 | Set the alarm for seven. |
| Intentional repetition | 354 | 595 | Wassup. Wassup. Wassup. |
| Negation | 382 | 546 | Do not delete the backup. |

## What the user experiences

The benchmark excludes the former 180 ms wait after key release (removed after this test), connection setup, local vocabulary, history, and paste. In a separate sample of the latest 100 keyboard timings, the median release-to-text interval was 669 ms and 90% finished within 887 ms. The 95 without retries averaged 691 ms. Five retries averaged 10.44 s, bringing the overall mean to 1.18 s. The log did not distinguish successful retries from terminal failures. Subtracting 180 ms from the normal average projects 511 ms if everything else stays equal. Ending earlier could cut off final sounds or change model timing.

Run `bun bench/cleanup-eval.ts` from the project root to repeat the comparison. It uses macOS synthetic speech and sends those clips to the configured Gemini account, which may incur API charges. It prints one JSON result per trial. Use `swift scripts/summarize.swift` for the separate local timing log. New timings distinguish cleanup and retries and measure the finish request, text availability and paste command from key release. The destination app can display text after the command is posted.
