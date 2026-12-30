import Foundation

/// Single label/value metric pair for the per-agent optimization advisor.
public struct AgentMetric: Identifiable, Equatable, Sendable {
    public let label: String
    public let value: String
    public var id: String { label }

    public init(label: String, value: String) {
        self.label = label
        self.value = value
    }
}

/// Concrete, non-destructive optimization recommendation for an AI agent or local model.
public struct AgentAdviceItem: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let detail: String

    public init(id: String, title: String, detail: String) {
        self.id = id
        self.title = title
        self.detail = detail
    }
}

/// Pure, chip-aware thermal optimization report derived from live telemetry without inspecting user configs or args.
public struct AgentOptimizationReport: Equatable, Sendable {
    public let agentID: String
    public let agentName: String
    public let kind: AgentKind
    public let headline: String
    public let metrics: [AgentMetric]
    public let observedPatterns: [String]
    public let recommendations: [AgentAdviceItem]
    public let recommendedWorkers: Int
    public let guardrailSnippetTitle: String
    public let guardrailSnippet: String

    public init(
        agentID: String,
        agentName: String,
        kind: AgentKind,
        headline: String,
        metrics: [AgentMetric],
        observedPatterns: [String],
        recommendations: [AgentAdviceItem],
        recommendedWorkers: Int,
        guardrailSnippetTitle: String,
        guardrailSnippet: String
    ) {
        self.agentID = agentID
        self.agentName = agentName
        self.kind = kind
        self.headline = headline
        self.metrics = metrics
        self.observedPatterns = observedPatterns
        self.recommendations = recommendations
        self.recommendedWorkers = recommendedWorkers
        self.guardrailSnippetTitle = guardrailSnippetTitle
        self.guardrailSnippet = guardrailSnippet
    }
}

/// Pure optimization advisor turning live Snapshot + AgentContributor + ThermalBudget readings into
/// chip-scaled concurrency caps, config guidance, and copyable guardrail snippets.
public enum AgentAdvisor {
    private static let runCommand = "heatwatch run --throttle-temp \(Int(ThermalAssessment.throttleTemperature)) --max-temp \(Int(ThermalAssessment.pauseTemperature))"

    public static func analyze(
        agent: AgentContributor,
        snapshot: Snapshot,
        isThrottled: Bool = false
    ) -> AgentOptimizationReport {
        let safeWorkers = ThermalAssessment.sustainedWorkers(for: snapshot)
        let effectiveCPU = agent.effectiveCPU.isFinite ? max(0, agent.effectiveCPU) : 0

        var metrics: [AgentMetric] = [
            AgentMetric(label: "Type", value: agent.kind.rawValue),
            AgentMetric(label: "CPU avg", value: String(format: "%.0f%%", effectiveCPU)),
            AgentMetric(label: "Processes", value: "\(agent.processCount)")
        ]
        let memText = agent.memoryMB >= 1024
            ? String(format: "%.1f GB", Double(agent.memoryMB) / 1024.0)
            : "\(agent.memoryMB) MB"
        if agent.memoryMB > 0 {
            metrics.append(AgentMetric(label: "Memory", value: memText))
        }
        if agent.diskMBPerSec >= 1.0 {
            metrics.append(AgentMetric(label: "Disk I/O", value: String(format: "%.1f MB/s", agent.diskMBPerSec)))
        }
        metrics.append(AgentMetric(label: "Safe cap", value: "\(safeWorkers) workers"))

        let highMemPressure = snapshot.memoryPressure.isElevated
        var patterns: [String] = []
        if agent.processCount >= max(4, snapshot.cpuCores) || effectiveCPU >= 150 {
            let cpuInt = ThermalAssessment.safeInt(effectiveCPU) ?? Int.max
            patterns.append("High worker fan-out (\(agent.processCount) procs, \(cpuInt)% CPU).")
        }
        if agent.burnSeconds.isFinite && agent.burnSeconds >= 120 {
            let mins = max(1, ThermalAssessment.safeInt(agent.burnSeconds / 60) ?? Int.max)
            patterns.append("Sustained heavy CPU activity for ~\(mins)m.")
        }
        if highMemPressure && agent.memoryMB >= 1024 {
            patterns.append("Large footprint (\(memText)) during \(snapshot.memoryPressure.rawValue.lowercased()) memory pressure.")
        } else if agent.kind == .localModel && agent.memoryMB >= 4096 {
            patterns.append("Loaded local model holds ~\(String(format: "%.1f", Double(agent.memoryMB) / 1024.0)) GB RAM.")
        }
        if agent.isOrphaned {
            patterns.append("Detached background child worker still burning CPU.")
        }
        if snapshot.thermalState.isElevated {
            patterns.append("Active while macOS heat pressure is \(snapshot.thermalState.rawValue.lowercased()).")
        } else if let cpuTemp = ThermalAssessment.validTemperature(snapshot.cpuTemperature),
                  cpuTemp >= HeatStatus.hotThreshold {
            patterns.append("Active while CPU is hot (\(Int(cpuTemp.rounded()))°C).")
        }
        if isThrottled {
            patterns.append("Currently shifted to Efficiency cores (PRIO_DARWIN_BG).")
        }
        if patterns.isEmpty {
            patterns.append("Light activity right now. Likely heat contributor only during heavy bursts.")
        }

        let headline: String = {
            if isThrottled {
                return "Shifted to Efficiency cores to reduce heat without stopping active work."
            }
            if agent.isOrphaned {
                return "Detached child worker detected. Clean up or cap background concurrency."
            }
            if effectiveCPU >= 100 || agent.burnSeconds >= 120 {
                return "Likely major heat contributor. Cap parallel workers to \(safeWorkers) or shift to E-cores."
            }
            if highMemPressure && agent.memoryMB >= 1024 {
                return "High memory pressure. Limit concurrent models or workspace watchers."
            }
            return "Healthy thermal headroom. Use a \(safeWorkers)-worker cap to prevent sudden spikes."
        }()

        let recommendations = buildRecommendations(
            agent: agent,
            snapshot: snapshot,
            safeWorkers: safeWorkers,
            isThrottled: isThrottled
        )
        let (snippetTitle, snippet) = buildGuardrailSnippet(agent: agent, safeWorkers: safeWorkers)

        return AgentOptimizationReport(
            agentID: agent.id,
            agentName: agent.name,
            kind: agent.kind,
            headline: headline,
            metrics: metrics,
            observedPatterns: patterns,
            recommendations: recommendations,
            recommendedWorkers: safeWorkers,
            guardrailSnippetTitle: snippetTitle,
            guardrailSnippet: snippet
        )
    }

    private static func buildRecommendations(
        agent: AgentContributor,
        snapshot: Snapshot,
        safeWorkers: Int,
        isThrottled: Bool
    ) -> [AgentAdviceItem] {
        var items: [AgentAdviceItem] = []

        if !isThrottled {
            items.append(AgentAdviceItem(
                id: "ecores",
                title: "Shift tree to Efficiency cores",
                detail: "Moves \(agent.name) and child workers to E-cores + background I/O without dropping streams."
            ))
        }

        switch agent.id {
        case "claude-code":
            items.append(AgentAdviceItem(
                id: "claude-hook",
                title: "Gate Bash builds with PreToolUse hook",
                detail: "Wire scripts/guardrails/heatwatch-claude-hook.sh so heavy builds wait or cap at \(safeWorkers) workers."
            ))
            items.append(AgentAdviceItem(
                id: "claude-subagents",
                title: "Cap concurrent builds & subagents",
                detail: "Pass MAKEFLAGS=-j\(safeWorkers) and CARGO_BUILD_JOBS=\(safeWorkers); avoid >2 concurrent test suites."
            ))

        case "ollama":
            items.append(AgentAdviceItem(
                id: "ollama-env",
                title: "Limit parallel model slots",
                detail: "Set OLLAMA_NUM_PARALLEL=1, OLLAMA_MAX_LOADED_MODELS=1, and OLLAMA_KEEP_ALIVE=5m."
            ))
            items.append(AgentAdviceItem(
                id: "ollama-ctx",
                title: "Trim context size under pressure",
                detail: "Lower num_ctx (4096–8192) or use Q4_K_M quantization to reduce unified-memory and GPU heat."
            ))

        case "llama-cpp", "lm-studio", "mlx", "vllm", "jan", "anythingllm":
            items.append(AgentAdviceItem(
                id: "llm-threads",
                title: "Cap inference threads to \(safeWorkers)",
                detail: "Cap inference threads to \(safeWorkers) and keep one loaded model to curb sustained die heat."
            ))
            items.append(AgentAdviceItem(
                id: "llm-wrapper",
                title: "Supervise runs with heatwatch run",
                detail: "Launch local runs under \(runCommand) for automatic cooldowns."
            ))

        default:
            switch agent.kind {
            case .codingAgent:
                items.append(AgentAdviceItem(
                    id: "cli-wrapper",
                    title: "Wrap sessions in heatwatch run",
                    detail: "Run under \(runCommand) to shift hot builds to E-cores and pause above the limit."
                ))
                items.append(AgentAdviceItem(
                    id: "cli-jobs",
                    title: "Cap build & test concurrency to \(safeWorkers)",
                    detail: "Export MAKEFLAGS=-j\(safeWorkers), CARGO_BUILD_JOBS=\(safeWorkers), and --maxWorkers=\(safeWorkers)."
                ))

            case .aiIDE:
                items.append(AgentAdviceItem(
                    id: "ide-workers",
                    title: "Cap parallel subagents & test workers",
                    detail: "Limit background builds/tests to \(safeWorkers) workers and point agents to skills/heatwatch/SKILL.md."
                ))
                items.append(AgentAdviceItem(
                    id: "ide-watchers",
                    title: "Exclude build artifacts from file indexing",
                    detail: "Ignore .build, node_modules, dist, and .next in workspace settings to cut language-server CPU."
                ))

            case .localModel:
                items.append(AgentAdviceItem(
                    id: "model-cap",
                    title: "Limit loaded models & threads",
                    detail: "Keep 1 loaded model and cap CPU threads at \(safeWorkers) workers."
                ))
            }
        }

        if snapshot.charging == true, let batt = ThermalAssessment.validTemperature(snapshot.batteryTemperature),
           batt >= 38 {
            items.insert(AgentAdviceItem(
                id: "charging-heat",
                title: "Avoid peak bursts while fast-charging",
                detail: "Battery is warm while charging; E-core mode lowers combined chassis heat."
            ), at: min(1, items.count))
        }

        return Array(items.prefix(3))
    }

    private static func buildGuardrailSnippet(agent: AgentContributor, safeWorkers: Int) -> (String, String) {
        switch agent.id {
        case "claude-code":
            let snippet = """
            # Thermal caps for Claude Code (HeatWatch)
            export MAKEFLAGS="-j\(safeWorkers)"
            export CARGO_BUILD_JOBS="\(safeWorkers)"
            # Run with active thermal cruise control:
            \(runCommand) -- claude
            """
            return ("Copy Claude Code Guardrail", snippet)

        case "ollama":
            let snippet = """
            # Thermal-friendly Ollama defaults (HeatWatch)
            launchctl setenv OLLAMA_NUM_PARALLEL 1
            launchctl setenv OLLAMA_MAX_LOADED_MODELS 1
            launchctl setenv OLLAMA_KEEP_ALIVE 5m
            """
            return ("Copy Ollama Config", snippet)

        case "codex":
            let snippet = """
            # Thermal caps for Codex CLI (HeatWatch)
            export MAKEFLAGS="-j\(safeWorkers)"
            export CARGO_BUILD_JOBS="\(safeWorkers)"
            \(runCommand) -- codex
            """
            return ("Copy Codex Guardrail", snippet)

        default:
            if agent.kind == .localModel {
                let snippet = """
                # Thermal-governed local model launch (HeatWatch)
                \(runCommand) -- llama-server -t \(safeWorkers)
                """
                return ("Copy Model Guardrail", snippet)
            }
            let cmd = agent.kind == .codingAgent ? AgentCatalog.commandName(forAgentID: agent.id) : "your-command"
            let snippet = """
            # Thermal-safe agent environment (HeatWatch)
            export MAKEFLAGS="-j\(safeWorkers)"
            export CARGO_BUILD_JOBS="\(safeWorkers)"
            export UV_THREADPOOL_SIZE="\(safeWorkers)"
            \(runCommand) -- \(cmd)
            """
            return ("Copy Guardrail Setup", snippet)
        }
    }
}
