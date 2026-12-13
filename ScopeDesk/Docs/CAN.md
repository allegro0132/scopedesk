# 经典 CAN 波形解码

选取包含完整报文的 RXD 逻辑波形。输入按隐性高、显性低解释，电平阈值、迟滞和反相由公共逻辑输入层处理。解码器需要已知采样率，使用单路信号，不直接解释 CAN_H、CAN_L 的电气差分值。解码全程离线。

## 快速复验

`LogicDecode.canExample()` 提供 A0 的 4540 个合成逻辑样点。采样率为 10 MS/s，位速率为 500 kbit/s。每位 20 点，首尾和两帧之间各加 16 位隐性电平。完整选区自动识别时应得到两条无错误数据帧。

| 格式 | ID | 载荷（十六进制） | CRC-15 | ACK | 填充位数 | 起点 | 点数 |
| --- | --- | --- | --- | --- | ---: | ---: | ---: |
| 标准 | `0x123` | `11 22 00 FF` | `0x691F` | 有 | 5 | 320 | 1620 |
| 扩展 | `0x18DAF110` | `DE AD BE EF` | `0x0E92` | 有 | 2 | 2260 | 1960 |

第一帧的最后一个填充位紧随 CRC 序列的末位。示例保存固定的线上位序列。测试另用 GF(2) 多项式长除法生成参照结果，并逐样点比对。

## 设置与自动判断

- 提供 `baud` 时按指定值解码，支持 1…1000000 bit/s，每位需要 4 至 200 万个采样点。时间采样偏稀或边沿抖动明显时，应检查位速率并放大波形核对。
- 省略 `baud` 时，从整段中分布选取至多 2048 个边沿间隔，按连续 1…5 位拟合候选周期，同时检查常用位速率。每个候选至多试读分布在选区内的 24 个帧起点。CRC 匹配优先于波形间距吻合。选出位速率后再完整扫描一次。
- 读取器在每次电平变化时校正相位，允许偏差为标称位宽的 30%。这是离线解码容差。它不模拟某款 CAN 控制器的采样点、同步跳转宽度或错误计数器。
- `details.baudSource` 的 `specified`、`crc`、`edges` 分别表示指定速率、自动判断且有 CRC 匹配、仅有波形与帧结构证据。无法判断时省略位速率并给出 `reason`。自动模式下过短、干扰过多或混合位速率的记录可能无结果，建议缩小选区并指定速率。
- `confidence` 是 0…1 的启发式评分。完整合法帧得高分，仅凭边沿或不完整结构得低分。评分、`total` 和 `errorCount` 覆盖整个选区，分页只影响返回的事件。内部探测可用 `limit = 0` 跳过事件格式化。

## 帧与错误字段

完整事件从 SOF 下降沿起，到七位 EOF 结束，不含帧间隔。若选区从低电平开始，样点 0 也会作为候选起点。此时应核对 CRC 以排除从帧中部开始的可能性。无后续边沿时，终点按位周期估计。截断或错误事件只覆盖已经检查的部分。

| 字段 | 含义 |
| --- | --- |
| `kind` | `data` 数据帧、`remote` 远程帧、`partial` 不完整或中断、`unsupported` 超出经典 CAN 范围 |
| `fields.format`、`id`、`rtr` | `standard` 为 11 位标识符，`extended` 为 29 位。RTR 为 1 时请求数据 |
| `fields.dlc`、`bytes` | DLC 保留原始四位值。经典数据帧实际载荷最多八字节。远程帧保留请求的 DLC，载荷为空 |
| `fields.crc`、`expectedCRC`、`crcOK` | 接收值、按帧内容复算的值及是否相符 |
| `fields.ack` | 在 ACK 槽观察到显性位时为 `true`，不能据此识别应答节点 |
| `fields.wireBits`、`stuffBits` | 已完成读取的线上位数和其中通过检查的填充位数 |

读取 `errors` 时按每个事件判断。完整读到 EOF 的帧仍可能存在错误。

- `timing` 表示边沿偏离预期位边界，`truncated` 表示采样在报文结束前停止。
- `stuff` 表示连续五位同值后缺少反向填充位。错误标志也可能触发此检查，程序不单独判定错误帧、过载帧或重发原因。
- `srr`、`reserved` 分别表示扩展帧 SRR 或保留位异常。`crc` 表示校验失败，`noAck` 表示未观察到应答。
- `crcDelimiter`、`ackDelimiter`、`eof` 标明固定格式字段出现显性位。这里严格检查全部七位 EOF。`intermission` 标明后一帧开始过早。
- `unsupportedFD` 表示在数据帧的 FDF 位置观察到隐性位。解码在此停止，不解读 CAN FD 的变速段、扩展载荷或 CRC。单个位错误也可能导致此提示。

## 协议依据与测试

[NI-XNET 帧格式](https://www.ni.com/docs/en-US/bundle/ni-xnet/page/can-frames.html)和 [TI SPRA890A 第 2 节](https://www.ti.com/lit/an/spra890a/spra890a.pdf)列出标准与扩展字段的位序。[CiA 的经典 CAN 说明](https://www.can-cia.org/can-knowledge/can-cc)介绍 ACK、三位帧间隔及位填充。DLC 9…15 依照 [Microchip 编码表](https://onlinedocs.microchip.com/oxy/GUID-D6315DA4-4399-4D39-80F4-F1F66A173640-en-US-4/GUID-A706C28E-8EC4-4CB2-AC6F-D2F0B6233CE5.html)按八字节处理。

从 SOF 到 CRC 序列末尾执行去填充，CRC 分隔符及其后字段保持原样。按 [CiA CRC 多项式](https://www.can-cia.org/can-knowledge/cyclic-redundancy-check-crc-in-can-frames)使用低十五位 `0x4599`，寄存器初值为零，逐位处理去填充后的 SOF、仲裁、控制及实际数据。FDF 的位置和格式差异参见 [CiA 的 CAN FD 说明](https://www.can-cia.org/can-knowledge/can-fd-the-basic-idea)。

在仓库根目录运行 `bash ScopeDesk/test.sh`。另可运行 `build/ScopeDesk/test-CAN --large`，覆盖 200 万点噪声、密集重复帧、深分页及 240 组分数位宽。测试不访问硬件。
