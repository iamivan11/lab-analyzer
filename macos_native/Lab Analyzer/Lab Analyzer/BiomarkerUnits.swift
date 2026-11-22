//
//  BiomarkerUnits.swift
//  Lab Analyzer
//
//  Per-biomarker canonical-unit conversion, ported from the Python
//  biomarkers/units.py. Maps a canonical biomarker name to its canonical
//  unit and the factors that convert reported units into it, so values
//  measured in different units land on the same chart scale. Unknown
//  biomarkers/units fall back to as-reported.
//

import Foundation

enum BiomarkerUnits {
    /// name (lowercased) -> (canonicalUnit, [reportedUnitNormalized: factor])
    private static let table: [String: (canonical: String, factors: [String: Double])] = [
        // Reproductive hormones
        "total testosterone": ("nmol/L", ["nmol/l": 1.0, "ng/dl": 0.0347, "ng/ml": 3.467, "pg/ml": 0.00347]),
        "free testosterone": ("pmol/L", ["pmol/l": 1.0, "pg/ml": 3.467, "ng/dl": 34.67]),
        "shbg": ("nmol/L", ["nmol/l": 1.0]),
        "estradiol": ("pmol/L", ["pmol/l": 1.0, "pg/ml": 3.671]),
        "lh": ("IU/L", ["iu/l": 1.0, "miu/ml": 1.0, "u/l": 1.0]),
        "fsh": ("IU/L", ["iu/l": 1.0, "miu/ml": 1.0, "u/l": 1.0]),
        "prolactin": ("ng/mL", ["ng/ml": 1.0, "miu/l": 0.04717, "uiu/ml": 0.04717]),
        // Thyroid
        "tsh": ("mIU/L", ["miu/l": 1.0, "uiu/ml": 1.0]),
        "free t4": ("pmol/L", ["pmol/l": 1.0, "ng/dl": 12.87]),
        "free t3": ("pmol/L", ["pmol/l": 1.0, "pg/ml": 1.536]),
        // Lipids
        "total cholesterol": ("mmol/L", ["mmol/l": 1.0, "mg/dl": 0.0259]),
        "ldl cholesterol": ("mmol/L", ["mmol/l": 1.0, "mg/dl": 0.0259]),
        "hdl cholesterol": ("mmol/L", ["mmol/l": 1.0, "mg/dl": 0.0259]),
        "triglycerides": ("mmol/L", ["mmol/l": 1.0, "mg/dl": 0.0113]),
        // Glucose / glycemic
        "glucose": ("mmol/L", ["mmol/l": 1.0, "mg/dl": 0.0555]),
        "fasting glucose": ("mmol/L", ["mmol/l": 1.0, "mg/dl": 0.0555]),
        "hba1c": ("%", ["%": 1.0, "mmol/mol": 0.0915]),  // + offset below
        // Liver
        "alt": ("U/L", ["u/l": 1.0, "iu/l": 1.0]),
        "ast": ("U/L", ["u/l": 1.0, "iu/l": 1.0]),
        "ggt": ("U/L", ["u/l": 1.0, "iu/l": 1.0]),
        "alp": ("U/L", ["u/l": 1.0, "iu/l": 1.0]),
        "total bilirubin": ("umol/L", ["umol/l": 1.0, "mcmol/l": 1.0, "mg/dl": 17.1]),
        "direct bilirubin": ("umol/L", ["umol/l": 1.0, "mcmol/l": 1.0, "mg/dl": 17.1]),
        // Kidney
        "creatinine": ("umol/L", ["umol/l": 1.0, "mcmol/l": 1.0, "mg/dl": 88.4]),
        "urea": ("mmol/L", ["mmol/l": 1.0, "mg/dl": 0.1665]),
        // BUN = urea nitrogen: 0.357 = 10 / 28.01 (urea itself is 10 / 60.06).
        "bun": ("mmol/L", ["mmol/l": 1.0, "mg/dl": 0.357]),
        "urea nitrogen": ("mmol/L", ["mmol/l": 1.0, "mg/dl": 0.357]),
        "blood urea nitrogen": ("mmol/L", ["mmol/l": 1.0, "mg/dl": 0.357]),
        "egfr": ("mL/min/1.73m²", ["ml/min/1.73m2": 1.0, "ml/min/1.73m²": 1.0]),
        // CBC
        "hemoglobin": ("g/L", ["g/l": 1.0, "g/dl": 10.0, "mmol/l": 16.114]),
        "hematocrit": ("%", ["%": 1.0, "l/l": 100.0]),
        "wbc": ("10⁹/L", ["10^9/l": 1.0, "10⁹/l": 1.0, "k/ul": 1.0, "x10^9/l": 1.0]),
        "rbc": ("10¹²/L", ["10^12/l": 1.0, "10¹²/l": 1.0, "m/ul": 1.0, "x10^12/l": 1.0]),
        "platelets": ("10⁹/L", ["10^9/l": 1.0, "10⁹/l": 1.0, "k/ul": 1.0, "x10^9/l": 1.0]),
        // Vitamins
        "vitamin d": ("nmol/L", ["nmol/l": 1.0, "ng/ml": 2.496]),
        "vitamin b12": ("pmol/L", ["pmol/l": 1.0, "pg/ml": 0.738]),
        "ferritin": ("ng/mL", ["ng/ml": 1.0, "ug/l": 1.0]),
        "iron": ("umol/L", ["umol/l": 1.0, "mcmol/l": 1.0, "ug/dl": 0.179]),
        // Spermogram
        "sperm concentration": ("10⁶/mL", ["10^6/ml": 1.0, "10⁶/ml": 1.0, "m/ml": 1.0, "mln/ml": 1.0]),
        "sperm motility": ("%", ["%": 1.0]),
        "sperm morphology": ("%", ["%": 1.0]),
    ]

    /// Added after the factor: value * factor + offset. NGSP% = 0.0915 * IFCC + 2.15.
    private static let offsets: [String: [String: Double]] = ["hba1c": ["mmol/mol": 2.15]]

    private static func normName(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// Lowercase, no spaces, µ (U+00B5), μ (U+03BC) and the word "micro" folded
    /// to "u", and a trailing qualifier such as "(NGSP)" dropped. Table keys use
    /// this form.
    private static func normUnit(_ unit: String?) -> String {
        (unit ?? "")
            .replacingOccurrences(of: #"(?<=\S)\s*\([^)]*\)\s*$"#, with: "", options: .regularExpression)
            .lowercased().replacingOccurrences(of: "\u{B5}", with: "u").replacingOccurrences(of: "\u{3BC}", with: "u")
            .replacingOccurrences(of: "micro", with: "u")
            .replacingOccurrences(of: " ", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// (convertedValue, canonicalUnit). Falls back to (value, unitAsReported)
    /// when the biomarker or unit is unknown.
    static func convert(name: String, value: Double?, unit: String?) -> (Double?, String) {
        guard let value else { return (nil, unit ?? "") }
        guard let entry = table[normName(name)] else { return (value, unit ?? "") }
        guard let factor = entry.factors[normUnit(unit)] else { return (value, unit ?? "") }
        let offset = offsets[normName(name)]?[normUnit(unit)] ?? 0
        return (value * factor + offset, entry.canonical)
    }

    /// Identity for comparing units: the canonical unit when the table converts
    /// it, else the normalized reported unit (so "mg/dL" and "mg/dl " match).
    static func unitKey(name: String, unit: String?) -> String {
        if let entry = table[normName(name)], entry.factors[normUnit(unit)] != nil { return entry.canonical }
        return normUnit(unit)
    }

    /// Unit a series is plotted in: the most common unit among the reported
    /// ones; ties go to the table unit, then alphabetical order. Empty units
    /// are ignored. Unknown units are shown as reported (smallest variant).
    static func seriesUnit(name: String, reported: [String]) -> String {
        let canonical = table[normName(name)]?.canonical
        let groups = Dictionary(grouping: reported.filter { !normUnit($0).isEmpty }) { unitKey(name: name, unit: $0) }
        guard let best = groups.max(by: { a, b in
            if a.value.count != b.value.count { return a.value.count < b.value.count }
            if (a.key == canonical) != (b.key == canonical) { return b.key == canonical }
            return a.key > b.key
        }) else { return "" }
        return best.key == canonical ? best.key : best.value.min()!.trimmingCharacters(in: .whitespaces)
    }
}
