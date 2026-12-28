# Bluetooth capture verification on macOS

Run the release build and Alpha 18 on the same Mac with the same model, shortcut, and target app. Turn on local latency diagnostics for the comparison. Record the headset model and macOS version separately. The local log omits device names.

| macOS input | macOS output | Afterquill choice | Expected input |
| --- | --- | --- | --- |
| Mac | Mac | System default | Mac |
| Mac | Headphones | System default | Mac |
| Headset | Headphones | Mac microphone | Mac |
| Headset | Headphones | System default, skip Bluetooth on, lid open | Mac if available |
| Headset | Headphones | System default, skip Bluetooth off | Headset |
| Mac | Mac | Headset microphone | Headset |

Repeat with the Sony WH-CH520 and OnePlus earphones. Try the first press after the headset sleeps, ten short recordings in succession, a 30-second recording, and cancellation while starting. Check the beginning and end of each transcript. Repeat with the start sound off. Check that the waveform tracks speech, the cue never plays after cancellation, and the next press starts immediately.

Connect and disconnect the output during a recording with the Mac mic pinned. Check that input stays on the Mac. Disconnect a pinned headset mic during speech and verify that the app reports input loss and preserves recorded speech. A pinned mic must never silently switch to another mic. A headset may enter call mode when its own mic is active.

## Diagnose the result

Compare cold starts separately from warm starts. Compare median and p95 across at least 30 warm recordings per route in the local `logs/latency.jsonl` file. Count failed starts as failures even when timing fields are absent.

- `startToFirstBufferMs` and `startToFirstNonZeroMs` separate startup from silent headset buffers.
- `maxBufferGapMs` measures the longest gap between delivered audio buffers. `maxLevelQueueDelayMs` measures how long a level update waited for the main actor. The latter is absent with Reduce Motion or no level updates.
- `captureLastRouteIssue` indicates a reset to another device, a format mismatch or a stopped engine when the session attempted recovery. `captureRetryCount` counts session retries. Format changes that require a replacement unit count as session retries.

For the Mac mic with headphone output, check the Afterquill process in Console for repeated switches to `CADefaultDeviceAggregate` or repeated Bluetooth profile changes. Investigate any such sequence, skipped speech, or repeatable increase in built-in microphone latency before release.
