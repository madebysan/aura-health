import XCTest
import SwiftData
@testable import AuraHealth

@MainActor
final class LabResultTests: XCTestCase {
    private var container: ModelContainer!
    private var context: ModelContext { container.mainContext }

    override func setUp() async throws {
        container = try AuraStorage.makeContainer(isStoredInMemoryOnly: true)
    }

    // MARK: - Deleting one result

    func testDeletingHDLKeepsNonHDL() async throws {
        try add(("HDL Cholesterol", 55), ("Non-HDL Cholesterol", 130), ("LDL Cholesterol", 100))
        let reply = await run("delete_biomarker", ["marker": "hdl cholesterol", "date": "2026-12-01"])
        XCTAssertEqual(try markers(), ["LDL Cholesterol", "Non-HDL Cholesterol"])
        XCTAssertTrue(reply.hasPrefix("Deleted: HDL Cholesterol"), reply)
    }

    func testPartialNameDeletesNothingAndListsMatches() async throws {
        try add(("Total Cholesterol", 190), ("LDL Cholesterol", 100), ("HDL Cholesterol", 55))
        let reply = await run("delete_biomarker", ["marker": "Cholesterol", "date": "2026-12-01"])
        XCTAssertEqual(try markers().count, 3)
        for name in ["Total Cholesterol", "LDL Cholesterol", "HDL Cholesterol"] {
            XCTAssertTrue(reply.contains(name), reply)
        }
    }

    func testNameOfAMissingResultDoesNotDeleteASimilarOne() async throws {
        try add(("Non-HDL Cholesterol", 130), ("MCHC", 33))
        _ = await run("delete_biomarker", ["marker": "HDL Cholesterol", "date": "2026-12-01"])
        _ = await run("delete_biomarker", ["marker": "MCH", "date": "2026-12-01", "value": 33.0])
        XCTAssertEqual(try markers(), ["MCHC", "Non-HDL Cholesterol"])
    }

    func testAliasStillDeletes() async throws {
        try add(("LDL Cholesterol", 100), ("HDL Cholesterol", 55))
        _ = await run("delete_biomarker", ["marker": "LDL", "date": "2026-12-01"])
        XCTAssertEqual(try markers(), ["HDL Cholesterol"])
    }

    /// Aura's add tool turns "T4" into "Free T4", but a typed "T4" can be another test.
    func testDeletingFreeT4KeepsAResultStoredAsT4() async throws {
        try add(("T4", 7.2), ("CRP", 3))
        let reply = await run("delete_biomarker", ["marker": "Free T4", "date": "2026-12-01"])
        XCTAssertTrue(reply.contains("T4: 7.2"), reply)
        _ = await run("delete_biomarker", ["marker": "hs-CRP", "date": "2026-12-01"])
        XCTAssertEqual(try markers(), ["CRP", "T4"])
        _ = await run("delete_biomarker", ["marker": "T4", "date": "2026-12-01"])
        XCTAssertEqual(try markers(), ["CRP"])
    }

    func testTwoResultsWithTheSameNameNeedAValue() async throws {
        try add(("TSH", 2.1), ("TSH", 3.4), ("TSH", 3.4))
        let reply = await run("delete_biomarker", ["marker": "TSH", "date": "2026-12-01"])
        XCTAssertTrue(reply.contains("2.1") && reply.contains("3.4"), reply)
        _ = await run("delete_biomarker", ["marker": "TSH", "date": "2026-12-01", "value": 3.4])
        XCTAssertEqual(try markers().count, 3, "two identical results are still ambiguous")
        _ = await run("delete_biomarker", ["marker": "TSH", "date": "2026-12-01", "value": 2.1])
        XCTAssertEqual(try markers().count, 2)
    }

    // MARK: - Built-in ranges and units

    func testBuiltInRangeNeedsAMatchingUnit() async throws {
        let ldl = await run("add_biomarker", ["marker": "LDL", "value": 4.9, "unit": "mmol/L"])
        let glucose = await run("add_biomarker", ["marker": "Glucose", "value": 5.0, "unit": "mmol/L"])
        XCTAssertTrue(ldl.contains("No range"), ldl)
        XCTAssertTrue(glucose.contains("No range"), glucose)
        for result in try context.fetch(FetchDescriptor<Biomarker>()) {
            XCTAssertNil(result.refMin)
            XCTAssertNil(result.refMax)
        }
    }

    func testBuiltInRangeStillFillsInForTheSameUnit() async throws {
        _ = await run("add_biomarker", ["marker": "LDL", "value": 130.0, "unit": "MG/DL"])
        let ldl = try XCTUnwrap(context.fetch(FetchDescriptor<Biomarker>()).first)
        XCTAssertEqual(ldl.refMax, 100)
        XCTAssertEqual(ldl.statusLabel, "Above range")
    }

    func testOneLabLimitIsNotMixedWithABuiltInOne() async throws {
        _ = await run("add_biomarker", ["marker": "HDL", "value": 45.0, "unit": "mg/dL", "refMin": 35.0])
        let hdl = try XCTUnwrap(context.fetch(FetchDescriptor<Biomarker>()).first)
        XCTAssertEqual(hdl.refMin, 35)
        XCTAssertNil(hdl.refMax)
    }

    func testUnitSpellings() {
        for (first, second) in [
            ("10^3/\u{00B5}L", "x10E3/uL"), ("K/uL", "x10E3/uL"), ("10^9/L", "x10E3/uL"), ("Million/uL", "x10E6/uL"),
            ("\u{03BC}IU/mL", "uIU/mL"), ("mU/L", "mIU/L"), ("IU/L", "U/L"), ("mcg/dL", "ug/dL"), ("mEq/L", "mmol/L"),
            ("% of total Hgb", "%"), ("mL/min/1.73 m\u{00B2}", "mL/min/1.73m2"), ("mg/dl", "mg/dL"),
            ("mg/dL (calc)", "mg/dL"), ("g/dL (calc)", "g/dL"), ("% (calc)", "%"),
            ("K/mcL", "x10E3/uL"), ("Thousand/mcL", "x10E3/uL"), ("x10(3)/mcL", "x10E3/uL"), ("10^3/mcL", "x10E3/uL"),
            ("K/cumm", "x10E3/uL"), ("K/cu mm", "x10E3/uL"), ("10^3/mm^3", "x10E3/uL"), ("THOU/uL", "x10E3/uL"),
            ("M/mcL", "x10E6/uL"), ("Million/mcL", "x10E6/uL"), ("mcIU/mL", "mIU/L"), ("mcU/mL", "uIU/mL"), ("mU/mL", "IU/L"),
            ("units/L", "U/L"), ("unit/L", "U/L"), ("TH/uL", "x10E3/uL"), ("10x3/uL", "x10E3/uL"), ("MIL/uL", "x10E6/uL"), ("10x6/uL", "x10E6/uL"),
            ("10\u{00B3}/\u{00B5}L", "x10E3/uL"), ("x10\u{2079}/L", "x10E3/uL"), ("10\u{2076}/\u{03BC}L", "x10E6/uL"), ("K/mm\u{00B3}", "x10E3/uL"),
            ("G/L", "x10E3/uL"), ("T/L", "x10E6/uL"),
        ] {
            XCTAssertTrue(BiomarkerReference.isSameUnit(first, second), "\(first) and \(second)")
        }
        for (first, second) in [("mmol/L", "mg/dL"), ("mmol/mol", "%"), ("nmol/L", "ng/mL"), ("g/L", "g/dL"), ("cells/mcL", "x10E3/uL"),
                                ("ukat/L", "U/L"), ("L/L", "%"), ("", "mg/dL"), ("", ""),
                                ("G/L", "g/dL"), ("G/L", "x10E6/uL"), ("T/L", "x10E3/uL")] {
            XCTAssertFalse(BiomarkerReference.isSameUnit(first, second), "\(first) and \(second)")
        }
    }

    /// The offline importer stamped its own unit on every value.
    func testLocalParserKeepsThePrintedUnit() throws {
        let ldl = try XCTUnwrap(parse("LDL Cholesterol 4.9 mmol/L")["LDL Cholesterol"])
        XCTAssertEqual(ldl.unit, "mmol/L")
        XCTAssertNil(ldl.refMin)
        XCTAssertNil(ldl.refMax)

        let results = try parse("""
        Triglycerides 1.2 mmol/L 0.5-1.7
        HDL Cholesterol 55 mg/dL
        Platelets 250 10^3/uL
        TSH 2.1
        """)
        XCTAssertEqual(results["Triglycerides"]?.unit, "mmol/L")
        XCTAssertEqual(results["Triglycerides"]?.refMax, 1.7)
        XCTAssertEqual(results["HDL Cholesterol"]?.refMin, 40)
        XCTAssertEqual(results["Platelets"]?.unit, "x10E3/uL")
        XCTAssertEqual(results["Platelets"]?.refMax, 450)
        XCTAssertEqual(results["TSH"]?.refMax, 4.5)
    }

    func testLocalParserFindsAUnitPrintedAboveTheValue() throws {
        for report in ["LDL Cholesterol (mmol/L)\n4.9", "LDL Cholesterol\nmmol/L\n4.9", "LDL Cholesterol\n4.9\nmmol/L"] {
            let ldl = try XCTUnwrap(parse(report)["LDL Cholesterol"], report)
            XCTAssertEqual(ldl.value, 4.9, report)
            XCTAssertEqual(ldl.unit, "mmol/L", report)
            XCTAssertNil(ldl.refMax, report)
        }
        let ldl = try XCTUnwrap(parse("LDL Cholesterol (mg/dL)\n130")["LDL Cholesterol"])
        XCTAssertEqual(ldl.refMax, 100)
    }

    func testLocalParserKeepsUnitsItDoesNotKnow() throws {
        for (report, marker, unit) in [
            ("WBC 5400 cells/uL", "WBC", "cells/uL"), ("WBC 5400 /uL", "WBC", "/uL"), ("ALT 0.5 ukat/L", "ALT", "ukat/L"),
            ("Hematocrit 0.45 L/L", "Hematocrit", "L/L"), ("MCH 1.9 fmol", "MCH", "fmol"),
        ] {
            let result = try XCTUnwrap(parse(report)[marker], report)
            XCTAssertEqual(result.unit, unit)
            XCTAssertNil(result.refMin, report)
            XCTAssertNil(result.refMax, report)
        }
        // Flags, names with a slash and other spellings of Aura's own unit
        for (report, marker, unit) in [
            ("WBC 3.2 L", "WBC", "x10E3/uL"), ("WBC 5.4 x10(3)/mcL", "WBC", "x10E3/uL"), ("AST/SGOT 25 N/A", "AST", "U/L"),
            ("Globulin 2.5 g/dL (calc)", "Globulin", "g/dL"), ("Hematocrit 45 % H", "Hematocrit", "%"), ("MCV 88 fL", "MCV", "fL"),
            ("eGFR 95 mL/min/1.73 m2", "eGFR", "mL/min/1.73m2"), ("Platelets 250 K/cumm", "Platelets", "x10E3/uL"),
        ] {
            let result = try XCTUnwrap(parse(report)[marker], report)
            XCTAssertEqual(result.unit, unit)
            XCTAssertNotNil(result.refMax, report)
        }
    }

    func testLocalParserTakesOnlyAUnitThatBelongsToTheValue() throws {
        for (report, marker, unit, refMin, refMax) in [
            // Another test on the next line
            ("LDL Cholesterol 190\nHDL Cholesterol 55 mg/dL", "LDL Cholesterol", "mg/dL", 0, 100),
            ("TSH 9.8\nGlucose 95 mg/dL", "TSH", "mIU/L", 0.4, 4.5),
            ("LDL Cholesterol 190\nLipoprotein (a) 75 nmol/L", "LDL Cholesterol", "mg/dL", 0, 100),
            // A range before the unit, or stuck to it
            ("Hemoglobin\n15.1\n13.2-17.1 g/dL", "Hemoglobin", "g/dL", 13.2, 17.1),
            ("Hemoglobin | 15.1 | 13.2-17.1 g/dL", "Hemoglobin", "g/dL", 13.2, 17.1),
            ("Hemoglobin|15.1|g/dL", "Hemoglobin", "g/dL", 13, 17.7),
            ("LDL Cholesterol\n190\nReference Range: <100 mg/dL", "LDL Cholesterol", "mg/dL", 0, 100),
            ("Glucose 95 65-99mg/dL", "Glucose", "mg/dL", 65, 99),
            ("LDL Cholesterol 95 <100mg/dL", "LDL Cholesterol", "mg/dL", 0, 100),
            ("WBC 5.4 3.8-10.8x10E3/uL", "WBC", "x10E3/uL", 3.8, 10.8),
            ("Glucose\n5.0\n3.9 - 5.5 mmol/L", "Glucose", "mmol/L", 3.9, 5.5),
            ("Ferritin 90\n% Saturation 30", "Ferritin", "ng/mL", 38, 380),
            ("Hematocrit 45\n% 38-50 H", "Hematocrit", "%", 38, 50),
            // A label before the range on the next line
            ("Glucose 5.4\nRef: 3.9-5.5 mmol/L", "Glucose", "mmol/L", 3.9, 5.5),
            ("Creatinine\n80\nRef. Range 60-110 umol/L", "Creatinine", "umol/L", 60, 110),
            ("Glucose 5.4\nNormal range: 3.9-5.5 mmol/L", "Glucose", "mmol/L", 3.9, 5.5),
            // Another test on the same line
            ("Creatinine 0.9 eGFR >60 mL/min/1.73m2", "Creatinine", "mg/dL", 0.6, 1.27),
            ("LDL Cholesterol 190 | HDL Cholesterol 1.2 mmol/L", "LDL Cholesterol", "mg/dL", 0, 100),
            ("Creatinine 80 umol/L 60-110 eGFR >60 mL/min/1.73m2", "Creatinine", "umol/L", 60, 110),
        ] as [(String, String, String, Double, Double)] {
            let result = try XCTUnwrap(parse(report)[marker], report)
            XCTAssertEqual(result.unit, unit, report)
            XCTAssertEqual(result.refMin, refMin, report)
            XCTAssertEqual(result.refMax, refMax, report)
        }
        let glucose = try XCTUnwrap(parse("Glucose 5.4 fasting mmol/L")["Glucose"])
        XCTAssertEqual(glucose.unit, "mmol/L", "\"AST\" inside a word is not a test name")
    }

    func testLocalParserReadsOtherSpellingsOfAurasUnits() throws {
        for (report, marker) in [
            ("AST 25 units/L", "AST"), ("ALT 25 unit/L", "ALT"), ("WBC 5.4 TH/uL", "WBC"), ("WBC 5.4 G/L", "WBC"),
            ("RBC 4.8 MIL/uL", "RBC"), ("RBC 4.8 T/L", "RBC"), ("Platelets 250 10x3/uL", "Platelets"),
        ] {
            XCTAssertNotNil(try XCTUnwrap(parse(report)[marker], report).refMax, report)
        }
        let hemoglobin = try XCTUnwrap(parse("Hemoglobin 151 G/L")["Hemoglobin"])
        XCTAssertEqual(hemoglobin.unit, "G/L")
        XCTAssertNil(hemoglobin.refMax, "grams per litre, not a cell count")
    }

    // MARK: - Helpers

    private func add(_ results: (String, Double)...) throws {
        let date = try XCTUnwrap(Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 1, hour: 12)))
        for (marker, value) in results {
            context.insert(Biomarker(testDate: date, marker: marker, value: value, unit: "mg/dL"))
        }
        try context.save()
    }

    private func markers() throws -> [String] {
        try context.fetch(FetchDescriptor<Biomarker>()).map(\.marker).sorted()
    }

    private func run(_ tool: String, _ input: [String: Any]) async -> String {
        let service = AIService()
        let task = Task { await service.executeTool(name: tool, input: input, context: context) }
        while service.pendingToolApproval == nil { await Task.yield() }
        service.approvePendingTool()
        return await task.value
    }

    private func parse(_ report: String) throws -> [String: ExtractedBiomarker] {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).txt")
        try report.write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        return Dictionary(uniqueKeysWithValues: try LocalLabParser.parse(fileURL: url).map { ($0.marker, $0) })
    }
}
