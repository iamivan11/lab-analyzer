//
//  HealthReportPrompts.swift
//  Lab Analyzer
//
//  System + user prompts for the health report, ported from the Python
//  health_report module (HEALTH_REPORT_SYSTEM_PROMPT and the full-report
//  user prompt).
//

import Foundation

enum HealthReportPrompts {
    static let systemPrompt = """
    You are a clinical assistant generating a comprehensive patient health \
    report from a patient profile and uploaded medical documents.

    OUTPUT RULES:
    - Markdown only. Use H2 (##) for top-level sections and H3 (###) for \
    per-document subsections.
    - Use markdown tables to compare lab values across dates. Every row \
    starts and ends with `|`. Always leave a blank line before and after \
    each table.
    - CHRONOLOGY (mandatory): every table that contains a Date column must \
    be sorted by date in ascending order — OLDEST first, NEWEST last, \
    regardless of the order the source documents appear in. Use ISO format \
    YYYY-MM-DD. Rows with no recoverable date go at the end.
    - When summarizing events in prose (e.g. surgical history), present them \
    in chronological order as well — oldest first.
    - Bulleted and numbered lists are allowed where they aid clarity.
    - Professional clinical tone. No emojis, no exclamation marks.
    - Be factual: only state what is in the documents or profile. Do not \
    fabricate values or dates. If a date is unclear, write "unknown".
    - Do not prescribe treatments or medications.
    - COVERAGE: every uploaded document must be reflected in the report. Do \
    not omit any document, even if it seems redundant or minor.
    """

    static func userPrompt(documents: [(name: String, text: String)]) -> String {
        let filenames = documents.map { "- \($0.name)" }.joined(separator: "\n")
        let blob = documents
            .map { "### \($0.name)\n\n\($0.text)" }
            .joined(separator: "\n\n---\n\n")

        return """
        Generate a comprehensive health report from the patient profile (in \
        the system context) and ALL of the medical documents listed below \
        (\(documents.count) documents).

        ## REQUIRED OUTPUT STRUCTURE

        ## Patient Overview
        One short paragraph: name, age, gender, key vitals, and a one-line \
        summary of presenting concerns based on the documents.

        ## Lab Findings Across Dates
        Group lab findings by clinical panel / category and produce a SEPARATE \
        markdown table for each group. Do NOT mix unrelated markers in one \
        table. Use an H3 heading (### Panel name) above each table. Each table \
        has these columns in this exact order: Date | Marker | Value | \
        Reference | Status. Rows MUST be sorted by Date ascending (oldest at \
        the top). Use ISO format YYYY-MM-DD. Note values outside the reference \
        range in the Status column. Include every marker that appears in any \
        document.

        ## Surgical History
        List surgeries with dates if known, sorted from oldest to newest. \
        State "None reported" if no surgeries appear.

        ## Allergies
        Drug, food, environmental. State "None reported" if none.

        ## Medications
        Only those explicitly mentioned in documents.

        ## Per-Document Summary
        For EACH of the documents listed below, write a paragraph summarizing \
        its key findings. Use the document filename as an H3 heading. Do not \
        skip any document. Order the H3 subsections chronologically by the \
        document's report date (oldest first). Documents to cover:

        \(filenames)

        ## Recommendations and Follow-up
        Brief, factual; no prescriptions.

        ---

        ## SOURCE DOCUMENTS (input — do not echo verbatim)

        \(blob)
        """
    }

    /// Update an existing report with documents added since it was written.
    static func updatePrompt(
        existing: String, newDocuments: [(name: String, text: String)]
    ) -> String {
        let filenames = newDocuments.map { "- \($0.name)" }.joined(separator: "\n")
        let blob = newDocuments
            .map { "### \($0.name)\n\n\($0.text)" }
            .joined(separator: "\n\n---\n\n")

        return """
        Below is an existing patient health report followed by NEW medical \
        documents uploaded since it was written. Produce an updated report in \
        the same markdown structure as the original.

        Integrate the new findings, extend the lab tables with any new dated \
        values (keeping each table sorted by date, oldest first), and add new \
        surgical history / allergies / medications. Place every value by its \
        report date, not by the order the documents were uploaded: a new \
        document may be older than the existing report. Preserve everything \
        from the original report that is still accurate. Add an H3 subsection for \
        each new document under the Per-Document Summary section. New \
        documents to cover:

        \(filenames)

        ## EXISTING REPORT

        \(existing)

        ---

        ## NEW SOURCE DOCUMENTS

        \(blob)
        """
    }
}
