# ScopeDesk 射频实验

[English](README.en.md)

这些文件由 ScopeDesk 的离线模拟源生成，可以在没有 PXIe 板卡的 Mac 上复查。解压后在 ScopeDesk 里按 ⌘O 打开快照。

## 实验一　从实中频到 16-QAM

1. 打开 `IF.scope`，在频谱仪中查看 1 MHz 附近的信号。采样率为 4 MS/s，记录有 163840 点。示例预设 50 Ω 负载。
2. 点“DDC → VSA”。本振为 1 MHz，双边通带为 300 kHz，抽取 4 倍，输出 40941 对 I/Q。第一个滤波中心对应原始第 40 个采样点，后续每点前进 4 个输入样点。
3. 选择 16-QAM、100000 符号/秒、根升余弦匹配滤波、滚降系数 0.35、跨度 12 个符号。默认结果应为 4079 个符号，频偏约 +420 Hz，RMS EVM 约 0.287%，MER 约 50.84 dB。点“峰值”查找误差最大的符号，再点“定位输入”检查中频采样点。
4. 也可直接打开 `VSA.scope` 查看基带星座。这份文件保留复样点、分析设置和到原始样点的映射。要在桌面逐级返回原始中频，请从 `IF.scope` 开始转换。

`VSA.json` 是测量摘要，`Symbols.csv` 保存全部符号的实测值、判决、理想点、误差及源位置。低 EVM 表示样点靠近所选星座的判决点，无法据此验证比特序列。

## 实验二　交换原始 I/Q

将 `Baseband.sigmf-meta` 和 `Baseband.sigmf-data` 放在同一目录，打开 `.sigmf-meta`。数据采用 `cf64_le`，每对样点为小端双精度 I 后跟 Q。频率原点 1 MHz，复采样率 1 MS/s。SigMF 保存复波形，复现符号分析还需输入实验一的调制参数。

## 实验三　零扫宽

打开 `ZeroSpan.scope`。这份快照使用独立的三载波与扫频示例，展示 350…410 kHz 带内功率的两次上升。4096 点 Hann 窗，50% 重叠。共 79 段，每段覆盖 1.024 ms，相邻段间隔 512 µs。点选任一段后点“定位时域”。用 `ZeroSpan.csv` 对照线性功率、RMS、dBm 和源点号。

## 通过 MCP 复查

将本地 stdio 服务 `scopedesk-mcp` 的参数设为 `--root` 和本文件夹的绝对路径。要使用简体中文工具说明，可加上 `--language zh-Hans`。下面的调用使用相对于该目录的文件名。

```json
{"name":"scope_open","arguments":{"source":"file","file":"IF.scope"}}
```

把返回的 `analysis.name` 和 `analysis.arguments` 传给下一次 `tools/call`，即可执行 DDC。对新帧再次复用 `analysis` 进入 VSA，先读 `reliable`、`warnings`、`evmRMSPercent` 和 `peakEVM`。需要检查原始点时再分页读取。

这些测量只用于软件复测。实际链路需另行确认时钟、同步、增益、阻抗及探头校准。
