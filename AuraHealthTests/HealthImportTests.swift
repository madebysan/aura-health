import XCTest
import SwiftData
import HealthKit
@testable import AuraHealth

/// Runs the real sync against invented samples; no Apple Health access.
@MainActor
final class HealthImportTests: XCTestCase {
    private typealias Reading = AuraHealth.Measurement

    private var calendar: Calendar { .current }
    private let suite = "HealthImportTests"
    private var defaults: UserDefaults!
    private var container: ModelContainer!
    private var health: FakeHealth!
    private var context: ModelContext { container.mainContext }

    override func setUp() async throws {
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
        container = try AuraStorage.makeContainer(isStoredInMemoryOnly: true)
        health = FakeHealth()
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
    }

    // MARK: - #120 Today keeps up

    func testLaterSyncUpdatesEveryMetricForToday() async throws {
        health.add(.stepCount, 1_000, at: time(0, 8))
        health.add(.activeEnergyBurned, 50, at: time(0, 8))
        health.add(.appleExerciseTime, 5, at: time(0, 8))
        health.add(.heartRate, 60, at: time(0, 8))
        health.add(.heartRateVariabilitySDNN, 40, at: time(0, 8))
        health.add(.oxygenSaturation, 0.97, at: time(0, 8))
        health.add(.bodyTemperature, 36.5, at: time(0, 8))
        health.add(.bodyMass, 80, at: time(0, 8))
        health.addBloodPressure(120, 80, at: time(0, 8))
        health.sleep("Watch", from: time(0, 1), to: time(0, 5))
        await sync(at: time(0, 8.5))
        XCTAssertEqual(try values(.steps, daysAgo: 0), [1_000])

        health.add(.stepCount, 7_000, at: time(0, 18))
        health.add(.activeEnergyBurned, 450, at: time(0, 18))
        health.add(.appleExerciseTime, 25, at: time(0, 18))
        health.add(.heartRate, 75, at: time(0, 18))
        health.add(.heartRateVariabilitySDNN, 52, at: time(0, 18))
        health.add(.oxygenSaturation, 0.99, at: time(0, 18))
        health.add(.bodyTemperature, 36.9, at: time(0, 18))
        health.add(.bodyMass, 79.5, at: time(0, 18))
        health.addBloodPressure(130, 85, at: time(0, 18))
        health.sleep("Watch", from: time(0, 5.5), to: time(0, 8))
        await sync(at: time(0, 20))

        XCTAssertEqual(try values(.steps, daysAgo: 0), [8_000])
        XCTAssertEqual(try values(.calories, daysAgo: 0), [500])
        XCTAssertEqual(try values(.activeMinutes, daysAgo: 0), [30])
        XCTAssertEqual(try values(.heartRate, daysAgo: 0), [75], "latest of the day, not an average")
        XCTAssertEqual(try values(.hrv, daysAgo: 0), [52])
        XCTAssertEqual(try values(.spo2, daysAgo: 0), [99])
        XCTAssertEqual(try values(.skinTemp, daysAgo: 0), [36.9])
        XCTAssertEqual(try values(.weight, daysAgo: 0), [79.5])
        XCTAssertEqual(try values(.sleepDuration, daysAgo: 0), [6.5])
        let pressure = try rows(.bloodPressure)
        XCTAssertEqual(pressure.map(\.displayValue), ["130/85"])
        XCTAssertEqual(pressure.map(\.timestamp), [time(0, 18)])
    }

    func testRepeatingASyncChangesNothing() async throws {
        fillDays(0...35, steps: 8_000)
        await sync(at: time(0, 9))
        let before = try snapshot()
        await sync(at: time(0, 9.25))
        XCTAssertEqual(try snapshot(), before)
    }

    // MARK: - #121 The oldest day

    func testOldestDayStaysWholeAcrossSyncs() async throws {
        for hour in [7.0, 11, 15, 19] {
            health.add(.stepCount, 2_000, at: time(30, hour))
            health.add(.heartRate, 50 + hour, at: time(30, hour))
        }
        health.add(.bodyMass, 82, at: time(365, 7))
        health.add(.bodyMass, 81, at: time(365, 21))
        for hour in [8.0, 12, 16, 20, 22] { await sync(at: time(0, hour)) }

        XCTAssertEqual(try values(.steps, daysAgo: 30), [8_000])
        XCTAssertEqual(try values(.heartRate, daysAgo: 30), [69])
        XCTAssertEqual(try values(.weight, daysAgo: 365), [81])
    }

    func testStoredDuplicatesBecomeOneWholeDay() async throws {
        fillDays(0...45, steps: 8_000)
        for value in [7_000.0, 5_500, 4_000, 2_000] { insert(.steps, value, at: time(40, 0)) }
        insert(.steps, 6_100, at: time(41, 0)) // one old row, not a duplicate
        let typed = insert(.steps, 9_999, at: time(40, 0), source: .manual)
        let annotated = insert(.steps, 1_234, at: time(40, 0), notes: "From my old phone")
        await sync(at: time(0, 9))

        XCTAssertEqual(try values(.steps, daysAgo: 40), [1_234, 8_000, 9_999])
        XCTAssertEqual(try values(.steps, daysAgo: 41), [6_100])
        XCTAssertTrue(try rows(.steps).contains { $0.id == typed.id })
        XCTAssertTrue(try rows(.steps).contains { $0.id == annotated.id })
    }

    func testDuplicatesStayUntilAppleHealthHasTheDay() async throws {
        for value in [7_000.0, 5_500] { insert(.steps, value, at: time(40, 0)) }
        await sync(at: time(0, 9))
        XCTAssertEqual(try values(.steps, daysAgo: 40), [5_500, 7_000], "nothing to replace them with")

        // Access granted again later
        fillDays(0...45, steps: 8_000)
        await sync(at: time(0, 10))
        XCTAssertEqual(try values(.steps, daysAgo: 40), [8_000])
    }

    /// iOS 27 can share only "Past 30 Days and Future Data", which starts partway through a day.
    func testLimitedAccessNeverStoresAPartialDay() async throws {
        for day in 0...45 {
            for hour in [1.0, 9, 13, 23] { health.add(.stepCount, 2_000, at: time(day, hour)) }
            health.add(.heartRate, 60, at: time(day, 9))
            health.add(.heartRate, 70, at: time(day, 19))
            health.sleep("Watch", from: time(day + 1, 22), to: time(day + 1, 23))
            health.sleep("Watch", from: time(day + 1, 23.5), to: time(day, 7))
        }
        health.sharedFrom = time(30, 22.5)
        insert(.steps, 8_050, at: time(30, 0))
        insert(.sleepDuration, 8.4, at: time(29, 0))
        await sync(at: time(0, 9))

        XCTAssertEqual(try values(.steps, daysAgo: 30), [8_050])
        XCTAssertEqual(try values(.steps, daysAgo: 29), [8_000])
        XCTAssertEqual(try values(.sleepDuration, daysAgo: 29), [8.4], "that night began before the shared data")
        XCTAssertEqual(try values(.sleepDuration, daysAgo: 28), [8.5])
        XCTAssertEqual(try values(.heartRate, daysAgo: 29), [70])
    }

    func testDataSharedFromTodayOnlyWaitsForAWholeDay() async throws {
        health.add(.stepCount, 2_000, at: time(0, 8))
        health.add(.stepCount, 3_000, at: time(0, 11))
        health.add(.heartRate, 70, at: time(0, 11))
        health.sharedFrom = time(0, 10)
        let service = await sync(at: time(0, 12))
        XCTAssertNil(service.error)
        XCTAssertEqual(try values(.steps, daysAgo: 0), [])
        XCTAssertEqual(try values(.heartRate, daysAgo: 0), [70], "the latest reading is right either way")
    }

    func testDuplicatesOutsideLimitedAccessAreRepairedOnceShared() async throws {
        fillDays(0...45, steps: 8_000)
        for day in 0...45 { health.add(.heartRate, 60, at: time(day, 9)) }
        for value in [7_000.0, 5_500] { insert(.steps, value, at: time(40, 0)) }
        for value in [50.0, 55] { insert(.heartRate, value, at: time(30, 0)) }
        health.sharedFrom = time(30, 14)
        await sync(at: time(0, 9))
        XCTAssertEqual(try values(.steps, daysAgo: 40), [5_500, 7_000])

        health.sharedFrom = nil
        await sync(at: time(-2, 10))
        XCTAssertEqual(try values(.steps, daysAgo: 40), [8_000])
        XCTAssertEqual(try values(.heartRate, daysAgo: 30), [60], "even once it has left the 30-day window")
    }

    func testATimeZoneChangeUpdatesRowsInsteadOfAddingThem() throws {
        var newYork = Calendar(identifier: .gregorian)
        newYork.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        var losAngeles = newYork
        losAngeles.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        func reading(_ day: Int, _ value: Double, _ calendar: Calendar) -> DailyReading {
            DailyReading(day: calendar.date(from: DateComponents(year: 2026, month: 12, day: day))!, value: value)
        }

        try HealthImport(context: context, restoredIDs: [], calendar: newYork)
            .apply([reading(10, 8_000, newYork), reading(11, 1_000, newYork)], for: .steps, since: .distantPast)
        let landed = HealthImport(context: context, restoredIDs: [], calendar: losAngeles)
        try landed.apply([reading(10, 8_100, losAngeles), reading(11, 5_000, losAngeles)], for: .steps, since: reading(10, 0, losAngeles).day)

        let kept = try rows(.steps).filter { $0.timestamp >= reading(10, 0, losAngeles).day }
        XCTAssertEqual(kept.map(\.value).sorted(), [5_000, 8_100])
    }

    /// History filed at home must not move to the day before while it leaves the window abroad.
    func testTravelEastKeepsEveryDayInPlace() async throws {
        let home = NSTimeZone.default
        defer { NSTimeZone.default = home }
        try setTimeZone("America/New_York")
        for day in -40...10 { health.add(.stepCount, Double(1_000 + day), at: date(2026, 6, 1 + day, 11)) }
        await sync(at: date(2026, 6, 1, 21))
        try setTimeZone("Europe/London")
        for day in 2...9 { await sync(at: date(2026, 6, day, 21)) }
        try setTimeZone("America/New_York")
        await sync(at: date(2026, 6, 10, 21))

        XCTAssertEqual(try rows(.steps).count, 40)
        for day in -30...9 {
            XCTAssertEqual(try values(.steps, on: date(2026, 6, 1 + day)), [Double(1_000 + day)], "June \(1 + day)")
        }
    }

    // MARK: - Duplicates from another time zone

    func testDuplicatesWaitForTheirOwnTimeZone() async throws {
        let home = NSTimeZone.default
        defer { NSTimeZone.default = home }
        try setTimeZone("America/New_York")
        for value in [4_000.0, 5_500, 7_000] { insert(.steps, value, at: date(2026, 10, 20)) }
        for day in 1...31 { health.add(.stepCount, 8_000, at: date(2026, 10, day, 15)) }
        for day in 1...30 { health.add(.stepCount, 8_000, at: date(2026, 11, day, 15)) }

        for zone in ["America/Los_Angeles", "Europe/London"] {
            try setTimeZone(zone)
            await sync(at: date(2026, 12, 1, 9))
            XCTAssertEqual(try rows(.steps).filter { $0.value < 8_000 }.count, 3, "left alone in \(zone)")
        }
        try setTimeZone("America/New_York")
        await sync(at: date(2026, 12, 2, 9))
        XCTAssertEqual(try values(.steps, on: date(2026, 10, 20)), [8_000])
        XCTAssertTrue(try XCTUnwrap(defaults.stringArray(forKey: HealthKitService.repairedMetricsKey)).contains(MetricType.steps.rawValue))
    }

    /// Duplicates from the last 30 days count too, or they would stay once they are older.
    func testRecentDuplicatesWaitForTheirOwnTimeZone() async throws {
        let home = NSTimeZone.default
        defer { NSTimeZone.default = home }
        try setTimeZone("America/New_York")
        for value in [4_000.0, 5_500] { insert(.steps, value, at: date(2026, 11, 1)) }
        for day in 1...30 { health.add(.stepCount, 8_000, at: date(2026, 11, day, 15)) }

        try setTimeZone("Europe/London")
        await sync(at: date(2026, 12, 1, 9))
        try setTimeZone("America/New_York")
        await sync(at: date(2026, 12, 5, 9))
        XCTAssertEqual(try values(.steps, on: date(2026, 11, 1)), [8_000])
    }

    /// Someone who moved for good must not pay for the search at every sync.
    func testDuplicatesAreSearchedOncePerTimeZone() async throws {
        let home = NSTimeZone.default
        defer { NSTimeZone.default = home }
        try setTimeZone("America/New_York")
        for value in [4_000.0, 5_500] { insert(.steps, value, at: date(2026, 10, 20)) }
        try setTimeZone("America/Los_Angeles")
        // Apple Health no longer has this day, so it stays and would be asked for again
        for value in [4_100.0, 5_600] { insert(.steps, value, at: date(2026, 10, 10)) }
        health.add(.stepCount, 8_000, at: date(2026, 11, 30, 15))

        await sync(at: date(2026, 12, 1, 9))
        XCTAssertEqual(health.reads.filter { $0 == date(2026, 10, 10) }.count, 1)
        let noted = defaults.stringArray(forKey: HealthKitService.repairedMetricsKey)
        for hour in [10.0, 11, 12] { await sync(at: date(2026, 12, 1, hour)) }
        XCTAssertEqual(health.reads.filter { $0 == date(2026, 10, 10) }.count, 1)
        XCTAssertEqual(defaults.stringArray(forKey: HealthKitService.repairedMetricsKey), noted, "the list doesn't grow")
        XCTAssertEqual(try rows(.steps).filter { $0.value < 8_000 }.count, 4)
    }

    /// Restored rows, notes and typed rows never become duplicates to clean, so they don't hold it up.
    func testRowsAuraNeverCleansDoNotHoldUpTheCleanUp() async throws {
        let home = NSTimeZone.default
        defer { NSTimeZone.default = home }
        try setTimeZone("America/New_York")
        let restored = [4_000.0, 5_500].map { insert(.steps, $0, at: date(2026, 10, 20)).id }
        RestoredReadings.save(Set(restored), in: defaults)
        for value in [4_000.0, 5_500] { insert(.steps, value, at: date(2026, 10, 21), notes: "Mine") }
        for value in [4_000.0, 5_500] { insert(.steps, value, at: date(2026, 10, 22), source: .manual) }
        insert(.steps, 4_000, at: date(2026, 10, 23))
        try setTimeZone("America/Los_Angeles")
        health.add(.stepCount, 8_000, at: date(2026, 11, 30, 15))
        await sync(at: date(2026, 12, 1, 9))
        XCTAssertTrue(try XCTUnwrap(defaults.stringArray(forKey: HealthKitService.repairedMetricsKey)).contains(MetricType.steps.rawValue))
        XCTAssertEqual(try rows(.steps).filter { $0.value < 8_000 }.count, 7)
    }

    // MARK: - Clocks that change at midnight

    /// In Chile, 6 September 2026 begins at 1 am.
    func testAMidnightClockChangeAddsNoRows() async throws {
        let home = NSTimeZone.default
        defer { NSTimeZone.default = home }
        try setTimeZone("America/Santiago")
        XCTAssertEqual(calendar.component(.hour, from: date(2026, 9, 6)), 1)
        for day in -40...40 {
            health.add(.heartRate, 50, at: date(2026, 9, 6 + day, 1.5))
            health.add(.heartRate, Double(100 + day), at: date(2026, 9, 6 + day, 20))
            health.add(.heartRate, 40, at: date(2026, 9, 7 + day, 0.5))
        }
        // The change inside the window, then as its oldest day
        for (month, day) in [(9, 16), (10, 6)] {
            for hour in [21.0, 22, 23] { await sync(at: date(2026, month, day, hour)) }
        }
        XCTAssertEqual(try rows(.heartRate).count, 51)
        for day in -20...30 {
            XCTAssertEqual(try values(.heartRate, on: date(2026, 9, 6 + day)), [Double(100 + day)], "\(day) days after")
        }
    }

    func testAMidnightClockChangeKeepsDayStepsOnTheDay() async throws {
        let home = NSTimeZone.default
        defer { NSTimeZone.default = home }
        try setTimeZone("America/Santiago")
        XCTAssertEqual(HealthDays.firstWholeDay(from: date(2026, 9, 6, 10)), date(2026, 9, 7))
        let query = HealthKitReader.dailyTotalsQuery(of: .stepCount, from: date(2026, 9, 6), to: date(2026, 9, 16))
        XCTAssertEqual(query.anchorDate, date(2026, 9, 5), "later days would all begin at 1 am")

        // A row an earlier version filed under the evening
        insert(.sleepDuration, 1, at: date(2026, 9, 6))
        insert(.sleepDuration, 7, at: date(2026, 9, 7))
        health.sleep("Watch", from: date(2026, 9, 6, 23), to: date(2026, 9, 7, 7))
        await sync(at: date(2026, 9, 16, 9))
        XCTAssertEqual(try values(.sleepDuration, on: date(2026, 9, 6)), [])
        XCTAssertEqual(try values(.sleepDuration, on: date(2026, 9, 7)), [8])
    }

    func testAMidnightClockChangeKeepsTheFirstSharedNight() async throws {
        let home = NSTimeZone.default
        defer { NSTimeZone.default = home }
        try setTimeZone("America/Santiago")
        health.sharedFrom = date(2026, 9, 5, 12)
        health.sleep("Watch", from: date(2026, 9, 6, 23), to: date(2026, 9, 7, 7))
        await sync(at: date(2026, 9, 16, 9))
        XCTAssertEqual(try values(.sleepDuration, on: date(2026, 9, 7)), [8])
    }

    // MARK: - Blood pressure

    func testAMissingDiastolicKeepsTheStoredOne() async throws {
        health.addBloodPressure(120, 80, at: time(3, 8))
        await sync(at: time(0, 9))
        // The person stops sharing diastolic
        health = FakeHealth()
        health.add(.bloodPressureSystolic, 120, at: time(3, 8))
        await sync(at: time(0, 10))
        XCTAssertEqual(try rows(.bloodPressure).map(\.displayValue), ["120/80"])

        // A later reading is another one, so the old number doesn't belong to it
        health.add(.bloodPressureSystolic, 130, at: time(3, 18))
        await sync(at: time(0, 11))
        XCTAssertEqual(try rows(.bloodPressure).map(\.value), [130])
        XCTAssertNil(try rows(.bloodPressure).first?.value2)
    }

    // MARK: - #122 and #123 Totals

    func testPhoneAndWatchAreNotAddedTogether() async throws {
        for hour in [9.0, 13, 17] {
            health.add(.stepCount, 2_000, at: time(1, hour), source: "iPhone")
            health.add(.stepCount, 2_000, at: time(1, hour), source: "Watch")
        }
        await sync(at: time(0, 9))
        XCTAssertEqual(try values(.steps, daysAgo: 1), [6_000])
    }

    func testTotalsUseADailyStatisticsQuery() {
        let start = time(30, 0)
        let query = HealthKitReader.dailyTotalsQuery(of: .stepCount, from: start, to: time(0, 9))
        XCTAssertEqual(query.options, .cumulativeSum)
        XCTAssertEqual(query.anchorDate, start)
        XCTAssertEqual(query.intervalComponents, DateComponents(day: 1))
    }

    func testBusyDaysAreAllImported() async throws {
        for day in 0...30 {
            for index in 0..<400 {
                health.add(.activeEnergyBurned, 1, at: time(day, 0).addingTimeInterval(Double(index) * 60))
                health.add(.heartRate, 60, at: time(day, 0).addingTimeInterval(Double(index) * 60))
            }
        }
        await sync(at: time(0, 9))
        for day in 0...30 {
            XCTAssertEqual(try values(.calories, daysAgo: day), [400], "\(day) days ago")
            XCTAssertEqual(try values(.heartRate, daysAgo: day), [60], "\(day) days ago")
        }
    }

    // MARK: - #124 Sleep

    func testNightIsFiledWholeUnderTheWakeUpDay() async throws {
        // 11 pm to 7 am in stages, seen by a Watch and by a second app
        health.sleep("Watch", from: time(3, 23), to: time(2, 1.5))
        health.sleep("Watch", from: time(2, 1.5), to: time(2, 7))
        health.sleep("App", from: time(3, 23.25), to: time(2, 6.5))
        await sync(at: time(0, 9))
        XCTAssertEqual(try values(.sleepDuration, daysAgo: 2), [8])
        XCTAssertEqual(try values(.sleepDuration, daysAgo: 3), [])
    }

    func testNapCountsTowardItsOwnDay() async throws {
        health.sleep("Watch", from: time(3, 23), to: time(2, 7))
        health.sleep("Watch", from: time(2, 14), to: time(2, 14.5))
        health.sleep("Watch", from: time(2, 19), to: time(2, 19.5))
        health.sleep("Watch", from: time(2, 23), to: time(1, 6))
        await sync(at: time(0, 9))
        XCTAssertEqual(try values(.sleepDuration, daysAgo: 2), [9])
        XCTAssertEqual(try values(.sleepDuration, daysAgo: 1), [7])
    }

    func testWakingInTheNightDoesNotSplitIt() async throws {
        health.sleep("Watch", from: time(3, 21.5), to: time(3, 23))
        health.sleep("Watch", from: time(2, 1.5), to: time(2, 7))
        await sync(at: time(0, 9))
        XCTAssertEqual(try values(.sleepDuration, daysAgo: 2), [7])
        XCTAssertEqual(try values(.sleepDuration, daysAgo: 3), [])
    }

    func testNapsThroughTheDayDoNotJoinTwoNights() async throws {
        health.sleep("Watch", from: time(2, 23), to: time(1, 7))
        for (start, end) in [(9.0, 11.0), (13, 15), (17, 18.5)] {
            health.sleep("Watch", from: time(1, start), to: time(1, end))
        }
        health.sleep("Watch", from: time(1, 21), to: time(0, 6))
        await sync(at: time(1, 20))
        XCTAssertEqual(try values(.sleepDuration, daysAgo: 1), [13.5])
        await sync(at: time(0, 9))
        XCTAssertEqual(try values(.sleepDuration, daysAgo: 1), [13.5])
        XCTAssertEqual(try values(.sleepDuration, daysAgo: 0), [9])
    }

    func testOldestNightIncludesTheEveningBefore() async throws {
        health.sleep("Watch", from: time(31, 23), to: time(30, 7))
        await sync(at: time(0, 9))
        XCTAssertEqual(try values(.sleepDuration, daysAgo: 30), [8])
        XCTAssertEqual(try values(.sleepDuration, daysAgo: 31), [])
    }

    func testRowsFiledByEarlierVersionsAreRefiled() async throws {
        // Nothing worn on day 5; the night of 5 to 4 was split across both days
        insert(.sleepDuration, 1, at: time(5, 0))
        insert(.sleepDuration, 7, at: time(4, 0))
        insert(.sleepDuration, 6.2, at: time(9, 0)) // Apple Health no longer has this night
        insert(.sleepDuration, 5.7, at: time(50, 0)) // older than the window
        let typed = insert(.sleepDuration, 0.5, at: time(5, 0), source: .manual)
        health.sleep("Watch", from: time(5, 23), to: time(4, 7))
        await sync(at: time(0, 9))

        XCTAssertEqual(try values(.sleepDuration, daysAgo: 4), [8])
        XCTAssertEqual(try rows(.sleepDuration, daysAgo: 5).map(\.id), [typed.id])
        XCTAssertEqual(try values(.sleepDuration, daysAgo: 9), [6.2])
        XCTAssertEqual(try values(.sleepDuration, daysAgo: 50), [5.7])
    }

    // MARK: - Nothing to import

    func testNoReadingsOrAnErrorChangeNothing() async throws {
        SampleDataService.loadSampleData(into: context)
        insert(.steps, 5_000, at: time(3, 0))
        insert(.sleepDuration, 6, at: time(3, 0))
        for value in [7_000.0, 5_500] { insert(.steps, value, at: time(40, 0)) }
        try context.save()
        let before = try snapshot()

        await sync(at: time(0, 9))
        XCTAssertEqual(try snapshot(), before)

        health.failure = HKError(.errorDatabaseInaccessible)
        let service = await sync(at: time(0, 10))
        XCTAssertNotNil(service.error)
        XCTAssertEqual(try snapshot(), before)
    }

    // MARK: - #125 Sample vitals

    func testRealReadingsReplaceSampleVitals() async throws {
        SampleDataService.loadSampleData(into: context)
        XCTAssertTrue(try context.fetch(FetchDescriptor<Reading>()).allSatisfy { $0.notes.isEmpty }, "a note would show an icon")
        let typed = insert(.weight, 81, at: time(0, 7), source: .manual)
        fillDays(0...35, steps: 8_000)
        await sync(at: time(0, 9))

        for day in 0...30 { XCTAssertEqual(try values(.steps, daysAgo: day), [8_000]) }
        let rest = try context.fetch(FetchDescriptor<Reading>()).filter { $0.metricType != .steps }
        XCTAssertEqual(rest.map(\.id), [typed.id])
        XCTAssertGreaterThan(try context.fetchCount(FetchDescriptor<Habit>()), 0, "only vitals are cleared")
    }

    func testSampleVitalsFromThePreviousVersionAreRecognised() async throws {
        addPreviousSampleVitals()
        // The person deleted one day's sample blood pressure
        try rows(.bloodPressure, daysAgo: 5).forEach(context.delete)
        // Near the pattern, but the person's own
        let typed = insert(.bloodPressure, 118, 76, at: time(2, 7.5).addingTimeInterval(12), source: .manual)
        let other = insert(.heartRate, 60, at: time(2, 12))
        // Real days an earlier version imported, at midnight, with values a sample could have
        let imported = [120, 121].flatMap { day in
            [(MetricType.heartRate, 60.0), (.spo2, 97), (.skinTemp, 36.6), (.sleepDuration, 7.5), (.calories, 2_000)]
                .map { insert($0.0, $0.1, at: time(day, 0)).id }
        }
        fillDays(0...35, steps: 8_000)
        await sync(at: time(0, 9))

        for day in 0...30 { XCTAssertEqual(try values(.steps, daysAgo: day), [8_000]) }
        let rest = try context.fetch(FetchDescriptor<Reading>()).filter { $0.metricType != .steps }
        XCTAssertEqual(Set(rest.map(\.id)), Set([typed.id, other.id] + imported))
    }

    func testTypedReadingsAreNeverTakenForSamples() throws {
        // Everything typed at one exact minute, with believable values
        insert(.bloodPressure, 118, 76, at: time(2, 7), source: .manual)
        insert(.weight, 81, at: time(2, 7), source: .manual)
        insert(.heartRate, 60, at: time(2, 7), source: .manual)
        insert(.steps, 8_000, at: time(2, 21), source: .manual)
        insert(.calories, 2_000, at: time(2, 21), source: .manual)
        // Imported at midnight
        insert(.heartRate, 60, at: time(2, 0))
        insert(.steps, 8_000, at: time(2, 0))
        insert(.calories, 2_000, at: time(2, 0))
        XCTAssertTrue(SampleDataService.untaggedSampleVitals(in: try context.fetch(FetchDescriptor<Reading>())).isEmpty)
    }

    func testTypedReadingsAtASampleMinuteAreKept() async throws {
        addPreviousSampleVitals()
        let typed = [
            insert(.bloodPressure, 121, 79, at: time(0, 7), source: .manual),
            insert(.weight, 81.5, at: time(0, 7), source: .manual),
            insert(.weight, 80.35, at: time(0, 7), source: .manual),
        ].map(\.id)
        fillDays(0...35, steps: 8_000)
        await sync(at: time(0, 9))
        let rest = try context.fetch(FetchDescriptor<Reading>()).filter { $0.metricType != .steps }
        XCTAssertEqual(Set(rest.map(\.id)), Set(typed))
    }

    func testReadingLoggedForADateIsNotTakenForASample() async throws {
        // The assistant stores a dated reading at midnight, like the rows an earlier version imported
        var typed: Set<UUID> = []
        for day in 1...12 {
            typed.insert(insert(.bloodPressure, 118, 76, at: time(day, 0), source: .manual).id)
            typed.insert(insert(.weight, 81, at: time(day, 0), source: .manual).id)
            for (metric, value) in [(MetricType.heartRate, 60.0), (.sleepDuration, 7.5), (.spo2, 97), (.calories, 2_000), (.steps, 8_000)] {
                insert(metric, value, at: time(day, 0))
            }
        }
        XCTAssertTrue(SampleDataService.untaggedSampleVitals(in: try context.fetch(FetchDescriptor<Reading>())).isEmpty)

        fillDays(0...35, steps: 8_000)
        await sync(at: time(0, 9))
        XCTAssertTrue(typed.isSubset(of: Set(try context.fetch(FetchDescriptor<Reading>()).map(\.id))))
    }

    func testOneDayLikeASampleIsNotProof() throws {
        for (metric, value) in [(MetricType.heartRate, 60.0), (.hrv, 50), (.spo2, 97)] { insert(metric, value, at: time(2, 7.5)) }
        insert(.steps, 8_000, at: time(2, 21.5))
        insert(.calories, 2_000, at: time(2, 21.5))
        XCTAssertTrue(SampleDataService.untaggedSampleVitals(in: try context.fetch(FetchDescriptor<Reading>())).isEmpty)
    }

    func testRestoredSampleVitalsAreStillCleared() async throws {
        SampleDataService.loadSampleData(into: context)
        let backup = try ImportExportService.exportAllData(from: context)
        let before = try snapshot().map(\.id)
        try ImportExportService.importData(backup, into: context, mode: .replace, defaults: defaults)
        XCTAssertEqual(try snapshot().map(\.id), before, "round trip keeps every ID")

        fillDays(0...35, steps: 8_000)
        await sync(at: time(0, 9))
        XCTAssertEqual(try values(.steps, daysAgo: 3), [8_000])
        XCTAssertEqual(try rows(.heartRate).count, 0)
    }

    // MARK: - Backups

    func testRestoredReadingsAreLeftAlone() async throws {
        insert(.steps, 4_321, at: time(3, 0))
        insert(.sleepDuration, 1, at: time(5, 0))
        for value in [7_000.0, 5_500] { insert(.steps, value, at: time(40, 0)) }
        try context.save()
        let backup = try ImportExportService.exportAllData(from: context)

        let destination = try AuraStorage.makeContainer(isStoredInMemoryOnly: true)
        try ImportExportService.importData(backup, into: destination.mainContext, defaults: defaults)
        container = destination
        fillDays(0...45, steps: 8_000)
        health.sleep("Watch", from: time(5, 23), to: time(4, 7))
        await sync(at: time(0, 9))

        XCTAssertEqual(try values(.steps, daysAgo: 3), [4_321])
        XCTAssertEqual(try values(.steps, daysAgo: 40), [5_500, 7_000])
        XCTAssertEqual(try values(.sleepDuration, daysAgo: 5), [1])
        XCTAssertEqual(try values(.steps, daysAgo: 4), [8_000], "days the backup lacks still fill in")
    }

    func testSleepIsNotMovedOntoARestoredDay() async throws {
        let restored = insert(.sleepDuration, 7, at: time(4, 0))
        RestoredReadings.save([restored.id], in: defaults)
        insert(.sleepDuration, 1, at: time(5, 0))
        health.sleep("Watch", from: time(5, 23), to: time(4, 7))
        await sync(at: time(0, 9))
        XCTAssertEqual(try values(.sleepDuration, daysAgo: 4), [7])
        XCTAssertEqual(try values(.sleepDuration, daysAgo: 5), [1])
    }

    func testMergingTheSameBackupKeepsImportedRowsUpToDate() async throws {
        health.add(.stepCount, 1_000, at: time(0, 8))
        await sync(at: time(0, 8.5))
        let backup = try ImportExportService.exportAllData(from: context)
        try ImportExportService.importData(backup, into: context, defaults: defaults)
        health.add(.stepCount, 7_000, at: time(0, 18))
        await sync(at: time(0, 20))
        XCTAssertEqual(try values(.steps, daysAgo: 0), [8_000])
    }

    func testMergingAnOlderBackupDoesNotUndoTheCleanUp() async throws {
        for value in [4_000.0, 5_500] { insert(.steps, value, at: time(40, 0)) }
        // Two sleep apps, added together, and split at midnight
        insert(.sleepDuration, 2, at: time(5, 0))
        insert(.sleepDuration, 14, at: time(4, 0))
        let typed = insert(.sleepDuration, 0.5, at: time(5, 0), source: .manual)
        let noted = insert(.steps, 3_000, at: time(40, 0), notes: "Left the phone at home")
        let alone = insert(.hrv, 48, at: time(50, 0))
        try context.save()
        let ids = Set([typed.id, noted.id, alone.id])
        let backup = try ImportExportService.exportAllData(from: context)

        fillDays(0...45, steps: 8_000)
        for source in ["Watch", "App"] { health.sleep(source, from: time(5, 23), to: time(4, 7)) }
        await sync(at: time(0, 9))
        let cleaned = try snapshot()
        XCTAssertEqual(try values(.sleepDuration, daysAgo: 4), [8])

        // Then the person deletes three rows and merges the backup to get them back
        try context.fetch(FetchDescriptor<Reading>()).filter { ids.contains($0.id) }.forEach(context.delete)
        let result = try ImportExportService.importData(backup, into: context, defaults: defaults)
        XCTAssertEqual(result.measurements, 3)
        XCTAssertEqual(try snapshot(), cleaned)
        await sync(at: time(0, 10))
        XCTAssertEqual(try snapshot(), cleaned)
        XCTAssertEqual(try ImportExportService.importData(backup, into: context, defaults: defaults).total, 0)
    }

    /// A clean-up made before Aura noted which sleep rows it moved.
    func testMergingSkipsSleepAlreadyCountedOnTheNextDay() throws {
        insert(.sleepDuration, 1, at: time(5, 0))
        insert(.sleepDuration, 7, at: time(4, 0))
        insert(.sleepDuration, 6.5, at: time(9, 0))
        insert(.sleepDuration, 7.5, at: time(8, 0))
        try context.save()
        let backup = try ImportExportService.exportAllData(from: context)

        container = try AuraStorage.makeContainer(isStoredInMemoryOnly: true)
        insert(.sleepDuration, 8, at: time(4, 0))
        insert(.sleepDuration, 7.5, at: time(8, 0))
        let result = try ImportExportService.importData(backup, into: context, defaults: defaults)
        XCTAssertEqual(result.measurements, 1)
        XCTAssertEqual(try values(.sleepDuration, daysAgo: 5), [])
        XCTAssertEqual(try values(.sleepDuration, daysAgo: 4), [8])
        XCTAssertEqual(try values(.sleepDuration, daysAgo: 9), [6.5], "a whole night of its own")
        XCTAssertEqual(try values(.sleepDuration, daysAgo: 8), [7.5])
    }

    func testMergingKeepsEveryBloodPressureReadingOnce() throws {
        insert(.bloodPressure, 118, 76, at: time(3, 8))
        insert(.bloodPressure, 131, 84, at: time(3, 18))
        try context.save()
        let backup = try ImportExportService.exportAllData(from: context)

        container = try AuraStorage.makeContainer(isStoredInMemoryOnly: true)
        insert(.bloodPressure, 131, 84, at: time(3, 18).addingTimeInterval(0.4))
        XCTAssertEqual(try ImportExportService.importData(backup, into: context, defaults: defaults).measurements, 1)
        XCTAssertEqual(try values(.bloodPressure, daysAgo: 3), [118, 131])
    }

    func testSampleVitalsDoNotKeepABackupOut() async throws {
        insert(.steps, 4_321, at: time(3, 0))
        try context.save()
        let backup = try ImportExportService.exportAllData(from: context)

        container = try AuraStorage.makeContainer(isStoredInMemoryOnly: true)
        SampleDataService.loadSampleData(into: context)
        XCTAssertEqual(try ImportExportService.importData(backup, into: context, defaults: defaults).measurements, 1)
        XCTAssertTrue(try values(.steps, daysAgo: 3).contains(4_321))
    }

    func testReplacingForgetsWhichSleepWasMoved() async throws {
        insert(.sleepDuration, 1, at: time(5, 0))
        insert(.sleepDuration, 7, at: time(4, 0))
        try context.save()
        let backup = try ImportExportService.exportAllData(from: context)
        health.sleep("Watch", from: time(5, 23), to: time(4, 7))
        await sync(at: time(0, 9))
        try ImportExportService.importData(backup, into: context, mode: .replace, defaults: defaults)
        XCTAssertEqual(try values(.sleepDuration, daysAgo: 5), [1])

        // The next day holds 7 hours again, so the evening isn't counted there
        try rows(.sleepDuration, daysAgo: 5).forEach(context.delete)
        try ImportExportService.importData(backup, into: context, defaults: defaults)
        XCTAssertEqual(try values(.sleepDuration, daysAgo: 5), [1])
    }

    func testFailedRestoreForgetsItsIDs() throws {
        insert(.steps, 4_321, at: time(3, 0))
        let backup = try ImportExportService.exportAllData(from: context)
        let destination = try AuraStorage.makeContainer(isStoredInMemoryOnly: true)
        XCTAssertThrowsError(try ImportExportService.importData(
            backup, into: destination.mainContext, defaults: defaults, commit: { _ in throw CancellationError() }
        ))
        XCTAssertTrue(RestoredReadings.ids(in: defaults).isEmpty)
    }

    // MARK: - Helpers

    /// A time on the day `daysAgo` days before today; hours may carry a fraction.
    private func time(_ daysAgo: Int, _ hour: Double) -> Date {
        let day = calendar.date(byAdding: .day, value: -daysAgo, to: calendar.startOfDay(for: Date()))!
        let minutes = Int((hour * 60).rounded())
        return calendar.date(bySettingHour: minutes / 60, minute: minutes % 60, second: 0, of: day)!
    }

    private func setTimeZone(_ identifier: String) throws {
        NSTimeZone.default = try XCTUnwrap(TimeZone(identifier: identifier))
        XCTAssertEqual(calendar.timeZone.identifier, identifier)
    }

    /// Days past the end of a month, or before its start, run on into the next one.
    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Double = 0) -> Date {
        let noon = calendar.date(from: DateComponents(year: year, month: month, day: day, hour: 12))!
        guard hour > 0 else { return calendar.startOfDay(for: noon) }
        let minutes = Int((hour * 60).rounded())
        return calendar.date(bySettingHour: minutes / 60, minute: minutes % 60, second: 0, of: noon)!
    }

    private func fillDays(_ days: ClosedRange<Int>, steps: Double) {
        for day in days { health.add(.stepCount, steps, at: time(day, 8)) }
    }

    @discardableResult
    private func sync(at now: Date) async -> HealthKitService {
        let service = HealthKitService(reader: health, defaults: defaults)
        service.hasRequestedAccess = true
        await service.syncData(into: context, now: now)
        return service
    }

    @discardableResult
    private func insert(
        _ metric: MetricType, _ value: Double, _ value2: Double? = nil, at timestamp: Date,
        source: MeasurementSource = .appleHealth, notes: String = ""
    ) -> Reading {
        let reading = Reading(timestamp: timestamp, metricType: metric, value: value, value2: value2, source: source, notes: notes)
        context.insert(reading)
        return reading
    }

    /// What the previous version's sample data wrote, untagged.
    private func addPreviousSampleVitals() {
        for day in 0..<90 {
            let minute = Double((day * 7) % 60) / 60
            let morning = time(day, 7 + minute)
            let evening = time(day, 21 + minute)
            if day % 2 == 0 { insert(.weight, 82 - Double(day) * 0.02 + 0.312_34, at: morning, source: .manual) }
            insert(.bloodPressure, 112.412_34 + Double(day % 13), 72.212_34, at: morning, source: .manual)
            insert(.heartRate, Double(55 + day % 18), at: morning)
            insert(.heartRate, Double(62 + day % 24), at: evening)
            insert(.sleepDuration, 5.51 + Double(day % 30) / 10, at: morning)
            insert(.steps, Double(4_000 + day * 100), at: evening)
            insert(.hrv, Double(25 + day % 60), at: morning)
            insert(.spo2, Double(95 + day % 5), at: morning)
            insert(.skinTemp, 36.25, at: morning)
            insert(.calories, Double(1_800 + day * 10), at: evening)
        }
    }

    private func rows(_ metric: MetricType, daysAgo: Int? = nil) throws -> [Reading] {
        try context.fetch(FetchDescriptor<Reading>()).filter {
            $0.metricType == metric && (daysAgo == nil || calendar.isDate($0.timestamp, inSameDayAs: time(daysAgo!, 12)))
        }
    }

    private func values(_ metric: MetricType, daysAgo: Int) throws -> [Double] {
        try rows(metric, daysAgo: daysAgo).map { ($0.value * 1_000).rounded() / 1_000 }.sorted()
    }

    private func values(_ metric: MetricType, on day: Date) throws -> [Double] {
        try rows(metric).filter { calendar.isDate($0.timestamp, inSameDayAs: day) }.map(\.value).sorted()
    }

    private struct Row: Equatable { let id: UUID; let timestamp: Date; let value: Double; let source: MeasurementSource }

    private func snapshot() throws -> [Row] {
        try context.fetch(FetchDescriptor<Reading>())
            .map { Row(id: $0.id, timestamp: $0.timestamp, value: $0.value, source: $0.source) }
            .sorted { $0.id.uuidString < $1.id.uuidString }
    }
}

/// Stands in for Apple Health: statistics merge sources, raw samples do not.
private final class FakeHealth: HealthReading {
    private struct Sample { let start: Date; let value: Double; let source: String }
    private var samples: [HKQuantityTypeIdentifier: [Sample]] = [:]
    private var asleep: [DateInterval] = []
    var failure: Error?
    /// Set when the person shares only part of their history.
    var sharedFrom: Date?
    /// The start of every quantity read.
    private(set) var reads: [Date] = []

    func earliestReadableDates(for types: Set<HKObjectType>) async throws -> [HKObjectType: Date] {
        guard let sharedFrom else { return [:] }
        return Dictionary(uniqueKeysWithValues: types.map { ($0, sharedFrom) })
    }

    func add(_ type: HKQuantityTypeIdentifier, _ value: Double, at start: Date, source: String = "Watch") {
        samples[type, default: []].append(Sample(start: start, value: value, source: source))
    }

    func addBloodPressure(_ systolic: Double, _ diastolic: Double, at start: Date) {
        add(.bloodPressureSystolic, systolic, at: start)
        add(.bloodPressureDiastolic, diastolic, at: start)
    }

    func sleep(_ source: String, from start: Date, to end: Date) {
        asleep.append(DateInterval(start: start, end: end))
    }

    private func matching(_ type: HKQuantityTypeIdentifier, _ start: Date, _ end: Date) throws -> [Sample] {
        if let failure { throw failure }
        reads.append(start)
        return (samples[type] ?? []).filter { $0.start >= max(start, sharedFrom ?? start) && $0.start < end }
    }

    func dailyTotals(of type: HKQuantityTypeIdentifier, unit: HKUnit, from start: Date, to end: Date) async throws -> [HealthSample] {
        let days = Dictionary(grouping: try matching(type, start, end)) { Calendar.current.startOfDay(for: $0.start) }
        return days.map { day, samples in
            let bySource = Dictionary(grouping: samples, by: \.source).values.map { $0.reduce(0) { $0 + $1.value } }
            return HealthSample(start: day, value: bySource.max() ?? 0)
        }
    }

    func samples(of type: HKQuantityTypeIdentifier, unit: HKUnit, from start: Date, to end: Date) async throws -> [HealthSample] {
        try matching(type, start, end).map { HealthSample(start: $0.start, value: $0.value) }
    }

    func latestSample(of type: HKQuantityTypeIdentifier, unit: HKUnit, from start: Date, to end: Date) async throws -> HealthSample? {
        try matching(type, start, end).max { $0.start < $1.start }.map { HealthSample(start: $0.start, value: $0.value) }
    }

    func asleepIntervals(from start: Date, to end: Date) async throws -> [DateInterval] {
        if let failure { throw failure }
        return asleep.filter { $0.end > start && $0.start < end && $0.start >= sharedFrom ?? .distantPast }
    }
}
