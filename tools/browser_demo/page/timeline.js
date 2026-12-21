// What the page shows, from the samples alone. The live page calls it with the samples it has
// so far, and the composition of the recording with a recorded run (tools/browser_demo/README.md),
// so both draw the same numbers the same way.
//
// A session is { meta, stages, sample_ms, samples }, and a recording adds `timing` and `runs`.
// A sample is { stage, ms, received, latency }: the echoes of each call of that stage after `ms`
// milliseconds, and the histogram of their times, packed as latency.js packs it. A stage's first
// sample is at 0. A sample of an open loop adds `offered`, its messages a second, and `lag`, the
// histogram of its messages' lag (worker.js). The recorder adds
// { wall_s, server_s, network_s }: its clock, and the CPU seconds of the server and of the
// browser's network process.
//
// `runs` holds each run of a recording as one window for each stage: { from, to }, two samples.
// A stage's window leaves out its first WARM_MS. In that time the calls open, and the code of the
// stage's new workers warms up: with a cut at 1 s, each open loop of the first runs still held a
// slow patch at 1.0 to 1.25 s. A session with no `runs` is one run, whose windows its own samples
// give.
import { longest, percentile, since, unpack } from "./latency.js";

// The samples a rate is taken over: one second at the sample interval of stages.js.
const RATE_SAMPLES = 4;
const BYTES_PER_MIB = 1024 * 1024;
const MS_PER_S = 1000;
// The shares of an echo's times that the page shows.
const P50 = 0.5;
const P99 = 0.99;
const P999 = 0.999;
// The part of each stage that its window leaves out.
export const WARM_MS = 2000;
// The numbers of a stage that the summary gives for each run.
const KEYS = ["rate", "mib", "offered", "p50", "p99", "p999", "longest", "late", "server", "network"];

function sum(values) {
  return values.reduce((total, value) => total + value, 0);
}

// The share of one core that ran between two samples, or null where the recorder took none.
function busy(from, to, key) {
  if (to[key] === undefined || to.wall_s <= from.wall_s) return null;
  return (to[key] - from[key]) / (to.wall_s - from.wall_s);
}

// The p50, the p99, the p99.9, and the longest of the echoes read between two samples of one
// stage, in milliseconds, and the p99 of an open loop's lag. Each is null where the session holds
// no such times.
function times(from, to) {
  const late = to.lag === undefined ? null : percentile(since(unpack(to.lag), unpack(from.lag)), P99);
  if (to.latency === undefined) return { p50: null, p99: null, p999: null, longest: null, late };
  const read = since(unpack(to.latency), unpack(from.latency));
  return {
    p50: percentile(read, P50),
    p99: percentile(read, P99),
    p999: percentile(read, P999),
    longest: longest(read),
    late,
  };
}

// What a stage held between two of its samples: the messages a second each way, which are its
// echoes over the time, their text in MiB a second, the messages a second it offered, the times
// of its echoes, and each process's share of a core.
export function measure(session, from, to) {
  const rate = ((sum(to.received) - sum(from.received)) * MS_PER_S) / (to.ms - from.ms);
  return {
    rate,
    mib: (rate * session.stages[to.stage].bytes) / BYTES_PER_MIB,
    offered: to.offered ?? null,
    ...times(from, to),
    server: busy(from, to, "server_s"),
    network: busy(from, to, "network_s"),
  };
}

// One point for each sample that follows another of its stage: what the stage held since
// `RATE_SAMPLES` samples before, and the echoes of the whole run so far.
export function points(session) {
  const result = [];
  let before = 0;
  let first = 0;
  session.samples.forEach((sample, index) => {
    if (sample.ms === 0) {
      before += index > 0 ? sum(session.samples[index - 1].received) : 0;
      first = index;
      return;
    }
    const from = session.samples[Math.max(first, index - RATE_SAMPLES)];
    const point = measure(session, from, sample);
    result.push({ stage: sample.stage, ...point, echoes: before + sum(sample.received) });
  });
  return result;
}

// Each stage's window in the session's own samples, as indices: from its first sample at
// WARM_MS or later to its last one. A stage with no sample after its first has none, and a stage
// with no sample at WARM_MS or later starts at its first.
export function windows(session) {
  return session.stages.map((_, stage) => {
    const own = [];
    session.samples.forEach((sample, index) => {
      if (sample.stage === stage) own.push(index);
    });
    if (own.length < 2) return null;
    const last = own[own.length - 1];
    const warm = own.find((index) => session.samples[index].ms >= WARM_MS) ?? own[0];
    return { from: warm === last ? own[0] : warm, to: last };
  });
}

function runsOf(session) {
  if (session.runs !== undefined) return session.runs;
  const pairs = windows(session).map((window) => window && { from: session.samples[window.from], to: session.samples[window.to] });
  return [pairs];
}

// The messages a second that a stage held in the session's own samples, over its window.
export function stageRate(session, stage) {
  const window = windows(session)[stage];
  if (window === null) return null;
  return measure(session, session.samples[window.from], session.samples[window.to]).rate;
}

// The median, the least, and the most of the values that are known, or nulls where none is.
export function spread(values) {
  const known = values.filter((value) => value !== null).sort((a, b) => a - b);
  if (known.length === 0) return { median: null, least: null, most: null };
  const middle = Math.floor(known.length / 2);
  const median = known.length % 2 === 1 ? known[middle] : (known[middle - 1] + known[middle]) / 2;
  return { median, least: known[0], most: known[known.length - 1] };
}

// One row for each stage: the spread of each number over the runs, and the count of runs.
export function summary(session) {
  const runs = runsOf(session);
  return session.stages.map((stage, index) => {
    const measured = runs.map((run) => run[index]).filter((window) => window);
    const each = measured.map((window) => measure(session, window.from, window.to));
    const row = { stage, runs: each.length };
    for (const key of KEYS) row[key] = spread(each.map((numbers) => numbers[key]));
    return row;
  });
}

// What the end of the recording leads with: the stage of the peak, which the open loops follow;
// the first stage, one message in flight on one call; and the open loop with the most load.
export function headline(rows) {
  const paced = rows.filter((row) => row.stage.pace !== undefined);
  const peak = paced.length > 0 ? rows[paced[0].stage.of] : rows[0];
  const loaded = paced.reduce((top, row) => (row.stage.pace > top.stage.pace ? row : top), paced[0] ?? rows[0]);
  return { peak, idle: rows[0], loaded };
}

// The last point of a run that has none yet.
const NONE = { stage: 0, rate: 0, mib: 0, offered: null, p50: null, p99: null, echoes: 0, server: null, network: null };

// The frame the view draws once `count` points are known. `done` says that the run is over:
// the view then shows the summary of each stage over the runs.
export function frame(session, all, count, done) {
  const shown = all.slice(0, count);
  const rows = done ? summary(session) : null;
  return {
    meta: session.meta,
    stages: session.stages,
    speed: session.timing?.speed ?? 1,
    points: shown,
    total: all.length,
    last: shown.length > 0 ? shown[shown.length - 1] : NONE,
    done,
    summary: rows,
    headline: rows === null ? null : headline(rows),
  };
}
