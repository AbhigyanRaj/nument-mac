// Compiles an .mlpackage to .mlmodelc with the OS's Core ML compiler (no Xcode needed).
// usage: swift Tools/wake/compile_coreml.swift <in.mlpackage> <out_dir>
import CoreML
import Foundation

let args = CommandLine.arguments
guard args.count == 3 else { print("usage: compile_coreml <in.mlpackage> <out_dir>"); exit(2) }
let src = URL(fileURLWithPath: args[1]), outDir = URL(fileURLWithPath: args[2])
let compiled = try await MLModel.compileModel(at: src)
let dest = outDir.appendingPathComponent(src.deletingPathExtension().lastPathComponent + ".mlmodelc")
try? FileManager.default.removeItem(at: dest)
try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
try FileManager.default.moveItem(at: compiled, to: dest)
print("compiled", dest.path)
