export type CameraPosition = "front" | "back";

export type RoomStatus = "waiting" | "offering" | "connected" | "ended";

export type PeerRole = "caller" | "viewer";

export interface TrackMap {
  frontMid?: string;
  backMid?: string;
  frontStreamId?: string;
  backStreamId?: string;
}

export interface SessionDescriptionPayload {
  sdp: string;
  type: "offer" | "answer";
  trackMap?: TrackMap;
  updatedAt: number;
}

export interface IceCandidatePayload {
  id: string;
  candidate: string;
  sdpMid: string | null;
  sdpMLineIndex: number;
}

export interface RoomState {
  roomId: string;
  status: RoomStatus;
  offer: SessionDescriptionPayload | null;
  answer: SessionDescriptionPayload | null;
  callerCandidates: IceCandidatePayload[];
  viewerCandidates: IceCandidatePayload[];
  createdAt: number;
  updatedAt: number;
}

export interface RoomSnapshot {
  roomId: string;
  status: RoomStatus;
  offer: SessionDescriptionPayload | null;
  answer: SessionDescriptionPayload | null;
  callerCandidates: IceCandidatePayload[];
  viewerCandidates: IceCandidatePayload[];
  nextCallerIndex: number;
  nextViewerIndex: number;
  storageMode: "redis" | "memory";
  isVercelWithoutRedis: boolean;
  updatedAt: number;
}

export const MAX_CANDIDATES_PER_SIDE = 250;
export const ROOM_TTL_SECONDS = 900;
export const MAX_SDP_BYTES = 65_536;
export const MAX_CANDIDATE_BYTES = 2_048;

/**
 * Normalizes and validates a room identifier (2-32 chars: A-Z, 0-9, '-', '_').
 */
export function normalizeRoomId(raw: unknown): string | null {
  if (typeof raw !== "string") return null;
  const trimmed = raw.trim().toUpperCase();
  if (!/^[A-Z0-9_-]{2,32}$/.test(trimmed)) return null;
  return trimmed;
}

export function parseNonNegativeInt(raw: string | null, fallback = 0): number {
  if (!raw) return fallback;
  const parsed = Number.parseInt(raw, 10);
  if (!Number.isFinite(parsed) || parsed < 0) return fallback;
  return parsed;
}
