import SwiftUI
import MaestroCore
import MaestroDevice

struct IdentifyButton: View {
    let title: String
    let device: (any DeviceConnection)?
    let state: IdentifyState

    var body: some View {
        Button {
            // Capture this button's unit connection before scheduling any work.
            guard let device else { return }
            state.toggle(device: device)
        } label: {
            // Text only, like Reset Routing beside it; while the lights are
            // on the button takes the accent colour (owner, 2026-12-17).
            Text(title)
        }
        .buttonStyle(.bordered)
        .tint(state.isOn ? .accentColor : nil)
        .controlSize(.small)
        .disabled(device == nil)
        .maestroHelp("Light every front-panel light on this Symphony I/O so you can find it. Click again to turn them off.")
    }
}
