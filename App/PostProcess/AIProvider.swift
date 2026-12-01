import Combine
import Foundation

/// A local AI command-line tool that writes summaries and titles with the user's own account.
enum AIProvider: String, CaseIterable, Identifiable {
    case claude, codex

    var id: String { rawValue }
    var name: String { self == .claude ? "Claude" : "Codex" }
    var executable: URL? { Tools.find(rawValue) }
    var loginHint: String {
        self == .claude ? "Run claude in Terminal and log in." : "Run codex login in Terminal."
    }
}

/// What a check of one provider found.
enum AIStatus: Equatable {
    case unknown, checking, notInstalled, notLoggedIn(String), failed(String), ready

    var isReady: Bool { self == .ready }
    /// Checked, and it can't be used.
    var isUnusable: Bool {
        switch self {
        case .notInstalled, .notLoggedIn, .failed: true
        default: false
        }
    }
}

/// Finds out which AI CLIs are installed, logged in and actually answer, and picks the one to use:
/// the one chosen in Configuration when it works (Claude by default), otherwise the other one.
@MainActor
final class AIProviders: ObservableObject {
    static let shared = AIProviders()

    @Published private(set) var status: [AIProvider: AIStatus] =
        Dictionary(uniqueKeysWithValues: AIProvider.allCases.map { ($0, .unknown) })
    private var checkTask: Task<Void, Never>?

    var isChecking: Bool { checkTask != nil }
    var ready: [AIProvider] { AIProvider.allCases.filter { status[$0]?.isReady == true } }
    var anyInstalled: Bool { AIProvider.allCases.contains { $0.executable != nil } }
    var noneUsable: Bool { AIProvider.allCases.allSatisfy { status[$0]?.isUnusable == true } }

    /// The provider that will be used, or nil when none works (or none was checked yet).
    var effective: AIProvider? {
        let preferred = Settings.aiProvider
        if status[preferred]?.isReady == true { return preferred }
        return ready.first
    }

    /// Checks every provider: is it installed, logged in, and does a tiny real request work.
    /// Without `force`, providers that were already checked are not checked again.
    func check(force: Bool = false) {
        guard checkTask == nil else { return }
        let todo = AIProvider.allCases.filter { force || status[$0] == .unknown }
        guard !todo.isEmpty else { return }
        for p in todo { status[p] = .checking }
        checkTask = Task {
            await withTaskGroup(of: (AIProvider, AIStatus).self) { group in
                for p in todo { group.addTask { (p, await AICLI.probe(p)) } }
                for await (p, s) in group {
                    status[p] = s
                    log.notice("AI check \(p.rawValue, privacy: .public): \(String(describing: s), privacy: .private)")
                }
            }
            checkTask = nil
        }
    }

    /// The provider to use for a recording. Checks first when needed, and checks again when nothing
    /// worked last time (the network may have been down, or the user has logged in since).
    func resolve() async -> AIProvider? {
        if effective == nil, checkTask == nil { check(force: true) }
        await checkTask?.value
        return effective
    }
}

/// Runs the AI CLIs. Recorded content can contain prompt injection, so both run without the user's own
/// configuration, connectors and tools wherever the CLI allows it, and cannot change anything on the Mac.
enum AICLI {
    /// Sends `prompt` and returns the reply. `images` are screenshots the model should look at.
    static func ask(_ provider: AIProvider, prompt: String, images: [URL] = [], cwd: URL,
                    quick: Bool = false, timeout: TimeInterval = 600) async throws -> String {
        guard let tool = provider.executable else { throw ToolError.failed(provider.rawValue, "not found") }
        switch provider {
        case .claude: return try await askClaude(tool, prompt: prompt, images: images, cwd: cwd, timeout: timeout)
        case .codex: return try await askCodex(tool, prompt: prompt, images: images, cwd: cwd, quick: quick, timeout: timeout)
        }
    }

    /// Installed → logged in → answers a one-word request. Costs a few tokens of the user's plan.
    static func probe(_ provider: AIProvider) async -> AIStatus {
        guard let tool = provider.executable else { return .notInstalled }
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("mrecorder-check-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        // Codex has a cheap local login check. (Claude's `auth status` doesn't exist in older versions, where
        // the words would start an interactive session instead, so Claude is only checked by the request.)
        if provider == .codex {
            do {
                let r = try await Tools.run(tool, ["login", "status"], cwd: tmp, timeout: 30)
                if !r.ok { return .notLoggedIn(lastLine(r.stderr + "\n" + r.stdout) ?? "Not logged in") }
            } catch {
                return .failed(error.localizedDescription)
            }
        }
        do {
            let reply = try await ask(provider, prompt: "Reply with the single word OK and nothing else.",
                                      cwd: tmp, quick: true, timeout: 120)
            if reply.uppercased().contains("OK") { return .ready }
            return .failed("Unexpected reply: " + String(reply.prefix(80)))
        } catch {
            let detail = (error as? ToolError)?.detail ?? error.localizedDescription
            return looksLikeLogin(detail) ? .notLoggedIn(detail) : .failed(detail)
        }
    }

    // MARK: - Claude

    private static func askClaude(_ tool: URL, prompt: String, images: [URL], cwd: URL,
                                  timeout: TimeInterval) async throws -> String {
        // No user settings, hooks, MCP servers, skills or permission rules (--restricted also ignores the
        // settings files, whose permission rules could allow more), and no tools except reading its screenshots.
        var args = ["-p", "--model", "sonnet", "--safe-mode", "--restricted", "--strict-mcp-config",
                    "--disable-slash-commands", "--no-session-persistence", "--permission-mode", "dontAsk"]
        if images.isEmpty {
            args += ["--tools", ""]
        } else {
            let folder = realpath(cwd.path, nil).map { p -> String in defer { free(p) }; return String(cString: p) } ?? cwd.path
            args += ["--tools", "Read", "--allowedTools", "Read(/\(folder)/**)"]
        }
        let r = try await Tools.run(tool, args, stdin: prompt, cwd: cwd, timeout: timeout)
        guard r.ok else {
            throw ToolError.failed("claude", lastLine(r.stdout + "\n" + r.stderr) ?? "exit status \(r.status)")
        }
        return String(r.stdout.prefix(100_000))
    }

    // MARK: - Codex

    private static func askCodex(_ tool: URL, prompt: String, images: [URL], cwd: URL, quick: Bool,
                                 timeout: TimeInterval) async throws -> String {
        let out = cwd.appendingPathComponent("codex-reply-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: out) }

        var args = ["exec"]
        // Images come first: --image takes several values, so a value after it would be read as an image.
        for image in images { args += ["--image", image.path] }
        args += [
            "--skip-git-repo-check", "--color", "never",
            // Model-run commands may only read, never write or use the network.
            "--sandbox", "read-only",
            // Turn off the user's MCP servers and every tool that can be turned off. Unknown keys are
            // ignored, so this is safe on older versions that lack some of these features.
            "-c", "mcp_servers={}",
            "-c", "features.shell_tool=false",
            "-c", "features.apps=false",
            "-c", "features.plugins=false",
            "-c", "features.multi_agent=false",
            "-c", "features.image_generation=false",
            "-c", "web_search=\"disabled\"",
            "-c", "model_reasoning_effort=\"\(quick ? "low" : "medium")\"",
            "--output-last-message", out.path,
        ]
        // Newer versions can also skip the user's config and rules and save no session; older ones reject
        // flags they don't know, so add only what this version offers.
        let help = (try? await Tools.run(tool, ["exec", "--help"], cwd: cwd, timeout: 30))?.stdout ?? ""
        for flag in ["--ignore-user-config", "--ignore-rules", "--ephemeral"] where help.contains(flag) {
            args.append(flag)
        }
        args.append("-") // the prompt comes from stdin

        let r = try await Tools.run(tool, args, stdin: prompt, cwd: cwd, timeout: timeout)
        // Codex can exit with status 0 after failing (for example with an expired login), so the reply is
        // what counts.
        let reply = (try? String(contentsOf: out, encoding: .utf8)) ?? ""
        guard !reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            let all = r.stdout + "\n" + r.stderr
            let error = all.components(separatedBy: .newlines).last { $0.contains("ERROR") || $0.lowercased().contains("error:") }
            let detail = error.map { line in
                line.range(of: "ERROR:").map { String(line[$0.upperBound...]) } ?? line
            }
            throw ToolError.failed("codex", clip(detail ?? lastLine(all) ?? "exit status \(r.status), no reply"))
        }
        return String(reply.prefix(100_000))
    }

    // MARK: - Helpers

    private static func looksLikeLogin(_ text: String) -> Bool {
        let t = text.lowercased()
        return ["401", "unauthorized", "log in", "login", "logged in", "auth", "api key", "token"].contains { t.contains($0) }
    }

    private static func lastLine(_ text: String) -> String? {
        text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .last { !$0.isEmpty }
            .map(clip)
    }

    private static func clip(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespaces)
        return t.count > 200 ? String(t.prefix(200)) + "…" : t
    }
}
