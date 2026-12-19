// The load the page runs, stage after stage (tools/browser_demo/README.md). Each stage opens
// `workers` Web Workers with `streams` Chat calls each, keeps `inFlight` messages of `bytes`
// bytes on their way on each call at most, and runs for `seconds`.
//
// The streaming example's router answers 8 calls at once and holds 16 KiB of answers for each
// call, and a text holds 4,096 bytes at most (examples/streaming/src/constants.zig). So no
// stage opens more than 8 calls, and `inFlight` echoes fit that memory.
export const STAGES = [
  { workers: 1, streams: 1, inFlight: 1, bytes: 64, seconds: 4 },
  { workers: 1, streams: 1, inFlight: 16, bytes: 64, seconds: 4 },
  { workers: 4, streams: 2, inFlight: 16, bytes: 64, seconds: 4 },
  { workers: 4, streams: 2, inFlight: 12, bytes: 1000, seconds: 4 },
  { workers: 4, streams: 2, inFlight: 3, bytes: 4000, seconds: 4 },
];

// Milliseconds between two samples of the echoes that the page counted.
export const SAMPLE_MS = 250;
