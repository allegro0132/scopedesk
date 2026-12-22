# NI SD200 · Mac 直连 PXIe-8379 和双 PXIe-5160

[ScopeDesk 实卡入门](docs/scopedesk-devices.md)　Mac 直连、设备自动发现、图形化接口设置、分段采集和历史回放。

在 Apple Silicon Mac 上，签名的 PXIeHost 内置 ScopeDesk，直接调用 DriverKit 驱动。两张 PXIe-5160 分别位于 PXIe-8379 下游端口 2 和 3，记为 A、B。每卡有两个模拟输入，[能力表](docs/inventory.md#如何解读)报告两组 1,024 MiB 存储器。初始化、采集、DMA 和回放都在本机完成。运行时无需另一台主机。

## 代码目录

| 目录 | 内容 |
| --- | --- |
| [Driver](Driver/) | DriverKit 扩展和 IIG 接口，按 Topaz、Tomic、DMA 和触发功能分目录 |
| [Shared](Shared/) | 宿主与 ScopeDesk 共用的采集和波形模型，跨语言接口在 [Headers](Shared/Headers/) |
| [Host](Host/) | PXIeHost 入口、设备通信、模拟前端、DMA、触发、录制回放和界面 |
| [ScopeDesk](ScopeDesk/) | 桌面应用、原生集成、分析、协议服务及其测试 |
| [tests](tests/) | 驱动和宿主的 C++、Swift、Python 测试及夹具 |
| [tools](tools/) | 设备检查、数据验证和离线分析工具 |
| [docs](docs/) | 设计记录、验证报告和回放数据 |

从仓库根目录运行 `bash build.sh` 构建项目，运行 `bash test.sh` 执行默认离线测试。单独运行 Python 测试可用 `python3 -m unittest discover -s tests`。

## 在 Mac 上使用

当前版本用于**断开外部信号的机内验证**。先按下列步骤确认当前绑定，再查看[各模式的实卡进展](#两种采集模式)、[已验证的回放包](#已能直接查看的双卡数据)或[版本记录](#近期版本与验证记录)。编译出的新功能要等对应版本的签名宿主和扩展均已启用，才能操作板卡。

1. 打开个人「应用程序」里的 `ScopeDesk.app` [直连入口](docs/native-desk.md#访达里的直连入口)，或直接打开 `/Applications/PXIeHost.app`。ScopeDesk 会自动发现机箱并核对双卡的签名宿主访问权限。点左上角「设备」或「SD200」可进入[机箱布局和图形配置](ScopeDesk/Docs/Acquisition.md#自动搜索与设备配置)。确认显示「DriverKit 直连」。[两种启动方式](docs/native-desk.md#两种启动方式)说明了内置版和独立版的差异。
2. 确认两张卡的端口、驱动版本和状态。当前实卡流程按**外部线缆全部断开**验证。保持 BNC、探头、PFI、外部时钟和触发线断开。按面板提示依次准备 A、B，核对 FPGA、两份校准表、ADC 读回及前端响应，再选择本次采集。
3. 先选模式和输入，再选记录数或时长。等待页回传、停机和文件复核结束。遇到失败请保存第一次报告。驱动会锁定异常绑定。更换绑定可能需要 macOS 确认。
4. 回放已有文件不需要硬件。保留整个录制目录及相邻 JSON。双卡连续流从 `AB.pxduo` 打开，单卡连续流从 `A.pxstream` 或 `B.pxstream` 打开。全速分段文件可从触发列表跳转到各段。时域图上方可直接选段、切卡、翻页和返回参考位置。先看原始码，记录支持时可切到「按输入配对」或「估算毫伏」。

只读查看当前状态可运行

```sh
host=/Applications/PXIeHost.app/Contents/MacOS/PXIeHost
"$host" status
"$host" desk-check
# 读取过校准表后，复核本次绑定中已有的缓存
"$host" desk-check --cache
```

`status` 的 `acquisitionSupported` 和 `pxie.py` 的 `acquisition_supported` 保持为 `false`。这两个清点接口不判断某一次采集能否运行。核对直连请看 [ScopeDesk 宿主和板卡状态](docs/native-desk.md#核对当前绑定)。可用模式还取决于本次绑定已执行的操作、校准表、各卡的复原状态和剩余录制资源。

## 两种采集模式

| 模式 | 本机实测 | 回放与核验 |
| --- | --- | --- |
| 全速有限记录和 DMA | 单卡一次武装，板上分段，先完成记录再回传。v182 中 A 4 段、B 8 段。v219 [两卡各完成 16 段](docs/manual.md#v219-双卡各十六段实录)。每段 2,639,936 组。两卡独立使用卡内参考 | [v182 会话](docs/v182-session.json) · [v219 会话](docs/v219-session.json) · `.pxmanual` |
| 全速模拟比较器自测 | 两卡各完成四段。A1 上升 +40 mV、B0 下降 −40 mV。机内阶跃与校准表预测值的差小于 1 个 ADC 码。外部电压待验 | [v240 实测](docs/analog.md#v240-非零门限的四段实测) · [v190 会话](docs/v190-session.json) · `.pxburst` |
| 断线时等待输入边沿 | 两卡各武装 16 段。A0 上升 +101 mV、B1 下降 −86 mV，分别在 40.488 和 40.065 ms 无沿退出，无波形 DMA | [v224 门限与通路](docs/native-desk.md#v224-实卡断线检查) · [v196 会话](docs/v196-session.json) · [边沿接收](docs/depth.md#单卡十六段硬件边沿) |
| 共用硬件边沿 | A 的机内偏置阶跃产生模拟比较器参考，经背板送到 B，双卡各保存两段。参考间隔相同，采样相位未校验 | [双卡异量程](docs/paired.md#v132-双卡不同量程实测) · [v132 会话](docs/v132-session.json) · `.pxjoint` |
| 双卡等待同一输入边沿 | A0 上升沿、B 接收，断线时两卡退出且无波形 DMA | [v192 会话](docs/v192-session.json) · [共用输入](docs/joint-input.md) |
| 单卡降速连续流 | 每张卡独立录制 180 秒。一次武装，跨过 256 MiB 槽尾五次，每卡 180,000,000 组，重叠校验通过 | [五次跨界](docs/stream.md#v186-单卡五次跨界实测) · [v186 会话](docs/v186-session.json) · `.pxstream` |
| 常规双输入流 | 分频 500、2,500、5,000、12,500，每卡每档 4 轮，合计 464,240,640 个码 | [v228 实测](docs/stream.md#v228-四档双输入实测) · [逐码核对](docs/v228-stream-fetch-ni.json) |
| 低速双输入时钟 | 分频 2,500、5,000、12,500 分别录制 6、9、15 秒。每卡每档 4 轮，共 216,145,920 个码 | [v220 偏置和时钟](docs/stream.md#v220-双卡三档实测) · [NI 读取器复核](docs/v220-stream-fetch-ni.json) |
| 双卡降速连续流 | 两卡同时采集，轮流 DMA，分频 6250，20 秒，每卡 1,042 窗。两份游标和时基独立 | [并行录制](docs/duo.md#v179-双卡-20-秒实测) · [v179 会话](docs/v179-session.json) · `.pxduo` |

[连续流选档](docs/stream.md)给出各档的时长、窗口和停止规则。[板上分段与读取边界](docs/depth.md#ni-分段内存分配与-mac-的读取边界)说明了为什么当前单卡全速分段使用 512 MiB 的总范围。单次采集有时间与容量上限。分频后保留 DMA 的四列，每组 8 字节。全速与降速时列的含义不同，不能简单地把四列当成四个 BNC 输入。

## 本机结果

- [模拟前端](docs/native-desk.md#在-scopedesk-准备四路模拟前端)支持分路量程、带宽、偏置、耦合与端接设置。具体组合受表项、模式和已核验条件限制。驱动先检查能力目录的 CRC，再逐卡读取 28,672 字节[校准表](docs/calibration.md)，核对六个分区的校验和、ADC 调整值和数字读回。宿主只保留两段数值表并计算 SHA-256。表算毫伏用于检查机内响应，外部电压准确度待核。
- [硬件边沿](docs/input.md)由板上比较器判断。固定偏置的断线等待已测试 4 段上升沿和 8 段下降沿，均按期停止且未开启 DMA，详见 [v177](docs/input.md#v177-四段与八段断线等待)。[v190 四段机内实测](docs/analog.md#v190-四段机内模拟边沿实测)中，A0 上升沿和 B1 下降沿各一次武装完成 4 段，均已回传 212 页波形。两次独立采集，触发源为内部偏置阶跃。[v192 双卡断线等待](docs/joint-input.md#v192-双卡断线等待实测)验证了 A0 模拟上升沿与 B 卡背板接收的联合武装和无沿到期。
- [全速记录](docs/manual.md#v133-四轮独立偏置实测)的 L0/L1 跟随输入 0，L2/L3 跟随输入 1。分频 [500 的 5 秒新时序](docs/stream.md#v191-分频-500-的两路实测)、[750](docs/stream.md#v189-四轮确认分频-750-的双输入)、[1250](docs/front-stream.md#v176-混合端接的流式输入识别) 和 [6250](docs/front-stream.md#分频-6250-的两路响应) 的两个输入对应 L0/L2 和 L1/L3。带完整时钟切换及恢复回执的 [6、9、15 秒档](docs/stream.md#v220-双卡三档实测)和 [v228 的 1、8、16、40 秒档](docs/stream.md#v228-四档双输入实测)也验证了同样的分组。[用 NI 原厂读取器复算](docs/clock.md#降采样后用-ni-读取器复算两路输入)发现，普通时钟下分频 500、2500、5000、12500 实录的四列都只跟随输入 0。缺失的输入 1 无法从这些文件恢复。[时基与列次序](docs/clock.md)分开记录了原厂算法和实卡证据。
- [接口与 FPGA](docs/fpga.md)、[时钟和 ADC 对齐](docs/tomic.md)、[DMA](docs/dma.md)及[早期会话](docs/sessions.md)可按版本复查。项目通过在本机离线分析 Linux NI-SCOPE 的设备专家、驱动及固件来复核设置，实卡运行使用 Mac 原生代码。

## 已能直接查看的双卡数据

本机 `build` 目录中的实测包可解压后用 ScopeDesk 打开。存档和固件不随纯源码发布。原始 ADC 码保持不变，另附校验结果。

| 本机回放包 | 入口 | 建议检查 |
| --- | --- | --- |
| `SD200-Mac-279-4x20s.zip` | 解压后打开顶层 `AB-series.json`，也可按轮打开 `Run-1` 至 `Run-4` 中的 `AB.pxduo` | 四轮独立双卡录制、换卡与换轮保留页码、检查 128,040,960 个 ADC 码 |
| `SD200-Mac-278-Pulse20s.zip` | `Recording/AB.pxduo` | A 发一次 PXI_Trig0 启动脉冲，核对两卡写游标、记录与 DMA 时序 |
| `SD200-Mac-277-AB16.zip` | ⇧⌘O 选中四份 `.pxjoint` | 四次各四段全速硬件边沿共触发。两卡均保留 16 段 |
| `SD200-v240-steps.zip` | `SD200-v240-steps/v240-A.pxburst` 和 `v240-B.pxburst` | 各四段全速机内边沿、逐段参考计数、ADC 读数与校准表估算之差 |
| `SD200-v237-monitor.zip` | `round-01/A.pxstream` 与 `B.pxstream` 起 | 分别查看两卡 1、8、16、40 秒的连续流及最后一窗预览回执 |
| `SD200-v228-stream.zip` | `round-01/A.pxstream` 起 | 16 轮双卡录制、各自前端、全段毫伏估计和偏置对照 |
| `SD200-v220-stream.zip` | `round-01/A.pxstream` 起 | 12 轮双卡原始码、时钟和校准表回执，v226 回放可查看表算毫伏 |
| `SD200-v219-manual.zip` | `v219-A.pxmanual`、`v219-B.pxmanual` | 每卡 16 段全速记录、分段参考计数 CSV 和 NI 读取布局核对 |
| `SD200-v191-stream.zip` | `round-1/A.pxstream` 起 | 分频 500 的 5 秒双输入实测，四轮偏置与 NI 复算 |
| `SD200-v190-burst.zip` | `v190-A.pxburst`、`v190-B.pxburst` | 板上模拟比较器，独立武装各 4 段和细分时间 |
| `SD200-v197-manual.zip` | `v197-A.pxmanual` | A 卡 16 段、参考计数与校准表估算，[B 卡仅有停止报告](docs/manual.md#v197-直连实测) |
| `SD200-v182-manual.zip` | `v182-A.pxmanual`、`v182-B.pxmanual` | 4 段和 8 段，触发间隔、锚点与接缝 |
| `SD200-v132-joint.zip` | `v132-AB.pxjoint` | A、B 共用硬件参考 |
| `SD200-v186-stream.zip` | `A.pxstream`、`B.pxstream` | 各 180 秒、五次回绕及校准表估算 |
| `SD200-v184-stream.zip` | `A.pxstream`、`B.pxstream` | 跨槽尾连续性与 Mac 计时 |
| `SD200-v179-duo.zip` | `AB.pxduo` | 双卡交替 DMA |
| `SD200-v189-stream.zip` | `round-1/A.pxstream` 起 | 分频 750 的四轮双输入实测与表算毫伏 |
| `SD200-v189-baseline.zip` | `A.pxstream`、`B.pxstream` | 分频 750 的[第一轮双卡断线基线](docs/stream.md#v189-分频-750-的第一轮双卡基线) |
| `SD200-v176-stream.zip` | `round-1/A.pxstream` 起 | 两种输入端接、四轮偏置对照 |

[开发记录与旧版文件](docs/sessions.md)包含早期数据、旧命令及离线传输预算。当前的直连使用方法见 [ScopeDesk 手册](ScopeDesk/Docs/Acquisition.md)和[签名宿主说明](docs/native-desk.md)。

## 使用已安装的面板

打开 `/Applications/PXIeHost.app`。硬件页显示两卡路由、接口能力、配置时验签和最近一次观察。刷新从 IORegistry 读取驱动快照，不发起硬件操作。加载波形后可查看通道、缩放、定位样点、重新触发、查看测量值并导出选中记录。

```sh
scope=/Applications/PXIeHost.app/Contents/MacOS/PXIeHost
"$scope" status --require-alignment
"$scope" dma-map A
"$scope" dma-map B
"$scope" fifo A pattern A-pattern.csv
"$scope" fifo B pattern B-pattern.csv
python3 tools/adc_records.py A-pattern.csv B-pattern.csv
"$scope" example > settings.json
"$scope" plan settings.json
"$scope" example finite > burst.json
"$scope" example continuous > stream.json
"$scope" preflight burst.json
"$scope" preflight stream.json
"$scope" preflight settings.json
python3 pxie.py --require-alignment
```

`fifo` 读取当前绑定的缓存。导出时保留全 32 位原始字，拒绝覆盖同名文件。面板中进入“接口诊断”，可在任一卡选择“查看测试图样”或“查看原始记录”，按全部字或步长 4 的支路查看。仅对应操作通过后才会出现缓存。换绑后缓存不继承。此前的正常记录保存在 [docs/v13](docs/v13) 和 [docs/v14](docs/v14)。通过偏置与普通记录门槛后，确认两卡外部线缆均断开才可手动“单次采集”，一帧会替换该卡的上一个正常模式缓存。每次绑定每卡最多 64 帧，故障后停止。

`plan` 离线检查阻抗、交直流耦合、量程和偏置、带宽、采样率、触发及有限记录预算。`preflight` 结合当前接口检查映射和带宽上限。候选时基基于 [NI PXIe-5160 规格](https://www.ni.com/docs/en-US/bundle/pxie-5160-specs/page/specs.html)中的板载时钟档位。离线规划上限为 2 GiB，在线预检另列每卡声明容量和预算符合情况。两张卡需要共用时钟和触发才能给四个输入建立统一的时间轴。

Python 也支持 `--check`、`--require-probe` 、`--require-capabilities` 和 `--watch`。单次自检退出码 0 表示所选检查通过，1 为读取异常，2 为枚举或资源异常，3 为探测未通过，4 为传输能力检查未通过，7 为未取得有效的板上能力表，8 为未通过双卡对齐检查。能力通过并不保证 FPGA 已完成加载。另看 `fpgaSignaturesOK` 和 `fpgaByCard`。

开发客户端的 `fpga-query A`、`fpga-query B` 仅检查授权连接和一次性状态。`fpga-recheck A`、`fpga-recheck B` 会短暂启用 PCI 内存空间，读完成状态，再按条件读 Ohio，随后恢复 PCI 命令。只在确认目标和授权的情况下复核。初次启动或更换扩展后不自动执行配置、能力表读取、启动或对齐。已执行的操作由宿主和驱动分别记录。

## 探头补偿方波分析

保持线缆断开。可运行 `python3 -B tools/probe_response.py docs/v81-stream/v81-session.json`，也可传入一个 `.pxstream` 文件。工具检查每列原始码是否符合标称 1 kHz 方波，给出周期、占空比和拒绝原因。它仅读文件，不打开 PFI。[分析规则和 NI 原驱动的离线核对](docs/probe.md)。

## 文件波形

```sh
"$scope" analyze waveform.csv
"$scope" analyze waveform.csv settings.json
"$scope" export waveform.csv record.csv settings.json 1
"$scope" window-info docs/v46-session.json A1
"$scope" window-export docs/v46-session.json B2.csv B2
"$scope" archive-info run.pxcap 2
"$scope" archive-raw run.pxcap codes.csv 2 0 4096
"$scope" archive-export run.pxcap volts.csv 2 0 4096
```

- 在 PXIeHost 点“打开波形”，可直接选择 [v37 正常 ADC](docs/v37-session.json)、[v39 偏置响应](docs/v39-session.json) 或 [v42 内部图样](docs/v42-session.json) 及对应的 `.raw` 文件。报告和原始文件须在同一目录。程序核对 SHA-256，按卡和段切换，按字序号分组显示，导出保留原始位置。
- 打开 `.pxcap` 时，面板按记录与页导航，显示采样率、来源和双卡校正后的时间戳差。无标定系数时使用原始码值和标准差，导出当前页的样点序号。测试数据有单独标识。
- UTF-8 CSV 首行形如 `time_s,A0,A1,B0,B1`。列可取子集，时间用秒，电压用伏。要求时间严格递增、等间隔，至少两个样点。
- 对带转换系数的 Binary16 数据，可导入 `{"startS":0,"intervalS":8e-9,"channels":{"A0":{"gain":0.001,"offset":0,"codes":[-1,0,1]}}}` 形式的 JSON。实际电压按 `code × gain + offset` 换算。系数应来自原始采集，示例数值仅说明格式。此格式不接收未经解包的 PCI 数据。
- 每通道上限 200 万点，CSV 最多 128 MiB，JSON 最多 32 MiB。分析默认使用全文件，指定设置后仅分析启用通道。文件触发支持立即、边沿、迟滞、预触发、延迟和释抑。外部数字和软件触发只能预检。使用文件实际时间间隔，不会按规划的采样率重采样。
- 记录编号从 1 起，触发导出以原触发事件为零时刻。命令行导出拒绝覆盖已有文件。

## 构建与测试

使用完整 Xcode、macOS 和 DriverKit SDK、Python 3。在独立的干净检出中运行，避免覆盖现有开发包。

```sh
bash test.sh
bash build.sh
build/PXIeHost plan
```

[内置 ScopeDesk 的双卡 DMA 构建](docs/native-desk.md#构建与检查)需要同一台 Mac 上的已核验板卡和固件。默认构建只探测 PCI 配置和资源，未编入主 FPGA 映像或客户端。可只编译宿主 `bash build_host.sh`。`bash build.sh --host-only` 仅刷新已有未签名包的宿主程序，不重新生成扩展。`bash test.sh --sanitize --ni --live` 额外检查 C++ 地址和未定义行为、原厂软件包及本机 IORegistry 快照。测试不会加载固件、连接用户客户端或变更系统扩展。

签名使用同一团队的 macOS 开发描述文件。宿主需有系统扩展安装权限，扩展需有 DriverKit 和 [PCI transport](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.driverkit.transport.pci) 权限。启用开发客户端的版本还要求匹配的开发权限，驱动对每次调用核对宿主完整签名标识、团队和权限。已对两张卡分别用 `tests/deny_client.c` 验证未授权程序被拒绝。

```sh
HOST_ID=com.allegro.pxiehost bash build.sh
python3 sign.py "Apple Development 签名身份" Host.provisionprofile Probe.provisionprofile
```

`sign.py` 生成独立签名副本并验证。已安装扩展时，主机更新可用 `--keep-probe-from /Applications/PXIeHost.app` 校验并保留相同签名的扩展。系统扩展的 `activate` 和 `deactivate` 会影响硬件绑定，可能要求本机确认。常规文件分析、测试和复核均无需重新激活。厂商包、固件、描述文件和签名产物不随源码分发。

## 仍需验证

对外部信号的 BNC 映射、量程和偏置准确度、端接、带宽、触发电平、实际采样时基与跨卡采样相位，尚需独立信号和仪器核验。当前未开放 PFI 输出。已有 SMB 转 BNC 线不代表输入端接与驱动能力已经匹配。实卡样本与模拟测试的适用范围分别记录。此前曾观察到 8379 红灯与机箱循环重启，原因未确定。供电不稳定时请停止实验并请设备维护人员检查。

## 近期版本与验证记录

v280 已在这台 Mac 上核对[自动连接、端口映射和签名窗口](docs/scopedesk-devices.md#v280-自动连接实测)。设备页提供「双卡记录」（⌥⌘O），按设备类型显示控制器、模拟输入及触发配置。查看[录制时的前端设置](ScopeDesk/Docs/Acquisition.md#本机双卡记录和四路草稿)后，可手动调入四路量程与滤波草稿。驱动单独报告两卡是否还可续采。[连续流时长菜单](docs/scopedesk-devices.md#选择连续流时长)在一次计算内复用已核对的状态。选择单卡时，本机离线计算中位耗时从 34.67 ms 降到 1.54 ms。

v279 同一绑定内完成[独立启动的四轮双卡连续流](docs/duo.md#v279-双卡独立启动四轮实录)。v278 验证[双卡共同启动脉冲](docs/duo.md#v278-实卡共同脉冲连续流)。v277 完成[四轮全速分段](docs/paired.md#v277-四轮双卡实录)。外部通道对应关系与板间采样相位仍待实测。

ScopeDesk [自动搜索机箱与连接驱动](docs/native-desk.md)后会区分 PXIe-8379 控制器、双路 5160 和仅能查看的模块。点 8379 可看[交换芯片和各端口的绑定状态](docs/native-desk.md#8379-交换芯片与端口)，再点通道进入设置。可在同一页点选四路量程与带宽。驱动版本不符时可以在本机保存输入预设，或在当前窗口暂存一份分段或连续流规划。内置版将原有初始化和模拟准备合并为可选的七步操作。双卡的耦合、端接和偏置可以按本次采集分别编辑。搜索、握手和编辑本身不启动采集。新界面通过离线回归，下面各项的实卡版本仍按各自记录。

[设备页操作指南](docs/scopedesk-devices.md)列出按型号选择输入、查看控制器端口、全速分段和连续录制的方法。点击采集卡名能返回该卡上次选中的模拟输入。[v276 实卡核验](docs/paired.md#双卡四段的波形回传)记录了第一轮完整数据和第二轮中止的位置。ScopeDesk 可从停机界面查看之前核验通过的录制。

v274 在两张实卡上用[机内阶跃完成四段共触发](docs/paired.md#v274-双卡四段实测)。四个参考组成的六个计数间隔逐对相等。共读出 84,477,952 个 ADC 码。可以从[设备页打开本轮录制](docs/native-desk.md#从设备页回到双卡记录)。板间采样相位和外部电压精度仍待测量。

v274 在 ScopeDesk 支持[导出全速分段数组](docs/native-desk.md#导出全速分段数组)。每卡一个 NPY 文件，保留分段、硬件参考和可用的估计系数。已逐码核对 48 份实录的 160 段。还修正了单卡 B 偏置回程模拟数据的标记。 两种应用包已声明 11 种 [SD200 录制格式](docs/native-desk.md#从访达回放-sd200-录制)。 [TRIG 接口预览](docs/native-desk.md#trig-接口预览)可按每卡校准表比较触发码、重武装码和相邻电平，外部触发尚待实测。

v273 的[分段记录保存区间](docs/native-desk.md#分段记录保存区间)可以跳转到各段的硬件参考点。ScopeDesk 和 `record-windows` 分卡列出覆盖范围与段间空白。已经独立核对 28 份实录和 2 份模拟档案。

v272 在[双卡共触发中选择等待时间](docs/joint-input.md#双卡共触发的等待上限)。A 依据校准表设置比较器，B 接收背板参考。可单次等待 40、100 或 200 ms。长等待仅完成模拟验证。

v271 在 [ScopeDesk 识别全速模拟记录](docs/native-desk.md#全速记录的来源标记)。回放、触发列表和面板 CSV 现在可保留模拟标记。新增 `record-origin` 命令和七帧前端复算。

v270 扩展[单卡多段触发释抑](docs/input.md#长等待下的硬件释抑)。选择 200 ms 等待后，16 段可选 2.5、5 或 10 ms，8 段可选至 20 ms。已通过离线验证。

v269 单卡硬件边沿可选[100 或 200 ms 等待](docs/input.md#单次武装的等待上限)。仍由模拟比较器触发。已用跨回绕的模拟数据复核，实卡时序待验证。

v268 新增[分频 500 的大窗口验证](docs/dma.md#分频-500-的大窗口)。1 秒档从 652 次读取减至 326 次，保留同样的样本数。已通过离线验证，实卡持续吞吐量仍待测。

v267 扩展[单卡整组保存后的手动续采](docs/input.md#整组保存后的手动续采)。1、2、4、8、16 段均可在同一绑定内按原配置逐次采集，最多四组。超时即结束，已通过模拟测试。

v266 缩短 [ScopeDesk 全速记录翻页](docs/native-desk.md#全速记录翻页)的等待。打开文件时完整核验，浏览时复用已验证的 ADC 数据，整组导出与列序审计在前后各复核一次物理记录。

v265 支持[固定偏置下两卡各等 8 或 16 个边沿](docs/joint-input.md#八段和十六段固定偏置共触发)。A 用校准表设比较器，B 监听背板参考。无沿或收不满时不回传波形。两种新段数均已通过离线验证。

v264 将[双卡机内共触发](docs/paired.md#双卡八段和十六段共触发)扩展到每卡 8 或 16 段。ScopeDesk 可选择 A 的比较器并逐段查看两卡八列 ADC 码，B 接收背板参考。新段数已通过离线验证。

v263 在 ScopeDesk 直连采集时[逐段预览全速记录](docs/native-desk.md#全速记录逐段预览)，同时显示 DMA 页进度和硬件参考点。实卡档案已离线重放，尚未验证新界面实机回传。

v262 的[外校和自校记录](docs/calibration.md#外校和自校记录)将日期、次数、校准时板卡温度和本卡的数值表关联。ScopeDesk 从签名驱动缓存读取，不增加 EEPROM 操作。

v261 的[连续流整段概览](docs/stream.md#连续流的整段概览)可以按输入跳转到最低值、最高值、峰峰值最大、触及码限或跨越缓冲区边界的页面。已用 38 份实录逐页核对。

v260 可以[一次导出整段连续流](docs/stream.md#整段双输入数组)。ScopeDesk 按卡保存双输入 NPY 数组、触发来源和可用的校准系数。已用两卡 180 秒录制逐码核对全部十次回绕。

v259 可在武装前查看[门限在 ADC 轴上的位置](docs/native-desk.md#门限在-adc-轴上的位置)。两卡各按自己的校准表和偏置换算，ScopeDesk 同时标出触发与重新武装电平。

v258 为[直连预览](docs/stream.md#在直连预览中查看两路输入)增加按输入显示的包络和电平。时钟证据不符就退回原始四列。

v257 在 ScopeDesk 增加[降采样流的双输入逐码回放](docs/clock.md#降采样流的双输入逐码回放)，保留原始四列、每路全部样点和对应的校准表估算值。

v256 给[双卡四段共触发](docs/paired.md#选择四段共触发的发送端)增加 A0、A1 的边沿方向和 17 个请求门限，ScopeDesk 按文件中的实际设置回放。

v255 的[硬件门限比较](docs/native-desk.md#比较硬件门限)在同一组前端设置下列出触发码相同、重新武装码可能不同的设定值。读回两卡 v229 的八次断线等待，预览与实际下发的比较器码逐次相符。

v254 的[多段自测](docs/analog.md#多段自测的量程和带宽)按每卡实测校准表计算十档量程、三档带宽下的 4、8、16 段触发。ScopeDesk 会标明哪些门限请求对应相同的 DAC 码。新增组合已在虚拟总线上复核。

v253 将[七帧前端自检接入连续流回放](docs/front-stream.md#在连续流中查看七帧前端自检)，双卡清单要求两份前端证据同时通过。

v252 在首轮单卡 1 秒居中档试用[同一轮内复用 DMA 对象](docs/dma.md#同一轮内复用-dma-对象)。逐窗更新设备地址并检查停机，性能待实测。

v251 增加[连续流回传计时](docs/stream.md#逐窗回传计时)。ScopeDesk 和 `stream-budget` 分开显示有效回传速率、写指针超前量与剩余时限，可回放单卡和双卡记录。

v250 在[短记录中显示门限交点](docs/analog.md#短记录的门限交点)，保留硬件参考线和原始四列数据。ScopeDesk 和命令行可直接复核已保存的记录。

v249 支持[短记录的模拟边沿选择](docs/analog.md#短记录的模拟边沿选择)。ScopeDesk、签名宿主和驱动按同一张卡的表核对两只门限 DAC。

v248 在 ScopeDesk 区分[输入边沿参考触发和实验性模拟启动](docs/native-desk.md#输入边沿和采集启动)。签名宿主提供当前两卡的只读路径清单。

v247 在 [ScopeDesk 历史波形页](docs/calibration.md#回放文件自带的前端检查)显示记录内的前端自检。双卡记录分开核对两份校准表。

v246 在 [ScopeDesk 七帧自检](docs/calibration.md#按-fifo-列检查七帧前端响应)中按列核对校准表预测、另一输入切换时的变化和居中回程。

v245 的[模拟启动九点读回](docs/analog.md#在同一轮中核对选择状态和写指针)把选择状态、写指针和输入顺序放在同一份 ScopeDesk 报告里。

v244 的[双卡阶跃读数](docs/paired.md#在同一份记录中比较双卡的四段参考)同时列出 A0 的阶跃、B 卡校准表摘要和六组参考间隔的最大差。

v243 的[双卡四段事件顺序](docs/paired.md#发送卡四段参考的时间字顺序)分别核对 A 的五字模拟事件、B 的四字数字事件和全部六个参考间隔。

v242 的[多段阶跃比较](docs/analog.md#多段阶跃的范围和缺失读数)在 ScopeDesk 和 `step-ranges` 中分别给出两列 ADC 相对硬件参考的位置、校准表预测偏差与段号。

v241 的[双卡背板启动检查](docs/sync.md#输出关闭时重复核对启动选择器)在输出仍关闭时独立读取两次，保留引脚检查及两端交接。

v240 的[单卡阶跃事件关联](docs/analog.md#阶跃自测中的事件顺序)按各标签的出现次序核对时间戳。ScopeDesk 保存索引失败时的事件标签，便于区分排列变化和记录缺失。 [两卡实测](docs/analog.md#v240-非零门限的四段实测)各完成四段，B 的末段先收到细分时间，5,512 次读取全部通过 NI 原函数复算。

v239 的[单卡比较器自测](docs/analog.md#单卡八段和十六段阶跃)增加 8 段与 16 段。ScopeDesk 可选择段数、逐段定位参考点，按两列 ADC 码核对每次阶跃。段数扩展已用虚拟板卡验证。

v238 为[单卡模拟启动](docs/stream.md#单卡模拟启动的读回检查)增加控制器初始化前的 START 检查。无沿报告和波形文件用相同的读回规则。

v237 支持[核对 ScopeDesk 最后一窗预览](docs/stream.md#核对-scopedesk-的最后一窗)，可将实际显示包络、原始码和按表估算的毫伏读数与保存的波形逐项复算。[双卡四轮实录](docs/stream.md#v237-直连预览和实录复核)的 7,556 个窗口已与 NI 读取器逐码对照。

v236 将[启动选择器前后两次观察](docs/duo.md#双卡脉冲启动前的选择器检查)用于共同脉冲流。硬件测试以无 DMA 的双卡脉冲确认成功为前提。

v235 的[四档偏置对照](docs/front-stream.md#同一绑定内连续四组偏置对照)可从第 1、5、9、13 轮起按组核对同卡响应，支持回放包的两位轮次目录。

v234 的[独立模拟启动检查](docs/analog.md#比较启动端的数字边沿选项)另试 NI 提供的一组数字边沿设置。门限、输入极性和流式路径不变。[实测](docs/analog.md#v234-的模拟启动读回)两张卡的机内阶跃有效，启动写指针均保持零。

v233 的[背板启动预检](docs/sync.md#分别记录启动选择器初始化前后的读数)增加一次接收器读取，分开检查采集控制器初始化前后的状态。[两卡实测](docs/sync.md#v233-双卡选通读回)均从 2 变为 `0x3c076`。A 卡选通后读到 `0x2003`，未通过检查，未驱动背板或发出脉冲。

v232 的[单卡四段自测](docs/analog.md#四段自测的输入与门限)可选择比较器输入、边沿和门限。ScopeDesk 使用每张卡的校准表显示触发与回程电平。[A1 上升沿 +40 mV 实测](docs/analog.md#v232-非零门限的首次实测)计数达到 4，事件顺序检查失败后停机，未传波形，B 卡未武装。

v231 支持[单卡录制中的双输入毫伏预览](docs/stream.md#录制期间核对双输入时钟)。ScopeDesk 验证时钟读回、板卡、轮次、前端和校准表。证据不足时，预览保留原始码。

v230 为[单卡模拟启动流](docs/front-stream.md#单卡模拟启动状态复核)补充接收器复核。两张实卡的校准表均完成了 20 秒与 40 秒档离线回放。实卡开始事件仍待核验。

v229 增加[16 段模拟触发的手动续等](docs/depth.md#十六段无沿后的手动等待)。每次目标等待 40 ms。上一轮零记录、无 DMA 且恢复检查通过，才能在 ScopeDesk 用原设置开始下一轮。[实卡各四轮](docs/depth.md#v229-十六段断线续等实测)均无沿退出，第四轮后停止续等。

v228 将[双输入时钟用于常规单卡录制](docs/stream.md#常规单卡流的双输入时钟)。9 种时长可沿用各输入的量程、带宽、偏置、端接和耦合。回放时核对时钟、前端和校准表。[两卡四档实测](docs/stream.md#v228-四档双输入实测)完成 32 次独立录制。30,192 处重叠区全部一致。

v227 的 [ScopeDesk 双输入时钟检查](docs/native-desk.md#从面板检查双输入时钟)按两卡回执给出下一张卡、偏置和分频。[两卡机内自检](docs/analog.md#v227-双卡模拟启动实测)完成了武装。机内阶跃后两卡仍在等待，无法据此确认模拟启动。

v226 为[已核验双输入时钟的降速流](docs/stream.md#双输入时钟的表算电压)增加 ScopeDesk 表算毫伏、两路均值和 CSV。24 份 v220 与两份 v198 完整记录通过复算，32 份旧时钟记录仍只显示原始码。

v225 新增[由 A 卡机内阶跃启动双卡连续采集](docs/duo.md#双卡机内阶跃自检)的断线自检。ScopeDesk 直接设置硬件比较器，B 卡只监听。两份实读校准表已用于离线回归。v225 实卡在[选择启动路由前停止](docs/duo.md#v225-启动前停止)，未发脉冲。

v224 在[全速触发门限匹配](docs/native-desk.md#全速触发门限步长)中按量程的 1/2,000 选点。[两卡的 16 段断线检查](docs/native-desk.md#v224-实卡断线检查)通过。外部输入的触发电压待测。

v223 支持[全速多段记录的毫伏门限](docs/native-desk.md#全速记录按毫伏选择比较器门限)。单卡与双卡共用边沿都按触发输入的耦合、端接和偏置匹配。另一次[单卡模拟启动检查](docs/analog.md#v223-首次模拟启动实测)在武装前遇到 0x47 并停机。

v222 在单卡与双卡流式等待中加入[按毫伏匹配硬件门限](docs/front-stream.md#按毫伏匹配硬件门限)。两张实卡的校准表离线比对了 1,488 个请求。校准表预测仍需外部信号验证。

v221 对[大记录的本机校验](docs/native-desk.md#整窗校验已回传的数据)使用整窗读取。相同 Mac 上，16 段文件导出触发列表的中位时间从 3.77 秒降至 1.74 秒。测量包括启动和文件校验。

v220 的[三档双输入时钟核对](docs/stream.md#v220-双卡三档实测)已在两卡各完成 12 轮。分频 2,500、5,000、12,500 下共 14,072 窗。NI 读取器逐码复核通过。仅有一窗出现短暂定位等待，前后重叠区均一致。旧时钟模式与 v198 的中止记录保留原结论。

v219 在 Mac 上用 ScopeDesk 分别完成了[两卡各 16 段全速本地参考采集](docs/manual.md#v219-双卡各十六段实录)。共 22,082 次 DMA 读取，逐窗与 NI 原代码核对通过。v197 的 B 卡中止记录仍保留。

v218 允许在[共同等待模拟边沿时为四路分别选端接](docs/duo.md#共同等待模拟边沿时选择端接)。ScopeDesk 和驱动按每路的量程、偏置、耦合和端接核对校准表。实卡等待验证。

v217 支持[共同等待时保持四路独立偏置和耦合](docs/duo.md#共同等待时的偏置和耦合)。调整零点后仍按输入端电平触发，两卡回执分别绑定前端。已用两张卡的历史校准表离线核对，实卡待验。

v216 在 ScopeDesk 增加[双卡按量程细调模拟触发](docs/duo.md#双卡共同启动的细门限与迟滞)。A0 或 A1 可按 0.25% 步进选电平和迟滞，B 只监听。两卡各有自己的电压换算。已完成离线验证，实卡待验。

v215 支持[两卡共同等待时分别选择四个输入的量程和带宽](docs/duo.md#共同等待时分别设置四个输入)。ScopeDesk 按 A 卡所选通道限制门限。驱动和独立校验器按各卡的表重算，已通过离线测试，待实机验证。

v214 增加[150 秒和 900 秒双卡共同启动](docs/duo.md#两卡共同启动长记录)。两卡可等 A 的模拟边沿或由 A 发送一次背板脉冲。长记录在跨越内存边界时仍交替回传。已完成离线验证，实卡的启动和持续速率待测。

v213 把 A 卡的模拟边沿接入[双卡连续流启动](docs/duo.md#用模拟边沿启动双卡连续流)。B 监听 PXI_Trig0，确认两卡都已开始记录后才轮流 DMA。无沿时只保存停止报告。ScopeDesk 支持查看门限和回放。已完成离线验证，实卡传播待测。

v212 为 ScopeDesk 添加[双卡模拟启动检查](docs/analog.md#双卡模拟启动检查)。A 卡比较器把开始条件送到 PXI_Trig0，B 卡只监听。两卡各记录九次状态和写指针，核对三阶段顺序，不传波形。当前已通过离线验证，实卡传播和采样相位待测。

v211 让 ScopeDesk 在[等待边沿后复核校准表](docs/front-stream.md#等待边沿后复核校准表)。20 秒档可看表算毫伏，40 秒档保留原始码，两档均可复核比较器门限。新增路径经过模拟与归档回放，实卡待测。

v210 支持[等待边沿后录制二十秒](docs/front-stream.md#等待边沿后录制二十秒)。驱动和 ScopeDesk 区分两种分频，已做离线校验。

v209 在连续流加入[零点附近的细分门限与硬件回差](docs/front-stream.md#零点附近的细分门限与硬件回差)。ScopeDesk 以所选输入量程的 0.25% 作为一步。已通过模拟测试，外部信号待验。

v208 可在[等待模拟边沿时分路设置前端](docs/front-stream.md#等待模拟边沿时分路设置前端)。ScopeDesk 根据触发输入的量程列出有效门限，并按两路各自的校准表检查设置。已完成离线回放，实卡待验。

v207 增加[等待输入边沿再录制](docs/front-stream.md#等待输入边沿再录制)。ScopeDesk 按当前卡的数值表核对门限，等待时保持两路偏置不变。无沿时只保存停机报告。已通过离线测试，实卡待验。

v206 增加[机内模拟边沿启动连续流](docs/front-stream.md#机内模拟边沿启动连续流)。ScopeDesk 可用 1 Vpp、20 MHz、1 MΩ 直流档做 40 秒录制，检查模拟门限、未选通道和选中通道的响应，再回传原始码。已用两卡归档表做离线验证，实卡待验。

v205 在 ScopeDesk 增加[模拟开始触发检查](docs/analog.md#模拟开始触发检查)。在未选、选中两路分别改变偏置，观察武装和两次阶跃后的 9 个写指针。使用本卡校准表，不输出到背板或 PFI，不回传波形。已完成两卡表的离线核对，实卡信号传播尚待验证。

v204 为[双卡 20 秒连续流](docs/duo.md#由一张卡启动双卡连续流)增加背板共同启动选项。两卡均确认写指针前进且 A 已关闭输出后才轮流回传。普通 `20s` 和旧文件保持独立启动。共同启动已通过离线全长流和异常检查，实卡验证待完成。

v203 的[共同启动检查](docs/sync.md#双卡共同启动检查)验证从等待到写指针前进的顺序。只在断线机箱内由 A 通过 PXI_Trig0 发一次开始触发。此项已在虚拟设备验证，实卡的启动响应和跨卡采样相位待测。

v202 的[内部参考接收诊断](docs/tick.md#两种内部接收路径)可选择 FrequencyOut 或 TestTone。两卡使用相同的路径，先 A 后 B。此项不改变 PFI 或背板输出。[v235 实测](docs/tick.md#v235-的-testtone-接收结果)两卡在 TestTone 接收端均未等到参考事件。

v201 的[四段固定偏置共触发](docs/joint-input.md#四段固定偏置共触发)支持 A 的模拟比较器与 B 的背板接收器一次武装，各收四段。ScopeDesk 可选两段或四段。四段已通过离线测试，未做外接信号验证。

v200 在 ScopeDesk 增加[双卡四段机内共触发](docs/paired.md#双卡四段机内共触发)。A0 比较器检测四个机内阶跃，B 通过背板接收。已完成离线验算。两卡共用触发参考，采样相位和外部信号仍待实测。

v199 增加[双卡跨界录制](docs/duo.md#双卡跨界录制)，可选 45、180 或 900 秒。ScopeDesk 在两卡都完成跨界回传后再保存。三档已通过离线逐码检查，两卡独立武装。

v198 为[三档降采样时钟对照](docs/stream.md#三档降采样时钟对照)加入逐卡交接和分档回放。两卡均录完首轮，A 卡在第二轮第 279 窗停止。未验证全套 12 轮。

v197 为[本地参考十六段](docs/manual.md#一次武装十六段本地参考)加入独立的 80 ms 时限、逐段就绪检查和 ScopeDesk 触发列表。A 卡已实录 16 段，B 卡发出 8 次参考后停止，未产生文件。面板同时显示[各卡时钟相位表](docs/clock.md#逐卡读取时钟相位校准)，回放可识别分频 750 和新版分频 500 的两路输入。

v196 为单卡模拟边沿新增[一次武装十六段](docs/depth.md#单卡十六段硬件边沿)。实卡已验证无沿到期和零 DMA。外部触发收齐 16 段仍待验证。

v195 增加[同卡四轮偏置对照](docs/front-stream.md#用四份存档识别机内输入)。面板从 ADC 原始码和该卡的校准表独立识别输入，保留未确定、单路响应和两路响应的区别。

v194 可在 [ScopeDesk 双卡回放](docs/duo.md#两卡共同观测时间内的进度差)中比较同一时段的板上写指针速率，另列首末点估计、残差及计数顺序给出的范围。

v193 在 ScopeDesk 回放中加入[1 kHz 方波检查](docs/probe.md#在-scopedesk-检查存档中的方波)，可按列查看周期、占空比、削顶和未通过原因。检查只读文件，PFI 保持关闭。

v192 的[双卡硬件边沿等待](docs/joint-input.md#模拟接收路由的命令和状态)将接收端状态、路由回读和实际下发的命令分开验证。

v191 增加独立的 [400 ns 双输入时序核对](docs/stream.md#双输入分频核对)。旧的 ÷500 文件沿用原先的解释。

v190 在 ScopeDesk 显示[连续流与四段自测的停止报告](docs/native-desk.md#首次停止报告)。保留原始错误和同一绑定的计数，不会把诊断文件加入回放。

v189 为连续流和四段比较器自测加入[首次失败定位](docs/stream.md#首次失败定位)。仅在驱动拒收记录时公开步骤编号和相关计数，不增加寄存器操作。

v188 增加[双卡输入交接拒收诊断](docs/joint-input.md#保留拒收诊断)。宿主在两张卡都返回后拒收时，可保留原始交接字与拒收阶段。诊断文件不作为录制结果。

v187 将 [ScopeDesk 直连采集](docs/native-desk.md#按模式选择采集操作)按当前可用的模式与采集路径分组。可分别查看两卡各输入的前端检查结果、ADC 读回和校准表，录制前显示原始吞吐量与文件占用上限。
