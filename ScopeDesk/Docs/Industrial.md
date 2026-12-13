# Modbus RTU 与 DMX512

[解码器](../Logic/Industrial.swift) 读取收发器逻辑侧的单路波形，要求空闲高、最低有效位在前，采样率已知且每位至少 4 点。需要反相时使用公共层的 `inverted`。两种协议共用 [UART 位中心采样与时钟拟合](Serial.md)，只分析当前选区，不向总线发送数据。

每个事件的 `first` 是首样点，`count` 为覆盖的样点数。内核坐标相对于选区，公共层换算为整帧坐标。`offset` 和 `limit` 以事件计数。翻页和仅评分的 `limit=0` 都会遍历完整选区，`total`、`errorCount` 和 `confidence` 不随页码变化。`errorCount` 统计含错误的事件数。评分综合有效帧或包、有效槽比例、边沿时序和毛刺，用于比较候选协议。

## Modbus RTU

`bus=modbus` 使用 8 位数据，支持 `none`、`even`、`odd` 校验及 1 或 2 位停止位。省略 `baud` 时按边沿估计速率。校验位与停止位需按记录配置。示例默认使用兼容格式 8N1。[Modbus 串行线指南 V1.02 第 2.5.1 节](https://www.modbus.org/file/secure/modbusoverserial.pdf#page=12) 使用 11 位字符，默认 8E1，另有 8O1 和 8N2。

| 波特率 | 字符间允许的最大静默 t1.5 | 分帧所需最小静默 t3.5 |
| --- | --- | --- |
| 不超过 19200 | 1.5 个实际配置的字符时间 | 3.5 个实际配置的字符时间 |
| 高于 19200 | 750 µs | 1750 µs |

从上一字的停止位末尾到下一起始位计时，边界预留 1 个样点的量化误差。超过 t1.5 且不足 t3.5 的静默标记 `interCharacterGap`，不会将两段单独当作合法帧。`details` 给出 `timing`、`t15Samples`、`t35Samples`、`validFrames`。选区两端静默不足时分别注明 `silenceBefore=false` 或 `silenceAfter=false`，仍尝试校验可见报文。详见[分帧与 CRC 规则](https://www.modbus.org/file/secure/modbusoverserial.pdf#page=13)。

每个 `frame` 从首字起始位覆盖到末字停止位，`bytes` 保留整个应用数据单元，包括地址、功能码和低字节在前的 CRC-16/MODBUS。`fields.length` 统计完整字节数。长度超出 4 到 256 时标记 `length`，最多保留前 256 字节。截断、Break 或超长帧不会对前缀计算 CRC。普通帧给出 `crc`、`crcOK`，不匹配时另列 `expectedCRC` 和 `crc` 错误。停止位、奇偶校验和不完整字分别对应 `framing`、`parity`、`truncated`。

`address` 使用十进制设备地址，0 表示广播，1 到 247 表示单站。`function` 使用十六进制。按 [Modbus 应用协议 V1.1b3 第 6 章](https://www.modbus.org/docs/Modbus_Application_Protocol_V1_1b3.pdf#page=15) 展开常见功能，协议原文也可从 [Modbus Organization 规范目录](https://www.modbus.org/modbus-specifications) 获取。

| 功能码 | 解码结果 |
| --- | --- |
| `01`、`02`、`03`、`04` | 读取线圈、离散输入、保持寄存器或输入寄存器。请求列出 `startAddress` 和 `quantity`，响应列出 `byteCount`，寄存器响应再列出数量及 `registers` |
| `05`、`06` | 单线圈或单寄存器操作，列出地址和 `value`。单站请求和正常回显相同，标记 `direction=requestOrEcho` |
| `0F`、`10` | 多线圈或多寄存器操作，列出地址和数量。请求额外列出字节数，`10` 请求提供寄存器预览 |
| 最高位置位 | 异常响应列出 `requestFunction` 和 `exception`。合法异常响应本身不会被计为物理解码错误 |

`startAddress` 从零计数。寄存器按高字节在前合并为 16 位无符号数。`registers` 最多预览前 8 个，逗号分隔。其余数据可从 `bytes` 读取。单线波形无法总是判别方向，位读取的三字节响应可能与请求同形，此时 `direction=ambiguous`。其他功能保留原始数据和 CRC，`direction=unknown`。解码不关联请求与响应，也不推断设备私有寄存器映射。数量、地址范围、字节数、广播或线圈值异常分别用 `quantity`、`addressRange`、`byteCount`、`broadcast`、`coilValue` 标记。

## DMX512-A

`bus=dmx512` 固定使用 250000 波特、8N2，最低采样率 1 MS/s。首先寻找持续约 11 位以上的低电平作为候选 Break，再检查 Break 和高电平分隔符 MAB。首个候选 Break 之前的孤立字节没有槽位依据，会跳过。没有候选时返回 `reason=noBreak`。采集从低电平中途开始时，`startObserved=false` 表示 Break 长度仅为可见部分。

按 [ANSI E1.11-2024 表 6、表 7 及第 9.1 节](https://tsp.esta.org/tsp/documents/docs/ANSI%20E1.11%20-%202024.pdf#page=30) 检查时序。下限按采样率折算并向下取整至整样点。观测值满足接收门槛、超出发送范围时，以 `timing=receiverOnly` 提示。

| 区间 | 接收判据 | 发送范围 |
| --- | --- | --- |
| Break | 至少 88 µs，短于 1 s | 至少 92 µs，短于 1 s |
| MAB | 至少 8 µs，短于 1 s | 至少 12 µs，短于 1 s |
| 两个可见 Break 起点间隔 | 1196 µs 到 1.25 s | 1204 µs 到 1 s |

按[槽格式](https://tsp.esta.org/tsp/documents/docs/ANSI%20E1.11%20-%202024.pdf#page=26)和[包长度规则](https://tsp.esta.org/tsp/documents/docs/ANSI%20E1.11%20-%202024.pdf#page=28)，一个包有 1 个 `startCode` 事件和 0 到 512 个 `slot` 事件。每个事件覆盖相应字的 11 位，`bytes` 含单个观测值。`packet` 从 1 计数，`slot` 从 0 计数，0 对应起始码。`startCode` 为十六进制，保留非零起始码但不解释其上层协议。每次 Break 重新计槽。`details.packets` 统计候选包，`validPackets` 统计全部可见槽均通过检查的包。

起始码事件另含 `breakSamples`、`mabSamples`、`breakUS`、`mabUS`。观测到前一包时可附带 `breakToBreakUS` 和前包末字到本次 Break 的空闲 `mbbUS`。起始码缺失时单列 `break` 事件并标记 `missingStartCode`。时序异常包括 `shortBreak`、`shortMAB`、`breakToBreak` 和 `timeout`。缺少任一停止位标记 `framing`。起始序列或槽有错后，同包后续槽标记 `discarded`，保留原始读数供排查。超出 512 的槽标记 `slotOverflow`，截断的槽标记 `truncated` 且 `bytes` 为空。极短 Break、与起始位粘连的低电平以及整字边界处的截断可能无法唯一判别。

## 离线复核

内置 A0 示例均为 10 MS/s。Modbus 示例使用 19200 8N1，地址 1 的 `03` 请求从地址 0 读取两个保持寄存器，响应值为 10 和 20。DMX512 示例含 100 µs Break、12 µs MAB、零起始码和 512 个槽值，依次从 0 升到 255，再从 255 降至 0。以单包为例，`offset=511` 和 `limit=2` 会得到第 511、512 槽，值分别为 1 和 0。

在仓库根目录的 Bash 中运行以下命令，可用独立合成波形复核字符配置、临界间隔、CRC、损坏帧、长包分页、两百万样点和 2000 组随机噪声。

```bash
source ScopeDesk/swift.sh
"${compiler[@]}" "${base[@]}" -O -whole-module-optimization \
  ScopeDesk/Logic/{LogicTypes,Serial,Industrial}.swift \
  ScopeDesk/Tests/IndustrialTests.swift -o "$out/test-Industrial"
"$out/test-Industrial" --extended
```
