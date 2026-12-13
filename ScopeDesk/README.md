# ScopeDesk 示波器工作台

ScopeDesk 是独立的 macOS 示波器前端。桌面应用和本地 MCP 服务共用采集、索引与信号处理代码。桌面端用于交互查看和录制，Agent 可以只取测量值、谱峰、事件或短波形。无需联网，启动时默认使用四路模拟源。

**当前实卡边界**　工作台支持已安装 PXIeHost 的正常 FIFO、内部图样和 DMA 缓存。在宿主与面板条件均满足、操作者在本机确认后，可采集一次 96 字 FIFO。硬件字流的 BNC 映射、时基、电压标定和跨卡同步尚未确认。连续运行用于模拟源、文件回放和跟随上游文件。MCP 不能触发板卡。

## 构建和启动

使用 Apple Silicon Mac、macOS 13 或更高版本和带 macOS SDK 的完整 Xcode。仓库根目录执行下列命令。脚本默认使用 `/Applications/Xcode.app`，也可预设 `DEVELOPER_DIR`。

```sh
bash ScopeDesk/build.sh
open build/ScopeDesk/ScopeDesk.app
```

应用采用本地临时签名，目录内含 `Contents/MacOS/scopedesk-mcp`。脚本也输出独立的 `build/ScopeDesk/scopedesk-mcp`。只构建服务时运行 `bash ScopeDesk/build.sh --mcp-only`。构建不安装、激活或替换 PXIeHost 和系统扩展。

## 第一次测量

1. 启动后先看 A0 的模拟正弦波。默认采样率为 1 MS/s，每路 8192 点，A0 频率为 1 kHz，峰峰值约为 2 V。点“单次”取下一页，或按 ⌘R 连续运行和停止。刷新率控制画面更新速度。
2. 点通道名切换主通道，点眼睛图标控制显示。用“分轨 / 叠加”切换布局。双指缩放，拖动画面或下方总览平移。打开游标后拖动最近的游标，读取 Δt、倒数和幅值差。
3. 在“触发”中选择上升沿、下降沿或正负脉宽，设置阈值、迟滞、预触发、延迟和释抑。点“搜索触发”逐条浏览匹配记录。面板内的软件触发在已取得的数据上运行。
4. 把测量与导出范围切换到“记录”“视窗”或“游标间”。选择“频谱”后横向拖动框选频带，查看带内有效值和最强频点。“XY”显示同一帧两路配对采样轨迹，绘制选区开头最多 32768 点。“分布”统计完整选区。
5. 在“分析”中可固定一条参考波形。固定 A0 后选择 A1，将参考比较的最大时移设为 250 点。默认模拟信号下，A0 比 A1 落后约 167 µs。还可将两路相减，单独分析和导出差值 M。
6. 按 ⌘O 打开本地文件，按 ⇧⌘R 单次读取。通过“导出”保存 CSV、无损快照、测量报告或 FFT 幅度。切换历史帧前先停止连续运行。录制使用独立目录，跟随模式只观察各刷新时刻的最新完整版本，可能跳过中间版本。

[采集、输入格式与录制](Docs/Acquisition.md) · [测量口径、滤波、相关与 FFT](Docs/Analysis.md)

## 让 Agent 获取数据

1. 在工作台选好通道与测量范围，切换到“MCP”，点“发布当前范围”。默认发布选区内的所有输入通道，隐藏曲线不影响发布。若启用了数学通道，可改为仅发布 M。
2. 复制 Codex TOML 或 JSON 启动配置，合并到所用客户端。默认复制的配置开启 `--shared`，读取本机最近一次发布的快照。没有启动参数时，独立服务只提供模拟源。专用文件目录和设备缓存分别需要 `--root`、`--cache`。
3. 可向 Agent 提出这样的任务：“使用 scopedesk 打开最近的共享快照。先比较 A0 和 A1 的频率与有效值，定位第一个上升沿，只返回该点附近 32 个样点。若没有已知时基，仅报告点号与原始单位。”

| 工具 | 适用任务 |
| --- | --- |
| `scope_list`、`scope_open`、`scope_close` | 发现来源，创建与释放不可变帧。轮询共享快照时可带 `ifChanged` |
| `scope_measure`、`scope_events` | 按需提取统计量、周期、脉宽、抖动及触发记录 |
| `scope_samples` | 先看带极值位置的包络，再分页提取原始点 |
| `scope_compare`、`scope_math` | 同帧或跨帧比较，生成可复用的数学通道 |
| `scope_spectrum`、`scope_histogram` | 返回谱峰、频带 RMS、指定 FFT 分箱或幅度分布 |

[完整 MCP 配置、调用示例和容量限制](Docs/MCP.md)。共享使用本机 stdio，无需监听网络端口。撤回共享会删除已发布的本地快照，已被客户端读取的数据仍可能保留。

## 验证

下列测试只使用合成输入、临时文件、模拟宿主和工作区内可选的历史报告。运行时不访问实卡。测试脚本另需 Python 3。

```sh
bash ScopeDesk/test.sh
build/ScopeDesk/test-Analysis --large
python3 ScopeDesk/Tests/mcp_session.py --large
```

第一条包含工作台与 MCP 的往返测试。它会生成一个包含触发、双游标和数学通道的临时选区，使用独立服务回读导出文件，对照源点号、测量报告、每一个 FFT 频点和原始样点。第三条使用已构建的独立服务，输出四路各 200 万点的模拟测量耗时和实际 stdio 回包大小。

若本机安装了 Codex CLI，可另运行 `python3 ScopeDesk/Tests/codex_config.py` 验证启动配置。运行 `bash ScopeDesk/Tests/render.sh` 可用 AppKit 离屏生成界面预览，结果保存在 `build/ScopeDesk/screens/`。

## 代码位置

- `App/` 包含 SwiftUI 窗口、采集控制、参考波形、历史与导出。仅本机应用编译手动单次采集路径。
- `Acquisition/` 处理模拟、文件和宿主缓存。`Core/` 提供帧索引、触发搜索与原子快照。`Analysis/` 使用 Accelerate 执行 FFT 和长序列相关。
- `Protocol/` 处理 MCP stdio 会话。`Server/` 管理参数校验、文件范围、帧缓存与工具调用。
- 工程复用仓库根目录的 `Scope.swift`、`Acquisition.swift`、`Waveform.swift`、`CaptureQueue.swift` 和 `CaptureArchive.swift`。工作台可独立构建，不依赖 DriverKit 构建产物。
