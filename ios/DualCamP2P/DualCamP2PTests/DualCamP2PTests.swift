import AVFoundation
import XCTest
@testable import DualCamP2P

final class DualCamP2PTests: XCTestCase {
    func testRoomCodeValidatorNormalizesValidCodes() {
        XCTAssertEqual(RoomCodeValidator.normalize(" poc-01 "), "POC-01")
        XCTAssertEqual(RoomCodeValidator.normalize("cam_42"), "CAM_42")
        XCTAssertNil(RoomCodeValidator.normalize("a"))
        XCTAssertNil(RoomCodeValidator.normalize("bad code!"))
    }

    func testServerURLHelperNormalizesHTTPAndHTTPS() {
        XCTAssertEqual(
            ServerURLHelper.normalizedBaseURL("my-app.vercel.app/")?.absoluteString,
            "https://my-app.vercel.app"
        )
        XCTAssertEqual(
            ServerURLHelper.normalizedBaseURL("192.168.1.50:3000")?.absoluteString,
            "http://192.168.1.50:3000"
        )
        XCTAssertEqual(
            ServerURLHelper.normalizedBaseURL("172.20.10.1:3000")?.absoluteString,
            "http://172.20.10.1:3000"
        )
        XCTAssertEqual(
            ServerURLHelper.normalizedBaseURL("MyMac.LOCAL:3000")?.absoluteString,
            "http://MyMac.LOCAL:3000"
        )
        XCTAssertEqual(
            ServerURLHelper.normalizedBaseURL("http://localhost:3000/")?.absoluteString,
            "http://localhost:3000"
        )
        XCTAssertNil(ServerURLHelper.normalizedBaseURL("   "))
    }

    func testMultiCamFormatSelectorPrefers16x9FullRangeNV12Over4x3() {
        let candidates = [
            FormatDimensions(width: 640, height: 480, minFrameRate: 2, maxFrameRate: 30, isMultiCamSupported: true, isFullRangeNV12: true),
            FormatDimensions(width: 1280, height: 720, minFrameRate: 2, maxFrameRate: 30, isMultiCamSupported: false, isFullRangeNV12: true),
            FormatDimensions(width: 960, height: 540, minFrameRate: 2, maxFrameRate: 30, isMultiCamSupported: true, isFullRangeNV12: false),
            FormatDimensions(width: 960, height: 540, minFrameRate: 2, maxFrameRate: 30, isMultiCamSupported: true, isFullRangeNV12: true),
            FormatDimensions(width: 1280, height: 720, minFrameRate: 2, maxFrameRate: 30, isMultiCamSupported: true, isFullRangeNV12: true)
        ]

        XCTAssertEqual(MultiCamFormatSelector.bestIndex(in: candidates, preset: .p540), 3)
        XCTAssertEqual(MultiCamFormatSelector.bestIndex(in: candidates, preset: .p720), 4)

        // When 960x540 isn't available, 1280x720 (16:9) should beat 640x480 (4:3)
        let without540 = [candidates[0], candidates[4]]
        XCTAssertEqual(MultiCamFormatSelector.bestIndex(in: without540, preset: .p540), 1)
    }

    func testClampedFrameDurationHandlesFractionalRangesSafely() {
        let range30 = (
            minDuration: CMTime(value: 1001, timescale: 30000), // 29.97 fps max
            maxDuration: CMTime(value: 1, timescale: 15)
        )
        let d24 = MultiCamFormatSelector.clampedFrameDuration(desiredFPS: 24, ranges: [range30])
        XCTAssertNotNil(d24)
        XCTAssertTrue(d24! >= range30.minDuration && d24! <= range30.maxDuration)

        // Desired 30 fps must clamp to 1001/30000 (not 1/30) so AVFoundation doesn't throw NSInvalidArgumentException
        let d30 = MultiCamFormatSelector.clampedFrameDuration(desiredFPS: 30, ranges: [range30])
        XCTAssertEqual(d30, range30.minDuration)

        let lowRange = (
            minDuration: CMTime(value: 1, timescale: 15),
            maxDuration: CMTime(value: 1, timescale: 5)
        )
        XCTAssertEqual(MultiCamFormatSelector.clampedFrameDuration(desiredFPS: 24, ranges: [lowRange]), lowRange.minDuration)
        XCTAssertNil(MultiCamFormatSelector.clampedFrameDuration(desiredFPS: 24, ranges: []))
    }

    func testRoomSnapshotDecodingWithTrackMap() throws {
        let json = """
        {
          "roomId": "POC-01",
          "status": "connected",
          "offer": {
            "sdp": "v=0",
            "type": "offer",
            "trackMap": {
              "frontMid": "1",
              "backMid": "0",
              "frontStreamId": "front-stream",
              "backStreamId": "back-stream"
            },
            "updatedAt": 1700000000000
          },
          "answer": {
            "sdp": "v=0-ans",
            "type": "answer",
            "updatedAt": 1700000001000
          },
          "callerCandidates": [],
          "viewerCandidates": [
            {
              "id": "v1",
              "candidate": "candidate:1 1 udp 1 1.1.1.1 5000 typ host",
              "sdpMid": "0",
              "sdpMLineIndex": 0
            }
          ],
          "nextCallerIndex": 0,
          "nextViewerIndex": 1,
          "storageMode": "redis",
          "isVercelWithoutRedis": false,
          "updatedAt": 1700000001000
        }
        """.data(using: .utf8)!

        let snapshot = try JSONDecoder().decode(RoomSnapshot.self, from: json)
        XCTAssertEqual(snapshot.roomId, "POC-01")
        XCTAssertEqual(snapshot.offer?.trackMap?.frontMid, "1")
        XCTAssertEqual(snapshot.offer?.trackMap?.backMid, "0")
        XCTAssertEqual(snapshot.viewerCandidates.count, 1)
        XCTAssertEqual(snapshot.storageMode, "redis")
    }

    func testSignalingClientPropagatesHTTPError() async {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        StubURLProtocol.handler = { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 409,
                httpVersion: nil,
                headerFields: nil
            )!
            return (response, Data("{\"error\":\"No offer\"}".utf8))
        }
        let client = SignalingClient(session: URLSession(configuration: config))
        let url = URL(string: "https://example.test")!

        do {
            try await client.sendOffer(
                baseURL: url,
                roomId: "POC-01",
                sdp: "v=0\r\no=- 1 2 IN IP4 127.0.0.1\r\n",
                trackMap: TrackMap(frontMid: "1", backMid: "0")
            )
            XCTFail("Expected badHTTPStatus error")
        } catch let err as SignalingError {
            XCTAssertEqual(err, .badHTTPStatus(409, "{\"error\":\"No offer\"}"))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }
}

private final class StubURLProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else { return }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
