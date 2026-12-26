# iOS 配对与推送（中文）

只有安装并连接 Cloudflare Tunnel 后才能创建 iOS 配对。二维码包含自动发现的
Cloudflare API HTTPS 地址和配对码，不包含 LAN 地址，也没有过期时间。
iPhone 用配对码换取自己的凭据，配对码随即失效；build 50 之前的 App 直接把配对码
当作凭据使用。关闭二维码不影响等待配对，凭据由用户或管理员撤销后才失效。
iOS 与 Web 通话复用现有 Call API、通话租约和
公共 PCM 媒体核心，通过 WSS 双向传输 Opus；来电、拨出、接听、静音、DTMF 与
挂断均由 CallKit 作为原生状态所有者。配对后的 iOS 客户端会把 APNs 与 PushKit
token 注册到 `/api/v1/mobile/push`。服务端按用户线路权限发送新短信通知，并只为
允许接听的新来电发送 VoIP push；客户端收到 VoIP payload 后交给 CallKit。
“设置 → 配对”中的测试来电通过 `/api/v1/mobile/push/test-call` 发送一个不会创建
调制解调器通话、通话记录或租约的短时合成 CallKit 来电。Apple Team ID、Key ID、
`.p8` 密钥和 Bundle ID 只保存在服务器本地，
配置方式见[部署说明](../deploy/README.md#apple-push-apns-and-pushkit)。

---

# iOS pairing and push (English)

An iOS pairing can be created only while the installed Cloudflare Tunnel is
connected. The QR payload contains the automatically discovered Cloudflare API
HTTPS origin and a pairing code; it contains no LAN address and has no expiry.
The iPhone exchanges the code for a credential of its own, and the code is
worthless from then on. App builds before 50 use the code itself as their
credential. Each account can retain up to three paired Apple devices and one
pending QR request. Creating a new QR replaces only that pending request, never
an already paired device; closing the QR does not cancel it. Each paired
device remains valid until the user or an administrator revokes it. iOS calls
reuse the Call API, call lease, and shared PCM media core with Web calls, carrying
bidirectional Opus frames over WSS. CallKit
owns incoming and outgoing call state, answering, mute, DTMF, and hang-up.
After pairing, the client registers APNs and PushKit tokens through
`/api/v1/mobile/push`. The server sends new-message alerts according to each
user's line access and sends VoIP pushes only for incoming calls whose effective
policy permits receiving; the client hands those VoIP payloads to CallKit.
Each device row under Settings → Pairing has its own Test Call action, which posts to
`/api/v1/mobile/push/test-call`; it creates a short-lived synthetic CallKit call
without a modem call, call record, or lease. Apple Team ID, Key ID, `.p8`
key, and Bundle ID remain server-local. See the [deployment guide](../deploy/README.md#apple-push-apns-and-pushkit).
