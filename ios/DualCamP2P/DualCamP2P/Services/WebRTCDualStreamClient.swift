import AVFoundation
import Combine
import CoreVideo
import Foundation
import WebRTC
import os

private struct CaptureTargets: @unchecked Sendable {
    let backSource: RTCVideoSource
    let backCapturer: RTCVideoCapturer
    let frontSource: RTCVideoSource
    let frontCapturer: RTCVideoCapturer
}

@MainActor
final class WebRTCDualStreamClient: NSObject, ObservableObject {
    @Published private(set) var isCallActive = false
    @Published private(set) var connectionStateText = "Idle"
    @Published private(set) var iceStateText = "new"
    @Published private(set) var errorText: String?

    private static let sslInitialized: Bool = {
        RTCInitializeSSL()
        return true
    }()

    private let factory: RTCPeerConnectionFactory
    private let signalingClient: SignalingClient

    private var peerConnection: RTCPeerConnection?
    private var audioTrack: RTCAudioTrack?

    // Accessed directly from AVFoundation capture queues without hopping to MainActor.
    private let captureTargetsLock = OSAllocatedUnfairLock<CaptureTargets?>(initialState: nil)
    private let callEpochLock = OSAllocatedUnfairLock<Int>(initialState: 0)

    private var pollTask: Task<Void, Never>?
    private var candidateFlushTask: Task<Void, Never>?
    private var activeBaseURL: URL?
    private var activeRoomId: String?
    private var nextViewerCandidateIdx = 0
    private var appliedAnswerUpdatedAt: Double?
    private var hasSentOffer = false
    private var pendingLocalCandidates: [RTCIceCandidate] = []

    init(signalingClient: SignalingClient = SignalingClient()) {
        _ = Self.sslInitialized
        let encoderFactory = RTCDefaultVideoEncoderFactory()
        let decoderFactory = RTCDefaultVideoDecoderFactory()
        self.factory = RTCPeerConnectionFactory(
            encoderFactory: encoderFactory,
            decoderFactory: decoderFactory
        )
        self.signalingClient = signalingClient
        super.init()
    }

    deinit {
        captureTargetsLock.withLock { $0 = nil }
        pollTask?.cancel()
        candidateFlushTask?.cancel()
        peerConnection?.close()
    }

    func startCall(
        serverURLString: String,
        roomCode: String,
        preset: VideoQualityPreset,
        micMuted: Bool,
        turnURL: String,
        turnUsername: String,
        turnCredential: String
    ) async {
        guard let baseURL = ServerURLHelper.normalizedBaseURL(serverURLString) else {
            errorText = "Invalid server URL (e.g., https://your-app.vercel.app or http://192.168.1.10:3000)."
            return
        }
        guard let roomId = RoomCodeValidator.normalize(roomCode) else {
            errorText = "Room code must be 2–32 characters (letters, numbers, '-' or '_')."
            return
        }

        await endCall(sendEndSignal: false)

        let epoch = callEpochLock.withLock { value -> Int in
            value += 1
            return value
        }
        errorText = nil
        activeBaseURL = baseURL
        activeRoomId = roomId
        nextViewerCandidateIdx = 0
        appliedAnswerUpdatedAt = nil
        hasSentOffer = false
        pendingLocalCandidates = []
        isCallActive = true
        iceStateText = "new"
        connectionStateText = "Initializing P2P connection..."

        configureAudioSession()

        let config = RTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        config.continualGatheringPolicy = .gatherContinually
        var iceServers = [
            RTCIceServer(urlStrings: [
                "stun:stun.l.google.com:19302",
                "stun:stun1.l.google.com:19302"
            ])
        ]
        let trimmedTurn = turnURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedUser = turnUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedCred = turnCredential.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTurn.isEmpty {
            iceServers.append(
                RTCIceServer(
                    urlStrings: [trimmedTurn],
                    username: trimmedUser.isEmpty ? nil : trimmedUser,
                    credential: trimmedCred.isEmpty ? nil : trimmedCred
                )
            )
        }
        config.iceServers = iceServers

        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        guard let pc = factory.peerConnection(with: config, constraints: constraints, delegate: self) else {
            errorText = "Failed to initialize RTCPeerConnection."
            isCallActive = false
            return
        }
        self.peerConnection = pc

        // Two independent video pipelines (Back + Front)
        let backSource = factory.videoSource()
        let frontSource = factory.videoSource()
        let backCap = RTCVideoCapturer(delegate: backSource)
        let frontCap = RTCVideoCapturer(delegate: frontSource)
        let backTrack = factory.videoTrack(with: backSource, trackId: "back-video")
        let frontTrack = factory.videoTrack(with: frontSource, trackId: "front-video")

        let backSender = pc.add(backTrack, streamIds: ["back-stream"])
        let frontSender = pc.add(frontTrack, streamIds: ["front-stream"])
        applyEncodingLimit(sender: backSender, preset: preset)
        applyEncodingLimit(sender: frontSender, preset: preset)

        let audioConstraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        let audioSource = factory.audioSource(with: audioConstraints)
        let aTrack = factory.audioTrack(with: audioSource, trackId: "audio0")
        aTrack.isEnabled = !micMuted
        self.audioTrack = aTrack
        _ = pc.add(aTrack, streamIds: ["back-stream"])

        captureTargetsLock.withLock {
            $0 = CaptureTargets(
                backSource: backSource,
                backCapturer: backCap,
                frontSource: frontSource,
                frontCapturer: frontCap
            )
        }

        do {
            connectionStateText = "Creating dual-stream Offer..."
            let offerConstraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
            let offer = try await pc.offer(for: offerConstraints)
            guard epoch == callEpochLock.withLock({ $0 }), isCallActive else { return }

            try await pc.setLocalDescription(offer)
            guard epoch == callEpochLock.withLock({ $0 }), isCallActive else { return }

            let trackMap = extractTrackMap(from: pc, backTrackId: backTrack.trackId, frontTrackId: frontTrack.trackId)
            connectionStateText = "Sending Offer to server..."
            try await signalingClient.sendOffer(baseURL: baseURL, roomId: roomId, sdp: offer.sdp, trackMap: trackMap)
            guard epoch == callEpochLock.withLock({ $0 }), isCallActive else { return }

            hasSentOffer = true
            connectionStateText = "Waiting for web viewer to join..."
            // Start answer polling immediately and flush buffered local ICE candidates concurrently.
            startSignalingPollLoop(baseURL: baseURL, roomId: roomId, epoch: epoch)
            candidateFlushTask?.cancel()
            candidateFlushTask = Task { [weak self] in
                await self?.flushPendingLocalCandidates(baseURL: baseURL, roomId: roomId, epoch: epoch)
            }
        } catch {
            guard epoch == callEpochLock.withLock({ $0 }), isCallActive else { return }
            errorText = error.localizedDescription
            await endCall(sendEndSignal: false)
        }
    }

    func setMicMuted(_ muted: Bool) {
        audioTrack?.isEnabled = !muted
    }

    func endCall(sendEndSignal: Bool = true) async {
        callEpochLock.withLock { $0 += 1 }
        captureTargetsLock.withLock { $0 = nil }
        pollTask?.cancel()
        pollTask = nil
        candidateFlushTask?.cancel()
        candidateFlushTask = nil

        let urlToNotify = activeBaseURL
        let roomToNotify = activeRoomId

        peerConnection?.close()
        peerConnection = nil
        audioTrack = nil
        activeBaseURL = nil
        activeRoomId = nil
        appliedAnswerUpdatedAt = nil
        hasSentOffer = false
        pendingLocalCandidates = []
        nextViewerCandidateIdx = 0
        isCallActive = false
        iceStateText = "closed"
        connectionStateText = "Disconnected"

        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)

        if sendEndSignal, let urlToNotify, let roomToNotify {
            try? await signalingClient.sendEnd(baseURL: urlToNotify, roomId: roomToNotify)
        }
    }

    /// Thread-safe frame ingestion called directly from AVFoundation capture queues.
    nonisolated func pushPixelBuffer(position: CameraPosition, pixelBuffer: CVPixelBuffer, timeStampNs: Int64) {
        guard let targets = captureTargetsLock.withLock({ $0 }) else { return }

        let rtcPixelBuffer = RTCCVPixelBuffer(pixelBuffer: pixelBuffer)
        let frame = RTCVideoFrame(buffer: rtcPixelBuffer, rotation: ._0, timeStampNs: timeStampNs)

        switch position {
        case .back:
            targets.backSource.capturer(targets.backCapturer, didCapture: frame)
        case .front:
            targets.frontSource.capturer(targets.frontCapturer, didCapture: frame)
        }
    }

    // MARK: - Helpers

    private func flushPendingLocalCandidates(baseURL: URL, roomId: String, epoch: Int) async {
        let queued = pendingLocalCandidates
        pendingLocalCandidates = []
        for candidate in queued {
            guard epoch == callEpochLock.withLock({ $0 }), isCallActive else { return }
            await uploadCandidateWithRetry(
                baseURL: baseURL,
                roomId: roomId,
                sdp: candidate.sdp,
                sdpMid: candidate.sdpMid,
                sdpMLineIndex: candidate.sdpMLineIndex,
                epoch: epoch
            )
        }
    }

    private func uploadCandidateWithRetry(
        baseURL: URL,
        roomId: String,
        sdp: String,
        sdpMid: String?,
        sdpMLineIndex: Int32,
        epoch: Int
    ) async {
        for attempt in 0..<2 {
            guard epoch == callEpochLock.withLock({ $0 }), isCallActive else { return }
            do {
                try await signalingClient.sendCandidate(
                    baseURL: baseURL,
                    roomId: roomId,
                    candidate: sdp,
                    sdpMid: sdpMid,
                    sdpMLineIndex: sdpMLineIndex
                )
                return
            } catch {
                if attempt == 0 {
                    try? await Task.sleep(nanoseconds: 400_000_000)
                } else if epoch == callEpochLock.withLock({ $0 }), isCallActive {
                    errorText = "ICE candidate send warning: \(error.localizedDescription)"
                }
            }
        }
    }

    private func extractTrackMap(from pc: RTCPeerConnection, backTrackId: String, frontTrackId: String) -> TrackMap {
        var backMid: String?
        var frontMid: String?
        for transceiver in pc.transceivers {
            let trackId = transceiver.sender.track?.trackId
            if trackId == backTrackId {
                backMid = transceiver.mid
            } else if trackId == frontTrackId {
                frontMid = transceiver.mid
            }
        }
        return TrackMap(
            frontMid: frontMid,
            backMid: backMid,
            frontStreamId: "front-stream",
            backStreamId: "back-stream"
        )
    }

    private func applyEncodingLimit(sender: RTCRtpSender?, preset: VideoQualityPreset) {
        guard let sender else { return }
        let params = sender.parameters
        for encoding in params.encodings {
            encoding.maxBitrateBps = NSNumber(value: preset.maxBitrateBps)
            encoding.maxFramerate = NSNumber(value: preset.targetFPS)
        }
        sender.parameters = params
    }

    private func configureAudioSession() {
        let audioSession = AVAudioSession.sharedInstance()
        do {
            try audioSession.setCategory(
                .playAndRecord,
                mode: .videoChat,
                options: [.defaultToSpeaker, .allowBluetoothHFP]
            )
            try audioSession.setActive(true)
        } catch {
            // Non-fatal in Simulator or when audio route is busy
        }
    }

    private func startSignalingPollLoop(baseURL: URL, roomId: String, epoch: Int) {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while let self, !Task.isCancelled, self.isCallActive, epoch == self.callEpochLock.withLock({ $0 }) {
                do {
                    let snapshot = try await self.signalingClient.fetchSnapshot(
                        baseURL: baseURL,
                        roomId: roomId,
                        sinceViewer: self.nextViewerCandidateIdx
                    )
                    guard epoch == self.callEpochLock.withLock({ $0 }), self.isCallActive else { break }

                    if snapshot.isVercelWithoutRedis {
                        self.errorText = "Warning: Vercel server does not have Upstash Redis configured; signaling messages may be dropped."
                    } else if self.iceStateText != "failed" {
                        self.errorText = nil
                    }

                    if snapshot.status == "ended" || snapshot.status == "waiting" {
                        let reason = snapshot.status == "waiting"
                            ? "Room was reset by the web viewer"
                            : "Room was closed by the web viewer"
                        await self.endCall(sendEndSignal: false)
                        self.connectionStateText = reason
                        break
                    }

                    if let answer = snapshot.answer,
                       self.appliedAnswerUpdatedAt != answer.updatedAt,
                       let pc = self.peerConnection,
                       pc.signalingState == .haveLocalOffer {
                        let remoteDesc = RTCSessionDescription(type: .answer, sdp: answer.sdp)
                        try await pc.setRemoteDescription(remoteDesc)
                        guard epoch == self.callEpochLock.withLock({ $0 }), self.isCallActive else { break }
                        self.appliedAnswerUpdatedAt = answer.updatedAt
                        self.connectionStateText = "Handshake complete, establishing P2P connection..."
                    }

                    if !snapshot.viewerCandidates.isEmpty,
                       let pc = self.peerConnection,
                       self.appliedAnswerUpdatedAt != nil {
                        self.nextViewerCandidateIdx = snapshot.nextViewerIndex
                        for cand in snapshot.viewerCandidates {
                            guard !Task.isCancelled,
                                  self.isCallActive,
                                  epoch == self.callEpochLock.withLock({ $0 }) else { break }
                            let ice = RTCIceCandidate(
                                sdp: cand.candidate,
                                sdpMLineIndex: cand.sdpMLineIndex,
                                sdpMid: cand.sdpMid
                            )
                            try? await pc.add(ice)
                        }
                    }

                    let delayNs: UInt64 = (self.iceStateText == "connected" || self.iceStateText == "completed")
                        ? 2_000_000_000
                        : 750_000_000
                    try await Task.sleep(nanoseconds: delayNs)
                } catch is CancellationError {
                    break
                } catch {
                    if epoch == self.callEpochLock.withLock({ $0 }) {
                        self.errorText = error.localizedDescription
                    }
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                }
            }
        }
    }
}

extension WebRTCDualStreamClient: RTCPeerConnectionDelegate {
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}

    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}

    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}

    nonisolated func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}

    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        let text: String
        switch newState {
        case .new: text = "new"
        case .checking: text = "checking"
        case .connected: text = "connected"
        case .completed: text = "completed"
        case .failed: text = "failed"
        case .disconnected: text = "disconnected"
        case .closed: text = "closed"
        case .count: text = "unknown"
        @unknown default: text = "unknown"
        }

        let expectedEpoch = callEpochLock.withLock { $0 }
        Task { @MainActor [weak self] in
            guard let self,
                  self.isCallActive,
                  expectedEpoch == self.callEpochLock.withLock({ $0 }) else { return }
            self.iceStateText = text
            if newState == .connected || newState == .completed {
                self.connectionStateText = "Streaming 2 cameras over P2P!"
                self.errorText = nil
            } else if newState == .failed {
                self.errorText = "P2P connection failed (try the same Wi-Fi network or configure a TURN server)."
            }
        }
    }

    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}

    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        let candidateSdp = candidate.sdp
        guard !candidateSdp.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let sdpMid = candidate.sdpMid
        let mLine = candidate.sdpMLineIndex
        let capturedCandidate = RTCIceCandidate(sdp: candidateSdp, sdpMLineIndex: mLine, sdpMid: sdpMid)
        let expectedEpoch = callEpochLock.withLock { $0 }

        Task { @MainActor [weak self] in
            guard let self,
                  self.isCallActive,
                  expectedEpoch == self.callEpochLock.withLock({ $0 }) else { return }
            if !self.hasSentOffer {
                self.pendingLocalCandidates.append(capturedCandidate)
                return
            }
            guard let baseURL = self.activeBaseURL, let roomId = self.activeRoomId else { return }
            await self.uploadCandidateWithRetry(
                baseURL: baseURL,
                roomId: roomId,
                sdp: candidateSdp,
                sdpMid: sdpMid,
                sdpMLineIndex: mLine,
                epoch: expectedEpoch
            )
        }
    }

    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}

    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}
}
