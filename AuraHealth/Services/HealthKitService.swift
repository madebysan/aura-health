import Foundation
import SwiftData
import HealthKit
import os

private let logger = Logger(subsystem: "com.santiagoalonso.aurahealth", category: "HealthKit")

/// The Apple Health reads an import needs. Tests supply their own.
protocol HealthReading {
    /// One total per day, with overlapping sources such as iPhone and Watch counted once.
    func dailyTotals(of type: HKQuantityTypeIdentifier, unit: HKUnit, from start: Date, to end: Date) async throws -> [HealthSample]
    /// Every sample that starts in the range.
    func samples(of type: HKQuantityTypeIdentifier, unit: HKUnit, from start: Date, to end: Date) async throws -> [HealthSample]
    /// The last sample that starts in the range.
    func latestSample(of type: HKQuantityTypeIdentifier, unit: HKUnit, from start: Date, to end: Date) async throws -> HealthSample?
    /// Time asleep from every source, which may overlap.
    func asleepIntervals(from start: Date, to end: Date) async throws -> [DateInterval]
    /// When the shared history begins, for each type the person shared only in part.
    func earliestReadableDates(for types: Set<HKObjectType>) async throws -> [HKObjectType: Date]
}

struct HealthKitReader: HealthReading {
    let healthStore: HKHealthStore

    /// Only a statistics query removes the overlap between iPhone, Watch and other apps.
    static func dailyTotalsQuery(
        of type: HKQuantityTypeIdentifier,
        from start: Date,
        to end: Date
    ) -> HKStatisticsCollectionQueryDescriptor {
        // Every day begins at the anchor's hour, so it can't be a day that begins at 1 am
        var anchor = Calendar.current.startOfDay(for: start)
        if Calendar.current.component(.hour, from: anchor) != 0 {
            anchor = HealthDays.day(byAdding: -1, to: anchor) ?? anchor
        }
        return HKStatisticsCollectionQueryDescriptor(
            predicate: .quantitySample(
                type: HKQuantityType(type),
                predicate: HKQuery.predicateForSamples(withStart: start, end: end)
            ),
            options: .cumulativeSum,
            anchorDate: anchor,
            intervalComponents: DateComponents(day: 1)
        )
    }

    func dailyTotals(of type: HKQuantityTypeIdentifier, unit: HKUnit, from start: Date, to end: Date) async throws -> [HealthSample] {
        do {
            let days = try await Self.dailyTotalsQuery(of: type, from: start, to: end).result(for: healthStore)
            var totals: [HealthSample] = []
            days.enumerateStatistics(from: start, to: end) { day, _ in
                if let sum = day.sumQuantity() {
                    totals.append(HealthSample(start: day.startDate, value: sum.doubleValue(for: unit)))
                }
            }
            return totals
        } catch let error as HKError where error.code == .errorNoData {
            return []
        }
    }

    func samples(of type: HKQuantityTypeIdentifier, unit: HKUnit, from start: Date, to end: Date) async throws -> [HealthSample] {
        try await quantitySamples(of: type, unit: unit, from: start, to: end, limit: nil)
    }

    func latestSample(of type: HKQuantityTypeIdentifier, unit: HKUnit, from start: Date, to end: Date) async throws -> HealthSample? {
        try await quantitySamples(of: type, unit: unit, from: start, to: end, limit: 1).first
    }

    private func quantitySamples(
        of type: HKQuantityTypeIdentifier,
        unit: HKUnit,
        from start: Date,
        to end: Date,
        limit: Int?
    ) async throws -> [HealthSample] {
        let descriptor = HKSampleQueryDescriptor(
            predicates: [.quantitySample(
                type: HKQuantityType(type),
                predicate: HKQuery.predicateForSamples(withStart: start, end: end, options: .strictStartDate)
            )],
            sortDescriptors: [SortDescriptor(\.startDate, order: .reverse)],
            limit: limit
        )
        return try await descriptor.result(for: healthStore).map {
            HealthSample(start: $0.startDate, value: $0.quantity.doubleValue(for: unit))
        }
    }

    func asleepIntervals(from start: Date, to end: Date) async throws -> [DateInterval] {
        let descriptor = HKSampleQueryDescriptor(
            predicates: [.categorySample(
                type: HKCategoryType(.sleepAnalysis),
                predicate: HKQuery.predicateForSamples(withStart: start, end: end)
            )],
            sortDescriptors: [SortDescriptor(\.startDate)]
        )
        let asleep = Set(HKCategoryValueSleepAnalysis.allAsleepValues.map(\.rawValue))
        return try await descriptor.result(for: healthStore)
            .filter { asleep.contains($0.value) }
            .map { DateInterval(start: $0.startDate, end: $0.endDate) }
    }

    func earliestReadableDates(for types: Set<HKObjectType>) async throws -> [HKObjectType: Date] {
        // Earlier systems share a type's whole history or none of it
        guard #available(iOS 27.0, macOS 27.0, *) else { return [:] }
        return try await healthStore.earliestAuthorizedSampleDate(for: types)
    }
}

/// Apple Health (HealthKit) integration
@Observable
@MainActor
final class HealthKitService {
    /// HealthKit does not reveal whether individual read permissions were granted.
    /// This only records that Aura completed the system authorization request.
    var hasRequestedAccess = false
    var isSyncing = false
    var lastSyncDate: Date?
    var error: String?
    var syncProgress: SyncProgress?

    struct SyncProgress {
        var imported: Int = 0
        var phase: String = ""
    }

    /// Metrics whose duplicates from earlier versions have been cleaned up, and "metric@time zone"
    /// where some were left because they belong to another time zone.
    static let repairedMetricsKey = "healthkit-repaired-metrics"

    private let healthStore: HKHealthStore
    private let reader: any HealthReading
    private let defaults: UserDefaults

    var isAvailable: Bool {
        HKHealthStore.isHealthDataAvailable()
    }

    init(reader: (any HealthReading)? = nil, defaults: UserDefaults = .standard) {
        let healthStore = HKHealthStore()
        self.healthStore = healthStore
        self.reader = reader ?? HealthKitReader(healthStore: healthStore)
        self.defaults = defaults
        if let lastSync = defaults.object(forKey: "healthkit-last-sync") as? Date {
            self.lastSyncDate = lastSync
        }
        // Check if we've previously authorized
        if isAvailable && defaults.bool(forKey: "healthkit-authorized") {
            hasRequestedAccess = true
        }
    }

    // Types we want to read
    private var readTypes: Set<HKObjectType> {
        Set([
            HKQuantityType(.stepCount),
            HKQuantityType(.heartRate),
            HKQuantityType(.bodyMass),
            HKQuantityType(.bloodPressureSystolic),
            HKQuantityType(.bloodPressureDiastolic),
            HKQuantityType(.oxygenSaturation),
            HKQuantityType(.bodyTemperature),
            HKQuantityType(.activeEnergyBurned),
            HKQuantityType(.heartRateVariabilitySDNN),
            HKQuantityType(.appleExerciseTime),
            HKCategoryType(.sleepAnalysis),
        ].compactMap { $0 })
    }

    // MARK: - Authorization

    func requestAuthorization() async {
        guard isAvailable else {
            error = "HealthKit is not available on this device"
            return
        }

        do {
            try await healthStore.requestAuthorization(toShare: [], read: readTypes)
            hasRequestedAccess = true
            defaults.set(true, forKey: "healthkit-authorized")
            error = nil
        } catch {
            self.error = "Authorization failed: \(error.localizedDescription)"
        }
    }

    func stopSyncing() {
        // Can't revoke HealthKit access programmatically — user must do it in Settings/Health app
        // Aura can only stop its own sync behavior and clear local sync state.
        hasRequestedAccess = false
        lastSyncDate = nil
        defaults.removeObject(forKey: "healthkit-authorized")
        defaults.removeObject(forKey: "healthkit-last-sync")
        error = nil
    }

    // MARK: - Sync

    /// Reads the last `days` full days and brings Aura's rows in line with them.
    /// Safe to repeat: a second run with the same Apple Health data changes nothing.
    func syncData(into context: ModelContext, days: Int = 30, now: Date = Date()) async {
        if !hasRequestedAccess {
            await requestAuthorization()
            guard hasRequestedAccess else { return }
        }

        isSyncing = true
        error = nil
        syncProgress = SyncProgress()

        let startDate = HealthDays.start(daysAgo: days, from: now)
        // Weight is sparse, so sync a full year
        let weightStart = HealthDays.start(daysAgo: 365, from: now)
        var run = ImportRun(context: context, now: now)
        let perMinute = HKUnit.count().unitDivided(by: .minute())

        logger.notice("[HealthKit] Starting sync, \(days) days back from \(startDate.formatted())")

        do {
            syncProgress?.phase = "Steps"
            let limits = try await reader.earliestReadableDates(for: readTypes)
            try await sync(.steps, since: startDate, run: &run, from: dailyTotals(.stepCount, unit: .count(), limits: limits))

            syncProgress?.phase = "Heart Rate"
            try await sync(.heartRate, since: startDate, run: &run, from: latestPerDay(.heartRate, unit: perMinute, limits: limits))

            syncProgress?.phase = "Weight"
            try await sync(.weight, since: weightStart, run: &run, from: DayReader(
                firstDay: firstReadableDay(of: HKQuantityType(.bodyMass), limits: limits)
            ) { [reader] start, end in
                HealthDays.latestPerDay(try await reader.samples(of: .bodyMass, unit: .gramUnit(with: .kilo), from: start, to: end))
            })

            syncProgress?.phase = "Blood Oxygen"
            try await sync(.spo2, since: startDate, run: &run, from: latestPerDay(.oxygenSaturation, unit: .percent(), multiplier: 100, limits: limits))

            syncProgress?.phase = "Temperature"
            try await sync(.skinTemp, since: startDate, run: &run, from: latestPerDay(.bodyTemperature, unit: .degreeCelsius(), limits: limits))

            syncProgress?.phase = "Calories"
            try await sync(.calories, since: startDate, run: &run, from: dailyTotals(.activeEnergyBurned, unit: .kilocalorie(), limits: limits))

            syncProgress?.phase = "HRV"
            try await sync(.hrv, since: startDate, run: &run, from: latestPerDay(.heartRateVariabilitySDNN, unit: .secondUnit(with: .milli), limits: limits))

            syncProgress?.phase = "Exercise"
            try await sync(.activeMinutes, since: startDate, run: &run, from: dailyTotals(.appleExerciseTime, unit: .minute(), limits: limits))

            syncProgress?.phase = "Blood Pressure"
            try await syncBloodPressure(since: startDate, run: &run)

            syncProgress?.phase = "Sleep"
            try await syncSleep(since: startDate, run: &run, limits: limits)

            try context.save()
            defaults.set(run.repaired.sorted() + repairedMetrics, forKey: Self.repairedMetricsKey)
            if !run.movedSleep.isEmpty {
                let moved = RestoredReadings.ids(in: defaults, key: RestoredReadings.movedSleepKey).union(run.movedSleep)
                RestoredReadings.save(moved, in: defaults, key: RestoredReadings.movedSleepKey)
            }
            lastSyncDate = Date()
            defaults.set(lastSyncDate, forKey: "healthkit-last-sync")
            logger.notice("[HealthKit] Sync complete. Total imported: \(self.syncProgress?.imported ?? 0)")
        } catch {
            logger.error("[HealthKit] Sync failed: \(error.localizedDescription)")
            self.error = "Sync failed: \(error.localizedDescription)"
        }

        syncProgress = nil
        isSyncing = false
    }

    // MARK: - Per Metric

    private struct ImportRun {
        let context: ModelContext
        let now: Date
        var clearedSamples = false
        var repaired: [String] = []
        var movedSleep: [UUID] = []
    }

    /// When the shared history begins, for each type the person shared only in part.
    private typealias ShareLimits = [HKObjectType: Date]

    /// Reads one value per day between two dates.
    private struct DayReader {
        /// The first day it can give a right value for. Nil when the whole history is shared.
        let firstDay: Date?
        let read: (_ start: Date, _ end: Date) async throws -> [DailyReading]
    }

    /// A day's latest reading is right even when the start of that day isn't shared.
    private func firstReadableDay(of type: HKObjectType, limits: ShareLimits) -> Date? {
        limits[type].map { Calendar.current.startOfDay(for: $0) }
    }

    /// A day's total is right only when the whole day is shared.
    private func firstWholeDay(of type: HKObjectType, limits: ShareLimits) -> Date? {
        limits[type].map { HealthDays.firstWholeDay(from: $0) }
    }

    /// Made fresh for each write, in case a backup was restored while Apple Health was being read.
    private func importer(for run: ImportRun) -> HealthImport {
        HealthImport(context: run.context, restoredIDs: RestoredReadings.ids(in: defaults))
    }

    private var repairedMetrics: [String] {
        defaults.stringArray(forKey: Self.repairedMetricsKey) ?? []
    }

    /// Cumulative metrics (steps, calories, exercise minutes): the day's total.
    private func dailyTotals(_ type: HKQuantityTypeIdentifier, unit: HKUnit, limits: ShareLimits) -> DayReader {
        DayReader(firstDay: firstWholeDay(of: HKQuantityType(type), limits: limits)) { [reader] start, end in
            try await reader.dailyTotals(of: type, unit: unit, from: start, to: end)
                .filter { $0.value > 0 }
                .map { DailyReading(day: Calendar.current.startOfDay(for: $0.start), value: $0.value) }
        }
    }

    /// Frequent readings (heart rate, HRV): the day's last one, asked for day by
    /// day because a month of samples can run to tens of thousands.
    private func latestPerDay(
        _ type: HKQuantityTypeIdentifier,
        unit: HKUnit,
        multiplier: Double = 1,
        limits: ShareLimits
    ) -> DayReader {
        DayReader(firstDay: firstReadableDay(of: HKQuantityType(type), limits: limits)) { [reader] start, end in
            var readings: [DailyReading] = []
            var day = start
            while day < end, let nextDay = HealthDays.day(byAdding: 1, to: day) {
                if let latest = try await reader.latestSample(of: type, unit: unit, from: day, to: min(nextDay, end)) {
                    readings.append(DailyReading(day: day, value: latest.value * multiplier))
                }
                day = nextDay
            }
            return readings
        }
    }

    private func sync(_ metric: MetricType, since start: Date, run: inout ImportRun, from source: DayReader) async throws {
        let firstDay = max(start, source.firstDay ?? start)
        let readings = firstDay < run.now ? try await source.read(firstDay, run.now) : []
        try clearSamples(ifAny: readings, run: &run)
        let added = try importer(for: run).apply(readings, for: metric, since: start)
        syncProgress?.imported += added
        logger.notice("[HealthKit] \(metric.displayName): \(readings.count) days → \(added) new")

        try await repairDuplicates(of: metric, before: start, foundReadings: !readings.isEmpty, run: &run, from: source)
    }

    /// Earlier versions added a partial row for the day 30 days ago at every
    /// sync. Once per metric, replace those with the value Apple Health has.
    private func repairDuplicates(
        of metric: MetricType,
        before start: Date,
        foundReadings: Bool,
        run: inout ImportRun,
        from source: DayReader
    ) async throws {
        let firstDay = source.firstDay ?? .distantPast
        // Searching again in the same time zone would find the same rows
        let metricHere = "\(metric.rawValue)@\(Calendar.current.timeZone.identifier)"
        guard !repairedMetrics.contains(metric.rawValue), !repairedMetrics.contains(metricHere), firstDay < start else { return }
        let days = try importer(for: run).duplicatedDays(for: metric, since: firstDay, before: start)
        var readings: [DailyReading] = []
        for day in days {
            guard let nextDay = HealthDays.day(byAdding: 1, to: day) else { continue }
            readings += try await source.read(day, nextDay).filter { $0.day == day }
        }
        try importer(for: run).repairDuplicates(for: metric, with: readings, before: start)
        // With no readings at all, access may be off, and with a limited history
        // older days may be shared later. Try again next time.
        let wholeHistoryShared = source.firstDay == nil
        if wholeHistoryShared, days.isEmpty || foundReadings || !readings.isEmpty {
            // Up to now: duplicates from the last 30 days would stay once they are older
            let isUnfinished = try importer(for: run).hasDuplicatesFromAnotherZone(for: metric, before: run.now)
            run.repaired.append(isUnfinished ? metricHere : metric.rawValue)
        }
    }

    private func syncBloodPressure(since start: Date, run: inout ImportRun) async throws {
        let mmHg = HKUnit.millimeterOfMercury()
        let systolic = try await reader.samples(of: .bloodPressureSystolic, unit: mmHg, from: start, to: run.now)
        let diastolic = try await reader.samples(of: .bloodPressureDiastolic, unit: mmHg, from: start, to: run.now)

        // Match by timestamp
        let readings = HealthDays.latestBloodPressurePerDay(systolic: systolic, diastolic: diastolic)
        try clearSamples(ifAny: readings, run: &run)
        syncProgress?.imported += try importer(for: run).apply(
            readings, for: .bloodPressure, since: start, bloodPressureTimes: systolic.map(\.start)
        )
    }

    private func syncSleep(since windowStart: Date, run: inout ImportRun, limits: ShareLimits) async throws {
        // A night can begin the day before, so that day must be shared in full too
        let firstDay = firstWholeDay(of: HKCategoryType(.sleepAnalysis), limits: limits).map(dayAfter)
        let start = max(windowStart, firstDay ?? windowStart)
        guard start < run.now else { return }

        let sleep = HealthDays.sleep(try await reader.asleepIntervals(from: dayBefore(start), to: run.now))
        try clearSamples(ifAny: sleep.nights, run: &run)
        syncProgress?.imported += try importer(for: run).apply(sleep.nights, for: .sleepDuration, since: start)
        run.movedSleep = try importer(for: run).removeMovedSleep(sleep.moved, since: start)

        let nights = DayReader(firstDay: firstDay) { [reader] day, nextDay in
            // Read past midnight so an evening that belongs to the next night isn't counted here
            HealthDays.sleep(try await reader.asleepIntervals(from: self.dayBefore(day), to: self.dayAfter(nextDay))).nights
        }
        try await repairDuplicates(
            of: .sleepDuration, before: windowStart, foundReadings: !sleep.nights.isEmpty, run: &run, from: nights
        )
    }

    private func dayBefore(_ day: Date) -> Date {
        HealthDays.day(byAdding: -1, to: day) ?? day
    }

    private func dayAfter(_ day: Date) -> Date {
        HealthDays.day(byAdding: 1, to: day) ?? day
    }

    /// The first real reading replaces any sample vitals.
    private func clearSamples(ifAny readings: [DailyReading], run: inout ImportRun) throws {
        guard !readings.isEmpty, !run.clearedSamples else { return }
        try SampleDataService.removeSampleVitals(from: run.context)
        run.clearedSamples = true
    }
}
