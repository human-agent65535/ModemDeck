import Foundation
import os

struct ModemDeckCopyItem: Equatable { let label: String; let value: String }
struct ModemDeckSessionController { func text(_ chinese: String, _ english: String) -> String { chinese } }

// INSERT_PRODUCT_METHODS

@main struct Tests {
    static func record(name: String?, number: String) -> ModemDeckCallRecord {
        ModemDeckCallRecord(id: "call", lineId: "line", direction: "incoming", remoteNumber: number, contactName: name, contactId: nil,
                            startedAt: "", endedAt: nil, durationSeconds: 0, missed: true, read: false, favorite: false, failureCode: nil)
    }
    static func recorded(name: String?, number: String) -> ModemDeckRecordingCall {
        ModemDeckRecordingCall(id: "call", lineId: "line", direction: "incoming", remoteNumber: number, contactName: name, contactId: nil,
                               startedAt: "", endedAt: nil, durationSeconds: 0, missed: false, failureCode: nil)
    }

    static func main() {
        ModemDeckErrorLanguage.setChinese(true)
        // A caller can hide the number: the call says so, and there is nothing to copy.
        for (name, number, shown, copied) in [
            ("Ada", "+8613000000101", "Ada", ["Ada", "+8613000000101"]),
            (nil, "+8613000000101", "+8613000000101", ["+8613000000101", "+8613000000101"]),
            (nil, "", "未知号码", []), ("", "", "未知号码", [])
        ] as [(String?, String, String, [String])] {
            precondition(record(name: name, number: number).displayName == shown)
            precondition(recorded(name: name, number: number).displayName == shown)
            precondition(ModemDeckSessionController().callCopyItems(name: shown, number: number).map(\.value) == copied)
        }

        // The code kept with a failed call is for developers.
        precondition(ModemDeckAPIError.callFailure(code: "busy") == "通话失败")
        precondition(ModemDeckAPIError.callFailure(code: "network_rejected") == "移动网络拒绝了此请求。")
        ModemDeckErrorLanguage.setChinese(false)
        precondition(record(name: nil, number: "").displayName == "Unknown number" && ModemDeckAPIError.callFailure(code: "busy") == "Call failed")
        print("call names passed")
    }
}
