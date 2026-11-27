import SwiftUI

struct ContentView: View {
    @StateObject private var captureManager = MultiCamCaptureManager()
    @StateObject private var rtcClient = WebRTCDualStreamClient()

    @AppStorage("dualcam_server_url") private var serverURLString = "http://192.168.1.10:3000"
    @AppStorage("dualcam_room_code") private var roomCode = "POC-01"
    @AppStorage("dualcam_turn_url") private var turnURL = ""
    @AppStorage("dualcam_turn_user") private var turnUser = ""
    @AppStorage("dualcam_turn_pass") private var turnPass = ""

    @State private var preset: VideoQualityPreset = .p540
    @State private var micMuted = false
    @State private var swapPreview = false
    @State private var showTurnSettings = false
    @State private var isUpdatingCallState = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    previewCard
                    telemetryBadges
                    controlsCard
                    callButton
                }
                .padding()
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("DualCam P2P")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                captureManager.setFrameHandler { [weak rtcClient] position, pixelBuffer, timestampNs in
                    rtcClient?.pushPixelBuffer(position: position, pixelBuffer: pixelBuffer, timeStampNs: timestampNs)
                }
                captureManager.prepareAndStart(preset: preset)
            }
            .onDisappear {
                captureManager.stop()
                if rtcClient.isCallActive {
                    Task {
                        await rtcClient.endCall(sendEndSignal: true)
                    }
                }
            }
        }
    }

    private var previewCard: some View {
        ZStack(alignment: .topLeading) {
            if captureManager.isUsingSyntheticFallback {
                RoundedRectangle(cornerRadius: 20)
                    .fill(
                        LinearGradient(
                            colors: [Color(red: 0.08, green: 0.14, blue: 0.18), Color(red: 0.14, green: 0.08, blue: 0.24)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .overlay {
                        VStack(spacing: 8) {
                            Image(systemName: "video.badge.waveform")
                                .font(.system(size: 38))
                                .foregroundStyle(.mint)
                            Text("Test Pattern Mode (Simulator)")
                                .font(.headline)
                                .foregroundStyle(.white)
                            Text("Generating 2 synthetic video streams (Front + Back) for WebRTC testing.")
                                .font(.caption)
                                .foregroundStyle(.white.opacity(0.75))
                                .multilineTextAlignment(.center)
                                .padding(.horizontal)
                        }
                    }
            } else {
                DualPreviewView(captureManager: captureManager, swapFrontAndBack: swapPreview)
                    .clipShape(RoundedRectangle(cornerRadius: 20))
                    .onTapGesture {
                        swapPreview.toggle()
                    }
            }

            HStack {
                Label(
                    captureManager.isUsingSyntheticFallback ? "2-Cam Mock" : "2-Cam Live",
                    systemImage: "camera.aperture"
                )
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.black.opacity(0.65), in: Capsule())
                .foregroundStyle(.white)

                Spacer()

                if !captureManager.isUsingSyntheticFallback {
                    Text("Tap to swap PiP")
                        .font(.caption2)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(.black.opacity(0.55), in: Capsule())
                        .foregroundStyle(.white.opacity(0.85))
                }
            }
            .padding(12)
        }
        .frame(height: 360)
        .overlay(
            RoundedRectangle(cornerRadius: 20)
                .stroke(Color.primary.opacity(0.12), lineWidth: 1)
        )
    }

    private var telemetryBadges: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                statusPill(title: "Back", value: "\(captureManager.backFPS) fps", active: captureManager.backFPS > 0)
                statusPill(title: "Front", value: "\(captureManager.frontFPS) fps", active: captureManager.frontFPS > 0)
                statusPill(title: "ICE", value: rtcClient.iceStateText, active: rtcClient.iceStateText == "connected" || rtcClient.iceStateText == "completed")
            }

            Text(rtcClient.isCallActive ? rtcClient.connectionStateText : captureManager.statusMessage)
                .font(.caption)
                .foregroundStyle(.secondary)

            if let errorText = rtcClient.errorText {
                Text(errorText)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func statusPill(title: String, value: String, active: Bool) -> some View {
        HStack(spacing: 6) {
            Circle()
                .fill(active ? Color.green : Color.gray)
                .frame(width: 7, height: 7)
            Text("\(title): \(value)")
                .font(.caption.monospaced())
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(.secondarySystemGroupedBackground), in: Capsule())
    }

    private var controlsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Web / Signaling Server URL (Vercel or LAN IP)")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                TextField("https://your-app.vercel.app", text: $serverURLString)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .textFieldStyle(.roundedBorder)
                    .disabled(rtcClient.isCallActive)
            }

            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Room Code")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    TextField("POC-01", text: $roomCode)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .textFieldStyle(.roundedBorder)
                        .disabled(rtcClient.isCallActive)
                }

                Button("Random") {
                    roomCode = RoomCodeValidator.generateRandom()
                }
                .buttonStyle(.bordered)
                .padding(.top, 18)
                .disabled(rtcClient.isCallActive)
            }

            HStack {
                Picker("Stream Quality", selection: $preset) {
                    ForEach(VideoQualityPreset.allCases) { item in
                        Text(item.rawValue).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(rtcClient.isCallActive)
                .onChange(of: preset) { newValue in
                    captureManager.reconfigurePreset(newValue)
                }

                Toggle(isOn: $micMuted) {
                    Image(systemName: micMuted ? "mic.slash.fill" : "mic.fill")
                }
                .toggleStyle(.button)
                .tint(micMuted ? .red : .green)
                .onChange(of: micMuted) { newValue in
                    rtcClient.setMicMuted(newValue)
                }
            }

            DisclosureGroup("TURN Settings (optional for cellular networks)", isExpanded: $showTurnSettings) {
                VStack(spacing: 8) {
                    TextField("turn:relay.example.com:3478", text: $turnURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .textFieldStyle(.roundedBorder)
                    TextField("TURN Username", text: $turnUser)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .textFieldStyle(.roundedBorder)
                    SecureField("TURN Credential", text: $turnPass)
                        .textFieldStyle(.roundedBorder)
                }
                .padding(.top, 6)
            }
            .font(.caption)
        }
        .padding()
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
    }

    private var callButton: some View {
        Button {
            guard !isUpdatingCallState else { return }
            isUpdatingCallState = true
            Task {
                defer { isUpdatingCallState = false }
                if rtcClient.isCallActive {
                    await rtcClient.endCall(sendEndSignal: true)
                } else {
                    await rtcClient.startCall(
                        serverURLString: serverURLString,
                        roomCode: roomCode,
                        preset: preset,
                        micMuted: micMuted,
                        turnURL: turnURL,
                        turnUsername: turnUser,
                        turnCredential: turnPass
                    )
                }
            }
        } label: {
            Label(
                rtcClient.isCallActive ? "End Call" : "Start 2-Cam Call",
                systemImage: rtcClient.isCallActive ? "phone.down.fill" : "video.fill"
            )
            .font(.headline)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
        }
        .buttonStyle(.borderedProminent)
        .tint(rtcClient.isCallActive ? .red : .green)
        .disabled((!captureManager.isRunning && !rtcClient.isCallActive) || isUpdatingCallState)
    }
}
