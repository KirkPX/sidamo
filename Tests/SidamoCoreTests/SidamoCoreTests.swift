import XCTest
@testable import SidamoCore

// MARK: - Fakes

final class FakeRunner: CommandRunning {
    /// Recorded invocations: (path, arguments).
    var calls: [(path: String, arguments: [String])] = []
    /// Queue of results to return, in order. Falls back to `defaultResult`.
    var results: [CommandResult] = []
    var defaultResult = CommandResult(status: 0, output: "")

    func run(_ path: String, _ arguments: [String]) -> CommandResult {
        calls.append((path, arguments))
        return results.isEmpty ? defaultResult : results.removeFirst()
    }
}

final class FakeInstaller: PrivilegeEscalating {
    var installCount = 0
    var succeeds = true

    func installSudoersRule() -> Bool {
        installCount += 1
        return succeeds
    }
}

// Realistic `pmset -g` output captured from macOS 15.5 (Apple Silicon).
let pmsetOutputOn = """
System-wide power settings:
 SleepDisabled\t\t1
Currently in use:
 standby              1
 Sleep On Power Button 1
 hibernatefile        /var/vm/sleepimage
 powernap             1
 networkoversleep     0
 disksleep            0
 sleep                0 (sleep prevented by powerd)
 hibernatemode        3
 ttyskeepawake        1
 displaysleep         10
 tcpkeepalive         1
 lowpowermode         0
 womp                 1
"""

let pmsetOutputOff = pmsetOutputOn.replacingOccurrences(
    of: "SleepDisabled\t\t1", with: "SleepDisabled\t\t0")

// MARK: - PMSetParser

final class PMSetParserTests: XCTestCase {
    func testParsesSleepDisabledOn() {
        XCTAssertTrue(PMSetParser.sleepDisabled(fromPmsetOutput: pmsetOutputOn))
    }

    func testParsesSleepDisabledOff() {
        XCTAssertFalse(PMSetParser.sleepDisabled(fromPmsetOutput: pmsetOutputOff))
    }

    func testMissingSleepDisabledLineMeansOff() {
        let output = "System-wide power settings:\n sleep 0\n displaysleep 10"
        XCTAssertFalse(PMSetParser.sleepDisabled(fromPmsetOutput: output))
    }

    func testEmptyOutputMeansOff() {
        XCTAssertFalse(PMSetParser.sleepDisabled(fromPmsetOutput: ""))
    }

    func testToleratesSpacesInsteadOfTabs() {
        XCTAssertTrue(PMSetParser.sleepDisabled(
            fromPmsetOutput: "   SleepDisabled      1   "))
        XCTAssertFalse(PMSetParser.sleepDisabled(
            fromPmsetOutput: "   SleepDisabled      0   "))
    }

    func testDoesNotMatchSleepOnPowerButtonLine() {
        // "Sleep On Power Button 1" must not read as SleepDisabled.
        let output = " Sleep On Power Button 1\n SleepDisabled\t\t0"
        XCTAssertFalse(PMSetParser.sleepDisabled(fromPmsetOutput: output))
    }

    func testUnexpectedValueReadsAsOff() {
        XCTAssertFalse(PMSetParser.sleepDisabled(
            fromPmsetOutput: " SleepDisabled\t\t2"))
    }
}

// MARK: - SudoersRule

final class SudoersRuleTests: XCTestCase {
    func testRuleGrantsExactlyTwoPmsetCommands() {
        XCTAssertEqual(
            SudoersRule.rule(for: "kirk"),
            "kirk ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 1, "
                + "/usr/bin/pmset -a disablesleep 0")
    }

    func testInstallScriptValidatesBeforeInstalling() {
        let script = SudoersRule.installShellScript(for: "kirk")
        // Written to a temp name first — sudo ignores sudoers.d files with a "."
        // in the name, so a half-written file can never be parsed.
        XCTAssertTrue(script.contains("> /etc/sudoers.d/sidamo.tmp"))
        // visudo syntax check gates the install (&& chain).
        XCTAssertTrue(script.contains("&& /usr/sbin/visudo -c -f /etc/sudoers.d/sidamo.tmp"))
        // Correct ownership and permissions before the atomic move.
        XCTAssertTrue(script.contains("&& /usr/sbin/chown root:wheel"))
        XCTAssertTrue(script.contains("&& /bin/chmod 440"))
        XCTAssertTrue(script.contains(
            "&& /bin/mv /etc/sudoers.d/sidamo.tmp /etc/sudoers.d/sidamo"))
        // Every step is chained: a failure anywhere aborts the install.
        XCTAssertEqual(script.components(separatedBy: " && ").count, 5)
    }

    func testAppleScriptEscaping() {
        XCTAssertEqual(SudoersRule.escapeForAppleScript(#"say "hi" \ bye"#),
                       #"say \"hi\" \\ bye"#)
    }

    func testInstallAppleScriptSourceCompiles() {
        // NSAppleScript compiles without executing — proves the generated
        // source is syntactically valid AppleScript, admin dialog included.
        let source = SudoersRule.installAppleScriptSource(for: "kirk")
        guard let script = NSAppleScript(source: source) else {
            return XCTFail("NSAppleScript init failed")
        }
        var error: NSDictionary?
        script.compileAndReturnError(&error)
        XCTAssertNil(error, "generated AppleScript failed to compile: \(error ?? [:])")
    }

    func testInstallAppleScriptUsesAdministratorPrivileges() {
        let source = SudoersRule.installAppleScriptSource(for: "kirk")
        XCTAssertTrue(source.hasPrefix("do shell script \""))
        XCTAssertTrue(source.contains("with administrator privileges"))
    }
}

// MARK: - PowerController

final class PowerControllerTests: XCTestCase {
    var runner = FakeRunner()
    var installer = FakeInstaller()
    var controller: PowerController!

    override func setUp() {
        runner = FakeRunner()
        installer = FakeInstaller()
        controller = PowerController(runner: runner, installer: installer)
    }

    func testSleepDisabledReadsPmsetG() {
        runner.results = [CommandResult(status: 0, output: pmsetOutputOn)]
        XCTAssertTrue(controller.sleepDisabled())
        XCTAssertEqual(runner.calls.count, 1)
        XCTAssertEqual(runner.calls[0].path, "/usr/bin/pmset")
        XCTAssertEqual(runner.calls[0].arguments, ["-g"])
    }

    func testSetSleepDisabledOnUsesNonInteractiveSudo() {
        XCTAssertTrue(controller.setSleepDisabled(true))
        XCTAssertEqual(runner.calls.count, 1)
        XCTAssertEqual(runner.calls[0].path, "/usr/bin/sudo")
        // -n = never prompt for a password; fail instead. This is what makes
        // a missing sudoers rule detectable rather than a hang.
        XCTAssertEqual(runner.calls[0].arguments,
                       ["-n", "/usr/bin/pmset", "-a", "disablesleep", "1"])
    }

    func testSetSleepDisabledOffUsesNonInteractiveSudo() {
        XCTAssertTrue(controller.setSleepDisabled(false))
        XCTAssertEqual(runner.calls[0].arguments,
                       ["-n", "/usr/bin/pmset", "-a", "disablesleep", "0"])
    }

    func testSetupNotTriggeredWhenSudoSucceeds() {
        XCTAssertTrue(controller.setSleepDisabledWithSetup(true))
        XCTAssertEqual(installer.installCount, 0, "no dialog when the rule exists")
        XCTAssertEqual(runner.calls.count, 1)
    }

    func testFirstRunInstallsRuleThenRetries() {
        // First sudo -n fails (rule missing), install succeeds, retry succeeds.
        runner.results = [
            CommandResult(status: 1, output: "sudo: a password is required"),
            CommandResult(status: 0, output: ""),
        ]
        XCTAssertTrue(controller.setSleepDisabledWithSetup(true))
        XCTAssertEqual(installer.installCount, 1)
        XCTAssertEqual(runner.calls.count, 2)
        XCTAssertEqual(runner.calls[0].arguments, runner.calls[1].arguments)
    }

    func testCancelledAuthorizationFailsWithoutRetry() {
        runner.results = [CommandResult(status: 1, output: "")]
        installer.succeeds = false
        XCTAssertFalse(controller.setSleepDisabledWithSetup(true))
        XCTAssertEqual(installer.installCount, 1)
        XCTAssertEqual(runner.calls.count, 1, "no pointless retry after cancelled auth")
    }

    func testInstallSucceedsButSudoStillFailsReturnsFalse() {
        runner.results = [
            CommandResult(status: 1, output: ""),
            CommandResult(status: 1, output: ""),
        ]
        XCTAssertFalse(controller.setSleepDisabledWithSetup(true))
        XCTAssertEqual(installer.installCount, 1)
    }
}

// MARK: - CLI

final class CLITests: XCTestCase {
    var runner = FakeRunner()
    var controller: PowerController!
    var out: [String] = []
    var err: [String] = []

    override func setUp() {
        runner = FakeRunner()
        controller = PowerController(runner: runner, installer: FakeInstaller())
        out = []
        err = []
    }

    private func run(_ arguments: [String], user: String = "testuser") -> Int32? {
        CLI.run(arguments: arguments, controller: controller, user: user,
                stdout: { self.out.append($0) }, stderr: { self.err.append($0) })
    }

    func testNoArgumentsMeansGUIMode() {
        XCTAssertNil(run(["Sidamo"]))
        XCTAssertTrue(runner.calls.isEmpty)
    }

    func testStatusOn() {
        runner.results = [CommandResult(status: 0, output: pmsetOutputOn)]
        XCTAssertEqual(run(["Sidamo", "--status"]), 0)
        XCTAssertEqual(out, ["on"])
    }

    func testStatusOff() {
        runner.results = [CommandResult(status: 0, output: pmsetOutputOff)]
        XCTAssertEqual(run(["Sidamo", "--status"]), 0)
        XCTAssertEqual(out, ["off"])
    }

    func testOnSuccess() {
        XCTAssertEqual(run(["Sidamo", "--on"]), 0)
        XCTAssertEqual(runner.calls[0].arguments,
                       ["-n", "/usr/bin/pmset", "-a", "disablesleep", "1"])
    }

    func testOffSuccess() {
        XCTAssertEqual(run(["Sidamo", "--off"]), 0)
        XCTAssertEqual(runner.calls[0].arguments,
                       ["-n", "/usr/bin/pmset", "-a", "disablesleep", "0"])
    }

    func testOnFailureExitsNonZero() {
        runner.defaultResult = CommandResult(status: 1, output: "")
        // FakeInstaller succeeds but sudo keeps failing → exit 1.
        XCTAssertEqual(run(["Sidamo", "--on"]), 1)
    }

    func testUnknownFlagPrintsUsageToStderr() {
        XCTAssertEqual(run(["Sidamo", "--bogus"]), 64)
        XCTAssertEqual(err, [CLI.usage])
        XCTAssertTrue(out.isEmpty)
    }

    func testSudoersScriptPrintsInstallScriptForNamedUser() {
        XCTAssertEqual(run(["Sidamo", "--sudoers-script"], user: "alice"), 0)
        XCTAssertEqual(out, [SudoersRule.installShellScript(for: "alice")])
        XCTAssertTrue(err.isEmpty)
    }

    /// The printed script must be the same one the first-run dialog runs —
    /// that equality is the whole point of the flag, so assert it directly.
    func testSudoersScriptMatchesTheDialogsScript() {
        _ = run(["Sidamo", "--sudoers-script"], user: "alice")
        let printed = out[0]
        XCTAssertTrue(printed.contains(SudoersRule.rule(for: "alice")))
        XCTAssertTrue(printed.contains("visudo -c"))
        XCTAssertTrue(printed.contains("/etc/sudoers.d/sidamo.tmp"))
        XCTAssertTrue(printed.hasSuffix("/etc/sudoers.d/sidamo"))
    }

    /// Emitting the script must never touch the system.
    func testSudoersScriptRunsNoCommands() {
        _ = run(["Sidamo", "--sudoers-script"], user: "alice")
        XCTAssertTrue(runner.calls.isEmpty)
    }
}
