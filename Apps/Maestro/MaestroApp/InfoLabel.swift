import SwiftUI

/// A settings row label with an ⓘ that opens a short explanation, in the
/// same look as the Ports, VBus and Clock Status popovers.
struct InfoLabel: View {
    let title: String
    let paragraphs: [String]
    let helpSection: HelpSectionID
    let appState: AppState
    @State private var shown = false

    var body: some View {
        HStack(spacing: 6) {
            Text(title)
            Button { shown.toggle() } label: {
                Image(systemName: "info.circle").foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("About \(title)")
            .maestroHelp("Explain \(title).")
            .popover(isPresented: $shown, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(paragraphs, id: \.self) { paragraph in
                        Text(LocalizedStringKey(paragraph))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    SeeHelpLink(section: helpSection, appState: appState, popover: $shown)
                }
                .font(.callout)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: 340, alignment: .leading)
                .padding(14)
                // The settings page is redacted while it loads; an explanation
                // never is (it was drawn as grey bars).
                .unredacted()
                // Nor is it disabled with its row: inside a disabled control
                // or section the Help link was drawn as plain text and did
                // nothing.
                .environment(\.isEnabled, true)
            }
        }
    }
}

enum SettingsInfoText {
    static let configuredRole = [
        "What this unit does in the clock setup, as Maestro has set it:",
        "**Loop Sync master**: it runs on its own clock source and sends that clock out of **Loop Out**.",
        "**Loop Sync (follows Unit A or B)**: it takes its clock from the other unit through **Loop In**.",
        "**Master (Loop Sync off)**: it runs on its own clock source and sends nothing on Loop Sync.",
        "**Not confirmed**: the driver could not confirm the last change; Maestro tries again.",
    ]
    static let clockStatus = [
        "**Ready**: the unit is running on its clock source. On **Internal** it is always Ready.",
        "**Clock Mismatch**: the source it should follow (Word Clock, a digital input, or Loop Sync from the other unit) has no usable signal, or runs at another sample rate. Check the cable and that both ends are set to the same rate.",
    ]
    /// Also Help › Clock. Which sources each connection offers matches
    /// Apogee's daemon (og_source/maestrolink/Software/SymphonyIO.cpp:1727-1766:
    /// USB Audio mode, Internal only) and `ClockSourceMenu`.
    static let clockSource = [
        "Where the Symphony takes its clock from. What you can choose depends on how it is connected:",
        "**USB**: **Internal** only, as in Apogee's own software. The Symphony is the clock master; its Word Clock and digital outputs pass its clock on to other equipment.",
        "**ThunderBridge or PCIe**: **Internal**, **Word Clock**, or a card's digital input (S/PDIF coax, AES or optical), and **Loop Sync** with two units. With converters only: **Internal** or **External**.",
        "**Pro Tools HD mode**: Pro Tools sets the clock.",
    ]
    static let openRecentSetup = [
        "A setup file holds the whole unit: mixer, routing, inputs, outputs and names. You make one with **File › Save** or **Save As**, and load one with **File › Open Preset**.",
        "With this on, Maestro reopens the last setup file you saved or opened when it starts, once the unit is ready. Speaker and headphone level and mute stay as they are.",
        "This is not the presets on the Input and Output Routing pages.",
    ]
    static let hideRoutingPrefix = [
        "For a setup with one Symphony I/O (or one converter): shows **Line 1/2** instead of **A Line 1/2** in the Software Inputs and Software Outputs columns of Input and Output Routing, so the names are easier to read. Hold the pointer over a name to see it in full.",
        "With two Symphony I/Os, or more than one converter, this setting does nothing: the letters stay even when it is on, because they tell the units apart.",
        "Only Maestro's display changes. The Symphony keeps its Peripheral Prefix (**Device Settings › Naming**), and the channel names your DAW and macOS show still start with it. Turn it off to see the letters again.",
    ]
    static let autoSwitch = [
        "When you plug the Symphony in or turn it on, Maestro makes it your Mac's sound output, so you don't have to pick it in the Sound menu. The input is left as it is.",
        "**ThunderBridge or PCIe**: the Symphony's device, once the unit answers. **USB**: the device chosen in **Preferred USB output** below.",
        "If you have both connected, the one you just connected wins. Turn this off to keep choosing the output yourself.",
    ]
    static let preferredUSBOutput = [
        "Which of the Symphony's two USB devices Maestro makes your Mac's output when it switches over USB. It applies only over USB and only while **Automatically switch to Symphony when connected** is on.",
        "**Maestro USB** (recommended): the Mac's volume keys and menu-bar slider control the Symphony. It adds about 1.3 ms of latency, which it reports to your DAW.",
        "**USB Audio**: the Symphony's own device, with the lowest latency, but macOS gives it no volume control, so the volume keys do nothing. For recording, set your DAW's input to **USB Audio** either way.",
    ]
    static let audioOutput = [
        "The output the Mac's volume and mute keys, and the volume slider in the menu bar, control: **Speaker**, **Headphone 1** or **Headphone 2**, as in Apogee's software. Maestro remembers it for each Symphony I/O.",
        "When the **Speaker** knob's format on the Output page is **Line**, the speaker outputs run at a fixed line level and have no volume, so Audio Output changes to **Headphone 1** by itself. When you leave Line it goes back to the output it was on.",
        "Over USB the keys work only when **Symphony I/O : Maestro USB** is your Mac's output: macOS gives the Symphony's own **USB Audio** device no volume control.",
    ]
    static let driverExtension = [
        "This is the driver macOS loads for a **ThunderBridge** or **Symphony 64 PCIe** card. Over **USB** it is not used, and nothing here needs attention.",
        "The number is the driver macOS has registered. **Upgrade pending** means this Maestro carries a newer driver; macOS switches to it the next time the ThunderBridge is connected, and may ask you to allow it. **Approval required** or **disabled** means it has to be turned on in System Settings.",
        "**Open Driver Settings…** opens System Settings › General › Login Items & Extensions › Driver Extensions, where the Maestro driver can be allowed, or turned off and on again. Turning it off and on reloads the driver; audio through the ThunderBridge stops while it is off.",
    ]

    static let followFrontPanel = [
        "Turn this on if you change speaker or headphone levels or mutes on the Symphony's front panel while Maestro is closed, so Maestro's background helper can keep track of them.",
        "While Maestro is closed, the helper then asks the Symphony for changes about once a second, including while you record or play.",
    ]
}
