# WAV files and full-scale amplitude

`WaveAudio` reads and writes little-endian RIFF/WAVE offline. Each channel becomes a synchronized waveform column with unit `FS` (full scale) and timing from the file. Converting FS to volts or sound pressure requires calibration such as microphone sensitivity or amplifier gain.

## Workbench and MCP

Click Open and select a WAV file. Click a channel name to make it primary or an eye icon to change visibility. Narrow windows offer primary-channel and display menus. Select the record, time viewport, or cursor interval, then export the measurement range as WAV. All input channels are saved together, including hidden ones. Use snapshots to preserve source indices and settings. CSV uses headers such as `PCM0_FS`. CSV over 128 MiB cannot be reimported. Prefer WAV or snapshots for long records.

With [local MCP](MCP.md), call `scope_open` for a file in the authorized directory. One `frameId` covers all channels. Request channels and a local range using `scope_samples`. Raw pages contain at most 4096 numbers in total, or 512 sampling instants when reading eight channels together.

## Reading and selection

`WaveAudio.read(url, first: 48000, count: 9600, channels: ["PCM1", "PCM0"])` starts at index 48,000 and returns channel 2 before channel 1. At 48 kHz the first sample is at 1 s and the page spans at most 0.2 s.

- `first` starts at 0. Each sampling instant includes all channels. Skipping one position skips an entire interleaved frame. Start time is `first / sample rate` and interval is the reciprocal rate. A start beyond the file fails.
- `count` caps each channel at 1…2,000,000 samples, defaulting to the upper limit. The final page can be shorter. Continue from `frame.first + frame.count` up to `metadata.totalSamples`.
- The 1…8 source channels are named `PCM0` through `PCM7` in interleaving order. Omit `channels` to read all. A selection preserves supplied order and original numbers. Empty lists, duplicate names, and unknown names fail.
- `metadata.format` is `wav` and `origin` is `file`. `details` includes `sampleRateHz`, `sourceChannels`, `encoding` (`pcm` or `float`), `bitsPerSample`, `validBitsPerSample`, `blockAlign`, and `extensible`. Extensible files also retain the source `channelMask`. It describes spatial layout and may be zero or incomplete. Selection and reordering always use channel indices.

## Conversion to FS

| File format | Conversion |
| --- | --- |
| 8-bit PCM | Subtract 128 from the unsigned byte and divide by 128. `0x80` represents zero. |
| 16-, 24-, or 32-bit PCM | Read little-endian signed two's complement and divide by `2^(container bits − 1)`. The most negative value is −1 FS, and the largest positive is one quantization step below +1 FS. |
| IEEE Float32 or Float64 | Convert directly to Double using 1 as full scale. Preserve amplitudes beyond ±1 FS. |
| WAVE_FORMAT_EXTENSIBLE | Validate the entire subtype GUID and valid bit count. Integer PCM is left-aligned with unused low bits zero. For example, 20-bit PCM in a 24-bit container requires four zero low bits. |

See [Microsoft on PCM signedness](https://learn.microsoft.com/en-us/windows/win32/medfound/mf-mt-audio-bits-per-sample-attribute), [WAVEFORMATEX](https://learn.microsoft.com/en-us/windows/win32/api/mmreg/ns-mmreg-waveformatex), and [WAVEFORMATEXTENSIBLE](https://learn.microsoft.com/en-us/windows-hardware/drivers/ddi/ksmedia/ns-ksmedia-waveformatextensible). Returned pages follow ScopeFrame limits on finite values and dynamic range. NaN, infinity, and values too large for safe numerical analysis are rejected.

## File boundaries and compatibility

The reader verifies the RIFF length, location and size of each chunk, sample and byte rates, block alignment, and channel count. One `fmt ` chunk must precede a nonempty `data` chunk containing complete sample frames. Extra chunks such as `JUNK`, `LIST`, and `bext` are skipped by length. See [Microsoft's RIFF layout](https://learn.microsoft.com/en-us/windows/win32/xaudio2/resource-interchange-file-format--riff-) and [McGill's WAVE notes](https://www.mmsp.ece.mcgill.ca/Documents/AudioFormats/WAVE/WAVE.html).

The reader accepts 16-byte floating-point format chunks and uncompressed files without `fact`. If present, the `fact` count must match the per-channel or all-channel sample count. Odd-sized chunks are word-aligned. The final pad byte may be missing only when the file ends exactly at the last odd-sized `data` chunk and its RIFF length matches.

The reader scans up to 65,536 top-level chunks and reads the selected page by file offset in blocks of up to 256 KiB. A full eight-channel page contains 16 million Doubles, about 122 MiB for samples alone. Directory and boundary checks span the whole file. Sample values are checked only in the selected channels and page. Compression, RIFX, RF64, BW64, concatenated audio chunks, and restoring absolute time from auxiliary metadata are unsupported.

## Export

`WaveAudio.write(frame, to: url)` accepts 1…8 FS channels with a known integer-Hz sample rate. The Float64 byte rate must fit an unsigned 32-bit integer. There is no automatic unit conversion, resampling, scaling, clipping, or quantization.

Output includes `fact` and interleaved IEEE Float64 in `frame.channels` order. Mono and stereo use standard float format. For 3…8 channels, extensible format uses a zero channel mask to avoid assigning speaker positions after reordering. New files start at sample 0 and 0 s. Reloading numbers the channels in output order. Original names, source offsets, markers, and auxiliary chunks are omitted. Export writes a temporary file in the destination directory before atomically replacing the target.

[WaveAudioTests](../../../Tests/WaveAudioTests.swift) covers container widths, channel reordering across blocks, corrupt files, arbitrary page offsets, and bit-exact round trips of signed zero, overrange, and fractional values. macOS AudioToolbox independently checks 1…8-channel output formats without an audio device. `--large` adds reading, writing, and reloading the last page of eight channels with 2 million samples each.
