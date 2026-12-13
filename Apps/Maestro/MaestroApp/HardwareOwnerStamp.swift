import Darwin
import Foundation
import MaestroCore
import MaestroDevice

/// Issue 70: what the last holder of the hardware owner lock left on the
/// unit, written into the lock file itself (`RestoreOwnershipLock`): the
/// driver instance (nonce, recovery and card re-init counts) on which the
/// saved state was completely on the unit and card, for which console user,
/// by which Maestro build. The window's launch adopts that state without
/// writing anything when the driver it finds is that one and still holds
/// both mixers (`AppState.restoreOrAdoptSavedStateAtLaunch`), as the
/// original's window wrote nothing when it opened: its daemon had applied the
/// settings when the unit arrived
/// (og_source/maestrolink/Software/apogDriverPlugInServer.cpp:1040-1050).
///
/// The file is mode 666, so its contents are untrusted: the read is bounded
/// and the parse strict, and anything else reads as no stamp, which is a full
/// restore. A forged stamp can at worst make a launch skip its restore; it
/// never causes a write.
struct HardwareOwnerStamp: Equatable, Sendable {
    var nonce: UInt64
    var recoveryCount: UInt32
    var cardReinitCount: UInt32
    var uid: uid_t
    var build: String

    /// The longest stamp read; a longer file is not a stamp.
    static let maxBytes = 256
    static let prefix = "maestro-owner-stamp v1"

    /// One line, newline-terminated.
    var line: String {
        let hex = String(nonce, radix: 16)
        let padded = String(repeating: "0", count: max(0, 16 - hex.count)) + hex
        return "\(Self.prefix) nonce=\(padded) recovery=\(recoveryCount) reinit=\(cardReinitCount) uid=\(uid) build=\(build)\n"
    }

    /// Exactly the line `line` writes, nothing else.
    init?(line text: String) {
        guard text.utf8.count <= Self.maxBytes, text.hasSuffix("\n") else { return nil }
        let body = text.dropLast()
        guard !body.contains("\n"), !body.contains("\r") else { return nil }
        let fields = body.split(separator: " ", omittingEmptySubsequences: false)
        guard fields.count == 7, "\(fields[0]) \(fields[1])" == Self.prefix else { return nil }
        func value(_ index: Int, _ key: String) -> Substring? {
            let field = fields[index]
            guard field.hasPrefix(key + "=") else { return nil }
            return field.dropFirst(key.count + 1)
        }
        func decimal(_ text: Substring?) -> UInt32? {
            guard let text, (1...10).contains(text.count), text.allSatisfy({ $0.isASCII && $0.isNumber }),
                  text.count == 1 || text.first != "0" else { return nil }
            return UInt32(text)
        }
        guard let nonceText = value(2, "nonce"), nonceText.count == 16,
              nonceText.allSatisfy({ ("0"..."9").contains($0) || ("a"..."f").contains($0) }),
              let nonce = UInt64(nonceText, radix: 16),
              let recovery = decimal(value(3, "recovery")),
              let reinit = decimal(value(4, "reinit")),
              let uid = decimal(value(5, "uid")),
              let build = value(6, "build").map(String.init), Self.isValidBuild(build) else { return nil }
        self.init(nonce: nonce, recoveryCount: recovery, cardReinitCount: reinit, uid: uid, build: build)
    }

    init(nonce: UInt64, recoveryCount: UInt32, cardReinitCount: UInt32, uid: uid_t, build: String) {
        self.nonce = nonce
        self.recoveryCount = recoveryCount
        self.cardReinitCount = cardReinitCount
        self.uid = uid
        self.build = build
    }

    /// A build: the bundle version (digits in dot-separated groups), then,
    /// for a package, `+` and the 40-digit source commit.
    static func isValidBuild(_ build: String) -> Bool {
        guard (1...64).contains(build.count) else { return false }
        let parts = build.split(separator: "+", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count) else { return false }
        let groups = parts[0].split(separator: ".", omittingEmptySubsequences: false)
        guard groups.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isASCII && $0.isNumber } }) else { return false }
        return parts.count == 1 || isCommit(parts[1])
    }

    private static func isCommit(_ text: Substring) -> Bool {
        text.count == 40 && text.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
    }

    /// This app's build: the bundle version with the source commit the
    /// package was made from (`MaestroSourceCommit`, Installer/build-installer.sh).
    /// The bundle version alone is the release (0.9.48) and stays the same
    /// across the test packages of one release. Nil without a clean commit
    /// (a build from a changed tree, or not from a package): never adopted.
    static var currentBuild: String? {
        build(version: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
              commit: Bundle.main.object(forInfoDictionaryKey: "MaestroSourceCommit") as? String)
    }

    static func build(version: String?, commit: String?) -> String? {
        guard let version, let commit, isCommit(Substring(commit)) else { return nil }
        let build = "\(version)+\(commit)"
        return isValidBuild(build) ? build : nil
    }

    /// Why the window's launch may not adopt the driver state `link` on the
    /// strength of this stamp, nil when it may: the same driver instance at
    /// the same recovery and re-init counts, both mixers held, the same
    /// console user, the same build.
    func adoptRefusal(link: LinkState, uid: uid_t, build: String?) -> String? {
        guard let instance = link.mixerInstance else { return "the driver does not report its mixer state" }
        if instance.nonce != nonce {
            return "another driver instance (\(String(instance.nonce, radix: 16)), stamp \(String(nonce, radix: 16)))"
        }
        if link.recoveryCount != recoveryCount {
            return "link recovery since the stamp (\(recoveryCount) → \(link.recoveryCount))"
        }
        if link.cardReinitCount != cardReinitCount {
            return "card re-init since the stamp (\(cardReinitCount) → \(link.cardReinitCount))"
        }
        if instance.holdsAppState.count < 2 || !instance.holdsAppState.prefix(2).allSatisfy({ $0 }) {
            return "the driver does not hold both mixers \(instance.holdsAppState)"
        }
        if self.uid != uid { return "stamped for another user (\(self.uid))" }
        guard let build, build == self.build else { return "stamped by build \(self.build), this is \(build ?? "unknown")" }
        return nil
    }
}

/// What a read of the lock file found.
enum HardwareOwnerStampRead: Equatable, Sendable {
    case stamp(HardwareOwnerStamp)
    /// Empty: no stamp (cleared, or never written).
    case none
    /// Something that is not a stamp.
    case malformed
    case unreadable(String)

    var stamp: HardwareOwnerStamp? {
        if case .stamp(let stamp) = self { return stamp }
        return nil
    }

    var reason: String {
        switch self {
        case .stamp: "stamp"
        case .none: "no stamp (cleared, or never written)"
        case .malformed: "the stamp is not valid"
        case .unreadable(let why): "the stamp could not be read (\(why))"
        }
    }

    static func parse(_ bytes: [UInt8]) -> HardwareOwnerStampRead {
        if bytes.isEmpty { return .none }
        guard bytes.count <= HardwareOwnerStamp.maxBytes,
              let text = String(bytes: bytes, encoding: .utf8),
              let stamp = HardwareOwnerStamp(line: text) else { return .malformed }
        return .stamp(stamp)
    }
}

extension RestoreOwnershipLock {
    /// The stamp in the lock file, read through the locked descriptor
    /// (bounded: one byte more than a stamp can be).
    func readStamp() -> HardwareOwnerStampRead {
        var buffer = [UInt8](repeating: 0, count: HardwareOwnerStamp.maxBytes + 1)
        let count = buffer.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress, $0.count, 0) }
        guard count >= 0 else { return .unreadable(String(cString: strerror(errno))) }
        return HardwareOwnerStampRead.parse(Array(buffer.prefix(count)))
    }

    /// Replace the stamp (nil: clear it). Only the holder calls this, and
    /// only on the very file it holds locked (same device and inode). A
    /// failure leaves the file empty or unparsable at worst, which reads as
    /// no stamp. True when it was written.
    @discardableResult
    func writeStamp(_ stamp: HardwareOwnerStamp?) -> Bool {
        let fd = open(url.path, O_WRONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            Self.log.error("owner stamp not written: open: \(String(cString: strerror(errno)), privacy: .public)")
            return false
        }
        defer { close(fd) }
        var held = stat(), opened = stat()
        guard fstat(descriptor, &held) == 0, fstat(fd, &opened) == 0,
              held.st_dev == opened.st_dev, held.st_ino == opened.st_ino else {
            Self.log.error("owner stamp not written: the lock file was replaced")
            return false
        }
        guard ftruncate(fd, 0) == 0 else { return false }
        guard let stamp else { return true }
        let bytes = Array(stamp.line.utf8)
        let written = bytes.withUnsafeBytes { pwrite(fd, $0.baseAddress, $0.count, 0) }
        guard written == bytes.count else {
            _ = ftruncate(fd, 0)
            return false
        }
        return true
    }
}
