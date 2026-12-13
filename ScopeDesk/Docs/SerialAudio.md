# 串行音频波形解码

三路信号需要共用时间轴。SD 是数据，BCLK 是位时钟，WS 或 FS 指示声道或帧边界。先选准 BCLK 采样边沿，再对照接收端配置填写字长和槽宽。波形中出现一串零，可能是填充，也可能是音频本身。

## 工作台操作

进入“示例 → 数字音频”可分别载入 I²S、LJ、RJ 和 TDM 的长示例。点“总线”配置 SD、BCLK、WS / FS。在解码参数中选择采样沿、同步极性和有效字长。TDM 可另填时隙数、槽宽和同步延迟。点事件查看有符号样值，用“定位到时域”核对数据位。

确认格式后点“提取 PCM → 音频”。默认提取全部时隙，超过 8 路时需分批选择。打开时隙选择器可以指定声道顺序及标称采样率。用“原始字”从主声道的游标或选区端点回查总线事件。详见[单音分析和返回原始事件](Audio.md)、[WAV 导出](WaveAudio.md)及 [MCP 批量提取](MCP.md)。

自动识别在候选结果里提供可重放的设置。发现固定数量的全零首位或尾位且剩余位数是常用精度时，会给出字长候选，并标注 `widthSource=paddingCandidate`。这不能证明器件的真实有效位数。满槽 LJ 与 RJ、无填充的 I²S 等波形仍需核对原始格式。TDM 帧长可按多种方式划分时，会列出可行布局，自动识别优先预览常见的 4、8、16、32 或 2 槽布局。直接按 TDM 解码时可指定任意合法布局。

## 自动识别的依据

- 将 SD 的前 2048 次跳变与最近的 BCLK 边沿比较。若明显集中在一侧，推荐在另一侧采样，标记 `edgeSource=dataTransitions`。证据不足时默认上升沿。双声道 WS 的左右命名无法由占空比判断。
- TDM 对比 FS 完整高、低脉冲的中位宽度。相差至少 3 倍时优先尝试短脉冲为有效电平，标记 `polaritySource=shortPulse`。脉宽接近时请手动核对极性。
- 对可预览的 TDM 布局，比较一拍与零拍延迟。连续尾零支持常见字长时，会标记 `delaySource=paddingCandidate`，否则保留默认一拍。多种槽数与槽宽均可能成立时，`possibleLayouts` 会列出所有可行的组合。即使推荐解码没有时序错误，仍须核对设备配置。手动指定参数后解码器直接按设置取样。

## 离线校验

`LogicDecode.serialAudioExample` 生成 1024 帧 48 kHz 正弦。A0 接 SD，A1 接 BCLK，B0 接 WS/FS，每个 BCLK 周期有 4 个示波采样点。下表的示波采样率用于还原时间轴，每个声道的 PCM 采样率均为 48 kHz。

| 格式 | 示波采样率 | BCLK | 每路点数 | `wordBits` | `slotBits` | `slots` | 事件数 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `i2s` 长示例 | 9.216 MS/s | 2.304 MHz | 196,608 | 16 | 24 | 2 | 2,048 |
| `lj` 左对齐 | 9.216 MS/s | 2.304 MHz | 196,608 | 16 | 24 | 2 | 2,048 |
| `rj` 右对齐 | 9.216 MS/s | 2.304 MHz | 196,608 | 16 | 24 | 2 | 2,048 |
| `tdm` 时分复用 | 12.288 MS/s | 3.072 MHz | 262,144 | 16 | 16 | 4 | 4,096 |

时隙 0 和 1 的频率为 750、1,500 Hz，峰值为 24,000、20,000 个补码计数。TDM 的时隙 2 和 3 分别为 2,250、3,000 Hz，峰值 16,000、12,000。TDM 同步高电平持续一拍，`bitDelay=1`。全部示例在上升沿取数。兼容的 I²S 短示例另由 `peripheralExample` 生成，使用 B1 作 WS、10 MS/s、16 位槽、8 帧共 16 个样值。

## 帧同步与有效位

下表以采样边沿第一次看到 WS 或 FS 进入新电平为第 0 拍。一个槽包含一个有符号样值和可选的填充位。数据按最高有效位在先的二进制补码解读。

| 格式 | 默认有效电平 | 有效位位置 |
| --- | --- | --- |
| I²S | WS 低为左声道 | 每次 WS 切换后的第 1 拍是新声道的 MSB，第 0 拍仍属于前一槽 |
| LJ | WS 高为左声道 | 第 0 拍是新声道的 MSB，填充位在后 |
| RJ | WS 高为左声道 | 填充位在前，MSB 位于第 `slotBits − wordBits` 拍，LSB 与槽的末拍重合 |
| TDM | FS 高有效 | 每次进入有效电平后等待 `bitDelay` 拍开始第 0 槽，后续各槽连续，槽内左对齐 |

- `fallingClock=true` 改为下降沿采样。`frameActiveLow=true` 选择左声道低电平或 FS 低有效，`false` 选择高电平。两项极性设置相互独立。
- `wordBits` 支持 8、16、20、24、32。设为 0 时按整个时隙解释，`widthSource=slot` 表示有效精度仍需核实。实际 16 位左对齐到 24 位槽时按全槽读取会把样值放大 256 倍。右对齐的前导零还可能使负数看似正数。
- `slotBits` 可指定 8 至 64，且至少容纳有效字长。双声道未指定时分别统计两种 WS 电平占用的 BCLK 拍数。两侧不等宽时需明确 `wordBits`，分别参考 `leftSlotBits` 与 `rightSlotBits`。自动字长只接受支持的等宽槽。
- 双声道固定 2 槽。TDM 的 `slots` 取 2 至 32，`bitDelay` 默认 1，可取 0 至 31 且须小于整帧拍数。给定槽宽或槽数之一时，利用完整 FS 周期推导另一项。64 拍可能对应 2×32、4×16 或 8×8，候选不唯一时返回 `reason=ambiguousTDMSlots` 和 `possibleLayouts`，不输出假定的 PCM。没有两个同向 FS 边沿时需要同时填写两项。

## 事件与可信度

每个 `sample` 事件的 `fields` 含从 0 起算的 `frame`、`slot`，以及 `channel`、`bits`、`slotBits`、`sample`。双声道为 `left`、`right`，TDM 依次为 `slot0`、`slot1` 等。`sample` 是十进制有符号值。`bytes` 按大端顺序保留有效位，20 位字占 3 字节，最高 4 位补零。`first` 到 `first + count - 1` 覆盖有效载荷的首末采样边沿。缺失数据的 `partial` 不输出样值，`bits` 表示实收位数。

`baud` 与 `details.bitClockHz` 为 BCLK 频率，`details.sampleRateHz` 和 `frameRateHz` 为帧率。优先测量同向同步边沿之间的时间。样本不足时以 BCLK 除以每帧拍数估计，标记 `sampleRateSource=bitClock`。对相邻量化周期取加权平均，重复帧拍数一致且与独立位时钟测量接近时，使用完整帧校正短记录的端点误差。时钟或配置在记录中发生持续变化时应分段解码。

`details.frames` 只计完整无错帧。完整前缀恰好与已知槽或帧宽相符时可恢复记录开头的样值，标记 `startObserved=false`。无法对齐的开头在 `skippedPrefixBits` 中计数。`slotClosed=false` 表示没有看到后续边界。分页不会重置帧编号，`limit=0` 仍统计全窗口，有流式消费者时交付所有事件。

| 诊断 | 含义 |
| --- | --- |
| `clockTiming`、`dataChangedOnSample` | BCLK 间隔异常，或采样点恰逢数据变化。检查采样率与边沿设置 |
| `wsGlitch` | 两个采样边沿之间存在多次 WS/FS 跳变 |
| `slotWidth`、`shortWord` | 已闭合的槽长异常或不足以容纳有效字长 |
| `frameWidth` | TDM 整帧长度异常。下一条有效同步边沿重新确定第 0 槽 |
| `truncated`、`truncatedFrame` | 采集在槽或 TDM 帧内结束。可读样值仍保留错误标记 |
| `discardedNonzero=true` | 舍弃的填充位含 1。设备可能使用符号扩展或其他内容，此项只提示检查对齐 |

置信度评估时序和当前配置的吻合程度。有效位占满槽时 LJ 与 RJ 的比特序列完全相同，会报告 `ambiguity=lj,rj`。等占空比 FS 也可能是立体声 WS。未知载荷无法单独证明 I²S 的一拍相位、左右声道命名、有效字长或 TDM 声道分配。数据全零时尤其需要核对器件配置。此实现面向单条 SD、等宽连续 TDM 槽和固定采样边沿，不涵盖多数据线、双沿传输或设备专用的非连续槽映射。

## 时序依据

- [NXP UM11732 第 3.1、3.2 节](https://www.nxp.com/docs/en/user-manual/UM11732.pdf#page=4) 定义 I²S 补码、位序、WS 极性及提前一拍的关系。
- [Analog Devices ADAU1442/1445/1446 串行端口时序与图 22 至 24](https://www.analog.com/media/en/technical-documentation/data-sheets/ADAU1442_1445_1446.pdf#page=33) 对照左对齐、右对齐和 I²S。不同器件的极性与字长应查对应手册。
- [Cirrus Logic WM8958 图 61、62](https://statics.cirrus.com/pubs/proDatasheet/WM8958_v3.5.pdf#page=174) 展示连续 TDM 槽在 DSP A 与 DSP B 下的一拍延时与零延时。软件提供的其他延时是可配置选项。
