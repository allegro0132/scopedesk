# PXIe-5160 双通道版主 FPGA

适用范围为本机的两张 `1093:c4c4 / 1093:76d0`、rev 0、BAR0 256 KiB、Gen1 ×4。以下偏移来自固定版本软件的静态互操作分析。未经核对不能用于其他型号、固件或 NI 驱动版本。NI 没有在此项目中提供 5160 的正式底层编程手册。

## 可重复的离线核对

运行 `python3 tools/inspect_niscope.py --urls` 列出 [NI 的 Linux 软件包索引](https://download.ni.com/ni-linux-desktop/2026/Q4/deb/ni/jammy/dists/jammy/ni/binary-amd64/Packages)中用到的四个包。用户在有权使用的前提下，将原始 DEB 保存在 `build/ni-linux/`。默认的设备枚举、示波器面板和离线单元测试都不要求这些包。

```sh
python3 tools/inspect_niscope.py
python3 tools/inspect_niscope.py --firmware-out build/5162.cfg
build/PXIeHost firmware build/5162.cfg
bash test.sh --ni --sanitize
```

脚本会核对整个包的大小和 SHA-256，再按名单解析普通文件。只在显式给出输出名时提取一份主映像，已有文件不会被覆盖。无需安装、加载或执行 Linux 程序。厂商包、生成的映像和含映像的开发签名包应只保留在本地，不随源代码分发。

| 文件 | 用途 | 地址记法 |
| --- | --- | --- |
| `libnihsddd.so` | 型号、属性和映像选择 | ELF 虚拟地址 |
| `libnihsdru.so.26.8.0` | 路径组合、文件解析、驱动请求 | ELF 虚拟地址 |
| `nihsdrk-bin.o_shipped` | Topaz、CHInCh 和采集控制 | 默认相对 `.text`。文件偏移 `0x70`。`.export` 文件偏移 `0x35c400` |
| `nipalk-bin.o_shipped` | 超时单位 | 单独列出节名 |

NI-SCOPE MX 为 `26.8.0.49388-0+f236`，NI-PAL DKMS 为 `26.8.0.49360-0+f208`。脚本中的断言定位关键指令、字段和常量。人工确认的调用关系记录在下文，离线断言只能对特定二进制做回归检查。

## 识别映像

1. `niscope_mx.inf` 和 `niScopeRegistration.mir` 把子系统 `76d01093` 和设备键 `76d0c4c4` 对应到 5160 两通道型号。`.text+0xcef86` 及 `+0xcefa2` 的两个分支同去 `+0xcf660`。
2. 数据字典 `CNIHSDPXIe51602CH::InitializeInstance` 从 `0x3e440` 开始。`0x3e4c3` 写设备键，`0x3e52b` 引用型号，`0x3e597` 到 `0x3e5ad` 设置成员 `+0x480`，字符串为 `ni5162/5162`。`0x6c6c8` 把它对应到 `Main FPGA Path`，属性 `0xb8c00101`。
3. 用户态库 `0x11ae87` 读这个属性，`0x11b295`、`0x11b2c9` 添加目录和扩展名。实际相对路径为 `fpgaFiles/ni5162/5162.cfg`。`0x11b610` 一带的初始化路径经 `0x179df0` 发出 `0x74` 请求。`0x155ce0` 读大端字段，`0x155d30` 解析描述，`0x155be0` 保留负载原字节。
4. 文件总长 5,926,700 字节。前 36 字节作为 9 个大端 UInt32 读取。传输从偏移 36 开始，到文件末尾结束。文件头的 `0x21031610` 在这里仅作为头字段匹配。

```text
dfc00006 00000024 005a6f08 4f68696f dfc00001
00000001 00020000 21031610 00000200
```

| 范围 | SHA-256 |
| --- | --- |
| 全文件 | `e9fabe7927df70d8e16fb13f7592c16a4cebbb4d6b7a232227e05a1f5bf87eff` |
| 5,926,664 字节负载 | `4036dac43f09ddb00cf57e23d8ac3c83b5249456ac6332a037e637060c4b87e3` |

同包 `ni5155/5155.cfg` 的总长和 Ohio 字相同，实际内容不同。单独校验型号字符串、长度或 Ohio 都不足以选映像。`tools/prepare_topaz.py` 校验完整内容，`sign.py` 再校验最终 arm64 Mach-O 只读 `__TEXT,__pxiecfg` 中唯一一份映像。客户端接口不接受文件路径、字节流、寄存器位置或寄存器值。

## 冷启动协议

NI 的 `.text+0xd8bf0` 分派请求。`0x73` 进入 `+0xd59a0`，建立接口和寄存器映射。Mac 实现只使用必要子集，省略该路径中对 DMA 地址模式的设置和对 EEPROM 的访问。`0x74` 的 Topaz 主流程位于 `+0xd7bb0`，要求一个映像。下表是该路径所需的 BAR0 字节偏移。每次 32 位访问都在驱动侧完成。

| 阶段 | 访问和退出条件 | 驱动取证位置 |
| --- | --- | --- |
| 限定目标 | 当前 PCI 入口 ID 和总线地址同时匹配。原 PCI 命令必须为 0。临时启用内存空间后回读确认，核对接口和状态 `0x448 == 1` | `InterfaceID.hpp`、`PXIeProbe.cpp`、`PXIeClient.cpp` |
| 配置前握手 | `0x68c` 写 1，`0x688` 写 `0x201`，每次查询写 `0x202`。等命令 bit 2 后读邮箱，要求 `reply & 0xd1 == 1` | `+0xd74e0`、`+0xd7c9b` |
| 准备 | `0x444` 写 0，`0x458` 写负载字节数，`0x440` 写 1。轮询 `0x448 & 4` | `+0x159e10`、`+0x1b9a90`、`+0x1b9bb0`、`+0x1b9a00`、`+0x1ba15f` |
| 数据 | 向固定 FIFO `0x460` 写 1,481,666 个小端字。首字后读一次 `0x448`，之后每 8 字再读一次，合计 185,209 次 | `+0x159f9b`、`+0x159fa7`、`+0x159fb8`、`+0x15a002` |
| 完成 | 轮询 `0x448 & 0x20`。完成后按同一握手机制改用数据 6，要求 `reply & 0xf1 == 0xf0` | `+0x15a166`、`+0xd7cf5`、`+0xd7d08` |
| 窗口和验证 | `0x680` 写 `0x00100200`。要求 `0x20000` 返回 `0x4f68696f`，随后读 `0x20014` 和 `0x20018` | `+0xd7d68`、`.export+0x1a320`、`.text+0xc0710`、`+0xd81d2`、`+0xd823b` |
| 恢复与复核 | v7 在关闭 PCI 解码前额外读一次 `0x448`。恢复 16 位 PCI 命令并核对。另一次显式复核仅在 DONE 有效时读 Ohio | `TopazLoader.hpp`、`TopazDevice.hpp` |

每条握手查询最多 1 秒，每个握手阶段最多 5 秒。准备和完成各 10 秒。单位由 NI-PAL `.text+0x39e0`、`.rodata+0x7e0` 和 `.export+0x117c0` 的时间转换关系核对。Mac 另设 60 秒的传输上限，采用单调时钟。遇到无效读取、超时、签名不匹配即停，退出时尝试恢复原命令。不会再次写配置指令来重试。

## 固件版本与状态

`.text+0xd81ee` 和 `+0xd8253` 将 `0x20014/18` 分别保存在 `+0x314/318`。`+0xd5770` 路径在 `+0xd5841` 附近比较两个版本区间。用户态 `0x11bbb5/0x11bc06` 读取数据字典的 `0x58c00109/0a` 属性，通过 `0x6e` 请求传入。数据字典 `0x6c1d2/0x6c264` 明确给出当前固件版本与最旧兼容固件版本。基类 `0x2fcb4` 清零这两个默认值。双零与这个默认区间相容，不能由此推断采样时钟、输入继电器或校准已经就绪。

`verifiedAtLoad` 记录一次完成的传输与校验。`lastSignatureOK` 只反映最近一次绑定、传输或受限复核的观测。`status` 和界面刷新不重新访问硬件。控制器复位、失电、重新枚举或驱动换绑后，需重新观察。对已确认的设备，PCI 内存空间启用与总线主控分别由命令寄存器第 1 和第 2 位控制，项目仅为固定访问临时使用第 1 位。[Apple 的 Close 文档](https://developer.apple.com/documentation/pcidriverkit/iopcidevice/close)说明关闭 PCI 会话的行为。[NI 的易失性说明](https://www.ni.com/pdf/manuals/373851d.pdf)给出板载存储的分类。

## 客户端边界

开发配置使用 `DriverKit Allow Any UserClient (development)`。该权限允许其他程序发起连接。服务先要求宿主权限键，扩展每次调用时再用 `CopyClientEntitlements` 检查签名团队、完整应用标识和安装系统扩展的布尔权限。签名脚本拒绝不同团队、错误设备匹配、客户端授权字典不符和映像篡改。访问通过有限的标量方法，驱动不向用户进程映射 BAR。开发版不作为通用发布版。

部署验证须同时检查系统登记版本、两个 PCI 子服务实际发布的 `ProbeVersion`、签名宿主的只读查询及 `tests/deny_client.c` 的非宿主拒绝结果。仅当两张卡都符合目标快照才可做一次性配置。每张卡有单独的注册表 ID、PCI 地址、互斥锁和已用标记。宿主也会在用户的 Application Support/PXIeHost 目录下排他创建尝试记录。没有开机、刷新、文件导入或测试时自动触发写入的入口。

