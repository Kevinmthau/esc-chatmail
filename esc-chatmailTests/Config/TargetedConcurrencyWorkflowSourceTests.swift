import XCTest

/// The weekly `targeted` strict-concurrency inventory runs on CI's toolchain in a workflow of
/// its own, `.github/workflows/targeted-concurrency.yml`, through
/// `Scripts/targeted-concurrency-inventory.sh` (architecture review 2026-11,
/// concurrency-model#6; CONCURRENCY.md, "Build-setting ratchet"). No test runs a workflow or
/// the script, so what keeps the job advisory is pinned from source: it runs only on a
/// schedule or by hand, nothing waits on it, and its two overrides stay on its own build's
/// command line.
///
/// HONEST SCOPE: the counting itself (`Scripts/count-build-diagnostics.py`) cannot run in the
/// simulator's test host; only its deduplication key and its buckets are pinned here. It was
/// checked by running the script on this Mac's toolchain, which the PR that added it records.
final class TargetedConcurrencyWorkflowSourceTests: XCTestCase {
    private let workflowPath = ".github/workflows/targeted-concurrency.yml"
    private let scriptPath = "Scripts/targeted-concurrency-inventory.sh"

    /// A pull_request or push trigger would make the inventory a check on every PR and a run
    /// on every merge, with a targeted build that does not pass under warnings as errors.
    // Revert-check: fails if the workflow gains any trigger beyond the weekly schedule and
    // workflow_dispatch (pull_request, push, workflow_call, workflow_run, …), or loses either.
    func testWorkflow_runsOnlyOnItsWeeklyScheduleOrByHand_neverOnAPullRequestOrPush() throws {
        let code = try codeLines(workflowPath)

        XCTAssertEqual(topLevelBlock("on", in: code), [
            "on:",
            "  schedule:",
            "    - cron: '23 11 * * 0'",
            "  workflow_dispatch:"
        ])
        XCTAssertEqual(code.filter { $0.hasPrefix("on:") }.count, 1)
        let text = code.joined(separator: "\n")
        for event in ["pull_request", "push", "workflow_call", "workflow_run", "merge_group"] {
            XCTAssertFalse(text.contains(event), event)
        }
    }

    /// Advisory: no other workflow runs it, it writes nothing, and it shares no concurrency
    /// group, at the top or on its job (a group named like ci.yml's would cancel CI runs).
    /// `needs` cannot name another workflow's job, so `ship-gate` cannot wait on it
    /// (`ReleaseGateWorkflowSourceTests` pins what `ship-gate` needs).
    // Revert-check: fails if any other workflow file (ci.yml, web.yml or a new one) runs the
    // inventory, a targeted build or another workflow file; if the workflow is given any write
    // permission; or if it, or its job, gains a concurrency group.
    func testWorkflow_isAdvisory_readOnly_withoutAConcurrencyGroup_andNoOtherWorkflowRunsIt() throws {
        let workflow = try repositorySource(workflowPath)
        XCTAssertTrue(workflow.contains("\npermissions:\n  contents: read\n"))
        XCTAssertFalse(workflow.contains(": write"))
        XCTAssertFalse(workflow.contains("write-all"))
        let code = try codeLines(workflowPath)
        XCTAssertFalse(code.contains { $0.trimmingCharacters(in: .whitespaces).hasPrefix("concurrency:") })
        XCTAssertFalse(code.contains { $0.contains("cancel-in-progress") })
        // One job, and it only builds and reports.
        XCTAssertEqual(topLevelBlock("jobs", in: code).filter { $0.hasPrefix("  ") && !$0.hasPrefix("   ") }, ["  inventory:"])

        let workflows = try repositoryFilePaths(under: ".github/workflows", withExtensions: ["yml", "yaml"])
        XCTAssertTrue(workflows.contains(workflowPath), "\(workflows)")
        XCTAssertTrue(workflows.contains(".github/workflows/ci.yml"), "\(workflows)")
        // Their code, not their comments: a comment may name this workflow.
        for other in workflows where other != workflowPath {
            let source = try codeLines(other).joined(separator: "\n")
            XCTAssertFalse(source.contains("targeted-concurrency"), other)
            XCTAssertFalse(source.contains("SWIFT_STRICT_CONCURRENCY"), other)
            XCTAssertFalse(source.contains("uses: ./.github/workflows/"), other)
        }
    }

    /// Warnings as errors goes off, and targeted on, for this build's command line alone.
    /// The project's own settings are the ratchet (warnings as errors stays on everywhere
    /// else), and an incremental build's count means nothing.
    // Revert-check: fails if the job stops going through the script, the script stops passing
    // either override, building for testing (app and tests) or using a DerivedData of its own,
    // stops refusing a directory that is not empty, or if either xcconfig or the project sets
    // SWIFT_TREAT_WARNINGS_AS_ERRORS to anything but YES (for any SDK or configuration).
    func testInventory_overridesBothSettingsOnItsOwnCommandLineOnly_fromACleanDerivedData() throws {
        let code = try codeLines(workflowPath)
        let runs = code.map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.contains("targeted-concurrency-inventory.sh") }
        XCTAssertEqual(runs, ["run: bash Scripts/targeted-concurrency-inventory.sh build/targeted-inventory"])

        let script = try repositorySource(scriptPath)
        XCTAssertTrue(script.contains("set -euo pipefail"))
        let build = try XCTUnwrap(script.range(of: """
            bash "${SCRIPT_DIR}/codex-build.sh" --for-testing \\
              -derivedDataPath "${OUT}/DerivedData" \\
              SWIFT_STRICT_CONCURRENCY=targeted \\
              SWIFT_TREAT_WARNINGS_AS_ERRORS=NO \\
              2>&1 | tee "${OUT}/build.log" || status=$?
            """))
        let refusal = try XCTUnwrap(script.range(
            of: "if [[ -e \"${OUT}\" && ( ! -d \"${OUT}\" || -n \"$(ls -A \"${OUT}\")\" ) ]]; then"
        ))
        XCTAssertLessThan(refusal.lowerBound, build.lowerBound)
        // The counts are written whether or not the build passed, then its status is returned.
        let count = try XCTUnwrap(script.range(of: "python3 \"${SCRIPT_DIR}/count-build-diagnostics.py\""))
        let exit = try XCTUnwrap(script.range(of: "exit \"${status}\""))
        XCTAssertLessThan(build.upperBound, count.lowerBound)
        XCTAssertLessThan(count.upperBound, exit.lowerBound)

        for xcconfig in ["esc-chatmail/Configuration/Debug.xcconfig", "esc-chatmail/Configuration/Release.xcconfig"] {
            let settings = try repositorySource(xcconfig)
            XCTAssertTrue(settings.contains("SWIFT_TREAT_WARNINGS_AS_ERRORS = YES"), xcconfig)
        }
        // Every assignment is YES, conditional ones included (an xcconfig's
        // `SWIFT_TREAT_WARNINGS_AS_ERRORS[sdk=…] = NO`, the project's quoted
        // `"SWIFT_TREAT_WARNINGS_AS_ERRORS[sdk=…]" = NO;`): a target-level setting in the
        // project beats the xcconfig.
        for path in [
            "esc-chatmail/Configuration/Debug.xcconfig",
            "esc-chatmail/Configuration/Release.xcconfig",
            "esc-chatmail.xcodeproj/project.pbxproj"
        ] {
            let values = try repositorySource(path).components(separatedBy: "\n")
                .map { line in
                    // The condition's brackets hold an `=` of their own.
                    line.replacingOccurrences(of: #"\[[^\]]*\]"#, with: "", options: .regularExpression)
                        .trimmingCharacters(in: CharacterSet(charactersIn: " \t\""))
                }
                .filter { $0.hasPrefix("SWIFT_TREAT_WARNINGS_AS_ERRORS") }
                .map { line in
                    String(line.split(separator: "=", maxSplits: 1).dropFirst().first ?? "")
                        .trimmingCharacters(in: CharacterSet(charactersIn: " \t;\""))
                }
            XCTAssertFalse(values.contains { $0 != "YES" }, "\(path): \(values)")
        }
    }

    /// Counted once per file, line and message, per target, and published even when the
    /// build failed.
    // Revert-check: fails if the counter's key gains or loses a part (the column, say, which
    // would count one warning twice where xcodebuild prints it at two columns), if its
    // buckets stop splitting app and tests by directory, or if the summary or the upload
    // stops running after a failed build.
    func testInventory_countsByFileLineAndMessage_andPublishesTheSummaryAndListAfterAFailedBuildToo() throws {
        let counter = try repositorySource("Scripts/count-build-diagnostics.py")
        XCTAssertTrue(counter.contains("key = f\"{path}:{match['line']}: {match['message'].strip()}\""))
        XCTAssertTrue(counter.contains("BUCKETS = ((\"app\", \"esc-chatmail/\"), (\"tests\", \"esc-chatmailTests/\"))"))

        let workflow = try repositorySource(workflowPath)
        let summary = try XCTUnwrap(workflow.range(of: """
                  - name: Write the counts to the job summary
                    if: ${{ !cancelled() }}
            """))
        XCTAssertTrue(workflow.contains("cat build/targeted-inventory/summary.md >> \"$GITHUB_STEP_SUMMARY\""))
        let upload = try XCTUnwrap(workflow.range(of: """
                  - name: Upload the deduplicated warning list
                    if: ${{ !cancelled() }}
                    uses: actions/upload-artifact@v4
            """))
        XCTAssertLessThan(summary.lowerBound, upload.lowerBound)
        XCTAssertTrue(workflow.contains("build/targeted-inventory/warnings-*.txt"))
    }

    /// The file's lines with comments and blank lines left out, indentation kept.
    private func codeLines(_ path: String) throws -> [String] {
        try repositorySource(path).components(separatedBy: "\n").filter { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            return !trimmed.isEmpty && !trimmed.hasPrefix("#")
        }
    }

    /// One top-level key's lines, from the key to the next top-level key; empty when the
    /// file has no such key.
    private func topLevelBlock(_ key: String, in code: [String]) -> [String] {
        guard let start = code.firstIndex(where: { $0 == "\(key):" || $0.hasPrefix("\(key): ") }) else {
            return []
        }
        let end = code[(start + 1)...].firstIndex { !$0.hasPrefix(" ") } ?? code.endIndex
        return Array(code[start..<end])
    }
}
