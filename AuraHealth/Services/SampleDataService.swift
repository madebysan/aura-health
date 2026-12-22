import Foundation
import SwiftData

/// Generates realistic sample health data. Ships in release builds: onboarding
/// offers it, and the App Review notes point reviewers to it.
struct SampleDataService {

    /// Fills each empty area with examples. Each category is checked on its
    /// own, so vitals already synced from Apple Health don't stop habits, labs
    /// and the rest from loading, and nothing is duplicated on a second tap.
    static func loadSampleData(into context: ModelContext) {
        func isEmpty<T: PersistentModel>(_ type: T.Type) -> Bool {
            ((try? context.fetchCount(FetchDescriptor<T>())) ?? 0) == 0
        }

        // Skip sample vitals when real ones exist, to avoid mixing them with Apple Health data
        if isEmpty(Measurement.self) { loadMeasurements(into: context) }
        if isEmpty(Medication.self) { loadMedications(into: context) }
        if isEmpty(Habit.self) { loadHabits(into: context) }
        if isEmpty(Biomarker.self) { loadBiomarkers(into: context) }
        if isEmpty(Condition.self) { loadConditions(into: context) }
        if isEmpty(DietPlan.self) { loadDietPlans(into: context) }
        if isEmpty(MetricRange.self) { loadMetricRanges(into: context) }
        if isEmpty(Conversation.self) { loadConversations(into: context) }

        try? context.save()
    }

    // MARK: - Conversations (example chat threads)

    private static func loadConversations(into context: ModelContext) {
        let cal = Calendar.current
        let threads: [(title: String, hoursAgo: Int, messages: [(ChatRole, String)])] = [
            ("What changed in my labs since April?", 3, [
                (.user, "What changed in my labs since April?"),
                (.assistant, "Comparing your three sessions (April, July and October), most markers moved toward their reference ranges. LDL went from 138 to 118 to 102 mg/dL, now just above the under-100 range. HbA1c went from 5.9% to 5.4%, and vitamin D rose from 22 to 48 ng/mL, back inside its range. CRP dropped from 4.2 to 1.5 mg/L.\n\nThis is educational context, not a diagnosis. If you'd like, I can list questions to bring to your clinician about LDL."),
                (.user, "Yes, what should I ask about LDL?"),
                (.assistant, "A few questions people often bring: how this result fits your overall cardiovascular risk, whether a repeat test or other markers such as ApoB would help, and whether diet, activity or medication changes are worth discussing. Your clinician can weigh these against your full history."),
            ]),
            ("How has my sleep been this week?", 26, [
                (.user, "How has my sleep been this week?"),
                (.assistant, "Over the last 7 nights you slept a little over 7 hours on most nights, with a couple of shorter nights. Your HRV followed the same pattern, dipping after the short nights and recovering after longer ones."),
                (.user, "Did my habits make a difference?"),
                (.assistant, "I can compare nights after you logged habits like Read 30 min or No Alcohol with nights you didn't. A week is too short to say much, so after a few more weeks of logging the comparison will be more useful. Any pattern would be a correlation in your own data, not proof of cause."),
            ]),
            ("Log my weight", 74, [
                (.user, "Log my weight at 82.4 kg"),
                (.assistant, "Done. I added 82.4 kg for today. That's 0.3 kg above your previous entry and within your usual range over the last month."),
            ]),
        ]

        for thread in threads {
            let conversation = Conversation(title: thread.title)
            let start = cal.date(byAdding: .hour, value: -thread.hoursAgo, to: Date()) ?? Date()
            conversation.messages = thread.messages.enumerated().map { index, message in
                ChatMessage(role: message.0, content: message.1, timestamp: start.addingTimeInterval(Double(index) * 40))
            }
            conversation.createdAt = start
            conversation.updatedAt = start.addingTimeInterval(Double(thread.messages.count) * 40)
            context.insert(conversation)
        }
    }

    // MARK: - Measurements (90 days of vitals)

    private static func loadMeasurements(into context: ModelContext) {
        let cal = Calendar.current

        func insert(_ measurement: Measurement) {
            measurement.id = RecordTag.sample.newID()
            context.insert(measurement)
        }

        for dayOffset in 0..<90 {
            guard let date = cal.date(byAdding: .day, value: -dayOffset, to: Date()) else { continue }
            let morning = cal.date(bySettingHour: 7, minute: Int.random(in: 0...59), second: 0, of: date)!
            let evening = cal.date(bySettingHour: 21, minute: Int.random(in: 0...59), second: 0, of: date)!

            // Weight — daily, slight downward trend with noise
            if dayOffset % 2 == 0 {
                let base = 82.0 - Double(dayOffset) * 0.02
                insert(Measurement(timestamp: morning, metricType: .weight, value: base + Double.random(in: -0.5...0.5), source: .manual))
            }

            // Blood Pressure — daily
            let sysBasis = 118.0 + Double.random(in: -8...8)
            let diaBasis = 76.0 + Double.random(in: -5...5)
            insert(Measurement(timestamp: morning, metricType: .bloodPressure, value: sysBasis, value2: diaBasis, source: .manual))

            // Heart Rate — twice daily
            insert(Measurement(timestamp: morning, metricType: .heartRate, value: Double(Int.random(in: 55...72)), source: .appleHealth))
            insert(Measurement(timestamp: evening, metricType: .heartRate, value: Double(Int.random(in: 62...85)), source: .appleHealth))

            // Sleep Duration — daily
            insert(Measurement(timestamp: morning, metricType: .sleepDuration, value: Double.random(in: 5.5...9.0), source: .appleHealth))

            // Steps — daily
            insert(Measurement(timestamp: evening, metricType: .steps, value: Double(Int.random(in: 4000...14000)), source: .appleHealth))

            // HRV — daily
            insert(Measurement(timestamp: morning, metricType: .hrv, value: Double(Int.random(in: 25...85)), source: .appleHealth))

            // No Sleep Score, Recovery or Strain: nothing in the release build provides them.

            // SpO2 — daily
            insert(Measurement(timestamp: morning, metricType: .spo2, value: Double(Int.random(in: 95...99)), source: .appleHealth))

            // Skin Temp — daily
            insert(Measurement(timestamp: morning, metricType: .skinTemp, value: Double.random(in: 36.2...37.1), source: .appleHealth))

            // Calories — daily
            insert(Measurement(timestamp: evening, metricType: .calories, value: Double(Int.random(in: 1800...2800)), source: .appleHealth))
        }
    }

    // MARK: - Removing sample vitals

    /// Clears sample vitals once real Apple Health readings arrive.
    static func removeSampleVitals(from context: ModelContext) throws {
        let rows = try context.fetch(FetchDescriptor<Measurement>())
        let tagged = rows.filter { RecordTag.sample.marks($0.id) }
        (tagged + untaggedSampleVitals(in: rows)).forEach(context.delete)
    }

    /// Sample vitals added before they were tagged. Every sample day has a
    /// generated blood pressure and the overnight readings at one exact minute,
    /// then evening readings about 14 hours later. Nothing else writes that
    /// pattern, and rows that don't fit it are left alone. With many such days
    /// proven, a sample morning and evening count without the blood pressure,
    /// which the person may have deleted.
    static func untaggedSampleVitals(in rows: [Measurement]) -> [Measurement] {
        let candidates = rows.filter {
            $0.notes.isEmpty && !RecordTag.sample.marks($0.id) && !RecordTag.healthImport.marks($0.id)
                && $0.timestamp.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 60) == 0
        }
        let byMinute = Dictionary(grouping: candidates, by: \.timestamp)
        let overnight = byMinute.mapValues { $0.filter(fitsSampleMorning) }.filter { _, rows in
            Set(rows.filter { $0.source != .manual }.map(\.metricType)).count >= 3
        }
        let late = byMinute.mapValues { $0.filter(fitsSampleEvening) }.filter { _, rows in
            rows.contains { $0.metricType == .calories } && Set(rows.map(\.metricType)).count >= 2
        }
        func isSameDay(_ morning: Date, _ evening: Date) -> Bool {
            (13 * 3600...15 * 3600).contains(evening.timeIntervalSince(morning))
        }
        // The evening is required: a blood pressure logged for a date is stored at
        // midnight, right beside the real readings an earlier version imported.
        let paired = overnight.filter { morning, _ in late.keys.contains { isSameDay(morning, $0) } }
        let complete = paired.filter { _, rows in rows.contains { $0.metricType == .bloodPressure } }
        let mornings = complete.count < 10 ? complete : paired.filter { morning, _ in
            complete[morning] != nil || Calendar.current.component(.hour, from: morning) == 7
        }
        let evenings = late.filter { time, _ in mornings.keys.contains { isSameDay($0, time) } }
        return mornings.values.flatMap { $0 } + evenings.values.flatMap { $0 }
    }

    private static func fitsSampleMorning(_ row: Measurement) -> Bool {
        if row.source == .manual {
            // Generated values have long fractions. One with two decimals or fewer was typed.
            let hundredths = row.value * 100
            guard abs(hundredths - hundredths.rounded()) > 1e-6 else { return false }
            return switch row.metricType {
            case .weight: (79.5...82.5).contains(row.value)
            case .bloodPressure: (110...126).contains(row.value) && (71...81).contains(row.value2 ?? 0)
            default: false
            }
        }
        // Before October 2026 the overnight samples were labelled WHOOP.
        guard row.source == .appleHealth || row.source == .whoop else { return false }
        return switch row.metricType {
        case .heartRate: isWhole(row.value, in: 55...72)
        case .sleepDuration: (5.5...9.0).contains(row.value)
        case .hrv: isWhole(row.value, in: 25...85)
        case .spo2: isWhole(row.value, in: 95...99)
        case .skinTemp: (36.2...37.1).contains(row.value)
        case .sleepScore: isWhole(row.value, in: 65...98)
        case .recovery: isWhole(row.value, in: 30...99)
        default: false
        }
    }

    private static func fitsSampleEvening(_ row: Measurement) -> Bool {
        guard row.source == .appleHealth || row.source == .whoop else { return false }
        return switch row.metricType {
        case .heartRate: isWhole(row.value, in: 62...85)
        case .steps: isWhole(row.value, in: 4000...14000)
        case .calories: isWhole(row.value, in: 1800...2800)
        case .strain: (4.0...18.0).contains(row.value)
        default: false
        }
    }

    private static func isWhole(_ value: Double, in range: ClosedRange<Double>) -> Bool {
        value == value.rounded() && range.contains(value)
    }

    // MARK: - Medications

    private static func loadMedications(into context: ModelContext) {
        let cal = Calendar.current
        let threeMonthsAgo = cal.date(byAdding: .month, value: -3, to: Date())!

        let meds: [(String, String, MedicationType, MedicationTiming, MedicationFrequency, String)] = [
            ("Vitamin D3", "5000 IU", .supplement, .amFasted, .daily, "Deficiency"),
            ("Omega-3 Fish Oil", "2000 mg", .supplement, .withFood, .daily, "Heart health"),
            ("Magnesium Glycinate", "400 mg", .supplement, .bedtime, .daily, "Sleep / recovery"),
            ("Metformin", "500 mg", .rx, .withFood, .twiceDaily, "Glucose management"),
            ("Ashwagandha", "600 mg", .supplement, .amFasted, .daily, "Stress / cortisol"),
            ("Ibuprofen", "200 mg", .otc, .anyTime, .asNeeded, "Pain relief"),
        ]

        for (name, dosage, type, timing, freq, condition) in meds {
            let med = Medication(
                name: name, dosage: dosage, frequency: freq,
                condition: condition, type: type, timing: timing,
                startDate: threeMonthsAgo
            )
            context.insert(med)

            // Generate logs for the last 90 days
            if freq != .asNeeded {
                for dayOffset in 0..<90 {
                    guard let date = cal.date(byAdding: .day, value: -dayOffset, to: Date()) else { continue }
                    let taken = Double.random(in: 0...1) < 0.85 // 85% adherence
                    let log = MedicationLog(date: date, medication: med, taken: taken, dosage: dosage)
                    context.insert(log)
                }
            }
        }
    }

    // MARK: - Habits

    private static func loadHabits(into context: ModelContext) {
        let cal = Calendar.current

        let habits: [(String, HabitCategory, TrackingType, String, GridSection)] = [
            ("Meditation", .lifestyle, .boolean, "", .morning),
            ("Cold Shower", .therapy, .boolean, "", .morning),
            ("Read 30 min", .lifestyle, .boolean, "", .evening),
            ("Water Intake", .lifestyle, .quantity, "glasses", .morning),
            ("Stretching", .exercise, .boolean, "", .morning),
            ("No Alcohol", .diet, .boolean, "", .evening),
            ("Journaling", .lifestyle, .boolean, "", .evening),
            ("Walk 10k Steps", .exercise, .boolean, "", .afternoon),
        ]

        for (name, category, trackingType, unit, section) in habits {
            let habit = Habit(
                name: name, category: category, trackingType: trackingType,
                unit: unit, gridSection: section
            )
            context.insert(habit)

            // Generate logs for 90 days
            for dayOffset in 0..<90 {
                guard let date = cal.date(byAdding: .day, value: -dayOffset, to: Date()) else { continue }
                let done = Double.random(in: 0...1) < 0.7 // 70% completion rate
                let quantity: Double? = trackingType == .quantity ? Double(Int.random(in: 4...10)) : nil
                let log = HabitLog(date: date, habit: habit, done: done, quantity: quantity, unit: unit)
                context.insert(log)
            }
        }
    }

    // MARK: - Biomarkers (3 test dates)

    private static func loadBiomarkers(into context: ModelContext) {
        let cal = Calendar.current
        let testDates = [
            cal.date(byAdding: .month, value: -6, to: Date())!,
            cal.date(byAdding: .month, value: -3, to: Date())!,
            Date()
        ]

        let markers: [(String, String, Double, Double, [Double])] = [
            // (name, unit, refMin, refMax, [values per test date])
            ("Total Cholesterol", "mg/dL", 125, 200, [215, 198, 188]),
            ("LDL Cholesterol", "mg/dL", 0, 100, [138, 118, 102]),
            ("HDL Cholesterol", "mg/dL", 40, 60, [42, 48, 55]),
            ("Triglycerides", "mg/dL", 0, 150, [165, 142, 128]),
            ("Fasting Glucose", "mg/dL", 70, 100, [108, 98, 92]),
            ("HbA1c", "%", 4.0, 5.7, [5.9, 5.6, 5.4]),
            ("TSH", "mIU/L", 0.4, 4.0, [2.1, 1.8, 2.0]),
            ("Free T4", "ng/dL", 0.8, 1.8, [1.2, 1.3, 1.2]),
            ("Vitamin D", "ng/mL", 30, 100, [22, 35, 48]),
            ("Ferritin", "ng/mL", 30, 400, [45, 68, 82]),
            ("CRP", "mg/L", 0, 3.0, [4.2, 2.8, 1.5]),
            ("ALT", "U/L", 7, 56, [32, 28, 25]),
            ("AST", "U/L", 10, 40, [28, 24, 22]),
            ("Creatinine", "mg/dL", 0.7, 1.3, [1.0, 0.9, 1.0]),
            ("eGFR", "mL/min", 90, 120, [95, 98, 102]),
            ("Testosterone", "ng/dL", 300, 1000, [380, 450, 520]),
        ]

        for (name, unit, refMin, refMax, values) in markers {
            for (i, testDate) in testDates.enumerated() {
                context.insert(Biomarker(
                    testDate: testDate, marker: name, value: values[i],
                    unit: unit, refMin: refMin, refMax: refMax,
                    lab: "Quest Diagnostics"
                ))
            }
        }
    }

    // MARK: - Conditions

    private static func loadConditions(into context: ModelContext) {
        let cal = Calendar.current
        let meds = (try? context.fetch(FetchDescriptor<Medication>())) ?? []
        let habits = (try? context.fetch(FetchDescriptor<Habit>())) ?? []
        func med(_ name: String) -> [Medication] { meds.filter { $0.name == name } }
        func habit(_ name: String) -> [Habit] { habits.filter { $0.name == name } }

        let prediabetes = Condition(name: "Pre-diabetes", status: .managed,
            diagnosedDate: cal.date(byAdding: .year, value: -1, to: Date()), notes: "Managing with Metformin + diet")
        prediabetes.trackedMarkers = ["HbA1c", "Fasting Glucose"]
        prediabetes.trackedMetrics = [MetricType.weight.rawValue]

        let vitaminD = Condition(name: "Vitamin D Deficiency", status: .managed,
            diagnosedDate: cal.date(byAdding: .month, value: -6, to: Date()), notes: "Supplementing 5000 IU daily")
        vitaminD.trackedMarkers = ["Vitamin D"]

        let cholesterol = Condition(name: "Mild Hypercholesterolemia", status: .active,
            diagnosedDate: cal.date(byAdding: .month, value: -6, to: Date()), notes: "Diet-controlled, monitoring")
        cholesterol.trackedMarkers = ["LDL Cholesterol", "HDL Cholesterol", "Triglycerides"]

        for condition in [prediabetes, vitaminD, cholesterol] { context.insert(condition) }
        prediabetes.medications = med("Metformin")
        prediabetes.habits = habit("Walk 10k Steps") + habit("No Alcohol")
        vitaminD.medications = med("Vitamin D3")
        cholesterol.medications = med("Omega-3 Fish Oil")
        cholesterol.habits = habit("Walk 10k Steps")
    }

    // MARK: - Diet Plans

    private static func loadDietPlans(into context: ModelContext) {
        let cal = Calendar.current
        context.insert(DietPlan(
            name: "Mediterranean Diet",
            dietType: "Mediterranean",
            startDate: cal.date(byAdding: .month, value: -2, to: Date()),
            allowedFoods: ["Olive oil", "Fish", "Vegetables", "Whole grains", "Nuts", "Legumes", "Fruits"],
            avoidFoods: ["Processed foods", "Refined sugar", "Red meat", "Butter"],
            foodCategories: ["Proteins", "Vegetables", "Healthy Fats", "Whole Grains"],
            notes: "Focus on anti-inflammatory foods"
        ))
    }

    // MARK: - Metric Ranges (personal targets)

    private static func loadMetricRanges(into context: ModelContext) {
        context.insert(MetricRange(metricType: .weight, low: 78, high: 83))
        context.insert(MetricRange(metricType: .heartRate, low: 55, high: 75))
        context.insert(MetricRange(metricType: .sleepScore, low: 80, high: 100))
        context.insert(MetricRange(metricType: .hrv, low: 40, high: 90))
        context.insert(MetricRange(metricType: .recovery, low: 60, high: 100))
        context.insert(MetricRange(metricType: .steps, low: 8000, high: 15000))
    }
}
