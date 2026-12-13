# UART、RS-232 与 LIN 解码

[串行解码器](../Logic/Serial.swift) 在已知采样率的单路逻辑波形上工作。解码只读取当前选区。每个事件的 `first` 为首样点，`count` 为覆盖的样点数，范围为 `[first, first + count)`。内核从选区的第 0 点计数，公共层负责换算到整帧。分页参数 `offset`、`limit` 以事件为单位，`total`、`errorCount`、`confidence` 始终统计完整选区。`errorCount` 统计有错误的事件数，一帧可以有多条错误。

## 线路与时钟

| 协议 | 原始空闲电平 | 数据位 | 校验位 | 停止位 |
| --- | --- | --- | --- | --- |
| UART | 高 | 5 到 8 | `none`、`odd`、`even` | 1 或 2 |
| RS-232 | 低 | 5 到 8 | `none`、`odd`、`even` | 1 或 2 |
| LIN | 高 | 8 | 无 | 1 |

按最低有效位在前解码。RS-232 在电气线路侧将负电平定义为逻辑 1，解码器会单独反转逻辑极性。若记录来自收发器的逻辑侧，按 UART 选择。公共层的手动反相另行生效。帧格式见 [Microchip USART 帧结构](https://onlinedocs.microchip.com/oxy/GUID-2BBF0A73-A043-4A40-A6CA-0FF154E4BFFE-en-US-11/GUID-7BA3A2AA-EFBF-4C3A-BB96-17B8A413DE69.html)，线路极性见 [TI RS-232 FAQ 第 1 节](https://www.ti.com/lit/an/slla544/slla544.pdf#page=2)。

每位至少需要 4 个采样点。已知波特率时应填入 `baud`。不指定时，LIN 优先根据 Break 后 `0x55` 的交替边沿估计位宽，其他情况按边沿间隔拟合。最多抽取 2048 段间隔，用整数倍拟合位宽并以停止位、校验位筛选候选。在采样量化误差范围内，估计值可归入常用波特率，容差不超过 0.8%。帧内按小数位宽定位，每个起始位重新同步，位中心及其左右两点采用多数判决。相关时序见 [ADI 的 UART 时钟精度说明](https://www.analog.com/en/resources/technical-articles/determining-clock-accuracy-requirements-for-uart-communications.html)。

结果中的 `baudSource` 为 `specified`、`sync` 或 `edges`。`samplesPerBit` 为每位采样点数。缺少跳变、无法估计速率、缺少起始位或找不到 LIN Break 时，可检查 `details.reason`。`ignoredGlitches` 统计被跳过的过窄起始脉冲，`offGridEdges` 统计偏离预计位边界的帧内跳变。`confidence` 是 0 到 1 的启发式评分。有效字节或帧的比例、错位边沿、重复符号和样本量会影响评分。纯时钟波形可能看起来像一串 `0x55`，短记录或重复模式建议指定波特率核对。评分不能证明物理接口类型。

## UART 与 RS-232 事件

- `byte` 含一个数值字节，`value` 为十六进制读数，可打印字符同时显示在 `fields.ascii`。选择奇偶校验时，`fields.parityBit` 为实际读到的位。`errors` 中的 `parity` 和 `framing` 分别表示奇偶校验错误、停止位异常，仍保留所读数据。
- `break` 表示持续低电平覆盖完整逻辑字。`fields.bits` 给出观测长度，Break 单独计数，不按坏字节重复累计。判据参见 [Microchip Receive Break](https://onlinedocs.microchip.com/oxy/GUID-FE7C04FE-3F77-40DF-9EBC-0B59D367E555-en-US-4/GUID-786D5D95-C285-4A05-AF2D-BBF3684E9933.html)。
- `truncated` 表示记录末端或后续 Break 截断了一字，缺失的数据不补零。若选区第一点已处于逻辑低电平，首事件会带 `startObserved=false`，实际起始边沿可能早于选区。

## LIN 事件

每次观测到 Break 输出一个 `frame`，从 Break 起点到最后一个字节的停止位，包含字节间空闲。接收搜索门槛为 11 位低电平。发送侧应至少有 13 位低电平和 1 位高电平分隔符。同步字节为 `0x55`，保护标识符 PID 的低 6 位为 ID，其余两位按规范独立检查。详见 [LIN 2.2A 第 2.3.1 节](https://www.lin-cia.org/fileadmin/microsites/lin-cia.org/resources/documents/LIN_2.2A.pdf#page=29)。

`bytes` 仅含 1 到 8 字节的数据载荷。`fields` 另列 `sync`、`id`、`pid`、`breakBits`、`delimiterBits`、`checksum`、`checksumModel`。经典校验 `classic` 对数据字节求带回卷进位的和后按位取反，增强校验 `enhanced` 还把 PID 纳入累加。ID `0x3C` 与 `0x3D` 必须使用经典校验和 8 字节载荷。依据为 [LIN 2.2A 校验和](https://www.lin-cia.org/fileadmin/microsites/lin-cia.org/resources/documents/LIN_2.2A.pdf#page=32) 及[诊断帧](https://www.lin-cia.org/fileadmin/microsites/lin-cia.org/resources/documents/LIN_2.2A.pdf#page=37)。

未加载网络的 LDF 描述文件。解码器以新 Break 或选区末尾划定响应边界，将完整响应的最后一字节作为校验字节，普通 ID 同时比对两种校验。不会在长响应里搜索碰巧校验通过的短前缀。若恰好在字节边界截断，可能表现为校验错误，甚至可能碰巧符合较短的载荷长度。`lengthSource=observed` 表示长度由记录推断。该功能不重组上层诊断报文。

| 错误码 | 对应检查 |
| --- | --- |
| `shortBreak`、`delimiter` | Break 或分隔符过短 |
| `sync`、`pidParity`、`reservedId` | 同步字节、保护位或保留 ID 异常 |
| `framing`、`truncated` | 字节停止位异常、记录不完整 |
| `length`、`diagnosticLength` | 超过 8 字节载荷、诊断帧长度不符 |
| `checksum` | 校验和不匹配，可查看 `expectedClassic` 及适用时的 `expectedEnhanced` |

## 离线复核

内置示例采用 A0、10 MS/s。UART 和 RS-232 为 115200 8N1，可分别读出 `ScopeDesk UART` 与 `ScopeDesk RS232`，末尾有 CR/LF。LIN 为 19200，第一帧 ID `0x12`、载荷 `34 56 78 9A`、增强校验 `CF`，第二帧 ID `0x31`、载荷 `4A 55 93 E5`、经典校验 `E6`。

在仓库根目录的 Bash 中运行下列命令，可独立检查 24 种串口配置、两种物理极性、正常及损坏的 LIN 帧、两百万点分页，并额外复核 5000 组可重复的位宽与载荷组合。测试仅用合成位流。

```bash
source ScopeDesk/swift.sh
"${compiler[@]}" "${base[@]}" -O -whole-module-optimization \
  ScopeDesk/Logic/LogicTypes.swift ScopeDesk/Logic/Serial.swift \
  ScopeDesk/Tests/SerialTests.swift -o "$out/test-Serial"
"$out/test-Serial" --extended
```
