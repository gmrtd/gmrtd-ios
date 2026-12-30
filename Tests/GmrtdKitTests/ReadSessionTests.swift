//
//  ReadSessionTests.swift
//  GmrtdKitTests
//

import CoreNFC
import Foundation
import Testing
@testable import GmrtdKit

/// Reads against scripted chips, with a stand-in for the NFC session: everything between Core NFC
/// and gmrtd, without a device or a document.
@Suite(.serialized)
struct ReadSessionTests {
    static let mrz = MRTDCredential.mrz(GmrtdKitTests.validTD3Line1 + GmrtdKitTests.validTD3Line2)
    static let accessDeniedMessage = MRTDAlertMessage.readFailed(.accessDenied(underlying: "")).defaultMessage

    init() throws {
        // Loading the CSCA pool takes seconds; keep it out of the tests' timeouts.
        try CscaCertPool.preload()
    }

    @Test func aReadDeliversItsResultClosesItsSheetAndReportsProgress() async throws {
        let sessions = FakeSessions()
        let reader = MRTDReader(sessionFactory: sessions.factory)
        let statuses = Recorder<MRTDReadStatus>()
        let aids = Recorder<String>()
        reader.onStatus = { statuses.record($0) }
        reader.onChipConnected = { aids.record($0) }
        let results = Recorder<Result<MRTDReadResult, MRTDReadError>>()

        await MainActor.run { reader.read(credential: Self.mrz) { results.record($0) } }
        try #require(reader.currentRead).startReading(chip: ScriptedChip.refusingBAC(), initialSelectedAID: "A0000002471001")

        #expect(try await results.first().isAccessDenied)
        let session = try #require(sessions.made.first)
        #expect(session.invalidationMessages == [Self.accessDeniedMessage])
        #expect(statuses.all == [.connecting, .readingCardAccess, .pace, .bac])
        #expect(session.alertMessages.last == MRTDReadStatus.bac.defaultMessage)
        #expect(aids.all == ["A0000002471001"])
        #expect(sessions.pollingOptions == [[.pace, .iso14443]])
        #expect(reader.currentRead == nil)
    }

    @Test func everyOptionReachesTheSessionAndGmrtd() async throws {
        let sessions = FakeSessions()
        let reader = MRTDReader(sessionFactory: sessions.factory)
        let statuses = Recorder<MRTDReadStatus>()
        reader.onStatus = { statuses.record($0) }
        let results = Recorder<Result<MRTDReadResult, MRTDReadError>>()
        let options = MRTDReadOptions(skipPace: true, allowBacFallbackOnPaceError: true, requireAuthenticDocument: true,
                                      allowCompromisedKeys: true, skipImages: true, extendedLength: true, includePaceInPolling: false,
                                      aaChallenge: Data(repeating: 0x42, count: 8))

        await MainActor.run { reader.read(credential: Self.mrz, options: options) { results.record($0) } }
        try #require(reader.currentRead).startReading(chip: ScriptedChip.refusingBAC(), initialSelectedAID: "")

        #expect(try await results.first().isAccessDenied)
        #expect(sessions.pollingOptions == [.iso14443])
        // skipPace: gmrtd goes straight from EF.CardAccess to BAC.
        #expect(statuses.all == [.connecting, .readingCardAccess, .bac])
    }

    @Test func anMrziCredentialReachesBAC() async throws {
        let sessions = FakeSessions()
        let reader = MRTDReader(sessionFactory: sessions.factory)
        let results = Recorder<Result<MRTDReadResult, MRTDReadError>>()
        let chip = ScriptedChip.refusingBAC()

        await MainActor.run {
            reader.read(credential: .mrzi(documentNo: "L898902C3", dateOfBirth: "740812", dateOfExpiry: "120415")) {
                results.record($0)
            }
        }
        try #require(reader.currentRead).startReading(chip: chip, initialSelectedAID: "")

        #expect(try await results.first().isAccessDenied)
        #expect(chip.sentInstructions.contains(0x82))
    }

    @Test func anInvalidCredentialFailsTheReadWithoutTouchingTheChip() async throws {
        let sessions = FakeSessions()
        let reader = MRTDReader(sessionFactory: sessions.factory)
        let results = Recorder<Result<MRTDReadResult, MRTDReadError>>()
        let chip = ScriptedChip.refusingBAC()

        await MainActor.run { reader.read(credential: .mrz("not an mrz")) { results.record($0) } }
        try #require(reader.currentRead).startReading(chip: chip, initialSelectedAID: "")

        guard case .failure = try await results.first() else {
            Issue.record("expected the read to fail")
            return
        }
        #expect(chip.sentInstructions.isEmpty)
        let session = try #require(sessions.made.first)
        #expect(session.invalidationMessages.count == 1)
        #expect(session.invalidationMessages.first??.isEmpty == false)
    }

    // The bug this design fixes: a read that outlived its cancelled session went on talking to the
    // chip, using whatever tag, sheet and completion handler the reader held by then.
    @Test func aCancelledReadCantReachTheNextOne() async throws {
        let sessions = FakeSessions()
        let reader = MRTDReader(sessionFactory: sessions.factory)
        let firstResults = Recorder<Result<MRTDReadResult, MRTDReadError>>()
        let secondResults = Recorder<Result<MRTDReadResult, MRTDReadError>>()
        let atGetChallenge = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let firstChip = ScriptedChip.refusingBAC {
            atGetChallenge.signal()
            release.wait()
        }

        await MainActor.run { reader.read(credential: Self.mrz) { firstResults.record($0) } }
        try #require(reader.currentRead).startReading(chip: firstChip, initialSelectedAID: "")
        #expect(await wait(for: atGetChallenge))

        reader.cancel()
        #expect(try await firstResults.first().isInterrupted)

        // A second read starts and finds its chip while the first one's gmrtd work is still
        // waiting on its chip.
        let secondChip = ScriptedChip.refusingBAC()
        await MainActor.run { reader.read(credential: Self.mrz) { secondResults.record($0) } }
        try #require(reader.currentRead).startReading(chip: secondChip, initialSelectedAID: "")
        release.signal()

        #expect(try await secondResults.first().isAccessDenied)
        // After GET CHALLENGE, the first read sent nothing more, to either chip...
        #expect(firstChip.sentInstructions.last == 0x84)
        #expect(secondChip.sentInstructions.first == 0xA4)
        // ...and touched neither the second read's sheet nor its completion handler.
        #expect(sessions.made[1].invalidationMessages == [Self.accessDeniedMessage])
        #expect(firstResults.all.count == 1)
        #expect(secondResults.all.count == 1)
    }

    @Test func aNewReadCanStartRightAfterCancel() async throws {
        let sessions = FakeSessions()
        let reader = MRTDReader(sessionFactory: sessions.factory)
        let firstResults = Recorder<Result<MRTDReadResult, MRTDReadError>>()
        let secondResults = Recorder<Result<MRTDReadResult, MRTDReadError>>()
        let atGetChallenge = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let firstChip = ScriptedChip.refusingBAC {
            atGetChallenge.signal()
            release.wait()
        }

        await MainActor.run { reader.read(credential: Self.mrz) { firstResults.record($0) } }
        try #require(reader.currentRead).startReading(chip: firstChip, initialSelectedAID: "")
        #expect(await wait(for: atGetChallenge))

        // Cancel and read again at once, before the cancelled session has closed.
        await MainActor.run {
            reader.cancel()
            reader.read(credential: Self.mrz) { secondResults.record($0) }
        }
        #expect(sessions.made.count == 2)
        let secondChip = ScriptedChip.refusingBAC()
        try #require(reader.currentRead).startReading(chip: secondChip, initialSelectedAID: "")
        release.signal()

        #expect(try await firstResults.first().isInterrupted)
        #expect(try await secondResults.first().isAccessDenied)
        #expect(firstChip.sentInstructions.last == 0x84)
        #expect(secondChip.sentInstructions.first == 0xA4)
        #expect(firstResults.all.count == 1)
        #expect(secondResults.all.count == 1)
    }

    @Test func readingWhileAReadIsInProgressFailsOnlyTheNewCall() async throws {
        let sessions = FakeSessions()
        let reader = MRTDReader(sessionFactory: sessions.factory)
        let firstResults = Recorder<Result<MRTDReadResult, MRTDReadError>>()
        let secondResults = Recorder<Result<MRTDReadResult, MRTDReadError>>()
        let atGetChallenge = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)

        await MainActor.run { reader.read(credential: Self.mrz) { firstResults.record($0) } }
        let chip = ScriptedChip.refusingBAC {
            atGetChallenge.signal()
            release.wait()
        }
        try #require(reader.currentRead).startReading(chip: chip, initialSelectedAID: "")
        #expect(await wait(for: atGetChallenge))

        await MainActor.run { reader.read(credential: Self.mrz) { secondResults.record($0) } }

        #expect(try await secondResults.first().isInterrupted)
        #expect(sessions.made.count == 1)
        release.signal()
        #expect(try await firstResults.first().isAccessDenied)
        #expect(firstResults.all.count == 1)
    }

    @Test func aReadWhoseSessionEndedStopsAtItsNextApdu() async throws {
        let sessions = FakeSessions()
        let reader = MRTDReader(sessionFactory: sessions.factory)
        let results = Recorder<Result<MRTDReadResult, MRTDReadError>>()
        let atGetChallenge = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let chip = ScriptedChip.refusingBAC {
            atGetChallenge.signal()
            release.wait()
        }

        await MainActor.run { reader.read(credential: Self.mrz) { results.record($0) } }
        let read = try #require(reader.currentRead)
        read.startReading(chip: chip, initialSelectedAID: "")
        #expect(await wait(for: atGetChallenge))

        // The session ends under the read, e.g. the user closes the sheet or it times out.
        sessions.made[0].invalidate()
        #expect(try await results.first().isInterrupted)
        release.signal()

        // The ended read fails its remaining APDUs at once instead of waiting 10 s for each, so
        // gmrtd's runtime, which every call shares, is free again almost straight away.
        let start = ContinuousClock.now
        #expect(isValidMRZ(GmrtdKitTests.validTD3Line1 + GmrtdKitTests.validTD3Line2))
        #expect(ContinuousClock.now - start < .seconds(5))
        #expect(chip.sentInstructions.last == 0x84)
    }

    @Test func aReadFailsWhenNoSessionCanStart() async throws {
        let factories = [
            ReaderSessionFactory(readingAvailable: { false }, makeSession: { _, _ in nil }),
            ReaderSessionFactory(readingAvailable: { true }, makeSession: { _, _ in nil }),
        ]
        for factory in factories {
            let reader = MRTDReader(sessionFactory: factory)
            let results = Recorder<Result<MRTDReadResult, MRTDReadError>>()

            await MainActor.run { reader.read(credential: Self.mrz) { results.record($0) } }

            #expect(try await results.first().isInterrupted)
            #expect(reader.currentRead == nil)
        }
    }
}

// MARK: - Stand-ins

/// Hands out `FakeReaderSession`s in place of Core NFC's sessions.
final class FakeSessions: @unchecked Sendable {
    private let lock = NSLock()
    private var sessions: [FakeReaderSession] = []
    private var options: [NFCTagReaderSession.PollingOption] = []

    var made: [FakeReaderSession] {
        lock.lock()
        defer { lock.unlock() }
        return sessions
    }

    /// The polling option each session was created with.
    var pollingOptions: [NFCTagReaderSession.PollingOption] {
        lock.lock()
        defer { lock.unlock() }
        return options
    }

    var factory: ReaderSessionFactory {
        ReaderSessionFactory(readingAvailable: { true }, makeSession: { pollingOption, delegate in
            let session = FakeReaderSession(read: delegate as? ReadSession)
            self.lock.lock()
            self.sessions.append(session)
            self.options.append(pollingOption)
            self.lock.unlock()
            return session
        })
    }
}

/// Records what a read does to its NFC sheet and, like Core NFC, tells the read once, and
/// asynchronously, when the session is invalidated.
final class FakeReaderSession: ReaderSessionHandle, @unchecked Sendable {
    private let lock = NSLock()
    private weak var read: ReadSession?
    private var messages: [String] = []
    private var invalidations: [String?] = []

    init(read: ReadSession?) {
        self.read = read
    }

    var alertMessage: String {
        get { alertMessages.last ?? "" }
        set {
            lock.lock()
            messages.append(newValue)
            lock.unlock()
        }
    }

    var alertMessages: [String] {
        lock.lock()
        defer { lock.unlock() }
        return messages
    }

    /// Every invalidation, with its error message; only the first one ends the session.
    var invalidationMessages: [String?] {
        lock.lock()
        defer { lock.unlock() }
        return invalidations
    }

    func begin() {}

    func invalidate() {
        invalidated(showing: nil)
    }

    func invalidate(errorMessage: String) {
        invalidated(showing: errorMessage)
    }

    private func invalidated(showing message: String?) {
        lock.lock()
        invalidations.append(message)
        let isFirst = invalidations.count == 1
        lock.unlock()
        guard isFirst, let read else { return }
        DispatchQueue.global().async {
            read.sessionDidInvalidate(NSError(domain: "FakeReaderSession", code: 200,
                                              userInfo: [NSLocalizedDescriptionKey: "Session invalidated"]))
        }
    }
}

/// A chip that answers each APDU with `respond`, asynchronously like Core NFC, and records the
/// instructions it was sent.
final class ScriptedChip: ISO7816Chip, @unchecked Sendable {
    private let lock = NSLock()
    private var instructions: [UInt8] = []
    private let respond: @Sendable (NFCISO7816APDU) -> Data

    init(respond: @escaping @Sendable (NFCISO7816APDU) -> Data) {
        self.respond = respond
    }

    var sentInstructions: [UInt8] {
        lock.lock()
        defer { lock.unlock() }
        return instructions
    }

    func send(_ apdu: NFCISO7816APDU, completion: @escaping @Sendable (Data, UInt8, UInt8, Error?) -> Void) {
        lock.lock()
        instructions.append(apdu.instructionCode)
        lock.unlock()
        DispatchQueue.global().async {
            let response = [UInt8](self.respond(apdu))
            completion(Data(response.dropLast(2)), response[response.count - 2], response[response.count - 1], nil)
        }
    }

    /// A passport without EF.CardAccess, so gmrtd skips PACE and runs BAC, that refuses BAC's
    /// EXTERNAL AUTHENTICATE as a chip does for the wrong MRZ. `atGetChallenge` runs before GET
    /// CHALLENGE is answered, e.g. to hold the read there.
    static func refusingBAC(atGetChallenge: @escaping @Sendable () -> Void = {}) -> ScriptedChip {
        ScriptedChip { apdu in
            switch apdu.instructionCode {
            case 0xA4: // SELECT: the MF and the MRTD application, but no EF (so no EF.CardAccess)
                return apdu.p1Parameter == 0x02 ? Data([0x6A, 0x82]) : Data([0x90, 0x00])
            case 0x84: // GET CHALLENGE
                atGetChallenge()
                return Data((0..<8).map { _ in UInt8.random(in: 0...255) }) + [0x90, 0x00]
            case 0x82: // EXTERNAL AUTHENTICATE
                return Data([0x63, 0x00])
            default:
                return Data([0x6D, 0x00])
            }
        }
    }
}

/// Thread-safe log of callback values.
final class Recorder<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Value] = []

    func record(_ value: Value) {
        lock.lock()
        values.append(value)
        lock.unlock()
    }

    var all: [Value] {
        lock.lock()
        defer { lock.unlock() }
        return values
    }

    /// The first value recorded, waiting up to `timeout` for it.
    func first(within timeout: Duration = .seconds(30)) async throws -> Value {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if let value = all.first {
                return value
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw TimeoutError()
    }
}

struct TimeoutError: Error {}

/// Waits up to `timeout` for `semaphore` without blocking the test's thread.
func wait(for semaphore: DispatchSemaphore, timeout: Duration = .seconds(60)) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if take(semaphore) {
            return true
        }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return false
}

private func take(_ semaphore: DispatchSemaphore) -> Bool {
    semaphore.wait(timeout: .now()) == .success
}

extension Result where Success == MRTDReadResult, Failure == MRTDReadError {
    var isAccessDenied: Bool {
        if case .failure(.accessDenied) = self { return true }
        return false
    }

    var isInterrupted: Bool {
        if case .failure(.interrupted) = self { return true }
        return false
    }
}
