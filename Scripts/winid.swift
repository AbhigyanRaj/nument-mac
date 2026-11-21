import CoreGraphics
import Foundation
// Usage: winid <pid>  -> prints "id width height" for on-screen windows of that pid, largest first (Scripts/mock-shot.sh)
let pid = Int32(CommandLine.arguments[1])!
let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as! [[String: Any]]
var out: [(Int, Double, Double)] = []
for w in list where (w[kCGWindowOwnerPID as String] as? Int32) == pid {
    let b = w[kCGWindowBounds as String] as! [String: Double]
    out.append((w[kCGWindowNumber as String] as! Int, b["Width"]!, b["Height"]!))
}
for o in out.sorted(by: { $0.1 * $0.2 > $1.1 * $1.2 }) { print(o.0, Int(o.1), Int(o.2)) }
