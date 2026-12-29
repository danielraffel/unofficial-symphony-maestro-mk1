import SwiftUI
import MaestroCore

/// Unit A / Unit B, above the pages that belong to one Symphony I/O, while 64
/// channels run with a second unit on ThunderBridge port 2.
struct UnitPickerBar: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        @Bindable var state = appState
        HStack(spacing: 10) {
            Picker("Unit", selection: $state.selectedUnit) {
                Text(UnitPicker.label(.a, prefix: appState.peripheralPrefix)).tag(DeviceUnit.a)
                Text(UnitPicker.label(.b, prefix: appState.unitBPeripheralPrefix)).tag(DeviceUnit.b)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .maestroHelp("Choose which Symphony I/O this page shows: unit A on ThunderBridge port 1 "
                  + "or unit B on port 2")
            Text(appState.activeUnit.portName)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }
}

/// Picker for the control-only USB units. It is deliberately separate from
/// ThunderBridge's Unit A / Unit B state.
struct ControlOnlyUnitPickerBar: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        HStack(spacing: 10) {
            Picker("Symphony", selection: Binding<UInt64>(
                get: { appState.controlOnlyPickerSelection },
                set: { id in
                    if let unit = appState.controlOnlyUnits.first(where: { $0.registryID == id }) {
                        appState.selectControlOnlyUnit(unit)
                    }
                })) {
                ForEach(Array(appState.controlOnlyUnits.enumerated()), id: \.1.registryID) { index, unit in
                    Text("Symphony \(index + 1)").tag(unit.registryID)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            if appState.controlOnlyPending != nil {
                Text("Connecting…").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .maestroHelp(appState.controlOnlyPair != nil
            ? "Choose a Symphony for Device Settings. The toolbar controls Symphony 1."
            : "Choose which Symphony I/O to control. Each unit keeps its settings and headphone sources.")
    }
}
