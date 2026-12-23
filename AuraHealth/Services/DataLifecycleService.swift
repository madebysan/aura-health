import Foundation
import SwiftData

/// Owns destructive data operations so Settings, backup restore, and tests share one definition.
enum DataLifecycleService {
    @MainActor
    static func clearDatabase(from context: ModelContext) throws {
        try stageDeletion(in: context)
        try context.save()
    }

    /// Mark individual records for deletion so a replacement can roll them back.
    @MainActor
    static func stageDeletion(in context: ModelContext) throws {
        func remove<T: PersistentModel>(_ type: T.Type) throws {
            for record in try context.fetch(FetchDescriptor<T>()) {
                context.delete(record)
            }
        }
        try remove(MedicationLog.self)
        try remove(HabitLog.self)
        try remove(AuraHealth.Measurement.self)
        try remove(Medication.self)
        try remove(Biomarker.self)
        try remove(Habit.self)
        try remove(Condition.self)
        try remove(DietPlan.self)
        try remove(MetricRange.self)
        try remove(Conversation.self)
        try remove(VaultDocument.self)
        try remove(HealthMemory.self)
        try remove(LabSession.self)
        try remove(SmartHabit.self)
        try remove(ProtocolMeta.self)
    }

    @MainActor
    static func clearAllUserData(from context: ModelContext) throws {
        try clearDatabase(from: context)
        try finishCleanup()
    }

    @MainActor
    static func finishCleanup(
        defaults: UserDefaults = .standard,
        removePassword: () -> Bool = KeychainService.deleteVaultPassword,
        removeKey: (String) -> Bool = KeychainService.deleteValue(for:),
        purgeExports: () throws -> Void = { try TemporaryBackup.purge() }
    ) throws {
        // Attempt every removal, even if one previously failed.
        let results = [
            removePassword(),
            removeKey("claude-api-key"),
            removeKey("anthropic-api-key"),
            removeKey("openrouter-api-key"),
        ]
        let exportsRemoved = (try? purgeExports()) != nil
        [
            "weightUnit",
            "temperatureUnit",
            "claudeModel",
            "aiProvider",
            "aiModel",
            "ai-consent-anthropic",
            "ai-consent-openrouter",
            "hiddenMetrics",
            "dismissedInsights",
            "healthkit-authorized",
            "healthkit-last-sync",
            HealthKitService.repairedMetricsKey,
            RestoredReadings.key,
            RestoredReadings.movedSleepKey,
            "clinical-records-authorized",
            "clinical-records-last-sync",
            "fhir-connected-providers",
        ].forEach(defaults.removeObject(forKey:))

        // Keep Settings reachable until the user can finish clearing the device.
        guard results.allSatisfy({ $0 }) && exportsRemoved else {
            throw IncompleteRemoval(credentials: results.contains(false), exports: !exportsRemoved)
        }
        defaults.removeObject(forKey: "hasCompletedOnboarding")
    }
}

struct IncompleteRemoval: LocalizedError {
    let credentials: Bool
    let exports: Bool

    var errorDescription: String? {
        let remaining = credentials && exports ? "credentials and temporary backups"
            : (credentials ? "credentials" : "temporary backups")
        return "Records were cleared. Some \(remaining) could not be removed. Unlock your device and retry."
    }
}

/// Each share sheet owns a separate directory. Never remove the user's saved copy.
struct TemporaryBackup: Identifiable {
    let id = UUID()
    let fileURL: URL

    private static func root(in temporaryDirectory: URL) -> URL {
        temporaryDirectory.appendingPathComponent("AuraBackupExports", isDirectory: true)
    }

    init(data: Data, in temporaryDirectory: URL = FileManager.default.temporaryDirectory) throws {
        let folder = Self.root(in: temporaryDirectory).appendingPathComponent(id.uuidString, isDirectory: true)
        let stamp = Date.now.ISO8601Format().prefix(10)
        fileURL = folder.appendingPathComponent("aura-health-\(stamp).json")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        do {
            try data.write(to: fileURL, options: [.atomic, .completeFileProtection])
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    func discard() {
        try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
    }

    static func purge(in temporaryDirectory: URL = FileManager.default.temporaryDirectory) throws {
        let directory = root(in: temporaryDirectory)
        do {
            try FileManager.default.removeItem(at: directory)
        } catch CocoaError.fileNoSuchFile {}
    }
}
