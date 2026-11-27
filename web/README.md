# DualCam Web Viewer & Signaling Server

Next.js 16 (App Router) application providing:

- **Dual-stream WebRTC viewer (`/`):** Displays simultaneous Front and Back iOS camera streams in Side-by-Side or swappable Picture-in-Picture (PiP) layouts with live `getStats()` telemetry (resolution, FPS, bitrate) and configurable TURN settings.
- **HTTP signaling API (`/api/signal`):** Supports Upstash Redis / Vercel KV via REST for serverless deployments, with an automatic in-memory fallback for local development.

See the root [README.md](../README.md) for full end-to-end setup instructions with the iOS app.

## Scripts

```bash
npm install      # Install dependencies
npm run dev      # Start local development server (http://localhost:3000)
npm test         # Run TypeScript unit tests
npm run lint     # Run ESLint
npm run build    # Build production bundle
```

## Environment Variables

- `UPSTASH_REDIS_REST_URL` / `UPSTASH_REDIS_REST_TOKEN` (or `KV_REST_API_URL` / `KV_REST_API_TOKEN`) — Required for multi-instance serverless deployments such as Vercel.
- `NEXT_PUBLIC_TURN_URL`, `NEXT_PUBLIC_TURN_USERNAME`, `NEXT_PUBLIC_TURN_CREDENTIAL` — Optional defaults for the TURN settings panel.

## License

Licensed under the [MIT License](../LICENSE).
