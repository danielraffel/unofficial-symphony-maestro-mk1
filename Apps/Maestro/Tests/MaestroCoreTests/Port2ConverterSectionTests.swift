import Testing
@testable import MaestroCore

@Suite("Port 2 converter section")
struct Port2ConverterSectionTests {
    private func testerSystem() throws -> ConverterSystem {
        var units = [[UInt32](repeating: 0, count: 4), [UInt32](repeating: 0, count: 4)]
        units[1][0] = 0xF7 | (0x02 << 8)
            | ConverterState.unitInquireOK
            | ConverterState.unitXtdOK
            | ConverterState.unitTypeIsDA
        let state = ConverterState(flags: ConverterState.flagPort2Converters,
                                    unitCount: [0, 1], units: units,
                                    hostInputs: 16, hostOutputs: 16,
                                    config: 0x0000_1000)
        return try #require(ConverterSystem(state: state))
    }

    @Test("Tester chain uses driver names, host channels, and card meter words")
    func testerChain() throws {
        let system = try testerSystem()
        let section = try #require(Port2ConverterSection(system: system, port1IsSymphonyIO: true))

        #expect(section.title == "Port 2: DD-16X / AD-16X (Advanced Routing)")
        #expect(section.inputs.count == 16)
        #expect(section.outputs.count == 16)
        #expect(section.inputs.map(\.hostChannel) == Array(33...48))
        #expect(section.outputs.map(\.hostChannel) == Array(33...48))
        #expect(section.inputs.map(\.meterWord) == Array(32...47))
        #expect(section.outputs.map(\.meterWord) == Array(96...111))
        #expect(section.inputs.map(\.name) == (1...16).map { "B Dig In \($0)" })
        #expect(section.outputs.map(\.name) == (1...16).map { "B Line \($0)" })
    }

    @Test("The Symphony layout is unchanged for every card combination")
    func symphonyLayoutIsUntouched() throws {
        let system = try testerSystem()
        for slot1 in IOCardType.allCases {
            for slot2 in IOCardType.allCases {
                // As the app builds it: known once either slot reports a
                // card, and not yet known while neither has been read.
                let known = CardLayout.readingsDescribeAUnit(slot1: slot1, slot2: slot2)
                let plain = CardLayout(slot1: slot1, slot2: slot2, isKnown: known, fallbackChannelCount: 32)
                let mixed = CardLayout(slot1: slot1, slot2: slot2, isKnown: known,
                                       fallbackChannelCount: 32, converters: system)
                #expect(mixed.converterLayout == nil)
                #expect(mixed.analogInputStripCount == plain.analogInputStripCount)
                #expect(mixed.analogOutputStripCount == plain.analogOutputStripCount)
                #expect(mixed.mixerChannels == plain.mixerChannels)
                #expect(mixed.inputRoutingColumns == plain.inputRoutingColumns)
                #expect(mixed.outputRoutingColumns == plain.outputRoutingColumns)
            }
        }
    }

    @Test("Section is absent for unsupported or incomplete topologies")
    func unsupportedTopologiesAreNil() throws {
        #expect(Port2ConverterSection(system: ConverterSystem(simulationName: "da16x"),
                                      port1IsSymphonyIO: true) == nil)
        #expect(Port2ConverterSection(system: ConverterSystem(simulationName: "da16x|da16x"),
                                      port1IsSymphonyIO: true) == nil)

        let unit = ConverterUnit(port: 1, address: 1, inquire: 0xC7, xtd: 0x02, xtdOK: true)
        let notCounted = ConverterSystem(source: .driver, ports: [[], [unit]], port2Counted: false)
        #expect(Port2ConverterSection(system: notCounted, port1IsSymphonyIO: true) == nil)

        let unknown = ConverterUnit(port: 1, address: 1, inquire: 0x97, xtd: 0x00, xtdOK: false)
        let unknownSystem = ConverterSystem(source: .driver, ports: [[], [unknown]], port2Counted: true)
        #expect(Port2ConverterSection(system: unknownSystem, port1IsSymphonyIO: true) == nil)

        // Two Symphony I/Os do not produce a converter system at all.
        #expect(Port2ConverterSection(system: nil, port1IsSymphonyIO: true) == nil)
    }

    @Test("Reverse mixed predicate requires converters on port 1 and a Symphony on port 2")
    func reverseMixedPredicate() throws {
        let converter = try #require(ConverterSystem(simulationName: "da16x"))
        let bothPorts = try #require(ConverterSystem(simulationName: "da16x|da16x"))
        let symphonyWord = (UInt32(SecondPortState.deviceTypeSymphonyIO) << 24)
            | SecondPortState.unitTypeOK
            | SecondPortState.unitInquireOK
        #expect(ConverterTopologyText.isReverseMixed(system: converter,
                                                     port2UnitWords: [symphonyWord]))
        #expect(!ConverterTopologyText.isReverseMixed(system: converter, port2UnitWords: []))
        #expect(!ConverterTopologyText.isReverseMixed(system: bothPorts, port2UnitWords: [symphonyWord]))
        #expect(!ConverterTopologyText.isReverseMixed(system: nil, port2UnitWords: [symphonyWord]))

        let port2Only = try testerSystem()
        #expect(!ConverterTopologyText.isReverseMixed(system: port2Only,
                                                      port2UnitWords: [symphonyWord]))
    }

    @Test("Device Info gives port-2 converters behind a Symphony I/O DAW channels 33 upward")
    func mixedLayoutRangesStartAt33() throws {
        let rows = try testerSystem().deviceInfoRows(twoPortDriver: true)
        #expect(rows.count == 1)
        #expect(rows[0].value.contains("DAW inputs 33–48"))
        #expect(rows[0].value.contains("DAW outputs 33–48"))
    }

    @Test("One converter on each port: channels are counted unit by unit, and the port rows do not say 33–64")
    func bothPortsRangesArePacked() throws {
        let system = try #require(ConverterSystem(simulationName: "dd16x|dd16x"))
        let rows = system.deviceInfoRows(twoPortDriver: true)
        #expect(rows[0].value.contains("DAW inputs 1–16") && rows[0].value.contains("DAW outputs 1–16"))
        #expect(rows[1].value.contains("DAW inputs 17–32") && rows[1].value.contains("DAW outputs 17–32"))
        #expect(SecondPortState.portValue(SecondPortState.port2InUseValue, convertersOnPort1: true)
                == SecondPortState.convertersInUseValue)
        #expect(SecondPortState.portValue(SecondPortState.port1Value, convertersOnPort1: true)
                == SecondPortState.convertersInUseValue)
        #expect(SecondPortState.portValue(SecondPortState.port2InUseValue, convertersOnPort1: false)
                == SecondPortState.port2InUseValue)
        #expect(SecondPortState.portLine(SecondPortState.port2InUseLine, convertersOnPort1: true)
                == "Port 2: " + SecondPortState.convertersInUseValue)
        #expect(SecondPortState.portLine("Port 2 Link: up", convertersOnPort1: true) == "Port 2 Link: up")
    }
}
