// What the page shows at one sample of a run, from the samples alone. The live page calls it
// with the samples it has so far, and the composition of the recording with a recorded run
// (tools/browser_demo/README.md), so both draw the same numbers the same way.
//
// A session is { meta, stages, sample_ms, samples }. A sample is { stage, ms, received, latency }:
// the echoes of each call of that stage after `ms` milliseconds, and the histogram of their times
// (latency.js). A stage's first sample is at 0. The recorder adds { wall_s, server_s, network_s }:
// its clock, and the CPU seconds of the server and of the browser's network process, when it
// took the sample. A session recorded before the page timed its echoes has no `latency`.
import { percentile, since } from "./latency.js";

// The samples a rate is taken over: one second at the sample interval of stages.js.
const RATE_SAMPLES = 4;
const BYTES_PER_MIB = 1024 * 1024;
const MS_PER_S = 1000;
// The shares of an echo's times that the page shows: the median, and the time that 99 echoes of
// 100 take at most.
const P50 = 0.5;
const P99 = 0.99;

function sum(values) {
  return values.reduce((total, value) => total + value, 0);
}

// The share of one core that ran between two samples, or null where the recorder took none.
function busy(from, to, key) {
  if (to[key] === undefined || to.wall_s <= from.wall_s) return null;
  return (to[key] - from[key]) / (to.wall_s - from.wall_s);
}

// The p50 and the p99 of the echoes that a call read between two samples of one stage, in
// milliseconds, or null where the session holds no times.
function times(from, to) {
  if (to.latency === undefined) return { p50: null, p99: null };
  const read = since(to.latency, from.latency);
  return { p50: percentile(read, P50), p99: percentile(read, P99) };
}

// What a stage held from its first sample, `start`, to `sample`: the messages a second each way,
// which are its echoes over its time, the times of those echoes, and each process's share of a
// core.
function whole(session, start, sample) {
  const rate = (sum(sample.received) * MS_PER_S) / sample.ms;
  return {
    rate,
    mib: (rate * session.stages[sample.stage].bytes) / BYTES_PER_MIB,
    ...times(start, sample),
    server: busy(start, sample, "server_s"),
    network: busy(start, sample, "network_s"),
  };
}

// One point for each sample that follows another of its stage: the messages a second each
// way and the times of the echoes since `RATE_SAMPLES` samples before, the echoes of the whole
// run so far, and in `whole` what the stage held so far.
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
    const rate = ((sum(sample.received) - sum(from.received)) * MS_PER_S) / (sample.ms - from.ms);
    result.push({
      stage: sample.stage,
      rate,
      mib: (rate * session.stages[sample.stage].bytes) / BYTES_PER_MIB,
      ...times(from, sample),
      echoes: before + sum(sample.received),
      received: sample.received,
      server: busy(from, sample, "server_s"),
      network: busy(from, sample, "network_s"),
      whole: whole(session, session.samples[first], sample),
    });
  });
  return result;
}

// The last point of a run that has none yet.
const NONE = { stage: 0, rate: 0, mib: 0, p50: null, p99: null, echoes: 0, server: null, network: null };
// The row of a stage that has no point yet.
const NOT_RUN = { rate: null, mib: null, p50: null, p99: null, server: null, network: null };

// One row for each stage: what the stage held up to its last point of `shown`.
export function summary(session, shown) {
  return session.stages.map((stage, index) => {
    const own = shown.filter((point) => point.stage === index);
    return { stage, ...(own.length > 0 ? own[own.length - 1].whole : NOT_RUN) };
  });
}

// The most of one number over the rows of a summary.
function most(rows, key) {
  return rows.reduce((top, row) => Math.max(top, row[key] ?? 0), 0);
}

// The least of one number over the rows of a summary that hold it, or null where none does.
function least(rows, key) {
  const values = rows.map((row) => row[key]).filter((value) => value !== null);
  return values.length > 0 ? Math.min(...values) : null;
}

// The row of a summary with the most messages a second.
function fastest(rows) {
  return rows.reduce((top, row) => ((row.rate ?? 0) > (top.rate ?? 0) ? row : top));
}

// The frame the view draws once `count` points are known. `done` says that the run is over:
// the view then shows `best`: the most a stage held of each rate, the least a stage held of each
// time of an echo, and each process's share of a core in the stage of the most messages a second.
export function frame(session, all, count, done) {
  const shown = all.slice(0, count);
  const rows = summary(session, shown);
  const top = fastest(rows);
  return {
    meta: session.meta,
    stages: session.stages,
    points: shown,
    total: all.length,
    last: shown.length > 0 ? shown[shown.length - 1] : NONE,
    best: {
      rate: most(rows, "rate"),
      mib: most(rows, "mib"),
      p50: least(rows, "p50"),
      p99: least(rows, "p99"),
      server: top.server,
      network: top.network,
    },
    done,
    summary: rows,
  };
}
