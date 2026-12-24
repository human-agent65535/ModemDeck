import Foundation
// INSERT_PRODUCT_METHODS
private enum Failure: Error { case offline }
@MainActor private final class Harness {
    var sends: [(String, String)] = []
    var sendDone: ((Result<Void, Error>) -> Void)?
    var readDone: ((Result<ModemDeckCallEndOperation.Observation, Error>) -> Void)?
    var scheduled: [() -> Void] = []
    var reads = 0, completed = 0, deferred = 0
    lazy var op = make(waiting: false)
    func make(waiting: Bool, verb: String = "hangup") -> ModemDeckCallEndOperation {
        ModemDeckCallEndOperation(verb: verb, waitingForAnswer: waiting,
            send: { verb, id, done in self.sends.append((verb, id)); self.sendDone = done },
            read: { done in self.reads += 1; self.readDone = done },
            schedule: { _, work in self.scheduled.append(work) },
            onComplete: { _ in self.completed += 1 },
            onDeferred: { _ in self.deferred += 1 })
    }
    func tick() { precondition(!scheduled.isEmpty); scheduled.removeFirst()() }
}
@main @MainActor struct Tests {
    static func main() {
        do {
            let h = Harness(); h.op = h.make(waiting: true)
            h.op.start(); h.op.resume()
            precondition(h.sends.isEmpty && h.reads == 0, "end must wait for the answer HTTP response")
            h.op.answerFinished()
            precondition(h.reads == 1 && h.sends.isEmpty)
            h.readDone?(.success(.owned)); h.tick()
            precondition(h.sends.count == 1 && h.sends[0].0 == "hangup")
            h.sendDone?(.success(()))
            precondition(h.completed == 0, "accepted is not confirmed ended")
            h.readDone?(.success(.ended))
            h.op.answerFinished(); h.op.resume()
            precondition(h.completed == 1 && h.sends.count == 1)
        }
        do {
            let h = Harness(); h.op.start()
            h.sendDone?(.failure(Failure.offline))
            h.readDone?(.failure(Failure.offline)); h.tick()
            precondition(h.sends.count == 1, "no blind retry when reconciliation fails")
            h.readDone?(.success(.ringing)); h.tick()
            precondition(h.sends.count == 2 && h.sends[1].0 == "reject")
            precondition(h.sends[0].1 != h.sends[1].1)
            h.sendDone?(.success(())); h.readDone?(.success(.owned)); h.tick()
            precondition(h.sends.count == 2, "do not resend an accepted command while awaiting its snapshot")
            h.readDone?(.success(.ended))
            precondition(h.completed == 1)
        }
        do {
            let h = Harness(); h.op.start(); h.op.pause()
            h.sendDone?(.failure(Failure.offline))
            precondition(h.reads == 0 && h.completed == 0)
            h.op.resume(); h.readDone?(.success(.occupied))
            precondition(h.completed == 1 && h.sends.count == 1, "never hang up another owner")
        }
        do {
            let h = Harness(); h.op.resume() // A persisted intent always reads first.
            for _ in 0..<5 { h.readDone?(.failure(Failure.offline)); h.tick() }
            h.readDone?(.failure(Failure.offline))
            precondition(h.deferred == 1 && h.completed == 0 && h.sends.isEmpty)
            h.op.resume(); h.readDone?(.success(.ended))
            precondition(h.completed == 1)
        }
        do {
            let h = Harness(); h.op.start(); h.sendDone?(.failure(Failure.offline))
            h.readDone?(.success(.owned)); h.op.cancel(); h.tick()
            precondition(h.sends.count == 1 && h.completed == 0, "cancel invalidates scheduled retries")
        }
        // A modem can take minutes to hang up. The next call waits for this answer, so it is asked for until it comes.
        do {
            let h = Harness(); h.op.start(); h.sendDone?(.success(()))
            for _ in 0..<30 { h.readDone?(.success(.owned)); h.tick() }
            h.readDone?(.success(.ended))
            precondition(h.completed == 1 && h.deferred == 0 && h.sends.count == 1, "a late end must still be noticed")
        }
        // One read that fails in between is not the end of asking; a server that cannot be reached is.
        do {
            let h = Harness(); h.op.start(); h.sendDone?(.success(()))
            for _ in 0..<10 { h.readDone?(.success(.owned)); h.tick() }
            h.readDone?(.failure(Failure.offline))
            precondition(h.deferred == 0, "one failed read must not stop the asking"); h.tick()
            h.readDone?(.success(.owned)); h.tick()
            for _ in 0..<5 { h.readDone?(.failure(Failure.offline)); h.tick() }
            precondition(h.deferred == 0)
            h.readDone?(.failure(Failure.offline))
            precondition(h.deferred == 1 && h.completed == 0)
        }
        // A command that keeps failing is not repeated for as long: the server goes on by itself.
        do {
            let h = Harness(); h.op.start()
            for _ in 0..<30 {
                if let done = h.sendDone { h.sendDone = nil; done(.failure(Failure.offline)) }
                h.readDone?(.success(.owned)); h.tick()
            }
            precondition(h.sends.count == 6 && h.completed == 0 && h.deferred == 0)
        }
        // The answer failed here while the call still rings: another device can answer it.
        do {
            let h = Harness(); h.op = h.make(waiting: false, verb: "release")
            h.op.resume(); h.readDone?(.success(.ringing))
            precondition(h.completed == 1 && h.sends.isEmpty, "a failed answer must not reject the call for the others")
        }
        // The answer went through after all, and nobody else can take the call any more.
        do {
            let h = Harness(); h.op = h.make(waiting: false, verb: "release")
            h.op.resume(); h.readDone?(.success(.owned)); h.tick()
            precondition(h.sends.map(\.0) == ["hangup"])
        }
    }
}
