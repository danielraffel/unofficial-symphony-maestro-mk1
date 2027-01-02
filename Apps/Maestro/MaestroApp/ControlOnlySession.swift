import Foundation
import MaestroCore
import MaestroDevice
import Observation

/// A session moves with its attachment. Only the primary resolves through
/// AppState.device. An obsolete session must never resolve a replacement.
@Observable
final class ControlOnlySession {
    private(set) var secondaryConnection: ControlOnlyConnection?
    @ObservationIgnored var secondaryGeneration = UUID()
    // Continue checking remapped callbacks after a pair collapses.
    @ObservationIgnored var requiresValidation = false
    @ObservationIgnored var refreshTask: Task<Void, Never>?

    func connection(in state: AppState) -> ControlOnlyConnection? {
        self === state.controlOnlySession ? state.device as? ControlOnlyConnection : secondaryConnection
    }

    func generation(in state: AppState) -> UUID {
        self === state.controlOnlySession ? state.unitAGeneration : secondaryGeneration
    }

    func isActive(in state: AppState) -> Bool {
        connection(in: state) != nil && (state.connectionMode == .hardware || state.controlOnlySimulation != nil
                                         || self === state.secondControlOnlySession)
    }

    /// Do not touch route and bank history or an admitted format transaction.
    func assignSecondary(_ connection: ControlOnlyConnection?) {
        if secondaryConnection !== connection { secondaryGeneration = UUID() }
        secondaryConnection = connection
    }

    func invalidateEdits() {
        secondaryGeneration = UUID()
        refreshTask?.cancel()
        refreshTask = nil
        knobOwners.removeAll()
        levelGesture = nil
        waitingEdits.removeAll()
        busy = false
        rows = []
        cards = (nil, nil)
        clock = nil
        retryAt = 0
        retryDelay = 0
        panelPollAt = .infinity
    }

    var rows: [ControlOnlySetting] = []
    var failedEdits: [String: UInt8] = [:]
    var cards: (IOCardType?, IOCardType?) = (nil, nil)
    var report: XPCHelperVersionReply?
    var clock: ControlOnlyClock?
    var busy = false {
        didSet {
            if !busy {
                readingBack = false
                chosen = nil
                wakeKnobs()
            }
        }
    }
    /// Nothing is being written: what is left of an edit, or the 10-second
    /// front panel check, only reads. Ends with `busy`. An edit made now waits
    /// for the reads instead of being lost (`editControlOnly`).
    var readingBack = false
    /// A choice the unit has accepted, for its menu to show while the settings
    /// that depend on it are re-read. Ends with `busy`. Never used as the
    /// setting's value: the level decides which controls a strip has.
    var chosen: (key: ControlOnlyKey, value: UInt8)?
    /// The latest edit waiting for `readingBack` to end, per setting.
    @ObservationIgnored var waitingEdits: [ControlOnlyKey: UUID] = [:]
    /// Meters keep moving while a knob or fader is held and while settings are
    /// re-read after an edit: the helper takes one request at a time. They pause
    /// for an edit's own writes, because a headphone source change depends on two
    /// reads with nothing in between (`ControlOnlyEdit.setHeadphone`), and for
    /// the reads at connect and on a retry.
    var metersMayRead: Bool { !busy || readingBack }
    var levelGesture: ControlOnlyLevelGesture? {
        didSet { if levelGesture == nil { wakeKnobs() } }
    }
    var metersUnavailable = false

    // Bounded diagnostics for this attachment. These values are deliberately
    // session-scoped and contain no hardware identity.
    @ObservationIgnored var requestHealth: ControlOnlyRequestHealth?
    var notAnswering = false
    @ObservationIgnored var notAnsweringPeriods: [(start: TimeInterval, end: TimeInterval?)] = []
    @ObservationIgnored var connectionEvents: [String] = []
    @ObservationIgnored var clockEvents: [String] = []
    @ObservationIgnored var openedAt: TimeInterval?
    @ObservationIgnored var firstFullSettingsReadAt: TimeInterval?
    @ObservationIgnored var pollingSince: TimeInterval?
    @ObservationIgnored var pollingSeconds: TimeInterval = 0
    @ObservationIgnored var lastPollingPage: String?
    @ObservationIgnored private var lastClockSignature: String?

    enum HealthTransition { case none, entered, left }

    private func note(_ event: String, in list: ReferenceWritableKeyPath<ControlOnlySession, [String]>) {
        self[keyPath: list].append("[\(Date().ISO8601Format())] \(event)")
        if self[keyPath: list].count > 20 { self[keyPath: list].removeFirst() }
    }

    /// A new attachment. The connection history is kept; the rest starts again.
    func recordOpened(_ unit: ControlOnlyConnection, now: TimeInterval) {
        requestHealth = unit.requestHealth
        openedAt = now
        firstFullSettingsReadAt = nil
        notAnswering = false
        notAnsweringPeriods.removeAll(keepingCapacity: true)
        pollingSince = nil
        pollingSeconds = 0
        lastPollingPage = nil
        lastClockSignature = nil
        clockEvents.removeAll(keepingCapacity: true)
        note("opened in \(unit.identifier.mode.modeDescription)", in: \.connectionEvents)
    }

    func recordLost(now: TimeInterval) {
        finishPolling(now: now)
        if let index = notAnsweringPeriods.indices.last, notAnsweringPeriods[index].end == nil {
            notAnsweringPeriods[index].end = now
            notAnswering = false
        }
        note("lost" + (openedAt.map { String(format: " after %.0f s", max(0, now - $0)) } ?? ""), in: \.connectionEvents)
    }

    func recordFullSettingsRead(now: TimeInterval) {
        if firstFullSettingsReadAt == nil { firstFullSettingsReadAt = now }
    }

    func recordClock(_ clock: ControlOnlyClock) {
        let source = clock.updates.map { String($0.clockSource) } ?? "unknown"
        let lock = clock.locked.map { $0 ? "locked" : "unlocked" } ?? "unknown"
        let rate = clock.measuredRate.map(String.init) ?? "unknown"
        let signature = "source=\(source) lock=\(lock) rate=\(rate)"
        guard signature != lastClockSignature else { return }
        lastClockSignature = signature
        note(signature, in: \.clockEvents)
    }

    func beginPolling(page: NavigationArea, now: TimeInterval) {
        if pollingSince == nil { pollingSince = now }
        lastPollingPage = page.rawValue
    }

    func finishPolling(now: TimeInterval) {
        if let since = pollingSince { pollingSeconds += max(0, now - since) }
        pollingSince = nil
    }

    func updateNotAnswering(now: TimeInterval, suppressed: Bool) -> HealthTransition {
        guard !suppressed, let health = requestHealth else { return .none }
        if health.qualifiesAsNotAnswering() {
            guard !notAnswering else { return .none }
            notAnswering = true
            notAnsweringPeriods.append((now, nil))
            return .entered
        }
        if notAnswering {
            notAnswering = false
            if let index = notAnsweringPeriods.indices.last, notAnsweringPeriods[index].end == nil {
                notAnsweringPeriods[index].end = now
            }
            return .left
        }
        return .none
    }

    @ObservationIgnored var formatWrites: Task<Void, Error>?
    @ObservationIgnored var knobOwners: [ControlOnlyKey: UUID] = [:]
    @ObservationIgnored var knobWaiters: [ControlOnlyKey: CheckedContinuation<Void, Never>] = [:]
    @ObservationIgnored var retryDelay = 0
    @ObservationIgnored var retryAt: TimeInterval = .infinity
    @ObservationIgnored var panelPollAt: TimeInterval = .infinity

    // Kept across reconnect/wake when the helper reports the same attachment.
    @ObservationIgnored var attachmentToken: UInt64 = 0 {
        didSet { if attachmentToken != oldValue { fpgaVersions = nil } }
    }
    // nil until attempted. An empty result also survives Rescan and wake.
    var fpgaVersions: SymphonyVersions?
    @ObservationIgnored var connectBanks: [UInt8]?
    @ObservationIgnored var latestBanks: [UInt8]?
    // A successful edit can precede the helper's first successful hardware ID read.
    @ObservationIgnored var unidentifiedBankEdits: [Int: (byte: UInt8, date: Date)] = [:]
    // Hardware IDs are not usable as saved-state keys while two listed units
    // share one. Keep that knowledge with the surviving attachment so a later
    // singleton report cannot flush an edit into the ambiguous key.
    @ObservationIgnored var ambiguousMeterIdentities: Set<UInt64> = []
    @ObservationIgnored var connectRoutes: [UInt8: Bool] = [:]
    @ObservationIgnored var appliedRoutes: [UInt8: UInt8] = [:]
    // With two units: a source change that had begun and not yet ended.
    @ObservationIgnored var routingHeadphones: Set<SymphonyIOHeadphoneRouting.Headphone> = []
    @ObservationIgnored var meterPoll: ControlOnlyMeterPoll?
    @ObservationIgnored var firstReadyDelay: TimeInterval?
    @ObservationIgnored var retryCount = 0
    @ObservationIgnored var editCount = 0

    func supersedeKnob(_ key: ControlOnlyKey) {
        knobOwners.removeValue(forKey: key)
        knobWaiters.removeValue(forKey: key)?.resume()
    }

    func wakeKnobs() {
        let waiters = knobWaiters
        knobWaiters.removeAll()
        for waiter in waiters.values { waiter.resume() }
    }
}

// Keep AppState's existing interface. Observation follows the reads
// through these accessors to the session's stored properties.
extension AppState {
    var controlOnlyRows: [ControlOnlySetting] {
        get { controlOnlySession.rows }
        set { controlOnlySession.rows = newValue }
        _modify { yield &controlOnlySession.rows }
    }
    var controlOnlyFailedEdits: [String: UInt8] {
        get { controlOnlySession.failedEdits }
        set { controlOnlySession.failedEdits = newValue }
        _modify { yield &controlOnlySession.failedEdits }
    }
    var controlOnlyCards: (IOCardType?, IOCardType?) {
        get { controlOnlySession.cards }
        set { controlOnlySession.cards = newValue }
        _modify { yield &controlOnlySession.cards }
    }
    var controlOnlyReport: XPCHelperVersionReply? {
        get { controlOnlySession.report }
        set { controlOnlySession.report = newValue }
    }
    var controlOnlyClock: ControlOnlyClock? {
        get { controlOnlySession.clock }
        set { controlOnlySession.clock = newValue }
    }
    var controlOnlyBusy: Bool {
        get { controlOnlySession.busy }
        set { controlOnlySession.busy = newValue }
    }
    var controlOnlyLevelGesture: ControlOnlyLevelGesture? {
        get { controlOnlySession.levelGesture }
        set { controlOnlySession.levelGesture = newValue }
    }
    var controlOnlyMetersUnavailable: Bool {
        get { controlOnlySession.metersUnavailable }
        set { controlOnlySession.metersUnavailable = newValue }
    }
    var controlOnlyFormatWrites: Task<Void, Error>? {
        get { controlOnlySession.formatWrites }
        set { controlOnlySession.formatWrites = newValue }
    }
    var controlOnlyKnobOwners: [ControlOnlyKey: UUID] {
        get { controlOnlySession.knobOwners }
        set { controlOnlySession.knobOwners = newValue }
        _modify { yield &controlOnlySession.knobOwners }
    }
    var controlOnlyKnobWaiters: [ControlOnlyKey: CheckedContinuation<Void, Never>] {
        get { controlOnlySession.knobWaiters }
        set { controlOnlySession.knobWaiters = newValue }
        _modify { yield &controlOnlySession.knobWaiters }
    }
    var controlOnlyRetryDelay: Int {
        get { controlOnlySession.retryDelay }
        set { controlOnlySession.retryDelay = newValue }
    }
    var controlOnlyRetryAt: TimeInterval {
        get { controlOnlySession.retryAt }
        set { controlOnlySession.retryAt = newValue }
    }
    var controlOnlyPanelPollAt: TimeInterval {
        get { controlOnlySession.panelPollAt }
        set { controlOnlySession.panelPollAt = newValue }
    }
    var controlOnlyAttachmentToken: UInt64 {
        get { controlOnlySession.attachmentToken }
        set { controlOnlySession.attachmentToken = newValue }
    }
    var controlOnlyConnectBanks: [UInt8]? {
        get { controlOnlySession.connectBanks }
        set { controlOnlySession.connectBanks = newValue }
        _modify { yield &controlOnlySession.connectBanks }
    }
    var controlOnlyLatestBanks: [UInt8]? {
        get { controlOnlySession.latestBanks }
        set { controlOnlySession.latestBanks = newValue }
        _modify { yield &controlOnlySession.latestBanks }
    }
    var controlOnlyUnidentifiedBankEdits: [Int: (byte: UInt8, date: Date)] {
        get { controlOnlySession.unidentifiedBankEdits }
        set { controlOnlySession.unidentifiedBankEdits = newValue }
        _modify { yield &controlOnlySession.unidentifiedBankEdits }
    }
    var controlOnlyConnectRoutes: [UInt8: Bool] {
        get { controlOnlySession.connectRoutes }
        set { controlOnlySession.connectRoutes = newValue }
        _modify { yield &controlOnlySession.connectRoutes }
    }
    var controlOnlyAppliedRoutes: [UInt8: UInt8] {
        get { controlOnlySession.appliedRoutes }
        set { controlOnlySession.appliedRoutes = newValue }
        _modify { yield &controlOnlySession.appliedRoutes }
    }
    var controlOnlyMeterPoll: ControlOnlyMeterPoll? {
        get { controlOnlySession.meterPoll }
        set { controlOnlySession.meterPoll = newValue }
    }
}
