# 高阻输入的小信号档

v126 在签名 PXIeHost 内的 ScopeDesk 中增加 0.1、0.2、0.5 Vpp。三档采用 1 MΩ 和直流耦合，输入 0、1 共用量程与带宽。A、B 可以选不同设置。此处记录的是离线验证，尚未证明实卡在小信号档的零点、带宽、增益或触发灵敏度。

## 在面板中选择

保持外部线缆断开。准备两张卡、读取各自的校准表、调整并回读 ADC 后，在前端验证里选择本卡量程和 20、175 或 300 MHz。只有校验通过的设置才能用于采集。300 MHz 对应全带宽的硬件选择码。面板显示的带宽是设置值。

| 量程 | 居中接收的门限幅度 | 步长 | 机内阶跃触发的可选电平 | 固定偏置每格 |
|---|---|---|---|---|
| 100 mVpp | 10 至 25 mV | 1 mV | 0 mV | 3.125 mV |
| 200 mVpp | 20 至 50 mV | 1 mV | −5、0、+5 mV | 6.25 mV |
| 500 mVpp | 50 至 125 mV | 5 mV | −20 至 +20 mV，每 5 mV | 15.625 mV |

- [等待两次边沿](input.md)和[静默检查](sense.md)允许正负门限，按输入和方向选择。驱动拒绝非整数毫伏的选择，避免两个请求落到同一个舍入值。
- [机内阶跃](analog.md)只开放门限绝对值不超过量程 4% 的 5 mV 档。v126 的[双卡共触发](paired.md)仍限定两卡都使用 1 Vpp 和 20 MHz。机内阶跃和居中接收使用不同的触发条件。
- [本地参考双段](manual.md)和[按前端设置录制](front-stream.md)可以分别设置两个输入的固定偏置。每路从 −4 到 +4 格，共 81 种组合。偏置不超出前端测试已走过的区间。保留原始 ADC 码和校准表来源。
- 这三档不能给早于 v126 的报告补写。选择超出范围的档位、改变偏置标签、替换校准表或申请不适用的触发门限都会失败。

## 硬件控制与离线复核

从 v108 实测的两份数值表分别计算各路偏置 DAC、增益、输入补偿、触发及复位门限。带宽的选择位和量程合成一个 37 位调理字。下表逐项核对了 NI 原驱动在模型中发出的字，避免把滤波前的量程常量当成最终值。

| 量程 | 20 MHz | 175 MHz | 全带宽 |
|---|---|---|---|
| 100 mVpp | `0x10431f56dc` | `0x10831f56dc` | `0x10031f56dc` |
| 200 mVpp | `0x8491f56dc` | `0x8891f56dc` | `0x8091f56dc` |
| 500 mVpp | `0x4511f56dc` | `0x4911f56dc` | `0x4111f56dc` |

- [NI 串行事务对照](small-ni.json)覆盖两卡共 888 次设置，其中机内阶跃 312 次，居中门限 576 次。共比较 62,604 个寄存器操作和等待步骤。
- [完整门限对照](small-levels.json)另用 NI 的计算函数核对两卡共 3,024 个居中门限配置。每张卡在每种带宽下分别支持 128、248、128 项。这个对照只执行计算部分。
- [偏置与缩放对照](small-positions.json)覆盖 1,458 对偏置和 331,776 个码值。DAC 量化造成的最大理论偏差分别约 0.0088、0.0103 mV。该偏差只描述数值舍入。实物输入误差还取决于模拟前端和校准条件。

已有本机 NI 驱动离线分析环境和历史表时，运行以下命令可重建对照。它们仅访问本地文件和 CPU 模型，不打开设备。

```sh
python3 -B tests/verify_ranges.py build/tests/preflight_analog build/verified-v108 --version 108
build/scope-venv/bin/python -B tools/trace_presets.py build/ni-linux --session 108 --archive build/verified-v108 --small --bus
build/scope-venv/bin/python -B tools/trace_sense.py build/ni-linux --session 108 --archive build/verified-v108 --small
build/scope-venv/bin/python -B tools/trace_positions.py build/ni-linux build/verified-v108 --session 108 --small
```

独立运行 Mac 采集和回放程序无需 NI 的 Linux 文件。没有用这些测试结果校正 BNC 电压或认定物理通道顺序。
