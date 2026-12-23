import Foundation
import CryptoKit

enum BackupRecoveryJournalPhase: String, Codable {
    case prepared
    case committed
}

/// Durable state machine for the restore fallback. A prepared journal means
/// the previous state may still need to be restored; a committed journal means
/// the new state was saved successfully and the journal can only be cleaned up.
struct BackupRecoveryJournal: Codable {
    static let currentVersion = 1

    let version: Int
    let phase: BackupRecoveryJournalPhase
    let snapshot: BackupRecoverySnapshot
    let checksum: String

    init(snapshot: BackupRecoverySnapshot, phase: BackupRecoveryJournalPhase) throws {
        self.version = Self.currentVersion
        self.phase = phase
        self.snapshot = snapshot
        self.checksum = try Self.computeChecksum(
            version: Self.currentVersion,
            phase: phase,
            snapshot: snapshot
        )
    }

    func verified() throws -> BackupRecoveryJournal {
        guard version == Self.currentVersion else {
            throw BackupError.verificationFailed("version du journal de récupération inconnue")
        }
        _ = try snapshot.verified()
        let expected = try Self.computeChecksum(
            version: version,
            phase: phase,
            snapshot: snapshot
        )
        guard expected == checksum else {
            throw BackupError.verificationFailed("checksum du journal de récupération invalide")
        }
        return self
    }

    private static func computeChecksum(
        version: Int,
        phase: BackupRecoveryJournalPhase,
        snapshot: BackupRecoverySnapshot
    ) throws -> String {
        struct Payload: Codable {
            let version: Int
            let phase: BackupRecoveryJournalPhase
            let snapshot: BackupRecoverySnapshot
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(Payload(version: version, phase: phase, snapshot: snapshot))
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
