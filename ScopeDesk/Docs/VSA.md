# 单载波数字调制与星座测量

使用同一时基、同一单位的两路 [I/Q 波形](IQ.md)，按 `I + jQ` 解释，逆时针旋转为正频偏。选取连续、稳态的有效载荷，指定调制方式和已知符号率。建议至少 512 个符号，高阶 QAM 或噪声较大时可增加到数千个。先看 `reliable` 和 `warnings`，再解释测量值。

本工具以最近的理想星座点作为参考，没有发送端数据或训练序列。错误符号也可能恰好落在另一个理想点上，低 EVM 无法证明比特正确、调制格式正确或符合某一通信标准。

## 参数与符号位置

| 参数 | 设置 |
| --- | --- |
| `modulation` | 默认 `qpsk`。另支持 `bpsk`、`psk8`、`qam16`、`qam64`、`qam256`。 |
| `symbolRateHz` | 默认 100000 符号/秒。用采样率 Fs 除以符号率 Rs 得到每符号样点数 SPS，支持 2…4096，允许非整数。 |
| `timingOffsetSamples` | 从选区首点起算的判决时刻，以样点为单位，可带小数，范围为 0 ≤ 偏移 < SPS。省略时自动选择。 |
| `frequencyOffsetHz` | 输入的有符号载波偏移，绝对值须小于 Fs/2。给定时按指定值校正，省略时自动估计。 |
| `phaseOffsetDeg` | 选区首点的载波相位，单位为度。给定时按 360° 取余，省略时自动估计。 |
| `gain` | 正实数，表示归一化星座到接收符号的幅度倍数，省略时自动拟合。开启匹配滤波后以滤波输出为准。 |
| `rrcRollOff` | 省略时不滤波。指定 0…1 即启用根升余弦接收滤波，0 对应截断 sinc。仅在发射端使用同类脉冲成形时选择对应的滚降系数。 |
| `rrcSpan` | 接收滤波器的总跨度，以符号计，默认 10，可取 4…32 的偶数。 |
| `maxSymbols` | 默认 65536，可设 16…262144。过长输入使用选区前段，并保留定时与滤波所需的边界样点。 |

例如采样率 1 MS/s、符号率 100 ksym/s 时，每符号 10 个样点。若矩形符号覆盖第 0 至 9 点，中心为 4.5 点，随后为 14.5、24.5 点等。若选区从页内样点 100 开始，首个 `sample` 为 104.5。报告的 `firstSample` 和每个符号的 `sample` 都基于当前输入页，`index` 是结果中从 0 开始的符号序号。`samplesUsed` 包含参与分析的边界样点，`symbolCount` 只计实际判决。

## 星座与误差

所有理想星座均按等概率发送时平均能量为 1 缩放。`decision` 是星座点从 0 开始的几何索引，未指定 Gray 编码、位序或帧结构。

- BPSK 从正实轴起，QPSK 从 45° 起，8PSK 从 0° 起，均逆时针编号。
- 方形 QAM 按 Q 从低到高逐行编号，行内按 I 从低到高编号。每轴使用关于 0 对称的奇数电平。16、64、256 QAM 分别除以 √10、√42、√170。
- `i` 和 `q` 表示归一化后的实测符号 z，`idealI` 和 `idealQ` 表示判决点 d。`uniqueDecisions` 给出记录中不同判决点的个数。

报告采用 [Keysight 的 Reference RMS 口径](https://helpfiles.keysight.com/csg/89600B/Webhelp/Subsystems/digdemod/content/dlg_digdemod_comp_evmnormref.htm)。令 D = √mean(|d|²)，对应 `referenceRMS`。有限记录中各 QAM 点出现次数不等，D 可以偏离 1。比较仪器读数时，要先核对参考电平、滤波、符号选区和自动补偿项。

| 读数 | 计算 |
| --- | --- |
| `evmPercent` | 每符号 100 × abs(z − d) / D。报告给出均方根 `evmRMSPercent` 和最大值 `evmPeakPercent`。 |
| `merDB` | 10 log₁₀(Σ abs(d)² / Σ abs(z − d)²)，也等于 −20 log₁₀(EVM_RMS / 100)。零误差时省略。 |
| `magnitudeErrorPercent` | 每符号 100 × (abs(z) − abs(d)) / D。报告给出 `magnitudeErrorRMSPercent` 和绝对峰值 `magnitudeErrorPeakPercent`。 |
| `phaseErrorDeg` | z 相对 d 的有符号最短角差，单位为度。零幅度点省略相位。其余点给出 `phaseErrorRMSDeg` 和绝对峰值 `phaseErrorPeakDeg`。 |

例如固定补偿后，所有点都沿原方向缩小 5%，则幅度误差 RMS 为 5%，EVM 为 5%，MER 约为 26.02 dB。若改为自动增益，这个共同的幅度变化会被拟合吸收。相关定义可查 [EVM 归一化公式](https://www.mathworks.com/help/comm/ref/comm.evm-system-object.html) 和 [MER 公式](https://www.mathworks.com/help/comm/ref/comm.mer-system-object.html)。

## 同步与匹配滤波

1. 根据旋转对称阶数 M，在复信号的 M 次幂频谱上搜索载波，细化谱峰后先去除粗频偏。M 对 BPSK 为 2，对 8PSK 为 8，对 QPSK 和方形 QAM 为 4。自动搜索适合绝对频偏小于 Rs/(2M) 的输入，超范围可能折回到错误频偏。已知较大偏移时应手动指定。[M 次幂频偏估计原理](https://www.mathworks.com/help/comm/ref/comm.coarsefrequencycompensator-system-object.html)
2. 可选根升余弦滤波器按单位能量归一化，抽头数为 2 × round(rrcSpan × SPS / 2) + 1。使用重叠保留法完成复数卷积，时间戳已补偿对称滤波器延迟。每端去掉半个滤波器长度向下取整的样点，再去掉 12 点以保证分数延迟插值有完整支撑。有限长度会引入少量残余码间干扰。[根升余弦滤波器及级联特性](https://www.mathworks.com/help/signal/ref/rcosdesign.html)
3. 从边沿能量的周期性定位矩形信号的眼图中心。对成形信号或周期性较弱的信号，搜索归一化四阶矩较小的定时位置，再按判决误差细化。原始样点用线性插值，匹配滤波后用 Lanczos 插值。插值和滤波会改变噪声带宽。
4. 在符号序列上细化残余频偏，结合最近星座点迭代拟合共同增益、相位和相位斜率。给定的手动补偿保持固定。自动相位仅确定到 360°/M 的整数倍，使用以 0° 为中心的等效角度。要恢复绝对编号，需要已知相位或独立的训练序列。[载波同步的相位模糊](https://www.mathworks.com/help/comm/ref/comm.carriersynchronizer-system-object.html)

## 可信度与适用范围

- 无信号或可用记录不足 16 个完整符号时，保留设置、样点信息和告警。少于 64 个符号、星座覆盖不足、相邻符号高度相关、判决变化只出现在固定间隔、自动定时证据不足或频偏可能折回时，报告标记为不可靠。固定测试序列也可能触发这些检查。
- BPSK、QPSK、8PSK、16QAM、64QAM、256QAM 的 RMS EVM 提示阈值依次为 25%、20%、15%、12%、7%、4%。这些是本工具用于识别明显失锁的经验值。峰值 EVM 超过 100% 或出现无效相位同样告警。
- 每段使用固定符号率、一个定时偏移和线性载波相位模型。长时间漂移、多径、突发间歇、I/Q 失衡和直流偏置会影响结果。没有自适应均衡、时钟漂移跟踪、码流恢复或协议合规判定。建议缩短选区并复核多段读数。
- 报告 JSON 省略完整的符号数组，未定义的测量项也省略。[独立测试](../Tests/VSATests.swift) 含六种星座、非整数 SPS、独立生成的成形波形、噪声、偏差、手动补偿、错误符号率和无信号负例。`--sweep` 运行 720 组可重复的随机输入，`--large` 检查最大符号数及 200 万点长滤波记录。
