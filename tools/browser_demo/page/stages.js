// The load the page runs, stage after stage (tools/browser_demo/README.md). Each stage opens
// `workers` Web Workers with `streams` Chat calls each, sends `bytes`-byte messages, and runs for
// `seconds`.
//
// - A stage with `inFlight` is a closed loop: each call keeps that many messages on their way,
//   and sends the next one when an echo arrives. These stages measure the rate.
// - A stage with `pace` is an open loop: its calls send `pace` times the rate that stage `of`
//   held in this run, spread evenly over time, whatever the echoes do. These stages measure the
//   time of an echo under a known load.
//
// The streaming example's router answers 8 calls at once and holds 16 KiB of answers for each
// call, and a text holds 4,096 bytes at most (examples/streaming/src/constants.zig). So no
// stage opens more than 8 calls, and the messages in flight fit that memory.
const SECONDS = 10;
const PEAK = 2;

export const STAGES = [
  { workers: 1, streams: 1, inFlight: 1, bytes: 64, seconds: SECONDS },
  { workers: 1, streams: 1, inFlight: 16, bytes: 64, seconds: SECONDS },
  { workers: 4, streams: 2, inFlight: 16, bytes: 64, seconds: SECONDS },
  { workers: 4, streams: 2, inFlight: 12, bytes: 1000, seconds: SECONDS },
  { workers: 4, streams: 2, inFlight: 3, bytes: 4000, seconds: SECONDS },
  { workers: 2, streams: 4, pace: 0.25, of: PEAK, bytes: 64, seconds: SECONDS },
  { workers: 2, streams: 4, pace: 0.5, of: PEAK, bytes: 64, seconds: SECONDS },
  { workers: 2, streams: 4, pace: 0.75, of: PEAK, bytes: 64, seconds: SECONDS },
  { workers: 2, streams: 4, pace: 0.9, of: PEAK, bytes: 64, seconds: SECONDS },
];

// Milliseconds between two samples of the echoes that the page counted.
export const SAMPLE_MS = 250;
