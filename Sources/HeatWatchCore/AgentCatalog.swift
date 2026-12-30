import Darwin

/// High-level category for a detected AI agent or local model runtime.
public enum AgentKind: String, Codable, CaseIterable, Equatable, Sendable {
    case codingAgent = "Coding Agent"
    case aiIDE = "AI IDE"
    case localModel = "Local Model"

    public var shortLabel: String {
        switch self {
        case .codingAgent: return "Agent"
        case .aiIDE: return "AI IDE"
        case .localModel: return "Model"
        }
    }
}

/// Canonical identity of a matched AI agent inferred solely from paths and main-thread names.
public struct AgentMatch: Equatable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let kind: AgentKind

    public init(id: String, name: String, kind: AgentKind) {
        self.id = id
        self.name = name
        self.kind = kind
    }
}

/// Zero-argument AI agent detector. Inspects only executable basenames, `.app` bundle names,
/// main-thread names set by scripts, and companion directory prefixes. Never reads command arguments, browser URLs, or credentials.
public enum AgentCatalog {
    /// Shell command that starts a coding agent. Most agents use their ID.
    public static func commandName(forAgentID id: String) -> String {
        switch id {
        case "claude-code": return "claude"
        case "gemini-cli": return "gemini"
        default: return id
        }
    }

    public static func match(
        name: String,
        app: String,
        executablePath: String?,
        applicationPath: String?,
        title: String = ""
    ) -> AgentMatch? {
        let lowerName = asciiLowercased(name)
        var lowerPath = executablePath.map(asciiLowercased) ?? ""

        return lowerPath.withUTF8 { pathBytes in
            let lowerBundle = applicationPath.map { asciiLowercased(bundleBasename(from: $0)) }
            // 0. A desktop app's own executable shares its CLI's name, such as Claude or Gemini.
            if let lowerBundle {
                if lowerBundle == lowerName, !utf8Contains(pathBytes, "/claude-code/"),
                   let bundleMatch = matchBundle(lowerBundle) {
                    return bundleMatch
                }
            }

            // 1. Standalone CLI coding agents & local model binaries take priority even if launched inside an IDE terminal.
            if let binaryMatch = matchBinary(lowerName: lowerName, pathBytes: pathBytes) {
                return binaryMatch
            }

            // Scripts under a shared runtime such as Node are known only by the title they set.
            if !title.isEmpty, let titleMatch = matchTitle(asciiLowercased(title), pathBytes: pathBytes) {
                return titleMatch
            }

            // 2. App bundles (IDEs, desktop AI apps, local LLM apps).
            if let lowerBundle {
                if let bundleMatch = matchBundle(lowerBundle) {
                    return bundleMatch
                }
            } else if !pathBytes.isEmpty {
                let lowerApp = asciiLowercased(app)
                if let appMatch = matchBundle(lowerApp) {
                    // Only match non-bundle app name when executable path confirms it belongs to that app's companion path.
                    let needles = [
                        "/application support/\(lowerApp)/",
                        "/.\(lowerApp)/",
                        "/\(lowerApp).app/"
                    ]
                    let confirmed = needles.contains { candidate in
                        var needle = candidate
                        return needle.withUTF8 { utf8Contains(pathBytes, $0) }
                    }
                    if confirmed {
                        return appMatch
                    }
                }
            }

            // 3. Companion support / data directories for background helpers & language servers.
            if !pathBytes.isEmpty, let companionMatch = matchCompanionPath(pathBytes) {
                return companionMatch
            }

            return nil
        }
    }

    private static func asciiLowercased<S: StringProtocol>(_ input: S) -> String {
        let bytes = input.utf8
        var needsLowering = false
        var allASCII = true
        for byte in bytes {
            if byte >= 0x80 {
                allASCII = false
                break
            }
            if byte >= 0x41 && byte <= 0x5A {
                needsLowering = true
            }
        }
        guard allASCII else { return input.lowercased() }
        guard needsLowering else { return String(input) }
        return String(unsafeUninitializedCapacity: bytes.count) { buffer in
            var idx = 0
            for byte in bytes {
                buffer[idx] = (byte >= 0x41 && byte <= 0x5A) ? (byte | 0x20) : byte
                idx += 1
            }
            return idx
        }
    }

    private static func bundleBasename(from path: String) -> Substring {
        var slice = path[...]
        while slice.count > 1 && slice.last == "/" {
            slice = slice.dropLast()
        }
        let lastComponent: Substring
        if let slash = slice.lastIndex(of: "/") {
            let after = slice.index(after: slash)
            lastComponent = after < slice.endIndex ? slice[after...] : slice
        } else {
            lastComponent = slice
        }
        if lastComponent.count > 4 {
            let suffixStart = lastComponent.index(lastComponent.endIndex, offsetBy: -4)
            if asciiLowercased(lastComponent[suffixStart...]) == ".app" {
                return lastComponent[..<suffixStart]
            }
        }
        return lastComponent
    }

    @inline(__always)
    private static func utf8Contains(_ haystack: UnsafeBufferPointer<UInt8>, _ needle: StaticString) -> Bool {
        let needleCount = needle.utf8CodeUnitCount
        guard needleCount > 0, haystack.count >= needleCount, let base = haystack.baseAddress else {
            return false
        }
        return memmem(base, haystack.count, needle.utf8Start, needleCount) != nil
    }

    @inline(__always)
    private static func utf8Contains(
        _ haystack: UnsafeBufferPointer<UInt8>,
        _ needle: UnsafeBufferPointer<UInt8>
    ) -> Bool {
        guard !needle.isEmpty, haystack.count >= needle.count,
              let hBase = haystack.baseAddress, let nBase = needle.baseAddress else {
            return false
        }
        return memmem(hBase, haystack.count, nBase, needle.count) != nil
    }

    private static func matchBinary(lowerName: String, pathBytes: UnsafeBufferPointer<UInt8>) -> AgentMatch? {
        // Coding agents
        if lowerName == "claude" || utf8Contains(pathBytes, "/.local/share/claude/") || utf8Contains(pathBytes, "/.claude/local/")
            || utf8Contains(pathBytes, "/claude-code/") {
            return AgentMatch(id: "claude-code", name: "Claude Code", kind: .codingAgent)
        }
        if lowerName == "codex"
            || lowerName.hasPrefix("codex-")
            || utf8Contains(pathBytes, "/@openai/codex")
            || utf8Contains(pathBytes, "/codex/bin/") {
            return AgentMatch(id: "codex", name: "Codex", kind: .codingAgent)
        }
        if lowerName == "opencode" || lowerName.hasPrefix("opencode-") {
            return AgentMatch(id: "opencode", name: "OpenCode", kind: .codingAgent)
        }
        if lowerName == "aider" || utf8Contains(pathBytes, "/aider/") {
            return AgentMatch(id: "aider", name: "Aider", kind: .codingAgent)
        }
        if lowerName == "goose" || lowerName == "goose-cli" {
            return AgentMatch(id: "goose", name: "Goose", kind: .codingAgent)
        }
        if (lowerName == "amp" && (utf8Contains(pathBytes, "/.amp/") || utf8Contains(pathBytes, "/amp/") || utf8Contains(pathBytes, "sourcegraph")))
            || lowerName == "amp-cli" {
            return AgentMatch(id: "amp", name: "Amp", kind: .codingAgent)
        }
        if lowerName == "kiro-cli" || lowerName == "qchat" {
            return AgentMatch(id: "kiro-cli", name: "Kiro CLI", kind: .codingAgent)
        }
        if lowerName == "copilot" || lowerName == "copilot-language-server" {
            return AgentMatch(id: "copilot", name: "Copilot CLI", kind: .codingAgent)
        }
        if lowerName == "gemini" || utf8Contains(pathBytes, "/gemini-cli/") {
            return AgentMatch(id: "gemini-cli", name: "Gemini CLI", kind: .codingAgent)
        }
        if lowerName == "devin" || utf8Contains(pathBytes, "/.local/share/devin/") {
            return AgentMatch(id: "devin", name: "Devin", kind: .codingAgent)
        }
        if lowerName == "agy" {
            return AgentMatch(id: "agy", name: "Antigravity CLI", kind: .codingAgent)
        }
        if lowerName == "cursor-agent" || utf8Contains(pathBytes, "/cursor-agent/") {
            return AgentMatch(id: "cursor-agent", name: "Cursor CLI", kind: .codingAgent)
        }
        if lowerName == "droid" {
            return AgentMatch(id: "droid", name: "Droid", kind: .codingAgent)
        }
        if lowerName == "pi" {
            return AgentMatch(id: "pi", name: "Pi", kind: .codingAgent)
        }
        // Installs run a versioned file, such as `agent-host-2.0.25-macos-aarch64`, behind the `grok` and `agent` links.
        if lowerName == "grok" || lowerName == "xai-grok-pager"
            || utf8Contains(pathBytes, "/.grok/bin/") || utf8Contains(pathBytes, "/.grok/downloads/")
            || utf8Contains(pathBytes, "/@xai-official/grok") {
            return AgentMatch(id: "grok", name: "Grok Build", kind: .codingAgent)
        }
        if lowerName == "crush" {
            return AgentMatch(id: "crush", name: "Crush", kind: .codingAgent)
        }

        // Embedded IDE agent language servers
        if lowerName.hasPrefix("language_server_macos") {
            if utf8Contains(pathBytes, "antigravity") {
                return AgentMatch(id: "antigravity", name: "Antigravity", kind: .aiIDE)
            }
            if utf8Contains(pathBytes, "windsurf") || utf8Contains(pathBytes, "codeium") {
                return AgentMatch(id: "windsurf", name: "Windsurf", kind: .aiIDE)
            }
            if utf8Contains(pathBytes, "cursor") {
                return AgentMatch(id: "cursor", name: "Cursor", kind: .aiIDE)
            }
        }

        // Local LLM runtimes
        if lowerName == "ollama" || lowerName == "ollama_llama_server" || lowerName == "ollama-runner"
            || utf8Contains(pathBytes, "/ollama.app/") || utf8Contains(pathBytes, "/.ollama/") {
            return AgentMatch(id: "ollama", name: "Ollama", kind: .localModel)
        }
        if lowerName == "llama-server" || lowerName == "llama-cli" || lowerName == "llama-bench"
            || (lowerName == "main" && utf8Contains(pathBytes, "/llama.cpp/")) {
            return AgentMatch(id: "llama-cpp", name: "llama.cpp", kind: .localModel)
        }
        if lowerName == "mlx_lm.server" || lowerName == "mlx_lm.generate" || lowerName == "mlx-lm"
            || utf8Contains(pathBytes, "/mlx-lm/") || utf8Contains(pathBytes, "/mlx_lm/") {
            return AgentMatch(id: "mlx", name: "MLX", kind: .localModel)
        }
        if lowerName == "vllm" || utf8Contains(pathBytes, "/vllm/") {
            return AgentMatch(id: "vllm", name: "vLLM", kind: .localModel)
        }
        if lowerName == "lms" || utf8Contains(pathBytes, "/.lmstudio/") || utf8Contains(pathBytes, "/.cache/lm-studio/") {
            return AgentMatch(id: "lm-studio", name: "LM Studio", kind: .localModel)
        }

        return nil
    }

    private static func matchTitle(_ lowerTitle: String, pathBytes: UnsafeBufferPointer<UInt8>) -> AgentMatch? {
        // A plain `hermes` executable can also be the React Native engine, so only the title counts.
        if lowerTitle == "hermes" {
            return AgentMatch(id: "hermes", name: "Hermes", kind: .codingAgent)
        }
        return matchBinary(lowerName: lowerTitle, pathBytes: pathBytes)
    }

    private static func matchBundle(_ lowerBundle: String) -> AgentMatch? {
        switch lowerBundle {
        case "antigravity":
            return AgentMatch(id: "antigravity", name: "Antigravity", kind: .aiIDE)
        case "cursor":
            return AgentMatch(id: "cursor", name: "Cursor", kind: .aiIDE)
        case "windsurf":
            return AgentMatch(id: "windsurf", name: "Windsurf", kind: .aiIDE)
        case "claude":
            return AgentMatch(id: "claude-desktop", name: "Claude Desktop", kind: .aiIDE)
        case "chatgpt":
            return AgentMatch(id: "chatgpt", name: "ChatGPT", kind: .aiIDE)
        case "gemini":
            return AgentMatch(id: "gemini", name: "Gemini", kind: .aiIDE)
        case "opencode":
            return AgentMatch(id: "opencode", name: "OpenCode", kind: .codingAgent)
        case "devin":
            return AgentMatch(id: "devin", name: "Devin", kind: .codingAgent)
        case "zed":
            return AgentMatch(id: "zed", name: "Zed", kind: .aiIDE)
        case "kiro":
            return AgentMatch(id: "kiro", name: "Kiro", kind: .aiIDE)
        case "trae":
            return AgentMatch(id: "trae", name: "Trae", kind: .aiIDE)
        case "lm studio":
            return AgentMatch(id: "lm-studio", name: "LM Studio", kind: .localModel)
        case "ollama":
            return AgentMatch(id: "ollama", name: "Ollama", kind: .localModel)
        case "jan":
            return AgentMatch(id: "jan", name: "Jan", kind: .localModel)
        case "anythingllm":
            return AgentMatch(id: "anythingllm", name: "AnythingLLM", kind: .localModel)
        default:
            return nil
        }
    }

    private static func matchCompanionPath(_ pathBytes: UnsafeBufferPointer<UInt8>) -> AgentMatch? {
        if utf8Contains(pathBytes, "/application support/antigravity/") || utf8Contains(pathBytes, "/.antigravity/") {
            return AgentMatch(id: "antigravity", name: "Antigravity", kind: .aiIDE)
        }
        if utf8Contains(pathBytes, "/application support/cursor/") || utf8Contains(pathBytes, "/.cursor/") {
            return AgentMatch(id: "cursor", name: "Cursor", kind: .aiIDE)
        }
        if utf8Contains(pathBytes, "/application support/windsurf/") || utf8Contains(pathBytes, "/.windsurf/") || utf8Contains(pathBytes, "/.codeium/") {
            return AgentMatch(id: "windsurf", name: "Windsurf", kind: .aiIDE)
        }
        if utf8Contains(pathBytes, "/application support/claude/") {
            return AgentMatch(id: "claude-desktop", name: "Claude Desktop", kind: .aiIDE)
        }
        if utf8Contains(pathBytes, "/application support/lm studio/") {
            return AgentMatch(id: "lm-studio", name: "LM Studio", kind: .localModel)
        }
        return nil
    }
}
