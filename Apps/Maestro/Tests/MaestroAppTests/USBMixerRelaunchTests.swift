import AppKit
import SwiftUI
import Testing
@testable import MaestroApp
import MaestroCore
@testable import MaestroDevice

extension StandardDefaultsSuites.USBRestoreOrderTests {
    enum ReturnEdit: CaseIterable { case reset, doubleClick, optionClick, drag }
    enum SavedSetup: CaseIterable { case none, recallOff, recallOn, missingDocument }

    @Test(arguments: ReturnEdit.allCases, SavedSetup.allCases)
    func softwareReturnSurvivesQuitAndUSBRestore(action: ReturnEdit, setup: SavedSetup) async throws {
        let reset = restoringDefaults()
        defer { reset() }
        let recallSetup = setup == .recallOn || setup == .missingDocument
        let suite = "USBMixerRelaunch-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let layout = CardLayout(slot1: .analogADDA16, slot2: .micPre8)
        let identity: UInt64 = 0xf2a00055
        let id = try #require(USBDeviceIdentifier(vendorID: ApogeeUSB.vendorID,
            productID: ApogeeUSB.SymphonyIO.pid16ch, deviceUID: suite))
        _ = RoutingMixerReset.runIfNeeded(defaults: defaults)
        // Old installations can still have an unlinked global return at -19.
        if setup != .none {
            defaults.set(-19.0, forKey: "mixerSWReturnLeftLevel_0")
            defaults.set(-19.0, forKey: "mixerSWReturnRightLevel_0")
            defaults.set(-11.0, forKey: "mixerSWReturnLeftLevel_1")
            defaults.set(false, forKey: "mixerSWReturnFadersLinked")
            let oldStrip = MixerChannelState(level: -19, pan: 0, isMuted: false, isSoloed: false)
            defaults.set(try JSONEncoder().encode(oldStrip), forKey: MixerStateSnapshot.sharedSoftwareReturnKey)
        }
        let store = ChannelStateStore(defaults: defaults, layout: layout, isSimulatingCards: false,
                                      identity: identity, allowLegacyMigration: setup == .recallOn)
        if setup != .missingDocument {
            // With and without a receipt. The missing-document case migrates
            // directly from the global values when identity is discovered.
            let saved = store.mixerPreferences
            saved.set(-19.0, forKey: "mixerSWReturnLeftLevel_0")
            saved.set(-19.0, forKey: "mixerSWReturnRightLevel_0")
            saved.set(-11.0, forKey: "mixerSWReturnLeftLevel_1")
            saved.set(false, forKey: "mixerSWReturnFadersLinked")
        }
        #expect((defaults.object(forKey: "mixerWideState.migrationReceipt") != nil) == (setup == .recallOn))
        defaults.set(recallSetup, forKey: "openMostRecentSetupAtLaunch")
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(suite + ".mst2", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: file) }

        func launch(powerCycled: Bool = false) async throws -> (AppState, RecordingUnit) {
            let domain = try #require(UserDefaults(suiteName: suite))
            _ = RoutingMixerReset.runIfNeeded(defaults: domain)
            let state = AppState(defaults: domain)
            let unit = RecordingUnit()
            unit.reportReturningUnit = true
            unit.onIdentityRead = { [weak state] in
                if let state { Self.trace("cards detected, identity pending", state) }
            }
            if powerCycled { unit.initialReturnByte = setup == .recallOff ? 48 : 29 }
            unit.boardTypes = [.analogADDA16, .micPre8]
            unit.version = 12
            unit.shadow = .init(configures: 2, headphoneLevelVerified: [true, true],
                                headphoneMuteVerified: [true, true], headphoneUnitIdentity: identity, helperInstance: 7)
            state.makeUSBConnection = { id in
                XPCDeviceConnection(identifier: id, transport: unit,
                    settingsStore: DeviceSettingsStore(defaults: domain, productID: id.productID))
            }
            state.launchDiscoveryOperation = { [.init(audioDeviceID: 812, identifier: id,
                                                      transportType: .usb, name: "Symphony USB Audio")] }
            await state.completeLaunchDiscovery()
            state.usbMixerStripSpacing = .zero
            Self.trace("pending", state)
            await state.initializeHardwareIfNeeded()
            await state.readCardTypes()
            try #require(state.primaryBoardType == .analogADDA16 && state.secondaryBoardType == .micPre8)
            try #require(state.unitAIdentity == identity)
            Self.trace("detected and identified", state)
            await state.syncSavedStateToHardware()
            try #require(state.usbRestoredGeneration == state.unitAGeneration)
            await state.refreshChannelNaming()
            state.initialSetupRestoreFinished = true
            state.scheduleRecentSetupRecall()
            await state.recentSetupRecallTask?.value
            if state.currentSetupURL != nil && recallSetup { try #require(state.setupRecallRevision > 0) }
            Self.trace("restore", state)
            return (state, unit)
        }
        do {
            let (state, unit) = try await launch()
            let usb = try #require(state.device as? XPCDeviceConnection)
            state.peripheralRoutingCache(direction: "output").save([8: Set([0])])
            for selector in [AudioPropertySelector.headphone1RoutingID, .headphone2RoutingID] {
                usb.settingsStore.record(.uint32(0), for: .init(selector: selector))
            }
            await state.restoreUSBMixerAfterRecovery(usb, helperMixer: 0)
            for destination: UInt8 in [32, 224, 226] {
                try #require(unit.writes.last { $0.request == 0x31 && $0.data.first == destination }?.data == [destination, 64])
            }
            if setup == .recallOn || setup == .recallOff { try await state.savePresetBundle(to: file) }
            var editor = MixerEditorState(appState: state, selectedMixer: 0)
            try #require(editor.swReturnChannel.level == -19)
            try #require(unit.last(0xB0, mixer: 1, strip: 32) == [29])
            Self.trace("edit", state)
            if action == .reset {
                let inputs = state.cardLayout.mixerChannels.map { UInt32(1 << 16 | $0.hardwareIndex) }
                await state.resetMixerDefaults(mixer: 0, editor: &editor, inputElements: inputs)?.value
            } else {
                try await editSoftwareReturn(action: action, state: state)
            }
            Self.trace("save", state)
            let deadline = ContinuousClock.now + .seconds(2)
            while unit.last(0xB0, mixer: 1, strip: 32) != [48] && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(unit.last(0xB0, mixer: 1, strip: 32) == [48])
            try #require(MixerEditorState(appState: state, selectedMixer: 0).swReturnChannel.level == 0)
            // Saving Mix 2 replaces the shared compatibility strip. Mix 1's
            // indexed value must still win, in the page and on the wire.
            var second = MixerEditorState(appState: state, selectedMixer: 1)
            second.swReturnLeftLevel = -27
            second.save(appState: state, selectedMixer: 1)
            #expect(state.diagnosticsText.contains("USB mixer restore") && state.diagnosticsText.contains("Mixer save"))
            #expect(!state.setupDocumentEdited)
            if setup == .none {
                defaults.removeObject(forKey: "cachedPrimaryBoardType")
                defaults.removeObject(forKey: "cachedSecondaryBoardType")
            } else if setup == .recallOff {
                defaults.set(Int(IOCardType.optical.rawValue), forKey: "cachedPrimaryBoardType")
                defaults.set(0, forKey: "cachedSecondaryBoardType")
            }
            if setup == .missingDocument { defaults.set(file.path, forKey: "currentSetupURL") }
            let delegate = MaestroAppDelegate()
            delegate.appState = state
            // Quitting right after an edit first sends its waiting USB plan
            // (and replies later); do that step here so the reply is immediate.
            await state.flushPendingUSBPlanForQuit()
            #expect(!state.usbPlanPublishPendingForQuit)
            #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateNow)
            delegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
            state.usbPlanDebounce?.cancel()
            await state.usbPairPublication?.value
        }
        let (reopened, unit) = try await launch(powerCycled: true)
        for destination: UInt8 in [32, 224, 226] {
            #expect(unit.writes.last { $0.request == 0x31 && $0.data.first == destination }?.data == [destination, 64])
        }
        let writes = unit.writes.filter { $0.request == 0xB0 && $0.value == 1 && $0.index == 32 }
        // The cold unit at unity already holds the saved value. A unit
        // returning -19 must receive exactly the one correction to 0.
        #expect(writes.map(\.data) == (setup == .recallOff ? [] : [[48]]))
        #expect(reopened.currentSetupURL == (setup == .recallOn || setup == .recallOff ? file : nil))
        #expect((reopened.setupRecallRevision > 0) == (setup == .recallOn))
        #expect(MixerEditorState(appState: reopened, selectedMixer: 0).swReturnChannel.level == 0)
        #expect(unit.last(0xB0, mixer: 2, strip: 32) == [21])
        #expect(MixerEditorState(appState: reopened, selectedMixer: 1).swReturnChannel.level == -27)
    }

    @Test func savedMixerReportDistinguishesScopeLegacyAndMissingLevels() throws {
        let suite = "MixerReport-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(-19.0, forKey: "mixerSWReturnLeftLevel_0")
        defaults.set(-15.0, forKey: "mixerMasterLevel_1")
        let state = AppState(defaults: defaults)
        state.connectionMode = .hardware
        state.transportType = .usb
        // An unopened scope must stay unopened when a report is requested.
        #expect(state.savedMixerDiagnostics.contains("no mixer scope active"))
        #expect(defaults.object(forKey: "mixerWideState.migratedTo") == nil)
        state.primaryBoardType = .analogADDA16
        state.secondaryBoardType = .micPre8
        state.primaryBoardSource = .detected
        state.secondaryBoardSource = .detected
        state.unitAIdentity = 0xf2a00055
        var editor = MixerEditorState(appState: state, selectedMixer: 0)
        editor.swReturnLeftLevel = 0
        editor.masterLevel = -3
        editor.save(appState: state, selectedMixer: 0)
        let key = try #require(state.mixerPreferences.storageKey)
        let report = state.diagnosticsText
        #expect(report.contains("Storage key: " + key))
        #expect(report.contains("Mixer 1: Software Return L 0"))
        #expect(report.contains("| Master -3"))
        #expect(report.contains("Legacy Mixer 1: Software Return L -19"))
        #expect(report.contains("Legacy Mixer 2: Software Return L unset, R unset, strip unset | Master -15"))
        #expect(report.contains("Migration owner: " + String(key.dropFirst("mixerWideState.".count)) + ", receipt: present"))
        #expect(report.contains("Open most recent setup at launch: off, current setup file: absent"))
    }

    private static func trace(_ label: String, _ state: AppState) {
        print("[mixer relaunch] \(label) mixer=\(state.mixerPreferences.storageKey ?? "global") channels=\(state.channelStateStore.key(ChannelStateStore.mixerKey(0)))")
    }

    private func editSoftwareReturn(action: ReturnEdit, state: AppState) async throws {
        let defaults = state.stateDefaults
        // Leave the stereo return as the first visible strip.
        defaults.set("[" + Array(repeating: "false", count: 16).joined(separator: ",") + "]",
                     forKey: "mixerChannelVisibility")
        state.selectedArea = .mixer
        let window = OffscreenWindow(contentRect: NSRect(x: -4000, y: 0, width: 800, height: 550),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: MixerView(appState: state).defaultAppStorage(defaults))
        window.contentView = host
        window.orderBack(nil)
        defer { window.close(); state.stopMeterPolling() }
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        // The first strip's left fader, at this fixed window size. A 70 pt
        // drag raises it by 19 whole-dB steps. The test checks the USB write.
        let count = action == .doubleClick ? 2 : 1
        let flags: NSEvent.ModifierFlags = action == .optionClick ? [.option] : []
        func send(_ type: NSEvent.EventType, y: CGFloat, count: Int) throws {
            let event = try #require(NSEvent.mouseEvent(with: type, location: NSPoint(x: 28, y: y),
                modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: count, pressure: 1))
            window.sendEvent(event)
        }
        for click in 1...count {
            try send(.leftMouseDown, y: 300, count: click)
            if action == .drag { try send(.leftMouseDragged, y: 370, count: click) }
            try send(.leftMouseUp, y: action == .drag ? 370 : 300, count: click)
            try await Task.sleep(for: .milliseconds(30))
        }
    }
}
