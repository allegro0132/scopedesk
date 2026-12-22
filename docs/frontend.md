# PXIe-5160 前端档位预检

已接入录制的[每路 AC 或 DC 选择](coupling.md)适用于本地参考、单卡流和双段硬件边沿接收。[按输入选择端接](termination.md)适用于本地参考、单卡流和固定偏置硬件边沿。

命令 `front-plan` 仅读本地配置，不枚举设备、不调用 DriverKit。它将启用的输入逐一换算为 5160 的候选设置。例子使用默认配置，或者用面板保存的配置替换 `inputs.json`。

```sh
scope=/Applications/PXIeHost.app/Contents/MacOS/PXIeHost
"$scope" example > inputs.json
"$scope" front-plan inputs.json
```

`requested` 是用户选择。`maximumAbsOffsetV` 是此阻抗与满量程下允许的偏置绝对值。`applied`、`calibrated`、`physicalChannelsVerified`、`offsetDACResolved` 均为假。[固定启动序列](tomic.md)之后，签名宿主的[断线模拟自检](analog.md#v103-断线前端的四个量程)在 v103 为每卡提供 1、2、5 或 10 Vpp 高阻直流、20 MHz。v135 起可选[十档高阻直流量程和三个带宽档](20-50v.md)。仅对本次绑定中读取并校验的本卡校准表计算 DAC 控制量。各档位的实测覆盖及失败点见采集记录。量程和前端数字编码无法替代分板、分通道、分档位的校准系数。已离线核对[双通道校准键](calibration.md)与原厂逻辑表。

## 可选项与数据来源

本机的 PCI 标识是 `1093:c4c4`，子系统 `1093:76d0`。NI 专家库以 `0x76d0c4c4` 作为设备键。允许的输入组合以 [NI 5160 规格表 3 和 4](https://download.ni.com/support/manuals/374020h.pdf#page=4) 为边界。1 MΩ 有十档，50 Ω 仅有前七档。5 Vpp 配 50 Ω 仅允许零偏置。底层返回长度 10 的两张偏置表，50 Ω 表末尾三个零不能据此开放更高量程。

| 设置 | 原厂内核参数 |
|---|---|
| 50、100、200、500 mVpp | 30、27、24、20 |
| 1、2、5 Vpp | 17、14、10 |
| 10、20、50 Vpp | 7、4、0 |
| 20 MHz、175 MHz、不加限带滤波 | 6、15、1 MΩ 用 18、50 Ω 用 19 |
| DC、AC | 0、1 |

全带宽编号仅表示限带滤波的选择，实际模拟带宽还取决于输入阻抗与量程，参见 [NI 带宽表 5 和 6](https://download.ni.com/support/manuals/374020h.pdf#page=5)。库中的耦合枚举 10050、10045 与 [NI 的 DC、AC 标识](https://www.ni.com/docs/en-US/bundle/ni-daqmx-labview-api-ref/page/resource/objmgr/daqmx-rc/daqmx-trigger/attr3125.html) 对应。内核字段取自专家库实际转换结果。公开 `niScope.h` 的 API 编号属于另一层，不能直接传给该字段。

## 可重现的离线核对

1. [仿真程序](../tools/trace_frontend.py)对本地 NI-SCOPE 26.8 包和专家库校验散列。在 Unicorn 内运行 `tTomicAttributes` 的型号分支，公共初始化阶段只提供预分配的空向量。读取阻抗、量程、偏置上限、带宽及耦合。错误状态直接返回。对照设备键 `0x7658c4c4` 的通用表全带宽编号为 21，目标的通用表为 19。v89 又执行[阻抗相关处理](../tools/trace_bandwidth.py)。目标属性偏移 `0x1a9d8` 和 `0x1a9e8` 的两个标量分别为 300 和 500 MHz。专家库 `0x372440` 在 1 MΩ 全带宽下将 500 MHz、编号 19 改成 300 MHz、编号 18。其余五个组合不变。重新跑过两种阻抗和全部虚拟总线组合后，修正了 20 行的档位编号，串行调理字没有变化。
2. 在[虚拟总线](../tools/trace_capture.py)上按初始状态分别运行单通道与成组提交。每次均重建模拟设备，偏置保持 `0x8000`，不提供校准数据。17 个阻抗和量程组合乘以 2 种耦合、3 种滤波，共 102 组。两个通道、两种提交入口共 408 次。比较串行写、状态读取、等待、锁存器和不变的另一通道。成组提交的全局数字滤波设置不进入预检。
3. `virtualWord37` 是本次仿真的最后一个 37 位调理字。寄存器镜像与串行值的 37 位顺序相反。`localLatch` 是归一化至单通道的两位锁存值。`firstTimerUS` 是首次请求的定时值。50 Ω 转换有两阶段，并包含额外的等待。上述字段不描述通用的状态转换序列。只修改带宽时曾观察到镜像已变而没有发出串行帧，不能用预检结果推断物理端子已经生效。
4. [原厂输出摘要表](../tests/tomic-frontend.json)只存数值结果。普通回归使用它检查 Swift 预检，不要求 NI 软件或仿真器。具有本地分析环境时可用以下命令复现。

```sh
build/scope-venv/bin/python -B tools/trace_frontend.py build/ni-linux > build/front-check.json
cmp tests/tomic-frontend.json build/front-check.json
python3 -B tests/verify_frontend.py build/tests/cli
```

## 按输入选择量程与带宽

v149 起，ScopeDesk 前端自检可勾选「分别设置两路输入」，依次选择输入 0、1 的量程和带宽。保持外部端口断开，两张卡分别通过校准表和四个 ADC 核心的微调核验后，再做各自的七帧自检。自动准备的默认设置仍为每卡两路同档。

| 选择 | 值 |
|---|---|
| 1 MΩ DC 峰峰量程 | 50、100、200、500 mV 和 1、2、5、10、20、50 V |
| 预检带宽 | 20、175 或 300 MHz |
| 机内阶跃 | 每路各自量程的 ±1/8 |
| 通过条件 | 两组 FIFO 响应可区分、偏置与补偿码匹配、控制器恢复 |

下面的离线说明以 A 卡为例。若已在 ScopeDesk 执行过本轮前端自检，不要从命令行重复触发。只允许用签名宿主并保持外部线缆断开。

```sh
PXIeHost front-test-a-once <A-ID> 50 175 50000 300
```

这里输入 0 为 50 mVpp、175 MHz，输入 1 为 50 Vpp、300 MHz。两个输入相同时只保留第一组参数。30 种单档继续使用原选择值。其余 870 种组合由两个序号编码，每个序号先按带宽、再按上表量程升序排列，从 0 开始。选择值为 `0xd000 + 30 × 序号0 + 序号1`。双档结果保存 `AnalogSweep` 和四个分路量程、带宽字段。驱动在两路表项和所有码值通过核验后才允许写入。每路使用自己的带宽表、量程、补偿档和偏置码。v149 只执行自检，后续录制需使用支持该路径的版本。

[NI 原代码离线核对](split-bus.json)使用 v108 保存的两张卡的数值表，每卡 900 个组合，共核对 127,800 项命令和延时。模拟 PCI 测试覆盖 6,300 帧、2,416 次中断及全部 65,536 个低位选择值。Swift 与 Python 分别拒绝 15,840 和 71,776 个错误样本。未接外部源，无法由机内响应证明端子编号、实际带宽或增益精度。

```sh
build/scope-venv/bin/python -B tools/trace_split_sweep.py build/ni-linux build/verified-v108 --session 108 --bus
```
