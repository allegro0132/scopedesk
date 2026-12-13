# SPI Flash 事务解码

`spiflash` 只解释选区内已采集的数字波形。内置离线示例的采样率为 10 MS/s，SCK 为 1 MHz，采用模式 0。A0 接 MOSI，A1 接 SCK，B0 接 MISO，B1 接 CS。沿用 [SPI 采样器](../Logic/Synchronous.swift) 的方式处理时钟和片选。需要 CS 才能判定事务边界。通常 CS 低有效，字宽固定为 8 位，最高位先传，接受模式 0 和 3。省略 MISO 时仍可看到命令、地址、写入值与读取的时钟数，读事件标记 `miso=unavailable`，`bytes` 为空。

## 支持的指令

以下为常见单线 SPI NOR 的解释方式。地址以字节为单位，按线路上的高位在前组合。设备是否接受、完成命令及实际存储内容都不能仅凭命令字节确认。操作码依据 [Infineon S25FL128L/256L 命令表](https://www.infineon.com/assets/row/public/documents/10/49/infineon-s25fl128l-s25fl256l-128-mb-16-mb-256-mb-32-mb-fl-l-flash-spi-multi-i-o-3-datasheet-en.pdf#page=78) 和 [Winbond W25Q80BV 指令说明](https://www.winbond.com/upload/technical-support/f0f72951-b845-42ea-9010-faaeab26872f.pdf#page=45)。不同厂商的扩展指令、状态位和空周期可能不同。

| 操作码（十六进制） | 解码方式 |
| --- | --- |
| `03`、`0B`、`13`、`0C` | 普通读和快速读。快速读跳过 8 个空时钟，`13` 和 `0C` 使用固定 4 字节地址 |
| `02`、`12` | 页编程，取 MOSI 载荷，`12` 使用固定 4 字节地址 |
| `20`、`52`、`D8`、`21`、`53`、`DC`、`60`、`C7` | 扇区、半块、块与整片擦除，`21`、`53`、`DC` 固定 4 字节地址 |
| `05`、`35`、`15`、`01`、`31`、`11` | 常见状态寄存器读写。`05` 的首个返回字节给出忙标志 `wip`、写使能锁存位 `wel` |
| `9F`、`90`、`4B`、`5A` | JEDEC ID、厂商与器件 ID、唯一 ID、SFDP。`4B` 跳过 4 个空字节。`5A` 按 3 个地址字节和 1 个空字节解析 |
| `06`、`04`、`50`、`B7`、`E9`、`66`、`99`、`B9`、`AB`、`75`、`7A` | 控制类命令。`AB` 可单独出现，亦可在 3 个空字节后带 ID |

`addressBytes` 指定普通访存指令的初始地址宽度，默认 3，可改为 4。仅完整无错的 `B7`、`E9` 更新后续普通地址宽度。连续的 `66`、`99` 使解码器回到用户指定的初值。选区起点之前的状态未知。固定的 4 字节操作码不依赖当前宽度。部分器件还会改变 SFDP 地址宽度或读等待周期，遇到这些配置时请用原始 SPI 复核。

`9F` 的前三个返回字节分别列为 `manufacturer`、`memoryType` 和 `capacityCode`，不推定具体型号和容量。SFDP 从地址 0 读出时验证 `53 46 44 50`，取主次版本和实际参数头数量。若首个参数头完整，还给出 ID、长度（DWORD 数）和 24 位小端指针。字段见 [SFDP 表 50](https://www.infineon.com/assets/row/public/documents/10/49/infineon-s25fl128l-s25fl256l-128-mb-16-mb-256-mb-32-mb-fl-l-flash-spi-multi-i-o-3-datasheet-en.pdf#page=141)。

## 事件与边界

每次片选生成 `command` 事件。超过 64 字节的载荷另按每块最多 64 字节输出 `data` 事件。`transaction` 从 1 计数。`opcode`、`command`、`direction` 和可用时的 `address`、`addressBytes`、`dummyBytes` 在后续块中重复，便于独立读取任意页。`bytes` 仅含数据阶段的有效方向读数。`dataOffset` 和 `dataBytes` 表示块在载荷中的起点及长度。`more=false` 的最后一块含 `wireBytes` 和 `totalDataBytes`，前者计入操作码、地址和空字节。首块覆盖片选起点，末块覆盖片选结束，完整字节按实际采样边沿定位。`offset`、`limit` 以事件为单位，整段统计与分页无关。

- 选区从已选中的事务开始时生成 `partial`，标记 `missingSelect`，跳过不可靠的命令解释。末端缺少 CS 释放标记 `missingDeselect`。非整字节传输标记 `partialWord` 和 `truncated`。
- `truncatedAddress`、`truncatedDummy`、`missingData`、`shortID`、`extraData` 和 `sfdpSignature` 表示地址、空周期、有效载荷、ID 长度、额外字节或 SFDP 签名异常。长事务的后续错误会出现在发现错误的块及其后续块，检查末块可获得整笔事务的错误。
- `unsupportedDual`、`unsupportedQuad` 表示已观察到多线模式操作码，缺少足够的数据线时不还原后续载荷。QPI、DDR 和厂商私有扩展超出本解码器范围。`unknownOpcode` 保留操作码供人工复核。必要时切回 SPI 查看原始字节。

示例依次包含 `9F` 返回 `EF 40 18`、状态寄存器值 `02`、从 `0x001230` 快速读到 `ScopeDesk`、SFDP 1.6 头。离线 [SPIFlashTests](../Tests/SPIFlashTests.swift) 覆盖两种时钟模式、无 MISO、跨页地址宽度、截断、流式输出和 200 万样点的长事务。
