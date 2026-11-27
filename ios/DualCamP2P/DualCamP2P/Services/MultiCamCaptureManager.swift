import AVFoundation
import Combine
import CoreGraphics
import CoreVideo
import Foundation
import os

private enum CaptureMode: Sendable {
    case idle
    case hardware
    case synthetic
}

private struct CaptureSyncState: @unchecked Sendable {
    var mode: CaptureMode = .idle
    var isConfigured = false
    var shouldBeRunning = false
    var hardwareOverloadDisabled = false
    var epoch = 0
    var currentPreset: VideoQualityPreset = .p540
    var fpsTimer: DispatchSourceTimer?
    var syntheticTimer: DispatchSourceTimer?
}

final class MultiCamCaptureManager: NSObject, ObservableObject, @unchecked Sendable {
    @Published private(set) var isRunning = false
    @Published private(set) var isUsingSyntheticFallback = false
    @Published private(set) var permissionDenied = false
    @Published private(set) var statusMessage = "Camera not initialized"
    @Published private(set) var frontFPS: Int = 0
    @Published private(set) var backFPS: Int = 0

    let multiCamSession = AVCaptureMultiCamSession()

    private let sessionQueue = DispatchQueue(label: "com.hoandesign.dualcam.session")
    private let frontDataQueue = DispatchQueue(label: "com.hoandesign.dualcam.frontOutput", qos: .userInitiated)
    private let backDataQueue = DispatchQueue(label: "com.hoandesign.dualcam.backOutput", qos: .userInitiated)

    private var frontInput: AVCaptureDeviceInput?
    private var backInput: AVCaptureDeviceInput?
    private var frontOutput: AVCaptureVideoDataOutput?
    private var backOutput: AVCaptureVideoDataOutput?

    private let stateLock = OSAllocatedUnfairLock<CaptureSyncState>(initialState: CaptureSyncState())
    private let frameCountsLock = OSAllocatedUnfairLock<(front: Int, back: Int)>(initialState: (0, 0))
    private let frameHandlerLock = OSAllocatedUnfairLock<((CameraPosition, CVPixelBuffer, Int64) -> Void)?>(initialState: nil)

    private var notificationTokens: [NSObjectProtocol] = []

    override init() {
        super.init()
        registerSessionObservers()
    }

    deinit {
        stateLock.withLock { state in
            state.fpsTimer?.cancel()
            state.fpsTimer = nil
            state.syntheticTimer?.cancel()
            state.syntheticTimer = nil
        }
        for token in notificationTokens {
            NotificationCenter.default.removeObserver(token)
        }
        if multiCamSession.isRunning {
            multiCamSession.stopRunning()
        }
    }

    func setFrameHandler(_ handler: ((CameraPosition, CVPixelBuffer, Int64) -> Void)?) {
        frameHandlerLock.withLock { $0 = handler }
    }

    func prepareAndStart(preset: VideoQualityPreset) {
        if !AVCaptureMultiCamSession.isMultiCamSupported {
            let epoch = stateLock.withLock { state -> Int in
                state.currentPreset = preset
                state.epoch += 1
                state.shouldBeRunning = true
                state.mode = .synthetic
                return state.epoch
            }
            startSyntheticFallback(
                preset: preset,
                epoch: epoch,
                reason: "Device / Simulator does not support hardware MultiCam — streaming 2 synthetic test patterns."
            )
            return
        }

        let epoch = stateLock.withLock { state -> Int in
            state.currentPreset = preset
            state.epoch += 1
            state.shouldBeRunning = true
            state.hardwareOverloadDisabled = false
            state.mode = .hardware
            return state.epoch
        }

        Task { @MainActor in
            let videoGranted = await requestMediaAccess(for: .video)
            let audioGranted = await requestMediaAccess(for: .audio)
            guard self.stateLock.withLock({ $0.epoch == epoch && $0.shouldBeRunning }) else { return }

            guard videoGranted else {
                self.permissionDenied = true
                self.statusMessage = "Camera permission denied. Please grant access in Settings."
                return
            }
            if !audioGranted {
                self.statusMessage = "Camera ready (Microphone permission not granted)."
            }
            self.startHardwareMultiCam(preset: preset, epoch: epoch)
        }
    }

    func reconfigurePreset(_ preset: VideoQualityPreset) {
        let snapshot = stateLock.withLock { state -> CaptureSyncState in
            state.currentPreset = preset
            return state
        }
        guard snapshot.shouldBeRunning else { return }

        if snapshot.mode == .synthetic || snapshot.hardwareOverloadDisabled {
            let newEpoch = stateLock.withLock { state -> Int in
                state.epoch += 1
                state.mode = .synthetic
                state.syntheticTimer?.cancel()
                state.syntheticTimer = nil
                return state.epoch
            }
            startSyntheticFallback(preset: preset, epoch: newEpoch, reason: statusMessage)
            return
        }

        guard snapshot.mode == .hardware, snapshot.isConfigured else { return }
        let epoch = snapshot.epoch
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.applyPresetAndStartWithBudgetGuard(preset: preset, epoch: epoch)
        }
    }

    func stop() {
        let stopSnapshot = stateLock.withLock { state -> (epoch: Int, mode: CaptureMode) in
            state.epoch += 1
            state.shouldBeRunning = false
            let prevMode = state.mode
            state.mode = .idle
            state.fpsTimer?.cancel()
            state.fpsTimer = nil
            state.syntheticTimer?.cancel()
            state.syntheticTimer = nil
            return (state.epoch, prevMode)
        }

        if stopSnapshot.mode == .synthetic {
            Task { @MainActor in
                guard self.stateLock.withLock({ $0.epoch }) == stopSnapshot.epoch else { return }
                self.isRunning = false
                self.frontFPS = 0
                self.backFPS = 0
            }
            return
        }

        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.multiCamSession.isRunning {
                self.multiCamSession.stopRunning()
            }
            Task { @MainActor in
                guard self.stateLock.withLock({ $0.epoch }) == stopSnapshot.epoch else { return }
                self.isRunning = false
                self.frontFPS = 0
                self.backFPS = 0
            }
        }
    }

    @MainActor
    func attachPreviewLayers(backLayer: AVCaptureVideoPreviewLayer, frontLayer: AVCaptureVideoPreviewLayer) {
        backLayer.setSessionWithNoConnection(multiCamSession)
        frontLayer.setSessionWithNoConnection(multiCamSession)

        sessionQueue.async { [weak self] in
            guard let self, self.stateLock.withLock({ $0.isConfigured }) else { return }
            self.multiCamSession.beginConfiguration()
            defer { self.multiCamSession.commitConfiguration() }

            for connection in self.multiCamSession.connections where connection.videoPreviewLayer != nil {
                self.multiCamSession.removeConnection(connection)
            }

            if let backPort = self.backInput?.ports(
                for: .video,
                sourceDeviceType: self.backInput?.device.deviceType,
                sourceDevicePosition: .back
            ).first {
                let conn = AVCaptureConnection(inputPort: backPort, videoPreviewLayer: backLayer)
                if self.multiCamSession.canAddConnection(conn) {
                    self.multiCamSession.addConnection(conn)
                    self.applyPortraitOrientation(to: conn, mirrored: false)
                }
            }

            if let frontPort = self.frontInput?.ports(
                for: .video,
                sourceDeviceType: self.frontInput?.device.deviceType,
                sourceDevicePosition: .front
            ).first {
                let conn = AVCaptureConnection(inputPort: frontPort, videoPreviewLayer: frontLayer)
                if self.multiCamSession.canAddConnection(conn) {
                    self.multiCamSession.addConnection(conn)
                    self.applyPortraitOrientation(to: conn, mirrored: true)
                }
            }
        }
    }

    // MARK: - Session Observers

    private func registerSessionObservers() {
        let center = NotificationCenter.default

        let runtimeErrToken = center.addObserver(
            forName: .AVCaptureSessionRuntimeError,
            object: multiCamSession,
            queue: .main
        ) { [weak self] notification in
            guard let self else { return }
            let err = notification.userInfo?[AVCaptureSessionErrorKey] as? NSError
            self.isRunning = false
            self.statusMessage = "Camera error: \(err?.localizedDescription ?? "Unknown")"
        }

        let interruptedToken = center.addObserver(
            forName: .AVCaptureSessionWasInterrupted,
            object: multiCamSession,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.isRunning = false
            self.statusMessage = "Camera paused because the app entered the background or another call is active."
        }

        let interruptionEndedToken = center.addObserver(
            forName: .AVCaptureSessionInterruptionEnded,
            object: multiCamSession,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            let snap = self.stateLock.withLock { $0 }
            guard snap.shouldBeRunning,
                  snap.mode == .hardware,
                  !snap.hardwareOverloadDisabled else { return }
            let expectedEpoch = snap.epoch

            self.sessionQueue.async { [weak self] in
                guard let self else { return }
                let current = self.stateLock.withLock { $0 }
                guard current.shouldBeRunning,
                      current.mode == .hardware,
                      !current.hardwareOverloadDisabled,
                      current.epoch == expectedEpoch else { return }

                if !self.multiCamSession.isRunning {
                    self.multiCamSession.startRunning()
                }
                let running = self.multiCamSession.isRunning
                let presetLabel = self.stateLock.withLock { $0.currentPreset.rawValue }
                Task { @MainActor in
                    guard self.stateLock.withLock({ $0.epoch == expectedEpoch && $0.shouldBeRunning }) else { return }
                    self.isRunning = running
                    if running {
                        self.statusMessage = "Resumed dual cameras (\(presetLabel))"
                    }
                }
            }
        }

        notificationTokens = [runtimeErrToken, interruptedToken, interruptionEndedToken]
    }

    // MARK: - Private Hardware Setup

    private func startHardwareMultiCam(preset: VideoQualityPreset, epoch: Int) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            guard self.stateLock.withLock({ $0.epoch == epoch && $0.shouldBeRunning }) else { return }

            let alreadyConfigured = self.stateLock.withLock { $0.isConfigured }
            if !alreadyConfigured {
                let ok = self.configureHardwareSession(preset: preset)
                if !ok {
                    let fallbackEpoch = self.stateLock.withLock { state -> Int? in
                        guard state.epoch == epoch, state.shouldBeRunning else { return nil }
                        state.epoch += 1
                        state.mode = .synthetic
                        state.hardwareOverloadDisabled = true
                        return state.epoch
                    }
                    if let fallbackEpoch {
                        self.startSyntheticFallback(
                            preset: preset,
                            epoch: fallbackEpoch,
                            reason: "No supported Front + Back camera pair found — switching to test pattern mode."
                        )
                    }
                    return
                }
                self.stateLock.withLock { $0.isConfigured = true }
            }

            self.applyPresetAndStartWithBudgetGuard(preset: preset, epoch: epoch)
        }
    }

    private func applyPresetAndStartWithBudgetGuard(preset: VideoQualityPreset, epoch: Int) {
        let shouldContinue = stateLock.withLock {
            $0.epoch == epoch && $0.shouldBeRunning && $0.mode == .hardware && !$0.hardwareOverloadDisabled
        }
        guard shouldContinue else { return }

        var effectivePreset = preset
        configureMultiCamFormats(preset: effectivePreset)

        if (multiCamSession.hardwareCost > 1.0 || multiCamSession.systemPressureCost > 1.0),
           effectivePreset != .p540 {
            effectivePreset = .p540
            configureMultiCamFormats(preset: effectivePreset)
        }

        if multiCamSession.hardwareCost > 1.0 || multiCamSession.systemPressureCost > 1.0 {
            applyFPSCap(fps: 15)
        }

        guard multiCamSession.hardwareCost <= 1.0,
              multiCamSession.systemPressureCost <= 1.0 else {
            if multiCamSession.isRunning {
                multiCamSession.stopRunning()
            }
            let fallbackEpoch = stateLock.withLock { state -> Int? in
                guard state.epoch == epoch, state.shouldBeRunning else { return nil }
                state.epoch += 1
                state.mode = .synthetic
                state.hardwareOverloadDisabled = true
                return state.epoch
            }
            if let fallbackEpoch {
                startSyntheticFallback(
                    preset: effectivePreset,
                    epoch: fallbackEpoch,
                    reason: "Hardware/thermal budget exceeded for dual cameras — switching to test pattern mode."
                )
            }
            return
        }

        if !multiCamSession.isRunning {
            multiCamSession.startRunning()
        }

        let actuallyRunning = multiCamSession.isRunning
        let hwCost = multiCamSession.hardwareCost
        let pressureCost = multiCamSession.systemPressureCost
        let appliedPreset = effectivePreset
        stateLock.withLock { state in
            if state.epoch == epoch && state.shouldBeRunning {
                state.currentPreset = appliedPreset
            }
        }
        Task { @MainActor in
            guard self.stateLock.withLock({ $0.epoch == epoch && $0.shouldBeRunning }) else { return }
            self.isUsingSyntheticFallback = false
            self.isRunning = actuallyRunning
            if actuallyRunning {
                self.statusMessage = String(
                    format: "Dual cameras active (%@ · HW %.0f%% · Thermal %.0f%%)",
                    appliedPreset.rawValue,
                    hwCost * 100,
                    pressureCost * 100
                )
                self.startFPSMonitor(epoch: epoch)
            } else {
                self.statusMessage = "Unable to start AVCaptureMultiCamSession."
            }
        }
    }

    private func configureHardwareSession(preset: VideoQualityPreset) -> Bool {
        multiCamSession.automaticallyConfiguresApplicationAudioSession = false

        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .builtInUltraWideCamera, .builtInTelephotoCamera],
            mediaType: .video,
            position: .unspecified
        )

        guard let pair = resolveFrontBackPair(supportedSets: discovery.supportedMultiCamDeviceSets) else {
            return false
        }

        multiCamSession.beginConfiguration()

        var addedInputs: [AVCaptureDeviceInput] = []
        var addedOutputs: [AVCaptureVideoDataOutput] = []

        func rollback() {
            for output in addedOutputs {
                multiCamSession.removeOutput(output)
            }
            for input in addedInputs {
                multiCamSession.removeInput(input)
            }
            self.backInput = nil
            self.frontInput = nil
            self.backOutput = nil
            self.frontOutput = nil
            multiCamSession.commitConfiguration()
        }

        do {
            let backDevInput = try AVCaptureDeviceInput(device: pair.back)
            let frontDevInput = try AVCaptureDeviceInput(device: pair.front)

            guard multiCamSession.canAddInput(backDevInput) else {
                multiCamSession.commitConfiguration()
                return false
            }
            multiCamSession.addInputWithNoConnections(backDevInput)
            addedInputs.append(backDevInput)

            guard multiCamSession.canAddInput(frontDevInput) else {
                rollback()
                return false
            }
            multiCamSession.addInputWithNoConnections(frontDevInput)
            addedInputs.append(frontDevInput)

            let backVideoOutput = createVideoOutput(delegateQueue: backDataQueue)
            let frontVideoOutput = createVideoOutput(delegateQueue: frontDataQueue)

            guard multiCamSession.canAddOutput(backVideoOutput) else {
                rollback()
                return false
            }
            multiCamSession.addOutputWithNoConnections(backVideoOutput)
            addedOutputs.append(backVideoOutput)

            guard multiCamSession.canAddOutput(frontVideoOutput) else {
                rollback()
                return false
            }
            multiCamSession.addOutputWithNoConnections(frontVideoOutput)
            addedOutputs.append(frontVideoOutput)

            guard let backPort = backDevInput.ports(
                for: .video,
                sourceDeviceType: pair.back.deviceType,
                sourceDevicePosition: .back
            ).first,
                  let frontPort = frontDevInput.ports(
                      for: .video,
                      sourceDeviceType: pair.front.deviceType,
                      sourceDevicePosition: .front
                  ).first else {
                rollback()
                return false
            }

            let backConn = AVCaptureConnection(inputPorts: [backPort], output: backVideoOutput)
            let frontConn = AVCaptureConnection(inputPorts: [frontPort], output: frontVideoOutput)
            guard multiCamSession.canAddConnection(backConn),
                  multiCamSession.canAddConnection(frontConn) else {
                rollback()
                return false
            }

            multiCamSession.addConnection(backConn)
            applyPortraitOrientation(to: backConn, mirrored: false)

            // Keep WebRTC capture unmirrored; mirror only the local preview layer for selfie ergonomics.
            multiCamSession.addConnection(frontConn)
            applyPortraitOrientation(to: frontConn, mirrored: false)

            self.backInput = backDevInput
            self.frontInput = frontDevInput
            self.backOutput = backVideoOutput
            self.frontOutput = frontVideoOutput

            applyDeviceFormat(pair.back, preset: preset)
            applyDeviceFormat(pair.front, preset: preset)
            multiCamSession.commitConfiguration()
            return true
        } catch {
            rollback()
            return false
        }
    }

    private func resolveFrontBackPair(
        supportedSets: [Set<AVCaptureDevice>]
    ) -> (front: AVCaptureDevice, back: AVCaptureDevice)? {
        for set in supportedSets {
            if let front = set.first(where: { $0.position == .front && $0.deviceType == .builtInWideAngleCamera }),
               let back = set.first(where: { $0.position == .back && $0.deviceType == .builtInWideAngleCamera }) {
                return (front, back)
            }
        }
        for set in supportedSets {
            if let front = set.first(where: { $0.position == .front }),
               let back = set.first(where: { $0.position == .back }) {
                return (front, back)
            }
        }
        return nil
    }

    private func createVideoOutput(delegateQueue: DispatchQueue) -> AVCaptureVideoDataOutput {
        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
        ]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: delegateQueue)
        return output
    }

    private func configureMultiCamFormats(preset: VideoQualityPreset) {
        multiCamSession.beginConfiguration()
        if let backDevice = backInput?.device {
            applyDeviceFormat(backDevice, preset: preset)
        }
        if let frontDevice = frontInput?.device {
            applyDeviceFormat(frontDevice, preset: preset)
        }
        multiCamSession.commitConfiguration()
    }

    private func applyDeviceFormat(_ device: AVCaptureDevice, preset: VideoQualityPreset) {
        guard let bestFormat = MultiCamFormatSelector.bestDeviceFormat(for: device, preset: preset) else {
            return
        }
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            device.activeFormat = bestFormat

            let ranges = bestFormat.videoSupportedFrameRateRanges.map {
                (minDuration: $0.minFrameDuration, maxDuration: $0.maxFrameDuration)
            }
            if let duration = MultiCamFormatSelector.clampedFrameDuration(
                desiredFPS: Double(preset.targetFPS),
                ranges: ranges
            ) {
                device.activeVideoMinFrameDuration = duration
                device.activeVideoMaxFrameDuration = duration
            }
        } catch {
            // Keep default activeFormat if lock fails
        }
    }

    private func applyFPSCap(fps: Double) {
        multiCamSession.beginConfiguration()
        defer { multiCamSession.commitConfiguration() }
        for device in [backInput?.device, frontInput?.device].compactMap({ $0 }) {
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                let ranges = device.activeFormat.videoSupportedFrameRateRanges.map {
                    (minDuration: $0.minFrameDuration, maxDuration: $0.maxFrameDuration)
                }
                if let duration = MultiCamFormatSelector.clampedFrameDuration(desiredFPS: fps, ranges: ranges) {
                    device.activeVideoMinFrameDuration = duration
                    device.activeVideoMaxFrameDuration = duration
                }
            } catch {
                // Keep existing frame duration if lock fails
            }
        }
    }

    private func applyPortraitOrientation(to connection: AVCaptureConnection, mirrored: Bool) {
        if #available(iOS 17.0, *) {
            if connection.isVideoRotationAngleSupported(90) {
                connection.videoRotationAngle = 90
            }
        } else {
            if connection.isVideoOrientationSupported {
                connection.videoOrientation = .portrait
            }
        }
        if connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = mirrored
        }
    }

    private func requestMediaAccess(for mediaType: AVMediaType) async -> Bool {
        let status = AVCaptureDevice.authorizationStatus(for: mediaType)
        switch status {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: mediaType)
        default:
            return false
        }
    }

    // MARK: - Synthetic Simulator Fallback

    private func startSyntheticFallback(preset: VideoQualityPreset, epoch: Int, reason: String) {
        let intervalNs = UInt64(1_000_000_000 / max(1, preset.targetFPS))
        var localTick = 0
        let timer = DispatchSource.makeTimerSource(queue: backDataQueue)
        timer.schedule(deadline: .now(), repeating: .nanoseconds(Int(intervalNs)))
        timer.setEventHandler { [weak self] in
            guard let self, self.stateLock.withLock({ $0.epoch == epoch && $0.shouldBeRunning }) else { return }
            localTick += 1
            let nowNs = Int64(DispatchTime.now().uptimeNanoseconds)
            let w = Int(preset.targetHeight)
            let h = Int(preset.targetWidth)

            if let backBuf = Self.makeTestPixelBuffer(width: w, height: h, tick: localTick, isFront: false) {
                self.dispatchFrame(position: .back, pixelBuffer: backBuf, timeStampNs: nowNs)
            }
            if let frontBuf = Self.makeTestPixelBuffer(width: w, height: h, tick: localTick, isFront: true) {
                self.dispatchFrame(position: .front, pixelBuffer: frontBuf, timeStampNs: nowNs)
            }
        }

        // Resume inside stateLock (and balance cancel+resume when stale) so a suspended DispatchSource is never released.
        let installed = installAndResumeTimer(timer, epoch: epoch, keyPath: \.syntheticTimer)
        guard installed else { return }

        Task { @MainActor in
            guard self.stateLock.withLock({ $0.epoch == epoch && $0.shouldBeRunning }) else { return }
            self.isUsingSyntheticFallback = true
            self.isRunning = true
            self.statusMessage = reason
            self.startFPSMonitor(epoch: epoch)
        }
    }

    private static func makeTestPixelBuffer(width: Int, height: Int, tick: Int, isFront: Bool) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &buffer
        )
        guard status == kCVReturnSuccess, let pixelBuffer = buffer else { return nil }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

        if let base = CVPixelBufferGetBaseAddress(pixelBuffer),
           let ctx = CGContext(
               data: base,
               width: width,
               height: height,
               bitsPerComponent: 8,
               bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
               space: CGColorSpaceCreateDeviceRGB(),
               bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
           ) {
            if isFront {
                ctx.setFillColor(red: 0.14, green: 0.10, blue: 0.28, alpha: 1)
            } else {
                ctx.setFillColor(red: 0.06, green: 0.18, blue: 0.16, alpha: 1)
            }
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

            let xPos = CGFloat((tick * (isFront ? 9 : 6)) % max(40, width - 80))
            let yPos = CGFloat((tick * (isFront ? 5 : 8)) % max(40, height - 80))
            ctx.setFillColor(
                isFront
                    ? CGColor(red: 0.65, green: 0.45, blue: 1, alpha: 1)
                    : CGColor(red: 0.2, green: 0.9, blue: 0.6, alpha: 1)
            )
            ctx.fillEllipse(in: CGRect(x: xPos, y: yPos, width: 72, height: 72))
        }

        return pixelBuffer
    }

    private func dispatchFrame(position: CameraPosition, pixelBuffer: CVPixelBuffer, timeStampNs: Int64) {
        frameCountsLock.withLock { counts in
            switch position {
            case .front: counts.front += 1
            case .back: counts.back += 1
            }
        }
        let handler = frameHandlerLock.withLock { $0 }
        handler?(position, pixelBuffer, timeStampNs)
    }

    @MainActor
    private func startFPSMonitor(epoch: Int) {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 1.0, repeating: 1.0)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let snapshot = self.frameCountsLock.withLock { counts -> (front: Int, back: Int) in
                let copy = counts
                counts = (0, 0)
                return copy
            }
            self.frontFPS = snapshot.front
            self.backFPS = snapshot.back
        }

        _ = installAndResumeTimer(timer, epoch: epoch, keyPath: \.fpsTimer)
    }

    private func installAndResumeTimer(
        _ timer: DispatchSourceTimer,
        epoch: Int,
        keyPath: WritableKeyPath<CaptureSyncState, DispatchSourceTimer?>
    ) -> Bool {
        let installed = stateLock.withLock { state -> Bool in
            state[keyPath: keyPath]?.cancel()
            state[keyPath: keyPath] = nil
            guard state.epoch == epoch, state.shouldBeRunning else { return false }
            state[keyPath: keyPath] = timer
            timer.resume()
            return true
        }
        if !installed {
            // Balance initial suspend count before ARC deallocates the timer.
            timer.cancel()
            timer.resume()
        }
        return installed
    }
}

extension MultiCamCaptureManager: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard pts.isNumeric, pts.seconds.isFinite else { return }
        let timeStampNs = Int64(pts.seconds * Double(NSEC_PER_SEC))

        if output === frontOutput {
            dispatchFrame(position: .front, pixelBuffer: pixelBuffer, timeStampNs: timeStampNs)
        } else if output === backOutput {
            dispatchFrame(position: .back, pixelBuffer: pixelBuffer, timeStampNs: timeStampNs)
        }
    }
}
