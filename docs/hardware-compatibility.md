# 硬件兼容性（中文）

## Quectel QCFG USB

Linux 基线使用 Quectel USB、`qmi_wwan`、ModemManager 和 `usbnet=0`。
命令定义见 Quectel
[EC2x/EG2x/EG9x/EM05 QCFG AT 命令手册 V1.0](https://www.quectel.com/content/uploads/2024/02/Quectel_EC2xEG2xEG9xEM05_Series_QCFG_AT_Commands_Manual_V1.0.pdf)。

实机验证过的 QDC507 语音运行时 USB 组合为：

```text
AT+QCFG="usbcfg",0x2C7C,0x0125,1,1,1,1,1,1,1
                         |      | | | | | | |
                         |      | | | | | | +-- USB 语音接口：启用
                         |      | | | | | +---- ADB：启用
                         |      | | | | +------ USB 网络接口：启用
                         |      | | | +-------- Modem 端口：启用
                         |      | | +---------- AT 端口：启用
                         |      | +------------ NMEA 端口：启用
                         |      +-------------- 诊断端口：启用
                         +--------------------- VID:PID 2c7c:0125
```

该配置自动保存，重启模组后生效。换到另一台主机时配置仍然保留。它只改变 USB
描述符和接口，不会安装驱动或改变硬件型号。

配置私有 QDC507 语音运行时后，Agent 会在模组发现时检查实际 USB 描述符。仅当
ADB/UAC 缺失、没有语音通话且没有用户数据 bearer 时，才读取并保留当前 VID/PID
和其余五个功能位，只开启 ADB/UAC，严格回读后执行一次受控模组重启。已经正确的
组合不会重写或重启；保存值已正确但描述符缺失时也不会循环重启。

`usbcfg` 倒数第二位控制 ADB；网络协议由 `usbnet` 单独选择：

```text
AT+QCFG="usbnet",0   # RmNet/QMI
AT+QCFG="usbnet",1   # ECM / USB 以太网
AT+QCFG="usbnet",2   # MBIM
AT+QCFG="usbnet",3   # RNDIS
```

Linux 已验证 `usbnet=0`。macOS 没有 Quectel QMI 驱动。要使用直连 USB
以太网，先在支持 AT 命令的主机上改为 `usbnet=1`，再重启模组。第三方已验证
QDC507 的 ECM 模式可用于 macOS 和 iPadOS。这只证明网络接口可用，不代表 AT、
短信或语音功能。[Apple 文档](https://support.apple.com/zh-cn/108894)列出了
iPadOS 的 USB 转以太网支持。Windows 是否可用取决于 QMI、ECM 或 MBIM 驱动。

实测固件的呼叫控制需要最后一位 UAC 为 `1`；QDC507 常驻媒体运行时还需要
倒数第二位 ADB 为 `1`：

```text
AT+QCFG="usbcfg",0x2C7C,0x0125,1,1,1,1,1,1,1
```

配置位本身不代表音频可用。只有 ADB root、匹配内核的驱动、模块侧 D4-to-UAC
路由和主机 UAC 声卡均通过运行时验证后，Agent 才发布媒体能力。

## Quectel 语音与 VoLTE

可能适用的模组范围为 Quectel 官方 QCFG 手册列出的
EC20/EC21/EC25、EG21/EG25、EG91/EG95、EM05，以及实机验证过的 QDC507。
手册覆盖不代表已支持；当前实机验证仅限于下文的 EG25 和 QDC507。
QCFG IMS 的启用和关闭分别写入
`AT+QCFG="ims",1` 与 `AT+QCFG="ims",2`，重启后生效。配置成功不等于 IMS
已注册，也不能证明通话承载或音频路径。

呼叫控制和媒体能力单独探测。进入呼叫控制探测流程的设备以 AT 状态作为依据：
可读的 `usbcfg` 末位 `0` 会明确禁用，末位 `1` 会确认控制；固件返回
`ERROR` 时只标记为不可读，并由安全的 `AT+CLCC` 查询继续确认，不会把读取失败
误判成禁用。ModemManager Voice 存在时作为优先控制接口，否则由 Agent 使用
同一组 AT 呼叫命令。标准 Quectel 固件在通话接通后，只有
`AT+QPCMV=1,2` 成功并回读为 `1,2` 才会发布 UAC PCM 路径。QDC507 不走
QPCMV；它在模组启动后恢复并常驻 D4-to-UAC 路由，通话结束时不关闭。浏览器
双向音频还需要主机声卡和已配置的媒体桥。

实测 EG25 固件 `EG25GGCR07A02M1G_A0.301.A0.301` 可读写 `usbcfg`，并能
启用及回读 `QPCMV: 1,2`。同一硬件上的 A0.302 会对 `usbcfg` 读写返回
`ERROR`；系统将其报告为固件读取失败，而不是推断 USB 配置值。

QDC507 是 EC25 系的定制变种，固件与标准 EC25/EG25 不互换。实机测试中，
刷入标准 EC25/EG25 固件后 QDC507 无法启动。

实测 QDC507 固件 `QDC507GLEFM21_02.004` 的
`AT+QPCMV=1,2` 仍返回 `ERROR`，但已验证另一条路径：ADB/UAC 与 QMI
同时枚举、ADB root、匹配 `3.18.44` 的语音驱动、ACDB 校准、D4-to-UAC
常驻桥和主机双向 UAC 端点均就绪，Agent 会发布媒体能力。尚未执行授权的真实
电话，所以运营商实网中的双向可懂度仍属于 UAT，而不是本次验证结论。

## eSIM/eUICC

Quectel
[eSIM AT 命令手册 V1.0.0](https://forums.quectel.com/uploads/short-url/A4rEKqqtf17nlInpzz8jIhF06GN.pdf)
定义了 profile 查询、启用、停用、删除、改名和下载。手册没有将 QDC507 列为
适用型号。当前硬件的只读测试结果如下：

| 指令或属性 | 结果 |
| --- | --- |
| `AT+QESIM=?` | `ERROR` |
| `AT+QESIM="eid"` | `ERROR` |
| `AT+QESIM="list"` 及卡槽参数 | `ERROR` |
| `AT+QCCID` | 可读取，未记录号码 |
| ModemManager 1.24.0 的 EID、SIM 类型和 eSIM 状态 | 未报告 |

`AT+CMEE=2` 也未返回详细 eUICC 错误。测试没有修改任何 profile。当前固件没有
可用的 `QESIM` 管理路径，QDC507 因此不支持 eSIM profile 管理。VoWiFi 尚未验证。

---

# Hardware compatibility (English)

## Quectel QCFG USB

The Linux baseline uses Quectel USB, `qmi_wwan`, ModemManager, and `usbnet=0`.
Command definitions are in Quectel's
[EC2x/EG2x/EG9x/EM05 QCFG AT Commands Manual V1.0](https://www.quectel.com/content/uploads/2024/02/Quectel_EC2xEG2xEG9xEM05_Series_QCFG_AT_Commands_Manual_V1.0.pdf).

The field-validated QDC507 voice-runtime USB composition is:

```text
AT+QCFG="usbcfg",0x2C7C,0x0125,1,1,1,1,1,1,1
                         |      | | | | | | |
                         |      | | | | | | +-- USB voice interface: enabled
                         |      | | | | | +---- ADB: enabled
                         |      | | | | +------ USB network: enabled
                         |      | | | +-------- modem port: enabled
                         |      | | +---------- AT port: enabled
                         |      | +------------ NMEA port: enabled
                         |      +-------------- diagnostic port: enabled
                         +--------------------- VID:PID 2c7c:0125
```

This setting is saved automatically and takes effect after a module restart. It
stays with the module when moved to another host. It changes USB descriptors
and interfaces only; it does not install drivers or change the hardware model.

When the private QDC507 voice runtime is configured, the Agent checks live USB
descriptors on modem discovery. Only when ADB/UAC is missing and there is no
voice call or user data bearer does it preserve the current VID/PID and other
five function bits, enable only ADB/UAC, require exact readback, and perform one
controlled module restart. A correct composition is neither rewritten nor
restarted; a saved-correct but descriptor-incomplete state also cannot enter a
reboot loop.

The penultimate `usbcfg` value controls ADB. `usbnet` selects the network
protocol separately:

```text
AT+QCFG="usbnet",0   # RmNet/QMI
AT+QCFG="usbnet",1   # ECM / USB Ethernet
AT+QCFG="usbnet",2   # MBIM
AT+QCFG="usbnet",3   # RNDIS
```

Linux is validated with `usbnet=0`. macOS has no Quectel QMI driver. For direct
USB Ethernet, change the module to `usbnet=1` on an AT-capable host, then
restart it. A third party has validated QDC507 ECM networking on macOS and
iPadOS. This confirms the network interface only, not AT, messaging, or voice.
[Apple documents](https://support.apple.com/en-us/108894) iPadOS USB Ethernet
support. Windows support depends on its QMI, ECM, or MBIM driver.

Call control on the tested firmware requires the final UAC bit to be `1`;
the resident QDC507 media runtime also requires the penultimate ADB bit to be
`1`:

```text
AT+QCFG="usbcfg",0x2C7C,0x0125,1,1,1,1,1,1,1
```

Configuration bits alone do not prove audio availability. The Agent publishes
media only after validating ADB root, kernel-matched drivers, the module-side
D4-to-UAC route, and the host UAC sound device.

## Quectel voice and VoLTE

The potentially applicable module range is EC20/EC21/EC25, EG21/EG25,
EG91/EG95, and EM05 from Quectel's QCFG manual, plus the field-verified QDC507
family. Manual coverage does not imply support; current hardware validation is
limited to the EG25 and QDC507 results below. QCFG IMS enable and disable write
`AT+QCFG="ims",1` and `AT+QCFG="ims",2` respectively and take effect after
restart. A successful configuration does not prove IMS registration, the
live-call bearer, or an audio path.

Call control and media are probed separately. For modules that enter the
call-control probe, AT state is authoritative for capability. A readable final
`usbcfg` value of `0` disables control and `1` confirms it. A firmware
`ERROR` is reported as unreadable and followed by the safe `AT+CLCC` query
instead of being misclassified as disabled. ModemManager Voice is the
preferred control interface when present; otherwise the Agent uses the same
AT call commands directly. On standard Quectel firmware, an active call's UAC
PCM route is published only when `AT+QPCMV=1,2` succeeds and reads back as
`1,2`. QDC507 does not use QPCMV: its D4-to-UAC route is restored after
module startup, remains resident, and is not closed after hangup. Browser
bidirectional audio additionally requires a host sound device and a configured
media bridge.

The tested EG25 release `EG25GGCR07A02M1G_A0.301.A0.301` reads and writes
`usbcfg` and enables and reads back `QPCMV: 1,2`. A0.302 on the same hardware
returns `ERROR` for both `usbcfg` reads and writes; ModemDeck reports that as a
firmware read failure instead of inferring a USB configuration value.

QDC507 is a customized EC25-family derivative, and its firmware is not
interchangeable with standard EC25/EG25 releases. In a hardware test, the
QDC507 did not boot after a standard EC25/EG25 release was flashed.

The tested QDC507 firmware `QDC507GLEFM21_02.004` still rejects
`AT+QPCMV=1,2`, but a separate path is now validated: ADB/UAC and QMI
enumerate together, root ADB works, the kernel-`3.18.44` voice drivers and
ACDB calibration load, the resident D4-to-UAC bridge runs, and the host exposes
both UAC directions, so the Agent publishes media capability. No authorized
live carrier call was placed in this validation; bidirectional intelligibility
on a real call remains UAT.

## eSIM/eUICC

Quectel's
[eSIM AT Commands Manual V1.0.0](https://forums.quectel.com/uploads/short-url/A4rEKqqtf17nlInpzz8jIhF06GN.pdf)
defines profile listing, enabling, disabling, deletion, renaming, and download.
It does not list QDC507 as an applicable model. Read-only results on the current
hardware are:

| Command or property | Result |
| --- | --- |
| `AT+QESIM=?` | `ERROR` |
| `AT+QESIM="eid"` | `ERROR` |
| `AT+QESIM="list"` and slot variants | `ERROR` |
| `AT+QCCID` | readable; identifier not recorded |
| EID, SIM type, and eSIM state from ModemManager 1.24.0 | not reported |

`AT+CMEE=2` did not return a detailed eUICC error. The test changed no profile.
The current firmware has no usable `QESIM` management path, so QDC507 eSIM
profile management is unsupported. VoWiFi is not yet validated.
