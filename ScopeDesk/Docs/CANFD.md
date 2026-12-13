# ISO CAN FD

选择 `canfd`，输入一条以高电平表示隐性、低电平表示显性的 RXD 波形。采样频率须已知。对接收电平相反的记录可在通用输入设置中反相。解码器处理标准和扩展数据帧，跳过识别出的经典 CAN 帧头。经典数据帧和远程帧请选[经典 CAN](CAN.md)。不支持早期非 ISO CAN FD、CAN XL 或物理层差分电压诊断。

## 离线示例

`LogicDecode.canFDExample()` 提供 A0，采样率 10 MS/s，共 6265 点。两帧的仲裁速率均为 500 kbit/s，均有应答。载荷列采用十六进制递增序列。

| 起点 | 点数 | ID | BRS | ESI | DLC | 载荷 | 数据速率 | 校验 |
| ---: | ---: | --- | ---: | ---: | ---: | --- | --- | --- |
| 320 | 3320 | 标准 `0x123` | 0 | 0 | 9 | 00…0B | 500 kbit/s | CRC-17 `0x17058` |
| 3960 | 1985 | 扩展 `0x18DAF110` | 1 | 1 | 11 | 00…13 | 2 Mbit/s | CRC-21 `0x024649` |

## 速率与定位

- 可分别设置 `baud` 和 `dataBaud`，也可让程序估计其中一个或全部。仲裁速率范围为 1…1000000 bit/s，数据速率应不低于仲裁速率。每个位周期需要 4…200 万个采样点，整段上限 200 万点。
- 自动模式从仲裁段的边沿间距拟合候选速率，并检查常见速率。每个候选最多试读分布在选区内的 16 个帧头，再从切换后的边沿单独拟合高速段。优先使用通过 CRC、结构检查且全段时长吻合的候选。短帧、低采样率、毛刺或混合速率可能使结果不唯一，此时可缩小选区并手动设速。
- BRS 为 0 时全帧使用仲裁速率。BRS 为 1 时在 BRS 与 CRC 分隔符的采样点切换，两个混合位的宽度之和等于两个完整位周期之和。程序利用 BRS 起始沿和后续下降沿推断宽度，再以填充、校验和尾部结构消除歧义。示例的两个采样点为 80% 与 60%，对应混合位宽 18 点和 7 点。详见 [Microchip 位时序说明](https://onlinedocs.microchip.com/oxy/GUID-BA964748-63AC-4D4B-AD5F-E96EAA995DF8-en-US-22/GUID-1D45D3A2-247B-4C23-ACD6-4131BDF1900C.html)和 [NXP 位时序示例](https://community.nxp.com/pwmxy87654/attachments/pwmxy87654/tech-days/36/1/AMF-AUT-T3346.pdf#page=21)。
- 每次边沿转换都校正相位，普通位容差为位宽的 30%。完整事件从 SOF 到第七位 EOF，不含帧间隔。起点相对所选范围从零计。首点为低时也尝试从该点读取。没有后续边沿时，尾部按估计位宽定位。应答延迟、多个接收器的应答重叠可使 CRC 分隔符或 ACK 延长，解码器允许两位宽度，参见 [Bosch 对应答时序的说明](https://www.can-cia.org/fileadmin/cia/documents/proceedings/2012_hartwich.pdf#page=3)。

## 输出

`baud` 表示仲裁速率，`details.dataBaud` 表示切换后的数据速率。只有单速完整帧时，两者相同。`baudSource` 与 `dataBaudSource` 分别标记 `specified` 手动指定、`crc` 自动估计并通过 CRC、`edges` 依据边沿与结构估计或 `nominal` 沿用仲裁速率。未能判断时可查 `reason`。`valid`、`complete`、`crcMatched`、`switched`、`classicHeaders` 分别统计无错误、读取完整、CRC 匹配、切换速率和跳过的经典帧头数。

`confidence` 是 0…1 的启发式评分，完整无误的帧得分最高。事件按 `offset` 和 `limit` 分页，每页最多 4096 条。指定 `limit = 0` 时仅返回评分与整段统计。完整事件的 `kind` 为 `data`，中断事件为 `partial`。`bytes` 返回已读出的全部载荷，`value` 最多预览八字节。

| 事件字段 | 含义 |
| --- | --- |
| `format`、`id` | `standard` 为 11 位 ID，`extended` 为 29 位 ID |
| `brs`、`esi` | 是否切换速率、发送节点错误状态。ESI 为 0 表示主动，1 表示被动 |
| `dlc`、`length` | 线上编码与实际字节数。0…8 直接对应长度，9…15 分别对应 12、16、20、24、32、48、64 |
| `dataBaud`、`brsSamples` | 该帧实际使用的数据速率与 BRS 的估计采样点数 |
| `wireBits`、`stuffBits`、`fixedStuffBits` | 已读线上位数、通过检查的动态填充位数、已读固定填充位数 |
| `sbc`、`stuffCount` | 含偶校验位的原始四位编码、格雷码解码后的模 8 计数 |
| `crcBits`、`crc`、`expectedCRC`、`crcOK` | 位宽、接收值、复算值和比较结果 |
| `ack`、`ackBits`、`crcDelimiterBits` | 是否观察到显性应答、应答与分隔符各自占用的位数 |

检查 `errors` 可区分以下情况。读到完整尾部的事件也可能含有错误。

- `timing`、`truncated`、`dataBaudUnknown` 表示边沿时序异常、采样提前停止或缺少切换段速率。
- `rrs`、`reserved` 表示对应保留位异常。`stuff`、`fixedStuff`、`stuffCount`、`parity` 分别表示动态填充、固定填充、计数和偶校验错误。
- `crc`、`crcDelimiter`、`noAck`、`ackDelimiter`、`eof`、`intermission` 分别表示校验不符、CRC 分隔符异常、没有应答、ACK 分隔符异常、帧尾错误和下一帧开始过早。

## 协议依据与独立验证

[CiA 的帧结构说明](https://www.can-cia.org/can-knowledge/can-fd-the-basic-idea)给出各字段及发送节点状态。[Microchip 长度表](https://onlinedocs.microchip.com/oxy/GUID-D6315DA4-4399-4D39-80F4-F1F66A173640-en-US-4/GUID-A706C28E-8EC4-4CB2-AC6F-D2F0B6233CE5.html)列出 DLC 编码。按 [CiA 的 CRC 说明](https://www.can-cia.org/can-knowledge/cyclic-redundancy-check-crc-in-can-frames)，最多 16 字节使用 CRC-17，20…64 字节使用 CRC-21，省略最高项后的多项式分别为 `0x1685B` 与 `0x102899`。

两个寄存器均以最高位置一、其余清零开始。CRC 计入 SOF 至载荷末尾的线上位，包含动态填充位和随后四位计数与校验编码，跳过固定填充位。即使数据末尾恰好有五个同值位，计数前也只插入一个固定反向位。之后每四位再插入一个固定反向位。对照 [Molinaro 独立模拟器](https://github.com/pierremolinaro/canfd-plugin-for-saleae-logic-analyzer/blob/e74bb6b49885bb27f8741849553e73fefcefb11a/src/CANFDMolinaroSimulationDataGenerator.cpp#L276-L374)与 [Linux 关于填充边界的说明](https://github.com/torvalds/linux/commit/9fde4c557f78ee2f3626e92b4089ce9d54a2573a)。

测试用 GF(2) 多项式长除法构建独立发送模型，并核对 [Digilent 论坛公开的两条 WaveForms 记录](https://forum.digilent.com/topic/23702-canbus-fd/)。按帖中显示的完整载荷复算，扩展 ID `0x03EC0000` 的 `01…0B 00` 得到 SBC `0xA`、CRC-17 `0x060C8`，标准 ID `0x0FB` 的 `01…11 00 00 00` 得到 SBC `0x6`、CRC-21 `0x0FE16D`。这些是公开示例，未做硬件一致性认证。

运行 `bash ScopeDesk/test.sh` 后可执行 `build/ScopeDesk/test-CANFD --large`，追加 1200 组分数位宽、200 万点噪声及密集重复帧的深分页测试。
