"use client";

import { useCallback, useEffect, useRef, useState, useSyncExternalStore } from "react";
import {
  type CameraPosition,
  normalizeRoomId,
  type RoomSnapshot,
  type TrackMap,
} from "@/lib/signaling-types";
import { classifyIncomingVideoTrack } from "@/lib/track-classifier";

type LayoutMode = "side-by-side" | "pip";

interface StreamStats {
  width: number;
  height: number;
  fps: number;
  kbps: number;
}

interface TurnConfig {
  turnUrl: string;
  turnUsername: string;
  turnCredential: string;
}

const DEFAULT_ROOM_ID = "POC-01";
const TURN_STORAGE_KEY = "dualcam_turn_config_v1";
const EMPTY_TURN_CONFIG: TurnConfig = {
  turnUrl: process.env.NEXT_PUBLIC_TURN_URL ?? "",
  turnUsername: process.env.NEXT_PUBLIC_TURN_USERNAME ?? "",
  turnCredential: process.env.NEXT_PUBLIC_TURN_CREDENTIAL ?? "",
};

let cachedTurnRaw: string | null = null;
let cachedTurnSnapshot: TurnConfig = EMPTY_TURN_CONFIG;

function subscribeTurnStorage(callback: () => void): () => void {
  if (typeof window === "undefined") return () => {};
  const handler = () => callback();
  window.addEventListener("storage", handler);
  window.addEventListener("dualcam-turn-updated", handler);
  return () => {
    window.removeEventListener("storage", handler);
    window.removeEventListener("dualcam-turn-updated", handler);
  };
}

function getClientTurnSnapshot(): TurnConfig {
  if (typeof window === "undefined") return EMPTY_TURN_CONFIG;
  try {
    const raw = window.localStorage.getItem(TURN_STORAGE_KEY);
    if (raw === cachedTurnRaw) return cachedTurnSnapshot;
    if (!raw) {
      cachedTurnRaw = raw;
      cachedTurnSnapshot = EMPTY_TURN_CONFIG;
      return cachedTurnSnapshot;
    }
    const parsed = JSON.parse(raw) as Record<string, unknown>;
    cachedTurnRaw = raw;
    cachedTurnSnapshot = {
      turnUrl: typeof parsed.turnUrl === "string" ? parsed.turnUrl : EMPTY_TURN_CONFIG.turnUrl,
      turnUsername:
        typeof parsed.turnUsername === "string"
          ? parsed.turnUsername
          : EMPTY_TURN_CONFIG.turnUsername,
      turnCredential:
        typeof parsed.turnCredential === "string"
          ? parsed.turnCredential
          : EMPTY_TURN_CONFIG.turnCredential,
    };
    return cachedTurnSnapshot;
  } catch {
    cachedTurnRaw = null;
    cachedTurnSnapshot = EMPTY_TURN_CONFIG;
    return EMPTY_TURN_CONFIG;
  }
}

function getServerTurnSnapshot(): TurnConfig {
  return EMPTY_TURN_CONFIG;
}

function buildIceServers(turn: TurnConfig): RTCIceServer[] {
  const servers: RTCIceServer[] = [
    { urls: "stun:stun.l.google.com:19302" },
    { urls: "stun:stun1.l.google.com:19302" },
  ];
  const url = turn.turnUrl.trim();
  if (url) {
    servers.push({
      urls: url,
      username: turn.turnUsername.trim() || undefined,
      credential: turn.turnCredential.trim() || undefined,
    });
  }
  return servers;
}

function createRandomRoomId(): string {
  const suffix = Math.floor(1000 + Math.random() * 9000);
  return `CAM-${suffix}`;
}

export default function DualCamViewer() {
  const [roomId, setRoomId] = useState(DEFAULT_ROOM_ID);
  const [isListening, setIsListening] = useState(false);
  const [isDisconnecting, setIsDisconnecting] = useState(false);
  const [isResetting, setIsResetting] = useState(false);
  const [roomStatus, setRoomStatus] = useState<string>("idle");
  const [iceState, setIceState] = useState<string>("new");
  const [storageMode, setStorageMode] = useState<"memory" | "redis" | null>(null);
  const [showRedisWarning, setShowRedisWarning] = useState(false);
  const [errorMsg, setErrorMsg] = useState<string | null>(null);

  const [layoutMode, setLayoutMode] = useState<LayoutMode>("side-by-side");
  const [primaryCam, setPrimaryCam] = useState<CameraPosition>("back");
  const [mirrorFront, setMirrorFront] = useState(false);
  const [hasFrontTrack, setHasFrontTrack] = useState(false);
  const [hasBackTrack, setHasBackTrack] = useState(false);
  const [isMuted, setIsMuted] = useState(false);
  const [autoplayBlocked, setAutoplayBlocked] = useState(false);

  const [frontStats, setFrontStats] = useState<StreamStats | null>(null);
  const [backStats, setBackStats] = useState<StreamStats | null>(null);
  const [showTurnPanel, setShowTurnPanel] = useState(false);

  const turnConfig = useSyncExternalStore(
    subscribeTurnStorage,
    getClientTurnSnapshot,
    getServerTurnSnapshot
  );

  const frontVideoRef = useRef<HTMLVideoElement | null>(null);
  const backVideoRef = useRef<HTMLVideoElement | null>(null);
  const frontStreamRef = useRef<MediaStream | null>(null);
  const backStreamRef = useRef<MediaStream | null>(null);
  const audioRef = useRef<HTMLAudioElement | null>(null);

  const pcRef = useRef<RTCPeerConnection | null>(null);
  const pollTimerRef = useRef<ReturnType<typeof setTimeout> | null>(null);
  const statsTimerRef = useRef<ReturnType<typeof setInterval> | null>(null);
  const abortControllerRef = useRef<AbortController | null>(null);
  const sessionEpochRef = useRef<number>(0);
  const pollLoopIdRef = useRef<number>(0);

  const activeOfferTimestampRef = useRef<number>(0);
  const nextCallerIdxRef = useRef<number>(0);
  const preserveErrorOnNextTickRef = useRef<boolean>(false);
  const assignedTracksRef = useRef<{ front: boolean; back: boolean }>({ front: false, back: false });
  const trackMapRef = useRef<TrackMap | null>(null);
  const trackPositionsByMidRef = useRef<Map<string, CameraPosition>>(new Map());
  const prevBytesByTrackRef = useRef<Map<string, { bytes: number; ts: number }>>(new Map());
  const listeningRef = useRef(false);

  const syncVideoElement = useCallback(
    (el: HTMLVideoElement | null, stream: MediaStream | null) => {
      if (!el) return;
      if (el.srcObject !== stream) {
        el.srcObject = stream;
      }
      if (stream && el.paused) {
        el.play().catch(() => undefined);
      }
    },
    []
  );

  // Re-attach live streams whenever layout switches or PiP swaps primary camera, without firing on stats ticks.
  useEffect(() => {
    syncVideoElement(frontVideoRef.current, frontStreamRef.current);
    syncVideoElement(backVideoRef.current, backStreamRef.current);
  }, [layoutMode, primaryCam, hasFrontTrack, hasBackTrack, syncVideoElement]);

  const closeLocalPeerConnection = useCallback((pc: RTCPeerConnection) => {
    pc.ontrack = null;
    pc.onicecandidate = null;
    pc.oniceconnectionstatechange = null;
    pc.close();
  }, []);

  const persistTurnConfig = (next: TurnConfig) => {
    try {
      window.localStorage.setItem(TURN_STORAGE_KEY, JSON.stringify(next));
      window.dispatchEvent(new Event("dualcam-turn-updated"));
    } catch {
      // Ignore storage failures in private browsing
    }
  };

  const cleanupPeerConnection = useCallback(() => {
    if (statsTimerRef.current) {
      clearInterval(statsTimerRef.current);
      statsTimerRef.current = null;
    }
    if (pcRef.current) {
      closeLocalPeerConnection(pcRef.current);
      pcRef.current = null;
    }
    frontStreamRef.current = null;
    backStreamRef.current = null;
    if (frontVideoRef.current) frontVideoRef.current.srcObject = null;
    if (backVideoRef.current) backVideoRef.current.srcObject = null;
    if (audioRef.current) audioRef.current.srcObject = null;

    assignedTracksRef.current = { front: false, back: false };
    trackMapRef.current = null;
    trackPositionsByMidRef.current.clear();
    prevBytesByTrackRef.current.clear();
    setHasFrontTrack(false);
    setHasBackTrack(false);
    setFrontStats(null);
    setBackStats(null);
    setAutoplayBlocked(false);
    setIceState("new");
  }, [closeLocalPeerConnection]);

  const stopListening = useCallback(
    async (sendEndSignal = false) => {
      sessionEpochRef.current += 1;
      pollLoopIdRef.current += 1;
      listeningRef.current = false;
      setIsDisconnecting(sendEndSignal);
      abortControllerRef.current?.abort();
      abortControllerRef.current = null;

      if (pollTimerRef.current) {
        clearTimeout(pollTimerRef.current);
        pollTimerRef.current = null;
      }
      cleanupPeerConnection();
      activeOfferTimestampRef.current = 0;
      nextCallerIdxRef.current = 0;
      setRoomStatus("idle");

      if (sendEndSignal) {
        const normalized = normalizeRoomId(roomId);
        if (normalized) {
          try {
            const res = await fetch("/api/signal", {
              method: "POST",
              headers: { "Content-Type": "application/json" },
              body: JSON.stringify({ roomId: normalized, action: "end" }),
            });
            if (!res.ok) {
              setErrorMsg(`Failed to close room on server (HTTP ${res.status}).`);
            }
          } catch {
            setErrorMsg("Lost connection to server while closing room.");
          }
        }
      }

      setIsListening(false);
      setIsDisconnecting(false);
    },
    [cleanupPeerConnection, roomId]
  );

  useEffect(() => {
    return () => {
      sessionEpochRef.current += 1;
      pollLoopIdRef.current += 1;
      listeningRef.current = false;
      abortControllerRef.current?.abort();
      if (pollTimerRef.current) clearTimeout(pollTimerRef.current);
      if (statsTimerRef.current) clearInterval(statsTimerRef.current);
      if (pcRef.current) {
        closeLocalPeerConnection(pcRef.current);
        pcRef.current = null;
      }
    };
  }, [closeLocalPeerConnection]);

  const attachStatsPolling = useCallback((pc: RTCPeerConnection, epoch: number) => {
    if (statsTimerRef.current) clearInterval(statsTimerRef.current);
    statsTimerRef.current = setInterval(async () => {
      if (epoch !== sessionEpochRef.current || pc.connectionState === "closed") return;
      try {
        const reports = await pc.getStats();
        if (epoch !== sessionEpochRef.current) return;
        reports.forEach((report) => {
          if (report.type !== "inbound-rtp" || report.kind !== "video") return;
          const r = report as RTCInboundRtpStreamStats & {
            mid?: string;
            frameWidth?: number;
            frameHeight?: number;
            framesPerSecond?: number;
            bytesReceived?: number;
          };
          const mid = r.mid;
          if (!mid) return;
          const position = trackPositionsByMidRef.current.get(mid);
          if (!position) return;

          const nowTs = r.timestamp || performance.now();
          const bytes = r.bytesReceived ?? 0;
          const prev = prevBytesByTrackRef.current.get(mid);
          let kbps = 0;
          if (prev && nowTs > prev.ts) {
            const deltaBits = Math.max(0, bytes - prev.bytes) * 8;
            const deltaSec = (nowTs - prev.ts) / 1000;
            kbps = Math.round(deltaBits / deltaSec / 1000);
          }
          prevBytesByTrackRef.current.set(mid, { bytes, ts: nowTs });

          const statPayload: StreamStats = {
            width: r.frameWidth ?? 0,
            height: r.frameHeight ?? 0,
            fps: Math.round(r.framesPerSecond ?? 0),
            kbps,
          };
          if (position === "front") setFrontStats(statPayload);
          else setBackStats(statPayload);
        });
      } catch {
        // Ignore transient getStats errors during teardown
      }
    }, 1500);
  }, []);

  const postViewerCandidateWithRetry = useCallback(
    async (
      normalizedRoomId: string,
      candidate: RTCIceCandidate,
      epoch: number,
      pc: RTCPeerConnection
    ) => {
      const payload = JSON.stringify({
        roomId: normalizedRoomId,
        action: "candidate",
        role: "viewer",
        candidate: candidate.candidate,
        sdpMid: candidate.sdpMid,
        sdpMLineIndex: candidate.sdpMLineIndex ?? 0,
      });

      for (let attempt = 0; attempt < 2; attempt += 1) {
        if (pc !== pcRef.current || epoch !== sessionEpochRef.current || !listeningRef.current) {
          return;
        }
        try {
          const res = await fetch("/api/signal", {
            method: "POST",
            headers: { "Content-Type": "application/json" },
            body: payload,
            signal: abortControllerRef.current?.signal,
          });
          if (res.ok) return;
        } catch (err) {
          if (err instanceof DOMException && err.name === "AbortError") return;
        }
        if (attempt === 0) {
          await new Promise((resolve) => setTimeout(resolve, 400));
        }
      }
      if (pc === pcRef.current && epoch === sessionEpochRef.current && listeningRef.current) {
        setErrorMsg("Failed to send some ICE candidates to the server.");
      }
    },
    []
  );

  const acceptOffer = useCallback(
    async (
      normalizedRoomId: string,
      offer: NonNullable<RoomSnapshot["offer"]>,
      epoch: number
    ) => {
      cleanupPeerConnection();
      trackMapRef.current = offer.trackMap ?? null;

      const pc = new RTCPeerConnection({
        iceServers: buildIceServers(turnConfig),
      });
      pcRef.current = pc;
      attachStatsPolling(pc, epoch);

      pc.oniceconnectionstatechange = () => {
        if (epoch !== sessionEpochRef.current) return;
        setIceState(pc.iceConnectionState);
      };

      pc.onicecandidate = (event) => {
        if (!event.candidate || !event.candidate.candidate) return;
        void postViewerCandidateWithRetry(normalizedRoomId, event.candidate, epoch, pc);
      };

      pc.ontrack = (event) => {
        if (epoch !== sessionEpochRef.current) return;
        const track = event.track;
        // Wrap each track in its own MediaStream so Chrome/Safari render both tracks independently.
        const singleStream = new MediaStream([track]);

        if (track.kind === "audio") {
          if (audioRef.current) {
            audioRef.current.srcObject = singleStream;
            audioRef.current.play().catch(() => {
              setAutoplayBlocked(true);
            });
          }
          return;
        }

        if (track.kind === "video") {
          const mid = event.transceiver?.mid ?? null;
          const streamIds = event.streams.map((s) => s.id);
          const position = classifyIncomingVideoTrack({
            mid,
            streamIds,
            trackMap: trackMapRef.current,
            assigned: assignedTracksRef.current,
          });

          if (mid) {
            trackPositionsByMidRef.current.set(mid, position);
          }

          if (position === "front") {
            assignedTracksRef.current.front = true;
            frontStreamRef.current = singleStream;
            setHasFrontTrack(true);
            syncVideoElement(frontVideoRef.current, singleStream);
          } else {
            assignedTracksRef.current.back = true;
            backStreamRef.current = singleStream;
            setHasBackTrack(true);
            syncVideoElement(backVideoRef.current, singleStream);
          }
        }
      };

      try {
        await pc.setRemoteDescription({ type: "offer", sdp: offer.sdp });
        if (pc !== pcRef.current || epoch !== sessionEpochRef.current || !listeningRef.current) {
          closeLocalPeerConnection(pc);
          return;
        }

        const answer = await pc.createAnswer();
        if (pc !== pcRef.current || epoch !== sessionEpochRef.current || !listeningRef.current) {
          closeLocalPeerConnection(pc);
          return;
        }

        await pc.setLocalDescription(answer);
        if (pc !== pcRef.current || epoch !== sessionEpochRef.current || !listeningRef.current) {
          closeLocalPeerConnection(pc);
          return;
        }

        const answerRes = await fetch("/api/signal", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({
            roomId: normalizedRoomId,
            action: "answer",
            sdp: answer.sdp,
          }),
          signal: abortControllerRef.current?.signal,
        });

        if (!answerRes.ok) {
          const errPayload = (await answerRes.json().catch(() => ({}))) as { error?: string };
          throw new Error(errPayload.error || `Failed to send Answer (HTTP ${answerRes.status})`);
        }

        if (pc !== pcRef.current || epoch !== sessionEpochRef.current || !listeningRef.current) {
          closeLocalPeerConnection(pc);
          return;
        }

        activeOfferTimestampRef.current = offer.updatedAt;
      } catch (err) {
        closeLocalPeerConnection(pc);
        if (pc === pcRef.current && epoch === sessionEpochRef.current) {
          cleanupPeerConnection();
          activeOfferTimestampRef.current = 0;
        }
        throw err;
      }
    },
    [
      attachStatsPolling,
      cleanupPeerConnection,
      closeLocalPeerConnection,
      postViewerCandidateWithRetry,
      syncVideoElement,
      turnConfig,
    ]
  );

  const runPollLoop = useCallback(
    async (normalizedRoomId: string, pollId: number) => {
      const tick = async () => {
        if (pollId !== pollLoopIdRef.current || !listeningRef.current) return;
        const epoch = sessionEpochRef.current;
        let nextDelayMs = 750;

        try {
          const res = await fetch(
            `/api/signal?roomId=${encodeURIComponent(normalizedRoomId)}&sinceCaller=${nextCallerIdxRef.current}`,
            {
              cache: "no-store",
              signal: abortControllerRef.current?.signal,
            }
          );

          if (pollId !== pollLoopIdRef.current || epoch !== sessionEpochRef.current || !listeningRef.current) {
            return;
          }
          if (!res.ok) {
            let errMessage = `HTTP ${res.status}`;
            try {
              const errBody = (await res.json()) as { error?: string };
              if (errBody?.error) errMessage = errBody.error;
            } catch {
              // Non-JSON proxy/gateway response (e.g., 502/504 HTML)
            }
            throw new Error(errMessage);
          }

          const snapshot = (await res.json()) as RoomSnapshot;
          if (pollId !== pollLoopIdRef.current || epoch !== sessionEpochRef.current || !listeningRef.current) {
            return;
          }

          if (preserveErrorOnNextTickRef.current) {
            preserveErrorOnNextTickRef.current = false;
          } else {
            setErrorMsg(null);
          }
          setStorageMode(snapshot.storageMode);
          setShowRedisWarning(snapshot.isVercelWithoutRedis);
          setRoomStatus(snapshot.status);

          if (snapshot.status === "ended" || snapshot.status === "waiting") {
            if (activeOfferTimestampRef.current !== 0) {
              cleanupPeerConnection();
              activeOfferTimestampRef.current = 0;
              nextCallerIdxRef.current = 0;
            }
          } else if (
            snapshot.offer &&
            snapshot.offer.updatedAt !== activeOfferTimestampRef.current
          ) {
            nextCallerIdxRef.current = 0;
            await acceptOffer(normalizedRoomId, snapshot.offer, epoch);
            if (epoch === sessionEpochRef.current && listeningRef.current) {
              nextDelayMs = 150;
            }
          } else if (snapshot.callerCandidates.length > 0 && activeOfferTimestampRef.current > 0) {
            nextCallerIdxRef.current = snapshot.nextCallerIndex;
            const pc = pcRef.current;
            for (const item of snapshot.callerCandidates) {
              if (
                pc !== pcRef.current ||
                epoch !== sessionEpochRef.current ||
                !listeningRef.current
              ) {
                break;
              }
              if (pc && pc.remoteDescription) {
                await pc
                  .addIceCandidate({
                    candidate: item.candidate,
                    sdpMid: item.sdpMid,
                    sdpMLineIndex: item.sdpMLineIndex,
                  })
                  .catch(() => undefined);
              }
            }
          }

          if (pcRef.current?.iceConnectionState === "connected" && nextDelayMs > 200) {
            nextDelayMs = 2000;
          }
        } catch (err) {
          if (err instanceof DOMException && err.name === "AbortError") return;
          if (epoch === sessionEpochRef.current) {
            setErrorMsg(err instanceof Error ? err.message : "Signaling connection error");
          }
          nextDelayMs = 1500;
        }

        if (pollId === pollLoopIdRef.current && epoch === sessionEpochRef.current && listeningRef.current) {
          pollTimerRef.current = setTimeout(() => {
            void tick();
          }, nextDelayMs);
        }
      };

      await tick();
    },
    [acceptOffer, cleanupPeerConnection]
  );

  const startListening = useCallback(async () => {
    if (listeningRef.current) return;

    const normalized = normalizeRoomId(roomId);
    if (!normalized) {
      setErrorMsg("Room code must be 2–32 characters (letters, numbers, '-' or '_').");
      return;
    }

    sessionEpochRef.current += 1;
    pollLoopIdRef.current += 1;
    const pollId = pollLoopIdRef.current;
    abortControllerRef.current?.abort();
    abortControllerRef.current = new AbortController();

    setRoomId(normalized);
    setErrorMsg(null);
    cleanupPeerConnection();
    activeOfferTimestampRef.current = 0;
    nextCallerIdxRef.current = 0;
    listeningRef.current = true;
    setIsListening(true);
    setRoomStatus("waiting");

    await runPollLoop(normalized, pollId);
  }, [cleanupPeerConnection, roomId, runPollLoop]);

  const handleResetRoom = async () => {
    if (isResetting || isDisconnecting) return;
    const normalized = normalizeRoomId(roomId);
    if (!normalized) return;

    setIsResetting(true);
    if (pollTimerRef.current) {
      clearTimeout(pollTimerRef.current);
      pollTimerRef.current = null;
    }
    pollLoopIdRef.current += 1;
    const nextPollId = pollLoopIdRef.current;
    abortControllerRef.current?.abort();
    abortControllerRef.current = new AbortController();
    const startEpoch = sessionEpochRef.current;

    try {
      const res = await fetch("/api/signal", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ roomId: normalized, action: "reset" }),
        signal: abortControllerRef.current.signal,
      });
      if (!res.ok) {
        const body = (await res.json().catch(() => ({}))) as { error?: string };
        preserveErrorOnNextTickRef.current = true;
        setErrorMsg(body.error || `Failed to reset room (HTTP ${res.status}).`);
      } else if (startEpoch === sessionEpochRef.current) {
        sessionEpochRef.current += 1;
        cleanupPeerConnection();
        activeOfferTimestampRef.current = 0;
        nextCallerIdxRef.current = 0;
        preserveErrorOnNextTickRef.current = false;
        setErrorMsg(null);
        setRoomStatus("waiting");
      }
    } catch (err) {
      if (!(err instanceof DOMException && err.name === "AbortError")) {
        preserveErrorOnNextTickRef.current = true;
        setErrorMsg("Lost connection to server while resetting room.");
      }
    } finally {
      setIsResetting(false);
    }

    if (listeningRef.current && nextPollId === pollLoopIdRef.current) {
      void runPollLoop(normalized, nextPollId);
    }
  };

  const handleUnlockAudio = () => {
    if (!audioRef.current) return;
    audioRef.current.muted = false;
    setIsMuted(false);
    audioRef.current
      .play()
      .then(() => setAutoplayBlocked(false))
      .catch(() => undefined);
  };

  const toggleMute = () => {
    const next = !isMuted;
    setIsMuted(next);
    if (audioRef.current) {
      audioRef.current.muted = next;
      if (!next) {
        audioRef.current.play().catch(() => setAutoplayBlocked(true));
      }
    }
  };

  const renderCameraTile = (position: CameraPosition, isPipThumbnail = false) => {
    const isFront = position === "front";
    const hasTrack = isFront ? hasFrontTrack : hasBackTrack;
    const stats = isFront ? frontStats : backStats;

    return (
      <div
        key={`${layoutMode}-${position}`}
        className={`relative overflow-hidden rounded-2xl border border-zinc-800 bg-zinc-950 shadow-2xl ${
          isPipThumbnail
            ? "aspect-[9/16] w-32 ring-2 ring-emerald-400/70 transition hover:scale-[1.03] motion-reduce:transition-none motion-reduce:hover:scale-100 sm:w-44"
            : "aspect-[9/16] max-h-[72vh] w-full"
        }`}
      >
        <video
          key={`video-${layoutMode}-${position}`}
          ref={isFront ? frontVideoRef : backVideoRef}
          autoPlay
          playsInline
          muted
          className={`h-full w-full object-cover ${isFront && mirrorFront ? "-scale-x-100" : ""}`}
        />

        {!hasTrack && (
          <div className="absolute inset-0 flex flex-col items-center justify-center gap-2 bg-zinc-950/90 p-4 text-center">
            <span className="inline-flex h-10 w-10 items-center justify-center rounded-full border border-zinc-700 bg-zinc-900 text-xs font-semibold text-zinc-300">
              {isFront ? "FR" : "BK"}
            </span>
            <p className="text-sm font-medium text-zinc-200">
              {isFront ? "Front Camera" : "Back Camera"}
            </p>
            <p className="text-xs text-zinc-500">
              {isListening
                ? "Waiting for video stream from iPhone..."
                : "Click Connect & Wait for iPhone to start"}
            </p>
          </div>
        )}

        <div className="pointer-events-none absolute inset-x-0 top-0 flex items-center justify-between gap-2 bg-gradient-to-b from-black/75 to-transparent p-3">
          <span className="inline-flex items-center gap-1.5 rounded-full bg-black/60 px-2.5 py-1 text-xs font-medium text-white backdrop-blur">
            <span
              className={`h-2 w-2 rounded-full ${
                hasTrack ? "bg-emerald-400" : "bg-zinc-500"
              }`}
            />
            {isFront ? "Front Cam" : "Back Cam"}
          </span>

          {stats && stats.width > 0 && !isPipThumbnail && (
            <span className="rounded-full bg-black/60 px-2.5 py-1 font-mono text-[11px] text-zinc-200 backdrop-blur">
              {stats.width}×{stats.height} · {stats.fps}fps · {stats.kbps} kbps
            </span>
          )}
        </div>

        {isPipThumbnail && (
          <button
            type="button"
            onClick={() => setPrimaryCam(position)}
            aria-label={`Expand ${isFront ? "Front Camera" : "Back Camera"}`}
            className="absolute inset-0 flex items-end justify-center bg-transparent pb-1.5 text-[10px] font-medium text-white/90 drop-shadow focus:outline-none focus-visible:ring-2 focus-visible:ring-emerald-300"
          >
            Tap to expand
          </button>
        )}
      </div>
    );
  };

  return (
    <div className="min-h-screen bg-zinc-950 text-zinc-100">
      <audio ref={audioRef} autoPlay playsInline muted={isMuted} className="hidden" />

      <div className="mx-auto flex w-full max-w-6xl flex-col gap-5 px-4 py-6 sm:px-6">
        <header className="flex flex-col justify-between gap-4 rounded-2xl border border-zinc-800/80 bg-zinc-900/60 p-5 sm:flex-row sm:items-center">
          <div>
            <div className="flex items-center gap-2.5">
              <h1 className="text-xl font-semibold tracking-tight text-white">
                DualCam P2P Viewer
              </h1>
              <span className="rounded-full border border-emerald-500/30 bg-emerald-500/10 px-2.5 py-0.5 text-xs font-medium text-emerald-300">
                2-Stream WebRTC POC
              </span>
            </div>
            <p className="mt-1 text-sm text-zinc-400">
              Receive 2 simultaneous video streams (Front &amp; Back cameras) directly from the iOS app.
            </p>
          </div>

          <div className="flex flex-wrap items-center gap-2 text-xs">
            <span className="rounded-lg border border-zinc-800 bg-zinc-950 px-2.5 py-1.5 font-mono text-zinc-300">
              Room: {roomStatus}
            </span>
            <span className="rounded-lg border border-zinc-800 bg-zinc-950 px-2.5 py-1.5 font-mono text-zinc-300">
              ICE: {iceState}
            </span>
            {storageMode && (
              <span className="rounded-lg border border-zinc-800 bg-zinc-950 px-2.5 py-1.5 font-mono text-zinc-400">
                Store: {storageMode}
              </span>
            )}
          </div>
        </header>

        {showRedisWarning && (
          <div className="rounded-xl border border-amber-500/40 bg-amber-500/10 px-4 py-3 text-sm text-amber-200">
            <strong>Vercel deployment notice:</strong> The server does not have{" "}
            <code className="font-mono">UPSTASH_REDIS_REST_URL</code> configured, so signaling
            state is stored in per-instance memory and may not sync between iPhone &amp; Web. Add
            Upstash Redis (free tier) in Vercel Project Settings for reliable signaling.
          </div>
        )}

        {errorMsg && (
          <div
            role="alert"
            className="rounded-xl border border-rose-500/40 bg-rose-500/10 px-4 py-3 text-sm text-rose-200"
          >
            {errorMsg}
          </div>
        )}

        {autoplayBlocked && (
          <div className="flex items-center justify-between gap-4 rounded-xl border border-sky-500/40 bg-sky-500/10 px-4 py-3 text-sm text-sky-200">
            <span>Your browser blocked audio autoplay for this call.</span>
            <button
              type="button"
              onClick={handleUnlockAudio}
              className="rounded-lg bg-sky-500 px-3 py-1.5 text-xs font-semibold text-zinc-950 hover:bg-sky-400"
            >
              Enable Audio
            </button>
          </div>
        )}

        <section className="flex flex-wrap items-center justify-between gap-3 rounded-2xl border border-zinc-800/80 bg-zinc-900/40 p-4">
          <div className="flex flex-wrap items-center gap-2.5">
            <label htmlFor="room-input" className="text-xs font-medium text-zinc-400">
              Room code:
            </label>
            <input
              id="room-input"
              type="text"
              value={roomId}
              disabled={isListening}
              onChange={(e) => setRoomId(e.target.value.toUpperCase())}
              placeholder="POC-01"
              className="w-36 rounded-xl border border-zinc-700 bg-zinc-950 px-3 py-2 font-mono text-sm text-white uppercase outline-none focus:border-emerald-400 disabled:opacity-60"
            />
            {!isListening && (
              <button
                type="button"
                onClick={() => setRoomId(createRandomRoomId())}
                className="rounded-xl border border-zinc-700 bg-zinc-900 px-3 py-2 text-xs font-medium text-zinc-300 hover:bg-zinc-800"
              >
                Random code
              </button>
            )}

            {!isListening ? (
              <button
                type="button"
                onClick={() => void startListening()}
                className="rounded-xl bg-emerald-500 px-4 py-2 text-sm font-semibold text-zinc-950 transition hover:bg-emerald-400"
              >
                Connect &amp; Wait for iPhone
              </button>
            ) : (
              <>
                <button
                  type="button"
                  disabled={isDisconnecting || isResetting}
                  onClick={() => void stopListening(true)}
                  className="rounded-xl bg-rose-500 px-4 py-2 text-sm font-semibold text-white transition hover:bg-rose-400 disabled:opacity-60"
                >
                  {isDisconnecting ? "Disconnecting..." : "Disconnect"}
                </button>
                <button
                  type="button"
                  disabled={isDisconnecting || isResetting}
                  onClick={() => void handleResetRoom()}
                  className="rounded-xl border border-zinc-700 bg-zinc-900 px-3 py-2 text-xs font-medium text-zinc-300 hover:bg-zinc-800 disabled:opacity-60"
                >
                  {isResetting ? "Resetting..." : "Reset Room"}
                </button>
              </>
            )}
          </div>

          <div className="flex flex-wrap items-center gap-2">
            <div className="inline-flex rounded-xl border border-zinc-800 bg-zinc-950 p-1 text-xs">
              <button
                type="button"
                aria-pressed={layoutMode === "side-by-side"}
                onClick={() => setLayoutMode("side-by-side")}
                className={`rounded-lg px-3 py-1.5 font-medium transition ${
                  layoutMode === "side-by-side"
                    ? "bg-zinc-800 text-white"
                    : "text-zinc-400 hover:text-zinc-200"
                }`}
              >
                Side-by-Side
              </button>
              <button
                type="button"
                aria-pressed={layoutMode === "pip"}
                onClick={() => setLayoutMode("pip")}
                className={`rounded-lg px-3 py-1.5 font-medium transition ${
                  layoutMode === "pip"
                    ? "bg-zinc-800 text-white"
                    : "text-zinc-400 hover:text-zinc-200"
                }`}
              >
                Picture-in-Picture (PiP)
              </button>
            </div>

            <button
              type="button"
              aria-pressed={mirrorFront}
              onClick={() => setMirrorFront((v) => !v)}
              className="rounded-xl border border-zinc-700 bg-zinc-900 px-3 py-2 text-xs font-medium text-zinc-200 hover:bg-zinc-800"
            >
              {mirrorFront ? "Mirror Front Cam: On" : "Mirror Front Cam: Off"}
            </button>

            <button
              type="button"
              aria-pressed={isMuted}
              onClick={toggleMute}
              className="rounded-xl border border-zinc-700 bg-zinc-900 px-3 py-2 text-xs font-medium text-zinc-200 hover:bg-zinc-800"
            >
              {isMuted ? "Muted" : "Audio: On"}
            </button>

            <button
              type="button"
              aria-expanded={showTurnPanel}
              onClick={() => setShowTurnPanel((v) => !v)}
              className="rounded-xl border border-zinc-700 bg-zinc-900 px-3 py-2 text-xs font-medium text-zinc-300 hover:bg-zinc-800"
            >
              {showTurnPanel ? "Hide TURN" : "TURN Settings"}
            </button>
          </div>
        </section>

        {showTurnPanel && (
          <section className="grid gap-3 rounded-2xl border border-zinc-800 bg-zinc-900/40 p-4 sm:grid-cols-3">
            <div>
              <label htmlFor="turn-url-input" className="mb-1 block text-xs text-zinc-400">
                TURN URL (optional for cellular / restricted NAT)
              </label>
              <input
                id="turn-url-input"
                type="text"
                value={turnConfig.turnUrl}
                onChange={(e) =>
                  persistTurnConfig({ ...turnConfig, turnUrl: e.target.value })
                }
                placeholder="turn:relay.example.com:3478"
                className="w-full rounded-lg border border-zinc-700 bg-zinc-950 px-3 py-2 font-mono text-xs text-white"
              />
            </div>
            <div>
              <label htmlFor="turn-username-input" className="mb-1 block text-xs text-zinc-400">
                TURN Username
              </label>
              <input
                id="turn-username-input"
                type="text"
                value={turnConfig.turnUsername}
                onChange={(e) =>
                  persistTurnConfig({ ...turnConfig, turnUsername: e.target.value })
                }
                placeholder="username"
                className="w-full rounded-lg border border-zinc-700 bg-zinc-950 px-3 py-2 font-mono text-xs text-white"
              />
            </div>
            <div>
              <label htmlFor="turn-credential-input" className="mb-1 block text-xs text-zinc-400">
                TURN Credential
              </label>
              <input
                id="turn-credential-input"
                type="password"
                value={turnConfig.turnCredential}
                onChange={(e) =>
                  persistTurnConfig({ ...turnConfig, turnCredential: e.target.value })
                }
                placeholder="password"
                className="w-full rounded-lg border border-zinc-700 bg-zinc-950 px-3 py-2 font-mono text-xs text-white"
              />
            </div>
          </section>
        )}

        {layoutMode === "side-by-side" ? (
          <main className="grid grid-cols-1 gap-4 sm:grid-cols-2">
            <div className="mx-auto w-full max-w-sm">
              {renderCameraTile("back")}
            </div>
            <div className="mx-auto w-full max-w-sm">
              {renderCameraTile("front")}
            </div>
          </main>
        ) : (
          <main className="relative mx-auto w-full max-w-md">
            {renderCameraTile(primaryCam)}
            <div className="absolute right-3 bottom-3 z-10">
              {renderCameraTile(primaryCam === "back" ? "front" : "back", true)}
            </div>
          </main>
        )}

        <footer className="rounded-2xl border border-zinc-800/70 bg-zinc-900/30 p-4 text-xs leading-relaxed text-zinc-400">
          <p className="font-medium text-zinc-300">Quick-start guide:</p>
          <ol className="mt-1.5 list-inside list-decimal space-y-1">
            <li>
              Click <strong>Connect &amp; Wait for iPhone</strong> on this page using room code{" "}
              <code className="font-mono text-zinc-200">{roomId || DEFAULT_ROOM_ID}</code>.
            </li>
            <li>
              Open the <strong>DualCamP2P</strong> app on your iPhone (iPhone XS or newer), enter
              this page&apos;s URL and the same room code, then tap <strong>Start 2-Cam Call</strong>.
            </li>
          </ol>
        </footer>
      </div>
    </div>
  );
}
