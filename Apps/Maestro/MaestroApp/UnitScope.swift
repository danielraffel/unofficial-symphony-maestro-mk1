import Foundation
import MaestroCore
import MaestroDevice

/// One Symphony I/O as the Input and Output pages see it: its device, cards,
/// saved settings and meters. The unit is fixed when the page is made, so what
/// is edited in one unit's strips cannot reach the other, whatever is shown or
/// chosen elsewhere. Unit B's members never fall back to unit A's: with no
/// unit B there is no device to write to and no channels to show.
struct UnitScope {
    let state: AppState
    let unit: DeviceUnit

    var device: (any DeviceConnection)? { unit == .b ? state.unitBDevice : state.device }
    var cardLayout: CardLayout {
        unit == .b ? (state.unitBLayout ?? CardLayout(isKnown: false)) : state.cardLayout
    }
    var channelStore: ChannelStateStore {
        unit == .b ? state.unitBChannelStateStore : state.channelStateStore
    }
    var preferenceScope: PreferenceViewScope { state.preferenceViewScope(for: unit) }
    var writeTarget: AppState.UnitWriteTarget {
        AppState.UnitWriteTarget(unit: unit, device: device, channelStore: channelStore,
                                 digitalSettingsKey: unit == .b ? state.unitBDigitalSettingsKey
                                     : state.digitalSettingsKey)
    }

    // MARK: Cards

    var primaryBoardType: IOCardType { unit == .b ? (state.unitB?.slot1 ?? .none) : state.primaryBoardType }
    var secondaryBoardType: IOCardType { unit == .b ? (state.unitB?.slot2 ?? .none) : state.secondaryBoardType }
    var primaryBoardSource: BoardDetectionSource {
        unit == .b ? state.unitBBoardSource(slot: 0) : state.primaryBoardSource
    }
    var secondaryBoardSource: BoardDetectionSource {
        unit == .b ? state.unitBBoardSource(slot: 1) : state.secondaryBoardSource
    }

    // MARK: Meters

    var inputMeterLevels: [Double] { unit == .b ? state.unitBInputMeterLevels : state.inputMeterLevels }
    var inputPeakHold: [Double] { unit == .b ? state.unitBInputPeakHold : state.inputPeakHold }
    var outputMeterLevels: [Double] { unit == .b ? state.unitBOutputMeterLevels : state.outputMeterLevels }
    var outputPeakHold: [Double] { unit == .b ? state.unitBOutputPeakHold : state.outputPeakHold }
    var digitalInputMeterLevels: [Double] {
        unit == .b ? state.unitBDigitalInputMeterLevels : state.digitalInputMeterLevels
    }
    var digitalInputPeakHold: [Double] {
        unit == .b ? state.unitBDigitalInputPeakHold : state.digitalInputPeakHold
    }
    /// Unit B's digital output pairs, in the same board/pair order as unit A.
    var digitalOutputMeterLevels: [Double] {
        unit == .b ? state.unitBDigitalOutputMeterLevels : state.digitalOutputMeterLevels
    }
    var digitalOutputPeakHold: [Double] {
        unit == .b ? state.unitBDigitalOutputPeakHold : state.digitalOutputPeakHold
    }

    /// This unit's own Over: unit B's strips never light for unit A's clip.
    func inputIsOver(_ index: Int?, digital: Bool = false, offset: Int = 0) -> Bool {
        guard state.transportType != nil,
              MeterOverSources.available(card: state.transportType != .usb).input else { return false }
        let bank: DisplayMeterBank = unit == .b ? (digital ? .unitBDigitalInput : .unitBInput)
            : (digital ? .digitalInput : .input)
        return state.meterIsOver(bank, index, offset: offset)
    }

    func outputIsOver(_ index: Int?, digital: Bool = false, offset: Int = 0) -> Bool {
        let bank: DisplayMeterBank = unit == .b ? (digital ? .unitBDigitalOutput : .unitBOutput)
            : (digital ? .digitalOutput : .output)
        return state.meterIsOver(bank, index, offset: offset)
    }

    // MARK: Choices kept for each unit

    var showInputTrims: Bool {
        get { state.showTrims(input: true, unit: unit) }
        nonmutating set { state.setShowTrims(newValue, input: true, unit: unit) }
    }
    var showOutputTrims: Bool {
        get { state.showTrims(input: false, unit: unit) }
        nonmutating set { state.setShowTrims(newValue, input: false, unit: unit) }
    }
}

extension AppState {
    func scope(_ unit: DeviceUnit) -> UnitScope { UnitScope(state: self, unit: unit) }
    /// The unit chosen in the picker, for the pages that show one at a time.
    var activeScope: UnitScope { scope(activeUnit) }
}
