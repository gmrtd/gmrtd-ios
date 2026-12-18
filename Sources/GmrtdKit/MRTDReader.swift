//
//  MRTDReader.swift
//  GmrtdKit
//

import Foundation
import CoreNFC

/// Drives an NFC session end-to-end to read an MRTD (passport/ID card) chip via gmrtd:
/// polling, APDU transport, PACE/BAC negotiation, and data group extraction.
///
/// Each read runs in its own `ReadSession`, which owns that read's NFC session, chip,
/// credential and completion handler. A read can outlive its NFC session: after `cancel()`,
/// the user closing the sheet or the session timing out, the gmrtd work it started still
/// finishes in the background. Because nothing a read touches lives on this type, that work
/// can't reach a later read's chip, sheet or completion handler.
///
/// `@unchecked Sendable`: every stored property is behind `stateLock`, apart from the
/// immutable `sessionFactory`.
public final class MRTDReader: NSObject, @unchecked Sendable {
    /// Structured progress updates, fired on the main thread.
    public var onStatus: (@Sendable (MRTDReadStatus) -> Void)? {
        get { withState { $0.onStatus } }
        set { withState { $0.onStatus = newValue } }
    }
    /// Fired on the main thread the moment the ISO7816 chip connection is established.
    /// Use this to start progress / haptic feedback in the UI. The parameter is the
    /// AID iOS auto-selected during polling (`NFCISO7816Tag.initialSelectedAID`),
    /// handed up for callers who want to record it (e.g. in analytics).
    public var onChipConnected: (@Sendable (String) -> Void)? {
        get { withState { $0.onChipConnected } }
        set { withState { $0.onChipConnected = newValue } }
    }
    /// Supplies the text shown on the system NFC sheet, e.g. to localize it. Called on
    /// the main thread for every message GmrtdKit is about to show; return `nil` to
    /// keep `message.defaultMessage` (GmrtdKit's built-in English text).
    ///
    /// ```swift
    /// reader.alertMessageProvider = { message in
    ///     switch message {
    ///     case .holdNearReader: return String(localized: "nfc.holdNearReader")
    ///     case .status(.pace), .status(.bac): return String(localized: "nfc.authenticating")
    ///     default: return nil
    ///     }
    /// }
    /// ```
    public var alertMessageProvider: (@Sendable (MRTDAlertMessage) -> String?)? {
        get { withState { $0.alertMessageProvider } }
        set { withState { $0.alertMessageProvider = newValue } }
    }

    private struct State {
        var onStatus: (@Sendable (MRTDReadStatus) -> Void)?
        var onChipConnected: (@Sendable (String) -> Void)?
        var alertMessageProvider: (@Sendable (MRTDAlertMessage) -> String?)?
        /// The read whose completion handler hasn't been called yet, if any.
        var current: ReadSession?
    }

    private let stateLock = NSLock()
    private var state = State()
    private let sessionFactory: ReaderSessionFactory

    public override init() {
        sessionFactory = .coreNFC
        super.init()
    }

    /// Reads through `sessionFactory` instead of Core NFC. For tests.
    init(sessionFactory: ReaderSessionFactory) {
        self.sessionFactory = sessionFactory
        super.init()
    }

    private func withState<T>(_ body: (inout State) -> T) -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return body(&state)
    }

    /// Resolves the text to show on the NFC sheet for `message`, preferring the
    /// caller's `alertMessageProvider` and falling back to the built-in default.
    func alertText(for message: MRTDAlertMessage) -> String {
        alertMessageProvider?(message) ?? message.defaultMessage // getter locks internally; provider runs unlocked
    }

    /// Starts an NFC session and reads the document. Must be called from the main thread.
    ///
    /// One read at a time: calling this while a read is in progress fails the new call at
    /// once with `.interrupted`, and leaves the read in progress alone. A completion handler
    /// can start the next read, and so can the caller straight after `cancel()`.
    ///
    /// See `MRTDReadOptions.aaChallenge` — for real relay-attack protection, supply a
    /// challenge sourced from your relying party (server) via `options`, rather than
    /// relying on the locally-generated fallback.
    public func read(credential: MRTDCredential,
                      options: MRTDReadOptions = MRTDReadOptions(),
                      completion: @escaping @Sendable (Result<MRTDReadResult, MRTDReadError>) -> Void) {
        dispatchPrecondition(condition: .onQueue(.main))
        if let challenge = options.aaChallenge, challenge.count != 8 {
            completion(.failure(.invalidAAChallenge))
            return
        }

        let read = ReadSession(reader: self, credential: credential, options: options, completion: completion)
        let isOnlyRead = withState { state -> Bool in
            guard state.current == nil else { return false }
            state.current = read
            return true
        }
        guard isOnlyRead else {
            completion(.failure(.interrupted(underlying: "MRTDReader.read was called while another read is in progress")))
            return
        }
        read.begin(using: sessionFactory)
    }

    /// Cancels an in-flight read, e.g. from a caller-side watchdog timeout. Safe to
    /// call from any thread. The completion handler passed to `read` is still called,
    /// with `.failure(.interrupted)`, once the session finishes invalidating. The NFC
    /// sheet shows its error state with the `.cancelled` alert message, not the success
    /// checkmark. The read sends nothing more to the chip.
    ///
    /// A new read can start straight away, before that completion handler runs: Core NFC runs
    /// one reader session at a time, so the new session starts once the cancelled one has closed.
    public func cancel() {
        let read = withState { state -> ReadSession? in
            let read = state.current
            state.current = nil
            return read
        }
        read?.cancel()
    }

    /// The read in progress, if any. For tests.
    var currentRead: ReadSession? {
        withState { $0.current }
    }

    /// Called by `read` just before its completion handler runs, so the handler can start a new read.
    func readDidFinish(_ read: ReadSession) {
        withState { state in
            if state.current === read {
                state.current = nil
            }
        }
    }
}
