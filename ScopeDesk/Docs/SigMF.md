# I/Q 文件与 SigMF

打开同一目录中的 `实验.sigmf-meta`，旁边应有 `实验.sigmf-data`。MCP 使用 `scope_open` 的 `file` 参数传入元数据文件名，目录需由启动时的 `--root` 指定。数据文件不会单独列出，也不会使用元数据指定的其他路径。符号链接、设备文件和管道均无法作为 MCP 数据文件打开。

## 读取

- 按 [SigMF 规范](https://sigmf.org/sigmf-spec.pdf) 读取一路实数或一路复数。复数依次为 I₀、Q₀、I₁、Q₁，返回 `I` 和 `Q` 两路，实数返回 `A0`。`first` 和 `count` 均按采样时刻计数。每页最多 200 万点。
- 元数据须为 UTF-8 JSON，包含 `global` 对象及 `captures`、`annotations` 数组。按 [SigMF v1.2.6 元数据结构](https://github.com/sigmf/SigMF/blob/v1.2.6/sigmf-schema.json)，`global` 必须提供 `core:datatype` 和 `core:version`，版本写成三段数字，如 `1.2.6`。没有标注时使用空数组。标注须按非负的 `core:sample_start` 升序排列，允许多个标注起点相同。
- `core:datatype` 的首字母是 `c` 或 `r`。支持 `i8`、`u8`、`i16`、`u16`、`i32`、`u32`、`f32`、`f64`。多字节分量必须附 `_le` 或 `_be`。例如 `ci16_le` 是交错的小端 16 位有符号 I/Q。
- ScopeDesk 的默认幅度约定为 FS。有符号整数除以 2 的「位宽减一」次方。无符号整数先减同一数值再相除。浮点值按原样保留，包括绝对值超过 1 的样点。请核对采集方的实际标度。仅凭采样值无法得出伏特或 dBm。
- `core:sample_rate` 单位为 Hz，须大于 0 且不超过 10¹²。缺失时保留原点号，不能直接进行 DDC 和频率分析。各采集段的 `core:frequency` 均须在 ±10¹² Hz 以内，作为本段的调谐中心。频谱中的基带偏移需与它相加才是绝对频率。采集文件的日历时间不作为相位参考。
- `captures` 中的分段按 `record` 从 1 开始选取，`first` 为段内从 0 开始的偏移。段间不会自动拼接。绝对点号从 `core:offset`（默认 0）开始，首个 `core:sample_start` 应等于该值。空数组视作单段。采样时间默认为绝对点号除以采样率。
- `core:extensions` 中每项仅包含 `name`、`version` 和布尔值 `optional`。按 [SigMF §1.10.19](https://sigmf.org/sigmf-spec.pdf#page=11)，遇到不支持的必需扩展（`optional=false`）会拒绝打开，未知的可选扩展会跳过。仅当声明 `scopedesk` 版本 `1.0.0` 时才使用其单位与首点时间，避免把不兼容的数据解释成电压。
- 有 `core:sha512` 时先检查 128 位十六进制格式，再逐块核对整个数据文件，最后读取所选页。大文件打开时间会包含校验耗时。元数据上限为 8 MiB。不支持多路交织、多文件集合、压缩包、非标准数据文件、附加帧头、尾部及仅元数据的记录。标注不参与解调。

## 保存

ScopeDesk 以 `cf64_le` 导出所选 I、Q 两路及时间轴。文件对包括 SHA-512、采样率、源起点和可用的中心频率。采样率与中心频率遵循上述读入范围，超出范围时不会生成文件。可选扩展 `scopedesk:unit` 和 `scopedesk:start_s` 分别记录幅度单位和首点时间。其他读取器可能忽略这两项，跨软件处理时请另行核对。已有任一同名文件时不会覆盖，请另取新名称。目标目录需支持硬链接。保存分析参数及原始元数据请使用工作台快照。

## CSV 与 WAV

- 等时间采样的电压 CSV 可以用 `time_s,I,Q` 作表头。FS 幅度用 `time_s,I_FS,Q_FS`，原始码单位可用 `I_code,Q_code` 或 `I_word,Q_word`。按列名区分 I 与 Q。时间列至少需要两行才能恢复时基。
- 两路同步的 [WAV](WaveAudio.md) 也可作为 I/Q 输入。手动选择哪一条是 I、哪一条是 Q。普通立体声音频没有默认的复数含义。
