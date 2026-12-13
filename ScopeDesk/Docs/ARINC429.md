# ARINC 429 民用航电波形解码

`arinc429` 被动读取已有的双极性归零波形（BPRZ）。解码核心使用同一采样时基下的两条脉冲标志。`data` 在正脉冲期间为高，`secondary` 在负脉冲期间为高。也可从一条三电平波形的上下阈值提取这两条标志。请先核对数据来源给出的极性和时基。

| 正标志 | 负标志 | 解释 |
| --- | --- | --- |
| 0 | 0 | NULL，位内归零或字间空闲 |
| 1 | 0 | 逻辑 1 |
| 0 | 1 | 逻辑 0 |
| 1 | 1 | 无效，标记 `bothActive` |

**奇校验不能判定极性。** 交换正负标志会使 32 个逻辑位全部取反。原字若有奇数个 1，新字仍有奇数个 1。两种极性的时序和校验结果可以完全一样。因此结果含 `details.ambiguity=polarity`，即使置信度很高也应通过已知字样或记录来源核对通道。示例交换后，首个标签从 `012` 变为 `365`。

## 离线示例

示例使用 A0 正脉冲、A1 负脉冲，采样率 2 MS/s，速率 100 kbit/s。每位 20 点，前 10 点表示位值，后 10 点归零。总长 2960 点，含 4 个 640 点的字。字间空闲为 80 点，4 个字均通过奇校验。

| 起始点 | 八进制标签 | SDI | 数据字段 | SSM | `word` |
| ---: | --- | ---: | --- | ---: | --- |
| 80 | `012` | 1 | `0x12345` | 3 | `0xE48D150A` |
| 800 | `203` | 2 | `0x00056` | 0 | `0x80015A83` |
| 1520 | `275` | 3 | `0x40000` | 2 | `0xD00003BD` |
| 2240 | `005` | 0 | `0x1FFFF` | 1 | `0xA7FFFC05` |

用 `offset=0`、`limit=1` 读取首字，可核对 `bytes=[10,21,141,228]` 和 `fields.wireBits=00001010101010001011000100100111`。用事件的 `first`、`count` 定位原始波形。`limit=0` 只保留统计，分页和流式导出使用同一套解码逻辑。

## 位序和字段

按常见的 8+2+19+2+1 布局，先发标签的最高位，随后各字段按最低位在前传输。按规范字段编号，线序是 8 到 1，接着 9 到 32。参见 [UEI DNx-429-516 手册第 13 页](https://www.ueidaq.com/uploads/dnx-429-516-manual.pdf#page=13)和 [Teledyne LeCroy 航电协议解码手册第 18 页](https://cdn.teledynelecroy.com/files/manuals/avionics-tdme-im.pdf#page=18)。

- `wireBits` 按时间顺序记录位值，不确定的位标记为 `?`。`word` 将数值标签放到最低字节，位 32 放到最高位。`bytes` 按该整数的小端字节序存放，首字节直接是标签的数值。切勿再把首字节的位序反转一次。
- `label` 是保留前导零的三位八进制字符串，`labelDecimal` 为同一标签的十进制值。`sdi` 对应位 9…10，`data` 和 `dataUnsigned` 对应位 11…29，`ssm` 对应位 30…31。`parity` 为第 32 位，`parityOK` 检查整个字中 1 的个数是否为奇数。
- 无错误字同时给出几种可核对的解释。`signed19` 将 19 位数据按补码解释。若高 3 位和低 4 组半字节都符合十进制数字范围，`bcdDigits` 给出 5 位候选数码。`ssmBNR`、`ssmBCD` 分别按常见二进制和十进制格式解释相同的状态位。例如 SSM 为 3 时，前者表示正常运行，后者可表示负号或相应方向。
- 这些候选解释不确定实际编码、有效位数、比例、方向或单位。某些格式还会复用 SDI 位。需结合设备的标签定义和接口文件解释，参见 [SAE ARINC 429 Part 1 规范目录](https://saemobilus.sae.org/standards/arinc429p1-19-429p1-19-digital-information-transfer-system-dits-part-1-functional-description-electrical-interfaces-label-assignments-word-formats)。

## 速率、字间隔和异常

可省略 `baud` 自动估计，或手动指定低速 12000…14500 bit/s、高速 99000…101000 bit/s。每位至少需要 6 个采样点。自动模式在两个速度范围内比较相邻脉冲起点的间隔，剔除空闲和明显畸形的脉冲，至少需要 3 个可用间隔。一段选区只估计一种速率。`baudSource` 分别为 `edges` 或 `specified`，`noTiming` 表示缺少可靠时序。短选区可手动指定已知速率重查。

一个字连续传送 32 位，字与字之间应有至少 4 个位周期的 NULL。速率、归零方式、字间隔与奇校验依据 [Alta ARINC 429 技术概览第 5–9 页](https://www.altadt.com/download/arinc-tutorial-and-reference/#page=5)。事件从首个脉冲开始，包含末位的归零时间，不含字间空闲。`gapBeforeBits` 从前一字末位的起点量到本字首位起点，再扣除一个位周期。`meanPulseSamples` 为平均有效脉宽，`meanDuty` 是其相对位周期的比值。

| 诊断 | 含义 |
| --- | --- |
| `pulseWidth`、`bitTiming` | 有效脉宽偏离半位，或相邻起点间距偏离一位。两项容差分别为 0.15 位和 0.10 位，最小均为 1.1 个样点。 |
| `bothActive`、`missingReturn` | 两标志重叠、极性切换前未归零、脉冲占满一位或末尾未观测到归零。 |
| `missingPulse`、`wordLength` | 字内存在缺失脉冲的迹象，或连续位数不足 32。解析器不补位。 |
| `shortGap` | 当前字前的空闲不足 4 位，允许约 0.10 位或 1.1 个样点的量化偏差。 |
| `partialStart`、`truncated` | 选区可能从一个字中间开始，或在字结束前停止。 |
| `parity` | 位值确定，但没有通过奇校验。 |

`kind=word` 表示取得 32 个可判定位，仍应查看 `errors`。`partial` 保留可见位串，省略不可靠的字段。`details.words` 统计可判定的完整字，`validWords` 只统计无错误字。`parityErrors` 和 `shortGaps` 分别计数。单个有效字的置信度上限为 0.68，连续出现多个通过时序、间隔和校验检查的字才给出高分。采样容差和评分用于离线筛查，不作电气合规性判定。

## 独立验证

仓库根目录执行以下命令。测试含独立字向量、两档速率与边界、非整数采样时基、边沿偏移、正负互换、错误和截断、非协议波形、流式导出及 200 万点分页。

```bash
bash <<'BASH'
source ScopeDesk/swift.sh
"${compiler[@]}" "${base[@]}" ScopeDesk/Logic/{LogicTypes,ARINC429}.swift \
    ScopeDesk/Tests/ARINC429Tests.swift -o "$out/test-ARINC429-private"
"$out/test-ARINC429-private"
BASH
```
