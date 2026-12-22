import Foundation
import MaestroCore
import MaestroDevice

enum DisplayMeterBank: Hashable {
    case input, output, digitalInput, digitalOutput, mixer
    case port2ConverterMixer
    case unitBInput, unitBOutput, unitBDigitalInput, unitBDigitalOutput
}

extension AppState {
    private func meterDisplaySettings(for device: (any DeviceConnection)?) -> MeterDisplaySettings {
        let peak: UInt32
        let over: UInt32
        if device is ControlOnlyConnection {
            peak = UInt32(controlOnlyRows.first { $0.key == .peakHold }?.value ?? 0)
            over = UInt32(controlOnlyRows.first { $0.key == .overHold }?.value ?? 0)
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
        let now = ProcessInfo.processInfo.systemUptime
        let settingsA = meterDisplaySettings(for: device)
        let settingsB = meterDisplaySettings(for: unitBDevice)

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

    func inputMeterIsOver(_ index: Int?, digital: Bool = false, offset: Int = 0) -> Bool {
        guard transportType != nil,
              MeterOverSources.available(card: transportType != .usb).input else { return false }
        return meterIsOver(digital ? .digitalInput : .input, index, offset: offset)
    }

    func outputMeterIsOver(_ index: Int?, digital: Bool = false, offset: Int = 0) -> Bool {
        let bank: DisplayMeterBank
        if activeUnit == .b {
            bank = digital ? .unitBDigitalOutput : .unitBOutput
        } else {
            bank = digital ? .digitalOutput : .output
        }
        return meterIsOver(bank, index, offset: offset)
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
