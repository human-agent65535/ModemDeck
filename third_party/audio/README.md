# Shared NetEq and Opus sources

This directory vendors the upstream source closure used by the three production
audio adapters. It contains no prebuilt native binaries. The deterministic
`webrtc-audio-source.tar.xz` expands to `src/`; CMake verifies its SHA-256 before
extraction. `upstream.json` records exact upstream revisions and every file hash.
This keeps ordinary builds independent of network availability while preserving
an auditable source distribution. Upstream algorithms are not patched.

| Component | Official revision |
| --- | --- |
| WebRTC | `af168e84bf68c2224eb4646cb142d0552276cf8e` |
| Chromium third_party snapshot | `25b02f67ef06630fe75ed7aac886333f3e48099e` |
| Abseil | `a6a88630c7d0613aa8d4d8bd55455d1530326d40` |
| Opus 1.6.1 | `22244de5a79bd1d6d623c32e72bf1954b56235be` |

WebRTC files come from https://webrtc.googlesource.com/src/ at the recorded
revision, the head of the branch for Chrome 160. Abseil comes from the matching
Chromium third_party snapshot. Opus comes from https://github.com/xiph/opus at the
revision which that snapshot names: Chromium keeps only part of its sources, without
the build description, and changes the text of an assertion and the AVX2 code, which
is not built here. The registered field-trials header is generated with the pinned
upstream `field_trials.py`.

`internal/audiocore/native/sources.cmake` lists the compiled WebRTC units; CMake
adds the upstream stdlib task-queue factory and implementation. No mock DSP,
decoder, platform factory or transport is substituted. Build settings select
portable C Opus with floating-point API, disable architecture intrinsics and
optional DNN support, and preserve standard Opus concealment. No browser
PeerConnection, ICE or TURN library is linked.

The checked-in archive is a source-distribution convenience. For audit, extract
it with `tar -xJf webrtc-audio-source.tar.xz`, then compare every `src/<path>` with
`upstream.json`. For an upgrade, fetch an explicitly selected upstream revision,
resolve its DEPS, regenerate the source list and field-trials header, rebuild
all native/Wasm targets and rerun conformance and adapter tests. Do not replace
only one platform's dependency or silently repack modified upstream files.

`LICENSES.txt` preserves WebRTC's BSD license/IP grant/authors, Abseil's Apache
license, Opus's BSD notices and the two bundled DSP dependency licenses. It is
packaged with the API/Web images and iOS application. Source files retain their
upstream license headers inside the archive.
