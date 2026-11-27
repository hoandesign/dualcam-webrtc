# DualCam WebRTC POC — Implementation Plan

## Goal
Build a working Proof-of-Concept (POC) demonstrating an iOS app that captures **Front and Back cameras simultaneously** (`AVCaptureMultiCamSession`) and streams them as **2 separate WebRTC video tracks** (`front` + `back`) over a Peer-to-Peer (P2P) connection to a Next.js Web Viewer hosted on Vercel.

## Architecture Overview
1. **Web Viewer & Signaling (`web/` — Next.js 16 App Router + TypeScript + Tailwind CSS):**
   - `POST / GET / DELETE /api/signal`: Stateless-friendly HTTP signaling endpoint supporting dual storage:
     - **Upstash Redis / Vercel KV** via REST (`UPSTASH_REDIS_REST_URL` / `KV_REST_API_URL`) for multi-instance Vercel serverless production.
     - **In-memory store** fallback for local single-process testing (`next dev` / `next start`) with clear UI warning when deployed without Redis.
   - **WebRTC Dual-Stream Receiver (`DualCamViewer`):**
     - Creates per-track `MediaStream([event.track])` wrappers (preventing Chrome/Safari `event.streams[0]` bundling bugs).
     - Maps tracks reliably via `trackMap` (`mid` + `streamId`) sent in the offer, with deterministic fallback.
     - Displays Front & Back feeds in Side-by-Side or Swappable PiP layout, plus live `getStats()` diagnostics (FPS, resolution, bitrate) and configurable STUN/TURN.
2. **iOS Dual-Camera Broadcaster (`ios/DualCamP2P/` — SwiftUI + AVFoundation + `stasel/WebRTC` 158.0.0):**
   - `MultiCamCaptureManager`: Configures `AVCaptureMultiCamSession` (`supportedMultiCamDeviceSets`), selects multi-cam-compatible `540p`/`720p` `420f` formats at 24–30 fps, sets `automaticallyConfiguresApplicationAudioSession = false` to avoid `AVAudioSession` conflicts with WebRTC, and outputs separate `front` & `back` `CVPixelBuffer` frames on isolated queues.
   - `WebRTCDualStreamClient`: Creates two independent `RTCVideoSource` + `RTCVideoCapturer` + `RTCVideoTrack` pairs (`front-stream`, `back-stream`) plus 1 `RTCAudioTrack`, caps uplink bitrate per stream, extracts transceiver `mid` values after offer creation, and exchanges SDP/ICE via `SignalingClient`.
   - `DualPreviewView` & `ContentView`: Live local dual preview (`AVCaptureVideoPreviewLayer(sessionWithNoConnection:)`), configurable Server URL + Room Code, quality preset, mic mute, and live FPS/ICE telemetry. Also includes a clean Simulator fallback pattern when hardware cameras are unavailable.

## Execution Checklist
1. Initialize repository and `docs/plans/IMPLEMENTATION_PLAN.md`.
2. Scaffold and implement Next.js signaling API (`/api/signal`), storage adapter (`memory` + Redis REST), dual-track WebRTC viewer UI, and unit tests.
3. Scaffold Xcode project (`DualCamP2P.xcodeproj`) with `stasel/WebRTC` (158.0.0), implement MultiCam capture, dual-stream WebRTC client, signaling client, SwiftUI views, and unit tests.
4. Build and run automated tests for both Web (`npm test`, `npm run build`, `npm run lint`) and iOS (`xcodebuild test` / `xcodebuild build` for `iphoneos` & `iphonesimulator`).
5. Run an independent code review and fix all defects prior to release.
6. Publish under the MIT License and deploy `web/` to Vercel.
