# SWO 与 ITM 追踪解码

`swo` 读取选区内一路数字波形，默认 A0。适用于单一 ITM/DWT 源直接输出到 SWO 的场景。采样率决定线路时间，必须已知。分析全程离线，不连接或配置目标板。

## 线路与速率

`swoEncoding` 选择物理编码。`baud` 按每秒数据位数设置，留空自动估计。两种编码都从每个字节的最低位开始，具体电平见 [Arm CoreSight Components TRM 的 SWO 物理协议表](https://support.arm.com/documentation/ddi0314/h/Serial-Wire-Output/SWO-trace-port/Physical-pin-protocol)。

| 编码 | 空闲和帧格式 | 每位最低采样数 | 自动估计 |
| --- | --- | --- | --- |
| `nrz`（默认） | 高空闲，UART 8N1 | 4 | 优先测量同步包前五个连续零字节的 50 位总时长，否则从边沿间隔估计 |
| `manchester` | 低空闲，高低起始，1 至 8 字节，低低停止。高低为 1，低高为 0 | 8 | 用边沿间隔拟合半位和整位时长，按每一位的中点边沿校正采样位置 |

`details.baudSource` 标出 `specified`、`sync` 或 `edges`，`samplesPerBit` 为每位采样数。曼彻斯特的 `groups` 只计完整有效组，各组之间可以跨越 ITM 包边界。截断、长空闲或高度重复数据可能导致自动估速失败或出现倍频，已知线路速率时可手动指定。`confidence` 综合线路质量、同步、有效源包、端口 0 文本和错误比例，只用作候选排序。

## 事件与字段

包格式依据 [Armv7-M 架构手册 DDI 0403E.e 附录 D4.2](https://www.pjrc.com/teensy/DDI0403Ee_arm_v7m_ref_manual.pdf#page=782) 与 [D4.3 的 DWT 定义](https://www.pjrc.com/teensy/DDI0403Ee_arm_v7m_ref_manual.pdf#page=790)。另见 [Arm 官方架构手册](https://documentation-service.arm.com/static/5f8fedcbf86e16515cdbf30f#page=934)。事件的 `first` 和 `count` 定位到选区内的线路样点，`bytes` 保存按传输顺序排列的载荷，不含 `fields.header`。`offset`、`limit` 以事件为单位。换页保留前文的同步和端口状态，统计覆盖整个选区。

| 事件 | 解释 |
| --- | --- |
| `sync` | 至少 5 个 `00` 后接 `80`，`zeroBytes` 给出零字节数。同步后端口页归零 |
| `stimulus` | 软件刺激包。`port` 为页号乘 32 再加源编号。`value` 为 1、2 或 4 字节的小端值，整包可打印时给出 `text` |
| `extension` | 短软件源扩展设置 `page`。其他扩展保留 `source` 和 `extension` 数值 |
| `hardware` | DWT 的 `sourceID`、`type`、`value`。支持事件计数器标志、异常号及进入退出动作、PC 采样、睡眠、比较器编号、PC、地址低位和数据读写值 |
| `localTimestamp` | `LTS1` 或 `LTS2` 的 `deltaTicks` 为本地时间戳增量。`tc` 为 0、1、2、3 时依次表示同步、时间戳延迟、数据延迟、两者均延迟 |
| `globalTimestamp` | `GTS1` 给出 `lowBits`、`bitCount`、`clockChanged`、`wrap`。`GTS2` 给出 `highBits` 及时间戳总宽 `timestampWidth`（48 或 64 位） |
| `overflow` | ITM 报告追踪信息丢失，计入错误。不能由此计算确切丢包数 |
| `partial`、`reserved`、`transport` | 包未收全、保留头或线路错误。`errors` 可进一步区分 `truncated`、`framing`、`break`、`manchester`、`missingStop` 等 |

`details.ports` 按数字顺序列出出现过的软件端口。`text0` 是端口 0 的 ASCII 预览，允许制表符和换行，最多展示 256 字节。`text0Bytes` 是符合条件的总字节数，`text0Truncated` 指示预览是否截断。若有整包未通过文本检查，其字节数计入 `binary0Bytes`。预览会跨过其他端口、二进制包和错误，逐包分析请检查事件及原始载荷。

## 解读边界

- 允许从无同步的选区尝试解包。初始按端口页 0 解释，`fields.synchronized=false` 表示该包之前尚未观察到有效同步，或上一次同步后发生了解码错误。选区从包中间开始时，请优先参考下次同步后的事件。
- 识别按字节对齐的 ITM 同步。未实现非字节对齐重排、TPIU 多源帧分离、ETM 指令流和符号表映射。DWT 的部分地址保持为低位值。
- 线路采样时钟与目标追踪时钟相互独立。时间戳按原始计数和分段字段呈现，不推算目标时钟频率、绝对时间或缺失的全局高位。

离线示例在 10 MS/s 下生成 1 Mbit/s 的 NRZ 信号，依次包含同步、端口 0 的 `ScopeDesk SWO\r\n`、本地时间戳、端口 2 的 `0x1234`、异常 15 进入和增量 201 的时间戳，共 20 个事件。[TracePortTests](../Tests/TracePortTests.swift) 覆盖两种编码、全部组长度、非整数采样比、截断与错误恢复、分页、流式传递和 200 万样点。追加 `--extended` 可运行 2,000 组确定性噪声测试。
