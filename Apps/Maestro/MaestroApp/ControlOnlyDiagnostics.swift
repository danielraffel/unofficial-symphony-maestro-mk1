import Foundation
import MaestroCore
import MaestroDevice

extension AppState {
    /// The detailed, redacted-by-construction control-only portion of a
    /// diagnostics report. It contains session facts and opcodes, never device
    /// identity, registry values, tokens, user names or paths.
    var controlOnlyDiagnosticDetails: String? {
        var sessions: [(DeviceUnit, ControlOnlySession)] = []
        if controlOnlySession.isActive(in: self) || controlOnlySession.openedAt != nil { sessions.append((.a, controlOnlySession)) }
        if let second = secondControlOnlySession, second.isActive(in: self) || second.openedAt != nil { sessions.append((.b, second)) }
        guard !sessions.isEmpty else { return nil }
        var out = ["Pro Tools HD / Standalone detail"]
        for (slot, session) in sessions {
            let title = session === controlOnlySession && controlOnlyPair == nil ? "Symphony" : slot.symphonyTitle
            out.append("\(title) session")
            if let health = session.requestHealth {
                let snap = health.snapshot()
                out.append("Request health")
                out.append("  opcode | successes | failures | slowest")
                for item in snap.entries {
                    out.append(String(format: "  0x%02X | %llu | %llu | %.3f s", item.opcode, item.successes, item.failures, item.slowestSeconds))
                }
                let first = snap.firstFailureOpcode.map { String(format: "0x%02X", $0) } ?? "none"
                let error = snap.firstFailureError ?? "none"
                let after = snap.firstFailureAfterConnect.map { String(format: "%.3f s", $0) } ?? "none"
                out.append("  first failure: opcode \(first), error \(error), \(after) after connecting")
                out.append("  first success: \(snap.firstSuccessAt.map { String(format: "%.3f s", $0 - snap.connectedAt) } ?? "none") after connecting")
                out.append("  last success: \(snap.lastSuccessAt.map { String(format: "%.3f s", $0 - snap.connectedAt) } ?? "none") after connecting")
                out.append("  failures since last success: \(snap.failuresSinceSuccess)")
                out.append("  failed polls since last success: \(snap.consecutiveFailedPolls)")
            }
            if !session.notAnsweringPeriods.isEmpty {
                out.append("Not-answering periods")
                for period in session.notAnsweringPeriods {
                    let opened = session.openedAt ?? 0
                    let end = period.end.map { String(format: "%.0f s", $0 - opened) } ?? "now (ongoing)"
                    out.append(String(format: "  from %.0f s to %@ after connecting", period.start - opened, end))
                }
            } else { out.append("Not-answering periods: none") }
            out.append("Clock changes (last 20):")
            out.append(contentsOf: session.clockEvents.isEmpty ? ["  none recorded"] : session.clockEvents.map { "  " + $0 })
            let pollingDuration = session.pollingSeconds + (session.pollingSince.map { max(0, controlOnlyNow() - $0) } ?? 0)
            let polling = session.pollingSince != nil ? "on now" : session.pollingSeconds > 0 ? "off now" : "never on"
            out.append(String(format: "Live meters (only while Input or Output is visible): %@, %.0f s in all, last page: %@", polling, pollingDuration, session.lastPollingPage ?? "none"))
            let firstRead: String
            if let opened = session.openedAt, let first = session.firstFullSettingsReadAt {
                firstRead = String(format: "%.3f s", first - opened)
            } else { firstRead = "none" }
            out.append("Connection history (last 20):")
            out.append(contentsOf: session.connectionEvents.isEmpty ? ["  none recorded"] : session.connectionEvents.map { "  " + $0 })
            out.append("Seconds from connect to first full settings read: \(firstRead)")
            let cards = [session.cards.0?.productName, session.cards.1?.productName].compactMap { $0 }
            out.append("FPGA/board versions shown in Info: " + (session.fpgaVersions.map { versions in
                SymphonyVersions.componentsToRead(slot1: session.cards.0, slot2: session.cards.1).compactMap { component in
                    versions.text(component).map { "\(component)=\($0)" }
                }.joined(separator: ", ")
            } ?? "not read") + "; cards: " + (cards.isEmpty ? "none found" : cards.joined(separator: ", ")))
        }
        return out.joined(separator: "\n")
    }
}
