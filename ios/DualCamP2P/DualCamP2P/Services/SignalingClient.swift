import Foundation

enum SignalingError: LocalizedError, Equatable {
    case invalidServerURL
    case badHTTPStatus(Int, String)
    case decodingFailed

    var errorDescription: String? {
        switch self {
        case .invalidServerURL:
            return "Invalid server URL."
        case let .badHTTPStatus(code, message):
            return "Signaling error (\(code)): \(message)"
        case .decodingFailed:
            return "Failed to decode response from server."
        }
    }
}

final class SignalingClient: Sendable {
    private let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
    }

    private func endpointURL(baseURL: URL, queryItems: [URLQueryItem] = []) throws -> URL {
        guard var components = URLComponents(
            url: baseURL.appendingPathComponent("api/signal"),
            resolvingAgainstBaseURL: false
        ) else {
            throw SignalingError.invalidServerURL
        }
        if !queryItems.isEmpty {
            components.queryItems = queryItems
        }
        guard let url = components.url else {
            throw SignalingError.invalidServerURL
        }
        return url
    }

    private func performRequest(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw SignalingError.decodingFailed
        }
        guard (200..<300).contains(http.statusCode) else {
            let text = String(data: data, encoding: .utf8) ?? "Unknown error"
            throw SignalingError.badHTTPStatus(http.statusCode, text)
        }
        return data
    }

    private func postJSON(baseURL: URL, payload: [String: Any]) async throws {
        let url = try endpointURL(baseURL: baseURL)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        _ = try await performRequest(request)
    }

    func sendOffer(baseURL: URL, roomId: String, sdp: String, trackMap: TrackMap) async throws {
        var mapDict: [String: String] = [:]
        if let frontMid = trackMap.frontMid { mapDict["frontMid"] = frontMid }
        if let backMid = trackMap.backMid { mapDict["backMid"] = backMid }
        if let frontStreamId = trackMap.frontStreamId { mapDict["frontStreamId"] = frontStreamId }
        if let backStreamId = trackMap.backStreamId { mapDict["backStreamId"] = backStreamId }

        try await postJSON(baseURL: baseURL, payload: [
            "roomId": roomId,
            "action": "offer",
            "sdp": sdp,
            "trackMap": mapDict
        ])
    }

    func sendCandidate(
        baseURL: URL,
        roomId: String,
        candidate: String,
        sdpMid: String?,
        sdpMLineIndex: Int32
    ) async throws {
        var payload: [String: Any] = [
            "roomId": roomId,
            "action": "candidate",
            "role": "caller",
            "candidate": candidate,
            "sdpMLineIndex": Int(sdpMLineIndex)
        ]
        if let sdpMid {
            payload["sdpMid"] = sdpMid
        }
        try await postJSON(baseURL: baseURL, payload: payload)
    }

    func sendEnd(baseURL: URL, roomId: String) async throws {
        try await postJSON(baseURL: baseURL, payload: [
            "roomId": roomId,
            "action": "end"
        ])
    }

    func fetchSnapshot(baseURL: URL, roomId: String, sinceViewer: Int) async throws -> RoomSnapshot {
        let url = try endpointURL(
            baseURL: baseURL,
            queryItems: [
                URLQueryItem(name: "roomId", value: roomId),
                URLQueryItem(name: "sinceViewer", value: String(sinceViewer))
            ]
        )
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 10
        request.cachePolicy = .reloadIgnoringLocalCacheData

        let data = try await performRequest(request)
        do {
            return try JSONDecoder().decode(RoomSnapshot.self, from: data)
        } catch {
            throw SignalingError.decodingFailed
        }
    }
}
