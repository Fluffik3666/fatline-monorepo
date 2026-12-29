import Foundation
import os

/// Instruments intervals. Compiled only in Debug builds so Release pays nothing.
enum PerfSignposts {
    #if DEBUG
    private static let signposter = OSSignposter(subsystem: Bundle.main.bundleIdentifier ?? "fatline", category: "perf")
    typealias State = OSSignpostIntervalState

    nonisolated static func begin(_ name: StaticString, _ detail: String = "") -> State {
        let id = signposter.makeSignpostID()
        return signposter.beginInterval(name, id: id, "\(detail, privacy: .public)")
    }

    nonisolated static func end(_ name: StaticString, _ state: State, _ detail: String = "") {
        signposter.endInterval(name, state, "\(detail, privacy: .public)")
    }

    nonisolated static func event(_ name: StaticString, _ detail: String = "") {
        signposter.emitEvent(name, "\(detail, privacy: .public)")
    }
    #else
    struct State: Sendable {}
    @inline(__always) nonisolated static func begin(_ name: StaticString, _ detail: String = "") -> State { State() }
    @inline(__always) nonisolated static func end(_ name: StaticString, _ state: State, _ detail: String = "") {}
    @inline(__always) nonisolated static func event(_ name: StaticString, _ detail: String = "") {}
    #endif
}
