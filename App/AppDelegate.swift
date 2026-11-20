import AppKit
import OmiBridge
import OmiFoundation

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private var bridge: BridgeServer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = Self.barsImage()
        let menu = NSMenu()
        menu.addItem(withTitle: "Quit Omi", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.menu = menu
        statusItem = item
        startBridge()
    }

    /// Chrome extensions connect here through omi-native-host (implementation.md Step 18).
    private func startBridge() {
        let server = BridgeServer(socketPath: AppPaths.standard.bridgeSocket.path)
        do {
            try server.start()
            bridge = server
            Task {
                for await event in server.events {
                    if case .connected(let s) = event { Log.bridge.info("Chrome profile connected: \(s.profile.email, privacy: .private)") }
                }
            }
        } catch {
            Log.bridge.error("bridge failed to start")
        }
    }

    /// Three rounded bars (short / tall / short), drawn as a template image.
    static func barsImage() -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
            let w: CGFloat = 3, gap: CGFloat = 3, heights: [CGFloat] = [6, 12, 6]
            var x = (rect.width - (w * 3 + gap * 2)) / 2
            for h in heights {
                NSBezierPath(roundedRect: NSRect(x: x, y: (rect.height - h) / 2, width: w, height: h),
                             xRadius: w / 2, yRadius: w / 2).fill()
                x += w + gap
            }
            return true
        }
        image.isTemplate = true
        return image
    }
}
