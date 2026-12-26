import Foundation

/// The test's own time, which only `advance` moves.
struct Date: Comparable {
    static var clock = 1000.0
    static let distantPast = Date(seconds: 0)
    let seconds: Double
    init() { seconds = Self.clock }
    init(seconds: Double) { self.seconds = seconds }
    func addingTimeInterval(_ interval: Double) -> Date { Date(seconds: seconds + interval) }
    static func < (left: Date, right: Date) -> Bool { left.seconds < right.seconds }
}
struct Moment { let seconds: Double
    static func now() -> Moment { Moment(seconds: Date.clock) }
    static func + (moment: Moment, delay: Double) -> Moment { Moment(seconds: moment.seconds + delay) }
}
final class Queue {
    var jobs: [(at: Double, run: () -> Void)] = []
    func async(_ work: @escaping () -> Void) { work() }
    func asyncAfter(deadline: Moment, execute work: DispatchWorkItem) { jobs.append((deadline.seconds, { work.perform() })) }
    func asyncAfter(deadline: Moment, execute work: @escaping () -> Void) { jobs.append((deadline.seconds, work)) }
    func advance(_ seconds: Double) {
        let end = Date.clock + seconds
        while let next = jobs.indices.min(by: { jobs[$0].at < jobs[$1].at }), jobs[next].at <= end {
            let job = jobs.remove(at: next)
            Date.clock = max(Date.clock, job.at); job.run()
        }
        Date.clock = end
    }
}
final class Socket { enum Close { case goingAway }; func cancel(with: Close, reason: Data?) {} }
typealias URLSessionWebSocketTask = Socket
enum ModemDeckCallAudioError: Error { case timedOut, callEnded }
struct ModemDeckTestAudioStatus: Decodable {}

// INSERT_PRODUCT_GLOBALS

final class Owner {
    enum Reason { case send }
    let queue = Queue()
    let callID = "call", activeCallsPath = "/api/v1/calls/active"
    var preparation: Int?, preparationCommitted = false
    var commitExchange: Int?, socketLoss: Error?
    var stopped = false, ready = true, sending = false, pingInFlight = false
    var socket: Socket? = Socket()
    var sendQueue: [Data] = [], captureSamples: [Float] = []
    var reconnectDeadline = Date.distantPast, connectDeadline = Date.distantPast
    var reconnectAttempts = 0, reconnectTimeout: DispatchWorkItem?
    var connectCompletion: (() -> Void)?
    var failures: [Error] = [], opened = 0, mediaStates: [String] = []
    final class Ringback { var on = false; func setEnabled(_ enabled: Bool) { on = enabled } }
    var playing = true
    let ringback = Ringback()
    var reportedActive = false, shownAsConnected = 0
    lazy var onBecameActive: (@MainActor () -> Void)? = { [unowned self] in shownAsConnected += 1 }
    /// What the server lists: nil while it cannot be reached.
    var calls: String? = ""

    init(outgoing: Bool) { if outgoing { preparation = 1; preparationCommitted = true } }
    func list(_ phase: String, media: Bool = false, control: String = "owned") {
        calls = #"{"id":"call","phase":"\#(phase)","media_available":\#(media),"control_state":"\#(control)"}"#
    }
    func recordConnectionEvent(_ event: String, error: Error? = nil) {}
    func recordDroppedFrames(_ count: Int, reason: Reason) {}
    func stopAudio() { playing = false }
    func publishMediaState(_ state: String) { mediaStates.append(state) }
    func failMedia(_ error: Error) { failures.append(error); stopped = true }
    func releaseMedia(completion: @escaping (Bool) -> Void) { completion(calls != nil) }
    func openSocket() { opened += 1; ready = true; socket = Socket() }
    func request(path: String, method: String, completion: @escaping (Result<Data, Error>) -> Void) {
        guard let calls else { completion(.failure(URLError(.notConnectedToInternet))); return }
        completion(.success(Data("{\"calls\":[\(calls)]}".utf8)))
    }
    func loseConnection() { transportFailed(task: socket, error: URLError(.networkConnectionLost)) }
    // INSERT_PRODUCT_METHODS
}

@main struct Tests {
    static func main() {
        // The network changes while the other side is still ringing, which can take a minute.
        do {
            let owner = Owner(outgoing: true)
            owner.applyRuntimeState(phase: "ringing-out")
            owner.list("ringing-out"); owner.loseConnection()
            precondition(owner.playing && owner.ringback.on, "the caller must go on hearing that it rings")
            owner.queue.advance(60)
            precondition(owner.playing && owner.ringback.on)
            precondition(owner.failures.isEmpty && owner.opened == 0, "a call that still rings must go on without audio")
            precondition(owner.mediaStates.last == "connecting", "nothing is wrong while it rings")
            owner.list("active"); owner.queue.advance(1)
            precondition(owner.failures.isEmpty && owner.opened == 0, "the modem needs a moment to provide audio")
            owner.list("active", media: true); owner.queue.advance(1)
            precondition(owner.failures.isEmpty && owner.opened == 1, "audio connects once the other side has answered")
            RunLoop.main.run(until: Foundation.Date().addingTimeInterval(0.05))
            precondition(owner.shownAsConnected == 1 && !owner.ringback.on, "the call is shown as connected and stops ringing")
            precondition(!owner.playing, "the ringing has ended before the new connection starts its own audio")
        }
        // The network changes before it even rings.
        do {
            let owner = Owner(outgoing: true)
            owner.applyRuntimeState(phase: "dialing")
            owner.list("dialing"); owner.loseConnection(); owner.queue.advance(3)
            owner.list("ringing-out"); owner.applyRuntimeState(phase: "ringing-out"); owner.queue.advance(5)
            precondition(owner.failures.isEmpty && owner.playing && owner.ringback.on, "the caller must hear when it starts to ring")
        }
        // The server cannot be reached any more.
        do {
            let owner = Owner(outgoing: true)
            owner.list("ringing-out"); owner.loseConnection(); owner.queue.advance(30)
            owner.calls = nil; owner.queue.advance(5)
            precondition(owner.failures.isEmpty)
            owner.queue.advance(4)
            precondition(owner.failures.count == 1, "without the server the call is given up after eight seconds")
        }
        // The other side has hung up.
        do {
            let owner = Owner(outgoing: false)
            owner.applyRuntimeState(phase: "active")
            owner.calls = ""; owner.loseConnection(); owner.queue.advance(1)
            precondition(!owner.playing, "a conversation without a connection has nothing to play")
            precondition(owner.failures.count == 1 && owner.opened == 0, "a call that is over must not be waited for")
        }
        // Another device has taken the call.
        do {
            let owner = Owner(outgoing: false)
            owner.list("active", media: true, control: "occupied"); owner.loseConnection(); owner.queue.advance(1)
            precondition(owner.failures.count == 1 && owner.opened == 0)
        }
        print("media reconnect passed")
    }
}
