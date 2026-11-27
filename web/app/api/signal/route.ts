import { NextResponse } from "next/server";
import {
  buildRoomSnapshot,
  handleSignalAction,
  resolveSignalingStore,
} from "@/lib/signaling-store";
import { normalizeRoomId, parseNonNegativeInt } from "@/lib/signaling-types";

const NO_STORE_HEADERS = {
  "Cache-Control": "no-store, no-cache, must-revalidate",
};

export async function GET(request: Request) {
  try {
    const { searchParams } = new URL(request.url);
    const roomId = normalizeRoomId(searchParams.get("roomId"));

    if (!roomId) {
      return NextResponse.json(
        { error: "Invalid or missing roomId (use 2-32 chars: A-Z, 0-9, -, _)" },
        { status: 400, headers: NO_STORE_HEADERS }
      );
    }

    const sinceCaller = parseNonNegativeInt(searchParams.get("sinceCaller"), 0);
    const sinceViewer = parseNonNegativeInt(searchParams.get("sinceViewer"), 0);

    const store = resolveSignalingStore();
    const snapshot = await buildRoomSnapshot(store, roomId, sinceCaller, sinceViewer);

    return NextResponse.json(snapshot, { status: 200, headers: NO_STORE_HEADERS });
  } catch (error) {
    const message = error instanceof Error ? error.message : "Failed to fetch signaling state";
    return NextResponse.json({ error: message }, { status: 500, headers: NO_STORE_HEADERS });
  }
}

export async function POST(request: Request) {
  let body: unknown;
  try {
    body = await request.json();
  } catch {
    return NextResponse.json(
      { error: "Malformed JSON request body" },
      { status: 400, headers: NO_STORE_HEADERS }
    );
  }

  try {
    const store = resolveSignalingStore();
    const result = await handleSignalAction(store, body);

    return NextResponse.json(result.data, {
      status: result.status,
      headers: NO_STORE_HEADERS,
    });
  } catch (error) {
    const message = error instanceof Error ? error.message : "Failed to process signaling payload";
    return NextResponse.json({ error: message }, { status: 500, headers: NO_STORE_HEADERS });
  }
}

export async function DELETE(request: Request) {
  try {
    const { searchParams } = new URL(request.url);
    const roomId = normalizeRoomId(searchParams.get("roomId"));
    if (!roomId) {
      return NextResponse.json(
        { error: "Invalid or missing roomId" },
        { status: 400, headers: NO_STORE_HEADERS }
      );
    }

    const store = resolveSignalingStore();
    await store.deleteRoom(roomId);
    return NextResponse.json({ ok: true, roomId }, { status: 200, headers: NO_STORE_HEADERS });
  } catch (error) {
    const message = error instanceof Error ? error.message : "Failed to delete room";
    return NextResponse.json({ error: message }, { status: 500, headers: NO_STORE_HEADERS });
  }
}
