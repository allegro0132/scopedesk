# NEC infrared and WS2812

## NEC

Use a **demodulated, active-low signal** that idles high. Manually invert active-high receivers. The minimum sample rate is 20 kS/s. Carrier recovery is outside this decoder's scope. A low pulse of about 9 ms followed by a 4.5 ms gap locates a message. Bytes are LSB first. Complementary address bytes give a standard 8-bit address. Other pairs give an extended 16-bit address, which can be ambiguous with damage to a standard address. The command and its complement must agree. A shorter 2.25 ms gap identifies a repeat. It inherits the command only if it starts 75…150 ms after the preceding valid frame or repeat start. Events flag isolated repeats, clipping, missing trailing pulses and command complement errors.

The decoder allows about ±24% duration tolerance plus one sample of quantization error. See [Microchip AN2933, page 8](https://ww1.microchip.com/downloads/en/Appnotes/AN2933-DC-Motor-Control-with-Touch-Interface-and-IR00002933A.pdf#page=8), [Infineon AN2023-03](https://www.infineon.com/assets/row/public/documents/24/42/infineon-an2023-03-infrared-remote-control-and-saving-last-speed-setting-applicationnotes-en.pdf#page=3) and [TI RemoTI repeat timing](https://www.ti.com/lit/an/swra323/swra323.pdf#page=5). The 1 MS/s demo has address 0x10, command 0x42 and one repeat.

## WS2812

Select low-idle DIN at a minimum of 8 MS/s, preferably 20 MS/s or faster. High pulse duration determines each bit. Every 24 bits, MSB first, yield one pixel. The event value is #RRGGBB while raw bytes retain G, R, B wire order. Pixel numbering starts at 1 and restarts after a long low. Each pixel is checked for high pulse duration and spacing between rising edges. Short tails are marked truncated. Rate estimation uses bit periods in continuous data.

The tolerance spans several timing variants and can be wider than one device's data sheet. A low lasting at least 50 µs separates frames. Separators no longer than 280 µs also count toward `shortResets`. Without an observed leading reset, `aligned=false` means the first pixel boundary is unconfirmed. Successful decoding cannot establish correct latching on a particular revision. See [Worldsemi WS2812B-V5/W data sheet, page 3](https://www.world-semi.com/web/userfiles/productfile/WS2812B_V5WDatasheet_V6.1_EN.pdf#page=3) and [timing differences between revisions](https://www.hardwarebook.info/Addressable_RGB_LEDs). The 20 MS/s, 800 kbit/s demo contains four pixels and a reset interval.
