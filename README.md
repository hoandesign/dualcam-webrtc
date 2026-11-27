# DualCam WebRTC POC (iOS MultiCam + Next.js/Vercel)

[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](./LICENSE)

A peer-to-peer (P2P) WebRTC proof of concept that captures **both Front and Back cameras simultaneously** on iPhone (`AVCaptureMultiCamSession`) and streams them as two independent video tracks to a Next.js web viewer.

## Project Structure

- `web/` — Next.js 16 (App Router) web viewer receiving both video streams plus the HTTP signaling API (`/api/signal`).
- `ios/DualCamP2P/` — iOS app built with SwiftUI, `AVCaptureMultiCamSession`, and `stasel/WebRTC` (Swift Package Manager).
- `docs/plans/` — Architecture overview and implementation notes.
- `LICENSE` — MIT License.

---

## 1. Run the Web Viewer & Signaling Server

### Local Development (Local Wi-Fi)

```bash
cd web
npm install
npm run dev
```

Open `http://localhost:3000` in your browser (or `http://<your-mac-lan-ip>:3000` to test from an iPhone on the same local network).

### Deploy to Vercel

> **Important:** In Vercel serverless deployments, requests may hit different instances. Configure **Upstash Redis** (free tier works) in your Vercel Project Environment Variables:
> - `UPSTASH_REDIS_REST_URL`
> - `UPSTASH_REDIS_REST_TOKEN`
>
> (Alternatively, `KV_REST_API_URL` and `KV_REST_API_TOKEN` are also supported.) When running locally without Redis credentials, the server automatically falls back to an in-memory store.

```bash
cd web
vercel --prod
```

Optional environment variables for pre-filling TURN relay credentials in the web viewer:
- `NEXT_PUBLIC_TURN_URL`
- `NEXT_PUBLIC_TURN_USERNAME`
- `NEXT_PUBLIC_TURN_CREDENTIAL`

---

## 2. Run the iOS App (`DualCamP2P`)

### Requirements

- **iPhone XS / XR or newer** (A12 chip or later, supporting `AVCaptureMultiCamSession`).
- **Xcode 16+** / Swift 5+ (iOS Deployment Target 16.0).
- When running on the **iOS Simulator**, the app automatically switches to **Test Pattern Mode**, generating two synthetic video streams (Front + Back) so you can still test the dual-stream WebRTC connection end to end.

### Setup & Launch

1. Open `ios/DualCamP2P/DualCamP2P.xcodeproj` in Xcode.
2. Wait for Xcode to resolve and download the `stasel/WebRTC` Swift Package (`158.0.0`).
3. Select the **DualCamP2P** target → **Signing & Capabilities** and choose your Apple Developer **Team** (and update the Bundle Identifier if needed).
4. Select your physical iPhone (or Simulator) in the toolbar and click **Run (⌘R)**.
5. In the Web Viewer: enter a room code (for example `POC-01`) and click **Connect & Wait for iPhone**.
6. On your iPhone: enter the Web Viewer URL (for example `https://your-app.vercel.app` or `http://192.168.x.x:3000`), enter the same room code `POC-01`, and tap **Start 2-Cam Call**.

---

## 3. Networking Notes (Cellular / Strict NAT)

- When the iPhone and browser are on the same Wi-Fi network, WebRTC connects directly using the default STUN servers.
- When testing across different networks (such as iPhone on 4G/5G behind symmetric NAT or a strict firewall), open **TURN Settings** in both the Web Viewer and iOS app and enter your TURN relay server details (for example, Metered or Cloudflare Calls).

---

## License

This project is licensed under the [MIT License](./LICENSE).
