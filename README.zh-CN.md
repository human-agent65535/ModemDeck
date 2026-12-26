# ModemDeck

[English](README.md) · **简体中文**

[![Release](https://img.shields.io/github/v/release/human-agent65535/ModemDeck)](https://github.com/human-agent65535/ModemDeck/releases)
[![Checks](https://img.shields.io/github/actions/workflow/status/human-agent65535/ModemDeck/checks.yml?branch=modemdeck&label=checks)](https://github.com/human-agent65535/ModemDeck/actions)
[![许可证：PolyForm Noncommercial 1.0.0](https://img.shields.io/badge/license-PolyForm%20Noncommercial-blue)](LICENSE)

![多块模组接入同一个总机：通话、短信、联系人、录音和流量](docs/images/modemdeck.svg)

**你自己的电话总机。** 把蜂窝模组插到一台 Linux 主机上，所有线路的通话、短信、
联系人、录音和流量都在一处使用，浏览器和原生 iPhone、iPad 应用都行。

## 能做什么

- **在浏览器里打电话。** 拨号、接听、按键音、录音，哪条线路占线一眼可见。
- **短信按线路归档。** 会话跟着线路走，每个联系人可以指定首选线路。
- **和家人或团队共用。** 每个成员有自己的线路、通讯录和 Telegram 机器人。
- **分线路走流量。** 查看每条线路的用量，任意线路都能开 HTTP 或 SOCKS5 代理。
- **看清硬件状态。** 卡槽、运营商、漫游、信号和设备状态。
- **带上你的联系人。** Google 通讯录只读导入，vCard 导入导出。界面有九种语言。

## 快速开始

需要带 systemd 的 Linux（x86_64 或 arm64）、Docker Engine、Docker Compose 插件，
以及一块[受支持的模组](docs/hardware-compatibility.md)。

```sh
git clone https://github.com/human-agent65535/ModemDeck.git
cd ModemDeck
sudo ./install.sh
```

> [!IMPORTANT]
> 默认的 simple 模式会停用宿主机的 ModemManager，并接管上面的蜂窝模组。

装好后在这台主机上打开 `https://localhost:7577` 创建管理员，页面会要一个一次性设置码：

```sh
sudo cat secrets/setup-code
```

默认安装使用发布镜像。`sudo ./install.sh --git` 改为从当前源码构建，之后重跑也一样；
`sudo ./install.sh --release` 改回发布镜像。远程访问、Cloudflare Tunnel、证书、升级和
advanced 模式见[部署说明](deploy/README.md)。

<details>
<summary>忘了管理员密码？</summary>

在宿主机运行，会打印一个新密码。

```sh
sudo docker exec modemdeck-api modemdeck reset-admin-password
```

</details>

## 界面

![ModemDeck 总览：两条线路、最近通话与短信、流量和模组状态](docs/images/readme-dashboard.jpg)

| 短信 | 通话与录音 |
| --- | --- |
| ![按线路归档的短信](docs/images/readme-messages.jpg) | ![通话详情与录音片段](docs/images/readme-calls.jpg) |
| **来电** | **两条线路同时使用** |
| ![模拟来电](docs/images/readme-simulated-call.jpg) | ![在两条占用线路间切换](docs/images/readme-multi-call.jpg) |

**手机浏览器：**

| 活动 | 短信 | 通话 |
| --- | --- | --- |
| ![手机端活动列表](docs/images/readme-dashboard-mobile.jpg) | ![手机端短信会话](docs/images/readme-messages-mobile.jpg) | ![手机端通话详情](docs/images/readme-calls-mobile.jpg) |

**原生应用**，需要 iOS 或 iPadOS 26 及以上版本：

| 短信 | 拨号 | iPhone Duo 外屏 |
| --- | --- | --- |
| ![iPhone 短信列表](docs/images/readme-ios-messages.jpg) | ![iPhone 拨号盘匹配联系人](docs/images/readme-ios-keypad.jpg) | ![iPhone Duo 外屏](docs/images/readme-ios-duo-cover.jpg) |

![iPad 通话详情与录音](docs/images/readme-ios-ipad-calls.jpg)

## 目前状态

| 部分 | 状态 |
| --- | --- |
| 线路、短信、联系人、流量、代理 | ✅ 可用 |
| 单线路通话与录音 | ✅ 可用 |
| 多用户与线路分配 | ✅ 可用 |
| 多线路同时通话 | 🧪 已实现，还没用多块模组实测 |
| iOS 应用与 CallKit | 🧪 已实现，还没在运营商实网验收 |

目前实机测试过 Quectel EG25 和 QDC507。固件结果和限制，包括 eSIM 与 VoLTE，见
[硬件兼容性](docs/hardware-compatibility.md)。

## 结构

Web/API 服务管业务数据，另一个独立的 agent 是唯一接触 ModemManager 和模组的部分，
两者只通过受限的 Unix 套接字通信，对外的一侧拿不到硬件。

| 文档 | 内容 |
| --- | --- |
| [部署说明](deploy/README.md) | 模式、HTTPS、隧道、升级、Apple 推送 |
| [硬件兼容性](docs/hardware-compatibility.md) | 模组、固件、USB 模式、语音、eSIM |
| [iOS 配对与推送](docs/ios-pairing.md) | 手机怎么配对、怎么收来电 |

## 从源码构建

```sh
make check
make build
```

所有工具链都固定在 Docker 里，产物在 `dist/`。直接运行 `dist/modemdeck` 需要与
Debian 12 兼容的 glibc。

## 许可证

[PolyForm Noncommercial 1.0.0](LICENSE)，非商业用途免费。ModemDeck 受
[VoHive](https://github.com/iniwex5/vohive) 启发，与其没有官方关系。来源说明见
[NOTICE.md](NOTICE.md)。
