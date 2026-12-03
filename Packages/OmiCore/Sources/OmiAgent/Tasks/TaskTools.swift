import Foundation
import OmiLLM

/// `task.start` / `task.status` / `task.cancel`: long work in the background while the owner keeps talking.
enum TaskPack {
    static let all: [ToolDefinition] = [start, status, cancel]

    static let start = ToolDefinition(
        name: "task.start",
        description: "Hand a long or multi-step job to a background worker that plans, uses every tool, checks each step and "
            + "reports back (e.g. 'open my GitHub, open nument-mac and tell me the 7th commit', 'find the invoice PDF and "
            + "WhatsApp it to Rahul', 'go through my unread mail and add reminders'). Use it for 4+ steps or several apps. "
            + "Never for a question one to three calls answer (a calendar check, one chat, a search, time until an event, the "
            + "last commit): do those yourself now. Write the goal fully, with names and details from the conversation.",
        schema: .object([.init("goal", .string(description: "The whole job in one or two sentences"))]),
        risk: .safe, timeout: .seconds(5), pack: .core, sideEffects: true
    ) { args, ctx in
        guard let runner = ctx.services.backgroundTasks else { return .fail("I'm already working on this as a background task.") }
        let goal = try ToolKit.required(args, "goal")
        switch await runner.start(goal: goal, live: ctx.live) {
        case .success: return .ok("On it. I'll tell you when it's done.")
        case .failure(.busy(let goals)):
            return .fail("I'm already doing \(goals.count) things: \(goals.joined(separator: "; ")). Cancel one first?")
        case .failure(.unavailable): return .fail("Background tasks aren't available right now.")
        }
    }

    static let status = ToolDefinition(
        name: "task.status",
        description: "What the background tasks are doing ('status?', 'how's it going?', 'is it done?').",
        schema: .object([]), risk: .safe, timeout: .seconds(5), pack: .core
    ) { _, ctx in
        guard let runner = ctx.services.backgroundTasks else { return .fail("No background tasks here.") }
        let recent = await runner.recent
        guard !recent.isEmpty else { return .ok("Nothing is running in the background.") }
        let lines = recent.reversed().prefix(3).map { t -> String in
            switch t.status {
            case .running: return "Still on \(short(t.goal)): \(t.progress.lowercased())."
            case .done: return "Done with \(short(t.goal)): \(t.result ?? "")"
            case .failed: return "Couldn't finish \(short(t.goal)). \(t.result ?? "")"
            case .cancelled: return "Stopped \(short(t.goal))."
            }
        }
        return .ok(lines.joined(separator: " "))
    }

    static let cancel = ToolDefinition(
        name: "task.cancel",
        description: "Stop a background task ('cancel that task', 'stop the GitHub thing'). Default: the newest running one.",
        schema: .object([.init("which", .string(description: "Words from the task's goal"), required: false)]),
        risk: .safe, timeout: .seconds(5), pack: .core, sideEffects: true
    ) { args, ctx in
        guard let runner = ctx.services.backgroundTasks else { return .fail("No background tasks here.") }
        let running = await runner.running
        var id: String?
        if let which = args.string("which")?.lowercased(), !which.isEmpty {
            id = running.first { $0.goal.lowercased().contains(which) }?.id
        }
        guard let stopped = await runner.cancel(id: id) else { return .ok("Nothing is running in the background.") }
        return .ok("Stopped \(short(stopped.goal)).")
    }

    static func short(_ goal: String) -> String {
        let g = goal.trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        return g.count > 60 ? String(g.prefix(60)) + "…" : g
    }
}
