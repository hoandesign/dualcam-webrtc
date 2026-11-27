import AVFoundation
import Foundation

enum CameraPosition: String, Codable, Sendable {
    case front
    case back
}

enum VideoQualityPreset: String, CaseIterable, Identifiable, Sendable {
    case p540 = "540p"
    case p720 = "720p"

    var id: String { rawValue }

    var targetWidth: Int32 {
        switch self {
        case .p540: return 960
        case .p720: return 1280
        }
    }

    var targetHeight: Int32 {
        switch self {
        case .p540: return 540
        case .p720: return 720
        }
    }

    var targetFPS: Int32 { 24 }

    var maxBitrateBps: Int {
        switch self {
        case .p540: return 750_000
        case .p720: return 1_200_000
        }
    }
}

struct TrackMap: Codable, Equatable, Sendable {
    var frontMid: String?
    var backMid: String?
    var frontStreamId: String?
    var backStreamId: String?
}

struct SessionDescriptionDTO: Codable, Equatable, Sendable {
    let sdp: String
    let type: String
    let trackMap: TrackMap?
    let updatedAt: Double
}

struct IceCandidateDTO: Codable, Equatable, Sendable {
    let id: String
    let candidate: String
    let sdpMid: String?
    let sdpMLineIndex: Int32
}

struct RoomSnapshot: Codable, Equatable, Sendable {
    let roomId: String
    let status: String
    let offer: SessionDescriptionDTO?
    let answer: SessionDescriptionDTO?
    let callerCandidates: [IceCandidateDTO]
    let viewerCandidates: [IceCandidateDTO]
    let nextCallerIndex: Int
    let nextViewerIndex: Int
    let storageMode: String
    let isVercelWithoutRedis: Bool
    let updatedAt: Double
}

enum RoomCodeValidator {
    static func normalize(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard trimmed.count >= 2, trimmed.count <= 32 else { return nil }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-")
        guard trimmed.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
        return trimmed
    }

    static func generateRandom() -> String {
        let code = Int.random(in: 1000...9999)
        return "CAM-\(code)"
    }
}

enum ServerURLHelper {
    static func normalizedBaseURL(_ raw: String) -> URL? {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if !trimmed.contains("://") {
            let hostPart = trimmed.split(separator: "/").first.map(String.init) ?? trimmed
            let hostOnly = (hostPart.split(separator: ":").first.map(String.init) ?? hostPart).lowercased()
            let isPrivate172 = Self.isRFC1918Block172(hostOnly)
            let isLocal = hostOnly == "localhost"
                || hostOnly.hasSuffix(".local")
                || hostOnly.hasPrefix("127.")
                || hostOnly.hasPrefix("192.168.")
                || hostOnly.hasPrefix("10.")
                || isPrivate172
            trimmed = (isLocal ? "http://" : "https://") + trimmed
        }
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil else {
            return nil
        }
        return url
    }

    private static func isRFC1918Block172(_ host: String) -> Bool {
        let parts = host.split(separator: ".")
        guard parts.count == 4, parts[0] == "172", let second = Int(parts[1]) else {
            return false
        }
        return (16...31).contains(second)
    }
}

struct FormatDimensions: Equatable, Sendable {
    let width: Int32
    let height: Int32
    let minFrameRate: Double
    let maxFrameRate: Double
    let isMultiCamSupported: Bool
    let isFullRangeNV12: Bool

    var isSixteenByNine: Bool {
        guard height > 0 else { return false }
        let ratio = Double(width) / Double(height)
        return abs(ratio - (16.0 / 9.0)) < 0.05
    }
}

enum MultiCamFormatSelector {
    /// Picks the best multi-cam-supported 16:9 format matching the target resolution and FPS.
    static func bestIndex(in candidates: [FormatDimensions], preset: VideoQualityPreset) -> Int? {
        let targetW = preset.targetWidth
        let targetH = preset.targetHeight
        let desiredFPS = Double(preset.targetFPS)

        let multiCamFormats = candidates.enumerated().filter { $0.element.isMultiCamSupported }
        guard !multiCamFormats.isEmpty else { return nil }

        let fpsCompatible = multiCamFormats.filter {
            $0.element.minFrameRate <= desiredFPS && $0.element.maxFrameRate >= desiredFPS
        }
        let pool = fpsCompatible.isEmpty ? multiCamFormats : fpsCompatible

        let sorted = pool.sorted { lhs, rhs in
            let l = lhs.element
            let r = rhs.element

            if l.isFullRangeNV12 != r.isFullRangeNV12 {
                return l.isFullRangeNV12
            }

            if l.isSixteenByNine != r.isSixteenByNine {
                return l.isSixteenByNine
            }

            let lCoversTarget = l.width >= targetW && l.height >= targetH
            let rCoversTarget = r.width >= targetW && r.height >= targetH
            if lCoversTarget != rCoversTarget {
                return lCoversTarget
            }

            let lDist = abs(l.width - targetW) + abs(l.height - targetH)
            let rDist = abs(r.width - targetW) + abs(r.height - targetH)
            if lDist != rDist {
                return lDist < rDist
            }

            return l.maxFrameRate < r.maxFrameRate
        }

        return sorted.first?.offset
    }

    static func bestDeviceFormat(for device: AVCaptureDevice, preset: VideoQualityPreset) -> AVCaptureDevice.Format? {
        let formats = device.formats
        let descriptors: [FormatDimensions] = formats.map { format in
            let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            let subType = CMFormatDescriptionGetMediaSubType(format.formatDescription)
            let minRate = format.videoSupportedFrameRateRanges.map(\.minFrameRate).min() ?? 0
            let maxRate = format.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0
            return FormatDimensions(
                width: dims.width,
                height: dims.height,
                minFrameRate: minRate,
                maxFrameRate: maxRate,
                isMultiCamSupported: format.isMultiCamSupported,
                isFullRangeNV12: subType == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            )
        }
        guard let idx = bestIndex(in: descriptors, preset: preset) else { return nil }
        return formats[idx]
    }

    static func clampedFrameDuration(
        desiredFPS: Double,
        ranges: [(minDuration: CMTime, maxDuration: CMTime)]
    ) -> CMTime? {
        guard desiredFPS > 0, !ranges.isEmpty else { return nil }
        let desired = CMTimeMakeWithSeconds(1.0 / desiredFPS, preferredTimescale: 600)

        if let exact = ranges.first(where: { $0.minDuration <= desired && desired <= $0.maxDuration }) {
            _ = exact
            return desired
        }

        // Clamp into the nearest range's exact CMTime bounds so activeVideoMinFrameDuration never throws NSInvalidArgumentException
        let targetSec = desired.seconds
        guard let nearest = ranges.min(by: { lhs, rhs in
            let d0 = targetSec < lhs.minDuration.seconds
                ? (lhs.minDuration.seconds - targetSec)
                : (targetSec - lhs.maxDuration.seconds)
            let d1 = targetSec < rhs.minDuration.seconds
                ? (rhs.minDuration.seconds - targetSec)
                : (targetSec - rhs.maxDuration.seconds)
            return d0 < d1
        }) else {
            return nil
        }

        if desired < nearest.minDuration {
            return nearest.minDuration
        }
        if desired > nearest.maxDuration {
            return nearest.maxDuration
        }
        return desired
    }
}
