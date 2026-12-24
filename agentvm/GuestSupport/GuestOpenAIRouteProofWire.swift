#if DEBUG
    import Foundation

    enum GuestOpenAIRouteProofWire {
        static let port: UInt32 = 51829
        static let begin = Data("event: response.output_text.delta\ndata: {\"delta\":\"proof\"}\n\n".utf8)
        static let completed = Data("event: response.completed\ndata: {}\n\n".utf8)

        struct Request: Codable, Sendable {
            let grant: UUID
            let method: String
            let path: String
            let holdStream: Bool
        }

        struct Reply: Codable, Sendable {
            let status: Int
        }
    }
#endif
