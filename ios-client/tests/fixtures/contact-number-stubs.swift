import Foundation
import os

// INSERT_PRODUCT_METHODS

@main struct Tests {
    /// The app with two lines, the default one and the country each SIM card comes from.
    static func bootstrap(default defaultLine: String, _ countries: KeyValuePairs<String, String?>) -> ModemDeckBootstrap {
        let lines = countries.map { id, country in
            ModemDeckLine(id: id, phoneNumber: "", operatorName: "", homeCountryIso: country, servingOperatorName: "", registrationState: "home",
                          roaming: false, deviceName: "", lineLabel: id, lineColor: nil, state: nil, signalQuality: nil, capabilities: nil)
        }
        // The default line is out of service: only the catalog still names it.
        return ModemDeckBootstrap(
            capabilities: .init(agentConnected: true, dial: true, message: true, wssAudio: true, deviceControl: false, volteControl: false,
                                vowifiControl: false, unavailableReasons: nil),
            lines: lines.filter { $0.id != defaultLine }, lineCatalog: lines,
            lineSettings: .init(defaultLineId: defaultLine, revision: 1), systemSettings: .init(language: "auto", revision: 1))
    }

    static func refusedPhone(_ answer: String, status: Int = 400) -> Int? {
        let body = ModemDeckServerError.decode(Data(answer.utf8))
        return ModemDeckAPIError.server(status: status, code: body?.code ?? "", body: body).refusedPhoneIndex
    }

    static func main() {
        // A number typed without a country code belongs to the country of the default line.
        precondition(bootstrap(default: "B", ["A": "VN", "B": "cn"]).homeCountry == "CN")
        precondition(bootstrap(default: "B", ["A": "VN", "B": ""]).homeCountry == "VN", "the default line's card does not say its country")
        precondition(bootstrap(default: "", ["A": "", "B": "CN"]).homeCountry == "CN", "nobody chose a default line")
        precondition(bootstrap(default: "A", ["A": nil, "B": nil]).homeCountry == "", "a server that does not know the countries")

        // The server names the number it refuses.
        precondition(refusedPhone(#"{"code":"invalid_contact","message":"Contact data is invalid","field":"phones[1].number"}"#) == 1)
        precondition(refusedPhone(#"{"code":"invalid_contact","message":"Contact data is invalid","field":"notes"}"#) == nil)
        precondition(refusedPhone(#"{"code":"revision_conflict","message":"Contact changed since it was loaded","field":"revision"}"#, status: 409) == nil)
        print("contact numbers passed")
    }
}
