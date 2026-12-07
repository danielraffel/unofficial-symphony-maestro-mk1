import Testing
import MaestroCore
@testable import MaestroDevice

@Suite("Port 2 converter mixer stage 1")
struct ConverterMixerStage1Tests {
    @Test("port 2 strips keep bus slots and meter words outside CardLayout.mixerChannels")
    func port2StripModel() throws {
        let system = try #require(ConverterSystem(simulationName: "dd16x|dd16x"))
        let symphony = CardLayout(slot1: .analogADDA16, isKnown: true, converters: system)
        let original = symphony.mixerChannels
        let port2 = CardLayout.port2ConverterMixerChannels(system)

        #expect(symphony.mixerChannels == original)
        #expect(port2.map(\.label) == (1...16).map { "B Line \($0)" })
        #expect(port2.map(\.hardwareIndex) == Array(32...47))
        #expect(port2.map(\.meterWord) == Array(32...47))
    }

    @Test("behind a Symphony I/O the port-2 converter is unit B on bus slots 32-47")
    func mixedLayoutStripModel() throws {
        let both = try #require(ConverterSystem(simulationName: "dd16x|dd16x"))
        let mixed = ConverterSystem(source: .simulation, ports: [[], both.ports[1]], port2Counted: true)
        let strips = CardLayout.port2ConverterMixerChannels(mixed)
        #expect(strips.map(\.label) == (1...16).map { "B Line \($0)" })
        #expect(strips.map(\.hardwareIndex) == Array(32...47))
        #expect(CardLayout.port2ConverterMixerChannels(
            ConverterSystem(source: .simulation, ports: [[], both.ports[1]], port2Counted: false)).isEmpty)
    }

    @Test("converter mixer state keys are chain and port scoped")
    func stateKeyScope() {
        #expect(ChannelStateStore.converterMixerKey(signature: "p2u1r0f", mixer: 0)
                == "converterMixerState.v1.port2.p2u1r0f.mixer0")
        #expect(ChannelStateStore.converterMixerKey(signature: "p2u1r0f", mixer: 1, simulated: true)
                == "converterMixerState.v1.port2.sim:p2u1r0f.mixer1")
    }

    @Test("port 2 converter wording lists unit channels")
    func wording() {
        let state = SecondPortState(portCount: 2, audio: SecondPortState.audioStage2
                                    | SecondPortState.audioActiveFlag
                                    | SecondPortState.audioPublished64)
        #expect(state.audioText(convertersOnPort1: true)
                == "On: 64 channels (DAW channels are listed for each unit)")
    }

    @Test("converter mixer strips encode all four card controls at bus slots")
    func commandEncoding() throws {
        let system = try #require(ConverterSystem(simulationName: "dd16x|dd16x"))
        let channels = Array(CardLayout.port2ConverterMixerChannels(system).prefix(1))
        let state = [MixerChannelState(level: -6, pan: -0.25, isMuted: true, isSoloed: true)]
        let writes = ConverterMixerReplay.writes(mixer: 1, channels: channels, states: state)
        let element = (2 << 16) | 32
        let selectors: [AudioPropertySelector] = writes.compactMap { write in
            guard case .property(let address, _) = write else { return nil }
            return address.selector
        }
        #expect(writes.count == 4)
        #expect(selectors == [.mixerChannelLevel, .mixerChannelPan, .mixerChannelMute, .mixerChannelSolo])
        #expect(writes.allSatisfy { if case .property(let address, _) = $0 { address.element == element } else { false } })
        #expect(writes.contains { if case .property(let address, let value) = $0 {
            address.selector == .mixerChannelLevel && value.asFloat64 == -6
        } else { false } })
        #expect(writes.contains { if case .property(let address, let value) = $0 {
            address.selector == .mixerChannelPan && value.asFloat64 == -0.25
        } else { false } })
        #expect(writes.contains { if case .property(let address, let value) = $0 {
            address.selector == .mixerChannelMute && value.asBool == true
        } else { false } })
        #expect(writes.contains { if case .property(let address, let value) = $0 {
            address.selector == .mixerChannelSolo && value.asBool == true
        } else { false } })
    }

    @Test("lifecycle restore plans both mixers without a Mixer page visit")
    func pageClosedLifecycleRestorePlan() throws {
        let system = try #require(ConverterSystem(simulationName: "dd16x|dd16x"))
        let channels = CardLayout.port2ConverterMixerChannels(system)
        let defaults = Array(repeating: MixerChannelState(level: 0, pan: 0, isMuted: true, isSoloed: false),
                             count: channels.count)
        let writes = (0..<2).flatMap { ConverterMixerReplay.writes(mixer: $0, channels: channels, states: defaults) }
        #expect(writes.count == channels.count * 2 * 4)
        #expect(writes.allSatisfy { if case .property(let address, let value) = $0 {
            (address.selector != .mixerChannelMute || value.asBool == true)
                && (address.selector != .mixerChannelSolo || value.asBool == false)
        } else { false } })
    }

    @Test("converter labels follow selector-9 state instead of stored choices")
    func driverReadbackOwnsLabel() throws {
        let state = ConverterState(flags: ConverterState.flagPort1Converters,
                                   unitCount: [1, 0],
                                   units: [[0x02F7 | ConverterState.unitInquireOK | ConverterState.unitXtdOK, 0, 0, 0], [0, 0, 0, 0]],
                                   config: 0)
        let stored = ConverterConfig(deviceTypes: [ConverterDeviceType.defaultsKey(port: 0, address: 1): .ddAsDA])
        let system = try #require(ConverterSystem(state: state, config: stored))
        #expect(system.ports[0][0].selectedDeviceType == .ddAsAD)
        #expect(system.ports[0][0].modelName == "AD-16X (Advanced Routing)")
    }
}
