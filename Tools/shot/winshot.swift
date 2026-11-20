// Captures only the windows owned by a given app (default "Omi") — never the whole screen.
// Usage: swift Tools/shot/winshot.swift <out.png> [ownerName] [minWidth]
import AppKit
import CoreGraphics
let out = CommandLine.arguments[1]
let owner = CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : "Omi"
let minW = CommandLine.arguments.count > 3 ? Double(CommandLine.arguments[3]) ?? 200 : 200
let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
let wins = list.filter { ($0[kCGWindowOwnerName as String] as? String) == owner }
    .filter { (($0[kCGWindowBounds as String] as? [String: Double])?["Width"] ?? 0) >= minW }
let pick = ProcessInfo.processInfo.environment["SHOT_SMALLEST"] != nil ? wins.min { (($0[kCGWindowBounds as String] as? [String: Double])?["Width"] ?? 0) < (($1[kCGWindowBounds as String] as? [String: Double])?["Width"] ?? 0) } : wins.first
guard let w = pick, let id = w[kCGWindowNumber as String] as? CGWindowID else { print("no window"); exit(1) }
let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
p.arguments = ["-x", "-o", "-l\(id)", out]; try p.run(); p.waitUntilExit(); print("saved \(out)")
