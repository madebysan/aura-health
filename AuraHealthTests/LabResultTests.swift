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

    // MARK: - #161 Reading the value

    /// The digits in a test's name or unit were taken for its result.
    func testLocalParserReadsTheValueAfterTheNameAndUnit() throws {
        for (report, marker, value) in [
            ("Hemoglobin A1c 5.5 %", "HbA1c", 5.5), ("HbA1c\t5.4\t%", "HbA1c", 5.4), ("A1C: 5.6 %", "HbA1c", 5.6),
            ("Free T4 1.2 ng/dL", "Free T4", 1.2), ("T4, FREE 1.2", "Free T4", 1.2), ("T4,Free(Direct) 1.2", "Free T4", 1.2),
            ("T3, FREE | 3.1 | pg/mL", "Free T3", 3.1), ("Vitamin B12 500", "Vitamin B12", 500), ("B12 500 pg/mL", "Vitamin B12", 500),
            ("CO2, Total 25 mmol/L", "Carbon Dioxide", 25), ("25-OH Vitamin D 45", "Vitamin D", 45),
            ("Vitamin D, 25-OH, Total 45 ng/mL", "Vitamin D", 45), ("Vitamin D, 25-Hydroxy 45", "Vitamin D", 45), ("Vitamin D, 25(OH)D 45", "Vitamin D", 45), ("Vitamin D (25-OH)\n45", "Vitamin D", 45),
            ("WBC 10^3/uL 5.4", "WBC", 5.4), ("WBC | x10E3/uL | 5.4", "WBC", 5.4), ("Platelets (10\u{00B3}/\u{00B5}L)\n250", "Platelets", 250),
            ("eGFR mL/min/1.73m2 95", "eGFR", 95), ("eGFR (CKD-EPI 2021) 95", "eGFR", 95), ("Glucose 01 95 mg/dL", "Glucose", 95),
            ("Glucose 12/01/2026 95 mg/dL", "Glucose", 95), ("Hemoglobin 13.2-17.1 15.1 g/dL", "Hemoglobin", 15.1), ("Sodium 140 - 134-146", "Sodium", 140),
        ] {
            XCTAssertEqual(try parse(report)[marker]?.value, value, report)
        }
    }

    func testLocalParserReadsThousandsAndDecimalCommas() throws {
        for (report, marker, value) in [
            ("Vitamin B12 1,250 pg/mL", "Vitamin B12", 1_250), ("Vitamin B12 1,250.5 pg/mL", "Vitamin B12", 1_250.5),
            ("Vitamin B12,\"1,250\",pg/mL", "Vitamin B12", 1_250), ("WBC 5,400 cells/uL", "WBC", 5_400), ("Platelets 250,000 /uL", "Platelets", 250_000),
            ("Hemoglobin A1c 5,4 %", "HbA1c", 5.4), ("TSH 2,345 mIU/L 0,4-4,5", "TSH", 2.345), ("TSH 2,1\nVitamin B12 1.250 pg/mL", "Vitamin B12", 1_250),
            ("TSH 1.250 mIU/L", "TSH", 1.25), ("Glucose,95,65,99", "Glucose", 95), ("Glucose,95,65-99,mg/dL", "Glucose", 95),
        ] {
            XCTAssertEqual(try parse(report)[marker]?.value, value, report)
        }
        let potassium = try XCTUnwrap(parse("Potassium 4,1 mmol/L 3,5-5,3")["Potassium"])
        XCTAssertEqual([potassium.refMin, potassium.refMax], [3.5, 5.3])
        let platelets = try XCTUnwrap(parse("Platelets 250,000 /uL 150,000-450,000")["Platelets"])
        XCTAssertEqual([platelets.refMin, platelets.refMax], [150_000, 450_000])
    }

    func testLocalParserReadsOneSidedLimitsAsLimits() throws {
        for (report, marker, refMin, refMax) in [
            ("eGFR 95 mL/min/1.73m2 >59", "eGFR", 59, nil), ("eGFR 95 > OR = 60 mL/min/1.73m2", "eGFR", 60, nil), ("HDL Cholesterol 55 mg/dL >=40", "HDL Cholesterol", 40, nil),
            ("LDL Cholesterol 95 mg/dL <100", "LDL Cholesterol", 0, 100), ("Hemoglobin A1c 5.4 % <5.7 Prediabetes: 5.7-6.4", "HbA1c", 0, 5.7),
        ] as [(String, String, Double?, Double?)] {
            let result = try XCTUnwrap(parse(report)[marker], report)
            XCTAssertEqual(result.refMin, refMin, report)
            XCTAssertEqual(result.refMax, refMax, report)
        }
    }

    func testLocalParserTakesOnlyARangeThatBelongsToTheResult() throws {
        for (report, marker, refMin, refMax) in [
            ("LDL Cholesterol 120\nHDL Cholesterol 55 40-60", "LDL Cholesterol", 0, 100),
            ("Glucose 95\nIron 80 ug/dL 50-170", "Glucose", 65, 99),
            ("Glucose 95 mg/dL Iron 80 ug/dL 50-170", "Glucose", 65, 99),
            ("PSA 1.2 % Free PSA 25 >25", "PSA", 0, 4),
            ("Ferritin 90 ng/mL\nTIBC 300 250-450", "Ferritin", 38, 380),
            ("Hemoglobin A1c 5.4 %\nPrediabetes: 5.7-6.4", "HbA1c", 0, 5.7),
            ("Glucose 95 mg/dL\nStandard Range\n70 to 105", "Glucose", 70, 105),
        ] as [(String, String, Double, Double)] {
            let result = try XCTUnwrap(parse(report)[marker], report)
            XCTAssertEqual(result.refMin, refMin, report)
            XCTAssertEqual(result.refMax, refMax, report)
        }
    }

    func testLocalParserDoesNotGiveALongerNameToAShorterOne() throws {
        let results = try parse("""
        Hemoglobin A1c 5.5 %
        Hemoglobin 15.1 g/dL
        Non-HDL Cholesterol 130 mg/dL
        HDL Cholesterol 55 mg/dL
        MCHC 33.5 g/dL
        MCH 29.1 pg
        RBC Distribution Width 13.1 %
        RBC 4.8 x10E6/uL
        Sex Hormone Binding Globulin 40 nmol/L
        Globulin 2.5 g/dL
        """)
        XCTAssertEqual(results.mapValues(\.value), [
            "HbA1c": 5.5, "Hemoglobin": 15.1, "Non-HDL Cholesterol": 130, "HDL Cholesterol": 55, "MCHC": 33.5, "MCH": 29.1,
            "RDW": 13.1, "RBC": 4.8, "SHBG": 40, "Globulin": 2.5,
        ])
    }

    func testLocalParserReturnsNothingItCannotReadWithConfidence() throws {
        for report in [
            // Another test, or one Aura has no name for
            "T4 7.5 ug/dL", "Thyroxine (T4) 7.5 ug/dL", "T3 120 ng/dL", "CA 19-9 12 U/mL", "1,25-dihydroxy Vitamin D 45 pg/mL", "Vitamin D, 1,25-Dihydroxy 45 pg/mL",
            "Vitamin D 1,25 (OH)2 45 pg/mL", "Glucose, Urine 15 mg/dL", "Calcium, Ionized 1.2 mmol/L", "Albumin/Globulin Ratio 1.5", "BUN/Creatinine Ratio 17",
            "Total Cholesterol/HDL Ratio 3.5", "Insulin-Like Growth Factor 150", "PSA (Free) 0.3", "Hemoglobin (A1c) 5.4", "RDW-SD 45", "Creatinine 1200 mg/24 h",
            // No result printed
            "eGFR >60 mL/min/1.73m2", "PSA <0.1 ng/mL", "Glucose 65-99 mg/dL", "TSH pending\nIron 80", "Glucose\nIron 80 ug/dL", "Glucose 3+",
            // More than one way to read it
            "TSH 2,345", "Vitamin B12 1 250 pg/mL", "Vitamin B12,1,250,pg/mL", "TSH,2,1,mIU/L", "Glucose 2 hour 140 mg/dL", "Vitamin B12 2000",
            "Glucose\nReference range\n70\n99\n95", "Iron\nGlucose\n80\n95", "Iron\tGlucose\n80\t95",
        ] {
            XCTAssertEqual(try parse(report).mapValues(\.value), [:], report)
        }
        XCTAssertEqual(try parse("Glucose\nHemoglobin\n95\n15.1").mapValues(\.value), [:], "a list of names, then a list of values")
    }

    /// Hospitals add the specimen, the method or a short word to a test's name.
    func testLocalParserReadsHospitalStyleNames() throws {
        for (report, marker, value) in [
            ("Potassium Lvl\t4.2 mmol/L\t3.5-5.1", "Potassium", 4.2), ("Glucose, Bld 95", "Glucose", 95), ("Creatinine, S 0.9 mg/dL", "Creatinine", 0.9),
            ("Glucose, P 95 mg/dL", "Glucose", 95), ("Calcium, Total, S 9.4 mg/dL", "Calcium", 9.4), ("Hemoglobin A1c, B 5.4 %", "HbA1c", 5.4),
            ("Glucose, POCT 95 mg/dL", "Glucose", 95), ("eGFR NON-AFR. AMERICAN 101 > OR = 60 mL/min/1.73m2", "eGFR", 101), ("eGFR, Estimated 95 mL/min", "eGFR", 95),
            ("PSA Screening 1.2 ng/mL", "PSA", 1.2), ("Triglycerides Non-Fasting 100 mg/dL", "Triglycerides", 100), ("Potassium K+ 4.2 mmol/L", "Potassium", 4.2),
            ("Apolipoprotein B-100 85 mg/dL", "Apolipoprotein B", 85), ("Glucose [Mass/volume] in Serum or Plasma 95 mg/dL", "Glucose", 95),
            // Words Aura doesn't know, with a unit and a value that fit the test
            ("WBC White Blood Cells 5.4 K/uL", "WBC", 5.4), ("Creatinine Jaffe 0.9 mg/dL 0.7-1.3", "Creatinine", 0.9), ("MCV Mean Corpuscular Volume 90 fL", "MCV", 90),
        ] {
            XCTAssertEqual(try parse(report).mapValues(\.value), [marker: value], report)
        }
        for report in [
            "Hemoglobin F 0.5 %", "Hemoglobin, S 35 %", "Creatinine Clearance 95 mL/min", "Glucose, U 15 mg/dL", "Vitamin D, 25-OH, D2 5 ng/mL", "Insulin-Like Growth Factor 20 uIU/mL",
            "Calcium, Corrected 9.3 mg/dL", "Glucose Estimated Average 114 mg/dL", "LDL Cholesterol goal 100 mg/dL", "Folate, Red Blood Cell 350 ng/mL",
        ] {
            XCTAssertEqual(try parse(report).mapValues(\.value), [:], report)
        }
    }

    func testLocalParserDoesNotReplaceAResultWithALaterLine() throws {
        for (report, expected) in [
            ("Glucose Lvl 105 mg/dL 70-99\nGlucose levels of 126 mg/dL or higher suggest diabetes.", ["Glucose": 105]),
            ("eGFR NON-AFR. AMERICAN 101 mL/min/1.73m2\neGFR AFRICAN AMERICAN 117 mL/min/1.73m2", ["eGFR": 101]),
            ("Glucose, Bld 95 mg/dL\nGlucose Fasting 88 mg/dL", ["Glucose": 95]),
            // The first result can't be read, so none is better than the wrong one
            ("PSA <0.1 ng/mL 0.0-4.0\nPSA levels of 4.0 ng/mL or above may need follow up.", [:]),
            ("PSA <0.1 ng/mL\nPSA 4.0 ng/mL", [:]), ("Glucose Unusual 105\nGlucose Fasting 88 mg/dL", [:]),
            ("Hemoglobin A1c 6.5 % or higher: diabetes", [:]), ("Glucose above 126 mg/dL", [:]), ("Glucose of 126 mg/dL", [:]), ("Glucose levels 126 mg/dL suggest diabetes", [:]),
            // The first line is another test or has no result
            ("Hemoglobin F 0.5 %\nHemoglobin 15.1 g/dL", ["Hemoglobin": 15.1]), ("Creatinine, Urine <10 mg/dL\nCreatinine 0.9 mg/dL", ["Creatinine": 0.9]),
            ("RDW-SD 45.2\nRDW-CV 13.1 %", ["RDW": 13.1]), ("Glucose pending\nGlucose 95 mg/dL", ["Glucose": 95]),
        ] as [(String, [String: Double])] {
            XCTAssertEqual(try parse(report).mapValues(\.value), expected, report)
        }
    }

    func testANoteDoesNotTurnThousandsIntoDecimals() throws {
        XCTAssertEqual(try parse("Vitamin B12 1,250 pg/mL 232-1245\nGlucose 95 mg/dL\nSee notes 1,2")["Vitamin B12"]?.value, 1_250)
        XCTAssertEqual(try parse("Glucose 95 mg/dL (notes 1,2)\nVitamin B12 1,250 pg/mL")["Vitamin B12"]?.value, 1_250)
        XCTAssertNil(try parse("TSH 2,1 mIU/L\nVitamin B12 1,250 pg/mL")["Vitamin B12"], "1.25 is unlikely, so it isn't clear")
    }

    /// A file without line breaks must not freeze the screen.
    func testLocalParserReadsOneVeryLongLine() throws {
        let row = "Glucose\t95\tmg/dL\t65-99\tIron\t80\tPSA <0.1\tTSH pending\t"
        let start = Date()
        XCTAssertEqual(try parse(String(repeating: row, count: 1_000)).mapValues(\.value), ["Glucose": 95])
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
    }

    /// A test's own line decides. A later line may be an older result, another sample or a comment.
    func testLocalParserNeverReplacesAnUnreadableResult() throws {
        for (report, marker) in [
            ("Glucose 118 h 70-99 mg/dL\nGlucose 92 mg/dL 70-99", "Glucose"),
            ("Potassium 5.6+ mmol/L\nPotassium 4.4 mmol/L", "Potassium"),
            ("Ferritin\nCollected at Main Street Lab\n14 ng/mL\nFerritin\n88 ng/mL", "Ferritin"),
            ("Glucose foo 118\nGlucose 97 mg/dL", "Glucose"),
            ("Ferritin 1 050 ng/mL\nFerritin 88 ng/mL", "Ferritin"),
            ("| Test | Previous | Current |\n| Glucose | 112 | 97 |", "Glucose"),
        ] {
            XCTAssertNil(try parse(report)[marker], report)
        }
    }

    func testLocalParserReadsTheFirstOfTwoResults() throws {
        for (report, marker, value) in [
            ("Creatinine with eGFR 0.91 mg/dL\nCreatinine 118 mg/dL", "Creatinine", 0.91),
            ("Glucose 118^ mg/dL\nGlucose 97 mg/dL", "Glucose", 118),
            ("Glucose\t2345-7\t118\tmg/dL\nGlucose, Fasting\t92\tmg/dL", "Glucose", 118),
            ("eGFR Creatinine 95 mL/min/1.73m2\neGFR threshold 60 mL/min/1.73m2", "eGFR", 95),
            ("Ferritin 14-Mar-2025 96 ug/L\nFerritin 02-Feb-2024 41 ug/L", "Ferritin", 96),
            ("Glucose (105 mg/dL)\n88 mg/dL on the previous visit", "Glucose", 105),
            ("WBCs 5.5 K/uL\nWBC 12 /uL", "WBC", 5.5),
            ("HDL-Cholesterin 54 mg/dl > 40", "HDL Cholesterol", 54),
            ("LDL-Cholesterin 138 mg/dl < 116", "LDL Cholesterol", 138),
            ("TSH uIU/mL 0,270-4,200 10,952", "TSH", 10.952),
        ] {
            XCTAssertEqual(try XCTUnwrap(parse(report)[marker], report).value, value, report)
        }
    }

    func testLocalParserPassesOverOtherSamplesAndDoses() throws {
        for (report, marker, value) in [
            ("Glucose (UA) 250 mg/dL\nGlucose 104 mg/dL", "Glucose", 104),
            ("Calcium, 24H Urine 180 mg/24 h\nCalcium 9.4 mg/dL", "Calcium", 9.4),
            ("Creatinine 118 mg/dL Urine\nCreatinine 0.92 mg/dL Serum", "Creatinine", 0.92),
            ("Calcium 600 mg twice daily\nCalcium 9.3 mg/dL", "Calcium", 9.3),
        ] {
            XCTAssertEqual(try XCTUnwrap(parse(report)[marker], report).value, value, report)
        }
    }

    func testLocalParserIsQuickWithCrowdedLines() throws {
        let start = Date()
        _ = try parse(String(repeating: "Sodium Glucose ", count: 5_000))
        _ = try parse("Glucose (" + String(repeating: "Sodium ", count: 5_000) + ") 95")
        _ = try parse(Array(repeating: "Glucose pending 1", count: 3_000).joined(separator: "\t"))
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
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
