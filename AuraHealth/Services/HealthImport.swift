import Foundation
import SwiftData

/// Marks a record's origin inside its ID. The ID is never shown, needs no
/// schema change, and travels with the record through backups.
enum RecordTag: String {
    case sample = "53414D50-4C45-4441"
    case healthImport = "4845414C-5448-494D"

    func newID() -> UUID {
        UUID(uuidString: rawValue + UUID().uuidString.dropFirst(rawValue.count)) ?? UUID()
    }

    func marks(_ id: UUID) -> Bool {
        id.uuidString.hasPrefix(rawValue)
    }
}

/// IDs of Apple Health readings that came from a backup. A sync leaves these as restored.
enum RestoredReadings {
    static let key = "restored-apple-health-ids"
    /// Sleep rows a sync removed because their hours count toward the next day.
    static let movedSleepKey = "moved-sleep-ids"

    static func ids(in defaults: UserDefaults, key: String = key) -> Set<UUID> {
        guard let data = defaults.data(forKey: key) else { return [] }
        return (try? PropertyListDecoder().decode(Set<UUID>.self, from: data)) ?? []
    }

    static func save(_ ids: Set<UUID>, in defaults: UserDefaults, key: String = key) {
        defaults.set(ids.isEmpty ? nil : try? PropertyListEncoder().encode(ids), forKey: key)
    }
}

/// One Apple Health sample, already converted to Aura's unit.
struct HealthSample {
    let start: Date
    let value: Double
}

/// The single value Aura keeps for a metric on one day.
struct DailyReading: Equatable {
    let day: Date
    let timestamp: Date
    let value: Double
    let value2: Double?

    init(day: Date, timestamp: Date? = nil, value: Double, value2: Double? = nil) {
        self.day = day
        self.timestamp = timestamp ?? day
        self.value = value
        self.value2 = value2
    }
}

// MARK: - Day Bucketing

/// Turns Apple Health samples into one value per day. No HealthKit calls here.
enum HealthDays {
    /// Midnight `days` ago, so the oldest day is always read in full.
    static func start(daysAgo days: Int, from now: Date, calendar: Calendar = .current) -> Date {
        calendar.startOfDay(for: calendar.date(byAdding: .day, value: -days, to: now) ?? now)
    }

    /// The start of a day some days away. Where clocks change at midnight a day can begin
    /// at 1 am, and a plain calendar step would carry that hour into the days after it.
    static func day(byAdding days: Int, to day: Date, calendar: Calendar = .current) -> Date? {
        calendar.date(byAdding: .day, value: days, to: day).map { calendar.startOfDay(for: $0) }
    }

    /// The first day that lies wholly after `date`.
    static func firstWholeDay(from date: Date, calendar: Calendar = .current) -> Date {
        let day = calendar.startOfDay(for: date)
        return day == date ? day : self.day(byAdding: 1, to: day, calendar: calendar) ?? date
    }

    /// The last sample of each day.
    static func latestPerDay(_ samples: [HealthSample], calendar: Calendar = .current) -> [DailyReading] {
        Dictionary(grouping: samples) { calendar.startOfDay(for: $0.start) }.compactMap { day, daySamples in
            daySamples.max { $0.start < $1.start }.map { DailyReading(day: day, value: $0.value) }
        }
    }

    /// The last blood pressure of each day, at the time it was taken.
    static func latestBloodPressurePerDay(
        systolic: [HealthSample],
        diastolic: [HealthSample],
        calendar: Calendar = .current
    ) -> [DailyReading] {
        let diastolicByTime = Dictionary(diastolic.map { ($0.start, $0.value) }, uniquingKeysWith: { first, _ in first })
        return Dictionary(grouping: systolic) { calendar.startOfDay(for: $0.start) }.compactMap { day, daySamples in
            daySamples.max { $0.start < $1.start }.map {
                DailyReading(day: day, timestamp: $0.start, value: $0.value, value2: diastolicByTime[$0.start])
            }
        }
    }

    struct Sleep {
        /// Hours asleep, filed under the day the person woke up.
        var nights: [DailyReading] = []
        /// Hours that began on a day but all belong to a later wake-up day.
        /// Earlier versions filed them under the day they began.
        var moved: [Date: Double] = [:]
    }

    /// A stretch counts toward the day it ended. The one exception is the evening
    /// part of a night: it starts at 6 pm or later, and the sleep that runs into
    /// the next day follows within 3 hours.
    private static let eveningHour = 18
    private static let longestWakeWithinSleep: TimeInterval = 3 * 3600

    static func sleep(_ asleep: [DateInterval], calendar: Calendar = .current) -> Sleep {
        // Time covered by several sources counts once.
        var stretches: [DateInterval] = []
        for interval in asleep.sorted(by: { $0.start < $1.start }) where interval.duration > 0 {
            if let last = stretches.last, interval.start <= last.end {
                stretches[stretches.count - 1].end = max(last.end, interval.end)
            } else {
                stretches.append(interval)
            }
        }

        var hours: [Date: Double] = [:]
        var next: (start: Date, day: Date)?
        for stretch in stretches.reversed() {
            var day = calendar.startOfDay(for: stretch.end)
            if let next, next.start.timeIntervalSince(stretch.end) < longestWakeWithinSleep,
               calendar.component(.hour, from: stretch.start) >= eveningHour {
                day = next.day
            }
            hours[day, default: 0] += stretch.duration / 3600
            next = (stretch.start, day)
        }

        var begun: [Date: Double] = [:]
        for interval in asleep {
            begun[calendar.startOfDay(for: interval.start), default: 0] += interval.duration / 3600
        }
        return Sleep(
            nights: hours.map { DailyReading(day: $0.key, value: $0.value) },
            moved: begun.filter { hours[$0.key] == nil }
        )
    }
}

// MARK: - Merging into Aura

/// Writes Apple Health readings into the store. It only ever changes rows an
/// Apple Health sync created, and only on days Apple Health has data for.
@MainActor
struct HealthImport {
    let context: ModelContext
    let restoredIDs: Set<UUID>
    var calendar: Calendar = .current

    /// Updates each day's row, or adds it, and drops extra rows earlier versions left for that day.
    /// - Parameter bloodPressureTimes: when Apple Health has readings, to recognise older imports.
    /// - Returns: how many rows were added.
    @discardableResult
    func apply(
        _ readings: [DailyReading],
        for metric: MetricType,
        since start: Date,
        bloodPressureTimes: [Date] = []
    ) throws -> Int {
        let rows = try rowsByDay(for: metric, since: start)
        let times = Set(bloodPressureTimes.map(wholeSecond))
        var added = 0
        for reading in readings where reading.day >= start {
            let dayRows = rows[reading.day] ?? []
            let imported = dayRows.filter { isImported($0, bloodPressureTimes: times) }
            if imported.isEmpty {
                // A restored reading already covers this day.
                guard dayRows.isEmpty else { continue }
                let measurement = Measurement(
                    timestamp: reading.timestamp,
                    metricType: metric,
                    value: reading.value,
                    value2: reading.value2,
                    source: .appleHealth
                )
                measurement.id = RecordTag.healthImport.newID()
                context.insert(measurement)
                added += 1
            } else {
                replace(imported, with: reading)
            }
        }
        return added
    }

    /// Days earlier versions filled with several partial rows.
    func duplicatedDays(for metric: MetricType, since start: Date, before end: Date) throws -> [Date] {
        try rowsByDay(for: metric, since: start, before: end)
            .filter { $0.value.filter { isImported($0) }.count > 1 }
            .keys.sorted()
    }

    /// Replaces a day's duplicates with the one reading Apple Health has.
    /// Days it no longer has are left as they are.
    func repairDuplicates(for metric: MetricType, with readings: [DailyReading], before end: Date) throws {
        let rows = try rowsByDay(for: metric, before: end)
        for reading in readings {
            let imported = (rows[reading.day] ?? []).filter { isImported($0) }
            if imported.count > 1 { replace(imported, with: reading) }
        }
    }

    /// True when untagged rows still share a day without being at its midnight. An earlier
    /// version filed them in another time zone, the only place they can be recognised.
    func hasDuplicatesFromAnotherZone(for metric: MetricType, before end: Date) throws -> Bool {
        try rowsByDay(for: metric, before: end).contains { day, rows in
            let untagged = rows.filter { isUntouched($0) && !RecordTag.healthImport.marks($0.id) && $0.value2 == nil }
            return untagged.count > 1 && untagged.contains { $0.timestamp != day }
        }
    }

    /// Removes sleep rows whose hours now count toward the next wake-up day.
    /// A row with more hours than were moved holds something else, so it stays.
    /// - Returns: the IDs of the rows it removed.
    func removeMovedSleep(_ moved: [Date: Double], since start: Date) throws -> [UUID] {
        let rows = try rowsByDay(for: .sleepDuration, since: start)
        var removed: [UUID] = []
        for (day, hours) in moved {
            // The hours must really be stored under the next day before this row goes
            guard let nextDay = HealthDays.day(byAdding: 1, to: day, calendar: calendar),
                  (rows[nextDay] ?? []).contains(where: { isImported($0) }) else { continue }
            for row in rows[day] ?? [] where isImported(row) && row.value <= hours + 0.01 {
                removed.append(row.id)
                context.delete(row)
            }
        }
        return removed
    }

    // MARK: Rows

    private func rowsByDay(
        for metric: MetricType,
        since start: Date = .distantPast,
        before end: Date = .distantFuture
    ) throws -> [Date: [Measurement]] {
        let descriptor = FetchDescriptor<Measurement>(
            predicate: #Predicate { $0.timestamp >= start && $0.timestamp < end }
        )
        let rows = try context.fetch(descriptor).filter { $0.metricType == metric && $0.source == .appleHealth }
        return Dictionary(grouping: rows) { calendar.startOfDay(for: $0.timestamp) }
    }

    /// True only for rows an Apple Health sync wrote. Earlier versions left no
    /// tag, but always stored midnight, or the reading's own time for blood pressure.
    private func isImported(_ row: Measurement, bloodPressureTimes: Set<Double> = []) -> Bool {
        guard isUntouched(row) else { return false }
        if RecordTag.healthImport.marks(row.id) { return true }
        if row.metricType == .bloodPressure {
            return bloodPressureTimes.contains(wholeSecond(row.timestamp))
        }
        return row.value2 == nil && row.timestamp == calendar.startOfDay(for: row.timestamp)
    }

    /// Labelled Apple Health, with no note, and neither restored nor a sample.
    private func isUntouched(_ row: Measurement) -> Bool {
        row.source == .appleHealth && row.notes.isEmpty
            && !restoredIDs.contains(row.id) && !RecordTag.sample.marks(row.id)
    }

    private func replace(_ rows: [Measurement], with reading: DailyReading) {
        guard let kept = rows.first else { return }
        rows.dropFirst().forEach(context.delete)
        if kept.value != reading.value { kept.value = reading.value }
        // Apple Health leaves out the diastolic when the person no longer shares it
        let lacksDiastolic = reading.value2 == nil && wholeSecond(kept.timestamp) == wholeSecond(reading.timestamp)
        if kept.value2 != reading.value2, !lacksDiastolic { kept.value2 = reading.value2 }
        // East of home, a row filed at home's midnight is still on its day. Moving it to
        // midnight here would put it on the day before once the person is back.
        let staysOnDay = kept.metricType != .bloodPressure && calendar.component(.hour, from: kept.timestamp) < 12
        if kept.timestamp != reading.timestamp, !staysOnDay { kept.timestamp = reading.timestamp }
    }

    /// Backups keep whole seconds only.
    private func wholeSecond(_ date: Date) -> Double {
        date.timeIntervalSinceReferenceDate.rounded(.down)
    }
}
