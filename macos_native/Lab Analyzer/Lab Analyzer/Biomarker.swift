//
//  Biomarker.swift
//  Lab Analyzer
//
//  Models + extraction prompt/schema for the Trends section. Ported from
//  the Python biomarkers package: the model emits a strict JSON list of
//  quantitative measurements per document, which aggregate into per-marker
//  time series.
//

import Foundation

struct Measurement: Codable, Hashable {
    var name: String
    var panel: String
    var value: Double
    var unit: String
    var refLow: Double?
    var refHigh: Double?
    var date: String?       // ISO YYYY-MM-DD

    enum CodingKeys: String, CodingKey {
        case name, panel, value, unit
        case refLow = "ref_low"
        case refHigh = "ref_high"
        case date
    }
}

/// One plotted observation in a biomarker's time series.
struct SeriesPoint: Identifiable, Hashable {
    let id = UUID()
    let date: Date
    let value: Double
    let refLow: Double?
    let refHigh: Double?
    /// nil when no reference range is known.
    let inRange: Bool?
}

struct BiomarkerSeries: Identifiable {
    let name: String
    let panel: String
    let unit: String
    let points: [SeriesPoint]
    /// Dated points left out because they were in another (or no) unit.
    let hiddenPoints: Int
    var id: String { name }
}

enum Biomarkers {
    static let extractionPrompt = """
    You are a clinical quantitative medical measurement extractor. Read the \
    medical document the user provides and emit a JSON array of every \
    quantitative medical measurement you find — laboratory tests, \
    spermograms, ultrasound/imaging measurements, organ sizes, volumes, \
    counts, percentages, rates, and indexes.

    Output rules:
    - Output ONLY valid JSON. No prose, no markdown fences.
    - Be exhaustive: read every heading, paragraph, table row/column, and \
    footnote. Emit every quantitative measurement, not only abnormal ones.
    - For rows with several values/dimensions, emit a separate object for \
    each value (e.g. left testis length, width, volume become separate).
    - Translate non-English names, panels, units, and dates into English.
    - Cyrillic "мк" means micro (µ) and "м" means milli: "мкМЕ/мл" is \
    "µIU/mL", "мкмоль/л" is "µmol/L", "ммоль/л" is "mmol/L". Never turn a \
    micro unit into a milli unit.
    - Keep "BUN", "urea nitrogen" and "blood urea nitrogen" named "BUN"; never \
    rename them to "Urea". Use "Urea" only when the report says urea itself.
    - Each element has exactly these keys:
      - "name": canonical English biomarker name (short, standardized; \
    distinguish total vs free, LDL vs HDL, left vs right, length vs volume).
      - "panel": one of "Reproductive Hormones", "Thyroid", "Lipid", \
    "Glucose", "Liver Function", "Kidney Function", "CBC", \
    "Vitamins & Minerals", "Inflammation", "Coagulation", "Spermogram", \
    "Hormones", "Imaging", "Other".
      - "value": numeric value as a JSON number.
      - "unit": unit as reported (convert decimal commas to points).
      - "ref_low": lower reference bound as a number, or null.
      - "ref_high": upper reference bound as a number, or null.
      - "date": ISO date YYYY-MM-DD of the sample or report; null if unknown.

    Skip qualitative results, diagnoses, and anything without a numeric \
    value. Do not invent reference ranges. Return {"measurements": []} if \
    there are none.
    """

    /// JSON Schema enforced server-side via response_format.
    static let schema: [String: Any] = [
        "type": "object",
        "properties": [
            "measurements": [
                "type": "array",
                "items": [
                    "type": "object",
                    "properties": [
                        "name": ["type": "string", "minLength": 1],
                        "panel": ["type": "string", "minLength": 1],
                        "value": ["type": "number"],
                        "unit": ["type": "string"],
                        "ref_low": ["type": ["number", "null"]],
                        "ref_high": ["type": ["number", "null"]],
                        "date": ["type": ["string", "null"]],
                    ],
                    "required": ["name", "panel", "value", "unit", "ref_low", "ref_high", "date"],
                    "additionalProperties": false,
                ],
            ]
        ],
        "required": ["measurements"],
        "additionalProperties": false,
    ]

    /// Second-pass prompt that merges synonyms / spelling / translation
    /// variants of the same measurement into one canonical name + panel
    /// (ported from the Python _CANONICALIZE_SYSTEM_PROMPT).
    static let canonicalizePrompt = """
    You normalize names of quantitative medical measurements after they were \
    extracted from user documents. The user provides a JSON array of unique \
    measurement identities. Each object has: id, name, panel, unit.

    Return ONLY a valid JSON object. No prose, no markdown fences. The object \
    must map each input id to an object with exactly these keys:
      - "canonical_name": short canonical English name for the same clinical \
    measurement.
      - "canonical_panel": one of "Reproductive Hormones", "Thyroid", \
    "Lipid", "Glucose", "Liver Function", "Kidney Function", "CBC", \
    "Vitamins & Minerals", "Inflammation", "Coagulation", "Spermogram", \
    "Hormones", "Imaging", "Other".

    Merge names only when they clearly refer to the same clinical \
    measurement. Normalize synonyms, abbreviations, spelling variants, \
    word-order variants, and translations across languages. Keep distinct \
    clinical entities separate: total vs free, LDL vs HDL, fasting vs \
    postprandial, direct vs total, left vs right, length vs width vs \
    thickness vs volume, progressive vs non-progressive, concentration vs \
    total count, and percentage vs absolute count.

    If uncertain whether two measurements are the same, do not merge them. \
    Preserve the most clinically standard English name available.
    """

    /// Display order for panels (others fall to the end alphabetically).
    static let panelOrder = [
        "Reproductive Hormones", "Hormones", "Thyroid", "Lipid", "Glucose",
        "Liver Function", "Kidney Function", "CBC", "Vitamins & Minerals",
        "Inflammation", "Coagulation", "Spermogram", "Imaging", "Other",
    ]
}
