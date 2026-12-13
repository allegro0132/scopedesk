# USB 2.0 低速与全速波形解码

选择同步采集的两条数字化波形，将 `data` 设为 D+，`secondary` 设为 D−。示例用 A0、A1。手工配置时请先核对两路顺序、采样率和阈值，并尽量保留包前的空闲段、SYNC 与包尾。总线选择决定速率。解析器至少需要每位 4 个样点，建议在条件允许时使用每位 8 点以上。

| 总线 | 传输速率 | 空闲 J | 最低采样率 | 96 MS/s 示例 |
| --- | --- | --- | --- | --- |
| `usbls` | 1.5 Mbit/s | D+ 低、D− 高 | 6 MS/s | 64 点/位，41216 点 |
| `usbfs` | 12 Mbit/s | D+ 高、D− 低 | 48 MS/s | 8 点/位，5408 点 |

该功能面向已采集的 LS/FS 电平。它不判断 USB 电气合规性，也不解析 480 Mbit/s 高速、SuperSpeed 或 USB-C CC 线上的 PD 报文。

## 读懂结果

事件按时间顺序排列。`first` 为起始点号，`count` 为点数，常规包包含 SYNC、PID、正文和 EOP。`bytes` 从 PID 开始，保留去填充后的完整字节，包括收到的 CRC。`fields.pid` 是名称，`fields.pidHex` 是原始 PID。校验和地址字段均为字符串。

| `kind` | 含义与常用字段 |
| --- | --- |
| `token` | OUT、IN、SETUP 的 `address` 和 `endpoint`。全速 SOF 的 `frame` 是 11 位帧号。 |
| `data` | DATA0 或 DATA1。有效载荷为 `bytes` 中下标 1 开始的 `payloadLength` 字节，允许零长度。 |
| `handshake` | ACK、NAK、STALL。NAK 和 STALL 也是有效握手包。 |
| `preamble` | 全速 PRE 后有至少 4 位空闲。只标出前导，混合速率总线需另外选取低速信号对应的区间与极性。 |
| `keepAlive` | 低速空闲期间单独出现的有效 EOP。 |
| `resetCandidate`、`reset` | 连续 SE0 超过 2.5 µs 时标记候选，达到 10 ms 时标记复位。`durationUS` 为可见持续时间。长时间双低也可能是断开，取样窗口还可能截去部分信号。 |
| `error` | 无法确定包类型、PID 无效、单独的 SE1 或意外 SE0。其他类型的事件也可能带有 `errors`。 |

仅在前一包是无错误的 IN、OUT 或 SETUP 且间隔不超过 32 位时，才给紧随的数据或握手补充 `token`、`address` 和 `endpoint`。这个观察窗口是解码器的启发式选择。它不跨越其他事件，也不追踪端点状态或重组整次传输。分页不会丢失上一页的上下文。

SETUP 后有效且长度为 8 字节的 DATA0 会给出 `bmRequestType`、`bRequest`、`wValue`、`wIndex`、十进制 `wLength`，以及 `type`、`recipient` 和数据阶段 `direction`。长度为零时方向为 `none`。只有标准请求会附加已知的 `request` 名称，类请求与厂商请求保留原始参数。格式见 [USB-IF USB 2.0 规范](https://www.usb.org/document-library/usb-20-specification)第 8 章及第 9.3 节表 9-2。

## 波形与校验

K 的差分极性与 J 相反，两线同时为低记作 SE0，同时为高记作 SE1。解析器按时间合并两路边沿，在每次差分跳变后重新估计经过的位数，允许每位样点数为小数。相反差分状态之间持续不超过 0.30 位的单端区间按交越处理，以中点计时。超出约 0.35 位且超过 1 个样点的位宽偏差会标记 `timing`。这些容差用于离线波形读取。

SYNC 应为 `KJKJKJKK`。NRZI 跳变代表零，保持代表一。SYNC 最后一位参与连续一的计数，连续六个一之后丢弃填充零。包尾通常为两位 SE0 后一位 J，解析器接受约 1.4…2.6 位 SE0 和至少 0.65 位 J。EOP 前因集线器造成的不足一字节的末位延长可标为 `dribbleBits`。这些编码和总线状态见 [USB-IF USB 2.0 规范](https://www.usb.org/document-library/usb-20-specification)第 7.1.7–7.1.10、7.1.13.2、8.6.5 和 11.8.4.1 节。

PID 高四位须与低四位互补。令牌的 CRC-5 覆盖 11 位地址与端点或帧号，生成多项式为 `x⁵ + x² + 1`。数据的 CRC-16 只覆盖载荷，生成多项式为 `x¹⁶ + x¹⁵ + x² + 1`。两者均以全一初值开始，末尾取反。低位先行的反馈常数分别是 `0x14`、`0xA001`。`crc` 是接收值，`expectedCRC` 是计算值，`crcOK` 是两者比较的结果。独立对照向量来自 [USB-IF《Cyclic Redundancy Checks in USB》第 5–6 页](https://www.usb.org/sites/default/files/crcdes.pdf#page=5)。

- 遇到 `sync`、`bitStuff`、`pidComplement`、`bitAlignment`、`crc5` 或 `crc16`，先检查通道极性、采样时间基准和交越波形。
- `eop`、`missingEOP`、`se1`、`truncated` 指向异常总线状态或选区截断。变长数据包缺少可靠的包尾时，保留完整字节并省略载荷长度和 CRC 推断。
- 低速载荷上限 8 字节，全速通用上限 1023 字节。`dataLength` 或 `packetTooLong` 标记越界。每个包最多保留 1026 字节，包含 PID 和 CRC。高速专用及未支持的 PID 标记为 `unsupportedPID`。

`validPackets` 和 `crcMatched` 仅计入无错误的包。`payloadBytes`、`stuffBits`、`crossovers`、`keepAlive` 和 `resets` 分别统计有效载荷字节、去除的填充位、交越、低速保活和长复位。`total`、`errorCount`、`firstErrorOffset` 和 `confidence` 均覆盖整个选区。`limit=0` 只返回统计，不保留事件。单独的保活、复位或电平异常不会产生正的协议置信度。

## 离线示例与复核

两个 96 MS/s 示例均截取短事务，循环播放时不模拟实际帧间隔。低速以保活开始，全速以 SOF 开始，随后依次包括控制读、零长度状态包、一次含填充位的轮询和一次 NAK。每段均有 15 个事件，20 个载荷字节，低速有 9 个 CRC 匹配，全速有 10 个。以 `offset=2`、`limit=1` 取一页可检查地址 5、端点 0 的 `GET_DESCRIPTOR`，其中 `wValue=0x0100`、`wLength=8`。

仓库根目录执行以下命令，可独立验证七组 USB-IF 向量、时钟偏差、不同步的阈值交越、损坏与截断、最大包、两百万点分页和噪声输入。

```bash
bash <<'BASH'
source ScopeDesk/swift.sh
"${compiler[@]}" "${base[@]}" ScopeDesk/Logic/LogicTypes.swift \
    ScopeDesk/Logic/USB.swift ScopeDesk/Tests/USBTests.swift -o "$out/test-USB"
"$out/test-USB"
BASH
```
