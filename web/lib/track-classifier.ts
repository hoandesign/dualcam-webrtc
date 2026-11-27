import type { CameraPosition, TrackMap } from "./signaling-types";

export interface TrackClassificationInput {
  mid: string | null;
  streamIds: string[];
  trackMap?: TrackMap | null;
  assigned: {
    front: boolean;
    back: boolean;
  };
}

/**
 * Resolves whether an incoming WebRTC video track is the iPhone front or back camera.
 * Uses explicit SDP mid mapping first, streamId mapping second, and deterministic
 * sender order fallback (back first, front second) when browsers omit custom IDs.
 */
export function classifyIncomingVideoTrack(input: TrackClassificationInput): CameraPosition {
  const { mid, streamIds, trackMap, assigned } = input;

  if (trackMap) {
    if (mid && trackMap.frontMid && mid === trackMap.frontMid) {
      return "front";
    }
    if (mid && trackMap.backMid && mid === trackMap.backMid) {
      return "back";
    }
    if (trackMap.frontStreamId && streamIds.includes(trackMap.frontStreamId)) {
      return "front";
    }
    if (trackMap.backStreamId && streamIds.includes(trackMap.backStreamId)) {
      return "back";
    }
  }

  if (!assigned.back) {
    return "back";
  }
  return "front";
}
