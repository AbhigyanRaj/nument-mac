import ApplicationServices
import Foundation
import OmiLLM
import Vision

/// "What's on my screen?" (`screen.read`): the front window as text, cheapest layer first. Chrome tabs → readable
/// page text + fields; native apps → AX texts and controls; nearly empty AX (canvas apps) → one cheap vision call.
extension ComputerAgent {
    public struct ScreenRead: Sendable, Equatable {
        public var ok: Bool
        public var text: String
        public var layer: PerceptionLayer
        public var costINR: Double
        /// false = little was readable (no Screen Recording), so the text may miss most of the window.
        public var whole: Bool = true
    }

    public func read(app: String? = nil, maxChars: Int = 6_000) async -> ScreenRead {
        do {
            let target: TargetApp
            if let app, !app.isEmpty {
                guard let t = AppTargeting.running(named: app) else { return ScreenRead(ok: false, text: "\(app) isn't open.", layer: .ax, costINR: 0) }
                target = t
            } else {
                guard let t = AppTargeting.frontmost() else { return ScreenRead(ok: false, text: "Nothing is in front.", layer: .ax, costINR: 0) }
                target = t
            }
            if target.isChrome, let ch = deps.browser?.channel(profileEmail: nil) {
                let args = try JSONSerialization.data(withJSONObject: ["maxChars": maxChars])
                if let data = try? await ch.call("page.read", args: args, timeout: .seconds(6)),
                   let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    let title = o["title"] as? String ?? "", url = o["url"] as? String ?? "", text = o["text"] as? String ?? ""
                    return ScreenRead(ok: true, text: "Chrome · \(title) · \(url)\n\n\(text)", layer: .dom, costINR: 0)
                }
            }
            guard AXIsProcessTrusted() else { throw ComputerError.permission("Accessibility") }
            let obs = try AXPerceiver(budget: .milliseconds(250)).perceive(target, handles: AXHandleTable())
            if obs.contentElementCount + obs.texts.count >= 4 {
                return ScreenRead(ok: true, text: obs.render(maxChars: maxChars), layer: .ax, costINR: 0)
            }
            guard ScreenCapture.hasPermission else {
                ScreenCapture.requestPermission()
                return ScreenRead(ok: true, text: obs.render(maxChars: maxChars)
                    + "\n(Little is readable here. Allow Screen Recording for Omi so I can look at the window.)", layer: .ax, costINR: 0,
                    whole: false)
            }
            let shot = try await VisionPerceiver.perceive(target, base: obs)
            guard let img = shot.screenshot else { throw ComputerError.permission("Screen Recording") }
            // On-device text recognition first: free, private, ~0.2 s. A model only looks when there's little text.
            let lines = await OCR.lines(in: img.data)
            if lines.joined(separator: " ").split(separator: " ").count >= 12 {
                let text = "\(target.name) (text read from the window)\n" + lines.joined(separator: "\n")
                return ScreenRead(ok: true, text: String(text.prefix(maxChars)), layer: .ocr, costINR: 0)
            }
            let req = LLMRequest(job: config.visionJob, messages: [
                .system("Describe this app window for its owner in plain text: what app and view it is, the main content (quote important text, numbers, names), and the main buttons. Max 150 words. No em or en dashes."),
                Message(role: .user, parts: [.text("App: \(target.name)"), .image(png: img.data, detail: .high)]),
            ], maxOutputTokens: 500, taskID: "screen-read", maskedExcerpt: "screen.read vision")
            let before = await deps.llm.ledger?.spent(taskID: "screen-read") ?? 0
            let c = try await deps.llm.complete(req)
            let after = await deps.llm.ledger?.spent(taskID: "screen-read") ?? before
            return ScreenRead(ok: true, text: c.text, layer: .vision, costINR: after - before)
        } catch let e as ComputerError {
            return ScreenRead(ok: false, text: e.message, layer: .ax, costINR: 0)
        } catch {
            return ScreenRead(ok: false, text: "I couldn't read the screen.", layer: .ax, costINR: 0)
        }
    }
}

/// On-device text recognition (Apple Vision): the lines of text in an image, top to bottom.
public enum OCR {
    public static func lines(in imageData: Data, minConfidence: Float = 0.4) async -> [String] {
        await Task.detached(priority: .userInitiated) {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true
            request.automaticallyDetectsLanguage = true
            let handler = VNImageRequestHandler(data: imageData, options: [:])
            guard (try? handler.perform([request])) != nil, let results = request.results else { return [] }
            return results
                .sorted { $0.boundingBox.maxY > $1.boundingBox.maxY }   // Vision's origin is bottom-left
                .compactMap { $0.topCandidates(1).first }
                .filter { $0.confidence >= minConfidence }
                .map(\.string)
        }.value
    }
}
