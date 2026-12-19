// The page (tools/browser_demo/README.md): it runs each stage of stages.js against the
// streaming example's server, from Web Workers, and draws the echoes it counts. Open it as
// index.html?base=<the server's origin>. With `record` in its query, it also posts each sample
// to the program that serves it, tools/browser_demo/demo.py, which records the run.
import { SAMPLE_MS, STAGES } from "./stages.js";
import { frame, points } from "./timeline.js";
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

// Keeps the echoes of each call of a stage after `ms` milliseconds.
async function sample(stage, ms, received) {
  const taken = { stage, ms, received: received.flat() };
  session.samples.push(taken);
  await report("/sample", taken);
  redraw(false);
}

// Starts one worker of a stage. Its reports go to `received[slot]`, and `ended` runs once each
// of its calls ended.
function startWorker(stage, received, slot, ended) {
  const worker = new Worker("worker.js", { type: "module" });
  worker.onmessage = (event) => {
    if (event.data.done) {
      failures.push(...event.data.failures);
      worker.terminate();
      ended();
      return;
    }
    received[slot] = event.data.received;
  };
  worker.postMessage({ base, streams: stage.streams, inFlight: stage.inFlight, bytes: stage.bytes });
  return worker;
}

async function runStage(stage, index) {
  const received = Array.from({ length: stage.workers }, () => new Array(stage.streams).fill(0));
  let left = stage.workers;
  let finish = null;
  const finished = new Promise((resolve) => {
    finish = resolve;
  });
  const workers = received.map((_, slot) =>
    startWorker(stage, received, slot, () => {
      left -= 1;
      if (left === 0) finish();
    }),
  );
  const started = performance.now();
  await sample(index, 0, received);
  const timer = setInterval(() => sample(index, performance.now() - started, received), SAMPLE_MS);
  await sleep(stage.seconds * MS_PER_S);
  clearInterval(timer);
  for (const worker of workers) worker.postMessage("stop");
  await finished;
}

async function run() {
  redraw(false);
  for (const [index, stage] of STAGES.entries()) {
    await runStage(stage, index);
    await sleep(PAUSE_MS);
  }
  redraw(true);
  await report("/done", { meta: session.meta, stages: STAGES, sample_ms: SAMPLE_MS, failures });
}

run();
