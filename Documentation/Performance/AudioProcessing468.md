# Audio Processing Benchmark for #468

## Scope

The existing `AudioPlaybackProcessor`, `SpokenWordEnhancer`, `AudioSilenceGapDetector`, and `EqualizerDSP` were audited before the settings work. No working DSP implementation was replaced. The shared Audio & Speed settings surface exposes only controls backed by the current processor: playback speed, pause reduction, voice enhancement, and EQ presets. Normalize is intentionally not exposed because there is no normalize setting or processor stage in this checkout.

## Reproducible benchmark

The following command was run on the development Mac (Apple silicon, macOS 27.2, Swift 6.4.2) using the production `SpokenWordEnhancer` and `AudioSilenceGapDetector` source files:

```sh
xcrun swiftc -O -whole-module-optimization \
  -o /tmp/PodcastClientAgentD-bench/audio-benchmark \
  /tmp/PodcastClientAgentDBenchmark.swift \
  Raul/Features/Player/Services/SpokenWordEnhancer.swift \
  Raul/Features/Player/Services/AudioSilenceGapDetector.swift
/usr/bin/time -l /tmp/PodcastClientAgentD-bench/audio-benchmark
```

The fixture processes a 30-second, 48 kHz, two-channel synthetic speech-tone signal (1,440,000 samples), runs voice enhancement and silence detection for every sample, and prints a checksum and final state to make accidental dead-code elimination visible.

| Run | Samples | Wall time | User CPU | Peak resident set | Output invariant |
|---|---:|---:|---:|---:|---|
| Development Mac, optimized Swift | 1,440,000 | 0.17 s | 0.02 s | 5.7 MB | checksum −3.976495; final gain 3.9525006; detector not reducing |

This is a repeatable algorithmic smoke benchmark, not a release performance budget. It does not measure AVAudioEngine/AVPlayer tap scheduling, device battery, thermal behavior, route changes, streaming, downloaded-media decode, or full EQ throughput. Those require Instruments on physical iPhone/iPad/Mac hardware. The existing deterministic tests continue to cover EQ flat bypass, tonal change, headroom, silence thresholds, voice enhancement, and limiter behavior.

## Settings and persistence notes

`AudioSpeedSettingsSnapshot` is value-based and copies only the five processing fields. Resetting a podcast profile therefore cannot alter queue routing, auto-download policy, retention, chapter rules, or notifications. Existing `PodcastSettings` records and stable podcast/feed identities remain unchanged, so the change does not require a SwiftData migration. Settings writes continue through the existing `PodcastSettingsView` commit and portable UserState publication path.

## Device-only validation remaining

Run Instruments with audio playback on a supported iPhone, iPhone Duo, iPad, and Mac when available. Validate CPU, memory, audio glitches, interruptions, AirPlay/route changes, streaming versus downloaded audio, playback-rate combinations, EQ presets, pause reduction, and large-library settings opening. No physical-device measurements were available in this environment.

## Follow-up: 2026-12-24

The DSP described above was replaced after an offline comparison. Settings, stored fields and the tap-based playback path are unchanged.

| Area | Before | Now |
|---|---|---|
| End of a shortened pause | Normal speed waited for a listening-history save and an audio-session activation | Speed changes directly; time saved is stored in batches of 15 s or more, and on pause, stop or episode change |
| Pause threshold | Fixed (−50/−46/−42 dBFS) | 30/26/22 dB below the show's measured speech level, in 10 ms windows, with rumble filtered out |
| Leveling | Channels processed one after the other with a shared gain | One gain for all channels, held during pauses |
| Peaks | EQ hard-clipped at −1 dBFS | 2.7 ms look-ahead limiter after EQ and voice enhancement |
| Audio thread | Locked and dispatched on every buffer | No waiting lock; dispatches only when a pause starts or ends |
| Changing a setting | Rebuilt the audio mix | Applied to the running processor |

Measured on an M4 Pro Mac by reading 50.7 s of synthesized two-speaker stereo speech (speakers 10 dB apart before processing) through the production tap with `AVAssetReaderAudioMixOutput`:

| | Before | Now |
|---|---:|---:|
| Loudness of the two speakers after settling | −15.4 / −18.2 LUFS | −16.1 / −17.9 LUFS |
| Largest left/right balance error | 2.48 dB | 0.01 dB |
| Processing time | 0.164 s | 0.134 s |
| Warm EQ on a fixture peaking above 0 dBFS: samples at the ceiling | 13,199 | 330 |

Pause detection on 12.6 s of known pauses:

| Recording | Level | Before: pause found / speech sped up | Now |
|---|---|---:|---:|
| Quiet voice (−20 dB) | Extreme | 12.64 s / 3.98 s | 11.55 s / 0.61 s |
| Room noise at −48 dBFS | Strong | 0 s / 0 s | 10.65 s / 0.16 s |
| Normal voice, no noise | Gentle | 8.86 s / 0.07 s | 9.04 s / 0.08 s |

Not measured: how long `AVPlayer` takes to make a speed change audible, battery use, and AirPlay or Bluetooth routes. These need a listening check on a device.
