# 数字下变频（DDC）

DDC 从选区提取一段频带，返回同一时刻采样的 `I`、`Q` 两列。输入须有已知首点时间和采样间隔。输出保留输入的 `V`、`FS`、`code` 或 `word` 单位。滤波和混频后的原始码可以有小数、负数，也可能超出原始量化器范围。

## 在工作台运行

1. 用“示例 → 射频与矢量 → 16-QAM · 1 MHz 中频”打开一页 4 MS/s 的实信号。右栏实验参数为本振 1 MHz、抽取 4 倍、双边带宽 300 kHz。点“DDC → VSA”后，输出采样率为 1 MS/s。也可以选择“DDC → I/Q”，或点曲线按钮查看双边频谱。
2. 在自己的记录上，先选定时域测量范围。频谱图上点击放置标记，用“用标记 A 作本振”设定调谐点，或用“取 A–B 频带”同时设置本振和通带宽度。调谐中心仅影响显示，本振始终按基带偏移填写。
3. 在 I/Q 或 VSA 界面，点“时域”查看当前基带点，点“定位输入”回到上一级并将游标放在最接近判决中心的采样点。状态栏显示小数位置。“返回 DDC 输入”可逐级恢复下变频前的波形、触发、选区和标记。子帧另存为快照后仍保留原始采样位置，文件不内嵌父波形。
4. 从模拟源或文件直接下变频后，单次、运行、平均和 Roll 都会对后续输入页重复整条 DDC 链。整页选区跟随页长，局部选区跟随原页内坐标。有触发记录时在新页重新查找相同序号，局部选区跟随触发位置。时基、单位或触发不再匹配时保留上一张完整结果。重新打开文件或示例会退出原链。历史保留采集页，连续录制保留原始页，MCP 共享当前显示的派生页。提取 PCM 后再下变频、独立历史帧等没有直接可重复输入的场景仅处理当前页。

编辑本振、抽取倍数、带宽或测量区时，右栏会预估输出采样率、双边通带、FIR 抽头数和有效 I/Q 点对数。把指针停在“有效输出”上可查看两端各去掉多少点。若没有完整滤波窗口或抽取后没有可用中心，转换按钮会停用并显示原因。此时可以扩大选区、减小带宽或降低抽取倍数。

运行时每一页独立滤波并舍弃两端不完整的滤波窗口，跨页不保留 FIR 状态。需要连续观察页边沿附近的突发时，可在重叠的 Roll 窗口上分析，或打开包含完整突发及其两侧滤波余量的长记录。

## 频率与相位

`DDCSettings.centerHz` 是本次本振频率 `L`，相对于输入频率原点。`phaseDegrees` 是本振在 `t = 0` 的正相位，默认 0°。输入第 `k` 点的混频时间为 `t = startS + residualS + k × intervalS`。混频复指数取 `exp(−j × (2π L t + π phaseDegrees / 180))`，之后再低通滤波并抽取。

- 只指定 `channel` 时，混频前乘以 2。实信号 `A cos(2π f t + φ)` 选取正频率分量后，得到模长约为 `A`、频率为 `f − L` 的复包络。正弦峰值 1 V 对应包络模长 1 V，等效射频均方值为 `mean(I² + Q²) / 2`。实输入也可选择负频率的共轭分量。详见 [Analog Devices 的实输入 DDC 说明](https://www.analog.com/en/resources/analog-dialogue/raqs/raq-issue-124.html)。
- 同时指定两个不同通道时，按照 `channel + j × quadrature` 解释，混频增益为 1。负频率保留符号。设定正 90° 本振相位会把输出复向量顺时针旋转 90°。
- 本振相位以输入时间轴为准。每 256 个输入点重新计算相位，限制长记录中的递推误差。平移选区不会重置本振。

绝对时间较大时，`Double` 可能无法准确表示首点加上样点偏移。例如在 2³² 秒加上 16 µs，舍入后实际增加约 16.21246 µs。若用这个舍入值驱动 125 kHz 本振，相位会偏移约 −9.56°。切片和下变频会保留乘法与加法的舍入残差，将低位 `residualS` 和对应的 `anchorS = startS` 一起存入 `metadata.startCorrection`。混频器先把高位时间与频率的乘积及其误差化为不足一周的相位，再加入低位时间产生的相位。

`.scope` 快照保留这项校正。首点高位沿用 `startS + Double(index) × intervalS` 的计算顺序。连续切片若使残差超过允许范围，会将积累的修正归入高位，再保留新的低位。读入时会校验数值有限及残差范围。为兼容接近零点的时间相减，界限取首点浮点间距和 200 万倍采样间隔浮点间距中的较大值。若重设首点时间，锚点失配的校正自动失效。无校正的记录按 0 处理，零残差不增加快照字段。普通时标与 CSV 仍使用单个 `Double`，源文件已经舍弃的绝对时间精度无法恢复。

## 选择带宽和抽取倍数

`decimation` 为整数 `D`，范围 1～65,536，默认 1。输入采样率为 `Fin`，输出采样率为 `Fout = Fin / D`。`bandwidthHz` 表示整个双边通带宽度 `B`，通带为 `−B/2 … +B/2`。例如 300 kHz 对应中心两侧各 150 kHz。

先计算阻带起点 `E = min(Fout/2, Fin/2 − |L|)`。根据输入再加两项约束。

1. 实输入的 `E` 不超过 `|L|`，使通带远离直流和另一侧镜像。实输入需选择非零本振。
2. 对已有 DDC 结果继续下变频时，必须按 `I`、`Q` 顺序输入。`E` 还不得超过上一级 `B/2 − |L|`，以免将已经衰减的过渡带当作有效信号。

要求 `0 < B < 2E`。省略带宽时取 `B = 1.6E`，即预留 20% 的半带宽作过渡带。过渡带是从 `B/2` 至 `E` 的区间，不能保证区间内信号的增益。若提示滤波窗口过长，可缩小带宽、降低抽取倍数或扩大选区。高抽取倍数下，即使参数合法，短记录也可能无法给出可用样点。

## 滤波与输出范围

采用奇数长度、实对称、直流增益归一的 Kaiser 窗低通 FIR，理想 sinc 的截止频率放在过渡带中央。用 [Kaiser 阶数与窗参数估算式](https://www.mathworks.com/help/signal/ref/kaiserord.html) 和 104 dB 设计目标估计阶数，向上取偶数，至少 32 阶。这个衰减值是设计参数，不能用于证明仪器的实际动态范围。

常规抽取使用 [Accelerate 的 FIR 抽取](https://developer.apple.com/documentation/accelerate/resampling-a-signal-with-decimation)，只计算保留点。长滤波器在输出密集时使用双精度复 FFT [重叠保留法](https://www.mathworks.com/help/dsp/ug/overlap-add-save.html)。核的中心放在零延迟位置，循环卷积中不可靠的样点分布于块两端并被丢弃。两条路径均使用同一组系数。FFT 填充和选区外的数据不会成为实际输出窗口的一部分。

令滤波器长度为 `M`，单侧半径为 `H = (M − 1) / 2`。每个输出点均对应输入中点及其左右各 `H` 个真实样点。对父帧内半开选区 `[a, b)`，仅保留满足以下条件的中心 `k`。

- `a + H ≤ k < b − H`，整个窗口位于选区内。
- `(父帧.first + k) mod D = 0`，抽取网格相对原始记录固定。

首个保留中心为 `inputFirst`。输出时间从该中心开始，间隔为父帧间隔的 `D` 倍，群延迟已补偿。`trimLeft`、`trimRight` 是左右各自未作为输出中心的边界点数，包含滤波器半径和网格对齐。若分段处理，需为目标区间两侧各保留至少 `H` 个输入点作为重叠，并按输出格点去重。

例如输入从记录 0 点开始，采样率 4 MS/s，本振 1 MHz，双边通带 300 kHz，抽取 4 倍。滤波器有 79 个系数，半径为 39 点。第一个对齐中心是输入第 40 点，相对首点为 10 µs。200 万点完整选区会产生 499,981 个 I/Q 点，输出采样率 1 MS/s。1.025 MHz 的输入音调应在基带 +25 kHz 出现，0.975 MHz 则在 −25 kHz 出现。

## 位置和元数据

`DDCResult.frame.metadata.format` 为 `ddc`，保留源文件和记录编号。`frame.first` 是抽取后网格中的绝对序号，`metadata.totalSamples` 为原记录在此网格上的总长度上限。实际可读取的点数是 `frame.count`，两者可能因选区和边界截取而不同。

| `metadata.details` 字段 | 含义 |
| --- | --- |
| `centerHz`、`loHz`、`phaseDegrees` | 累计中心频率、本级本振频率及本级正相位。累计中心为输入的 `centerHz` 加 `loHz`，可继承 SigMF 采集中心，未知原点按 0 Hz 相对频率计算 |
| `inputFormat`、`inputType`、`inputChannel`、`quadrature`、`mixerGain` | 直接父帧格式，`real` 或 `iq`，实部通道、可选虚部通道以及混频增益 |
| `inputRateHz`、`outputRateHz`、`decimation` | 输入与输出采样率、本级抽取倍数 |
| `bandwidthHz`、`stopbandHz`、`filterTaps`、`delaySamples`、`delayS` | 双边通带宽度、单侧阻带起点、FIR 长度、本级输入群延迟点数和秒数 |
| `rangeFirst`、`rangeCount`、`trimLeft`、`trimRight` | 父帧内选区起点、点数和边界截取 |
| `inputFirst`、`inputSourceFirst`、`inputStride` | 本次输出第 0 点对应的父帧内索引、父帧绝对格点序号及后续每点的父帧步长 |
| `sourceFirst`、`sourceStride`、`sourceIntervalS` | 本次输出第 0 点对应的最原始记录点号、所有级联抽取倍数的乘积、原始采样间隔 |
| `sourceDelaySamples`、`totalPhaseDegrees` | 级联滤波器在最原始记录上的单侧支撑点数、按 360° 取余的累计本振相位 |

本次结果中的第 `j` 点对应父帧局部索引 `inputFirst + j × inputStride`，对应原记录点号 `sourceFirst + j × sourceStride`。各级频率偏移相加，各级抽取步长相乘。中途改换文件格式且未保存上述元数据时，无法自动还原先前的源位置。

对 DDC 输出切片或分页读取 `.scope` 时，`sourceFirst` 始终等于当前 `frame.first × sourceStride`。`inputFirst` 和 `inputSourceFirst` 按本级步长更新。`rangeFirst` 和 `rangeCount` 变为可复现当前切片的等价父选区，原有 `trimLeft`、`trimRight` 不变。例如级联 5 倍、3 倍抽取后，若从结果中跳过 11 点，父帧索引增加 33，原始记录点号增加 165。

## 数学投影后继续下变频

对 DDC 结果做数学运算会得到单路实信号 `M`，元数据标记 `ddcProjection=real`。每个输出点对应主输入的一个样点，直接父步长 `inputStride` 为 1，`inputFirst` 为本次数学选区的起点。即使另一运算数来自不同帧或不同起点，源坐标也沿用主输入。后续切片、再次运算及 `.scope` 分页都会更新源点号并保留首点时间残差。

原始点间距和之前的 DDC 滤波半宽仍然有效。`sourceDelaySamples` 只累计 DDC 的 FIR 半宽，不能用它推算移动平均、积分等数学运算所需的全部历史。`centerHz` 仅作频轴参考。只取 I 或 Q 会合并镜像，绝对值等非线性操作还会产生新频率，因此无法从投影恢复原始复相位或确认原始边带。`M` 不继承上级复信号的有效通带或混频增益。

若 `M` 的单位仍为 V、FS、code 或 word，可按实输入选择非零本振再次下变频。输出标记 `phaseReference=realProjection`，`totalPhaseDegrees` 从投影后的第一级本振开始累计。之后继续用成对 I、Q 下变频时，新一级的有效通带约束照常适用。

以下 MCP 示例假定每次创建帧依次返回 `f1`、`f2`、`f3`、`f4`。

```jsonl
{"name":"scope_open","arguments":{"source":"demo","rf":"qamIF","count":8192}}
{"name":"scope_ddc","arguments":{"frameId":"f1","channel":"A0","centerHz":1000000,"bandwidthHz":300000,"decimation":4}}
{"name":"scope_math","arguments":{"frameId":"f2","channel":"I","op":"invert","first":10}}
{"name":"scope_ddc","arguments":{"frameId":"f3","channel":"M","centerHz":50000,"bandwidthHz":20000,"decimation":2}}
```

第一次 DDC 的首点是原始第 40 点，步长 4，滤波半宽 39 点。数学选区跳过 10 点，`M` 的首点移至原始第 80 点。第二次 DDC 的第一个滤波中心为 `M` 的第 84 点。其 `sourceMap` 应为 `sourceFirst=80+84×4=416`、`sourceStride=4×2=8`、`sourceDelaySamples=39+84×4=375`。顶层 `sourceFirst` 仍为当前帧在自身抽取网格中的序号，此例为 52。

[DDCTests](../Tests/DDCTests.swift) 覆盖有符号频率、镜像与混叠抑制、大时间戳下的绝对相位、跨选区重合、级联坐标、切片写入 `.scope` 再分页读取、损坏的映射和时间残差、卷积块交界的脉冲及频率响应，并比较直接滤波与 FFT 结果。`--large` 增加 200 万点记录和 4,096、65,536 倍抽取。

[MCP 回归测试](../Tests/rf_session.py) 验证上例、双输入异起点、多次数学投影及直接混频的相位一致性，并检查新旧数学快照和损坏的源点映射。
