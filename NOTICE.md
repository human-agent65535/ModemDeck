# 声明（中文）

ModemDeck 的早期产品构想受到 VoHive 启发，我们在此感谢其作者；
ModemDeck 是一个独立项目，与 VoHive 没有官方关系，也未获得其背书。

`vohive` Git 分支保留历史 VoHive 源码，仅供归档参考。该分支中源码的版权归
各自原作者或其他权利人所有，并继续受该分支自身的许可证和声明约束。这是一项
归档说明，不是 ModemDeck `modemdeck` 分支的 `Required Notice`。

ModemDeck `modemdeck` 分支的分发和使用受 `LICENSE` 中的许可条款约束，包括
其中仅限非商业用途的要求。

## Android Open Source Project 铃声

`web/src/assets/ringtones/` 中的铃声来自 Android Open Source Project。
其中 `classic.ogg`、`digital.ogg`、`chime.ogg` 和 `soft.ogg` 分别对应
`Ring_Classic_02.ogg`、`Ring_Digital_02.ogg`、`Ring_Synth_02.ogg` 和
`Ring_Synth_04.ogg`；其余文件来自 `ringtones/ogg/` 中的同名文件。这些文件
由 Android Open Source Project 按 Apache License 2.0 授权：

https://android.googlesource.com/platform/frameworks/base/+/refs/heads/main/data/sounds/

https://www.apache.org/licenses/LICENSE-2.0

`web/src/assets/notifications/` 中的短信提示音同样来自上述 Android Open
Source Project 目录下的 `notifications/` 与 `newwavelabs/`，并采用相同的
Apache License 2.0。

## API 镜像

API 镜像使用 Debian 12 Bookworm slim 基础镜像提供的 glibc 共享库。
其他组件及其许可证见 `THIRD_PARTY_NOTICES.md`。

---

# Notices (English)

Early product ideas for ModemDeck were inspired by VoHive, whose author we
thank; ModemDeck is independent, has no official relationship with that
project, and is not endorsed by it.

The `vohive` Git branch preserves the historical VoHive source for archival
reference. Copyright in that branch remains with its respective original
authors or other rightsholders, and its own license and notices continue to
govern it. This is an archival statement, not a `Required Notice` for the
ModemDeck `modemdeck` branch.

The license terms in `LICENSE`, including their noncommercial-use requirements,
govern distribution and use of the ModemDeck `modemdeck` branch.

## Android Open Source Project ringtones

The ringtones under `web/src/assets/ringtones/` come from the Android Open
Source Project. `classic.ogg`, `digital.ogg`, `chime.ogg`, and `soft.ogg`
correspond respectively to `Ring_Classic_02.ogg`, `Ring_Digital_02.ogg`,
`Ring_Synth_02.ogg`, and `Ring_Synth_04.ogg`; the remaining files correspond
to the same-named files under `ringtones/ogg/`. These files are licensed by
the Android Open Source Project under the Apache License 2.0:

https://android.googlesource.com/platform/frameworks/base/+/refs/heads/main/data/sounds/

https://www.apache.org/licenses/LICENSE-2.0

The SMS alert sounds under `web/src/assets/notifications/` likewise come from
the `notifications/` and `newwavelabs/` directories in the Android Open Source
Project source tree above and are licensed under the same Apache License 2.0.

## API image

The API image uses the glibc shared libraries provided by its Debian 12
Bookworm slim base image. See `THIRD_PARTY_NOTICES.md` for the licenses of
glibc and other bundled components.
