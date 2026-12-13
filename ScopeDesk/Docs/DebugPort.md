# SWD 与 JTAG 调试口波形

本工具只分析已采集的逻辑电平。它不驱动调试接口，不访问器件或目标内存。离线波形均由 `LogicDecode.debugPortExample` 生成，采样率 10 MS/s，时钟 1 MHz。

| 协议 | A0 | A1 | B0 | B1 | 示例长度 |
| --- | --- | --- | --- | --- | ---: |
| `swd` | SWDIO | SWCLK | — | — | 3220 点 |
| `jtag` | TDI | TCK | TDO | TMS | 620 点 |

各通道需要同一采样时基、等长且可分辨各次时钟高低电平。最多分析 200 万点。事件首尾是第一个与最后一个相关上升沿，包含这两点。单个位的事件占 1 点。时钟中途暂停时保留采样时间跨度，`cycles` 只统计实际出现的上升沿。`baud` 根据相邻上升沿间距的中位数估计，没有足够边沿时省略。两种总线均支持 0…4096 条分页、只统计的 `limit = 0` 和逐事件流式输出。分页前的选择寄存器、流水线和 TAP 状态会正常更新。

## SWD

按 [Arm ADIv5.0…5.2 IHI 0031G 第 B4 章](https://documentation-service.arm.com/static/622222b2e6f58973271ebc21#page=105)解析主机请求、目标响应和数据。主机位按 SWCLK 上升沿读取。目标可能在上升沿改变 SWDIO，因此读取上升沿前的电平。对于请求位也恰好在上升沿变化的离散导出记录，统一使用上升沿所在点。采样过稀时，需放大核对 SWDIO 与 SWCLK 的相对位置。

### 示例与字段

示例包含七个事件。开头是高电平序列、JTAG-to-SWD 和第二段高电平序列。后四个事务如下，起点相对于所选数据范围从零计算。

| 起点 | 请求 | 寄存器 | 线上数据 | 含义 |
| ---: | --- | --- | --- | --- |
| 1305 | DP 读 | DPIDR | `0x2BA01477` | 标识值参考 [ST AN4989 的调试端口示例](https://www.st.com/resource/en/application_note/dm00354244.pdf#page=53) |
| 1765 | DP 写 | SELECT | `0x000000F0` | 选择 AP 0 中编号为 15 的地址组 |
| 2225 | AP 读 | IDR | `0x00000000` | 发起 IDR 请求，当前返回值没有可关联的前序请求 |
| 2685 | DP 读 | RDBUFF | `0x24770011` | 返回前一笔 AP 读的结果 |

- `kind` 为 `reset`、`mode`、`read`、`write` 或 `partial`。连续高电平达到 50 拍时标记复位候选，`idleConfirmed` 说明是否还观察到至少两拍空闲。识别 [Arm 第 B5 章](https://documentation-service.arm.com/static/622222b2e6f58973271ebc21#page=129)的 JTAG 与 SWD 切换、SWD 进入休眠，以及带 128 位 Selection Alert 的 Arm SWD 或 JTAG 退出休眠序列。进入 JTAG 或休眠后暂停 SWD 事务解析。
- `request`、`port`、`direction`、`address`、`register` 表示低位先行的八位请求、DP 或 AP、方向、四字节对齐的低地址和寄存器名。检查请求四个信息位的偶校验及 Stop、Park。三位应答还原为整数后，1、2、4 分别表示 OK、WAIT、FAULT。`ackRaw` 保留原始值，TARGETSEL 的应答标记为 `ignored`，`afterReset` 说明是否在观察到复位后紧接着出现。
- `turnaround` 固定为设置的 1…4 拍，默认 1 拍。读写方向按各自的换向顺序取 32 位数据与独立偶校验。若记录中途更改 DLCR 的换向设置，应分段设置参数。观察到明确选择的 CTRL/STAT 开启 ORUNDETECT 后，WAIT 和 FAULT 后的占位数据标记为 `dummyData`，不当作实际传输值。
- `data` 和 `bytes` 分别是线上数据的十六进制值及小端字节。按 [Arm 第 B2 章](https://documentation-service.arm.com/static/622222b2e6f58973271ebc21#page=50)使用有效的 SELECT 写入更新 `apSel`、`apBank`、`dpBank`。缺少 SELECT 时不推断 AP 高位地址。DP 地址 4 按默认 bank 0 显示并标注 `bankAssumed`。AP 的 CSW、TAR、DRW 等名称按 MEM-AP 常见布局提示，`registerBasis` 标明此假设，不能据此确认具体器件类型。
- `posted` 表示 AP 读。返回值与请求寄存器可能不同，`dataFor` 和 `resultRegister` 标明数据实际对应的前序 AP 读。WAIT 和普通 DP 读保留在途请求，RDBUFF 取走结果，RESEND 引用此前返回的 AP 结果。后续写入、复位或传输损坏会清除在途关联。缺失前文时显示 `unknown`。
- `errors` 中的 `requestParity`、`stop`、`park`、`ack`、`fault`、`dataParity` 和 `truncated` 分别表示请求校验、固定格式、非法应答、目标故障、数据校验及采集截断问题。WAIT 可正常重试，单独计数。只有一条双向逻辑线时无法区分实际驱动方、浮空或总线争用。

## JTAG

按 [Intel 的 IEEE 1149.1 TAP 时序说明](https://cdrdv2-public.intel.com/654879/cyc2_cii51014.pdf#page=8)和 [Arm IHI 0031G 第 B3 章](https://documentation-service.arm.com/static/622222b2e6f58973271ebc21#page=87)跟踪 16 个状态。连续至少五次 TCK 上升沿观察到 TMS 为高时锁定 Test-Logic-Reset，忽略此前未知状态的前缀，并报告 `skippedCycles`。若整段都缺少复位序列，按 Run-Test/Idle 起步，返回 `initialState=assumedIdle`、`synchronized=false` 并限制自动识别评分。

示例先复位，再通过 DR 移出 32 位 `0x03822093`，随后 IR 移入 6 位 `0x3F`，最后移入 1 位 DR。起点依次为 5、105、485、595，事件的 `kind` 依次为 `reset`、`dr`、`ir`、`dr`。

- TMS 决定上升沿之后的状态。在 Shift-IR 或 Shift-DR 时，退出移位的最后一拍也计入数据。暂停后继续同一条扫描，`pauses` 统计暂停次数。事件覆盖第一次至最后一次移位，保留中间暂停的时间跨度。尚未到达 Update 的扫描标记 `updated=false` 和 `truncated`。
- `bits` 为完整移位长度。`tdi` 和 `tdo` 以最先移入、移出的位作为最低位，`bytes` 是按时间顺序打包的 TDO 字节。每个方向只保留前 256 位，`shownBits` 与 `previewLimited` 说明预览是否完整。若上一次更新的 IR 在此范围内，DR 事件还会给出 `instruction`。不假设器件的具体指令编码。
- `capture01` 检查 IR 输出最低两位是否为二进制 01。若复位后未更新 IR 且 DR 长度是 32 的整数倍，检查每个字的固定位和厂商编码，吻合时提供 `idcode` 候选。单字同时显示 `version`、`part`、`manufacturerCode`。无复位证据或已经写过 IR 时仅给 `idcodeCandidate`，标记 `shapeOnly`。该启发式检查不识别混合 BYPASS 的设备链，也不能证明芯片身份。字段布局与示例值参见 [AMD UG570](https://www.amd.com/content/dam/xilinx/support/documents/user_guides/ug570-ultrascale-configuration.pdf)。

## 离线测试

运行 `bash ScopeDesk/test.sh` 后可执行 `build/ScopeDesk/test-DebugPort --large`。测试按独立的请求位串和 TMS 路径构造电平，覆盖换向、奇偶与应答异常、读值关联、暂停恢复、链式 ID、截断、流式输出以及 200 万点噪声和长扫描。未使用真实探针。
