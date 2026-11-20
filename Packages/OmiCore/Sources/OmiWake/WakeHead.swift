import Accelerate
import Foundation

/// Model card shipped next to the weights (`WakeHead.json`), written by `Tools/wake/train.py`.
struct WakeHeadSpec: Codable, Sendable {
    struct Layer: Codable, Sendable {
        var type: String          // "linear" | "layernorm" | "relu" | "sigmoid"
        var inputs: Int?
        var outputs: Int?
        var dim: Int?
        var eps: Float?
    }
    /// Sensitivity (0…1) → threshold per output, linearly interpolated between rows.
    struct Operating: Codable, Sendable {
        var sensitivity: Float
        var omi: Float
        var hey: Float
    }
    var version: Int
    var window: Int               // embeddings per classifier input (16)
    var embeddingDim: Int         // 96
    var outputs: [String]         // ["omi", "hey"]
    var layers: [Layer]
    /// Index into `layers` after which activations are the "voice template" features used by calibration.
    var templateLayer: Int
    var operating: [Operating]
    var smoothing: Int            // scores averaged over this many 80 ms steps
    var refractoryMs: Int
    var trainedOn: String?
}

/// Tiny MLP interpreter (Accelerate). Input: `window × embeddingDim` floats, oldest embedding first.
struct WakeHead {
    let spec: WakeHeadSpec
    private var params: [[Float]] = []   // per layer: weights then bias (linear) or gamma then beta (layernorm)
    private var a: [Float]
    private var b: [Float]

    init(spec: WakeHeadSpec, weights: Data) throws {
        self.spec = spec
        var floats = [Float](repeating: 0, count: weights.count / 4)
        _ = floats.withUnsafeMutableBytes { weights.copyBytes(to: $0) }
        var at = 0
        var width = spec.window * spec.embeddingDim, maxWidth = width
        for l in spec.layers {
            switch l.type {
            case "linear":
                guard let i = l.inputs, let o = l.outputs, i == width else { throw WakeWordError.badModel("linear shape") }
                guard at + i * o + o <= floats.count else { throw WakeWordError.badModel("weights too short") }
                params.append(Array(floats[at..<(at + i * o + o)]))
                at += i * o + o
                width = o
                maxWidth = max(maxWidth, o)
            case "layernorm":
                guard let d = l.dim, d == width, at + 2 * d <= floats.count else { throw WakeWordError.badModel("layernorm shape") }
                params.append(Array(floats[at..<(at + 2 * d)]))
                at += 2 * d
            case "relu", "sigmoid":
                params.append([])
            default:
                throw WakeWordError.badModel("unknown layer \(l.type)")
            }
        }
        guard at == floats.count, width == spec.outputs.count else { throw WakeWordError.badModel("weights/outputs mismatch") }
        a = [Float](repeating: 0, count: maxWidth)
        b = [Float](repeating: 0, count: maxWidth)
    }

    /// Runs the network; returns the outputs and (optionally) the template features.
    mutating func run(_ input: UnsafePointer<Float>, template: UnsafeMutablePointer<[Float]>? = nil) -> [Float] {
        var width = spec.window * spec.embeddingDim
        a.withUnsafeMutableBufferPointer { $0.baseAddress!.update(from: input, count: width) }
        for (idx, l) in spec.layers.enumerated() {
            let p = params[idx]
            switch l.type {
            case "linear":
                let i = l.inputs!, o = l.outputs!
                p.withUnsafeBufferPointer { w in
                    a.withUnsafeBufferPointer { x in
                        b.withUnsafeMutableBufferPointer { y in
                            vDSP_mmul(w.baseAddress!, 1, x.baseAddress!, 1, y.baseAddress!, 1, vDSP_Length(o), 1, vDSP_Length(i))
                            vDSP_vadd(y.baseAddress!, 1, w.baseAddress! + i * o, 1, y.baseAddress!, 1, vDSP_Length(o))
                        }
                    }
                }
                swap(&a, &b)
                width = o
            case "layernorm":
                let d = width, eps = l.eps ?? 1e-5
                a.withUnsafeMutableBufferPointer { x in
                    var mean: Float = 0, sd: Float = 0
                    vDSP_normalize(x.baseAddress!, 1, x.baseAddress!, 1, &mean, &sd, vDSP_Length(d))
                    // vDSP_normalize divides by the population std; LayerNorm divides by sqrt(var + eps)
                    var k = sd / (sd * sd + eps).squareRoot()
                    vDSP_vsmul(x.baseAddress!, 1, &k, x.baseAddress!, 1, vDSP_Length(d))
                    p.withUnsafeBufferPointer { g in
                        vDSP_vma(x.baseAddress!, 1, g.baseAddress!, 1, g.baseAddress! + d, 1, x.baseAddress!, 1, vDSP_Length(d))
                    }
                }
            case "relu":
                var zero: Float = 0
                a.withUnsafeMutableBufferPointer { vDSP_vthr($0.baseAddress!, 1, &zero, $0.baseAddress!, 1, vDSP_Length(width)) }
                // vDSP_vthr clamps below to 0 → ReLU
            case "sigmoid":
                for k in 0..<width { a[k] = 1 / (1 + exp(-a[k])) }
            default: break
            }
            if idx == spec.templateLayer, let template { template.pointee = Array(a[0..<width]) }
        }
        return Array(a[0..<width])
    }
}
