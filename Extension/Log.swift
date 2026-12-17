import Foundation
import os
import OxtunKit

/// One os.Logger per component. Text marked public is redacted first;
/// hostnames and addresses stay private.
enum Log {
    static let subsystem = "cc.oxtun.Oxtun"

    static let provider = Logger(subsystem: subsystem, category: "provider")
    static let session = Logger(subsystem: subsystem, category: "session")
    static let recovery = Logger(subsystem: subsystem, category: "recovery")
    static let resolver = Logger(subsystem: subsystem, category: "resolver")
    static let engine = Logger(subsystem: subsystem, category: "engine")
    static let events = Logger(subsystem: subsystem, category: "events")
}

extension Logger {
    func errorRedacted(_ text: String) {
        let safe = Redactor.redact(text)
        error("\(safe, privacy: .public)")
    }
}
