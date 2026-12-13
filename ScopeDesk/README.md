# ScopeDesk 示波器工作台

ScopeDesk 是独立的 macOS 示波器工作台，集成逻辑分析仪、频谱分析仪和矢量信号分析。桌面应用和本地 MCP 服务共用采集、索引与信号处理代码。默认使用四路模拟源，所有示例都能离线运行。

## 界面语言

点击主窗口右上角的地球图标，或按 ⌘, 打开“设置 → 界面语言”，选择“跟随系统”、English 或简体中文。界面和使用指南会立即更新，切换时保留采集、游标和分析设置。手动选择只保存在 ScopeDesk 内，再次启动仍然有效。

首次启动默认跟随系统。按 macOS 首选语言列表的顺序选取英语或中文。所有中文地区和文字变体都使用简体中文，未匹配时使用英文。系统提供的菜单和文件对话框由 macOS 控制。协议详情中的中文标签可悬停查看原始字段名，便于对照 MCP 结果。

## 从示例开始

| 想查看的信号 | 操作与预期读数 |
| --- | --- |
| 波形与相位 | 选择“示例 → 四路模拟源”，按 ⌘R 运行和停止，⌘U 自动设置。切到 XY，默认 A1 比 A0 超前约 60° |
| 频谱仪 | 选择“示例 → 射频与矢量 → 三载波与扫频”。1 MHz 谱线约为 3.98 dBm，左右邻道为 −20 和 −30 dBc。打开“零扫宽”，设置 350000…410000 Hz，查看扫频信号两次进入频带的时间 |
| I/Q | 选择“示例 → 射频与矢量 → I/Q · 调幅与调频”。打开“轨迹”，在包络、瞬时频率和相位之间切换，读出约 125 kHz 的平均频率 |
| 中频解调 | 选择“示例 → 射频与矢量 → 16-QAM · 1 MHz 中频”，点“DDC → VSA”。4 MS/s 实信号转成 1 MS/s 复基带。按 100 ksym/s 恢复星座，首帧频偏约 +420 Hz，RMS EVM 约 0.29% |
| 数字万用表 | 在“示例”打开电源纹波，切换直流均值和交流真有效值。点 REL 归零或按 HOLD 保持当前读数 |
| 频率计数器 | 在“示例”打开扫频，查看 1 ms 闸门下的频偏。点橙色异常定位超出 ±15 000 ppm 的窗口 |
| 音频测量 | 选择“示例 → 音频测试音 · 谐波与噪声”。A0 的 THD 约为 1.118%。点 H2 和 H3 核对 −40 和 −46 dBc 谱线 |
| 数字音频 | 选择“示例 → 数字音频 → TDM”，点“提取 PCM → 音频”。切换 PCM0…PCM3，基波依次为 750、1500、2250 和 3000 Hz。用“原始字”回查游标所在的数据字，或点“逻辑”返回原事件 |
| PWM | 选择“示例 → PWM 调制”，首帧有 80 个完整周期。点“设置 25%–75%”，勾选“仅异常”，点击周期回查时域 |
| 信号完整性 | 选择“示例 → NRZ 眼图与 TIE”，读取约 25 kbit/s 的眼图，切到 TIE 趋势定位最大偏差。掩模宽度调到 0.96 UI、高度调到 90% 可查看越界区间 |
| 协议 | 选择“示例 → 串行与车载 → CAN FD”，可看到两帧数据。点击“自动识别”复查协议、引脚和速率，选中事件查看字段、字节和校验 |
| Agent | 在 MCP 面板发布当前范围，复制配置到客户端。让 Agent 打开共享快照，复用 `analysis` 中的参数并仅读取异常附近的样点 |

菜单“帮助 → 当前视图帮助”可直接打开当前协议或测量的说明。使用指南支持按标题和正文搜索，并可复制命令和调用示例。

**当前实卡边界**　工作台可只读监看已安装 PXIeHost 的 FIFO 和 DMA 缓存，支持经校验的正常 ADC 记录和内部图样。监看每 0.5 秒读取一次已有缓存。实卡连续流尚未接通。在宿主和面板条件均满足、外部输入断开并由操作者在本机确认后，可采集一次 96 字 FIFO。硬件字流的 BNC 映射、时基、电压标定和跨卡同步尚未确认。MCP 不能触发板卡。

## 构建和启动

使用 Apple Silicon Mac、macOS 13 或更高版本、带 macOS SDK 的完整 Xcode 和 Python 3。构建脚本使用 Python 标准库检查翻译并打包，应用和独立服务运行时无需 Python。在仓库根目录执行下列命令。脚本默认使用 `/Applications/Xcode.app`，也可预设 `DEVELOPER_DIR`。

```sh
bash ScopeDesk/build.sh
open build/ScopeDesk/ScopeDesk.app
```

应用采用本地临时签名，目录内含 `Contents/MacOS/scopedesk-mcp`。脚本也输出独立的 `build/ScopeDesk/scopedesk-mcp`。只构建服务时运行 `bash ScopeDesk/build.sh --mcp-only`。构建不安装、激活或替换 PXIeHost 和系统扩展。

## 第一次测量

1. 启动后先看 A0 的模拟正弦波。默认采样率为 1 MS/s，每路 8192 点，A0 频率为 1 kHz，峰峰值约为 2 V。点“单次”取下一页，或按 ⌘R 连续运行和停止。刷新率控制画面更新速度。
2. 点通道名切换主通道，点眼睛图标控制显示。用“分轨 / 叠加”切换布局。双指缩放，拖动画面或下方总览平移。打开游标后拖动最近的游标，读取 Δt、倒数和幅值差。
3. 在“触发”中选择上升沿、下降沿或正负脉宽，设置阈值、迟滞、预触发、延迟和释抑。点“搜索触发”逐条浏览匹配记录。面板内的软件触发在已取得的数据上运行。
4. 把测量与导出范围切换到“记录”“时域视窗”或“游标间”。在“FFT”中横向拖动框选频带，查看带内有效值和最强频点。需要分段平均、双边频谱或功率读数时用“频谱仪”。“XY”显示同一帧的配对轨迹或密度，超过 32768 点自动显示完整选区的密度图。“分布”统计完整选区。
5. 在“分析”中可固定一条参考波形。固定 A0 后选择 A1，将参考比较的最大时移设为 250 点。默认模拟信号下，A0 比 A1 落后约 167 µs。还可将两路相减，单独分析和导出差值 M。
6. 按 ⌘O 打开本地文件，按 ⇧⌘R 单次读取。通过“导出”保存 CSV、无损快照、测量报告或 FFT 幅度。切换历史帧前先停止连续运行。录制使用独立目录，跟随模式只观察各刷新时刻的最新完整版本，可能跳过中间版本。

## 采集与分析

- [采集、输入格式与录制](Docs/Acquisition.md)支持模拟源、CSV、JSON、PXCAP、RAW、WAV、[SigMF](Docs/SigMF.md) 和无损快照。峰值检测保留每组极值和位置，平均采集合并 2…256 帧，Roll 滚动显示最近最多 200 万点。文件可逐页回放或跟随更新。
- [频谱仪](Docs/RFSpectrum.md)提供分段平均、跨页 HOLD、瀑布图、零扫宽、A/B 标记、RBW、功率谱密度、占用带宽和邻道功率比。只有单位为 V 且指定负载阻抗后才显示 dBm。请核实输入电压标定与实际负载。
- [数字下变频](Docs/DDC.md)对实中频或复基带进行混频、低通与抽取。[I/Q](Docs/IQ.md)可查看复平面轨迹、包络和相位。[VSA](Docs/VSA.md)对已知符号率的 BPSK、QPSK、8-PSK、16/64/256-QAM 进行定时和载波恢复，提供星座、误差矢量、EVM 与 MER。用判决点作为参考，不能由 EVM 推断比特正确性。
- [测量口径、滤波、相关与 FFT](Docs/Analysis.md)和 [XY 李萨如图](Docs/XY.md)介绍时域、频域和双通道比较的算法、适用条件与单位。
- [WAV 输入与导出](Docs/WaveAudio.md)支持 1…8 路 PCM 或浮点声道。导出当前测量范围的 Float64 WAV，浮点幅度超过满量程时保留原值。
- [音频单音分析](Docs/Audio.md)包括基波拟合、谐波表、THD、THD+N、SNR、SINAD、带内噪声与削顶提示。支持线性和对数频率轴，拖动放大频谱，按行标记并导出各次谐波。
- [数字万用表与频率计数器](Docs/Meters.md)支持 12 种万用表模式、10 种计频与定时模式、逐窗和逐帧趋势、限值、HOLD、REL 与完整读数 CSV。电流、电阻、通断和二极管测量使用已知的外部参数换算，软件不提供激励。
- [PWM 和信号完整性](Docs/SignalAnalysis.md)支持占空比、频率与脉宽趋势，10%–90% 边沿、压摆率、过冲、下冲、噪声、NRZ 眼图、TIE 和矩形掩模。可导出全部匹配周期、逐边沿 TIE 和越界区间。眼图供采样诊断使用，不能据此判定协议合规。[离线信号源](Docs/SignalDemo.md)可复现实验。
- [I²S、LJ、RJ 与 TDM](Docs/SerialAudio.md)支持采样沿、同步极性、时隙宽度与有效字长分开配置。四种长示例均含 1024 帧 48 kHz PCM。
- [FlexRay](Docs/FlexRay.md) 支持帧头与整帧 CRC。[MIL-STD-1553](Docs/MIL1553.md) 和 [ARINC 429](Docs/ARINC429.md) 可从单路三电平波形或正负两路标志解析消息及字字段。
- [逻辑分析仪](Docs/Logic.md)提供 29 种协议和高层解析模式，支持阈值与迟滞、候选排序、引脚设置、时间线、定位首错、字段查看和完整事件 CSV。多种协议共享相同电气信号时请核对候选与引脚。

| 场景 | 协议与解析模式 |
| --- | --- |
| 串口、车载与工业 | [UART、RS-232、LIN](Docs/Serial.md)、[CAN](Docs/CAN.md)、[ISO CAN FD](Docs/CANFD.md)、[FlexRay](Docs/FlexRay.md)、[Modbus RTU、DMX512](Docs/Industrial.md) |
| 航电 | [MIL-STD-1553](Docs/MIL1553.md)、[ARINC 429](Docs/ARINC429.md) |
| 外设与音频 | [I²C、SPI](Docs/Synchronous.md)、[1-Wire](Docs/Peripheral.md)、[I²S、LJ、RJ、TDM](Docs/SerialAudio.md)、[NEC、WS2812](Docs/PulseCodes.md) |
| USB 与供电 | [USB LS、USB FS](Docs/USB.md)、[USB-C PD](Docs/PowerDelivery.md) |
| 调试与追踪 | [SWD、JTAG](Docs/DebugPort.md)、[SWO](Docs/TracePort.md) |
| 存储与电源管理 | [SPI Flash](Docs/SPIFlash.md)、[I²C 寄存器、SMBus、PMBus](Docs/Management.md) |

## 让 Agent 获取数据

1. 在工作台选好通道与测量范围，切换到“MCP”，点“发布当前范围”。默认发布选区内的所有输入通道，隐藏曲线不影响发布。若启用了数学通道，可改为仅发布 M。
2. 复制 Codex TOML 或 JSON 启动配置，合并到所用客户端。默认复制的配置开启 `--shared`，读取本机最近一次发布的快照。手动选择界面语言后会附加 `--language en` 或 `--language zh-Hans`。没有启动参数时，独立服务只提供模拟源，默认跟随系统语言。专用文件目录和设备缓存分别需要 `--root`、`--cache`。
3. 可向 Agent 提出这样的任务：“使用 scopedesk 打开最近的共享快照。先比较 A0 和 A1 的频率与有效值，定位第一个上升沿，只返回该点附近 32 个样点。若没有已知时基，仅报告点号与原始单位。”

开启“下次运行时共享最新显示帧”后，服务可用 `ifChanged` 轮询发布版本。每个帧 ID 绑定不可变的一页。完整快照可带当前测量区和建议调用，详情见[复用工作台的分析设置](Docs/MCP.md#复用工作台的分析设置)。下面列出 24 个工具。

| 工具 | 适用任务 |
| --- | --- |
| `scope_list`、`scope_open`、`scope_close` | 发现来源，创建与释放不可变帧。轮询共享快照时可带 `ifChanged` |
| `scope_measure`、`scope_events` | 按需提取统计量、周期、脉宽、抖动及触发记录 |
| `scope_samples`、`scope_average` | 按屏幕分箱或固定宽度取极值，分页读原始点，按点平均 2…8 帧 |
| `scope_compare`、`scope_math` | 同帧或跨帧比较，生成可复用的数学通道 |
| `scope_spectrum`、`scope_histogram`、`scope_xy` | 返回谱峰、频带 RMS、FFT 分箱、幅度分布、XY 密度或相位 |
| `scope_detect`、`scope_decode` | 识别协议与引脚，返回解码参数，读取统计、首错位置及分页事件 |
| `scope_pcm`、`scope_audio` | 将指定音频时隙转为可复用的 PCM 帧，按需读取基波、谐波、THD、THD+N、SNR 和 SINAD |
| `scope_rf`、`scope_ddc` | 按需读取功率、频点、零扫宽时间段与瀑布图切片，或把选中的频带转成可复用的 I/Q 帧 |
| `scope_iq`、`scope_vsa` | 读取包络、相位、频偏与 EVM 摘要，再按列分页获取样点、判决、理想符号和误差 |
| `scope_dmm`、`scope_counter` | 读取末窗、统计与趋势，设置量程、偏差或第二通道，按页取指定列并回查原始样点 |
| `scope_pwm`、`scope_integrity` | 读取周期限值、抖动、眼图和掩模统计，按需提取趋势、异常周期、TIE 或越界区间 |

[完整 MCP 配置、调用示例和容量限制](Docs/MCP.md)。共享使用本机 stdio，无需监听网络端口。撤回共享会删除已发布的本地快照，已被客户端读取的数据仍可能保留。

## 验证

下列测试只使用合成输入、临时文件、模拟宿主和工作区内可选的历史报告。运行时不访问实卡。

```sh
bash ScopeDesk/test.sh
build/ScopeDesk/test-Analysis --large
build/ScopeDesk/test-Multimeter --large
build/ScopeDesk/test-FrequencyCounter --large
build/ScopeDesk/test-LogicAnalysis --large
build/ScopeDesk/test-FlexRay --extended
build/ScopeDesk/test-MIL1553 --large
build/ScopeDesk/test-WaveAudio --large
build/ScopeDesk/test-Audio --large
build/ScopeDesk/test-IQ --large
build/ScopeDesk/test-RFSpectrum --large
build/ScopeDesk/test-DDC --large
build/ScopeDesk/test-SigMF --large
build/ScopeDesk/test-VSA --large
build/ScopeDesk/test-VSA --sweep
python3 ScopeDesk/Tests/rf_session.py --large
python3 ScopeDesk/Tests/rf_reference.py
python3 ScopeDesk/Tests/manual_examples.py
build/ScopeDesk/test-PWM --large
build/ScopeDesk/test-Integrity --large
build/ScopeDesk/test-SignalExport --large
python3 ScopeDesk/Tests/audio_reference.py --matrix
python3 ScopeDesk/Tests/mcp_session.py --large
```

第一条包含工作台与独立 MCP 进程的往返测试。它会对照触发和游标区间、原始样点、数学通道、每个 FFT 频点、全部协议示例事件、四种音频总线提取的 PCM、WAV、谐波、万用表和计频器的逐窗读数、PWM 周期、眼图掩模、逐边沿 TIE 和快照建议调用。可单独执行 `python3 ScopeDesk/Tests/roundtrip.py` 复测已构建的服务。各项 `--large` 用例覆盖 200 万点的处理和导出，最后一条还输出实际 stdio 响应大小与耗时。

射频测试用独立生成的 SigMF 和直接 DFT 对照混频、抽取、谱线与邻道。`--sweep` 覆盖六种调制的 720 组信号。桌面往返测试逐点对照频谱和瀑布图、逐段核对零扫宽功率，并把 I/Q、VSA 与源位置导出后同 MCP 结果比对。`manual_examples.py` 在无设备、无文件访问参数的独立会话中复测全部 24 个工具的手册示例。

`--matrix` 用独立生成的波形核对 80 种数字音频配置。它轮换字长、采样沿、同步极性、槽宽、采样率和时隙顺序，并从首帧中间截取波形，验证 PCM 到原始数据字的定位。

若本机安装了 Codex CLI，可另运行 `python3 ScopeDesk/Tests/codex_config.py` 验证启动配置。`bash ScopeDesk/Tests/render.sh` 用 AppKit 离屏生成界面预览，英文、中文与切换测试结果分别保存在 `build/ScopeDesk/screens/` 下的 `en/`、`zh-Hans/` 和 `switch/`。独立服务的双语数据一致性可用 `python3 ScopeDesk/Tests/language_session.py` 复测。

## 代码位置

- `App/` 包含 SwiftUI 窗口、采集控制、参考波形、历史与导出。仅本机应用编译手动单次采集路径。
- `Acquisition/` 处理模拟、文件和宿主缓存。`Core/` 提供帧索引、触发搜索与原子快照。`Analysis/` 使用 Accelerate 执行 FFT 和长序列相关。
- `RF/` 提供频谱测量、DDC 设计与滤波、I/Q 统计、符号同步、误差测量与射频测试信号。
- `Logic/` 完成电平数字化、协议检测、逐帧解码和高层事务拼接。协议说明和已知限制随应用内置在 `Docs/` 中。
- `Protocol/` 处理 MCP stdio 会话。`Server/` 管理参数校验、文件范围、帧缓存与工具调用。
- `Localization/` 管理语言偏好解析和翻译表。源码和注释使用英文，简体中文文案放在 `Localization/zh-Hans.lproj/`。中英文指南分别来自本文件和 `Docs/`，以及 `Manual/en/`。
- 工程复用仓库根目录的 `Scope.swift`、`Acquisition.swift`、`Waveform.swift`、`CaptureQueue.swift` 和 `CaptureArchive.swift`。工作台可独立构建，不依赖 DriverKit 构建产物。
