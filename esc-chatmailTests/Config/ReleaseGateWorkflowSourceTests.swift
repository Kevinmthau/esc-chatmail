import XCTest

/// The Release build and the test jobs live in `.github/workflows/ci.yml`, which no
/// test runs, so their shape is pinned from source (architecture review 2026-11,
/// testing-ci-release#1 and #2).
final class ReleaseGateWorkflowSourceTests: XCTestCase {
    /// No job writes to the repository: the one that did, `ship-gate`, moved a `testflight`
    /// branch nothing shipped from, and was removed on 2026-12-22 (Kevin's choice: Xcode Cloud
    /// archives each push to main at once).
    // Revert-check: fails if the top-level `permissions: contents: read` is removed, or any
    // job (or the workflow) is given a write permission.
    func testWorkflow_isReadOnly() throws {
        let workflow = try repositorySource(".github/workflows/ci.yml")
        XCTAssertTrue(workflow.contains("permissions:\n  contents: read\n"))
        XCTAssertFalse(workflow.contains(": write"))
        XCTAssertFalse(workflow.contains("write-all"))
        XCTAssertFalse(workflow.contains("git push"))
    }

    // Revert-check: fails if pushes to main share one concurrency group again (a re-run of
    // an older main run would cancel the newest one, which then gets no verdict).
    func testMainRuns_areNotCancelled() throws {
        let workflow = try repositorySource(".github/workflows/ci.yml")
        XCTAssertTrue(workflow.contains(
            "group: ci-${{ github.ref }}-${{ github.event_name == 'push' && github.sha || 'latest' }}"
        ))
    }

    // Revert-check: fails if the Release job stops building Release or stops checking the
    // built Info.plist.
    func testReleaseJob_buildsReleaseAndChecksTheBuiltInfoPlist() throws {
        let job = try jobBlock(named: "build-release-ios")

        XCTAssertTrue(job.contains("CONFIGURATION=Release"))
        XCTAssertTrue(job.contains("bash Scripts/check-built-info-plist.sh"))
        XCTAssertTrue(job.contains("Release-iphonesimulator/esc-chatmail.app"))
        // ... and launches it (LaunchSmokeSourceTests has the rest).
        XCTAssertTrue(job.contains("bash Scripts/launch-smoke.sh"))
    }

    // Revert-check: fails if codex-build.sh goes back to a hard-coded `-configuration Debug`.
    func testCodexBuild_takesItsConfigurationFromTheEnvironment() throws {
        let script = try repositorySource("Scripts/codex-build.sh")

        XCTAssertTrue(script.contains("CONFIGURATION=\"${CONFIGURATION:-Debug}\""))
        XCTAssertTrue(script.contains("-configuration \"${CONFIGURATION}\""))
        XCTAssertFalse(script.contains("-configuration Debug"))
    }

    /// The scale harness runs in CI after the default plan, on its own (architecture review
    /// 2026-11, testing-ci-release#5): both scale suites under the Performance plan, never
    /// PerformanceRegressionTests, and the default plan still skips all three.
    // Revert-check: fails if the step is removed, loses either scale suite, gains
    // PerformanceRegressionTests, is made advisory again (`continue-on-error` anywhere in the
    // job: on the step, a plan regression passes; on the job, a failed
    // default plan does), or if esc-chatmail.xctestplan stops skipping the scale suites
    // (which would run them inside the default plan, where the process-wide plan recorder and
    // the half-minute seed make them flaky).
    func testTestJob_runsTheScaleHarnessAfterTheDefaultPlan_blocking_andTheDefaultPlanStillSkipsIt() throws {
        let job = try jobBlock(named: "test")

        let defaultPlan = try XCTUnwrap(job.range(of: "bash Scripts/run-tests.sh \\\n            -resultBundlePath TestResults.xcresult"))
        let scale = try XCTUnwrap(job.range(of: "bash Scripts/run-tests.sh --performance \\"))
        XCTAssertLessThan(defaultPlan.lowerBound, scale.lowerBound)
        let scaleStep = String(job[scale.lowerBound...])
        XCTAssertTrue(scaleStep.contains("-parallel-testing-enabled NO"))
        // Blocking since it passed on the runner's runtime (2026-11-27): no `continue-on-error`
        // key anywhere in the job.
        XCTAssertNotNil(job.range(of: "      - name: Run the scale harness (Performance test plan, scale suites only)\n"))
        XCTAssertFalse(job.contains("continue-on-error:"), job)
        // Exactly the two scale suites: every -only-testing in the job, in order.
        let onlyTesting = job.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("-only-testing ") }
        XCTAssertEqual(onlyTesting, [
            "-only-testing esc-chatmailTests/ScaleQueryPlanTests \\",
            "-only-testing esc-chatmailTests/ScaleHubFaultTests \\"
        ])

        let plan = try repositorySource("esc-chatmail.xctestplan")
        let skipped = try XCTUnwrap(plan.range(of: "\"skippedTests\""))
        let skippedBlock = String(plan[skipped.lowerBound...])
        for suite in ["PerformanceRegressionTests", "ScaleHubFaultTests", "ScaleQueryPlanTests"] {
            XCTAssertTrue(skippedBlock.contains("\"\(suite)\""), suite)
        }
    }

    /// CI's simulator is the device the local wrappers pick, pinned before it is booted
    /// (architecture review 2026-11, gap-ipad-and-os-floor#3). Unpinned,
    /// `prepare-simulator.sh` takes the first iPhone simctl lists, which comes from the
    /// oldest installed runtime, so a runner image that added a runtime would move the job
    /// onto it with nothing in the diff.
    // Revert-check: fails if the test job stops exporting SIMULATOR_ID from
    // default-simulator-destination.py before prepare-simulator.sh runs, stops calling
    // --describe (the line that names the runtime), goes back to `echo "$(…)"` (which
    // swallows a failed picker's exit status), or if prepare-simulator.sh stops honouring
    // SIMULATOR_ID.
    func testTestJob_pinsTheSimulatorToTheWrappersDevice_beforeBootingIt() throws {
        let job = try jobBlock(named: "test")

        let describe = try XCTUnwrap(job.range(of: "python3 Scripts/default-simulator-destination.py --describe"))
        let pin = try XCTUnwrap(job.range(
            of: "SIMULATOR_ID=\"$(python3 Scripts/default-simulator-destination.py --udid)\"\n"
                + "          echo \"SIMULATOR_ID=${SIMULATOR_ID}\" >> \"$GITHUB_ENV\""
        ))
        XCTAssertFalse(job.contains("echo \"SIMULATOR_ID=$("))
        let boot = try XCTUnwrap(job.range(of: "bash Scripts/prepare-simulator.sh >> \"$GITHUB_ENV\""))
        XCTAssertLessThan(describe.lowerBound, boot.lowerBound)
        XCTAssertLessThan(pin.lowerBound, boot.lowerBound)

        let prepare = try repositorySource("Scripts/prepare-simulator.sh")
        XCTAssertTrue(prepare.contains("DEVICE_ID=\"${SIMULATOR_ID:-}\""))

        let picker = try repositorySource("Scripts/default-simulator-destination.py")
        XCTAssertTrue(picker.contains("\"--udid\""))
        XCTAssertTrue(picker.contains("\"--describe\""))
        XCTAssertTrue(picker.contains("device[\"name\"] == \"iPhone 17 Pro\""))
    }

    /// `prepare-simulator.sh` is run ahead of the wrappers and calls `xcrun simctl`, so it names
    /// the toolchain they name. Until 2027-01-01 it named none: on a Mac whose `xcode-select`
    /// points at Command Line Tools it stopped at `unable to find utility "simctl"`, and the
    /// documented first step of a local test run failed there. CI's jobs set the variable
    /// themselves, which the script keeps.
    // Revert-check: fails if prepare-simulator.sh stops exporting DEVELOPER_DIR or exports it
    // after its first simctl call, or if one of the three scripts names another default.
    func testPrepareSimulator_namesTheWrappersToolchain_beforeItsFirstSimctlCall() throws {
        let export = "\nexport DEVELOPER_DIR=\"${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}\"\n"
        for path in ["Scripts/codex-test.sh", "Scripts/codex-build.sh", "Scripts/prepare-simulator.sh"] {
            XCTAssertTrue(try repositorySource(path).contains(export), path)
        }
        let prepare = try repositorySource("Scripts/prepare-simulator.sh")
        let exported = try XCTUnwrap(prepare.range(of: export))
        let firstCall = try XCTUnwrap(prepare.range(of: "xcrun simctl"))
        XCTAssertLessThan(exported.lowerBound, firstCall.lowerBound)
    }

    /// The lines of one job, from its key to the next job's.
    private func jobBlock(named name: String) throws -> String {
        let workflow = try repositorySource(".github/workflows/ci.yml")
        let lines = workflow.components(separatedBy: "\n")
        let start = try XCTUnwrap(lines.firstIndex(of: "  \(name):"), "no job \(name)")
        var end = lines.count
        for index in (start + 1)..<lines.count {
            let line = lines[index]
            // A job key or a comment at the jobs' own indent (the next job's preamble), or
            // anything at the top level, ends the block.
            let isAtJobIndent = line.hasPrefix("  ") && !line.hasPrefix("   ")
            let isJobKeyOrPreamble = isAtJobIndent
                && (line.hasSuffix(":") || line.trimmingCharacters(in: .whitespaces).hasPrefix("#"))
            if isJobKeyOrPreamble || (!line.isEmpty && !line.hasPrefix(" ") && !line.hasPrefix("#")) {
                end = index
                break
            }
        }
        return lines[start..<end].joined(separator: "\n")
    }
}
