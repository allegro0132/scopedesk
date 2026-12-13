# USB-C Power Delivery

选择 `usbpd`，输入单条活动 CC 线的数字波形。通用层先按阈值和迟滞转换采样。BMC 依靠边沿间距判断码元，整体反相不影响结果。这里仅被动分析 PD 报文。USB D+、D− 数据、CC 模拟电平与 VBUS 实际电压需单独分析。

## 采样与定位

默认每包使用前导码最后 32 位单独测速，允许不同发送端的频率略有差别。也可以设置 `baud`。支持 270…330 kbit/s，标称 300 kbit/s，每位至少 4 个采样点。要覆盖整个速率范围，采样率至少为 1.32 MS/s。实际记录宜留出更高的采样余量。选区最多 200 万点。

事件从 64 位交替前导码开始，以 EOP 最后一位的结束沿为终点，不包含后续电平保持时间。若起始电平与空闲电平相同，按后续 63 位反推首点，`inferredStart` 为 `true`。当前导码截断、没有可分辨的包间隔或毛刺破坏训练序列时，可能漏包。普通位沿和半位沿的允许时间偏差为约四分之一个码元。双相标记、前导码、编码与收尾时序依据 [USB-IF《USB Power Delivery》](https://www.usb.org/document-library/usb-power-delivery)第 5 章，具体位表见 [3.1 版第 95…106 页](https://www.hwwiki.net/lib/exe/fetch.php?media=%E6%A0%87%E5%87%86%3Ausb%3Apd%3Ausb_pd_r3_1_v1.4_2022-04.pdf#page=95)。

## 离线示例

`LogicDecode.powerDeliveryExample()` 提供 A0 的 65520 个样点，采样率 12 MS/s，每位 40 点。以下报文之间均穿插对应的 GoodCRC，共八包。时间间隔为观察示意，不用于验证协议的超时要求。

| 事件序号 | 起点 | 点数 | 消息 | 含义 |
| ---: | ---: | ---: | --- | --- |
| 0 | 1200 | 10760 | Source_Capabilities | 5 V / 3 A、9 V / 3 A、PPS 3.3…11 V / 3 A |
| 2 | 20480 | 7560 | Request | 选择第 2 个 PDO，请求 9 V / 2 A |
| 4 | 36560 | 5960 | Accept | 供电方接受请求 |
| 6 | 51040 | 5960 | PS_RDY | 供电方报告就绪 |

## 字段和校验

- `kind` 可为 `control`、`data`、`extended`、`reset` 或 `partial`。严格匹配四个 K 码，识别 SOP、SOP'、SOP''、两种 Debug 起始序列及 Hard_Reset、Cable_Reset。两类复位在第四个 K 码后结束，无报文头、CRC 和 EOP。
- `fields` 中的 `sop`、`orderedSet`、`estimatedBaud` 对应起始序列名、四个 K 码的十六进制值和实测速率。`header`、`message`、`messageType`、`messageID`、`revision`、`objectCount` 对应原始头、名称、类别编号、消息 ID、版本字段与对象数。PD 3.x 的头部编码均显示为 `3.0`，无法仅凭此字段区分小版本。SOP 显示 `powerRole` 和 `dataRole`，线缆报文改用 `cablePlug`。
- `bytes` 以线上顺序给出报文头和 CRC 之间的完整字节，普通数据报文另有按小端还原的 `object1`…`object7`。扩展报文含两字节扩展头和可能的填充，提供 `extendedHeader`、`chunked`、`chunkNumber`、`requestChunk`、`dataSize`。支持每块最多 26 字节以及非分块最多 260 字节，未实现跨包重组和厂商私有数据解释。
- 4b5b 符号、半字节和字节都从低位开始。对报文头和实际数据使用 IEEE CRC-32，反射形式多项式为 `0xEDB88320`，全一初值，输出取反。`crc`、`expectedCRC`、`crcOK`、`eop` 分别给出收到值、复算值、校验是否相符及结束码是否正确。
- `errors` 中 `timing`、`truncated` 表示边沿异常、记录提前结束。`orderedSet`、`symbol`、`earlyEOP`、`eop` 表示无法匹配四个 K 码、非法数据符号、结束码提前出现或结尾不符。`revision`、`reserved`、`length`、`chunk`、`objectCount`、`crc` 分别指向版本、保留位、长度、分块、对象数或校验问题。读取完整的包仍可能有错误。

## 协商关联

`Source_Capabilities` 提供 `pdo1`…`pdo7`，类型覆盖固定、可变、电池与 PPS，其他 APDO 保留原值。Request 记录 `rdo`、`objectPosition`、`pdoKnown` 等字段。根据最近一次有效供电能力报文对应的 PDO 解释电流、电压或功率单位。EPR_Request 可直接使用第二个对象中的 PDO，包括 EPR AVS。字段编码见 [USB PD 3.1 第 6.2 至 6.4 节](https://www.hwwiki.net/lib/exe/fetch.php?media=%E6%A0%87%E5%87%86%3Ausb%3Apd%3Ausb_pd_r3_1_v1.4_2022-04.pdf#page=124)。

协商阶段 `negotiation` 依次为 `requested`、`accepted`、`ready`。对确认的供电类型返回适用的 `voltageMV`、`operatingCurrentMA` 或 `operatingPowerMW`。单位分别为 mV、mA 和 mW。未捕获有效的对应能力报文时保留原始 RDO，避免猜测电流或电压。关联只跟踪普通 SOP 交互，硬复位、软复位和供电角色交换会清除缓存。`completedNegotiations` 统计观察到 Request、Accept、PS_RDY 的序列，不验证完整策略状态机、实际输出功率或电气合规性。

`baud` 为指定速率或已检出包的估计均值，`details` 另含 `validPackets`、`crcMatched`、`resets`、`sourceCapabilities` 和 `requests`。`confidence` 为 0…1 的启发式评分。整段统计与关联不受分页影响。`limit = 0` 可只取统计，流式消费者可逐条获取完整事件。

## 离线校验

测试使用独立的按发送顺序排列的符号表和高位优先 CRC 实现。对照 [ST AN5164 第 18 页的实测记录](https://www.st.com/resource/en/application_note/an5164-stevalusbpd45c-45-w-usb-typec-power-delivery-adapter-stmicroelectronics.pdf#page=18)，用图中消息方向、版本和 ID 构造四个 GoodCRC 及一个 PS_RDY，得到相符的 CRC。以 5、9、15 V 各 3 A 复建的三个固定档位也得到图中 `0x969D77B4`。复建向量与本地示例均为合成电平。

运行 `bash ScopeDesk/test.sh` 后可用 `build/ScopeDesk/test-PowerDelivery --large` 追加 601 组采样间隔、200 万点干扰与长记录分页测试。
