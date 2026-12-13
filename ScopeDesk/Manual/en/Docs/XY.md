# XY Lissajous plots

[PhasePortrait](../../../Analysis/PhasePortrait.swift) uses every synchronous pair in the selection. Both channels must be aligned, equal in length, and sampled on a common clock. Pairs use relative indices within the selection. The app performs no shape-based alignment or resampling.

## Density and correlation

Select XY and choose primary X and secondary Y in **Analyze**. Switch between trace and density. Above 32,768 samples, the app automatically displays density. Color shifts from blue to light green as the number of pairs in a cell increases, with logarithmic brightness. The measurement report includes phase, fit, and density summaries.

The default grid is 384 × 384 cells. Choose 2…1024 cells per side. Each `UInt32` cell counts the sample pairs it contains. Counts sum to `count`. `occupiedBins` counts nonempty cells and `maxDensity` gives the largest count. The grid includes isolated anomalies and transients in the selection without connecting adjacent samples.

Each axis spans the channel midpoint ±0.59 times its peak-to-peak range. Normalization subtracts the minimum first to preserve small variations on a large DC offset. A constant channel stays in the middle. `density[row * side + column]` is row-major. X increases to the right and Y upward. Reverse the row order once on a canvas with a top-left origin.

`correlation` is zero-lag Pearson correlation, absent if either channel is constant. Partial cycles make means and correlation depend on the selection boundaries. The inverse cosine of correlation cannot distinguish a lead from a lag.

## Phase readings

`phaseDegrees` gives Y relative to X from −180° to +180°. Positive means Y leads. With X = A0 and Y = A1 in the default simulation, expect about +60°. Swapping channels gives −60°. `periodSamples` is the fitted period in samples. `phaseFitR2` is the lower of the two coefficients of determination.

The estimator starts from rising midpoint crossings with hysteresis. For a spacing h close to a quarter period, the first differences of a sine satisfy `d[i] + d[i+2h] = 2 cos(ωh) d[i+h]`. A refinement using this relation is allowed when consistent with the crossing trend. Each channel then fits `offset + a sin(ωi) + b cos(ωi)` to all samples at the same frequency. The cross and dot products of the two coefficient vectors yield a signed angle. The selection can include partial cycles.

ScopeDesk reports phase, period, and fit quality together only when these checks pass.

- At least 3 cycles with at least 8 samples per cycle.
- Independently estimated frequencies drift by at most 0.002 cycles relative to each other over the selection. With low residuals the tolerance tightens to `max(10⁻⁶, 0.25 × √(1 − R²))` cycles.
- Both fits at the common frequency have R² of at least 0.998.

These conservative display thresholds may leave phase blank for differing frequencies, nonsinusoidal signals, distortion, drift, or a short selection. Density and correlation remain available where defined. A phase reading describes the recorded signals and cannot prove synchronization between independent cards.

## Verify offline

Run the following in Bash at the repository root. Tests cover unequal starting indices, both phase signs, partial cycles, tiny and large offsets, rejection of nonsinusoidal signals, and a transient at the final point. `--extended` adds two 2-million-sample sine records and 512 combinations of period and phase.

```bash
source ScopeDesk/swift.sh
"${compiler[@]}" "${base[@]}" -O -whole-module-optimization \
  ScopeDesk/Analysis/*.swift ScopeDesk/Tests/PhasePortraitTests.swift \
  -o "$out/test-PhasePortrait"
"$out/test-PhasePortrait" --extended
```
