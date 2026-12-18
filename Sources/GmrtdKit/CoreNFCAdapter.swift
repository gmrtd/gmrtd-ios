//
//  CoreNFCAdapter.swift
//  GmrtdKit
//

import Foundation
import CoreNFC

// Connects a ReadSession to Core NFC. This code only runs with NFC hardware, so neither the
// simulator nor CI can exercise it, and ci.yml leaves this file out of SonarCloud's coverage.
// Keep it a thin translation: anything that can be tested belongs in ReadSession.

extension NFCTagReaderSession: ReaderSessionHandle {}

extension ReaderSessionFactory {
    static let coreNFC = ReaderSessionFactory(
        readingAvailable: { NFCTagReaderSession.readingAvailable },
        makeSession: { NFCTagReaderSession(pollingOption: $0, delegate: $1, queue: nil) }
    )
}

private struct CoreNFCChip: ISO7816Chip, @unchecked Sendable {
    let tag: NFCISO7816Tag

    func send(_ apdu: NFCISO7816APDU, completion: @escaping @Sendable (Data, UInt8, UInt8, Error?) -> Void) {
        tag.sendCommand(apdu: apdu, completionHandler: completion)
    }
}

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
