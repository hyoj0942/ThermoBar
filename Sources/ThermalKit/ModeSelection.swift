import Foundation

/// What picking a fan mode should do, given the helper's state. Pure, so the flow is testable:
/// choosing Manual or Temp Rules without a working helper asks for the administrator password
/// right away; cancelling or failing puts the mode back to System Auto with a one-line reason.
public enum ModeSelection {
    public enum Helper: Equatable, Sendable {
        case connected
        case connecting      // installed, connection in progress
        case notInstalled
        case failed          // installed but unusable (e.g. rejects this app build)
    }

    public enum InstallResult: Equatable, Sendable {
        case installed
        case cancelled
        case failed(String)
    }

    /// Why a pick fell back to System Auto. The app turns this into localized text.
    public enum RevertReason: Equatable, Sendable {
        case passwordCancelled
        case installFailed(String)
        case helperUnreachable(String)
    }

    public enum Action: Equatable, Sendable {
        /// Set the mode now (and push it to the helper when connected).
        case apply(FanPolicy.Mode)
        /// Show the mode as chosen, open the password dialog, apply after it succeeds.
        case installThenApply(FanPolicy.Mode)
        /// Helper installed but not answered yet: show the mode as chosen, apply once it answers.
        case awaitConnection(FanPolicy.Mode)
        /// Return to System Auto and show this reason.
        case revertToAuto(RevertReason)
        /// Nothing to do (an install is already in progress).
        case ignore
    }

    public static func select(_ mode: FanPolicy.Mode, helper: Helper, installing: Bool) -> Action {
        if mode == .systemAuto { return .apply(.systemAuto) }   // never needs the helper
        if installing { return .ignore }
        switch helper {
        case .connected: return .apply(mode)
        case .connecting: return .awaitConnection(mode)
        case .notInstalled, .failed: return .installThenApply(mode)
        }
    }

    public static func installFinished(_ result: InstallResult, requested mode: FanPolicy.Mode) -> Action {
        switch result {
        case .installed: return .apply(mode)
        case .cancelled: return .revertToAuto(.passwordCancelled)
        case .failed(let why): return .revertToAuto(.installFailed(why))
        }
    }

    /// The helper must actually accept us; if it does not, give up the mode.
    public static func connectionFailed(reason: String) -> Action {
        .revertToAuto(.helperUnreachable(reason))
    }

    /// AppleScript's error text is the script's whole stderr; keep one short line for the notice.
    /// Result of `/usr/bin/osascript -e 'do shell script … with administrator privileges'`.
    /// Errors arrive on stderr as `0:80: execution error: <script stderr> (<number>)`;
    /// -128 is the user cancelling the password dialog.
    public static func privilegedResult(exitStatus: Int32, stderr: String) -> InstallResult {
        if exitStatus == 0 { return .installed }
        var text = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        var number: Int?
        if let open = text.range(of: " (", options: .backwards), text.hasSuffix(")"),
           let value = Int(text[open.upperBound..<text.index(before: text.endIndex)]) {
            number = value
            text = String(text[..<open.lowerBound])
        }
        if number == -128 { return .cancelled }
        if let marker = text.range(of: "execution error: ") { text = String(text[marker.upperBound...]) }
        return .failed(shortReason(text.isEmpty ? "helper command failed (exit \(exitStatus))" : text))
    }

    public static func shortReason(_ errorMessage: String, limit: Int = 90) -> String {
        let line = errorMessage.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .last(where: { !$0.isEmpty }) ?? ""
        if line.isEmpty { return "unknown error" }
        return line.count > limit ? String(line.prefix(limit - 1)) + "…" : line
    }
}
