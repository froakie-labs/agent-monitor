import Foundation

/// Returns the agent when this process is one of an agent's own processes, else nil.
public func classify(_ command: String) -> Agent? {
    let exe = command.components(separatedBy: " --").first ?? command
    let base = basename(exe.split(separator: " ", maxSplits: 1).first.map(String.init) ?? exe)
    if base == "claude" || exe.contains("/claude/versions/") { return Agent("Claude Code", .cli) }
    if exe.contains("/Claude.app/") { return Agent("Claude Desktop", .app) }
    if exe.contains("/.codex/") || base == "codex" || base == "codex-code-mode-host" {
        return Agent("Codex", .app)
    }
    if base == "cursor-agent" { return Agent("Cursor", .cli) }
    if exe.contains("/Cursor.app/") || exe.hasPrefix("Cursor Helper") { return Agent("Cursor", .app) }
    if exe.contains("/Antigravity") { return Agent("Antigravity", .app) }
    if exe.contains("/Windsurf.app/") || exe.contains("/Windsurf - Next.app/") || exe.hasPrefix("Windsurf Helper") {
        return Agent("Windsurf", .app)
    }
    return cliAgent(program(command))
}

private func cliAgent(_ program: String) -> Agent? {
    // Gemini CLI's entry point, when it is run by its full path instead of the `gemini` link.
    if program.hasSuffix("/@google/gemini-cli/dist/index.js") { return Agent("Gemini CLI", .cli) }
    switch basename(program) {
    case "hermes", "hermes_cli.main": return Agent("Hermes", .cli)
    case "droid": return Agent("Droid", .cli)
    case "opencode", ".opencode": return Agent("OpenCode", .cli)
    case "gemini", "gemini.js": return Agent("Gemini CLI", .cli)
    case "aider": return Agent("Aider", .cli)
    default: return nil
    }
}

/// What a command line really runs. Gemini CLI, Aider and Hermes are scripts, so their processes
/// look like "node --flag /opt/homebrew/bin/gemini" or "python -m aider"; for those this is the
/// script or module, not the interpreter.
func program(_ command: String) -> String {
    let words = command.split(separator: " ").map(String.init)
    guard let first = words.first else { return command }
    let base = basename(first).lowercased()
    guard base == "node" || base == "bun" || base.hasPrefix("python") else { return first }
    for (i, word) in words.enumerated().dropFirst() {
        if word == "-c" || word == "-e" { return first }
        if word == "-m" { return i + 1 < words.count ? words[i + 1] : first }
        if !word.hasPrefix("-") { return word }
    }
    return first
}

func basename(_ path: String) -> String {
    let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
    return trimmed.split(separator: "/").last.map(String.init) ?? trimmed
}

/// Folders inside a repo where agents and people keep its git worktrees.
private let worktreeFolders = ["/.claude/worktrees/", "/.gemini/worktrees/", "/.worktrees/"]

public func shortPath(_ path: String?, home: String = NSHomeDirectory()) -> String {
    guard let path, !path.isEmpty, path != "/" else { return "" }
    if let range = worktreeFolders.lazy.compactMap({ path.range(of: $0) }).first {
        return "\(basename(String(path[..<range.lowerBound]))) (worktree)"
    }
    if path == home { return "~" }
    let base = basename(path)
    return base.isEmpty ? path : base
}

/// "node /a/b/vitest.mjs run --watch" -> "node vitest.mjs run"
public func shortCommand(_ command: String, limit: Int = 48) -> String {
    // App executables have spaces in their paths ("…/Vibe Helper (Renderer).app/Contents/MacOS/…"),
    // so word-splitting them gives garbage; use the executable name instead.
    if let r = command.range(of: ".app/Contents/MacOS/") {
        let name = command[r.upperBound...].components(separatedBy: " -").first ?? ""
        return name.count <= limit ? name : String(name.prefix(limit - 1)) + "…"
    }
    let words = command.split(separator: " ").map(String.init)
    guard let first = words.first else { return command }
    let args = words.dropFirst().filter { !$0.hasPrefix("-") }.prefix(3)
        .map { $0.hasPrefix("/") ? basename($0) : $0 }
    let text = ([basename(first)] + args).joined(separator: " ")
    return text.count <= limit ? text : String(text.prefix(limit - 1)) + "…"
}
