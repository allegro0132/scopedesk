# I/Q waveforms and modulation traces

Use two real channels on a common time axis to represent `z = I + jQ`. I is horizontal and Q vertical. Counterclockwise rotation means positive frequency. Open [SigMF or I/Q CSV](SigMF.md), choose existing synchronized waveforms, or derive I/Q from a real IF.

## Inspect I/Q in the workbench

1. Choose **Examples > RF and Vector > I/Q · AM and FM**. Inspect the envelope and mean frequency near 125 kHz. Enable **Trace** to see rotation near the selected point. For your own data, choose synchronous channels in the same units or use [DDC](DDC.md) output.
2. Choose a point in the complex plane, trend, or sample table. Select Time to locate that sample. After DDC, choose **Locate** to inspect the corresponding parent input. Blank regions indicate invalid phase below threshold. Jumps near ±180° may be angle wrapping.
3. Select instantaneous frequency and conjugate the signal by reversing Q to check the frequency sign. CCDF shows the fraction above each threshold relative to mean envelope power. DC removal and conjugation affect this view's measurements and sample CSV only. Raw waveforms, subsequent DDC and VSA, and SigMF export read the original selected channels.
4. Page selected columns with `scope_iq`. Use [SigMF](SigMF.md) to transfer the full signal or `.scope` to retain source mapping and analysis settings.

## Envelope, phase, and instantaneous frequency

- `removeDC` subtracts the mean of each channel before computing the trajectory. `conjugate` then negates Q, reversing phase and frequency directions. Original samples are preserved.
- The envelope is `hypot(I,Q)` in input units. `envelopeRMS` is its RMS and `envelopePeak` its maximum. PAPR is 20 times the base-10 logarithm of peak/RMS. CCDF gives counts and fractions for instantaneous squared envelope above thresholds from 0 to 12 dB over mean squared envelope. Amplitudes up to 8 floating-point spacings above a threshold count as equal to reduce false hits on constant envelopes. Without signal, PAPR is absent and CCDF empty.
- Phase is `atan2(Q,I)` in degrees. Wrap consecutive phase differences to `[−180°, 180°)`, multiply by sample rate, and divide by 360° for instantaneous frequency. Each reading covers the interval from the preceding point to this one. Unknown clocks give only cycles per sample. See [MathWorks on instantaneous frequency](https://www.mathworks.com/help/signal/ref/instfreq.html).
- `phaseFloorDB` is an amplitude threshold relative to peak envelope, default −60 dB. Phase is invalid at or below it. Frequency requires two consecutive valid phases. The mean and population standard deviation use valid intervals only. The first point has no frequency. Modulation transitions, poor SNR, and undersampling affect instantaneous frequency. Its arithmetic mean may differ from carrier offset.

## Statistics and limits

`iDC`, `qDC`, `iACRMS`, and `qACRMS` always use the original channels. `qOverIDB` is the AC RMS ratio Q/I in decibels. Let ρ be normalized cross-correlation after centering each component. For ideal uncorrelated, equal-power quadratures, the model `Q = g sin(θ + φ)`, `I = cos θ` yields quadrature phase error `asin(ρ)`.

Let r be the smaller AC RMS divided by the larger and `c = √(1 − ρ²)`. Image rejection is estimated as `10 log₁₀((1+r²+2rc)/(1+r²−2rc))`. It is omitted if the image is below numerical precision or either channel has no AC component. See [Analog Devices AN-2557](https://www.analog.com/en/resources/app-notes/an-2557.html).

These estimates need a suitable known input. BPSK, unbalanced payloads, truncated tones, short selections, modulation correlations, and front-end gain differences can alter the results. Use these readings for diagnosis. They cannot replace a calibrated quadrature error or image power measurement.
