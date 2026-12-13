# 1-Wire 和 I²S

两个示例均使用 10 MS/s 的合成数据。事件点号从 0 开始，`total`、`errorCount` 和 `confidence` 针对整个选区。分页时只格式化当前页的事件。错误数按有错误的事件计数，置信度只用于候选排序。

## 1-Wire

选择一根空闲为高的 DQ 线作为 `data`，示例使用 A0。若波形方向相反，启用主数据反相。建议保留复位前的空闲段和整个应答过程。标准速率最少使用 200 kS/s，Overdrive 最少使用 1 MS/s。这是解析器的最低门槛，检查短至 1 µs 的低脉冲时应明显提高采样率。

| 模式 | 复位低电平 | 释放后等待 | 存在脉冲低电平 | 解码判定位点 |
| --- | --- | --- | --- | --- |
| 标准 | 至少 480 µs | 15…60 µs | 60…240 µs | 下降沿后 15 µs |
| Overdrive | 48…80 µs | 2…6 µs | 8…24 µs | 下降沿后 2 µs |

时序依据为 [Analog Devices DS2431 第 2–4 页](https://www.analog.com/media/en/technical-documentation/data-sheets/ds2431.pdf#page=2)和[软件时序建议](https://www.analog.com/en/resources/technical-articles/1wire-communication-through-software.html)。解析器允许约一个样点的边沿量化误差。不同器件的要求存在差异，表中判定位点用于离线解码。单根 DQ 线无法直接区分是哪一端在拉低。

默认通过复位、存在脉冲和相邻时隙间距判断速率。也可用 `baud` 指定初始标称值，标准档为 8000…17000 bit/s，Overdrive 档为 60000…143000 bit/s。相邻时隙间隔在标准档约 60…125 µs、Overdrive 档约 7…17 µs 时用于估算，剔除偏离众数超过 25% 且超过一个采样点的间隔。较长的空闲间隔不补位。`standardBaud` 和 `overdriveBaud` 分别报告各档的估计值。手动选择 Overdrive 后若首先观测到标准长复位，`modeOverride=standardReset` 表示改为标准档。`0x3C` 或 `0x69` 后按 Overdrive 解码，直到标准长复位，混合速率标记为 `speed=mixed`。

- `reset` 和 `presence` 给出实测低电平时长 `lowUS`，存在脉冲另有等待时间 `delayUS`。没有复位时，从首个可观测时隙试分组，`alignment=firstSlot`，不推断 ROM 指令。
- 每 8 个时隙按最低位在前组成字节。`wireBits` 按时间顺序列出位值。`slotOffsets` 和 `lowSamples` 是逗号分隔的样点数，前者相对该事件首点。若读零时观察到主机短暂释放后又被拉低，`splitRead=true`，低电平长度包含两段之间的短间隔。
- 每次复位后只将第一字节作为 `command`。识别 Read ROM、Match ROM、Skip ROM、Resume、Overdrive Skip/Match ROM、Search ROM 和 Conditional Search。搜索按数据、补码、选择分支三个时隙还原一位，每个 `rom` 事件覆盖 24 个时隙。`conflictMask` 标明有分歧的位，结果只反映本次选中的路径。见 [1-Wire 搜索算法](https://www.analog.com/en/resources/app-notes/1wire-search-algorithm.html)和 [DS2431 指令流程](https://www.analog.com/media/en/technical-documentation/data-sheets/ds2431.pdf#page=14)。
- 64 位 ROM 的最后一字节核验前 7 字节。只有 Match 路径选中通过校验的 `0x28` 家族 ROM，且紧跟 `0xBE`，才按 DS18B20 兼容格式核验 9 字节暂存区。Skip ROM 后不猜器件类型。`crcExpected`、`crcReceived` 和 `crcOK` 分别给出计算值、接收值和比较结果。Dallas CRC-8 使用多项式 `x⁸ + x⁵ + x⁴ + 1`，初值为 0，低位先行时反馈常数为 `0x8C`。参见 [Dallas CRC 说明](https://www.analog.com/en/resources/design-notes/simple-software-validates-the-hardware-crc-and-detects-errors.html)和 [DS18B20 数据表](https://www.analog.com/media/en/technical-documentation/data-sheets/ds18b20.pdf#page=8)。

若出现 `missingPresence`、`slotTiming`、`truncatedROM`、`truncatedScratchpad` 或 `crc8`，请先检查选区起止、采样率和阈值。`undersampledOverdrive` 表示切速后采样率不足，暂停解释后续时隙。未知器件功能码保留为 `function` 和原始数据，余下不足 8 位的时隙可显示为 `bits`。

示例含 2 次复位与存在脉冲、224 个时隙和 32 个事件。位间隔为 70 µs。读 ROM 和匹配 ROM 都得到按线上字节顺序排列的 `2811223344556656`，随后暂存区的 CRC 为 `0x70`。三次校验均应通过。

## I²S

将 SD、SCK、WS 分别映射到 `data`、`clock`、`select`。短示例对应 A0、A1、B1。工作台加载 [1024 帧音频示例](SerialAudio.md)，WS 改用 B0。以 SCK 上升沿采样，WS 低电平选左声道，高电平选右声道。检测到 WS 新电平时，当前位仍属于前一字，下一拍才是新字的最高位。数据按最高位在前的二进制补码解释。详见 [NXP UM11732 第 3 节](https://www.nxp.com/docs/en/user-manual/UM11732.pdf#page=4)。

`wordBits` 可选 8、16、20、24 或 32。自动模式取相同的左右槽宽，槽宽不同或超出支持字长时需手动指定。32 位时隙内传输 24 位有效音频时应手动选 24 位。解析器不会根据尾随零断定音频精度。左右时隙允许不同长度。若首个 WS 边界前的数据长度与设定或测得的槽宽一致，可恢复该字并标记 `startObserved=false`，其余不完整前缀跳过。标准 I²S 使用一拍延时。其他布局请选择 [LJ、RJ 或多通道 TDM](SerialAudio.md)。

`baud` 和 `bitClockHz` 为位时钟。`frameRateHz` 按同方向 WS 变化之间的周期估计。`sample` 事件包含 `channel`、从 0 开始的 `frame`、有符号整数 `sample` 与 `slotBits`，`bytes` 按高字节在前给出有效字。`discardedNonzero` 表示舍弃的低位中含有非零值。`frames` 仅统计无错误的左右成对样本。重点检查 `wsGlitch`、`dataChangedOnSample`、`slotWidth`、`shortWord` 和 `truncated`，缺失的样点不会自动补零。

短示例一个周期 2560 点，SCK 为 1 MHz，帧率 31.25 kHz，每声道 16 位。应得到 8 个立体声帧和 16 个采样事件，取值包含 −32768 和 32767。

## 独立验证

在仓库根目录执行以下离线测试。它们覆盖独立位串、两档速率与中途切速、搜索分支与 CRC 错误、音频位序与边界、分页及 200 万点记录。

```bash
bash <<'BASH'
source ScopeDesk/swift.sh
"${compiler[@]}" "${base[@]}" ScopeDesk/Logic/LogicTypes.swift \
    ScopeDesk/Logic/{Peripheral,SerialAudio}.swift ScopeDesk/Tests/PeripheralTests.swift -o "$out/test-Peripheral"
"$out/test-Peripheral"
BASH
```
