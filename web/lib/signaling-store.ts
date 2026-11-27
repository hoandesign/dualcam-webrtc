import {
  type IceCandidatePayload,
  MAX_CANDIDATE_BYTES,
  MAX_CANDIDATES_PER_SIDE,
  MAX_SDP_BYTES,
  normalizeRoomId,
  type PeerRole,
  ROOM_TTL_SECONDS,
  type RoomSnapshot,
  type RoomState,
  type RoomStatus,
  type SessionDescriptionPayload,
  type TrackMap,
} from "./signaling-types";

export interface SignalingStore {
  readonly mode: "redis" | "memory";
  getRoom(roomId: string): Promise<RoomState | null>;
  resetRoom(roomId: string, now?: number): Promise<RoomState>;
  setOffer(roomId: string, offer: SessionDescriptionPayload, now?: number): Promise<RoomState>;
  setAnswer(
    roomId: string,
    answer: SessionDescriptionPayload,
    now?: number
  ): Promise<{ ok: boolean; room: RoomState | null }>;
  appendCandidate(
    roomId: string,
    role: PeerRole,
    candidate: IceCandidatePayload,
    now?: number
  ): Promise<{ accepted: boolean; count: number }>;
  setStatus(roomId: string, status: RoomStatus, now?: number): Promise<void>;
  deleteRoom(roomId: string): Promise<void>;
}

const MAX_MEMORY_ROOMS = 200;

function createEmptyRoom(roomId: string, now = Date.now()): RoomState {
  return {
    roomId,
    status: "waiting",
    offer: null,
    answer: null,
    callerCandidates: [],
    viewerCandidates: [],
    createdAt: now,
    updatedAt: now,
  };
}

function candidateSignature(c: Pick<IceCandidatePayload, "candidate" | "sdpMid" | "sdpMLineIndex">): string {
  return `${c.sdpMid ?? ""}|${c.sdpMLineIndex}|${c.candidate}`;
}

function safeJsonParse<T>(raw: unknown): T | null {
  if (typeof raw !== "string") return null;
  try {
    return JSON.parse(raw) as T;
  } catch {
    return null;
  }
}

const globalForRooms = globalThis as typeof globalThis & {
  __dualcamRooms?: Map<string, RoomState>;
};

function getMemoryMap(): Map<string, RoomState> {
  if (!globalForRooms.__dualcamRooms) {
    globalForRooms.__dualcamRooms = new Map<string, RoomState>();
  }
  return globalForRooms.__dualcamRooms;
}

export class InMemorySignalingStore implements SignalingStore {
  readonly mode = "memory" as const;
  private readonly rooms: Map<string, RoomState>;

  constructor(roomsMap?: Map<string, RoomState>) {
    this.rooms = roomsMap ?? getMemoryMap();
  }

  private pruneExpired(now: number): void {
    const cutoff = now - ROOM_TTL_SECONDS * 1000;
    for (const [id, room] of this.rooms.entries()) {
      if (room.updatedAt < cutoff) {
        this.rooms.delete(id);
      }
    }
    if (this.rooms.size > MAX_MEMORY_ROOMS) {
      const oldest = [...this.rooms.entries()].sort((a, b) => a[1].updatedAt - b[1].updatedAt);
      const excess = this.rooms.size - MAX_MEMORY_ROOMS;
      for (let i = 0; i < excess; i += 1) {
        this.rooms.delete(oldest[i][0]);
      }
    }
  }

  async getRoom(roomId: string): Promise<RoomState | null> {
    const now = Date.now();
    this.pruneExpired(now);
    const room = this.rooms.get(roomId);
    if (!room) return null;
    return {
      ...room,
      callerCandidates: [...room.callerCandidates],
      viewerCandidates: [...room.viewerCandidates],
    };
  }

  async resetRoom(roomId: string, now = Date.now()): Promise<RoomState> {
    this.pruneExpired(now);
    const fresh = createEmptyRoom(roomId, now);
    this.rooms.set(roomId, fresh);
    return fresh;
  }

  async setOffer(roomId: string, offer: SessionDescriptionPayload, now = Date.now()): Promise<RoomState> {
    this.pruneExpired(now);
    const room: RoomState = {
      roomId,
      status: "offering",
      offer,
      answer: null,
      callerCandidates: [],
      viewerCandidates: [],
      createdAt: this.rooms.get(roomId)?.createdAt ?? now,
      updatedAt: now,
    };
    this.rooms.set(roomId, room);
    return room;
  }

  async setAnswer(
    roomId: string,
    answer: SessionDescriptionPayload,
    now = Date.now()
  ): Promise<{ ok: boolean; room: RoomState | null }> {
    this.pruneExpired(now);
    const existing = this.rooms.get(roomId);
    if (!existing || !existing.offer || existing.status === "ended") {
      return { ok: false, room: existing ?? null };
    }
    const updated: RoomState = {
      ...existing,
      status: "connected",
      answer,
      updatedAt: now,
    };
    this.rooms.set(roomId, updated);
    return { ok: true, room: updated };
  }

  async appendCandidate(
    roomId: string,
    role: PeerRole,
    candidate: IceCandidatePayload,
    now = Date.now()
  ): Promise<{ accepted: boolean; count: number }> {
    this.pruneExpired(now);
    const existing = this.rooms.get(roomId);
    if (!existing || !existing.offer || existing.status === "ended" || existing.status === "waiting") {
      return { accepted: false, count: 0 };
    }
    const list = role === "caller" ? existing.callerCandidates : existing.viewerCandidates;

    const incomingSig = candidateSignature(candidate);
    if (list.some((item) => candidateSignature(item) === incomingSig)) {
      return { accepted: false, count: list.length };
    }
    if (list.length >= MAX_CANDIDATES_PER_SIDE) {
      return { accepted: false, count: list.length };
    }

    list.push(candidate);
    existing.updatedAt = now;
    this.rooms.set(roomId, existing);
    return { accepted: true, count: list.length };
  }

  async setStatus(roomId: string, status: RoomStatus, now = Date.now()): Promise<void> {
    this.pruneExpired(now);
    const existing = this.rooms.get(roomId) ?? createEmptyRoom(roomId, now);
    if (status === "ended" || status === "waiting") {
      this.rooms.set(roomId, {
        ...existing,
        status,
        offer: null,
        answer: null,
        callerCandidates: [],
        viewerCandidates: [],
        updatedAt: now,
      });
      return;
    }
    existing.status = status;
    existing.updatedAt = now;
    this.rooms.set(roomId, existing);
  }

  async deleteRoom(roomId: string): Promise<void> {
    this.rooms.delete(roomId);
  }
}

interface UpstashPipelineResult {
  result?: unknown;
  error?: string;
}

// Atomic Lua script: safely handles cjson.null, requires active offer, deduplicates, enforces cap, and refreshes all room TTLs.
const APPEND_CANDIDATE_LUA = `
local listKey = KEYS[1]
local metaKey = KEYS[2]
local offerKey = KEYS[3]
local answerKey = KEYS[4]
local otherKey = KEYS[5]
local entryJson = ARGV[1]
local sig = ARGV[2]
local maxLen = tonumber(ARGV[3])
local ttl = tonumber(ARGV[4])
if redis.call('EXISTS', offerKey) == 0 then
  return {0, 0}
end
local metaRaw = redis.call('GET', metaKey)
if metaRaw then
  local ok, meta = pcall(cjson.decode, metaRaw)
  if ok and type(meta) == 'table' and (meta['status'] == 'ended' or meta['status'] == 'waiting') then
    return {0, 0}
  end
end
local items = redis.call('LRANGE', listKey, 0, maxLen - 1)
if #items >= maxLen then
  return {0, #items}
end
for _, raw in ipairs(items) do
  local ok, parsed = pcall(cjson.decode, raw)
  if ok and type(parsed) == 'table' then
    local mid = type(parsed['sdpMid']) == 'string' and parsed['sdpMid'] or ''
    local mline = type(parsed['sdpMLineIndex']) == 'number' and tostring(parsed['sdpMLineIndex']) or '0'
    local cand = type(parsed['candidate']) == 'string' and parsed['candidate'] or ''
    local existingSig = mid .. '|' .. mline .. '|' .. cand
    if existingSig == sig then
      return {0, #items}
    end
  end
end
local count = redis.call('RPUSH', listKey, entryJson)
for _, k in ipairs({listKey, metaKey, offerKey, answerKey, otherKey}) do
  if redis.call('EXISTS', k) == 1 then
    redis.call('EXPIRE', k, ttl)
  end
end
return {1, count}
`;

// Atomic Lua script: preserves createdAt and only marks connected if an active offer exists.
const SET_ANSWER_LUA = `
local metaKey = KEYS[1]
local answerKey = KEYS[2]
local offerKey = KEYS[3]
local answerJson = ARGV[1]
local now = tonumber(ARGV[2])
local ttl = tonumber(ARGV[3])
if redis.call('EXISTS', offerKey) == 0 then
  return 0
end
local createdAt = now
local metaRaw = redis.call('GET', metaKey)
if metaRaw then
  local ok, meta = pcall(cjson.decode, metaRaw)
  if ok and type(meta) == 'table' then
    if meta['status'] == 'ended' then
      return 0
    end
    if type(meta['createdAt']) == 'number' then
      createdAt = meta['createdAt']
    end
  end
end
local nextMeta = cjson.encode({status='connected', createdAt=createdAt, updatedAt=now})
redis.call('SETEX', answerKey, ttl, answerJson)
redis.call('SETEX', metaKey, ttl, nextMeta)
redis.call('EXPIRE', offerKey, ttl)
return 1
`;

// Atomic Lua script: preserves existing createdAt when setting offer.
const SET_OFFER_LUA = `
local metaKey = KEYS[1]
local offerKey = KEYS[2]
local answerKey = KEYS[3]
local callerKey = KEYS[4]
local viewerKey = KEYS[5]
local offerJson = ARGV[1]
local now = tonumber(ARGV[2])
local ttl = tonumber(ARGV[3])
local createdAt = now
local metaRaw = redis.call('GET', metaKey)
if metaRaw then
  local ok, meta = pcall(cjson.decode, metaRaw)
  if ok and type(meta) == 'table' and type(meta['createdAt']) == 'number' then
    createdAt = meta['createdAt']
  end
end
redis.call('DEL', answerKey, callerKey, viewerKey)
redis.call('SETEX', offerKey, ttl, offerJson)
local nextMeta = cjson.encode({status='offering', createdAt=createdAt, updatedAt=now})
redis.call('SETEX', metaKey, ttl, nextMeta)
return createdAt
`;

// Atomic Lua script: updates room status while preserving createdAt and clearing media state on end/waiting.
const SET_STATUS_LUA = `
local metaKey = KEYS[1]
local offerKey = KEYS[2]
local answerKey = KEYS[3]
local callerKey = KEYS[4]
local viewerKey = KEYS[5]
local status = ARGV[1]
local now = tonumber(ARGV[2])
local ttl = tonumber(ARGV[3])
local createdAt = now
local metaRaw = redis.call('GET', metaKey)
if metaRaw then
  local ok, meta = pcall(cjson.decode, metaRaw)
  if ok and type(meta) == 'table' and type(meta['createdAt']) == 'number' then
    createdAt = meta['createdAt']
  end
end
if status == 'ended' or status == 'waiting' then
  redis.call('DEL', offerKey, answerKey, callerKey, viewerKey)
end
local nextMeta = cjson.encode({status=status, createdAt=createdAt, updatedAt=now})
redis.call('SETEX', metaKey, ttl, nextMeta)
return 1
`;

/**
 * Upstash Redis REST store using split keys and atomic Lua scripts so concurrent
 * caller/viewer writes never clobber each other or leak stale candidates.
 */
export class UpstashRedisSignalingStore implements SignalingStore {
  readonly mode = "redis" as const;
  private readonly restUrl: string;
  private readonly restToken: string;
  private readonly fetcher: typeof fetch;

  constructor(restUrl: string, restToken: string, fetcher: typeof fetch = fetch) {
    this.restUrl = restUrl.replace(/\/+$/, "");
    this.restToken = restToken;
    this.fetcher = fetcher;
  }

  private keys(roomId: string) {
    const prefix = `dualcam:room:${roomId}`;
    return {
      meta: `${prefix}:meta`,
      offer: `${prefix}:offer`,
      answer: `${prefix}:answer`,
      callerCandidates: `${prefix}:caller_candidates`,
      viewerCandidates: `${prefix}:viewer_candidates`,
    };
  }

  private async pipeline(commands: Array<Array<string | number>>): Promise<UpstashPipelineResult[]> {
    const response = await this.fetcher(`${this.restUrl}/pipeline`, {
      method: "POST",
      headers: {
        Authorization: `Bearer ${this.restToken}`,
        "Content-Type": "application/json",
      },
      body: JSON.stringify(commands),
      cache: "no-store",
    });

    if (!response.ok) {
      throw new Error(`Upstash pipeline failed (${response.status})`);
    }

    const payload = (await response.json()) as UpstashPipelineResult[];
    for (const entry of payload) {
      if (entry.error) {
        throw new Error(`Upstash command error: ${entry.error}`);
      }
    }
    return payload;
  }

  async getRoom(roomId: string): Promise<RoomState | null> {
    const k = this.keys(roomId);
    const res = await this.pipeline([
      ["GET", k.meta],
      ["GET", k.offer],
      ["GET", k.answer],
      ["LRANGE", k.callerCandidates, 0, MAX_CANDIDATES_PER_SIDE - 1],
      ["LRANGE", k.viewerCandidates, 0, MAX_CANDIDATES_PER_SIDE - 1],
    ]);

    const meta = safeJsonParse<{ status: RoomStatus; createdAt: number; updatedAt: number }>(res[0]?.result);
    const offer = safeJsonParse<SessionDescriptionPayload>(res[1]?.result);
    const answer = safeJsonParse<SessionDescriptionPayload>(res[2]?.result);
    const callerListRaw = Array.isArray(res[3]?.result) ? res[3].result : [];
    const viewerListRaw = Array.isArray(res[4]?.result) ? res[4].result : [];

    if (!meta && !offer && !answer && callerListRaw.length === 0 && viewerListRaw.length === 0) {
      return null;
    }

    const fallbackNow = Date.now();
    const resolvedMeta = meta ?? { status: "waiting" as RoomStatus, createdAt: fallbackNow, updatedAt: fallbackNow };

    const parseCandidates = (rawList: unknown[]): IceCandidatePayload[] =>
      rawList
        .map((item) => safeJsonParse<IceCandidatePayload>(item))
        .filter((item): item is IceCandidatePayload => item !== null);

    return {
      roomId,
      status: resolvedMeta.status,
      offer,
      answer,
      callerCandidates: parseCandidates(callerListRaw),
      viewerCandidates: parseCandidates(viewerListRaw),
      createdAt: resolvedMeta.createdAt,
      updatedAt: resolvedMeta.updatedAt,
    };
  }

  async resetRoom(roomId: string, now = Date.now()): Promise<RoomState> {
    await this.setStatus(roomId, "waiting", now);
    return createEmptyRoom(roomId, now);
  }

  async setOffer(roomId: string, offer: SessionDescriptionPayload, now = Date.now()): Promise<RoomState> {
    const k = this.keys(roomId);
    const res = await this.pipeline([
      [
        "EVAL",
        SET_OFFER_LUA,
        5,
        k.meta,
        k.offer,
        k.answer,
        k.callerCandidates,
        k.viewerCandidates,
        JSON.stringify(offer),
        now,
        ROOM_TTL_SECONDS,
      ],
    ]);
    const createdAt = Number(res[0]?.result) || now;
    return {
      roomId,
      status: "offering",
      offer,
      answer: null,
      callerCandidates: [],
      viewerCandidates: [],
      createdAt,
      updatedAt: now,
    };
  }

  async setAnswer(
    roomId: string,
    answer: SessionDescriptionPayload,
    now = Date.now()
  ): Promise<{ ok: boolean; room: RoomState | null }> {
    const k = this.keys(roomId);
    const res = await this.pipeline([
      ["EVAL", SET_ANSWER_LUA, 3, k.meta, k.answer, k.offer, JSON.stringify(answer), now, ROOM_TTL_SECONDS],
    ]);
    const accepted = Number(res[0]?.result ?? 0) === 1;
    if (!accepted) {
      return { ok: false, room: null };
    }
    const room = await this.getRoom(roomId);
    return { ok: true, room };
  }

  async appendCandidate(
    roomId: string,
    role: PeerRole,
    candidate: IceCandidatePayload
  ): Promise<{ accepted: boolean; count: number }> {
    const k = this.keys(roomId);
    const listKey = role === "caller" ? k.callerCandidates : k.viewerCandidates;
    const otherKey = role === "caller" ? k.viewerCandidates : k.callerCandidates;
    const sig = candidateSignature(candidate);

    const res = await this.pipeline([
      [
        "EVAL",
        APPEND_CANDIDATE_LUA,
        5,
        listKey,
        k.meta,
        k.offer,
        k.answer,
        otherKey,
        JSON.stringify(candidate),
        sig,
        MAX_CANDIDATES_PER_SIDE,
        ROOM_TTL_SECONDS,
      ],
    ]);

    const tuple = Array.isArray(res[0]?.result) ? res[0].result : [0, 0];
    return {
      accepted: Number(tuple[0]) === 1,
      count: Number(tuple[1]) || 0,
    };
  }

  async setStatus(roomId: string, status: RoomStatus, now = Date.now()): Promise<void> {
    const k = this.keys(roomId);
    await this.pipeline([
      ["EVAL", SET_STATUS_LUA, 5, k.meta, k.offer, k.answer, k.callerCandidates, k.viewerCandidates, status, now, ROOM_TTL_SECONDS],
    ]);
  }

  async deleteRoom(roomId: string): Promise<void> {
    const k = this.keys(roomId);
    await this.pipeline([["DEL", k.meta, k.offer, k.answer, k.callerCandidates, k.viewerCandidates]]);
  }
}

export function resolveSignalingStore(env: Record<string, string | undefined> = process.env): SignalingStore {
  const url = env.UPSTASH_REDIS_REST_URL || env.KV_REST_API_URL;
  const token = env.UPSTASH_REDIS_REST_TOKEN || env.KV_REST_API_TOKEN;
  if (url && token) {
    return new UpstashRedisSignalingStore(url, token);
  }
  return new InMemorySignalingStore();
}

export function validateTrackMap(raw: unknown): TrackMap | undefined {
  if (!raw || typeof raw !== "object") return undefined;
  const obj = raw as Record<string, unknown>;
  const map: TrackMap = {};
  if (typeof obj.frontMid === "string" && obj.frontMid.length <= 32) map.frontMid = obj.frontMid;
  if (typeof obj.backMid === "string" && obj.backMid.length <= 32) map.backMid = obj.backMid;
  if (typeof obj.frontStreamId === "string" && obj.frontStreamId.length <= 128) {
    map.frontStreamId = obj.frontStreamId;
  }
  if (typeof obj.backStreamId === "string" && obj.backStreamId.length <= 128) {
    map.backStreamId = obj.backStreamId;
  }
  return Object.keys(map).length > 0 ? map : undefined;
}

export async function handleSignalAction(
  store: SignalingStore,
  body: unknown
): Promise<{ status: number; data: Record<string, unknown> }> {
  if (!body || typeof body !== "object" || Array.isArray(body)) {
    return { status: 400, data: { error: "Invalid JSON payload" } };
  }

  const record = body as Record<string, unknown>;
  const roomId = normalizeRoomId(record.roomId);
  if (!roomId) {
    return { status: 400, data: { error: "Invalid roomId (use 2-32 chars: A-Z, 0-9, -, _)" } };
  }

  const action = record.action;
  if (action === "reset") {
    const room = await store.resetRoom(roomId);
    return { status: 200, data: { ok: true, roomId, status: room.status, storageMode: store.mode } };
  }

  if (action === "end") {
    await store.setStatus(roomId, "ended");
    return { status: 200, data: { ok: true, roomId, status: "ended", storageMode: store.mode } };
  }

  if (action === "offer") {
    if (
      typeof record.sdp !== "string" ||
      record.sdp.trim().length < 20 ||
      record.sdp.length > MAX_SDP_BYTES
    ) {
      return { status: 400, data: { error: "Invalid offer SDP" } };
    }
    const trackMap = validateTrackMap(record.trackMap);
    const room = await store.setOffer(roomId, {
      type: "offer",
      sdp: record.sdp,
      trackMap,
      updatedAt: Date.now(),
    });
    return { status: 200, data: { ok: true, roomId, status: room.status, storageMode: store.mode } };
  }

  if (action === "answer") {
    if (
      typeof record.sdp !== "string" ||
      record.sdp.trim().length < 20 ||
      record.sdp.length > MAX_SDP_BYTES
    ) {
      return { status: 400, data: { error: "Invalid answer SDP" } };
    }
    const result = await store.setAnswer(roomId, {
      type: "answer",
      sdp: record.sdp,
      updatedAt: Date.now(),
    });
    if (!result.ok) {
      return {
        status: 409,
        data: { error: "No active offer in room to answer", roomId, storageMode: store.mode },
      };
    }
    return {
      status: 200,
      data: { ok: true, roomId, status: result.room?.status ?? "connected", storageMode: store.mode },
    };
  }

  if (action === "candidate") {
    const role = record.role;
    if (role !== "caller" && role !== "viewer") {
      return { status: 400, data: { error: "Candidate role must be 'caller' or 'viewer'" } };
    }
    if (
      typeof record.candidate !== "string" ||
      record.candidate.trim().length === 0 ||
      record.candidate.length > MAX_CANDIDATE_BYTES
    ) {
      return { status: 400, data: { error: "Invalid ICE candidate string" } };
    }
    const sdpMid = typeof record.sdpMid === "string" && record.sdpMid.length <= 32 ? record.sdpMid : null;
    const sdpMLineIndex =
      typeof record.sdpMLineIndex === "number" &&
      Number.isInteger(record.sdpMLineIndex) &&
      record.sdpMLineIndex >= 0
        ? record.sdpMLineIndex
        : 0;
    const id =
      typeof record.id === "string" && record.id.length > 0 && record.id.length <= 128
        ? record.id
        : `${role}-${Date.now()}-${Math.random().toString(36).slice(2, 8)}`;

    const result = await store.appendCandidate(roomId, role, {
      id,
      candidate: record.candidate,
      sdpMid,
      sdpMLineIndex,
    });
    return {
      status: 200,
      data: {
        ok: true,
        roomId,
        accepted: result.accepted,
        count: result.count,
        storageMode: store.mode,
      },
    };
  }

  return { status: 400, data: { error: "Unsupported signaling action" } };
}

export async function buildRoomSnapshot(
  store: SignalingStore,
  roomId: string,
  sinceCaller = 0,
  sinceViewer = 0,
  env: Record<string, string | undefined> = process.env
): Promise<RoomSnapshot> {
  const room = await store.getRoom(roomId);
  const isVercelWithoutRedis = Boolean(env.VERCEL) && store.mode === "memory";

  if (!room) {
    return {
      roomId,
      status: "waiting",
      offer: null,
      answer: null,
      callerCandidates: [],
      viewerCandidates: [],
      nextCallerIndex: 0,
      nextViewerIndex: 0,
      storageMode: store.mode,
      isVercelWithoutRedis,
      updatedAt: 0,
    };
  }

  const safeSinceCaller = Math.min(Math.max(0, sinceCaller), room.callerCandidates.length);
  const safeSinceViewer = Math.min(Math.max(0, sinceViewer), room.viewerCandidates.length);

  return {
    roomId: room.roomId,
    status: room.status,
    offer: room.offer,
    answer: room.answer,
    callerCandidates: room.callerCandidates.slice(safeSinceCaller),
    viewerCandidates: room.viewerCandidates.slice(safeSinceViewer),
    nextCallerIndex: room.callerCandidates.length,
    nextViewerIndex: room.viewerCandidates.length,
    storageMode: store.mode,
    isVercelWithoutRedis,
    updatedAt: room.updatedAt,
  };
}
