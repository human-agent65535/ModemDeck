import Foundation

struct ModemDeckOutgoingMessage {
    enum State { case sending }
    let id: String, content: String, state: State, triedAt: Date?, delivery: ModemDeckDelivery
    func follows(_ messageID: Int64) -> Bool { true }
}
enum ModemDeckDateText { static func timestamp(_ date: Date, fractionalSeconds: Bool) -> String { "" } }

// INSERT_PRODUCT_METHODS

@main struct Tests {
    /// A message as the server sends it, the way the app reads and shows it.
    static func entry(_ fields: String) -> ModemDeckConversationEntry {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let json = #"{"id": 813, "line_id": "line", "peer": "95588", "direction": "incoming", "timestamp": "2026-12-20T01:02:03Z", "type": 1, "status": 3, "# + fields + "}"
        let message = try! decoder.decode(ModemDeckMessage.self, from: Data(json.utf8))
        // What was read once is shown from the cache the next time.
        let cached = try! JSONDecoder().decode(ModemDeckMessage.self, from: JSONEncoder().encode(message))
        precondition(cached == message)
        return ModemDeckConversationEntry.conversation([message], outbox: [])[0]
    }

    /// The text with the addresses in brackets, each followed by what a tap asks to open.
    static func shown(_ entry: ModemDeckConversationEntry) -> String {
        entry.linkedContent.runs[\.link].map { link, range in
            let text = String(entry.linkedContent[range].characters)
            return link.map { "[\(text)](\($0.absoluteString))" } ?? text
        }.joined()
    }

    static func main() {
        let bank = entry(#""content": "【银行】验证码 482913，5 分钟内有效。详情 95588.cn/abc。", "code": "482913", "links": [{"text": "95588.cn/abc", "url": "http://95588.cn/abc", "host": "95588.cn"}]"#)
        precondition(bank.code == "482913")
        precondition(shown(bank) == "【银行】验证码 482913，5 分钟内有效。详情 [95588.cn/abc](http://95588.cn/abc)。", shown(bank))

        let plain = entry(#""content": "明天见""#)
        precondition(plain.code == nil && plain.links.isEmpty && shown(plain) == "明天见")

        // The second address begins with the first, which also stands in the text once more: each is looked for after the one before it.
        let several = entry(#""content": "a.cn/x 和 a.cn/xy，还是 a.cn/x", "links": [{"text": "a.cn/x", "url": "http://a.cn/x", "host": "a.cn"}, {"text": "a.cn/xy", "url": "http://a.cn/xy", "host": "a.cn"}, {"text": "a.cn/x", "url": "http://a.cn/x", "host": "a.cn"}]"#)
        precondition(shown(several) == "[a.cn/x](http://a.cn/x) 和 [a.cn/xy](http://a.cn/xy)，还是 [a.cn/x](http://a.cn/x)", shown(several))
        precondition(several.destinations.map(\.url) == ["http://a.cn/x", "http://a.cn/xy"], "\(several.destinations)")

        let foreign = entry(#""content": "看 https://例子.测试/图", "links": [{"text": "https://例子.测试/图", "url": "https://xn--fsqu00a.xn--0zwm56d/%E5%9B%BE", "host": "xn--fsqu00a.xn--0zwm56d"}]"#)
        precondition(shown(foreign) == "看 [https://例子.测试/图](https://xn--fsqu00a.xn--0zwm56d/%E5%9B%BE)", shown(foreign))
        print("message content passed")
    }
}
