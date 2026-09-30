// Runs the joint benchmark through the iOS app's shared inference code
// (`LlamaRuntime` and `SuggestionPass`), writing `corrections.jsonl` and
// `style.jsonl` rows for `batch_checker/benchmark_joint.py combine`.
// Usage: GrammarBenchmark MODEL.gguf EXAMPLES.jsonl OUTPUT_DIR
import Foundation

let arguments = CommandLine.arguments
guard arguments.count == 4 else {
    FileHandle.standardError.write(Data("usage: GrammarBenchmark MODEL.gguf EXAMPLES.jsonl OUTPUT_DIR\n".utf8))
    exit(2)
}
let outputDirectory = URL(fileURLWithPath: arguments[3], isDirectory: true)
try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
let examples = try String(contentsOfFile: arguments[2], encoding: .utf8)
    .split(separator: "\n")
    .compactMap { try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
// Scoped so the model is freed before llama.cpp's Metal teardown at exit.
do {
    let runtime = try await LlamaRuntime.load(path: arguments[1])
    let started = Date()

    for pass in SuggestionPass.allCases {
        let name = pass == .corrections ? "corrections" : "style"
        let output = outputDirectory.appendingPathComponent("\(name).jsonl")
        var done = Set<String>()
        if let existing = try? String(contentsOf: output, encoding: .utf8) {
            for line in existing.split(separator: "\n") {
                if let row = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                   let id = row["id"] as? String {
                    done.insert(id)
                }
            }
        } else {
            FileManager.default.createFile(atPath: output.path, contents: nil)
        }
        let handle = try FileHandle(forWritingTo: output)
        try handle.seekToEnd()
        for (index, example) in examples.enumerated() {
            guard let id = example["id"] as? String, !done.contains(id),
                  let source = example["source"] as? String else { continue }
            // `GemmaGrammarChecker.checkGrammar` trims before calling each pass.
            let text = source.trimmingCharacters(in: .whitespacesAndNewlines)
            var row: [String: Any] = ["id": id, "raw": "", "error": NSNull()]
            do {
                row["raw"] = try await runtime.generate(system: pass.system, user: pass.userPrompt(for: text))
            } catch {
                row["error"] = "\(error)"
            }
            var line = try JSONSerialization.data(withJSONObject: row, options: [.withoutEscapingSlashes])
            line.append(0x0A)
            try handle.write(contentsOf: line)
            if (index + 1) % 50 == 0 {
                print("\(name) \(index + 1)/\(examples.count) \(Int(Date().timeIntervalSince(started)))s")
            }
        }
        try handle.close()
    }
}
