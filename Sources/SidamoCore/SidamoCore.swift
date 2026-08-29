// SidamoCore — all testable logic for the Sidamo menu bar app.
//
// Sidamo keeps a MacBook awake with the lid shut:
//   ON  = `sudo pmset -a disablesleep 1` (macOS ignores the lid)
//   OFF = `sudo pmset -a disablesleep 0` (normal sleep behavior)
//
// Root access comes from a one-time, tightly-scoped sudoers rule
// (/etc/sudoers.d/sidamo) that allows exactly those two commands with no
// password. Installing that rule is the only privileged step and uses the
// standard macOS administrator dialog.

import Foundation
import os.log

// MARK: - Logging (unified log, subsystem com.kirkpx.sidamo)
//
// Watch it live:   log stream --predicate 'subsystem == "com.kirkpx.sidamo"' --level debug
// Look back:       log show --predicate 'subsystem == "com.kirkpx.sidamo"' --last 1h

public enum Log {
    public static let core = Logger(subsystem: "com.kirkpx.sidamo", category: "core")
    public static let app = Logger(subsystem: "com.kirkpx.sidamo", category: "app")
}

// MARK: - Paths

public enum Paths {
    public static let pmset = "/usr/bin/pmset"
    public static let sudo = "/usr/bin/sudo"
    public static let sudoers = "/etc/sudoers.d/sidamo"
}

// MARK: - Command running (protocol so tests can fake the system)

public struct CommandResult: Equatable {
    public let status: Int32
    public let output: String
    public init(status: Int32, output: String) {
        self.status = status
        self.output = output
    }
}

public protocol CommandRunning {
    func run(_ path: String, _ arguments: [String]) -> CommandResult
}

/// Real implementation backed by Foundation's Process.
public struct SystemCommandRunner: CommandRunning {
    public init() {}

    public func run(_ path: String, _ arguments: [String]) -> CommandResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do { try process.run() } catch {
            return CommandResult(status: -1, output: "\(error)")
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return CommandResult(status: process.terminationStatus,
                             output: String(data: data, encoding: .utf8) ?? "")
    }
}

// MARK: - pmset output parsing

public enum PMSetParser {
    /// True when `pmset -g` output reports `SleepDisabled  1`.
    /// Absent line (older macOS / never set) means sleep is enabled.
    public static func sleepDisabled(fromPmsetOutput output: String) -> Bool {
        for line in output.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("SleepDisabled") {
                let value = trimmed.dropFirst("SleepDisabled".count)
                    .trimmingCharacters(in: .whitespaces)
                return value == "1"
            }
        }
        return false
    }
}

// MARK: - Sudoers rule (content + one-time install script)

public enum SudoersRule {
    /// The entire privilege grant: exactly two commands, nothing else.
    public static func rule(for user: String) -> String {
        "\(user) ALL=(root) NOPASSWD: "
            + "/usr/bin/pmset -a disablesleep 1, "
            + "/usr/bin/pmset -a disablesleep 0"
    }

    /// Shell script run once as root to install the rule safely:
    /// write to a temp name (sudo ignores sudoers.d files containing "."),
    /// validate with visudo, set root:wheel 440, then move into place.
    public static func installShellScript(for user: String) -> String {
        let tmp = "\(Paths.sudoers).tmp"
        return "printf '%s\\n' '\(rule(for: user))' > \(tmp)"
            + " && /usr/sbin/visudo -c -f \(tmp)"
            + " && /usr/sbin/chown root:wheel \(tmp)"
            + " && /bin/chmod 440 \(tmp)"
            + " && /bin/mv \(tmp) \(Paths.sudoers)"
    }

    /// AppleScript source that runs the install script behind the standard
    /// macOS administrator-password dialog.
    public static func installAppleScriptSource(for user: String) -> String {
        "do shell script \"\(escapeForAppleScript(installShellScript(for: user)))\""
            + " with prompt \"Sidamo needs one-time permission to control lid-shut sleep.\""
            + " with administrator privileges"
    }

    static func escapeForAppleScript(_ string: String) -> String {
        string
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }
}

// MARK: - Privilege escalation (protocol so tests never show a dialog)

public protocol PrivilegeEscalating {
    /// Install the sudoers rule. Returns true on success.
    func installSudoersRule() -> Bool
}

/// Real implementation: standard macOS admin dialog via NSAppleScript.
public final class AppleScriptInstaller: PrivilegeEscalating {
    public init() {}

    public func installSudoersRule() -> Bool {
        Log.core.notice("first-run: showing admin dialog to install \(Paths.sudoers, privacy: .public)")
        let source = SudoersRule.installAppleScriptSource(for: NSUserName())
        guard let script = NSAppleScript(source: source) else {
            Log.core.error("first-run: NSAppleScript init failed")
            return false
        }
        var error: NSDictionary?
        script.executeAndReturnError(&error)
        if let error {
            Log.core.error("first-run: install failed or cancelled: \(error, privacy: .public)")
            return false
        }
        Log.core.notice("first-run: sudoers rule installed")
        return true
    }
}

// MARK: - Power controller (the toggle itself)

public final class PowerController {
    private let runner: CommandRunning
    private let installer: PrivilegeEscalating

    public init(runner: CommandRunning = SystemCommandRunner(),
                installer: PrivilegeEscalating = AppleScriptInstaller()) {
        self.runner = runner
        self.installer = installer
    }

    /// Current state, always read fresh from `pmset -g` — never assumed.
    public func sleepDisabled() -> Bool {
        let on = PMSetParser.sleepDisabled(fromPmsetOutput: runner.run(Paths.pmset, ["-g"]).output)
        Log.core.debug("pmset -g read: sleepDisabled=\(on, privacy: .public)")
        return on
    }

    /// Flip disablesleep via the passwordless sudo rule. `sudo -n` never
    /// prompts — it fails cleanly if the rule isn't installed yet.
    public func setSleepDisabled(_ on: Bool) -> Bool {
        let result = runner.run(Paths.sudo, ["-n", Paths.pmset, "-a", "disablesleep", on ? "1" : "0"])
        if result.status == 0 {
            Log.core.notice("pmset -a disablesleep \(on ? 1 : 0, privacy: .public): ok")
        } else {
            Log.core.error("pmset -a disablesleep \(on ? 1 : 0, privacy: .public) failed (exit \(result.status, privacy: .public)): \(result.output.trimmingCharacters(in: .whitespacesAndNewlines), privacy: .public)")
        }
        return result.status == 0
    }

    /// Toggle, installing the sudoers rule first if it's missing (first run).
    public func setSleepDisabledWithSetup(_ on: Bool) -> Bool {
        if setSleepDisabled(on) { return true }
        Log.core.notice("sudo rule missing or stale — attempting first-run setup")
        guard installer.installSudoersRule() else { return false }
        return setSleepDisabled(on)
    }
}

// MARK: - CLI (--status | --on | --off) — same code path as the menu clicks

public enum CLI {
    public static let usage =
        "usage: Sidamo [--status | --on | --off | --sudoers-script]"

    /// Handle CLI arguments. Returns an exit code when the invocation was a
    /// CLI command, or nil when the app should continue into GUI mode.
    ///
    /// `user` is the account the sudoers rule would be written for. It is a
    /// parameter rather than a direct `NSUserName()` call so tests can assert
    /// the emitted script without depending on who runs them.
    public static func run(arguments: [String],
                           controller: PowerController,
                           user: String = NSUserName(),
                           stdout: (String) -> Void,
                           stderr: (String) -> Void) -> Int32? {
        guard arguments.count > 1 else { return nil }
        switch arguments[1] {
        case "--status":
            stdout(controller.sleepDisabled() ? "on" : "off")
            return 0
        case "--on":
            return controller.setSleepDisabledWithSetup(true) ? 0 : 1
        case "--off":
            return controller.setSleepDisabledWithSetup(false) ? 0 : 1
        case "--sudoers-script":
            // Print the exact install script the first-run dialog would run,
            // so it can be piped to `sudo sh` on a machine where no dialog can
            // appear (ssh, headless, screen-shared-in-later). Printing it from
            // here keeps one source of truth: the rule can never drift from
            // what setSleepDisabled() actually needs.
            stdout(SudoersRule.installShellScript(for: user))
            return 0
        default:
            stderr(usage)
            return 64 // EX_USAGE
        }
    }
}
