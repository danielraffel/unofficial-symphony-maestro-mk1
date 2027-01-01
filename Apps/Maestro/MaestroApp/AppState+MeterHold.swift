import Foundation
import MaestroCore
import MaestroDevice

enum DisplayMeterBank: Hashable {
    case input, output, digitalInput, digitalOutput, mixer
    case port2ConverterMixer
    case unitBInput, unitBOutput, unitBDigitalInput, unitBDigitalOutput
}

/// Only USB pairs address these display banks independently. The card
/// still advances all of its banks together, including both mixers.
struct ControlMeterBank {
    let id: DisplayMeterBank
    let levels, peaks: ReferenceWritableKeyPath<AppState, [Double]>

    static func banks(_ slot: DeviceUnit, input: Bool) -> [Self] {
        switch (slot, input) {
        case (.a, true):
            [Self(id: .input, levels: \.inputMeterLevels, peaks: \.inputPeakHold),
             Self(id: .digitalInput, levels: \.digitalInputMeterLevels, peaks: \.digitalInputPeakHold)]
        case (.a, false):
            [Self(id: .output, levels: \.outputMeterLevels, peaks: \.outputPeakHold),
             Self(id: .digitalOutput, levels: \.digitalOutputMeterLevels, peaks: \.digitalOutputPeakHold)]
        case (.b, true):
            [Self(id: .unitBInput, levels: \.unitBInputMeterLevels, peaks: \.unitBInputPeakHold),
             Self(id: .unitBDigitalInput, levels: \.unitBDigitalInputMeterLevels, peaks: \.unitBDigitalInputPeakHold)]
        case (.b, false):
            [Self(id: .unitBOutput, levels: \.unitBOutputMeterLevels, peaks: \.unitBOutputPeakHold),
             Self(id: .unitBDigitalOutput, levels: \.unitBDigitalOutputMeterLevels, peaks: \.unitBDigitalOutputPeakHold)]
        }
    }
}

extension AppState {
    func clearControlDisplay(_ slot: DeviceUnit, blankLevels: Bool) {
        for input in [true, false] {
            for bank in ControlMeterBank.banks(slot, input: input) {
                meterHolds[bank.id] = nil
                meterOvers[bank.id] = nil
                self[keyPath: bank.peaks] = Array(repeating: -60, count: self[keyPath: bank.peaks].count)
                if blankLevels {
                    meterUpdatedAt[bank.levels] = nil
                    self[keyPath: bank.levels] = []
                }
            }
        }
    }

    private func meterDisplaySettings(for device: (any DeviceConnection)?, session: ControlOnlySession) -> MeterDisplaySettings {
        let peak: UInt32
        let over: UInt32
        if device is ControlOnlyConnection {
            peak = UInt32(session.rows.first { $0.key == .peakHold }?.value ?? 0)
            over = UInt32(session.rows.first { $0.key == .overHold }?.value ?? 0)
        } else if let connection = device as? XPCDeviceConnection {
            (peak, over) = connection.cachedMeterHoldModes()
        } else {
            let store = (device as? ThunderboltDeviceConnection)?.settingsStore
                ?? (device as? ThunderboltUnitBConnection)?.settingsStore
            peak = store?.value(for: PropertyAddress(selector: .peakHoldMode))?.asUInt32 ?? 0
            over = store?.value(for: PropertyAddress(selector: .oversHoldMode))?.asUInt32 ?? 0
        }
        return MeterDisplaySettings(peakWireValue: peak, overWireValue: over)
    }

    func updateMeterHolds(over: [DisplayMeterBank: Set<Int>]) {
        updateMeterHolds(over: over, session: controlOnlySession)
    }

    /// `mixerOnly`: between two passes of the meter loop, when only Software
    /// Return and Master moved.
    func updateMeterHolds(over: [DisplayMeterBank: Set<Int>], session: ControlOnlySession, mixerOnly: Bool = false) {
        let now = controlOnlyPair == nil ? ProcessInfo.processInfo.systemUptime : controlOnlyNow()

        func advance(_ bank: DisplayMeterBank, _ levels: [Double], _ settings: MeterDisplaySettings) -> [Double] {
            var holds = meterHolds.removeValue(forKey: bank) ?? []
            if holds.count != levels.count { holds = Array(repeating: MeterHold(), count: levels.count) }
            let clipped = over[bank] ?? []
            var lit: Set<Int> = []
            for index in levels.indices {
                holds[index].update(level: levels[index], over: clipped.contains(index),
                                    at: now, settings: settings)
                if holds[index].isOver { lit.insert(index) }
            }
            meterHolds[bank] = holds
            if meterOvers[bank] != lit { meterOvers[bank] = lit }
            return holds.map(\.peak)
        }

        if controlOnlyPair != nil {
            guard let unit = session.connection(in: self) else { return }
            let slot: DeviceUnit = session === controlOnlySession ? .a : .b
            let settings = meterDisplaySettings(for: unit, session: session)
            for input in [true, false] {
                for bank in ControlMeterBank.banks(slot, input: input) where over[bank.id] != nil {
                    self[keyPath: bank.peaks] = advance(bank.id, self[keyPath: bank.levels], settings)
                }
            }
            return
        }

        let settingsA = meterDisplaySettings(for: device, session: session)
        if mixerOnly {
            let peaks = advance(.mixer, mixerMeterLevels, settingsA)
            if peaks != mixerPeakHold { mixerPeakHold = peaks }
            return
        }
        let settingsB = meterDisplaySettings(for: unitBDevice, session: session)
        inputPeakHold = advance(.input, inputMeterLevels, settingsA)
        outputPeakHold = advance(.output, outputMeterLevels, settingsA)
        digitalInputPeakHold = advance(.digitalInput, digitalInputMeterLevels, settingsA)
        digitalOutputPeakHold = advance(.digitalOutput, digitalOutputMeterLevels, settingsA)
        mixerPeakHold = advance(.mixer, mixerMeterLevels, settingsA)
        port2ConverterMixerPeakHold = advance(.port2ConverterMixer, port2ConverterMixerMeterLevels, settingsA)
        if unitBOnCard {
            unitBInputPeakHold = advance(.unitBInput, unitBInputMeterLevels, settingsB)
            unitBOutputPeakHold = advance(.unitBOutput, unitBOutputMeterLevels, settingsB)
            unitBDigitalInputPeakHold = advance(.unitBDigitalInput, unitBDigitalInputMeterLevels, settingsB)
            unitBDigitalOutputPeakHold = advance(.unitBDigitalOutput, unitBDigitalOutputMeterLevels, settingsB)
        } else {
            for bank: DisplayMeterBank in [.unitBInput, .unitBOutput, .unitBDigitalInput, .unitBDigitalOutput] {
                meterHolds.removeValue(forKey: bank)
                if meterOvers[bank] != nil { meterOvers.removeValue(forKey: bank) }
            }
        }
    }

    func clearDisplayedMeterHolds() {
        meterHolds.removeAll()
        meterOvers.removeAll()
        for keyPath in [\.inputPeakHold, \.outputPeakHold, \.digitalInputPeakHold,
                        \.digitalOutputPeakHold, \.mixerPeakHold, \.unitBInputPeakHold,
                        \.unitBOutputPeakHold, \.unitBDigitalInputPeakHold, \.unitBDigitalOutputPeakHold,
                        \.port2ConverterMixerPeakHold]
            as [ReferenceWritableKeyPath<AppState, [Double]>] {
            self[keyPath: keyPath] = Array(repeating: -60, count: self[keyPath: keyPath].count)
        }
    }

    func meterIsOver(_ bank: DisplayMeterBank, _ index: Int?, offset: Int = 0) -> Bool {
        guard let index else { return false }
        return meterOvers[bank]?.contains(index + offset) == true
    }

    /// The chosen unit's Overs. The Input and Output pages use `UnitScope`.
    func inputMeterIsOver(_ index: Int?, digital: Bool = false, offset: Int = 0) -> Bool {
        activeScope.inputIsOver(index, digital: digital, offset: offset)
    }

    func outputMeterIsOver(_ index: Int?, digital: Bool = false, offset: Int = 0) -> Bool {
        activeScope.outputIsOver(index, digital: digital, offset: offset)
    }

    /// One of the card mixers' own outputs, silent if the unit has fewer.
    func mixerMeterReading(_ index: Int) -> (level: Double, peak: Double) {
        (mixerMeterLevels.indices.contains(index) ? mixerMeterLevels[index] : -60,
         mixerPeakHold.indices.contains(index) ? mixerPeakHold[index] : -60)
    }

    func mixerInputMeterPresentation(strip: Int) -> (level: Double, peak: Double) {
        mixerInputMeterReading(mixerInputMeterSource(strip: strip))
    }

    func mixerInputMeterReading(_ source: (bank: DisplayMeterBank, index: Int)) -> (level: Double, peak: Double) {
        let (bank, index) = source
        let levels: [Double], peaks: [Double]
        switch bank {
        case .port2ConverterMixer: (levels, peaks) = (port2ConverterMixerMeterLevels, port2ConverterMixerPeakHold)
        case .unitBInput: (levels, peaks) = (unitBInputMeterLevels, unitBInputPeakHold)
        case .digitalInput: (levels, peaks) = (digitalInputMeterLevels, digitalInputPeakHold)
        default: (levels, peaks) = (inputMeterLevels, inputPeakHold)
        }
        return (levels.indices.contains(index) ? levels[index] : -60,
                peaks.indices.contains(index) ? peaks[index] : -60)
    }

    /// Where a mixer input strip's meter comes from. It works through the unit's
    /// channel layout and reads no levels: find it once, not at every update.
    func mixerInputMeterSource(strip: Int) -> (bank: DisplayMeterBank, index: Int) {
        let converterStart = cardLayout.mixerChannels.count + (unitBOnCard ? (unitBLayout?.mixerChannels.count ?? 0) : 0)
        if port2ConverterMixerChannels.indices.contains(strip - converterStart) {
            // The dedicated converter bank follows the counted port-2 mixer
            // channels for every converter topology. Port2ConverterSection is
            // only a read-only Device Info surface for Symphony-plus-
            // converters, so it cannot be the bank's gate.
            return (.port2ConverterMixer, strip - converterStart)
        } else if unitBOnCard, strip >= cardLayout.mixerChannels.count {
            return (.unitBInput, strip - cardLayout.mixerChannels.count)
        } else if transportType == .usb {
            let layout = cardLayout
            if layout.isKnown {
                let channels = layout.mixerChannels
                if channels.indices.contains(strip) {
                    let channel = channels[strip]
                    let digitalChannel = channel.channelOnBoard - layout.slots[channel.boardIndex].analogInputChannels
                    if digitalChannel >= 0 {
                        return (.digitalInput,
                                channel.boardIndex * CardLayout.digitalMeterChannelsPerBoard + digitalChannel)
                    }
                }
            }
        }
        return (.input, strip)
    }
}
