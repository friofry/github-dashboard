import Foundation

public enum ClaudeError: LocalizedError {
    case notInstalled
    /// The run ended without a usable answer. Usage is kept because a failed run still costs tokens.
    case failed(String, ClaudeUsage?)
    /// Claude Code's sign-in is gone or expired; nothing will run until the user signs in again.
    case signedOut(String)

    public var errorDescription: String? {
        switch self {
        case .notInstalled: return "Claude Code is not installed. Install it and run `claude` once to sign in."
        case .failed(let message, _): return message
        case .signedOut(let message):
            return "Claude Code is signed out (\(message)). Sign in again with `claude auth login`; reviews resume after that."
        }
    }

    /// The failure Claude's own message describes: a sign-in problem, or anything else.
    public static func from(_ message: String, usage: ClaudeUsage?) -> ClaudeError {
        let text = message.lowercased()
        let signIn = ["failed to authenticate", "oauth", "/login", "not logged in", "invalid api key",
                      "authentication_error", "token has expired"]
        return signIn.contains(where: text.contains) ? .signedOut(message) : .failed(message, usage)
    }

    public var usage: ClaudeUsage? {
        if case .failed(_, let usage) = self { return usage }
        return nil
    }
}

public struct RunOptions: Sendable {
    /// The levels `claude --effort` accepts; empty means Claude Code's default.
    public static let effortLevels = ["low", "medium", "high", "xhigh", "max"]

    public var model: String
    public var effort: String
    public var maxBudgetUSD: Double
    /// When set, the findings come from Claude Code's built-in `/code-review` of this pull request, which fetches
    /// the diff with `gh` itself; the `pr-review` skill then only puts them in the form.
    public var codeReviewTarget: URL?

    public init(model: String = "", effort: String = "", maxBudgetUSD: Double = 3, codeReviewTarget: URL? = nil) {
        self.model = model
        self.effort = effort
        self.maxBudgetUSD = maxBudgetUSD
        self.codeReviewTarget = codeReviewTarget
    }

    /// The prompt of the built-in review: its depth follows the effort, medium when none is chosen.
    public var codeReviewPrompt: String? {
        codeReviewTarget.map { "/code-review \(Self.effortLevels.contains(effort) ? effort : "medium") \($0.absoluteString)" }
    }

    /// The one command the built-in review may run: the exact `gh pr diff` it asks for, and no other arguments.
    /// With a wildcard a second `-R` could name another host, and a file the review read could go out in it.
    public var codeReviewPermission: String? {
        guard let target = codeReviewTarget, target.host == "github.com" else { return nil }
        let parts = target.pathComponents  // ["/", owner, repo, "pull", number]
        guard parts.count >= 5, parts[3] == "pull", let number = Int(parts[4]),
              parts[1...2].allSatisfy({ $0.allSatisfy { $0.isLetter || $0.isNumber || "._-".contains($0) } })
        else { return nil }
        return "Bash(gh pr diff \(number) -R \(parts[1])/\(parts[2]))"
    }

    /// What every run adds to its own arguments.
    public var arguments: [String] {
        // The user's hooks are for interactive sessions: one that waits for a reply (a Stop hook that listens)
        // keeps `claude -p` alive after it has answered, until the watchdog kills it.
        var arguments = ["--settings", #"{"disableAllHooks":true}"#,
                         "--max-budget-usd", String(format: "%.2f", maxBudgetUSD)]
        let model = model.trimmingCharacters(in: .whitespaces)
        if !model.isEmpty { arguments += ["--model", model] }
        if Self.effortLevels.contains(effort) { arguments += ["--effort", effort] }
        return arguments
    }
}

/// A model Claude Code offers, as its own model picker lists it.
public struct ClaudeModel: Decodable, Sendable, Equatable, Identifiable {
    /// What `--model` takes: an alias such as `opus`, or a full name.
    public let value: String
    /// The model the alias stands for today.
    public let resolvedModel: String
    public let displayName: String
    public let description: String
    /// Listed under "More models" in Claude Code.
    public let overflow: Bool
    /// Empty when the model takes no effort level.
    public let effortLevels: [String]

    public var id: String { value }

    public init(value: String, resolvedModel: String, displayName: String, description: String = "",
                overflow: Bool = false, effortLevels: [String] = []) {
        self.value = value
        self.resolvedModel = resolvedModel
        self.displayName = displayName
        self.description = description
        self.overflow = overflow
        self.effortLevels = effortLevels
    }

    private enum CodingKeys: String, CodingKey {
        case value, resolvedModel, displayName, description, overflow, supportsEffort, supportedEffortLevels
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        value = try c.decode(String.self, forKey: .value)
        resolvedModel = try c.decodeIfPresent(String.self, forKey: .resolvedModel) ?? value
        displayName = try c.decodeIfPresent(String.self, forKey: .displayName) ?? value
        description = try c.decodeIfPresent(String.self, forKey: .description) ?? ""
        overflow = try c.decodeIfPresent(Bool.self, forKey: .overflow) ?? false
        let supportsEffort = try c.decodeIfPresent(Bool.self, forKey: .supportsEffort) ?? false
        effortLevels = supportsEffort ? try c.decodeIfPresent([String].self, forKey: .supportedEffortLevels) ?? [] : []
    }

    /// The models in Claude Code's answer to `initialize`, from the lines `--output-format stream-json` prints;
    /// nil when no answer is there.
    public static func list(fromStreamJSON data: Data) -> [ClaudeModel]? {
        struct Line: Decodable {
            struct Response: Decodable {
                struct Body: Decodable { let models: [ClaudeModel]? }
                let response: Body?
            }
            let type: String
            let response: Response?
        }
        for line in data.split(separator: UInt8(ascii: "\n")) {
            guard let parsed = try? JSONDecoder().decode(Line.self, from: Data(line)), parsed.type == "control_response",
                  let models = parsed.response?.response?.models
            else { continue }
            return models
        }
        return nil
    }
}

/// Claude Code's models arranged as its own picker shows them.
public struct ModelChoices: Sendable, Equatable {
    /// Listed first.
    public let main: [ClaudeModel]
    /// Under "More models".
    public let more: [ClaudeModel]
    /// What runs when no model is chosen.
    public let defaultModel: ClaudeModel?

    public init(_ models: [ClaudeModel]) {
        let listed = models.filter { $0.value != "default" }
        main = listed.filter { !$0.overflow }
        more = listed.filter(\.overflow)
        defaultModel = models.first { $0.value == "default" }
    }

    /// The model a setting names, by alias or by full name; the default one for an empty setting.
    public func model(for value: String) -> ClaudeModel? {
        let value = value.trimmingCharacters(in: .whitespaces)
        if value.isEmpty { return defaultModel }
        let all = main + more
        return all.first { $0.value == value } ?? all.first { $0.resolvedModel == value }
    }

    /// Whether the setting is one of the listed values, so the picker has a row for it.
    public func lists(_ value: String) -> Bool {
        value.isEmpty || (main + more).contains { $0.value == value }
    }

    /// The effort levels the setting's model takes; every level while the model is unknown.
    public func effortLevels(for value: String) -> [String] {
        model(for: value)?.effortLevels ?? RunOptions.effortLevels
    }
}

public protocol ReviewEngine: Sendable {
    /// Runs the `pr-review` skill on a prepared input block. The model gets no tools.
    /// - Parameter sink: where the run's output goes so that it outlives the app; nil keeps it in memory.
    func review(input: String, schema: String, options: RunOptions, sink: RunSink?) async throws -> (Review, ClaudeUsage)
    /// Runs the `teach` skill inside a lesson folder; it may only read and write files there.
    func lesson(in directory: URL, prompt: String, options: RunOptions, sink: RunSink?) async throws -> ClaudeUsage
    /// The models Claude Code offers to this account, for the settings' picker.
    func models() async throws -> [ClaudeModel]
}

public extension ReviewEngine {
    func models() async throws -> [ClaudeModel] { [] }
}

public enum CodeReviewInput {
    static let closingTag = "</code-review-findings>"

    /// The built-in review's answer, appended to the `pr-review` input so the skill fills the form with exactly these.
    /// It quotes the diff, so it cannot be allowed to close the block early either.
    public static func make(findings: String) -> String {
        let safe = findings.replacingOccurrences(of: closingTag, with: "</code-review-findings_>")
        return "<code-review-findings>\n\(safe.trimmingCharacters(in: .whitespacesAndNewlines))\n\(closingTag)\n"
    }
}

/// The JSON object `claude -p --output-format json` prints when it finishes.
public struct ClaudeResult: Sendable {
    public let isError: Bool
    public let text: String
    public let structuredOutput: Data?
    public let usage: ClaudeUsage

    public init(data: Data) throws {
        var object = try JSONSerialization.jsonObject(with: data)
        if let events = object as? [Any], let last = events.last { object = last }
        guard let result = object as? [String: Any] else {
            throw ClaudeError.failed("Claude returned output in an unexpected format.", nil)
        }
        isError = result["is_error"] as? Bool ?? false
        text = result["result"] as? String ?? ""
        structuredOutput = result["structured_output"].flatMap { output in
            JSONSerialization.isValidJSONObject(output) ? try? JSONSerialization.data(withJSONObject: output) : nil
        }

        var usage = ClaudeUsage()
        let tokens = result["usage"] as? [String: Any] ?? [:]
        usage.inputTokens = tokens["input_tokens"] as? Int ?? 0
        usage.outputTokens = tokens["output_tokens"] as? Int ?? 0
        usage.cacheReadTokens = tokens["cache_read_input_tokens"] as? Int ?? 0
        usage.cacheWriteTokens = tokens["cache_creation_input_tokens"] as? Int ?? 0
        usage.costUSD = result["total_cost_usd"] as? Double ?? 0
        usage.durationMs = result["duration_ms"] as? Int ?? 0
        let models = result["modelUsage"] as? [String: [String: Any]] ?? [:]
        usage.model = models.max { ($0.value["costUSD"] as? Double ?? 0) < ($1.value["costUSD"] as? Double ?? 0) }?.key ?? ""
        self.usage = usage
    }

    public func review() throws -> Review {
        guard !isError else { throw ClaudeError.from(text.isEmpty ? "Claude reported an error." : text, usage: usage) }
        guard let data = structuredOutput ?? text.data(using: .utf8),
              let review = try? JSONDecoder().decode(Review.self, from: data)
        else { throw ClaudeError.failed("Claude's answer did not match the review form.", usage) }
        return review
    }
}

#if os(macOS)
/// Drives the Claude Code CLI installed on this Mac, using whatever account it is signed in to.
public struct ClaudeCLI: ReviewEngine {
    private static let candidates = ["/opt/homebrew/bin/claude", "/usr/local/bin/claude", "~/.local/bin/claude",
                                     "~/.claude/local/claude"]
    private let skill: ReviewSkill
    private let workDirectory: URL
    private let environment: [String: String]

    /// - Parameters:
    ///   - workDirectory: a folder the app owns; the skill is copied into it before each review.
    ///   - environment: the app's environment (`AppConfig.environment`); Claude gets it without the GitHub token.
    public init(skill: ReviewSkill, workDirectory: URL, environment: [String: String]) {
        self.skill = skill
        self.workDirectory = workDirectory
        self.environment = environment
        // Claude can exit before reading its input; writing to the closed pipe must fail, not end the app.
        signal(SIGPIPE, SIG_IGN)
    }

    public static var executable: String? {
        candidates.map { NSString(string: $0).expandingTildeInPath }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    public func review(input: String, schema: String, options: RunOptions, sink: RunSink?) async throws -> (Review, ClaudeUsage) {
        try installSkill()
        var input = input
        var spent = ClaudeUsage()
        if let prompt = options.codeReviewPrompt {
            let found = try await codeReview(prompt, options: options)
            input += "\n" + CodeReviewInput.make(findings: found.text)
            spent = found.usage
        }
        // No tools and only this folder's settings: the diff is untrusted, and the user's plugins are not needed.
        let arguments = ["-p", "/pr-review", "--output-format", "json", "--tools", "",
                         "--setting-sources", "project", "--json-schema", schema]
        let result = try await run(arguments, options: options, in: workDirectory, input: input, timeout: 600, sink: sink)
        return (try result.review(), spent + result.usage)
    }

    /// Claude Code's built-in review. It reads untrusted code, so the only command it may run beyond Claude Code's
    /// read-only ones is fetching this pull request's diff; every other one is refused without asking.
    private func codeReview(_ prompt: String, options: RunOptions) async throws -> ClaudeResult {
        guard let permission = options.codeReviewPermission else {
            throw ClaudeError.failed("Claude Code's /code-review takes only github.com pull requests.", nil)
        }
        let directory = workDirectory.appendingPathComponent("code-review")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Read-only commands such as `sed -n` stay allowed: Claude Code lets them through in every mode, and the
        // review needs them to page through a large diff it saved.
        let arguments = ["-p", prompt, "--output-format", "json", "--tools", "Bash",
                         "--allowedTools", permission,
                         "--permission-mode", "dontAsk", "--setting-sources", "project"]
        let result = try await run(arguments, options: options, in: directory, input: "", timeout: 900, sink: nil)
        // It says so in words when it could not read the pull request.
        if result.isError || result.text.hasPrefix("Could not read") {
            throw ClaudeError.from(result.text.isEmpty ? "Claude Code's /code-review failed." : result.text,
                                   usage: result.usage)
        }
        return result
    }

    public func models() async throws -> [ClaudeModel] {
        try FileManager.default.createDirectory(at: workDirectory, withIntermediateDirectories: true)
        // Answering `initialize` costs no tokens; with stdin closed after it, Claude exits in about a second.
        let request = #"{"type":"control_request","request_id":"models","request":{"subtype":"initialize"}}"#
        let arguments = ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
                         "--tools", "", "--setting-sources", "project", "--settings", #"{"disableAllHooks":true}"#]
        let data = try await launch(arguments, in: workDirectory, input: request + "\n", timeout: 30, sink: nil)
        guard let models = ClaudeModel.list(fromStreamJSON: data) else {
            throw ClaudeError.failed("Claude Code did not list its models.", nil)
        }
        return models
    }

    public func lesson(in directory: URL, prompt: String, options: RunOptions, sink: RunSink?) async throws -> ClaudeUsage {
        // File tools only, so nothing the lesson reads can leave the machine; edits are confined to the folder.
        let arguments = ["-p", "/teach \(prompt)", "--output-format", "json",
                         "--tools", "Read,Write,Edit,Glob,Grep", "--permission-mode", "acceptEdits"]
        let result = try await run(arguments, options: options, in: directory, input: "", timeout: 1200, sink: sink)
        guard !result.isError else {
            throw ClaudeError.from(result.text.isEmpty ? "Claude could not build the lesson." : result.text, usage: result.usage)
        }
        return result.usage
    }

    private func installSkill() throws {
        let skills = workDirectory.appendingPathComponent(".claude/skills")
        let target = skills.appendingPathComponent("pr-review")
        try FileManager.default.createDirectory(at: skills, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: target)
        try FileManager.default.copyItem(at: skill.directory, to: target)
    }

    static func claudeEnvironment(from base: [String: String]) -> [String: String] {
        var environment = base
        environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + (environment["PATH"] ?? "/usr/bin:/bin")
        // Claude has no use for the GitHub token, so it does not get one.
        environment["GH_TOKEN"] = nil
        environment["GITHUB_TOKEN"] = nil
        return environment
    }

    private func run(_ arguments: [String], options: RunOptions, in directory: URL, input: String,
                     timeout: TimeInterval, sink: RunSink?) async throws -> ClaudeResult {
        let data = try await launch(arguments + options.arguments, in: directory, input: input, timeout: timeout, sink: sink)
        return try ClaudeResult(data: data)
    }

    /// Runs Claude Code and returns what it printed.
    private func launch(_ arguments: [String], in directory: URL, input: String,
                        timeout: TimeInterval, sink: RunSink?) async throws -> Data {
        guard let executable = Self.executable else { throw ClaudeError.notInstalled }
        let environment = Self.claudeEnvironment(from: environment)

        return try await Task.detached {
            let process = Process()
            let stdin = Pipe(), stdout = Pipe()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            process.currentDirectoryURL = directory
            process.standardInput = stdin
            // To a file when there is a sink: a pipe breaks if the app quits, a file is still there afterwards.
            var outputFile: FileHandle?
            if let sink {
                try FileManager.default.createDirectory(at: sink.output.deletingLastPathComponent(),
                                                        withIntermediateDirectories: true)
                FileManager.default.createFile(atPath: sink.output.path, contents: nil)
                outputFile = try FileHandle(forWritingTo: sink.output)
            }
            process.standardOutput = outputFile ?? stdout
            process.standardError = FileHandle.nullDevice
            process.environment = environment
            try process.run()
            sink?.started(process.processIdentifier)

            let watchdog = DispatchWorkItem { if process.isRunning { process.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog)
            // Feed stdin from another thread: a large diff would otherwise block before we start reading stdout.
            DispatchQueue.global().async {
                try? stdin.fileHandleForWriting.write(contentsOf: Data(input.utf8))
                try? stdin.fileHandleForWriting.close()
            }
            var data = sink == nil ? stdout.fileHandleForReading.readDataToEndOfFile() : Data()
            process.waitUntilExit()
            watchdog.cancel()
            if let sink {
                try? outputFile?.close()
                data = (try? Data(contentsOf: sink.output)) ?? Data()
            }

            guard !data.isEmpty else {
                throw ClaudeError.failed("Claude exited with status \(process.terminationStatus) and no output.", nil)
            }
            return data
        }.value
    }
}
#endif
