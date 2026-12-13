# 频谱、邻道功率和瀑布图

`RFReport` 对一段等间隔记录做 Welch 频谱估计。输入一路实信号，或两路严格同步、单位和量程定义一致的 I、Q 信号。通道间时差、增益误差和直流偏置都可能在复频谱中形成镜像或零频谱线。

## 先用一个已知信号检查单位

实数输入为峰值 1 V 的 3 kHz 正弦，采样率 48 kS/s，FFT 取 1024 点，使用 Hann 窗。频点间距为 46.875 Hz，等效噪声带宽为 70.3125 Hz，主峰落在第 64 个频点。

| 量 | 结果 | 含义 |
| --- | ---: | --- |
| `peak.power` | 1/3 V² | 峰所在的单一频点分得的均方 |
| `peak.psd` | 0.007111 V²/Hz | 单频点均方除以频点间距 |
| `peak.tonePower` | 0.5 V² | 假定孤立、恰好对准频点的单音，校正窗增益后的估计 |
| `totalPower` | 0.5 V² | 全频带均方和，含窗函数散布到邻近频点的能量 |
| `band.rms` | 0.707107 V | 默认全带有效值 |
| `band.dBm` | 10 dBm | 仅在电压确实跨接 50 Ω 负载且显式设置该阻抗时成立 |

`power` 一律为原单位的平方，单位为 A 的信号会得到 A²。`psd` 的单位为原单位平方每 Hz。对于 V 输入，设置正有限值 `impedanceOhms=R` 后，按 `10 log₁₀(power/R) + 30` 换算 dBm。未设置阻抗、功率为零时不返回 dBm。将相同换算用于以 V²/Hz 表达的密度，结果为 dBm/Hz。满量程设置不会自动改变比例。

## 频率、分帧和带宽

| 参数 | 默认值与边界 |
| --- | --- |
| `fftSize` | 默认 4096，支持 16 至 262144 的 2 的幂。记录过短时取不超过样本数的最大可用长度 |
| `window` | 默认 `hann`，另有 `rectangular`、`hamming`、`blackman`，均为周期窗 |
| `rbwHz` | 可选正数。给定时优先于 `fftSize`，取使实际等效噪声带宽不大于目标的最短可用长度。无法满足时取最大可用长度并告警 |
| `overlap` | 默认 0.5，范围 0 至 0.875。按整点步长取整，实际比例见报告中的 `overlap` |
| `removeDC` | 默认关闭。开启时每帧分别减去 I 和 Q 的算术平均值，再加窗。极低频分量也会受影响 |
| `fullScale` | 可选正数。若任一分量的绝对值达到该阈值，`clippedSamples` 计一次。统计整个选区，包含未进入最后一个完整帧的样点 |

以 `Fs=1/intervalS` 表示采样率，`N=fftSize` 表示实际 FFT 长度。完整帧依次从 `0, H, 2H, …` 开始，步长 `H=round(N·(1−overlap))`，帧数 `M=1+floor((sampleCount−N)/H)`。`samplesUsed=(M−1)H+N`。不补零，未覆盖的尾部样本数会写入告警。缩短 FFT 会增加可平均帧数，同时放宽频率分辨率。

`binHz=Δf=Fs/N` 是频率刻度间距。窗系数为 `w[n]` 时，`enbwBins=N·Σw²/(Σw)²`，`rbwHz=Δf·enbwBins`。本实现以等效噪声带宽 ENBW 表示 RBW，和某些仪器标注的 −3 dB 滤波带宽定义不同。矩形、Hann、Hamming、Blackman 窗的 `enbwBins` 分别约为 1、1.5、1.363、1.727。

## 均方归一化与频率方向

每帧做未归一化的正向 FFT，结果为 `X[k]`，先求 `|X[k]|²/(N·Σw²)`。

- 实信号只保留 `0…Fs/2`，正频率内部各点乘 2，直流和奈奎斯特频点各保留一次。全带积分等于该帧 `Σ(w²·x²)/Σw²`。
- 复信号采用峰值包络 `z=I+jQ`，对应通带信号 `Re{z·exp(j2πf₀t)}`。双边各点都乘 1/2，全带积分等于 `Σ(w²·(I²+Q²))/(2·Σw²)`。若数据源给出的 I/Q 已按 RMS 标定，应先核对标度，避免 3.01 dB 偏差。`I=cos(2πft)`、`Q=sin(2πft)` 对应正频率，Q 反号会翻转频谱。
- 复频率按 `[−Fs/2, Fs/2)` 排列，直流索引为 `N/2`，末点为 `Fs/2−Δf`。报告的 `minHz`、`maxHz` 是首末频点中心。所有积分在基带频率轴上完成。

`meanPower` 是逐频点的线性均方平均，`minPower` 和 `maxPower` 是同一选区内跨帧的最小和最大保持。任一迹线除以 `binHz` 得到相应密度。`totalPower` 为平均迹线全带之和。重叠窗会给不同时刻不同权重，非平稳记录的结果可能与一次直接计算全选区时域 RMS 的平方不同。保持迹线与瀑布图的最大值不用于积分。

## 峰值、占用带宽和邻道

峰值比较使用图中显示的单边或双边平均功率。实信号在直流和奈奎斯特端点附近的正负频率窗主瓣可能重叠，谱线幅度会受到相位和窗函数影响。可扩大时域选区、增加 FFT 长度，将目标音与端点分开。

- `lowHz` 和 `highHz` 默认覆盖全带。`band` 与 `integrate(lowHz:highHz:)` 对中心频率位于闭区间内的频点求和。允许两端相同以取单点。复频谱上限可以填 `Fs/2`，末频点仍只计算一次。`firstBin` 和 `lastBin` 是实际参与的首末索引。
- `peak` 为带内最强局部峰。`peakCount` 默认 8，可设 0 至 64，设 0 时保留主峰并省略峰表内容。峰频率为频点中心。`tonePower=power·enbwBins` 适用于落在频点中心且邻近没有干扰的单音。偏离频点、强旁瓣、宽带调制或噪声功率宜用带内积分。
- `occupiedPercent` 默认 99，必须大于 0 且小于 100。分别从分析频带两端累计平均功率，达到 `(100−occupiedPercent)/200` 比例时放置标记，两个标记的中心频率差给出 `occupied.widthHz`。当功率集中在单一频点时可得到 0 Hz，这表示当前刻度无法再分辨。当带内功率为零时无占用带宽。未执行噪底扣除或特定制式的合规判定。
- 同时填写 `channelCenterHz` 和 `channelWidthHz` 启用信道测量。两侧邻道带宽与主信道一致，`channelSpacingHz` 是中心间距，默认等于带宽，不能小于带宽。信道独立于普通分析频带，按左闭右开区间分配频点，避免两个连续信道重复计入边界。实信号最末端包含奈奎斯特频点。
- `lowerDBc` 和 `upperDBc` 取 `10 log₁₀(P邻/P主)`。主信道不可越界，越界或不含频点的邻道留空。分子或分母为零时不输出无穷大的对数值。这里没有套用特定无线制式的信道滤波器。

## 瀑布图和数据访问

`waterfallRows` 默认 128，可设 0 至 512，0 关闭。`waterfallColumns` 默认 512，可设 1 至 2048。实际行数不超过完整帧数，列数不超过全频带的频点数。最多保留 1,048,576 个单元。`power[row * columns + column]` 是该单元所覆盖的原始帧与频点中的最大单频点均方。短暂峰值可保留，显示的噪底也会受聚合大小影响。

第 0 行最早，第 0 列频率最低。原始长度为 `L`、输出分为 `K` 组时，第 `j` 组覆盖半开区间 `[floor(jL/K), floor((j+1)L/K))`。`segmentRange` 和 `binRange` 返回该规则对应的帧、频点范围。`sampleRange` 给出所覆盖帧使用的样点并集，邻行可因分帧重叠而共享原始样点。`timeS` 为首末样点时刻的中点，相对所选记录起点。`frequencyHz` 将索引转为频率，`nearestBin` 返回钳位到范围内的最近频点。

报告 JSON 仅保留测量值、峰表、配置和网格尺寸。三条全长迹线及瀑布图的 `power` 数组独立保留，便于按需分页。计算期间复用一个 FFT 工作区，额外存储随 FFT 长度与输出网格大小增长。

## 依据与核验

- [SciPy Welch 文档](https://docs.scipy.org/doc/scipy/reference/generated/scipy.signal.welch.html) 给出重叠周期图平均、单边折叠与功率谱和密度的比例。
- [Montana State University 复包络与功率关系](https://www.montana.edu/aolson/eele445/lecture_notes/EELE44514_L25-27prelim.pdf#page=5) 说明峰值复包络的通带均方为复包络模平方均值的一半。
- [ITU-R SM.443 附件 1](https://www.itu.int/dms_pubrec/itu-r/rec/sm/R-REC-SM.443-5-202610-I%21%21PDF-E.pdf#page=5) 定义双侧累计功率的占用带宽与标记法。这里对选区内的 Welch 平均迹线求值。
- [MathWorks ACPR](https://www.mathworks.com/help/comm/ref/comm.acpr-system-object.html) 以主信道功率为 dBc 参考。

`ScopeDesk/Tests/RFSpectrumTests.swift` 用独立离散傅里叶变换和时域加权能量核对四种窗、两种频率轴以及去直流前后的结果。`--large` 额外覆盖 200 万点记录、大 FFT 和接近百万帧的短 FFT。
