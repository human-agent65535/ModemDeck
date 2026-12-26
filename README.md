# ModemDeck

**English** · [简体中文](README.zh-CN.md)

[![Release](https://img.shields.io/github/v/release/human-agent65535/ModemDeck)](https://github.com/human-agent65535/ModemDeck/releases)
[![Checks](https://img.shields.io/github/actions/workflow/status/human-agent65535/ModemDeck/checks.yml?branch=modemdeck&label=checks)](https://github.com/human-agent65535/ModemDeck/actions)
[![License: PolyForm Noncommercial 1.0.0](https://img.shields.io/badge/license-PolyForm%20Noncommercial-blue)](LICENSE)

![Several modems feed one switchboard: calls, texts, contacts, recordings and data](docs/images/modemdeck.svg)

**Your own phone switchboard.** Plug cellular modems into a Linux box and use
every line from one place: calls, texts, contacts, recordings and data, in the
browser or in a native iPhone and iPad app.

## What it does

- **Call from the browser.** Dial, answer, send tones, record, and see which line
  is busy.
- **Text per line.** Conversations stay with the line they belong to, and each
  contact can have a preferred line.
- **Share with your household or team.** Give members their own lines, address
  book and Telegram bot.
- **Route data.** Watch traffic per line and expose any line as an HTTP or SOCKS5
  proxy.
- **Know your hardware.** SIM slots, operator, roaming, signal and device state.
- **Bring your contacts.** Read-only Google Contacts import, vCard import and
  export. The interface comes in nine languages.

## Quick start

You need Linux (x86_64 or arm64) with systemd, Docker Engine, the Docker Compose
plugin, and a [supported modem](docs/hardware-compatibility.md).

```sh
git clone https://github.com/human-agent65535/ModemDeck.git
cd ModemDeck
sudo ./install.sh
```

> [!IMPORTANT]
> The default simple mode disables ModemManager on the host and takes over its
> cellular modems.

Then open `https://localhost:7577` on that machine and create the administrator.
It asks for a one-time setup code:

```sh
sudo cat secrets/setup-code
```

The installer uses published images. `sudo ./install.sh --git` builds the current
checkout instead, now and on later runs; `sudo ./install.sh --release` switches
back. Remote access, Cloudflare Tunnel, certificates, upgrades and advanced mode
are in the [deployment guide](deploy/README.md).

<details>
<summary>Lost the administrator password?</summary>

Run this on the host. It prints a new one.

```sh
sudo docker exec modemdeck-api modemdeck reset-admin-password
```

</details>

## Screens

![ModemDeck dashboard: two lines, recent calls and messages, traffic and modem status](docs/images/readme-dashboard.jpg)

| Messages | Calls and recordings |
| --- | --- |
| ![Messages grouped by line](docs/images/readme-messages.jpg) | ![Call details with recording segments](docs/images/readme-calls.jpg) |
| **Incoming call** | **Two lines in use** |
| ![Simulated incoming call](docs/images/readme-simulated-call.jpg) | ![Switching between two busy lines](docs/images/readme-multi-call.jpg) |

**On the phone**, in the browser:

| Activity | Messages | Calls |
| --- | --- | --- |
| ![Activity on a phone](docs/images/readme-dashboard-mobile.jpg) | ![Conversation on a phone](docs/images/readme-messages-mobile.jpg) | ![Call details on a phone](docs/images/readme-calls-mobile.jpg) |

**Native app** for iOS and iPadOS 26 or later:

| Messages | Keypad | iPhone Duo outer screen |
| --- | --- | --- |
| ![iPhone message list](docs/images/readme-ios-messages.jpg) | ![iPhone keypad matching a contact](docs/images/readme-ios-keypad.jpg) | ![iPhone Duo outer screen](docs/images/readme-ios-duo-cover.jpg) |

![iPad call details with a recording](docs/images/readme-ios-ipad-calls.jpg)

## Status

| Area | State |
| --- | --- |
| Lines, messages, contacts, traffic, proxies | ✅ Ready |
| Calls on one line, with recording | ✅ Ready |
| Accounts and line assignments | ✅ Ready |
| Calls on several lines at once | 🧪 Built, not yet tested with several modems |
| iOS app with CallKit | 🧪 Built, not yet accepted on a live carrier network |

Hardware tests so far cover the Quectel EG25 and QDC507. See
[hardware compatibility](docs/hardware-compatibility.md) for firmware results and
limits, including eSIM and VoLTE.

## How it fits together

The Web and API service owns the business data. A separate agent is the only part
that touches ModemManager and the modems. They talk over a restricted Unix socket,
so the public side never holds the hardware.

| Read | For |
| --- | --- |
| [Deployment guide](deploy/README.md) | Modes, HTTPS, tunnels, upgrades, Apple push |
| [Hardware compatibility](docs/hardware-compatibility.md) | Modems, firmware, USB modes, voice, eSIM |
| [iOS pairing and push](docs/ios-pairing.md) | How phones pair and receive calls |

## Build from source

```sh
make check
make build
```

Every toolchain is pinned in Docker. Artifacts go to `dist/`; running
`dist/modemdeck` directly needs a glibc compatible with Debian 12.

## License

[PolyForm Noncommercial 1.0.0](LICENSE): free for noncommercial use. ModemDeck was
inspired by [VoHive](https://github.com/iniwex5/vohive) and has no official
relationship with it. See [NOTICE.md](NOTICE.md) for provenance.
