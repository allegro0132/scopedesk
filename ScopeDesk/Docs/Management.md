# I²C 寄存器、SMBus 和 PMBus

三种视图都将 SDA 映射为 `data`、SCL 映射为 `clock`，使用同一套 [I²C 边沿和应答解析](Synchronous.md)。示例为 10 MS/s 的 A0、A1 合成波形，SCL 为 400 kHz。若要核对每次起始、地址和应答，请在同一选区切回 `i2c`。

## 先看一个结果

打开 `pmbus` 示例，取 `offset=2`、`limit=1`。此页只显示一次 READ_VOUT，解析器仍会读取前面的 PAGE 和 VOUT_MODE。

| 返回项 | 预期值 | 含义 |
| --- | --- | --- |
| `kind`、`bytes` | `readWord`、`[128, 2]` | 线上先发低字节 |
| `fields.address`、`fields.page` | `0x40`、`0` | 七位地址与器件当前页 |
| `command`、`commandName` | `0x8B`、`READ_VOUT` | 命令码和标准名称 |
| `pec`、`pecOK` | `0xF4`、`true` | 校验覆盖两个方向的地址和全部正文 |
| `raw`、`number` | `0x0280`、`640` | 原始字的十六进制和无符号十进制表示 |
| `format`、`formatSource` | `ULINEAR16`、`VOUT_MODE` | 同设备同页观测到的电压格式 |
| `mantissa`、`exponent` | `640`、`-9` | 640 × 2⁻⁹ |
| `engineeringValue`、`unit` | `1.25`、`V` | 换算结果 |

表中从 `address` 起的各项均为 `fields` 内的字符串。事件的 `first`、`count` 是覆盖整次操作的点号和点数，包括关联的前置写。`acks` 从地址字节开始逐字节使用 `A`、`N` 表示 ACK、NACK，分段处以 `|` 隔开。`finalAck=NACK` 是正常的读结束。目标设备拒绝地址或写数据时标记 `targetNACK`。

`total`、`errorCount`、`firstErrorOffset` 和置信度覆盖整段选区。`limit=0` 只保留统计，流式导出仍接收全部事件。`details.transactions` 来自底层 I²C，分离读写合并后事件数可以少于事务数。重新选择时间窗口会重新建立上下文，窗口外的地址指针、PAGE、QUERY 或电压模式均不可见。

## I²C 寄存器

`i2creg` 按用户选择的器件布局解释首段写数据。`registerBytes` 范围为 1…4，默认 1。`registerLittleEndian` 和 `dataLittleEndian` 分别控制地址与数据的字节序，默认均为大端。它们不改变单个字节在线上的位序。`register`、`registerNumber` 给出指针的十六进制和十进制值。`bytes` 保留数据字节线上顺序。1…8 个完整数据字节可用 `raw` 和 `number` 直接取值，更长的数据保留字节序列。

| 观察到的序列 | 解释 |
| --- | --- |
| 地址写、指针、重复起始、同地址读 | `read`，`link=repeatedStart`。 |
| 地址写、指针、STOP，下一个事务为同地址读 | `read`，`link=separateStop`，附加 `ambiguity=separatePointer`。 |
| 地址写、指针、其余数据 | `write`，其余数据作为载荷。 |
| 仅写入指针，后续未匹配 | `pointer`，附加 `pointerOnly`。选区末尾也会输出。 |
| 直接读取或十位读寻址前导后无指针 | `read`，附加 `registerUnknown`。 |
| 只发送写地址 | `probe`，附加 `noRegister`。 |

支持七位和十位地址。只把成功应答且长度恰好等于地址宽度的前置写视为指针候选。遇到其他地址、其他操作、拒绝应答或损坏的前置段即解除关联。相邻事务之间出现 STOP 时，器件是否保留指针取决于器件本身，因此结果保留不确定性。解析器不推断指针自增、页回绕或厂商寄存器名称。参见 [NXP UM10204 第 3.1.10 节](https://www.nxp.com/docs/en/user-guide/UM10204.pdf#page=13)和[采用持久指针的 TI TMP102 数据表第 11 页](https://www.ti.com/lit/ds/symlink/tmp102.pdf#page=11)。

## SMBus

`smbus` 使用七位地址，按 [SMBus 3.3.1 第 6.4 和 6.5 节](https://www.smbus.org/specs/SMBus_3_3_1_20241020.pdf#page=36)解析常见操作。带命令的读取需要写命令后重复起始，再从同一地址读取。中间插入 STOP 会拆成两个操作。

- `quick` 使用地址的读写位。`sendByte`、`receiveByte` 分别传送单个字节。主机地址 `0x08` 上符合 Host Notify 的写入给出 `sourceAddress` 和状态字。
- `readByte`、`writeByte`、`readWord`、`writeWord` 以及 32、64 位读写按低字节在先合成无符号数。`processCall` 分别给出写入的 `writeRaw`、`writeNumber` 和读回的 `raw`、`number`。
- `blockWrite`、`blockRead` 和 `blockProcessCall` 核对计数字节。单向块长度为 0…255 字节，块过程调用的两段载荷之和不超过 255 字节。`bytes` 按先写后读拼接有效载荷，`writeCount`、`readCount` 标明边界，不包含命令、计数、地址和 PEC。
- 同一串字节可能符合多种协议。例如首字节为 1 的两字节响应，既可能是读字，也可能是一个字节的块读。若器件命令没有额外约束，较短的固定长度优先按字节、字或 Process Call 显示。长度与 32/64 位操作重合且计数吻合时优先显示块操作。`ambiguity` 保留其他可能解释。

PEC 使用 CRC-8，多项式为 `x⁸ + x² + x + 1`，初值为 0，最高位先行。覆盖首次地址、读写位、命令、计数、正文和重复起始后的地址，排除起止条件、应答和 PEC 自身。Quick Command 与 Host Notify 不附加 PEC。可用 [TI《SMBus Made Simple》第 12 页](https://www.ti.com/lit/an/slua475/slua475.pdf#page=12)独立核对读字向量 `16 0E 17 8C 86`，其校验为 `D8`。

| `pec` 选项 | 行为 |
| --- | --- |
| `auto` | 先比较带校验和不带校验的帧形。仅带校验长度可行时，即使不匹配也标记 `pec` 错误。两者都可行时，匹配则解出 PEC 并注明另一种解释，不匹配则保留末字节并标记 `possibleBadPEC`。 |
| `required` | 按末字节为 PEC 检查，缺少校验或不匹配会报 `missingPEC` 或 `pec`。不适用 PEC 的操作除外。 |
| `off` | 不剥离或核验末字节。 |

单次 CRC 命中可能是巧合。已知器件策略时宜明确指定。若字段存在，`pec`、`expectedPEC`、`pecOK` 依次表示接收值、计算值与比较结果。`details.crcMatched` 只累计成功且无其他错误的校验。

## PMBus

`pmbus` 在 SMBus 帧上用已知命令的协议类型、读写方向和宽度进一步排除歧义。支持 PAGE、CLEAR_FAULTS、QUERY、常见 VOUT、STATUS、READ、MFR 等标准命令。命令表及格式依据 [PMBus 官方公开存档](https://pmbus.org/specification-archives/)中的 [Part II 1.3.1 第 7、8、11、17、18 章和命令表](https://pmbusprod.wpenginepowered.com/wp-content/uploads/2022/01/PMBus-Specification-Rev-1-3-1-Part-II-20150313.pdf)。未知命令保留原始数值和 `unknownCommand`。

- 普通测量字需要器件确认数值格式。优先使用同地址、同 PAGE、同命令的 QUERY 返回值。器件手册已确认通用测量字均采用 LINEAR11 时，可设置 `pmbusLinear=true`。缺少依据时返回 `needNumericFormat`。LINEAR11 的低 11 位和高 5 位分别为补码尾数和补码指数，结果为尾数乘以 2 的指数次方。
- 电压格式以同地址、同 PAGE 的 VOUT_MODE 为准。绝对线性模式下，READ_VOUT、VOUT_COMMAND 等使用无符号 16 位尾数，VOUT_TRIM 和 VOUT_CAL_OFFSET 使用有符号 16 位尾数。低 5 位提供补码指数。若窗口未捕获该配置，可按手册指定 `pmbusVoutExponent`，范围 −16…15。缺少指数时返回 `needVoutMode`。
- PAGE 未出现时，在同一设备的未指定页内跟踪配置，不假设为第 0 页。PAGE 为 `0xFF`、相对模式、VID、DIRECT、IEEE 浮点、厂商格式、查询不支持或校验失败时不输出猜测的工程量。恢复设置、嵌套页写或损坏的配置可能令先前记录失效。
- STATUS_BYTE、STATUS_WORD 和常见分项状态用 `flags` 列出置位项。`statusAction` 区分读回的状态与写掩码。厂商字符串块仅在全部为可打印 ASCII 时给出 `text`。

这里只解释可见操作，未模拟设备内部状态机或组命令。`shortRegister`、`protocolLength`、`commandShape`、`unsupportedRestart`、`missingACK` 和 `missingSTOP` 等错误保留在对应事件。无法可靠分离有效载荷时，`rawData=true` 表示保留完整应答周期里的原始数据字节。每个 I²C 分段最多缓存 1024 个数据字节，超出部分标记 `dataClipped` 并附带 `wireDataCount`，可切回原始 I²C 逐字节检查。

## 示例与独立测试

| 示例 | 点数 | 预期结果 |
| --- | ---: | --- |
| `i2creg` | 4521 | 4 个操作，含 2 次重复起始读、1 次分离读 |
| `smbus` | 12529 | 9 个操作，8 次 PEC 匹配，首个是 Quick Command |
| `pmbus` | 17148 | 11 个操作，11 次 PEC 匹配。偏移 2、4、6、8 分别为 1.25 V、3.25 A、25.5 °C 和 12 V |

在仓库根目录运行以下命令。测试覆盖四种指针宽度、两种字节序、十位寻址、PEC 歧义与错误、255 字节边界、PAGE 隔离、格式失效、分页、流式导出和 200 万点记录。

```bash
bash <<'BASH'
source ScopeDesk/swift.sh
"${compiler[@]}" "${base[@]}" ScopeDesk/Logic/{LogicTypes,Synchronous,Management}.swift \
    ScopeDesk/Tests/ManagementTests.swift -o "$out/test-Management"
"$out/test-Management"
BASH
```
