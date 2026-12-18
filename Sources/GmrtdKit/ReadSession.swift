//
//  ReadSession.swift
//  GmrtdKit
//

import Foundation
import CoreNFC
import Security
import Gmrtd

/// The parts of `NFCTagReaderSession` a read uses, so tests can stand in for Core NFC.
protocol ReaderSessionHandle: AnyObject {
    var alertMessage: String { get set }
    func begin()
    func invalidate()
    func invalidate(errorMessage: String)
}

extension NFCTagReaderSession: ReaderSessionHandle {}

/// Creates a read's NFC session. Tests replace it to run reads without Core NFC.
struct ReaderSessionFactory: Sendable {
    var readingAvailable: @Sendable () -> Bool
    var makeSession: @Sendable (NFCTagReaderSession.PollingOption, NFCTagReaderSessionDelegate) -> ReaderSessionHandle?

    static let coreNFC = ReaderSessionFactory(
        readingAvailable: { NFCTagReaderSession.readingAvailable },
        makeSession: { NFCTagReaderSession(pollingOption: $0, delegate: $1, queue: nil) }
    )
}

/// The part of `NFCISO7816Tag` a read uses, so tests can stand in for a chip.
protocol ISO7816Chip: Sendable {
    func send(_ apdu: NFCISO7816APDU, completion: @escaping @Sendable (Data, UInt8, UInt8, Error?) -> Void)
}

private struct CoreNFCChip: ISO7816Chip, @unchecked Sendable {
    let tag: NFCISO7816Tag

    func send(_ apdu: NFCISO7816APDU, completion: @escaping @Sendable (Data, UInt8, UInt8, Error?) -> Void) {
        tag.sendCommand(apdu: apdu, completionHandler: completion)
    }
}

/// One read: its NFC session, chip, credential and completion handler. See `MRTDReader` for why
/// these live here rather than on the reader.
///
/// `@unchecked Sendable`: every mutable property is behind `lock`; the rest is immutable.
final class ReadSession: NSObject, @unchecked Sendable {
    typealias Completion = @Sendable (Result<MRTDReadResult, MRTDReadError>) -> Void

    private weak var reader: MRTDReader?
    private let options: MRTDReadOptions

    private let lock = NSLock()
    /// Cleared, with `completion` and `chip`, when the read ends, so a raw MRZ/CAN/MRZi doesn't
    /// linger while the read's gmrtd work winds down.
    private var credential: MRTDCredential?
    private var completion: Completion?
    private var session: ReaderSessionHandle?
    private var chip: ISO7816Chip?
    /// Set once the read is over for the app: its session was invalidated, it was cancelled, or
    /// its completion handler was called. From then on it sends nothing more to the chip and
    /// reports nothing more, while any gmrtd work it started winds down.
    private var ended = false

    init(reader: MRTDReader, credential: MRTDCredential, options: MRTDReadOptions, completion: @escaping Completion) {
        self.reader = reader
        self.credential = credential
        self.options = options
        self.completion = completion
        super.init()
    }

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    private func alertText(for message: MRTDAlertMessage) -> String {
        reader?.alertText(for: message) ?? message.defaultMessage
    }

    /// Starts the NFC session. Main thread.
    func begin(using factory: ReaderSessionFactory) {
        guard factory.readingAvailable() else {
            finish(.failure(.interrupted(underlying: "NFCTagReaderSession.readingAvailable is false")))
            return
        }

        // .pace lets PACE-capable chips (ID cards, modern passports) negotiate PACE; .iso14443
        // finds BAC-only chips. includePaceInPolling = false forces .iso14443 only, e.g. for
        // connectivity testing.
        let pollingOption: NFCTagReaderSession.PollingOption = options.includePaceInPolling ? [.pace, .iso14443] : .iso14443
        guard let session = factory.makeSession(pollingOption, self) else {
            finish(.failure(.interrupted(underlying: "NFCTagReaderSession could not be created")))
            return
        }
        session.alertMessage = alertText(for: .holdNearReader)
        withLock { self.session = session }
        session.begin()
    }

    /// Ends the read at the caller's request, from any thread. The read stops talking to the chip
    /// at once; its completion handler gets `.interrupted` when the session finishes invalidating.
    func cancel() {
        let session = withLock { () -> ReaderSessionHandle? in
            ended = true
            return self.session
        }
        // On the main thread, where alertMessageProvider runs.
        let invalidate: () -> Void = { session?.invalidate(errorMessage: self.alertText(for: .cancelled)) }
        if Thread.isMainThread {
            invalidate()
        } else {
            DispatchQueue.main.async(execute: invalidate)
        }
    }

    /// Reads `chip`, once the session has connected to it.
    func startReading(chip: ISO7816Chip, initialSelectedAID: String) {
        let isLive = withLock { () -> Bool in
            guard !ended else { return false }
            self.chip = chip
            return true
        }
        guard isLive else { return }

        DispatchQueue.main.async { self.reader?.onChipConnected?(initialSelectedAID) }
        DispatchQueue.global().async {
            self.finishRead(self.performRead())
        }
    }

    /// The session was invalidated: no tag, a failed connection, the user closing the sheet,
    /// `cancel()`, a timeout, or the read finishing (when this is a no-op).
    func sessionDidInvalidate(_ error: Error) {
        withLock {
            ended = true
            session = nil
        }
        DispatchQueue.main.async {
            self.finish(.failure(MRTDReadError.classify(error)))
        }
    }

    /// Runs the (potentially multi-second) gmrtd read on the calling background thread.
    private func performRead() -> Result<MRTDReadResult, MRTDReadError> {
        GmrtdGoRuntime.serialized { () -> Result<MRTDReadResult, MRTDReadError> in
            // Waiting for the runtime can outlast the session; don't start talking to the chip then.
            guard let credential = withLock({ ended ? nil : self.credential }) else {
                return .failure(.interrupted(underlying: "the read ended before gmrtd started"))
            }

            var gmrtdPassword: GmrtdMobileMrtdPassword?
            var err: NSError?
            switch credential {
            case .mrz(let s): gmrtdPassword = GmrtdMobileNewPasswordMrz(s, &err)
            case .can(let c): gmrtdPassword = GmrtdMobileNewPasswordCan(c, &err)
            case .mrzi(let documentNo, let dateOfBirth, let dateOfExpiry):
                gmrtdPassword = GmrtdMobileNewPasswordMrzi(documentNo, dateOfBirth, dateOfExpiry, &err)
            }
            if let err {
                #if DEBUG
                print("credential password error: \(err)")
                #endif
                return .failure(MRTDReadError.classify(err))
            }

            // A local, so it is released inside this closure: see GmrtdGoRuntime.
            guard let gmrtdReader = GmrtdMobileNewReader(self, self) else {
                return .failure(.interrupted(underlying: "GmrtdMobileNewReader returned nil"))
            }

            if options.skipPace {
                gmrtdReader.skipPace()
            }

            if options.allowBacFallbackOnPaceError {
                gmrtdReader.allowBacFallbackOnPaceError()
            }

            if options.requireAuthenticDocument {
                gmrtdReader.requireAuthenticDocument()
            }

            if options.skipImages {
                gmrtdReader.skipImages()
            }

            // Bind an AA challenge rather than relying on the library's internally
            // generated one, so the same nonce can be passed back in at verification
            // time. `options.aaChallenge` (already length-checked in `read`) is used
            // when the caller supplied one — see MRTDReadOptions.aaChallenge's doc
            // comment: only a challenge sourced from the verifying party gives real
            // relay-attack protection. Otherwise fall back to a locally-generated one,
            // which still binds this read to its own later on-device re-verification.
            var aaChallenge: Data?
            var challengeToUse: Data? = options.aaChallenge
            if challengeToUse == nil {
                var randomBytes = [UInt8](repeating: 0, count: 8)
                if SecRandomCopyBytes(kSecRandomDefault, randomBytes.count, &randomBytes) == errSecSuccess {
                    challengeToUse = Data(randomBytes)
                }
            }
            if let challengeToUse {
                do {
                    _ = try gmrtdReader.withAAChallenge(challengeToUse)
                    aaChallenge = challengeToUse
                } catch {
                    #if DEBUG
                    print("gmrtd.withAAChallenge error: \(error)")
                    #endif
                }
            }

            if options.extendedLength {
                do {
                    try gmrtdReader.setApduMaxLe(65536)
                } catch {
                    #if DEBUG
                    print("gmrtd.setApduMaxLe error: \(error)")
                    #endif
                }
            }

            var gmrtdDocument: GmrtdMobileDocument?

            do {
                gmrtdDocument = try gmrtdReader.readDocument(gmrtdPassword, atr: Data(), ats: Data())
            } catch {
                #if DEBUG
                print("gmrtd.readDocument error: \(error)")
                #endif
                return .failure(MRTDReadError.classify(error, readError: gmrtdReader.lastReadError()).withRejectedSummary {
                    try gmrtdReader.rejectedDocument()?.summaryJson()
                })
            }

            var gmrtdSummary: DocumentSummary?

            do {
                if let summaryJson = try gmrtdDocument?.summaryJson() {
                    gmrtdSummary = try DocumentSummary(jsonData: summaryJson)
                }
            } catch let error as DecodingError {
                #if DEBUG
                print("DocumentSummary decoding error: \(error)")
                #endif
                return .failure(.summaryDecodingFailed(underlying: "\(error)"))
            } catch {
                #if DEBUG
                print("gmrtd.summaryJson error: \(error)")
                #endif
                return .failure(MRTDReadError.classify(error))
            }

            var gmrtdCbor: Data?
            do {
                gmrtdCbor = try gmrtdDocument?.documentExCbor()
            } catch {
                #if DEBUG
                print("gmrtd.documentExCbor error: \(error)")
                #endif
            }

            return .success(MRTDReadResult(cborData: gmrtdCbor, summary: gmrtdSummary, aaChallenge: aaChallenge))
        }
    }

    /// Closes the NFC sheet and delivers `result`, unless the read has already ended: it was
    /// cancelled or its session was invalidated, so it has had, or is about to get, `.interrupted`.
    private func finishRead(_ result: Result<MRTDReadResult, MRTDReadError>) {
        DispatchQueue.main.async {
            guard let session = self.withLock({ self.ended ? nil : self.session }) else { return }
            switch result {
            case .success(let readResult):
                guard let handler = self.claimCompletion() else { return }
                session.invalidate()

                // Delay before the NFC screen disappears — completion runs slightly after invalidate.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    handler(.success(readResult))
                }
            case .failure(let error):
                // Must pass an error message: a bare `invalidate()` makes iOS show the sheet's
                // success checkmark (and success feedback) for a failed read.
                session.invalidate(errorMessage: self.alertText(for: .readFailed(error)))
                self.finish(.failure(error))
            }
        }
    }

    /// Calls the completion handler with `result`, unless it has been called already. Main thread.
    private func finish(_ result: Result<MRTDReadResult, MRTDReadError>) {
        claimCompletion()?(result)
    }

    /// Takes the completion handler, exactly once, and ends the read. The reader forgets this read
    /// first, so the handler can start a new one. Main thread.
    private func claimCompletion() -> Completion? {
        let handler = withLock { () -> Completion? in
            ended = true
            let handler = completion
            completion = nil
            credential = nil
            chip = nil
            return handler
        }
        if handler != nil {
            reader?.readDidFinish(self)
        }
        return handler
    }
}

// MARK: - NFCTagReaderSessionDelegate

extension ReadSession: NFCTagReaderSessionDelegate {
    func tagReaderSessionDidBecomeActive(_ session: NFCTagReaderSession) {
        // Nothing to do: polling starts with the session, and the read begins in didDetect.
    }

    func tagReaderSession(_ session: NFCTagReaderSession, didDetect tags: [NFCTag]) {
        guard let tag = tags.first else {
            invalidate(session, showing: .noTagFound)
            return
        }
        session.connect(to: tag) { error in
            if let error {
                self.invalidate(session, showing: .connectionError(underlying: error.localizedDescription))
                return
            }

            guard case .iso7816(let isoTag) = tag else {
                self.invalidate(session, showing: .unsupportedTag)
                return
            }
            self.startReading(chip: CoreNFCChip(tag: isoTag), initialSelectedAID: isoTag.initialSelectedAID)
        }
    }

    func tagReaderSession(_ session: NFCTagReaderSession, didInvalidateWithError error: Error) {
        #if DEBUG
        if let error = error as? NFCReaderError {
            print("NFC session invalidated: \(error.localizedDescription)")
        } else {
            print("NFC session invalidated: \(error)")
        }
        #endif
        sessionDidInvalidate(error)
    }

    private func invalidate(_ session: NFCTagReaderSession, showing message: MRTDAlertMessage) {
        DispatchQueue.main.async {
            session.invalidate(errorMessage: self.alertText(for: message))
        }
    }
}

// MARK: - GmrtdMobileTransceiverProtocol

extension ReadSession: GmrtdMobileTransceiverProtocol {
    /// 6F00, "command aborted, no precise diagnosis": gmrtd's answer for an APDU the chip didn't answer.
    static let commandAborted = Data([0x6F, 0x00])

    func transceive(_ cla: Int, ins: Int, p2: Int, p3: Int, data: Data?, le: Int, encodedData: Data?) -> Data? {
        // Once the read has ended, its chip may be gone: answer at once rather than waiting out
        // the timeout below for every APDU while holding gmrtd's runtime lock.
        guard let chip = withLock({ ended ? nil : self.chip }) else {
            return Self.commandAborted
        }

        // NB p2/p3 here are P1/P2 on the wire (gomobile parameter naming), and Core NFC wants -1,
        // not 0, for no Le.
        let apdu = NFCISO7816APDU(
            instructionClass: UInt8(cla),
            instructionCode: UInt8(ins),
            p1Parameter: UInt8(p2),
            p2Parameter: UInt8(p3),
            data: data ?? Data(),
            expectedResponseLength: le == 0 ? -1 : le
        )

        let response = ResponseSlot()
        let answered = DispatchSemaphore(value: 0)
        chip.send(apdu) { responseData, sw1, sw2, error in
            response.set(error == nil ? responseData + [sw1, sw2] : Self.commandAborted)
            answered.signal()
        }

        // A tag lost mid-APDU might never answer: fail this APDU rather than block gmrtd forever.
        guard answered.wait(timeout: .now() + 10.0) == .success else {
            return Self.commandAborted
        }
        return response.get() ?? Self.commandAborted
    }
}

/// An APDU response, written by Core NFC's callback thread and read by gmrtd's.
private final class ResponseSlot: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Data?

    func set(_ data: Data) {
        lock.lock()
        value = data
        lock.unlock()
    }

    func get() -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

// MARK: - GmrtdMobileReaderStatusProtocol

extension ReadSession: GmrtdMobileReaderStatusProtocol {
    func status(_ phase: Int, dataGroup: Int) {
        let status = MRTDReadStatus.classify(phase: phase, dataGroup: dataGroup)
        DispatchQueue.main.async {
            // An ended read reports nothing: its sheet is gone and the app has had its result.
            guard let session = self.withLock({ self.ended ? nil : self.session }) else { return }
            session.alertMessage = self.alertText(for: .status(status))
            self.reader?.onStatus?(status)
        }
    }
}
