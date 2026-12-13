# WAV 文件与满量程幅度

`WaveAudio` 离线读写小端 RIFF/WAVE。导入后，每个声道是一列同步波形，幅度单位为 `FS`（满量程），采样时基来自文件。没有麦克风灵敏度、放大器增益等标定信息时，不能从 FS 直接得出伏特或声压。

## 工作台与 MCP

在工作台点“打开”选择 WAV，点通道名切换主声道，点眼睛图标控制可见性。窗口较窄时可通过主通道和显示菜单操作。选择记录、时域视窗或游标间，然后用“导出测量区 WAV”保存同步的全部输入声道。隐藏曲线不会丢弃声道。保留源点号和配置请使用快照。导出 CSV 时使用 `PCM0_FS` 这样的列名。超过 128 MiB 的 CSV 无法重新导入，长记录建议使用 WAV 或快照。

[本地 MCP](MCP.md) 使用 `scope_open` 打开授权目录内的文件，每个声道共用一个 `frameId`。通过 `scope_samples` 指定所需声道和局部范围。原始读数每页合计 4096 个数，八声道同时读取时每页最多 512 个采样位置。

## 读取与选区

`WaveAudio.read(url, first: 48000, count: 9600, channels: ["PCM1", "PCM0"])` 从第 48,000 个采样位置起，先取第 2 声道，再取第 1 声道。在 48 kHz 文件中，首点时间是 1 s，最多读入 0.2 s 数据。

- `first` 从 0 开始计算。每个采样位置对应同一时刻的全部声道，跳过一个采样位置会跨过一整组交错样本。首点时间等于 `first` 除以每秒采样数，采样间隔是采样率的倒数。选区起点超出文件会报错。
- `count` 是每声道最多读取的点数，范围 1～2,000,000，省略时取上限。末页自动收短。更长的记录可从 `frame.first + frame.count` 继续读取，直至 `metadata.totalSamples`。
- 允许 1～8 个源声道，按文件中的交错顺序命名为 `PCM0` 至 `PCM7`。省略 `channels` 会读取全部声道。指定声道时保留给定顺序和原编号，拒绝空列表、重复项和不存在的名称。
- `metadata.format` 为 `wav`，`origin` 为 `file`。`details` 包含 `sampleRateHz`、`sourceChannels`、`encoding`（`pcm` 或 `float`）、`bitsPerSample`、`validBitsPerSample`、`blockAlign` 和 `extensible`。扩展格式另保留源文件的 `channelMask`。掩码描述源声道的空间布局，可能为零或只指定部分位置。选取、重排时始终依据声道序号。

## 数值换算

| 文件格式 | 计算 FS 的方法 |
| --- | --- |
| 8 位 PCM | 读无符号字节，减去 128 后除以 128。`0x80` 是零电平 |
| 16、24、32 位 PCM | 按小端有符号补码读取，除以 2 的「容器位数减一」次方。最低负值是 −1 FS，最高正值比 +1 FS 小一个量化步长 |
| IEEE Float32、Float64 | 以 1 为满量程基准，按原值转换为 Double，保留超出 ±1 FS 的浮点幅度 |
| WAVE_FORMAT_EXTENSIBLE | 校验完整子格式 GUID 和有效位数。整数 PCM 的有效位靠高位对齐，未使用的低位必须为零。例如 24 位容器中的 20 位 PCM 需有 4 个零低位 |

采样格式依据 [Microsoft 对 PCM 符号位的说明](https://learn.microsoft.com/en-us/windows/win32/medfound/mf-mt-audio-bits-per-sample-attribute)、[WAVEFORMATEX](https://learn.microsoft.com/en-us/windows/win32/api/mmreg/ns-mmreg-waveformatex) 和 [WAVEFORMATEXTENSIBLE](https://learn.microsoft.com/en-us/windows-hardware/drivers/ddi/ksmedia/ns-ksmedia-waveformatextensible)。返回页遵守 ScopeFrame 的有限数值和动态范围限制。NaN、无穷大和超出分析安全范围的数值会被拒绝。

## 文件边界与兼容性

读取器核对 RIFF 声明长度、每个块的位置和长度、采样率、字节率、帧对齐及声道数。需要一个 `fmt ` 格式块，随后是一个非空且包含完整采样帧的 `data` 块。允许出现 `JUNK`、`LIST`、`bext` 等附加块，按其长度跳过。参见 [Microsoft RIFF 布局](https://learn.microsoft.com/en-us/windows/win32/xaudio2/resource-interchange-file-format--riff-) 及 [McGill WAVE 文件说明](https://www.mmsp.ece.mcgill.ca/Documents/AudioFormats/WAVE/WAVE.html)。

兼容部分写入器采用的 16 字节浮点格式块及省略 `fact` 的无压缩文件。若存在 `fact`，核对其点数与每声道采样数或全部声道合计值。奇数长度块按双字节边界对齐。仅在文件严格止于最后一个奇数长度 `data` 块且 RIFF 长度一致时，允许省去最后一个对齐字节。

最多扫描 65,536 个顶层块，按文件偏移读取所选页，每次至多 256 KiB。8 声道满页共 1,600 万个 Double，样本本身约占 122 MiB。全文件检查覆盖块目录与文件边界，具体采样值只检查所选声道和页段。未实现压缩编码、RIFX、RF64、BW64、多个音频块拼接和从附加元数据恢复绝对时间。

## 导出

`WaveAudio.write(frame, to: url)` 接受 1～8 路 FS 帧。要求已知、可用整数 Hz 表示的采样率，且 64 位浮点格式的字节率能以 32 位无符号整数存放。不会自动转换单位、重采样、缩放、限幅或量化。

输出包含 `fact`，按 `frame.channels` 的顺序交错写入 IEEE Float64。单声道和立体声采用标准浮点格式，3～8 声道采用扩展格式并将声道掩码置零，避免对已重排的通道猜测扬声器位置。新文件从第 0 点和 0 s 开始，重新导入时按输出次序重新编号。原始通道名称、源文件偏移、标记和附加块不写入。导出先在目标目录写临时文件，成功后原子替换目标文件。

[WaveAudioTests](../Tests/WaveAudioTests.swift) 覆盖不同容器位宽、跨块声道重排、损坏文件、任意页定位以及正负零、超满量程和非整数值的位级往返。测试另以 macOS AudioToolbox 核对 1～8 声道输出文件的格式，无需连接音频设备。使用 `--large` 可另外验证每声道 200 万点的 8 声道读取、写出和末页回读。
