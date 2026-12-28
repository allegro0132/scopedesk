# ScopeDesk · iPad mini 录波与分析

iPad mini 版要求 iPadOS 17 或更高版本。启动后进入录波库，可打开「文件」中的录波，或选择四通道模拟信号、CAN FD、音频测试信号和 16-QAM 示例。此版本不嵌入驱动、不链接 IOKit，也不扫描 PCIe 设备。

- 第一次使用时，点「四通道模拟信号」即可查看 A0、A1、B0 和 B1。点底部的通道名，再点顶部的 FFT，可查看选中通道的频谱。录波库右上角的齿轮可切换语言和波形单位。
- 横屏可以同时查看波形与参数。竖屏点右上角的参数按钮。双击或捏合缩放，横向拖动平移。点时基下方的「适应窗口」（Fit）恢复完整时间范围。
- 在分析页点分享按钮导出当前分析范围。选「波形 (.scope)」可保存至「文件 → 我的 iPad → ScopeDesk」，下次打开应用可直接从录波库选择。外部打开的文件保留在原位置。
- 长录波按页读取。使用播放键或位置滑块浏览。示例中的播放键运行模拟信号。

### 在 iPad 系统设置中修改偏好

在录波库点齿轮，选「打开 iPad 设置」即可进入 ScopeDesk 的系统设置页。也可以在系统「设置」中搜索 ScopeDesk。

- 「界面语言」可选跟随系统、English 或简体中文。
- 「波形单位」可选毫伏、伏、满量程百分比或满量程。录波缺少对应的校准数据时，应用会用该录波支持的单位显示。

两处共用同一份偏好。返回 ScopeDesk 即可看到更改，无需重开录波。

### 从源码构建

从仓库根目录运行。模拟器和真机的 Xcode 工程分别生成在 `build/ScopeDesk-iPad/mini-simulator/` 和 `build/ScopeDesk-iPad/mini/`。加 `--project` 只生成工程。

```sh
bash ScopeDesk/iPad/build.sh --mini-simulator
bash ScopeDesk/iPad/Tests/ui.sh --mini
bash ScopeDesk/iPad/build.sh --mini --release
```

最后一条用于未签名的编译检查。要安装到真机，在 [Apple Developer](https://developer.apple.com/help/account/provisioning-profiles/create-a-development-provisioning-profile/) 选择 **iOS App Development**、主应用标识 `com.allegro.pxiehost`、本机可用的 Apple Development 证书和目标 iPad。使用 Xcode 安装描述文件。设备需已配对并启用开发者模式。

```sh
bash ScopeDesk/iPad/build.sh --mini --release --sign
```

脚本默认使用 `ScopeDesk iPad mini Development`，其他描述文件名可通过 `IPAD_PROFILE_NAME` 指定。它会核对签名、实际权限、描述文件有效期及签名证书。开发描述文件、证书和设备信息不随源码分发。

### 安装到已配对的 iPad mini

在 Xcode 中打开 `build/ScopeDesk-iPad/mini/ScopeDesk.xcodeproj`，选择已配对的 iPad 并运行。若要安装刚才在命令行签名的版本，先解锁 iPad 并保持连接。用 `xcrun devicectl list devices` 查找目标 iPad 的标识符，将它填入下方的 `DEVICE`。

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
DEVICE='<iPad identifier>'
APP=build/ScopeDesk-iPad/mini/DerivedData/Build/Products/Release-iphoneos/ScopeDesk.app
xcrun devicectl device install app --device "$DEVICE" "$APP" &&
    xcrun devicectl device process launch --device "$DEVICE" com.allegro.pxiehost
```

## 可选的 iPad Pro 雷雳直连开发版

以下步骤仅用于之后的 iPad Pro 硬件验证。mini 的录波和分析无需这些步骤。两个目标使用同一应用标识，在同一台设备上安装其中一个会更新已有的 ScopeDesk。换设备前请在「文件」里备份需要保留的录波。

目标是让 iPad Pro 在本机运行 DriverKit、采集和分析。Mac 用于构建、签名和首次核对机箱。采集时由 iPad 直接连接机箱，数据不经过 Mac 或网络。

**先确认转接链路。** [PXIe-8379 使用雷雳 2](https://www.cyth.com/products/pxie-8379-782991-01)。[Apple 雷雳 3 转雷雳 2 适配器的兼容列表](https://www.apple.com/shop/product/myh93am/a/thunderbolt-3-usb%E2%80%91c-to-thunderbolt-2-adapter)列出的是 Mac。Apple 为 M 系列 iPad 提供 [PCIDriverKit](https://developer.apple.com/documentation/pcidriverkit)，本项目要求 iPadOS 17 或更高版本。这套特定的转接器、机箱和采集卡在 iPadOS 上能否枚举、建立 PCIe 隧道和连续 DMA，仍须真机验证。

### 第一次接入

建议先断开所有信号、探头、外部触发和时钟线。给机箱独立供电，检查两张双通道 PXIe-5160 的位置。下表中的端口号指机箱内 PCIe 交换芯片的下游端口。

| 连接位置 | 预期设备 |
| --- | --- |
| iPad Pro 雷雳端口 | 雷雳 3 转 2 适配器 → 雷雳 2 线缆 → PXIe-8379 |
| P4 | 一张 PXIe-8379 控制器 |
| P2 | A 卡，双通道 PXIe-5160，A0 和 A1 |
| P3 | B 卡，双通道 PXIe-5160，B0 和 B1 |

在安装了 Xcode、iOS SDK 和 DriverKit SDK 的开发 Mac 上，从仓库根目录生成只读工程。脚本默认使用 `/Applications/Xcode.app`，其他安装路径可设置 `DEVELOPER_DIR`。

```sh
bash ScopeDesk/iPad/build.sh --device --project
```

1. 用 Xcode 打开 `build/ScopeDesk-iPad/device/ScopeDesk.xcodeproj`。选择 **ScopeDesk** 和已配对的 iPad Pro。应用和扩展都需要与以下标识、团队和权限相符的签名描述文件。
2. 用 Xcode 签名运行。按 [Apple 的 iPad 驱动说明](https://developer.apple.com/documentation/driverkit/creating-drivers-for-ipados)，在 iPad 的「设置 → 通用 → 驱动程序」中启用 ScopeDesk 的驱动。安装或更新后都要检查一次。iPad 端不使用 Mac 的系统扩展安装工具。
3. 结束调试并让 iPad 的雷雳端口连接机箱，打开 ScopeDesk。点「检查连接」。确认可见一个 8379、两张 5160、同一交换芯片上的三个端口、零个额外设备和两个 PXIeProbe 服务。确认共用雷雳端点可读。
4. 回到设备页，点「导出端口映射」。只读扩展 v4 只检查 PCI 配置信息，不提供采集用户客户端。映射文件名类似 `ScopeDesk-iPad-12345678.json`，只含格式版本、P2/P3/P4 的 PCI 地址与共用雷雳端点的 SHA-256 摘要。请保留在本地，供下一步使用。

### 签名要求

| 目标 | 标识 | 必需权限 |
| --- | --- | --- |
| ScopeDesk | `com.allegro.pxiehost` | [Communicates with Drivers](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.driverkit.communicates-with-drivers) 设为真 |
| PXIeProbe | `com.allegro.pxiehost.probe` | [DriverKit 和 PCI Transport](https://developer.apple.com/documentation/pcidriverkit/creating-custom-pcie-drivers-for-thunderbolt-devices)，按 [PCI 匹配规则](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.driverkit.transport.pci)限定到双通道 5160 |

工程沿用仓库的开发团队 `XMK4M33WP7`。驱动核对调用方的应用标识、团队和通信权限。不能通过修改 plist 获得 Apple 授权。只读驱动和采集驱动都仅匹配主 ID `0xc4c41093`、子系统 `0x76d01093` 和类别 `0x11800000&0xffffff00`。不申请第三方客户端访问。

## 检查连接时的判断方法

「检查连接」单独查询 NI PCI 设备和驱动服务。识别到机箱后，分别显示 P2 和 P3 的 PCIe 链路、BAR0 大小和驱动版本。值为「—」表示查询不可用。此页只做诊断，不会发起采集或替代机箱身份检查。可用「导出连接报告」保存 `ScopeDesk-link-*.json`，其中不含序列号、总线地址、注册表 ID、端点摘要或采样数据。此报告与端口映射用途不同。

| 现象 | 下一步 |
| --- | --- |
| 设备和驱动均不可见 | 检查机箱供电、转接方向和雷雳 2 线缆。可以用同一套线缆在已验证的 Mac 上对照检查。iPadOS 也可能限制设备可见性。 |
| 能看到设备或驱动，无法核对 P2/P3/P4 | 检查机箱布局和系统是否公开完整 PCIe 路径。缺少路径或共用雷雳端点时停止绑定。 |
| PCIe 路径正常，驱动服务不足两个 | 检查签名、PCI 授权以及「驱动程序」开关，再重新连接并扫描。 |
| 卡或控制器重复、型号不符、链路或资源不符 | 需要上述唯一的一组设备。两张卡都需 Gen1 ×4 链路、256 KiB BAR0 和一致的 PCI 资源。 |
| 已更换机箱或重新枚举后绑定发生变化 | 停止采集，重新核对机箱和地址。必要时从只读版重新导出，再生成采集版。 |

## 构建机箱专属采集版

只在只读检查通过后执行。把**同一机箱**接回开发 Mac，使用仓库原有的 [Mac 端设备验证流程](../../docs/native-desk.md)。需要能通过 `tools/prepare_topaz.py` 的双卡身份、能力及冷启动或已归档会话检查，以及合法取得的双通道 5160 原始固件。保持信号线断开。

```sh
TOPAZ_IMAGE="/path/to/original/topaz.cfg" python3 -B ScopeDesk/iPad/binding.py prepare "/path/to/ScopeDesk-iPad-12345678.json"
bash ScopeDesk/iPad/build.sh --capture --project
```

工具核对 Mac 与 iPad 观察到的雷雳端点摘要，使用 iPad 的总线地址生成专属驱动输入。Mac 的总线地址不能代替 iPad 地址。固件必须通过现有长度、文件和负载摘要检查。私有输入存放在已忽略的 `build/ScopeDesk-iPad/capture/private/`，不要提交或分发。重新绑定前请先妥善移走旧的私有目录。构建脚本拒绝覆盖仍存在的绑定，生成的 Xcode 工程也会在每次构建时核对这些输入。

打开 `build/ScopeDesk-iPad/capture/ScopeDesk.xcodeproj`，按相同方式签名安装。默认采集版构建号高于只读版。重复更新或重新安装只读版时，可在构建命令前设置更大的 `IPAD_BUILD_NUMBER`，确保应用和驱动同时更新。重新确认驱动已启用，机箱只连接 iPad，检查两张卡加载的是采集驱动 v309。

1. 保持雷雳和机箱电源连接。断开信号、探头、触发和时钟线后，点「初始化采集卡」，阅读并确认断线提示。等两张卡都完成检查。如果供电或连接不稳定，请停止操作。
2. 准备完成后核对实际接线与仪器额定值。当前 Live 前端配置为 1 Vpp、直流耦合、1 MΩ、20 MHz。界面上的 1×/10× 设置用于读数换算，不能检测实际接线。只采 A 或 B 也需要两张卡就绪。切换采集卡、扫描和准备都不会自动开始采集。
3. 初次测试建议先选 A、最低速率和 8192 点单次采集，核对样本数和通道后再逐步测试 B、A+B 和 Live。界面显示标称采样率和估算电压。双卡共同启动无法证明通道间相位，iPad 上的持续吞吐量也有待实测。
4. Live 每卡最多 128 MiB。暂停显示时采集和录制仍在进行，停止后可回看内存历史。点「保存 .scope」保存完整的保留窗口。图表导出只保存当前分析范围。磁盘录制保存连续的原始样本，可在「文件」中的 ScopeDesk 目录找到。点「打开文件」可选最近六份本地录波或浏览其他位置。外部录波文件不会套用当前设备页的探头设置。
5. 保持应用在前台。进入后台时应用会请求停止、结束录制并作废连接凭据。再次进入前台需重新核对设备。拔线前请主动停止，等待采集和保存操作结束。

## 离线开发和验证

以下构建命令生成工程并使用 Xcode 编译，不签名安装。加 `--project` 只生成工程。默认模拟器版不嵌入驱动，只有主动选择「示例」才显示模拟信号。横屏可并排查看波形与参数，竖屏通过右上角打开参数。双击或捏合缩放，横向拖动平移。

```sh
bash ScopeDesk/iPad/build.sh
bash ScopeDesk/iPad/build.sh --device --release
bash ScopeDesk/iPad/Tests/offline.sh
bash ScopeDesk/iPad/Tests/ui.sh
python3 -B ScopeDesk/Tests/catalog_audit.py
```

有专属输入后可运行 `bash ScopeDesk/iPad/build.sh --capture --release`。构建结束会核对实际应用包、架构平台、驱动匹配规则以及固件段。对 Xcode 已签名的产物，可另行检查实际签名和权限，将下面的 `device` 换为 `capture` 即可检查采集版。

```sh
python3 -B ScopeDesk/iPad/verify.py device "/path/to/ScopeDesk.app" --signed
```

离线测试使用虚拟 PCI 节点和内存样本，采集驱动只做 C++ 与 IIG 语法检查。模拟器 UI 测试覆盖卡选择、横竖屏、波形缩放、频谱、示例和本地文件的导出与重新打开。还可在已启动的 iPad 模拟器上执行 `bash ScopeDesk/iPad/Tests/simulator.sh <模拟器的 UDID>`，用 iOS SDK 验证原生客户端的状态管理和中断处理。真机签名、雷雳枚举、驱动加载、硬件初始化及 DMA 需要在上述设备上单独验收。
