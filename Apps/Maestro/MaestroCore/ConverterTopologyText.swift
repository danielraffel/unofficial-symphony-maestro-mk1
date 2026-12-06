/// User-facing explanation for the unsupported reverse mixed topology.
public enum ConverterTopologyText {
    public static let reverseMixed =
        "A Symphony I/O on port 2 is not used while converters are on port 1. "
        + "Connect the Symphony I/O to port 1 and the converters to port 2."

    public static func isReverseMixed(system: ConverterSystem?, port2UnitWords: [UInt32]) -> Bool {
        // Converters on port 1 only: converters on both ports are a
        // supported layout, and so are two Symphony I/Os.
        guard let system, !system.ports[0].isEmpty, system.ports[1].isEmpty else { return false }
        return port2UnitWords.contains(where: SecondPortState.unitIsSymphonyIO)
    }
}
