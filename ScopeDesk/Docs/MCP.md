# ScopeDesk MCP

运行 `bash ScopeDesk/build.sh --mcp-only` 生成 `build/ScopeDesk/scopedesk-mcp`，使用 [MCP stdio](https://modelcontextprotocol.io/specification/2025-11-25/basic/transports) 与 [tools](https://modelcontextprotocol.io/specification/2025-11-25/server/tools)。进程从标准输入读取逐行 JSON-RPC，标准输出只写协议回复。不启动 HTTP 服务，不要求打开图形界面。未提供启动参数时只有模拟数据。

## 连接客户端

在工作台的 MCP 页选择“复制 Codex TOML”或“复制 JSON”，可取得应用内服务的实际路径。移动应用后须更新配置。两种配置均添加 `--shared`，让客户端读取用户主动发布的最近一页。程序不会改写客户端设置。

选择“跟随系统”时，复制的参数与下方示例一致。手动指定界面语言后，参数会附加 `"--language", "en"` 或 `"--language", "zh-Hans"`。若客户端已有配置，重新复制并重启其 MCP 进程即可应用新语言。示例 `args = ["--shared", "--language", "zh-Hans"]` 会让 Agent 看到简体中文说明。

使用 Codex 时，将下面的内容合并到 `config.toml`，并把路径替换为实际的可执行文件路径。如果已经存在同名配置，请更新该段。格式见 [Codex MCP 配置](https://developers.openai.com/codex/mcp/)。

```toml
[mcp_servers.scopedesk]
command = "/absolute/path/to/pxie-driver/build/ScopeDesk/scopedesk-mcp"
args = ["--shared"]
```

采用 `mcpServers` JSON 格式的客户端可使用以下配置。

```json
{
  "mcpServers": {
    "scopedesk": {
      "command": "/absolute/path/to/pxie-driver/build/ScopeDesk/scopedesk-mcp",
      "args": ["--shared"]
    }
  }
}
```

| 可选参数 | 权限与范围 |
| --- | --- |
| `--shared` | 允许打开 `~/Library/Application Support/ScopeDesk/latest.scope`。发布新快照后重新调用 `scope_open` 取得新 ID。已经打开的帧仍保留原内容 |
| `--root /absolute/path` | 仅列出和读取指定目录顶层的 CSV、JSON、PXCAP、RAW、WAV、SCOPE 和 SigMF。SigMF 按 `.sigmf-meta` 名称打开同目录同名数据对。使用专用波形目录，文件名也会提供给客户端。不接受隐藏文件、路径分隔符、子目录和符号链接。优先使用 APFS 克隆，无法克隆时每个临时副本限 512 MiB，调用结束后删除 |
| `--cache` | 开放两卡已验证的 FIFO 和 DMA 缓存。缓存读取之间至少相隔 500 ms。没有配置、写寄存器和单次触发工具 |
| `--mirror-text` | 对只消费文本内容的客户端，完整镜像较大结果。其余情况优先读取 `structuredContent` |
| `--language` | 接受 `system`（默认）、`en` 或 `zh-Hans`。用于命令行帮助、工具描述、错误和测量提示。工具名、参数、数据字段、单位和采样值保持一致 |

启用 `--cache` 时，可向 `scope_list` 传 `{"includeStatus":true}`。返回的 `status.cards` 按卡列出 `reportedCaches`、正常记录的 `fifoSequence` 和 DMA 的 `dmaBytes`，未报告的字段省略。可据此选择 `scope_open` 的 `card` 和 `kind`。状态只反映上一次检查，打开页时会验证实际数据。状态刷新与波形读取分别限为每 500 ms 一次。普通 `scope_list` 不调用宿主。

## 推荐调用顺序

客户端完成初始化后，通过 `tools/list` 获取本次启动允许的参数。以一个包含 8192 点的模拟页为例，以下各行依次作为 `tools/call` 的 `params`。真实调用将 `f1` 替换为服务器返回的 `frameId`。

```jsonl
{"name":"scope_list","arguments":{}}
{"name":"scope_open","arguments":{"source":"demo","frequencyHz":15625}}
{"name":"scope_measure","arguments":{"frameId":"f1","channels":["A0"],"fields":["rms","frequencyHz"]}}
{"name":"scope_spectrum","arguments":{"frameId":"f1","channel":"A0","peakCount":3}}
{"name":"scope_histogram","arguments":{"frameId":"f1","channel":"A0","bins":32}}
{"name":"scope_events","arguments":{"frameId":"f1","channel":"A0","level":0,"length":32,"pretrigger":8,"limit":1}}
{"name":"scope_samples","arguments":{"frameId":"f1","channels":["A0"],"mode":"raw","first":56,"count":32}}
{"name":"scope_math","arguments":{"frameId":"f1","op":"subtract","channel":"A0","other":"A1"}}
{"name":"scope_close","arguments":{"frameId":"f1"}}
```

- 打开来源可以改用 `{"source":"shared"}`、`{"source":"file","file":"run.pxcap","record":2,"first":0,"count":65536}` 或 `{"source":"cache","card":"A","kind":"normal"}`。缓存类型为 `normal`、`pattern`、`dma`。支持的输入可用 `raw:true` 读取原始码。模拟源的波形参数用于 A0，`rateHz` 用于全部通道，降低采样率时默认频率随之等比例缩小。
- 每次 `scope_open` 创建不可变页。段号从 1 开始。打开后所有工具的 `first`、事件索引和包络索引都从该页的 0 开始，窗口为左闭右开。页起点 `sourceFirst` 加上局部索引即源记录点号。各查询响应里的 `sourceFirst` 和 `startS` 已移动到查询窗口起点。
- 用 `{"source":"file","file":"stereo.wav","first":48000,"count":9600}` 可按采样位置同步读取 [WAV](WaveAudio.md) 的各声道。通道为 `PCM0` 到 `PCM7`，单位为 `FS`。不支持 `raw:true`。用 `scope_samples` 或 `scope_measure` 的 `channels` 选择一至八路。逻辑识别默认仅搜索前四路。
- 对文件、共享快照或只读缓存里的单路 FIFO 或 DMA，打开时可加 `"lanes":true`。例如 `{"source":"file","file":"wave.raw","first":400,"count":800,"lanes":true}` 返回 L0…L3 各 200 点，`sourceFirst` 为 100。原始字序号为 `4 × (sourceFirst + 局部索引) + 支路号`，物理通道和时基未知。已拆分的快照直接打开即可。
- 通过校验的正常 ADC DMA 宿主报告默认返回有符号 10 位码，`metadata.details.encoding` 为 `signed10`。在 `scope_open` 传 `"raw":true` 可保留 16 位原始字。内部图样及裸 RAW 一律按原始字读取。`scope_samples` 的 `mode:"raw"` 取已打开帧的逐点值，不改变开帧时的编码选择。详见[采集与输入格式](Acquisition.md)。
- 16640 字节的 DMA 报告提供 `metadata.details.windowStartBytes`，即传输窗口在板卡记录区内的首字节位置。打开完整报告并拆分四路后，每路 2080 点。用 `scope_samples` 的 `mode:"raw"` 同时读取四路，三页依次为每路 1024、1024 和 32 点。翻页时沿用返回的 `next`，无需加槽位偏移。
- 读取共享快照时保存返回的 `revision`。下次发送 `{"source":"shared","ifChanged":"上次的 revision 值"}`。当版本相同时只返回 `unchanged:true` 与版本号，不创建新帧，也不重新读取样点。需要换页时省略 `ifChanged`。版本号仅用于判断文件是否替换，每次新读取仍完整校验 SHA-256。
- `scope_measure.fields` 限定返回指标，例如 `["rms","frequencyHz"]`。每帧缓存最近一个选区的各通道测量和最近一次 FFT。改变频谱分页位置无需重复计算。切换通道、窗函数、选区或其他变换参数会重新计算 FFT。
- 给 `scope_spectrum` 同时传 `lowHz`、`highHz` 可直接测量频带，例如 `{"frameId":"f1","channel":"A0","lowHz":15400,"highHz":15800}`。返回 `band.rms`、最强频点及实际纳入的端点。更换频带可复用 FFT，省略 `binCount` 时不传幅度数组。`noiseBandwidthHz` 为窗的等效噪声带宽，计算见[频带测量](Analysis.md#频带测量)。
- `scope_samples` 默认返回每路 128 个等宽区间的极值及其位置，最多 1024 个区间。先根据包络或事件定位，再用 `mode:"raw"` 读取原始精度样点。每页所有通道最多 4096 个数，继续时传 `first:next` 和 `count:remaining`。
- `scope_measure`、`scope_histogram`、`scope_compare`、`scope_spectrum` 和 `scope_math` 均用全精度选区，口径见[测量说明](Analysis.md)。FFT 默认只回峰值，指定 `firstBin` 和 `binCount` 读取幅度。数学运算返回新帧，通道名为 `M`。时基未知时 `clockKnown` 为 false，时间和频率字段缺省，依赖时钟的运算会报错。
- `scope_events` 返回完整记录的总数和匹配页。电平与迟滞量使用通道单位，其他参数使用点数。上升或下降沿以达到阈值的第一个点为事件，脉宽按两次反向穿越的点号差计算。记录从事件加延迟再减预触发位置开始。只保留完整、互不重叠且满足释抑的记录。翻页使用 `offset:next`。

## 峰值检测与平均采集

用 `scope_samples` 的 `mode:"peaks"` 按固定样点数分组。第一个窗口从请求的 `first` 开始，每组默认沿用快照中的峰值窗口，其他波形默认 16 点。显式指定 `width` 可改变组宽。最后一组可以较短。每路每页最多 256 组，每组为最小值点号、最小值、最大值点号、最大值。点号保留真实位置。请求下一页请传 `first:next`、`count:remaining` 和相同的窗口宽度。

`scope_average` 取同一会话内 2…8 个不同的帧，按每路页内点号求算术平均，沿用第一帧的横轴，返回新帧 ID。通道顺序、单位、点数和采样间隔必须一致。射频记录还需匹配调谐中心、SigMF 数据格式和 DDC 设置。两帧中心都未知时仍能按点号平均。客户端应先选取频带相同且相位对齐的重复采集，工具不会按时间戳自动移位。模拟源可设置不同的 `seed` 获得相位相同、噪声不同的输入。

```jsonl
{"name":"scope_samples","arguments":{"frameId":"f1","channels":["A0"],"mode":"peaks","width":64,"count":512}}
{"name":"scope_average","arguments":{"frameIds":["f1","f2","f3","f4"]}}
```

## 逻辑分析与按需读取

对现有帧先调用 `scope_detect`，也可跳过识别直接指定 `protocol`。例如下面的 CAN FD 示例，第二帧从帧内点号 3960 开始。

```jsonl
{"name":"scope_open","arguments":{"source":"demo","protocol":"canfd"}}
{"name":"scope_detect","arguments":{"frameId":"f1","channels":["A0"]}}
{"name":"scope_decode","arguments":{"frameId":"f1","protocol":"canfd","data":"A0","limit":0}}
{"name":"scope_decode","arguments":{"frameId":"f1","protocol":"canfd","data":"A0","offset":1,"limit":1}}
{"name":"scope_samples","arguments":{"frameId":"f1","first":3960,"count":1985,"channels":["A0"],"bins":128}}
```

- 内置协议示例会给出可直接传给 `scope_decode` 的 `decode` 参数。允许 `first`、`count` 改变模拟窗口，长于一轮时从头重复。示例时钟固定。
- `scope_detect` 默认在最多四路输入中尝试通道分配，可用 `channels` 指定子集。结果按评分降序排列，每个候选的 `decode` 是一组调用参数。没有顶层 `protocol` 代表证据不足或存在接近的候选。实际探测范围见 `scanFirst`、`scanCount`，高密度长记录只探测首个活动区域。精确解码使用请求的整个范围。
- 全双工 SPI 的候选会标出 `evidence.ambiguity="spiDataDirection"`。时序只能确认两条数据线共用相同采样沿，无法独立确定收发方向。可分别把 `decode` 和 `alternativeDecode` 传给 `scope_decode`，结合已知命令或接线验证 MOSI 和 MISO。
- 两个工具都接受帧内 `first` 与 `count`、电平 `threshold`、半迟滞宽度 `hysteresis`、主数据线反相 `inverted`。无时基的帧必须提供经过确认的 `rateHz`，仅对本次数字化生效。有时基的帧不允许覆盖采样率。
- `scope_decode` 默认返回 16 条，最多 128 条。先用 `limit:0` 查询 `total`、`errorCount`、`details`、速率和首个错误索引 `firstErrorOffset`。将该索引或 `next` 传给 `offset` 可定点查看。每个事件的 `first` 和 `count` 可直接传给 `scope_samples`，即使使用了非零解码起点也无需再加偏移。事件的源点号为返回的 `sourceFirst + event.first - first`。
- 支持 `uart`、`rs232`、`lin`、`modbus`、`dmx512`、`spi`、`i2c`、`i2s`、`can`、`canfd`、`onewire`、`nec` 和 `ws2812`。单线默认取第一路 `data`，同步协议默认第二路为 `clock`。SPI 可传 `secondary`（MISO）、`select`（CS）、`activeHigh`、`spiMode`、`lsbFirst` 和 `wordBits`。串口可设 `baud`、`parity`、`dataBits`、`stopBits`。CAN FD 的 `baud` 是仲裁速率，`dataBaud` 是切换后的速率。省略速率会自动估计。

- [数字音频](SerialAudio.md) 使用 `i2s`、`lj`、`rj` 或 `tdm`，`data` 为 SD、`clock` 为 BCLK、`select` 为 WS 或 FS。可设 `wordBits`（8、16、20、24、32）、`slotBits`、`slots`、`fallingClock`、`frameActiveLow`。仅 TDM 可设 `bitDelay`。TDM 请指定槽数或槽宽。长 I²S 示例使用 `{"source":"demo","protocol":"i2s","tone":true}`，短例省略 `tone`。LJ、RJ 和 TDM 直接打开就是长示例。复用 `scope_open` 返回的 `decode` 参数可确保示例的有效字长正确。
- [FlexRay](FlexRay.md) 用 `flexray` 单路 RXD。可设置 `baud` 为 2500000、5000000 或 10000000。通过 `details.crcMatched`、`channelA`、`channelB` 查验校验结果与通道候选。
- [MIL-STD-1553](MIL1553.md) 和 [ARINC 429](ARINC429.md) 对应 `mil1553` 与 `arinc429`。双路脉冲标志用 `data` 指正、`secondary` 指负，未指定时取前两路。显式指定 `data` 且省略 `secondary` 表示单路三电平波形，`threshold` 设置零位。用 `inverted` 互换极性。ARINC 429 自动识别返回 `evidence.ambiguity=polarity` 和反向的 `alternativeDecode`，应按已知字核对极性。
- [USB 低速与全速](USB.md) 的协议名为 `usbls`、`usbfs`，`data` 和 `secondary` 分别指定同时采集的 D+ 和 D−，默认前两路。选 [USB-C PD](PowerDelivery.md) 时传 `usbpd`，`data` 取活动 CC 线，默认根据前导码估计速率。即使从中间一页读取 Request、Accept 或 PS_RDY，解码也会在整个请求选区中查找之前的协商上下文。

### 调试端口与高层事务

| `protocol` | 引脚与参数 |
| --- | --- |
| [`swd`](DebugPort.md) | `data` 为 SWDIO，`clock` 为 SWCLK。`turnaround` 为 1…4，默认 1 |
| [`jtag`](DebugPort.md) | `data`、`clock`、`secondary`、`select` 依次为 TDI、TCK、TDO、TMS，需要四路 |
| [`swo`](TracePort.md) | `data` 为单路 SWO，`swoEncoding` 为 `nrz` 或 `manchester`。可选 `baud` 表示每秒数据位数 |
| [`spiflash`](SPIFlash.md) | `data`、`clock` 和 `select` 对应 MOSI、SCK 和 CS。`secondary` 可接 MISO。手工只传 `select` 可省略 MISO。`spiMode` 为 0 或 3，`activeHigh` 默认 false，`addressBytes` 默认 3，也可设为 4 |
| [`i2creg`](Management.md) | `data` 为 SDA，`clock` 为 SCL。`registerBytes` 默认 1，可选 1…4。`registerLittleEndian` 与 `dataLittleEndian` 分别控制指针和数据字节序 |
| [`smbus`、`pmbus`](Management.md) | 同 SDA、SCL。`pec` 为 `auto`、`required` 或 `off`。PMBus 可根据器件手册指定 `pmbusLinear` 与 `pmbusVoutExponent`（−16…15） |

在新会话中，以下调用依次打开模拟源、读取 1.25 V 的电压结果和核对底层 I²C。实际使用时用打开操作返回的 `frameId` 替换 `f1`。保留同一 `first`、`count` 并按 `offset` 翻页，可沿用页外已解出的 PAGE、QUERY、VOUT_MODE 或地址模式。

```json
{"name":"scope_open","arguments":{"source":"demo","protocol":"pmbus"}}
{"name":"scope_decode","arguments":{"frameId":"f1","protocol":"pmbus","offset":2,"limit":1}}
{"name":"scope_decode","arguments":{"frameId":"f1","protocol":"i2c","limit":0}}
```

## 数字音频与单音分析

`scope_pcm` 接收 I²S、LJ、RJ、TDM 的解码参数，使用完整选区，无需读取协议事件页。先确认位序、字长、槽数、极性和同步延迟。`scope_detect` 的 `evidence` 提供 `edgeSource`、`polaritySource`、`widthSource` 及 TDM 的 `delaySource`。这些参数可能来自默认值、波形时序或填充位候选。若存在 `possibleLayouts`，请按设备格式核对时隙分配，再复用 `decode`。传入 `scope_open` 或 `scope_detect` 返回的 `decode` 时，请去掉分页的 `offset` 和 `limit`。下例假定前两次返回的 ID 分别是 f1、f2，实际调用应替换成服务返回的 ID。

```json
{"name":"scope_open","arguments":{"source":"demo","protocol":"tdm"}}
{"name":"scope_pcm","arguments":{"frameId":"f1","protocol":"tdm","data":"A0","clock":"A1","select":"B0","wordBits":16,"slots":4,"slotIndices":[3,0]}}
{"name":"scope_audio","arguments":{"frameId":"f2","channel":"PCM3","fields":["fundamentalHz","dBFS","thdPercent","thdnPercent","snrDB","sinadDB"]}}
{"name":"scope_samples","arguments":{"frameId":"f2","channels":["PCM0"],"mode":"raw","first":0,"count":8}}
```

要回查 PCM 样点 `i` 对应的数据字，在父帧上复用相同的解码参数、`parentFirst` 和 `parentCount`，将 `scope_decode` 的 `offset` 设为 `eventMap.offsets[声道名] + i * eventMap.stride`，`limit` 设为 1。样点与偏移量从 0 开始。`stride` 是总线的时隙数。`offsets` 已计入首个不完整帧中仍可解码的事件。保留父帧直至回查结束，单独的 PCM 帧不含原始总线波形。

例如上例只提取了两路，原总线仍有四个时隙。`PCM3` 的样点 743 对应偏移量 `3 + 743 × 4 = 2975`，即桌面事件 #2976。

```json
{"name":"scope_decode","arguments":{"frameId":"f1","protocol":"tdm","data":"A0","clock":"A1","select":"B0","wordBits":16,"slots":4,"offset":2975,"limit":1}}
```

- `slotIndices` 从 0 开始，保留传入顺序和原槽编号，默认提取全部。超过 8 个时隙时请分批选择，每次 1…8 个。双声道的 0 和 1 分别是左和右。每个补码样值除以 2 的「有效位数减一」次方，单位为 FS。
- 返回的 `frameId` 是独立 PCM 帧，`parentFrameId`、`parentFirst`、`parentCount` 指向本次总线解码的输入页与范围。`metadata.details.inputFirst` 是首帧第 0 槽有效数据最高位的起点，`inputLast` 是末帧最后一槽有效数据最低位的位置。两个点号相对于父帧。对应的 `sourceFirst` 与 `sourceLast` 记录绝对源点号。各 PCM 声道按同时采样处理，时间以第 0 槽为参考。新帧的样点号重新从零开始。
- 采样率根据同步信号估计。已知标称频率时可指定 `nominalRateHz`，与测得值的相对误差不得超过 5%。程序会保留两个频率。这个设置只改变 PCM 样点的时间间隔，不会重采样或更改总线时基。首尾不完整帧会被丢弃，中途缺帧、时序或采样错误会阻止提取。
- `scope_audio` 也可分析电压、WAV、已知时基的原始码与数学通道。按 `fields` 筛选指标，`warnings` 与实际选区信息保留。不发送频谱长数组。若需与界面一致的频点，用同一通道、范围和 FFT 上限调用 `scope_spectrum`，指定 `window:"blackman"` 和 `removeDC:true`。详情见 [单音分析参数和定义](Audio.md)。
- 模拟源支持 `{"source":"demo","shape":"audio"}`。默认采样率 48 kHz、32768 点，A0 基波 1 kHz、峰值 1 V，叠加 1% 二次、0.5% 三次谐波和峰值 100 µV 均匀噪声。`noiseV:0` 时理论 THD 约 1.118034%。

## 射频频谱与矢量信号

`scope_open` 的 `source:"demo"` 可选 `rf`。模拟窗口支持 `first`、`count`、`noiseV` 和 `seed`，采样率固定。`first` 是数据源中的绝对点号。相同种子、噪声峰值和绝对点号给出相同样点。`rf` 不与 `protocol` 或普通波形设置混用。

| `rf` | 输入 | 建议的第一步 |
| --- | --- | --- |
| `multitone` | A0，4 MS/s，含三载波和扫频 | `scope_rf`，1 MHz 主信道、80 kHz 宽、125 kHz 间距、50 Ω |
| `iq` | I、Q，1 MS/s，含调幅、调频与不平衡 | `scope_iq`，去直流后分析包络与相位 |
| `qamIF` | A0，4 MS/s，1 MHz 中频 | `scope_ddc`，随后在新帧上用 `scope_vsa` |
| `bpsk`、`qpsk`、`psk8`、`qam16`、`qam64`、`qam256` | I、Q，1 MS/s，100 ksymbol/s | `scope_vsa`，调制方式随示例选择 |

完整示例返回 `analysis`，可直接作为下一次 `tools/call` 的参数。16 个样点以上还会返回 `rf` 参数，可直接传给 `scope_rf`。过短的中频选区无法容纳下变频滤波器时改为建议查看频谱。下例假定两个实际返回的帧 ID 分别为 `f1`、`f2`。

```jsonl
{"name":"scope_open","arguments":{"source":"demo","rf":"qamIF","seed":5160}}
{"name":"scope_ddc","arguments":{"frameId":"f1","channel":"A0","centerHz":1000000,"bandwidthHz":300000,"decimation":4}}
{"name":"scope_vsa","arguments":{"frameId":"f2","channel":"I","quadrature":"Q","modulation":"qam16","symbolRateHz":100000,"rrcRollOff":0.35,"rrcSpan":12,"fields":["evmRMSPercent","merDB","frequencyOffsetHz","peakEVM"]}}
{"name":"scope_iq","arguments":{"frameId":"f2","channel":"I","quadrature":"Q","limit":8,"columns":["sample","parentSample","sourceSample","magnitude","frequencyHz"]}}
```

四个工具的 `first`、`count` 始终指定输入帧内的分析窗口。`channel` 为主通道。指定 `quadrature` 后按 `channel + j × quadrature` 解释，两路须不同。`scope_iq` 和 `scope_vsa` 要求两路。用 `fields` 筛选 `rf`、`iq`、`vsa`、`ddc` 摘要，`warnings` 与 `reliable` 在适用时保留。未定义的摘要指标省略，数值表中的空值写作 `null`。

### 频谱、保持迹线、零扫宽和时频矩阵

`scope_rf` 要求已知时间轴。实数只保留正半轴及直流，复数保留有符号双边频率。`rf.peak.frequencyHz` 等均为基带频率。有已知调谐中心时，顶层 `centerHz` 加基带频率即绝对频率。未提供物理调谐中心时，DDC 累加的是相对原点的频移。

```jsonl
{"name":"scope_open","arguments":{"source":"demo","rf":"multitone","noiseV":0}}
{"name":"scope_rf","arguments":{"frameId":"f1","channel":"A0","impedanceOhms":50,"channelCenterHz":1000000,"channelWidthHz":80000,"channelSpacingHz":125000,"fields":["peak","band","occupied","channel"]}}
{"name":"scope_rf","arguments":{"frameId":"f1","channel":"A0","firstBin":1020,"binCount":9,"traces":["meanPower","maxPower","minPower","psd"],"fields":["binHz","rbwHz"]}}
{"name":"scope_rf","arguments":{"frameId":"f1","channel":"A0","waterfallRows":64,"waterfallColumns":128,"firstRow":0,"rowCount":8,"fields":["waterfall"]}}
```

- 默认 4096 点周期 Hann 窗，重叠比例 0.5，保留直流。`fftSize` 取 16…262144 间的 2 的幂。`rbwHz` 可按目标等效噪声带宽选长度，优先于 `fftSize`。实际值见 `rf.rbwHz`，刻度间距见 `rf.binHz`。`lowHz`、`highHz` 选择峰值与积分范围，`occupiedPercent` 默认 99。`fullScale` 为每个分量的过载阈值。邻道相对于主信道的功率比见 `rf.channel.lowerDBc` 和 `upperDBc`。
- `power` 是原单位平方，复包络总均方按 `mean(I²+Q²)/2` 标度。仅 V 输入且显式给出正值 `impedanceOhms` 时返回 dBm。单频点 `power` 与孤立且对准频点的谱线估计 `tonePower` 含义不同。积分、窗增益和带宽定义见[射频频谱说明](RFSpectrum.md)。
- 默认只回摘要。指定 `binCount` 请求顶层 `traces` 字典，默认只含 `meanPower`，可同时选 `maxPower`、`minPower`、`psd`、`maxPSD`、`minPSD`。每页合计最多 4096 个数字。返回的 `firstHz + j × binHz` 对应页内第 `j` 个值。若有 `nextBin`，下次沿用原设置并传 `firstBin:nextBin`。
- `waterfallRows`、`waterfallColumns` 设置全带网格，默认 128×512，行数设 0 可关闭。指定 `rowCount` 才读取顶层 `waterfall`。`power` 按行拉平，每格取跨帧和频点的最大单频点均方，最早时间和最低频率在前。`rows`、`columns` 是完整网格大小，`rowCount`、`columnCount` 是当前块尺寸。每块最多 4096 格。可选 `firstColumn`、`columnCount` 横向分块，按 `nextColumn`、`nextRow` 继续，切换行块时重置列起点。
- `sampleRanges[j]` 是当前行在输入帧内的 `[first,count]`，可以直接交给 `scope_samples`。网格第 `k` 列覆盖 `[floor(k·B/C),floor((k+1)·B/C))` 的频点，`B=binCount`，`C=columns`，`k=firstColumn+页内列号`。频点 `b` 的中心为 `minHz+b·binHz`。谱线与瀑布图分页始终基于完整频率轴。

#### 零扫宽分页

要找到固定频带内最强的突发，先用 `fields:["trend"]` 只读摘要，再以 `rf.trend.highIndex` 为 `firstSegment` 取该段和后续功率。下面两次请求分别查看扫频信号经过 390…410 kHz 时的统计量和前 8 段数据。

```jsonl
{"name":"scope_rf","arguments":{"frameId":"f1","channel":"A0","first":100,"lowHz":390000,"highHz":410000,"fields":["trend"]}}
{"name":"scope_rf","arguments":{"frameId":"f1","channel":"A0","first":100,"lowHz":390000,"highHz":410000,"fields":["trend"],"segmentCount":8}}
```

- `rf.trend` 汇总选区内所有完整 FFT 段。`count` 是总段数，`first`、`last`、`minimum`、`maximum`、`mean` 均为所选闭区间内的线性功率，单位为原单位平方。`lowIndex`、`highIndex` 是最小、最大值首次出现的段号。帧功率峰均比 `paprDB` 以 dB 表示，全零时省略。设置 `waterfallRows:0` 仍可读取零扫宽结果。
- 传入 `segmentCount`（1…4096）才会额外返回顶层 `trend`。`firstSegment` 默认 0，需小于总段数，填写时必须同时给出 `segmentCount`。可与频点、瀑布图分页并用，`fields` 仅筛选摘要。下一页保持测量参数不变，传 `firstSegment:trend.nextSegment`，末页省略 `nextSegment`。
- `trend.power` 按时间排列，长度为本页实际 `segmentCount`。`totalSegments` 为总段数，页内第 `j` 项对应选区的第 `firstSegment+j` 段，均从 0 编号。该段的首点为输入帧内的 `firstSample+j×hopSamples`，长度为 `fftSize`，可用作 `scope_samples` 的 `first`、`count`。段中心相对**选区起点**的时刻为 `firstTimeS+j×stepS` 秒。
- 上例中首段从输入帧第 100 点开始，中心距选区起点 `2047.5/4000000` 秒，相邻段间隔 `2048/4000000` 秒。重叠段共享样点，短脉冲受窗长影响。计算定义见[零扫宽说明](RFSpectrum.md)。

### 跨帧功率保持

在 `scope_rf` 的 `holdFrameIds` 中列出另外 1…7 个已打开的帧 ID。每个 ID 只能出现一次，也不能重复主帧。各帧可以来自不同时间和来源。每帧独立分段，不会把上一帧末尾与下一帧开头拼成 FFT 窗口。适合比较异步采集的谱线或捕获间歇信号，无需对齐相位。

下例两次采集 62.5 kHz 正弦波，峰值分别为 1 V 和 3 V。按 32 点矩形窗、无重叠分析，两帧分别贡献 2 段和 4 段。

```jsonl
{"name":"scope_open","arguments":{"source":"demo","frequencyHz":62500,"amplitudeV":1,"count":64}}
{"name":"scope_open","arguments":{"source":"demo","frequencyHz":62500,"amplitudeV":3,"first":9001,"count":128}}
{"name":"scope_rf","arguments":{"frameId":"f1","holdFrameIds":["f2"],"channel":"A0","fftSize":32,"window":"rectangular","overlap":0,"firstBin":2,"binCount":1,"traces":["meanPower","minPower","maxPower"],"fields":["peak"]}}
```

主帧的 `traces.meanPower[0]` 约为 0.5 V²。跨帧的 `hold.traces.meanPower[0]` 约为 `(2×0.5 + 4×4.5)/6 = 3.1667` V²，最小和最大保持分别为 0.5 V² 和 4.5 V²。

- 各帧使用相同的 `channel`、可选的 `quadrature`、页内 `first` 和分析设置。给出 `count` 时，每一帧都须有足够样点。省略时分别取至各帧末尾。时基、单位、实际 FFT 长度、调谐中心以及适用的 SigMF 格式和 DDC 参数须一致。短帧导致实际 FFT 长度改变时可以显式降低 `fftSize`。两帧都未记录中心时，调用方需核实频带。
- 顶层 `rf`、`traces`、`waterfall`、`trend` 和源点映射均描述主帧。`hold.frameIds` 先列主帧，再按请求顺序列出附加帧。`frames` 是参与帧数，`segmentsPerFrame` 是各帧完整 FFT 段数，`segments` 为总段数。
- `hold.peakBin` 是指定分析频带内最大保持功率首次达到峰值的频点编号，`peakHz` 为基带频率，`peakPower` 为该频点的均方功率。V 输入且已指定阻抗时另有 `peakDBm`。频带内全零时省略峰值字段。
- 指定 `binCount` 才返回 `hold.traces`。两张迹线表共享顶层的频点坐标、`nextBin` 和列选择，每张表各限 4096 个数。`meanPower` 和 `psd` 按完整段数加权，最大和最小保持取全部段逐频点的极值。`fields` 只筛选主帧摘要。
- 保持结果只属于本次请求。分页时重复传入同一组 ID，省略 `holdFrameIds` 即恢复单帧分析。任何一帧不兼容、已关闭或被淘汰时，整个保持请求报错，避免静默漏帧。

### I/Q 轨迹、符号与误差位置

`scope_iq` 返回两分量的直流、交流平衡估计、包络、PAPR、CCDF 和相位增量。`removeDC` 和 `conjugate` 默认关闭。`phaseFloorDB` 相对峰值，默认 −60，范围 −300…0。门限以下没有相位，瞬时频率不会跨空点。未知时基仍提供 `cyclesPerSample`，省略 Hz 统计。详见 [I/Q 分析](IQ.md)。

`scope_vsa` 在有时基的 I、Q 上执行判决导向分析。`modulation` 默认 `qpsk`，`symbolRateHz` 默认 100000，每符号 2…4096 点。可手动覆盖 `timingOffsetSamples`、`frequencyOffsetHz`、`phaseOffsetDeg`、`gain`。指定 `rrcRollOff` 启用匹配滤波，`rrcSpan` 为 4…32 的偶数。`maxSymbols` 默认 65536，范围 16…262144。先检查 `reliable` 和 `warnings`。盲判决的误差无法证明已正确恢复发送比特。详见[矢量信号分析](VSA.md)。

两个工具省略 `limit` 或传 0 只返回摘要和 `total`。指定正值后返回按 `order` 排列的行数组，`points` 每页最多 512 点，`symbols` 每页最多 256 个符号。用 `columns` 限定列，按 `offset:next` 继续。`sample` 是当前帧内位置，符号位置可含小数。`timeS`、`sourceSample` 和 `parentSample` 分别是原始时间轴、原记录点号和直接父帧内位置。无可用映射时相应单元为空。

`vsa.peakEVM`、`peakMagnitudeError`、`peakPhaseError` 给出三种最大绝对误差对应的完整符号与坐标。将其中的 `index` 作为 `offset`，保持拟合参数和分析窗口不变即可查看该符号。需要局部原始波形时，在目标帧内以 `sample` 或 `parentSample` 为中心选取整数范围。

### 下变频与源点映射

`scope_ddc` 的 `centerHz` 是相对输入中心的有符号本振频率，实数输入须非零。`bandwidthHz` 为双边通带总宽，须为滤波器留出过渡带。`decimation` 为 1…65536 的整数，`phaseDegrees` 为本振在零时刻的相位。输出为独立的新 I、Q 帧。匹配 `qamIF` 示例设置时返回 `scope_vsa` 建议，常规输出建议 `scope_rf`，少于 16 点时可用 `scope_iq`。

`parentFrameId`、`parentFirst` 和 `parentCount` 标识输入窗口。`ddc.inputFirst` 是去除滤波边缘并对齐抽取网格后留下的第一个父帧点。新帧顶层 `sourceFirst` 为抽取网格上的序号。`sourceMap` 总是以该帧第 0 点为基准，即使后续分析窗口从中间开始。第 `j` 点对应下列坐标。

- 直接父帧内的 `inputFirst + j × inputStride`。
- 原始记录的 `sourceFirst + j × sourceStride`，这里取 `sourceMap` 内的字段。`sourceDelaySamples` 为累计滤波半宽，单位是原始点。

子帧可在父帧关闭后继续使用，重新打开快照不会引用旧进程的父帧 ID。映射和边界见 [DDC](DDC.md)。导入 [SigMF](SigMF.md) 时传 `{"source":"file","file":"capture.sigmf-meta"}`。复数据按采样时刻计数。没有时间轴时仅可执行不依赖采样率的分析。

## 数字万用表与频率计数器

`scope_dmm` 与 `scope_counter` 需要 `frameId` 和 `channel`。可选 `first`、`count` 限定范围，`gateS` 或 `gateSamples` 划分窗口。计频器按采样间隔计数，N 个间隔共 N+1 个点。返回 `dmm` 或 `counter` 中的 `plan`、`latest`、`statistics` 和告警。默认不传逐窗列表。可传 `bins`、`fields`、`offset`、`limit` 提取趋势和需要的读数。见[仪表模式、示例与外部参数说明](Meters.md)。

## PWM 与信号完整性

以下为同一个新会话的调用顺序。实际调用请使用打开操作返回的帧 ID。[模拟源](SignalDemo.md) 的信号参数作用于 A0。`first` 和 `count` 始终指帧内选区，`offset` 是结果中的序号。

```json
{"name":"scope_open","arguments":{"source":"demo","shape":"pwm"}}
{"name":"scope_pwm","arguments":{"frameId":"f1","channel":"A0","minDutyPercent":25,"maxDutyPercent":75,"fields":["dutyPercent","frequencyHz"]}}
{"name":"scope_pwm","arguments":{"frameId":"f1","channel":"A0","minDutyPercent":25,"maxDutyPercent":75,"issuesOnly":true,"limit":4,"bins":32}}
{"name":"scope_open","arguments":{"source":"demo","shape":"nrz"}}
{"name":"scope_integrity","arguments":{"frameId":"f2","channel":"A0","fields":["overshootPercent","undershootPercent","rising","falling"]}}
{"name":"scope_integrity","arguments":{"frameId":"f2","channel":"A0","bitRateHz":25000,"side":16,"limit":4}}
{"name":"scope_integrity","arguments":{"frameId":"f2","channel":"A0","bitRateHz":25000,"fields":["timing"]}}
{"name":"scope_integrity","arguments":{"frameId":"f2","channel":"A0","bitRateHz":25000,"eventType":"tie","fields":["timing"],"bins":16,"limit":4}}
```

两种工具默认 `limit=0`，返回统计。需要事件时传 1…128，再把对应的 `next` 作为下一页 `offset`。`fields` 筛选返回的测量项，计数和告警仍保留。时基未知时不返回秒数、Hz 和每秒压摆率。对单个周期、交越或掩模命中区间可直接按其 `first`、`count` 调用 `scope_samples`。缓存按帧、通道、选区、设置、事件类型及网格大小区分，每帧分别保留一块 256 周期和一块 128 个越界区间或交越。

- `scope_pwm` 在 `pwm` 中返回完整周期统计。`activeLow` 选择低有效，`threshold` 与 `hysteresis` 采用信号单位。`minDutyPercent`、`maxDutyPercent` 是 0…100 的百分数，`minHighSamples`、`minLowSamples` 为点数，`nominalHz` 可配合 `tolerancePercent`（默认 5）。`total`、`issueCount` 与 `firstIssue` 始终对应所有完整周期。`issuesOnly` 只改变 `matches`、`cycles` 和分页位置。`bins` 为 1…256，`trend` 只返回有周期起点的分箱。
- `scope_integrity` 在 `integrity` 中返回电平、异常边沿、过冲、下冲和噪声。可用 `low`、`high` 覆盖双电平估计。`eye` 提供码率、TIE、眼高、眼宽、掩模命中信息。需要时可二选一提供 `bitRateHz` 或 `uiSamples`。实测数据不满足折叠条件时，省略 `eye` 并给出 `warnings`，边沿和电平测量仍可用。
- 掩模 `maskWidthUI` 和 `maskHeight` 分别采用 UI 和电平摆幅的比例，默认均为 0.4。`eye.maskHits` 计样点，`eye.maskEvents` 计连续区间，`eye.violations` 提供区间明细。`eye.maskWindowSamples=0` 表示没有覆盖。`eye.tieHistogram` 从 −0.5 到 +0.5 UI 分为 64 格。可选 `side` 为 8…64，`integrity.eyeDensity` 中每行有 `2 × side` 格，起始行为低电平，两 UI 的总计数为选区点数的两倍。请求网格或区间时若指定 `fields`，需包含 `eye`。
- 默认 `eventType:"mask"` 分页返回掩模越界区间。使用 `eventType:"tie"` 或仅选 `fields:["timing"]` 时，`integrity.timing` 返回上升与下降沿各自的 TIE 统计和最大绝对误差所在的交越 `worst`。正值为晚到，负值为早到。`first`、`count` 指向交越附近的两个实测点。`crossingSample` 和 `referenceSample` 是插值交越与最近参考边界的帧内位置，均可能含小数。`limit` 和 `offset` 控制 `timing.events`，`timing.next` 指向下一页。按需传 `bins`（1…256）获取分箱趋势，空箱省略。无法建立参考时钟时省略 `timing` 并保留原因。

## 复用工作台的分析设置

在桌面用“打开”读取一份完整的射频 `.scope` 时，工作台会检查保存的通道、测量范围、时基和算法设置，恢复频谱仪、I/Q 或 VSA。零扫宽、瀑布图、I/Q 趋势或误差矢量视图会随快照恢复。若附有可行的 DDC 参数，只会填入编辑栏。切片、连续回放、历史切换和参数校验失败时不会自动套用快照建议。

在工作台完成分析后发布选区，或另存为 `.scope`。完整打开快照时，若分析所需的通道仍在，`scope_open` 会返回可选的 `analysis` 对象。把其 `name` 和 `arguments` 直接用于下一次 `tools/call` 即可。示例中桌面选择了 A0、25 kbit/s 的手动时钟与 TIE 趋势。

```json
{"name":"scope_integrity","arguments":{"frameId":"f1","channel":"A0","bitRateHz":25000,"maskWidthUI":0.4,"maskHeight":0.4,"eventType":"tie"}}
```

建议只描述当前帧的测量、直方图、XY、频谱、协议解码、单音分析、射频频谱、I/Q、数字下变频、调制分析、数字万用表、计频器、PWM 或完整性分析。服务重新绑定帧 ID，检查工具参数和通道，不自动调用。协议设置保留引脚、阈值、极性、速率和格式。Agent 可按需增减返回字段、分箱或事件页大小。未指定的自动测量参数会在已发布数据上重新估计。

手动发布的帧只包含选区。运行时共享的帧包含整个输入页，建议中的 `first`、`count` 标识原测量范围。分析尚未就绪、只发布了与分析无关的通道、另选快照的一部分或更改通道布局时，建议可能缺失。此时仍可自行选择工具，例如用 `scope_detect` 检查协议。旧快照可继续打开。

## 跨帧比较

同帧的两路信号可用 `scope_xy` 查看[李萨如图与相位](XY.md)。默认返回 32 × 32 格的摘要。显式指定 `side`（2 到 64）才返回密度数组及坐标轴范围。数组每行按 X 递增，底行在前，所有计数之和等于选区点数。两路满足同频正弦拟合条件时才有 `phaseDegrees`，正值表示 `other` 超前于 `channel`。

```json
{"name":"scope_xy","arguments":{"frameId":"f1","channel":"A0","other":"A1","side":16}}
```

保留两次 `scope_open` 的结果后，可在服务内比较并对差分波形继续分析。假设 f1 是基线，f2 是当前页。下例按位置配对 f2 的第 40 点与 f1 的第 20 点，再比较接下来的 512 点。最后一步使用第二次调用返回的实际 ID。

```jsonl
{"name":"scope_compare","arguments":{"frameId":"f2","channel":"A0","first":40,"count":512,"otherFrameId":"f1","other":"A0","otherFirst":20,"maxLag":32}}
{"name":"scope_math","arguments":{"frameId":"f2","channel":"A0","first":40,"count":512,"op":"subtract","otherFrameId":"f1","other":"A0","otherFirst":20}}
{"name":"scope_measure","arguments":{"frameId":"f3","fields":["mean","rms","peakToPeak"]}}
```

`otherFrameId` 默认使用当前帧，`otherFirst` 默认使用 `first`。输入须有相同单位、相同采样间隔且选区足够长。两者都无时基时只按点号比较。配对不会自动移动数据、插值或假定跨卡同步。返回两边的源点号便于核对，数学通道沿用第一帧的时间轴。相同点号未必对应同一物理时刻。

## 容量与兼容性

每帧缓存最近一次 `scope_rf`、`scope_iq` 或 `scope_vsa` 报告。保持输入与计算设置不变，只修改 `fields`、输出列或分页位置可以复用结果。频谱、瀑布图、零扫宽和符号数组共用 32 MiB 缓存预算。跨帧功率保持逐帧合并已有频谱，缺少缓存时只为主帧生成请求的瀑布图。清理这些可重算的数组不会使帧 ID 失效。`scope_ddc` 每次创建一个新的独立帧，后续分析请复用返回的 ID。

每个进程串行处理请求，最近使用的 8 帧和 1600 万标量为缓存上限，超出时淘汰最久未访问的帧并返回 `evicted`。单行请求上限 64 KiB，单次工具结果 JSON 上限 1 MiB。协议支持 2025-11-25、2025-06-18、2025-03-26、2024-11-05。前两个版本为大于 1024 字节的结果提供完整结构化对象和简短文本，其余版本返回完整紧凑 JSON 文本。业务错误设置 `isError`，不终止会话。

`.scope` 是单页无损快照，含来源、采样间隔、偏移、IEEE 754 双精度样点和 SHA-256。发布使用权限为 0600 的临时文件并原子替换。校验无法鉴别发布者身份。形如 `fixture` 或 `simulation` 的来源并非实卡测量。撤回共享后，已读入其他进程或另存的结果仍会存在。

执行 `bash ScopeDesk/test.sh` 和 `bash ScopeDesk/build.sh --mcp-only` 后可运行 `python3 ScopeDesk/Tests/mcp_session.py --large`。脚本以四路各 200 万点的模拟信号，测量建帧、筛选字段、FFT 翻页和局部读取的真实管道往返时间与字节数。该测试不测量实卡带宽。

已安装 Codex CLI 时，`python3 ScopeDesk/Tests/codex_config.py` 在临时主目录中用 `codex mcp get` 解析工作台生成的 TOML。测试客户端使用解析结果直接启动服务，核对工具与已知频率，不请求模型或修改现有配置。
