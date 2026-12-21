// The page (tools/browser_demo/README.md): it runs each stage of stages.js against the
// streaming example's server, from Web Workers, and draws the echoes it counts and their times.
// Open it as index.html?base=<the server's origin>. With `record` in its query, it also posts
// each sample to the program that serves it, tools/browser_demo/demo.py, which records the run.
import { add, empty, pack } from "./latency.js";
import { SAMPLE_MS, STAGES } from "./stages.js";
import { frame, points, stageRate, windows } from "./timeline.js";
import { create } from "./view.js";

// Milliseconds between two stages, in which the server ends the calls of the stage before.
const PAUSE_MS = 400;
const MS_PER_S = 1000;

const query = new URLSearchParams(location.search);
const base = query.get("base") ?? "https://127.0.0.1:8443";
const recording = query.has("record");
const session = {
  meta: { page: location.origin, browser: browserName(), client: `@connectrpc/connect-web ${CLIENT_VERSION}` },
  stages: STAGES,
  sample_ms: SAMPLE_MS,
  samples: [],
};
const failures = [];
const draw = create(document.getElementById("root"), session);

function browserName() {
  const match = /Chrome\/(\d+)/.exec(navigator.userAgent);
  return match === null ? "A browser" : `Chrome ${match[1]}`;
}

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

// Posts `body` to the program that serves the page, when it records.
async function report(path, body) {
  if (recording) await fetch(path, { method: "POST", body: JSON.stringify(body) });
}

function redraw(done) {
  const all = points(session);
  draw(frame(session, all, all.length, done), all);
}

// The sum of one histogram of each worker's report, packed.
function summed(reports, key) {
  return pack(reports.reduce((sum, report) => add(sum, report[key] ?? empty()), empty()));
}

// Keeps what each worker of a stage reported after `ms` milliseconds: the echoes of each call,
// the sum of the histograms of their times, and in an open loop the messages a second offered
// and the sum of the histograms of their lag.
async function sample(stage, ms, reports, offered) {
  const received = reports.flatMap((report) => report.received);
  const paced = offered === null ? {} : { offered, lag: summed(reports, "lag") };
  const taken = { stage, ms, received, latency: summed(reports, "latency"), ...paced };
  session.samples.push(taken);
  await report("/sample", taken);
  redraw(false);
}

// Starts one worker of a stage. Its reports go to `reports[slot]`, and `ended` runs once each
// of its calls ended. The session's meta says whether each worker's clock had cross-origin
// isolation.
function startWorker(load, reports, slot, ended) {
  const worker = new Worker("worker.js", { type: "module" });
  worker.onmessage = (event) => {
    if (event.data.done) {
      failures.push(...event.data.failures);
      worker.terminate();
      ended();
      return;
    }
    reports[slot] = event.data;
    session.meta.isolated = (session.meta.isolated ?? true) && event.data.isolated;
  };
  worker.postMessage(load);
  return worker;
}

// A worker's report before its first one: no echo yet.
function nothing(stage) {
  return { received: new Array(stage.streams).fill(0), latency: empty() };
}

// What each worker of a stage runs: a closed loop, or its share of the open loop's rate, which
// is `pace` times the rate that stage `of` held in this run.
function loadOf(stage) {
  const load = { base, streams: stage.streams, bytes: stage.bytes };
  if (stage.pace === undefined) return { load: { ...load, inFlight: stage.inFlight }, offered: null };
  const offered = stage.pace * stageRate(session, stage.of);
  return { load: { ...load, rate: offered / stage.workers }, offered };
}

async function runStage(stage, index) {
  const { load, offered } = loadOf(stage);
  const reports = Array.from({ length: stage.workers }, () => nothing(stage));
  let left = stage.workers;
  let finish = null;
  const finished = new Promise((resolve) => {
    finish = resolve;
  });
  const workers = reports.map((_, slot) =>
    startWorker(load, reports, slot, () => {
      left -= 1;
      if (left === 0) finish();
    }),
  );
  const started = performance.now();
  await sample(index, 0, reports, offered);
  const timer = setInterval(() => sample(index, performance.now() - started, reports, offered), SAMPLE_MS);
  await sleep(stage.seconds * MS_PER_S);
  clearInterval(timer);
  for (const worker of workers) worker.postMessage("stop");
  await finished;
}

// A sample as the run's windows name it, by its stage and its time, since the recorder may get two
// samples in another order than the page took them.
function end(index) {
  const sample = session.samples[index];
  return { stage: sample.stage, ms: sample.ms };
}

async function run() {
  redraw(false);
  for (const [index, stage] of STAGES.entries()) {
    await runStage(stage, index);
    await sleep(PAUSE_MS);
  }
  redraw(true);
  const named = windows(session).map((window) => window && { from: end(window.from), to: end(window.to) });
  const done = { meta: session.meta, stages: STAGES, sample_ms: SAMPLE_MS, windows: named };
  await report("/done", { ...done, failures });
}

run();
