# NEC 红外与 WS2812

## NEC

输入是**解调后的低有效信号**，高电平空闲。高有效接收头可手动反相。采样率至少 20 kS/s。解码器不恢复载波。以约 9 ms 低脉冲和 4.5 ms 间隔定位报文，每字节低位先行。地址两字节互补时按 8 位标准地址报告，否则作为 16 位扩展地址。扩展地址与损坏的标准地址存在歧义，命令与其反码必须一致。检测到 2.25 ms 短间隔时按重复码处理，在前一有效帧或重复码起点后 75 至 150 ms 内才继承命令。孤立重复码、截断、缺少尾脉冲、命令反码错误会标记在事件中。

解码采用约 ±24% 的时长容差，额外允许一个样点的量化误差。依据见 [Microchip AN2933 第 8 页](https://ww1.microchip.com/downloads/en/Appnotes/AN2933-DC-Motor-Control-with-Touch-Interface-and-IR00002933A.pdf#page=8)、[Infineon AN2023-03](https://www.infineon.com/assets/row/public/documents/24/42/infineon-an2023-03-infrared-remote-control-and-saving-last-speed-setting-applicationnotes-en.pdf#page=3) 和 [TI RemoTI 重复码时序](https://www.ti.com/lit/an/swra323/swra323.pdf#page=5)。内置示例为 1 MS/s，地址 0x10、命令 0x42，后跟一次重复码。

## WS2812

选择 DIN 数据，低电平空闲，至少 8 MS/s，推荐 20 MS/s 以上。按高脉冲宽度判断比特，每 24 位输出一个像素，高位在前。事件值为 #RRGGBB，原始字节仍按线上 G、R、B 顺序。第一个像素从 1 开始，长低电平后重新编号。每个像素检查高脉冲时长和相邻上升沿间隔，短尾部标为截断。速率使用连续数据内的位周期估算。

兼容多种时序的解码容差会比具体型号的数据手册宽。50 µs 及以上低电平视为分帧间隔，其中不超过 280 µs 的间隔单独计入 `shortResets`。未见前置复位时，`aligned=false` 表示首像素的字边界未经确认。解码成功不能验证某个版本的器件会正确锁存。依据见 [Worldsemi WS2812B-V5/W 数据手册第 3 页](https://www.world-semi.com/web/userfiles/productfile/WS2812B_V5WDatasheet_V6.1_EN.pdf#page=3) 和[各版本的时序差异](https://www.hardwarebook.info/Addressable_RGB_LEDs)。内置示例为 20 MS/s、800 kbit/s，包含四个像素和复位间隔。
