// Runs requests through the macOS on-device Foundation Models LLM.
// Reads one JSON object per line on stdin ({"system": ..., "user": ...}) and
// writes one per line on stdout ({"raw": ..., "error": ..., "permanent": ...}).
// Each request gets a fresh session, like the apps' single-turn calls.
// With --guided, guided generation constrains the reply to the edit schema;
// --lean drops the offsets from it, and --rewrite also asks for the
// corrected text before the edits.
//
//   swiftc -O batch_checker/apple_fm/main.swift -o build/apple-fm
import Foundation
import FoundationModels

struct Request: Decodable {
    let system: String
    let user: String
}

struct Reply: Encodable {
    var raw = ""
    var error: String?
    var permanent = false
}

// Property order is generation order, so `rationale` precedes `replacement`
// as the prompts ask.
@Generable
struct Edit {
    var source: String
    @Guide(.anyOf(["spelling", "grammar", "style"]))
    var category: String
    var rationale: String
    var replacement: String
    var start: Int
    var length: Int
    var confidence: Double
}

@Generable
struct Edits {
    var edits: [Edit]
}

/// Without offsets: edits are located by their unique `source`.
@Generable
struct LeanEdit {
    @Guide(description: "Exact words copied from the text")
    var source: String
    @Guide(.anyOf(["spelling", "grammar", "style"]))
    var category: String
    @Guide(description: "The rule the source breaks")
    var rationale: String
    @Guide(description: "The corrected words that replace source")
    var replacement: String
    var confidence: Double
}

@Generable
struct LeanEdits {
    var edits: [LeanEdit]
}

/// Writes the corrected text first, then the edits that produce it.
@Generable
struct RewriteEdits {
    @Guide(description: "The text with only its spelling and grammar mistakes fixed")
    var corrected: String
    var edits: [LeanEdit]
}

let guided = CommandLine.arguments.contains("--guided")
let lean = CommandLine.arguments.contains("--lean")
let rewrite = CommandLine.arguments.contains("--rewrite")
// The corrected copy roughly doubles the reply.
let rewriteOptions = GenerationOptions(samplingMode: .greedy, maximumResponseTokens: 768)
let model = SystemLanguageModel(guardrails: .permissiveContentTransformations)
guard case .available = model.availability else {
    FileHandle.standardError.write(Data("Apple on-device model unavailable: \(model.availability)\n".utf8))
    exit(1)
}
let options = GenerationOptions(samplingMode: .greedy, maximumResponseTokens: 384)
let encoder = JSONEncoder()

while let line = readLine(strippingNewline: true) {
    var reply = Reply()
    do {
        let request = try JSONDecoder().decode(Request.self, from: Data(line.utf8))
        let session = LanguageModelSession(model: model, instructions: request.system)
        if guided && rewrite {
            let response = try await session.respond(
                to: request.user, generating: RewriteEdits.self, options: rewriteOptions
            )
            reply.raw = response.rawContent.jsonString
        } else if guided && lean {
            let response = try await session.respond(
                to: request.user, generating: LeanEdits.self, options: options
            )
            reply.raw = response.rawContent.jsonString
        } else if guided {
            let response = try await session.respond(
                to: request.user, generating: Edits.self, options: options
            )
            reply.raw = response.rawContent.jsonString
        } else {
            reply.raw = try await session.respond(to: request.user, options: options).content
        }
    } catch let error as LanguageModelError {
        reply.error = "\(error)"
        switch error {
        case .rateLimited, .timeout:
            break
        default:
            reply.permanent = true
        }
    } catch {
        // Such as a guided reply cut off by the token limit; greedy decoding repeats it.
        reply.error = "\(error)"
        reply.permanent = true
    }
    let data = try encoder.encode(reply)
    FileHandle.standardOutput.write(data + Data("\n".utf8))
}
