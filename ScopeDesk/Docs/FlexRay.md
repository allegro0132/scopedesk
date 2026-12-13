# FlexRay 单路 RXD 波形解码

`flexray` 读取已采集的数字 RXD，默认通道为 A0。高电平表示空闲，低电平表示有效传输开始。阈值、迟滞和用户选择的反相由公共输入层处理。分析只读波形，既不发送报文，也不配置控制器。输入应为收发器输出的逻辑信号，不能直接把 BP、BM 两根总线上的模拟电平分别当成 A、B 通道。

## 离线示例

选择 FlexRay 示例并分析完整记录。单路 A0 共 3,608 个样点，采样率为 80 MS/s，位速率为 10 Mbit/s，每位 8 点。以下三个事件的循环计数均为 8，帧头和整帧校验均应通过。为便于核验，两种通道的校验初值刻意出现在同一条合成波形中。

| 起点 | 点数 | 帧 ID | 通道候选 | 载荷（十六进制） | 帧头 CRC | 整帧 CRC |
| ---: | ---: | ---: | --- | --- | --- | --- |
| 128 | 1,032 | 2 | A | `10 20 30 40` | `0x4A9` | `0xB0EF3E` |
| 1,288 | 1,192 | 86 | A | `53 63 6F 70 65 21` | `0x0FD` | `0x61E1B2` |
| 2,608 | 872 | 10 | B | `01 02` | `0x328` | `0xD835FE` |

## 速率与取样

- `baud` 可指定 `2500000`、`5000000` 或 `10000000`，对应常见的 [FlexRay 分析速率](https://www.teledynelecroy.com/options/productdetails.aspx?categoryid=12&groupid=88&modelid=1846)。采样率必须已知，每位至少 4 点，建议 8 点或更多。省略 `baud` 时，按三档可用速率分别试读选区，优先采用完整无错帧和 CRC 匹配较多的结果。混合速率请分段选取。
- `details.baudSource` 为 `specified`、`crc`、`headerCRC` 或 `framing`，依次表示指定速率、有整帧 CRC 证据、只有帧头 CRC 证据或仅凭成帧结构。`confidence` 是 0～1 的候选评分。仅凭结构无法确认协议，即使勉强得到速率，评分仍为零。过短、严重失真或缺少跳变的波形可能无法估速。
- 从低电平起始序列 TSS 开始，识别高电平 FSS，随后按每字节前的高低 BSS 校正位相。每个字节最高位先传。末尾的低高 FES 标记帧结束。编码依据 [FlexRay 协议规范第 3 章](https://www.plus.ac.at/wp-content/uploads/2021/02/FlexRayCommunicationSystem.pdf#page=56) 与 [Vector 编码说明](https://certification.vector.com/mod/page/view.php?id=402)。发射端通常配置 3～15 位 TSS，接收端可能看到缩短的序列。选区从低电平开始时也尝试从第 0 点解码。
- 在位中心附近做多数表决，每位至少 8 点时取 5 点，其余取 3 点。`splitVotes` 统计投票不一致的位数，`votedChanges` 统计表决结果与中心样点不同的位数。它们反映解码时的局部差异，不代表确定的传输误码数。这里只对离线样点做中心投票，没有模拟特定控制器的时钟恢复和传播延迟。

## 事件与校验

`kind=frame` 表示已取得完整帧字段，格式或校验异常仍会写入 `errors`。`kind=partial` 表示传输中断或选区未覆盖完整帧。`first` 和 `count` 覆盖从 TSS 到 FES 的实测范围，截断时止于已取得的部分。`offset`、`limit` 以帧事件为单位，统计和置信度覆盖全选区。流式消费者依次收到所有事件。`limit=0` 且没有消费者时省略逐帧格式化。

| 字段 | 含义 |
| --- | --- |
| `headerHex`、`frameID`、`cycleCount` | 已收到的帧头字节、11 位帧 ID、6 位循环计数。合法 ID 为 1～2047 |
| `reserved`、`payloadPreamble`、`nullFrame`、`sync`、`startup` | 保留位、载荷前导指示、空帧、同步和启动标志。线上空帧指示位为 0 时 `nullFrame=true`，载荷不应作为有效数据使用 |
| `payloadWords`、`payloadBytes`、`actualPayloadBytes`、`bytes` | 帧头声明的双字节数与对应字节数、实际载荷字节数、按线上顺序取得的载荷。最长 254 字节，排除帧头、CRC 和线路标记 |
| `tssBits`、`validBSS`、`fes` | 实测 TSS 位宽、已确认的字节起始标记数、是否检测到正确的结束标记 |
| `headerCRC`、`expectedHeaderCRC`、`headerCRCValid` | 帧头收到值、复算值与比较结果 |
| `frameCRC`、`expectedFrameCRCA`、`expectedFrameCRCB`、`frameCRCValid` | 整帧收到值、按两种初值复算的结果与是否匹配。缺少完整校验字段时省略 |
| `channel` | 整帧 CRC 匹配的通道候选 `A`、`B`，或 `unknown`。仅凭一个 RXD 输入不能验证物理接线 |

帧头校验覆盖同步标志、启动标志、帧 ID 和声明长度共 20 位。CRC-11 多项式低位为 `0x385`，初值 `0x01A`。CRC-24 从保留位开始，覆盖 5 字节帧头及全部载荷，包含线上帧头 CRC。多项式低位为 `0x5D6DCB`，A、B 初值分别为 `0xFEDCBA` 和 `0xABCDEF`。两种校验均从最高位开始，无反射、无最终异或。参见 [FlexRay 协议规范第 4 章](https://www.plus.ac.at/wp-content/uploads/2021/02/FlexRayCommunicationSystem.pdf#page=93) 及 [Vector 帧头说明](https://certification.vector.com/mod/page/view.php?id=400)。

`details.validFrames` 统计无错帧，`headerCRCMatched` 和 `crcMatched` 独立计数。整帧 CRC 匹配时，`channelA` 或 `channelB` 也会计数。即使帧头 CRC 错误，整帧 CRC 仍可能通过，请同时检查两个校验结果和 `errors`。

## 错误与恢复

- `tss`、`fss`、`bss`、`fes` 表示对应标记异常。允许跨过单个受损的 BSS 后尝试在下一字节重新同步。长高电平中断时重新寻找下一帧。若起始标记不可靠且两项 CRC 都未通过，解码器会忽略该候选。
- `truncated` 表示帧不完整，`length` 表示帧头长度与已观察到的结束位置不符。`headerCRC` 和 `frameCRC` 分别标记两项校验失败。`frameID`、`startupWithoutSync`、`nullPayload` 分别提示 ID 为零、启动标志缺少同步标志、空帧中发现非零载荷。保留位参与整帧校验，单独置位不会判错。
- 整帧校验失败时，解码器用 CRC 差值搜索单比特候选。仅当唯一位置翻转后能同时满足帧头 CRC、实际载荷长度和一个通道的整帧 CRC 时，才返回 `singleBitIndex`、`singleBitField` 与 `singleBitChannel`。位置以保留位为 0，按线上字段顺序计入帧头、载荷及整帧 CRC，跳过线路标记。多位错误也可能产生相同差值。诊断保留原始解码字节和所有错误，不会把假设修复后的值作为实测结果。
- 不推断静态或动态时隙、集群调度、网络管理向量长度或消息 ID。未分析动态尾序列 DTS、唤醒和碰撞避免符号。电气一致性和控制器验收规则超出此离线工具的范围。

[FlexRayTests](../Tests/FlexRayTests.swift) 使用 [CRC-11](https://reveng.sourceforge.io/crc-catalogue/1-15.htm#crc.cat.crc-11-flexray) 与 [CRC-24 A/B](https://reveng.sourceforge.io/crc-catalogue/17plus.htm#crc.cat.crc-24-flexray-a) 的公开校验向量交叉验证。独立测试覆盖三档速率、分数采样时钟、最大载荷、逐位翻转、截断后恢复、方波、流式输出和 200 万点深分页。附加 `--extended` 可运行 1,000 组确定性随机信号测试。
