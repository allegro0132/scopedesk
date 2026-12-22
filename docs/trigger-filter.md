# PXIe-5160 双输入型号的模拟触发滤波

ScopeDesk 在通道的模拟设置预览和 [TRIG 预览](../ScopeDesk/Docs/Acquisition.md)中列出 DAC L 和 DAC H。三个候选方案共用一份通过校验的表和当前输入草稿。切换表格不会更改采集计划，也不提供写寄存器的接口。既有硬件沿采集仍沿用已验证的未滤波路径。

## 输入与比较器

CH0、CH1 的输入继电器和触发滤波分别由两个控制器选择。TRIG 是比较器专用接口，使用独立的阻抗和耦合控制，不参与波形采集。下表的编号限于本项目核对的 NI-SCOPE 26.8 内部实现，不是公开 API 的参数。

|触发设置|内部选择值|模式|比较器中心|相对请求的路由方向|
|---|---:|---:|---|---|
|不滤波|10050|1|校准偏置|相同|
|TRIG 交流|10045|2|零|相同|
|低频抑制|10075|3|零|相同|
|高频抑制|10067|4|校准偏置|相反|
|TRIG 交流与高频抑制|10477|6|校准偏置|相同|

TRIG 交流与低频抑制没有对应的组合。高频抑制保留表中两组门限键，反转电平换算方向。实现分别计算上下门限，保留原有的数字迟滞余量。DAC H 的码值可以比 DAC L 小，不能按码值排序来推断电压或实际沿向。

## 离线校验

- [C/C++ 计算器](../Shared/Headers/TomicTriggerFilter.h)限定输入类型、量程、带宽、偏置、门限和迟滞。CH0、CH1 使用双输入模式 4 的表，TRIG 从其专用表项读取。
- [原库对照](../tools/trace_trigger_filter.py)用 Unicorn 执行本地 NI 26.8 的通道选择、偏置、量程、比较器和虚拟提交。各输入填写不同的值，避免读取错通道仍得到同样结果。核对校准键、阈值、位掩码、模拟串口字、方向和等待顺序。提交对照在固定的虚拟采集配置下运行，不预测继电器物理稳定时间。
- [模拟表结果](trigger-filter-ni.json)与[加入两张卡的历史表后得到的结果](trigger-filter-cards.json)各按表统计。每张表 136 个方案、68 次输入核查、22 次触发路由提交。后一个文件的 v100-A 和 v100-B 源自存档，不能当作当前连接或实时测量。结果仅含计数与摘要。
- [Swift 测试](../tests/BNCPreviewTests.swift)逐级检查默认和指定迟滞，比较未滤波方案与原来计算的 DAC 值，拒绝跨卡 TRIG 参数、无效通道和超范围电平。

在已准备本地 NI 库、Python 环境和两份存档的开发目录运行下列命令。单独运行 `bash test.sh --ni` 中的滤波用例只依赖模拟表。

```bash
mkdir -p build/tests
xcrun --sdk macosx clang++ -std=c++17 -Wall -Wextra -Werror -O1 tests/tomic_trigger_filter.cpp -o build/tests/tomic_trigger_filter
build/tests/tomic_trigger_filter
build/scope-venv/bin/python -B tools/trace_trigger_filter.py build/ni-linux build/tests/tomic_trigger_filter \
    --table build/verified-v100/v100-A-calibration.json \
    --table build/verified-v100/v100-B-calibration.json > build/tests/filter-cards.json
cmp docs/trigger-filter-cards.json build/tests/filter-cards.json
```

本次对照没有启用 PFI、加载新路由或向卡发送触发设置。物理滤波带宽、外部沿向、抖动和电压精度仍需合适的外部参考。
