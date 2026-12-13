# I²C 和 SPI 同步总线解码

在同一采样页内选取等长、同一时基的通道，给每个引脚分配独立通道。优先选取从总线空闲到再次空闲的完整事务。先查看时钟和数据的幅度，必要时调整逻辑阈值与迟滞。手动反相只作用于主数据线。若原始记录没有时基，请在确认采样率后再填入，软件不会根据通信协议猜测仪器的采样率。

| 参数 | I²C | SPI |
| --- | --- | --- |
| `data` | SDA | MOSI |
| `clock` | SCL | SCLK |
| `secondary` | 不使用 | 可选 MISO |
| `select` | 不使用 | 可选 CS，`activeHigh` 默认关闭，低有效 |
| `spiMode`、`wordBits`、`lsbFirst` | 不使用 | 0…3、1…32 位、是否先传最低位。默认模式 0、8 位、最高位先传 |

## 用示例快速核对

内置示例由 [Synchronous.swift](../Logic/Synchronous.swift) 生成，采样率为 10 MS/s。A0 是主数据，A1 是时钟。SPI 还使用 B0 作为 MISO，B1 作为低有效 CS。通道名只用于指定示例波形的列。

| 示例 | 预期结果 |
| --- | --- |
| I²C | SCL 约 400 kHz。共 3 笔事务、5 段、19 个事件。第一笔向 `0x50` 写入 `0x10` 后重复起始并读回 `0x33 0x7E`。第二笔访问十位地址 `0x2A5`，写入 `0x01` 后重复起始并读回 `0xC3`。最后探测 `0x68` 得到 NACK |
| SPI | SCLK 约 1 MHz。模式 0，8 位，最高位先传。共 3 次片选、12 个字、18 个事件。首笔 MOSI 为 `9F 00 00 00`，MISO 为 `00 EF 40 17`。最后两字的 MISO 分别为 `A5`、`5A` |

## I²C 读数

SCL 为高时，SDA 的下降沿标记 `start` 或 `restart`，上升沿标记 `stop`。其余时钟按最高位优先采 8 位和第 9 个应答位。为避免把停止或重复起始的准备阶段多算成数据位，解析器会观察 SCL 的整个高电平。`address` 和 `data` 每个事件对应一个线上字节，`bytes` 保留该字节，地址字节包括方向位。事件从首位的 SCL 上升沿延续到应答位高电平末尾。详见 [NXP UM10204 第 3.1.3–3.1.6 节](https://www.nxp.com/docs/en/user-guide/UM10204.pdf#page=9)。

- `transaction` 从 1 开始。重复起始让同一笔事务的 `segment` 加 1。每段的首个数据字节 `index` 为 0。
- `address` 给出十六进制目标地址，`addressBits` 区分 7 位和 10 位。十位寻址先收到 `part=header` 和 `addressHigh`，低 8 位未知时显示为 `0x2??` 等形式。收到 `part=low` 后才有完整地址。重复起始后的十位读头需要匹配此前已应答的目标。停止、改选目标或损坏的地址序列会使该上下文失效。参见 [NXP UM10204 第 3.1.11 节](https://www.nxp.com/docs/en/user-guide/UM10204.pdf#page=15)。
- `direction` 为 `read` 或 `write`。`ackBy` 表示应答方，`ack` 为 `ACK` 或 `NACK`。最后一个读字节的 NACK 是正常结束信号。探测时的地址 NACK 也会单独显示，单一 NACK 不会计为帧格式错误。
- `stretchCount` 表示完整观测到的较长 SCL 低电平个数。记录中至少要有 4 个低电平区间。当某个低电平长度同时达到低电平中位数的 2 倍和中位数加 2 个采样点时，标记为疑似时钟拉伸。`stretchLowSamples` 给出该字节中最长的一段低电平长度，包含正常低电平时长。例如示例中的 78 点等于 7.8 µs。控制器自身暂停也会出现相同波形，不能凭两根线判定是哪一端在驱动。见 [NXP UM10204 第 3.1.9 节](https://www.nxp.com/docs/en/user-guide/UM10204.pdf#page=12)。

`partial` 指示截断。常见的 `errors` 包括缺少起止条件或地址（`missingSTART`、`missingSTOP`、`missingAddress`）、字节未收全（`partialByte`、`missingACK`）、十位地址不完整或读头无法匹配（`missing10BitLow`、`unmatched10BitRead`）、NACK 后继续发送数据（`dataAfterNACK`）和正常读结束缺少 NACK（`missingFinalNACK`）。`dataChangedOnSample` 表示 SDA 与 SCL 上升沿落在同一样点。检查选区是否截断或采样率是否过低。当前按带应答的双向 I²C 解码，不解析 UFm 的单向格式。

## SPI 读数

按 [Microchip 的 SPI 时序表](https://onlinedocs.microchip.com/oxy/GUID-DE09DA5A-1CBB-49A8-9DA0-B2EB94E57E56-en-US-11/GUID-67490DA2-F73A-42D5-889A-2AF016ADDFE3.html)，模式由时钟空闲电平和采样相位决定。

| 模式 | CPOL | CPHA | 时钟空闲电平 | 采样沿 |
| --- | --- | --- | --- | --- |
| 0 | 0 | 0 | 低 | 第一个沿，上升 |
| 1 | 0 | 1 | 低 | 第二个沿，下降 |
| 2 | 1 | 0 | 高 | 第一个沿，下降 |
| 3 | 1 | 1 | 高 | 第二个沿，上升 |

选取 CS 后，`select` 与 `deselect` 对应实际片选边界。只在有效区间内采样，每次选中从第 0 个字开始，松开片选即结束当前字。没有提供 CS 时，从选区内第一个符合条件的时钟沿连续组字，时钟暂停不会自动重新对齐。此时 `alignment=firstSampleEdge`。若选区在片选有效期间开始或结束，`alignment=clipped`，请向外扩大选区重新检查字边界。

`word` 事件覆盖首个至最后一个采样沿。`fields.mosi` 和可选的 `fields.miso` 为按所选位序还原的十六进制数，`bits` 为实收位数。`bytes` 仅包含 MOSI 整字的数值，以高字节在前的顺序表示，不足一字节的高位补零。例如 12 位的 `0xABC` 对应 `[10,188]`。`partial` 的 `bytes` 留空，已收到的位仍可从数值和 `bits` 检查。

`partialWord` 表示字长不完整。`noSampleClock` 指片选期间没有采样沿。`clockNotIdle` 指片选切换前时钟电平与所选模式不符。`selectAtClock`、`mosiChangedOnSample` 或 `misoChangedOnSample` 指多个关键沿落在同一样点。优先检查 SPI 模式和逻辑采样率。

## 速率、置信度与分页

`baud` 来自同类采样沿的间隔，SPI 会排除跨片选区间的间隔。计算取间隔中位数，保留与它偏差不超过 25% 或 1 个采样点中较大者的周期，再按平均周期换算速率。没有完整周期时留空。延长的低电平和其他暂停不触发补位或重采样。

`confidence` 是 0…1 的候选排序分数。完整的地址、应答、有效片选边界和可重复的时钟间隔会提高得分。采样稀疏、数据过于单一、噪声和截断会降低得分。没有观测到完整的 CS 有效区间时，SPI 分数最高为 0.55，`ambiguousModes` 会列出使用相同采样沿的模式。应结合器件文档确认位序、字宽和片选极性。

`offset` 是从 0 起算的事件序号。`total` 与 `errorCount` 覆盖整个选区，同一事件的多项错误只计一次。解析时只为请求页生成显示字段，下一页仍可保留此前的地址和字边界。独立测试包含四种 SPI 模式下的高低有效片选、独立位串、异常帧和 200 万点分页。可在仓库根目录执行以下命令复核。

```bash
bash <<'BASH'
source ScopeDesk/swift.sh
"${compiler[@]}" "${base[@]}" ScopeDesk/Logic/LogicTypes.swift \
    ScopeDesk/Logic/Synchronous.swift ScopeDesk/Tests/SynchronousTests.swift -o "$out/test-Synchronous"
"$out/test-Synchronous"
BASH
```
