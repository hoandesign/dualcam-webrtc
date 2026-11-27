import assert from "node:assert/strict";
import test from "node:test";
import {
  buildRoomSnapshot,
  handleSignalAction,
  InMemorySignalingStore,
  resolveSignalingStore,
  UpstashRedisSignalingStore,
} from "../lib/signaling-store";
import { MAX_SDP_BYTES, normalizeRoomId, parseNonNegativeInt } from "../lib/signaling-types";
import { classifyIncomingVideoTrack } from "../lib/track-classifier";

test("normalizeRoomId validates and normalizes room codes", () => {
  assert.equal(normalizeRoomId(" poc-01 "), "POC-01");
  assert.equal(normalizeRoomId("cam_99"), "CAM_99");
  assert.equal(normalizeRoomId("a"), null);
  assert.equal(normalizeRoomId("bad room!"), null);
  assert.equal(normalizeRoomId(null), null);
});

test("parseNonNegativeInt guards invalid query params", () => {
  assert.equal(parseNonNegativeInt("12"), 12);
  assert.equal(parseNonNegativeInt("-5", 0), 0);
  assert.equal(parseNonNegativeInt("abc", 3), 3);
  assert.equal(parseNonNegativeInt(null, 0), 0);
});

test("InMemorySignalingStore enforces offer before answer, reset, end, and negative index clamping", async () => {
  const store = new InMemorySignalingStore(new Map());

  const prematureAnswer = await handleSignalAction(store, {
    roomId: "POC-01",
    action: "answer",
    sdp: "v=0\r\no=- 67890 2 IN IP4 127.0.0.1\r\n",
  });
  assert.equal(prematureAnswer.status, 409);

  // Candidate without active offer must be rejected cleanly
  const strayCand = await handleSignalAction(store, {
    roomId: "POC-01",
    action: "candidate",
    role: "caller",
    candidate: "candidate:0 1 UDP 2122252543 192.168.1.5 4000 typ host",
    sdpMid: "0",
    sdpMLineIndex: 0,
  });
  assert.equal(strayCand.data.accepted, false);

  const offerRes = await handleSignalAction(store, {
    roomId: "poc-01",
    action: "offer",
    sdp: "v=0\r\no=- 12345 2 IN IP4 127.0.0.1\r\n",
    trackMap: { frontMid: "1", backMid: "0" },
  });
  assert.equal(offerRes.status, 200);
  assert.equal(offerRes.data.status, "offering");

  const dup1 = await handleSignalAction(store, {
    roomId: "POC-01",
    action: "candidate",
    role: "caller",
    candidate: "candidate:1 1 UDP 2122252543 192.168.1.5 5000 typ host",
    sdpMid: null,
    sdpMLineIndex: 0,
  });
  const dup2 = await handleSignalAction(store, {
    roomId: "POC-01",
    action: "candidate",
    role: "caller",
    candidate: "candidate:1 1 UDP 2122252543 192.168.1.5 5000 typ host",
    sdpMid: null,
    sdpMLineIndex: 0,
  });
  assert.equal(dup1.data.accepted, true);
  assert.equal(dup2.data.accepted, false);

  const answerRes = await handleSignalAction(store, {
    roomId: "POC-01",
    action: "answer",
    sdp: "v=0\r\no=- 67890 2 IN IP4 127.0.0.1\r\n",
  });
  assert.equal(answerRes.status, 200);

  await handleSignalAction(store, {
    roomId: "POC-01",
    action: "candidate",
    role: "viewer",
    candidate: "candidate:2 1 UDP 2122252543 192.168.1.8 6000 typ host",
    sdpMid: "0",
    sdpMLineIndex: 0,
  });

  // Negative sinceCaller / sinceViewer must safely clamp to 0
  const snap1 = await buildRoomSnapshot(store, "POC-01", -3, -1, {});
  assert.equal(snap1.status, "connected");
  assert.equal(snap1.offer?.trackMap?.frontMid, "1");
  assert.equal(snap1.callerCandidates.length, 1);
  assert.equal(snap1.viewerCandidates.length, 1);
  assert.equal(snap1.nextCallerIndex, 1);

  const snapDelta = await buildRoomSnapshot(store, "POC-01", snap1.nextCallerIndex, 1, {
    VERCEL: "1",
  });
  assert.equal(snapDelta.callerCandidates.length, 0);
  assert.equal(snapDelta.viewerCandidates.length, 0);
  assert.equal(snapDelta.isVercelWithoutRedis, true);

  await handleSignalAction(store, { roomId: "POC-01", action: "reset" });
  const afterReset = await buildRoomSnapshot(store, "POC-01", 0, 0, {});
  assert.equal(afterReset.status, "waiting");
  assert.equal(afterReset.offer, null);
  assert.equal(afterReset.callerCandidates.length, 0);

  await handleSignalAction(store, { roomId: "POC-01", action: "end" });
  const afterEnd = await buildRoomSnapshot(store, "POC-01", 0, 0, {});
  assert.equal(afterEnd.status, "ended");
});

test("handleSignalAction rejects oversized SDP and array payloads", async () => {
  const store = new InMemorySignalingStore(new Map());

  const arrayPayload = await handleSignalAction(store, []);
  assert.equal(arrayPayload.status, 400);

  const hugeSdp = await handleSignalAction(store, {
    roomId: "POC-01",
    action: "offer",
    sdp: "v=0\n" + "a".repeat(MAX_SDP_BYTES + 10),
  });
  assert.equal(hugeSdp.status, 400);
});

test("resolveSignalingStore selects Redis when Upstash or KV env vars exist", () => {
  const mem = resolveSignalingStore({});
  assert.equal(mem.mode, "memory");

  const redis = resolveSignalingStore({
    UPSTASH_REDIS_REST_URL: "https://example.upstash.io",
    UPSTASH_REDIS_REST_TOKEN: "secret-token",
  });
  assert.equal(redis.mode, "redis");
});

test("UpstashRedisSignalingStore Lua scripts handle sdpMid null, setAnswer, resetRoom, and setStatus", async () => {
  const calls: Array<{ url: string; commands: unknown[][] }> = [];
  const fakeFetch: typeof fetch = (async (input, init) => {
    const url = String(input);
    const commands = JSON.parse(String(init?.body ?? "[]")) as unknown[][];
    calls.push({ url, commands });

    const results = commands.map((cmd) => {
      const op = cmd[0];
      if (op === "EVAL") {
        const script = String(cmd[1]);
        // Guard against unsafe unguarded `parsed['sdpMid'] or ''` which breaks on cjson.null
        assert.equal(script.includes("(parsed['sdpMid'] or '')"), false);
        if (script.includes("RPUSH")) {
          assert.equal(script.includes("type(parsed['sdpMid']) == 'string'"), true);
          return { result: [1, 1] };
        }
        return { result: 1 };
      }
      if (op === "LRANGE") return { result: [] };
      return { result: null };
    });

    return new Response(JSON.stringify(results), { status: 200 });
  }) as typeof fetch;

  const store = new UpstashRedisSignalingStore("https://redis.test/", "tok", fakeFetch);
  await store.setOffer("POC-01", {
    type: "offer",
    sdp: "v=0\r\no=- 1 2 IN IP4 127.0.0.1\r\n",
    updatedAt: 100,
  });
  const appended = await store.appendCandidate("POC-01", "caller", {
    id: "c1",
    candidate: "candidate:1 1 udp 1 1.1.1.1 9000 typ host",
    sdpMid: null,
    sdpMLineIndex: 0,
  });
  const ansResult = await store.setAnswer("POC-01", {
    type: "answer",
    sdp: "v=0\r\no=- 2 2 IN IP4 127.0.0.1\r\n",
    updatedAt: 101,
  });
  await store.resetRoom("POC-01", 102);
  await store.setStatus("POC-01", "ended", 103);

  assert.equal(appended.accepted, true);
  assert.equal(appended.count, 1);
  assert.equal(ansResult.ok, true);
  assert.equal(calls.length, 6);
  assert.equal(calls[0].commands[0][0], "EVAL");
  assert.equal(calls[1].commands[0][0], "EVAL");
  assert.equal(calls[2].commands[0][0], "EVAL");
  assert.equal(calls[4].commands[0][0], "EVAL");
  assert.equal(calls[5].commands[0][0], "EVAL");
});

test("classifyIncomingVideoTrack maps mid, streamId, and deterministic fallback", () => {
  assert.equal(
    classifyIncomingVideoTrack({
      mid: "1",
      streamIds: [],
      trackMap: { backMid: "0", frontMid: "1" },
      assigned: { front: false, back: false },
    }),
    "front"
  );

  assert.equal(
    classifyIncomingVideoTrack({
      mid: "9",
      streamIds: ["back-stream"],
      trackMap: { backStreamId: "back-stream", frontStreamId: "front-stream" },
      assigned: { front: false, back: false },
    }),
    "back"
  );

  assert.equal(
    classifyIncomingVideoTrack({
      mid: null,
      streamIds: [],
      trackMap: null,
      assigned: { front: false, back: false },
    }),
    "back"
  );

  assert.equal(
    classifyIncomingVideoTrack({
      mid: null,
      streamIds: [],
      trackMap: null,
      assigned: { front: false, back: true },
    }),
    "front"
  );
});
