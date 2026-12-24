// The only file that calls the engine's C ABI (engine/include/oxtun_engine.h),
// which reaches Swift through the target's bridging header.

import Foundation
import os
import OxtunKit

struct EngineFailure: Error, Sendable {
    var message: String
}

/// Owns the engine handle.
///
/// Engine calls can block for many seconds (statistics up to 15 s, rebind up
/// to 30 s), so each runs on this object's serial queue and callers await the
/// result; the session actor is never blocked. Once `stop` has been requested
/// no queued call reaches the engine: stop waits only for a call that is
/// already inside it, which cannot be interrupted from here.
final class Engine: Sendable {
    private struct Handle: @unchecked Sendable {
        let pointer: OpaquePointer
    }

    private struct State {
        var handle: Handle?
        var stopping = false
    }

    private let queue: DispatchQueue
    private let state: OSAllocatedUnfairLock<State>

    private init(handle: Handle, queue: DispatchQueue) {
        self.queue = queue
        self.state = OSAllocatedUnfairLock(initialState: State(handle: handle))
    }

    deinit {
        // Reached only if a session was dropped without stop(); never leak a running device.
        // The handle is taken under the lock, as in stop(), so a stop that is
        // still queued and this one cannot both reach the engine.
        queue.async { [state] in
            let handle = state.withLock { state -> Handle? in
                defer { state.handle = nil }
                return state.handle
            }
            if let handle { oxtun_stop(handle.pointer) }
        }
    }

    static var version: String {
        guard let pointer = oxtun_version() else { return "unknown" }
        return String(cString: pointer)
    }

    /// The engine dup()s `tunFD`; the caller keeps ownership of the original.
    static func start(config: EngineConfig, tunFD: Int32) async throws -> Engine {
        installLogger()
        let json = try encode(config)
        let queue = DispatchQueue(label: "cc.oxtun.Oxtun.engine", qos: .userInitiated)
        let result: Result<Handle, EngineFailure> = await withCheckedContinuation { continuation in
            queue.async {
                var errorOut: UnsafeMutablePointer<CChar>?
                let pointer = json.withCString { oxtun_start($0, tunFD, &errorOut) }
                let message = takeString(errorOut)
                if let pointer {
                    continuation.resume(returning: .success(Handle(pointer: pointer)))
                } else {
                    continuation.resume(returning: .failure(
                        EngineFailure(message: Redactor.redact(message ?? "unknown engine error"))))
                }
            }
        }
        return Engine(handle: try result.get(), queue: queue)
    }

    /// nil when the engine took the document, otherwise why it refused it.
    func reconfigure(_ config: EngineConfig) async -> EngineFailure? {
        guard let json = try? Self.encode(config) else {
            return EngineFailure(message: "configuration could not be encoded")
        }
        let outcome: EngineFailure?? = await perform { pointer in
            var errorOut: UnsafeMutablePointer<CChar>?
            let result = json.withCString { oxtun_reconfigure(pointer, $0, &errorOut) }
            let message = Self.takeString(errorOut).map(Redactor.redact)
            switch result {
            case 0:
                return nil
            case 1:
                // Taken, but no UDP socket yet (the engine retries and reports
                // it through transport_up), or still being applied.
                Log.engine.warning("\(message ?? "reconfigure incomplete", privacy: .public)")
                return nil
            default:
                return EngineFailure(message: message ?? "reconfigure failed")
            }
        }
        guard let outcome else { return EngineFailure(message: "engine stopped") }
        return outcome
    }

    /// nil when the engine has stopped, hit its internal timeout, or returned
    /// a document that does not decode.
    func stats() async -> EngineStats? {
        let text: String?? = await perform { Self.takeString(oxtun_stats_json($0)) }
        guard let text = text ?? nil else { return nil }
        do {
            return try JSONDecoder().decode(EngineStats.self, from: Data(text.utf8))
        } catch {
            Log.engine.errorRedacted("undecodable stats document: \(error.localizedDescription)")
            return nil
        }
    }

    /// False means the socket could not be bound yet; the engine keeps
    /// retrying by itself (see `EngineStats.transportUp`). Same for `resume`.
    func rebind() async -> Bool {
        await perform { oxtun_rebind($0) == 0 } ?? false
    }

    func suspend() async -> Bool {
        await perform { oxtun_suspend($0) == 0 } ?? false
    }

    func resume() async -> Bool {
        await perform { oxtun_resume($0) == 0 } ?? false
    }

    /// Idempotent. Calls not yet started are dropped at once. Returns false if
    /// the engine was still busy after `timeout`; the stop then finishes in
    /// the background.
    @discardableResult
    func stop(timeout: TimeInterval) async -> Bool {
        state.withLock { $0.stopping = true }
        let gate = OSAllocatedUnfairLock<CheckedContinuation<Bool, Never>?>(initialState: nil)
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            gate.withLock { $0 = continuation }
            let finish: @Sendable (Bool) -> Void = { value in
                let pending = gate.withLock { slot -> CheckedContinuation<Bool, Never>? in
                    defer { slot = nil }
                    return slot
                }
                pending?.resume(returning: value)
            }
            queue.async { [state] in
                let handle = state.withLock { state -> Handle? in
                    defer { state.handle = nil }
                    return state.handle
                }
                if let handle { oxtun_stop(handle.pointer) }
                finish(true)
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { finish(false) }
        }
    }

    /// Runs `body` on the engine queue; nil if stop was requested first.
    private func perform<T: Sendable>(_ body: @escaping @Sendable (OpaquePointer) -> T) async -> T? {
        await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
            queue.async { [state] in
                guard let handle = state.withLock({ $0.stopping ? nil : $0.handle }) else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: body(handle.pointer))
            }
        }
    }

    // MARK: - Helpers

    private static func encode(_ config: EngineConfig) throws -> String {
        // Contains the private key: never log this string.
        let encoder = JSONEncoder()
        // Base64 keys contain `/`. Escaped, the engine's parser would unescape them into a buffer it does not scrub.
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let data = try encoder.encode(config)
        return String(decoding: data, as: UTF8.self)
    }

    /// Copies and frees an engine-owned string.
    private static func takeString(_ pointer: UnsafeMutablePointer<CChar>?) -> String? {
        guard let pointer else { return nil }
        defer { oxtun_string_free(pointer) }
        return String(cString: pointer)
    }

    // MARK: - Logging

    /// Engine lines above this level (debug, trace) are never asked for.
    fileprivate static let maxLogLevel: Int32 = 2

    /// The header allows one install per process, and the system extension
    /// process hosts many tunnel sessions over its lifetime.
    private static let loggerInstalled: Void = {
        oxtun_set_logger(engineLogCallback, nil, maxLogLevel)
    }()

    static func installLogger() {
        _ = loggerInstalled
    }
}

/// Caps what the engine can write to the system log from this root process.
struct LogBudget {
    static let linesPerWindow = 40
    static let window: UInt64 = 1_000_000_000

    var windowStart: UInt64 = 0
    var used = 0
    var dropped = 0

    /// Whether to emit this line, and how many were dropped since the last one emitted.
    mutating func admit(now: UInt64) -> (emit: Bool, droppedBefore: Int) {
        if now &- windowStart >= Self.window {
            windowStart = now
            used = 0
        }
        guard used < Self.linesPerWindow else {
            dropped += 1
            return (false, 0)
        }
        used += 1
        defer { dropped = 0 }
        return (true, dropped)
    }
}

private let engineLogBudget = OSAllocatedUnfairLock(initialState: LogBudget())

// A C function pointer cannot capture, so the sink only touches globals.
private let engineLogCallback: @convention(c) (UnsafeMutableRawPointer?, Int32, UnsafePointer<CChar>?) -> Void = { _, level, message in
    // Cheap checks first: no string copy or redaction for a line that is dropped.
    guard let message, level <= Engine.maxLogLevel else { return }
    let verdict = engineLogBudget.withLock { $0.admit(now: DispatchTime.now().uptimeNanoseconds) }
    guard verdict.emit else { return }
    if verdict.droppedBefore > 0 {
        Log.engine.warning("\(verdict.droppedBefore, privacy: .public) engine log lines dropped (rate limit)")
    }
    // The engine promises no private keys in logs; redact anyway.
    let text = Redactor.redact(String(cString: message))
    switch level {
    case 0: Log.engine.error("\(text, privacy: .public)")
    case 1: Log.engine.warning("\(text, privacy: .public)")
    default: Log.engine.info("\(text, privacy: .public)")
    }
}
