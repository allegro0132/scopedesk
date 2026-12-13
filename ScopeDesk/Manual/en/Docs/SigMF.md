# I/Q files and SigMF

Open `example.sigmf-meta` alongside `example.sigmf-data` in the same directory. In MCP, pass the metadata filename to `scope_open` as `file` within the directory granted by `--root`. The data file is never listed separately. Metadata cannot redirect the reader to another path. MCP rejects symbolic links, devices, and pipes.

## Reading a pair

- The [SigMF specification](https://sigmf.org/sigmf-spec.pdf) describes real and complex samples. ScopeDesk reads a single stream. Complex data interleaved I₀, Q₀, I₁, Q₁ becomes `I` and `Q`. Real data becomes `A0`. `first` and `count` count sampling instants, with up to 2 million per page.
- Supply UTF-8 JSON with a `global` object and `captures` and `annotations` arrays. The [SigMF v1.2.6 schema](https://github.com/sigmf/SigMF/blob/v1.2.6/sigmf-schema.json) requires `core:datatype` and `core:version` in `global`. Use a three-part numeric version such as `1.2.6`. If there are no annotations, use an empty array. Sort annotations by nonnegative `core:sample_start` in ascending order. Equal starts are allowed.
- `core:datatype` starts with `c` or `r`. Supported components are `i8`, `u8`, `i16`, `u16`, `i32`, `u32`, `f32`, and `f64`. Multibyte components require `_le` or `_be`. For example, `ci16_le` means interleaved little-endian signed 16-bit I/Q.
- Amplitude defaults to FS. Divide signed integers by `2^(bits − 1)`. For unsigned integers subtract that same value first. Floating-point values remain unchanged, including magnitudes above 1. Check the recorder's scaling. Samples alone cannot establish volts or dBm.
- `core:sample_rate` must be positive and at most 10¹² Hz. If absent, indices are retained but DDC and frequency analysis are unavailable. Each capture's `core:frequency` must lie within ±10¹² Hz. Add this tuning center to a baseband frequency to get absolute frequency. File calendar time is excluded from the phase reference.
- Select a capture with `record` starting at 1. `first` is a zero-based offset within it. Captures stay separate. Absolute indices start at `core:offset`, default 0. The first `core:sample_start` must equal that value. An empty capture list represents one segment. Default time is absolute index divided by sample rate.
- Each `core:extensions` entry contains only `name`, `version`, and Boolean `optional`. Under [SigMF §1.10.19](https://sigmf.org/sigmf-spec.pdf#page=11), unsupported required extensions (`optional=false`) prevent opening. Unknown optional extensions are ignored. Unit and start-time fields are used only for declared `scopedesk` version `1.0.0`, preventing incompatible data from being read as voltage.
- A `core:sha512` digest requires 128 hexadecimal digits. Verification streams the entire file before reading the page, which can take time on large files. Metadata is capped at 8 MiB. Multistream interleaving, file collections, archives, nonstandard datasets, extra frame headers, trailing bytes, and metadata-only recordings are unsupported. Annotations do not enter demodulation.

## Page timing and phase

Without a custom start, the page time is its absolute index divided by `core:sample_rate`. ScopeDesk keeps the division remainder for subsequent slicing and DDC. If present, `scopedesk:start_s` refers to the first stored sample at `core:offset`. Later pages and captures shift by their sample distances from this anchor, preserving the phase reference across captures.

The optional `scopedesk` 1.0.0 extension stores the low part of the initial time in seconds as `scopedesk:start_residual_s` only when nonzero. Reading requires both start time and sample rate, with the same precision bounds as internal waveforms. Older files without the field remain readable.

For a start at 2³² seconds and 1 MS/s, a 16-sample shift in a single double-precision timestamp gives about 16.21246 µs. That rounded value alone would cause about 9.56° phase shift for a 125 kHz LO. ScopeDesk uses the residual separately during mixing. Other software that ignores the extension may lose this precision.

## Saving a pair

ScopeDesk exports the chosen I and Q and time axis as `cf64_le`. The pair includes SHA-512, sample rate, source start, and tuning center if available. The same rate and frequency limits apply before files are created. Optional `scopedesk:unit` and `scopedesk:start_s` store the amplitude unit and start time. Check other software's extension support. Choose an unused name. Export refuses to overwrite either file and requires hard-link support in the destination directory. Use workbench snapshots to retain analysis settings and original metadata.

## CSV and WAV

- For uniformly sampled volts use `time_s,I,Q`. For FS use `time_s,I_FS,Q_FS`. Codes can use `I_code,Q_code` or `I_word,Q_word`. Column names distinguish I from Q. A time column needs at least two rows to restore the clock.
- Two synchronized [WAV](WaveAudio.md) channels can supply I/Q. Select I and Q explicitly. Ordinary stereo audio has no automatic complex interpretation.
