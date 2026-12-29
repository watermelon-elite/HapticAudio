import Foundation
import FoundationModels

struct ChatMessage: Identifiable, Sendable, Encodable {
    enum Role: String, Sendable, Encodable { case user, assistant }

    let id = UUID()
    let role: Role
    var content: String

    enum CodingKeys: String, CodingKey { case role, content }
}

@MainActor
enum ChatReply {
    static let useEndpointKey = "chat.useEndpoint"
    static let endpointKey = "chat.endpoint"
    static let modelKey = "chat.endpointModel"

    static var appleAvailable: Bool {
        guard #available(macOS 26, *) else { return false }
        return SystemLanguageModel.default.isAvailable
    }

    static func endpointURL(_ endpoint: String) -> URL? {
        guard let url = URL(string: endpoint.trimmingCharacters(in: .whitespacesAndNewlines)),
              let host = url.host?.lowercased(), !host.isEmpty, url.user == nil, url.password == nil else {
            return nil
        }
        let local = ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host)
        let scheme = url.scheme?.lowercased()
        return scheme == "https" || (local && scheme == "http") ? url : nil
    }

    private static let instructions = """
        You are a helpful voice chatbot. Answer the latest user message directly.
        Use a few short, natural sentences that are easy to understand aloud.
        Use plain text and pronounceable words. Avoid Markdown and filler.
        """

    static func generate(messages: [ChatMessage], update: (String) -> Void) async throws {
        if UserDefaults.standard.bool(forKey: useEndpointKey) {
            try await hosted(messages: messages, update: update)
        } else {
            guard #available(macOS 26, *), appleAvailable else { throw Failure.appleUnavailable }
            let session = LanguageModelSession(instructions: instructions)
            let conversation = messages.suffix(9).map {
                "\($0.role == .user ? "User" : "Assistant"): \($0.content.prefix(1_200))"
            }.joined(separator: "\n")
            let options = GenerationOptions(maximumResponseTokens: 220)
            for try await snapshot in session.streamResponse(to: conversation, options: options) {
                try Task.checkCancellation()
                update(snapshot.content)
            }
        }
    }

    private static func hosted(messages: [ChatMessage], update: (String) -> Void) async throws {
        let settings = UserDefaults.standard
        guard let endpoint = settings.string(forKey: endpointKey),
              let url = endpointURL(endpoint),
              let model = settings.string(forKey: modelKey)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !model.isEmpty else { throw Failure.endpointSettings }

        struct RequestBody: Encodable {
            struct Message: Encodable {
                let role: String
                let content: String
            }
            let model: String
            let messages: [Message]
            let stream = true
        }
        struct Delta: Decodable {
            struct Choice: Decodable {
                struct Content: Decodable { let content: String? }
                let delta: Content
            }
            let choices: [Choice]
        }

        var request = URLRequest(url: url, timeoutInterval: 60)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONEncoder().encode(RequestBody(
            model: model,
            messages: [.init(role: "system", content: instructions)] + messages.suffix(9).map {
                .init(role: $0.role.rawValue, content: $0.content)
            }
        ))
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (response, metadata) = try await session.bytes(for: request, delegate: ChatEndpointDelegate())
        guard let http = metadata as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw Failure.endpointResponse((metadata as? HTTPURLResponse)?.statusCode)
        }
        var text = ""
        let decoder = JSONDecoder()
        for try await line in response.lines {
            try Task.checkCancellation()
            guard line.hasPrefix("data:") else { continue }
            let data = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if data == "[DONE]" { break }
            guard let delta = try decoder.decode(Delta.self, from: Data(data.utf8)).choices.first?.delta.content else { continue }
            text += delta
            update(text)
        }
    }

    enum Failure: LocalizedError {
        case appleUnavailable, endpointSettings, endpointResponse(Int?), emptyReply

        var errorDescription: String? {
            switch self {
            case .appleUnavailable:
                "Enable Apple Intelligence on macOS 26 or later, or configure a chat endpoint in Haptic Audio Settings."
            case .endpointSettings:
                "Enter a model name and an HTTPS or local chat completions URL in Settings."
            case .endpointResponse(let status?) where (300..<400).contains(status):
                "The chat endpoint redirected the request. Enter the final chat completions URL in Settings."
            case .endpointResponse(let status):
                "The chat endpoint returned \(status.map(String.init) ?? "an invalid response"). Check its settings and try again."
            case .emptyReply:
                "The chatbot returned an empty reply. Try sending the message again."
            }
        }
    }
}

// A redirect could forward the user's transcript to a different service.
final class ChatEndpointDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        nil
    }
}
