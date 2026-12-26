// One Web Worker of the page (tools/browser_demo/README.md). It holds Chat calls of
// streaming.v1.StreamingService, each over one WebSocket connection, with Buf's client for the
// browser: createConnectTransport runs a bidirectional call over WebSocket (Connect protocol,
// "WebSocket Streaming RPCs").
//
// - In a closed loop, each call keeps `inFlight` messages on their way at most: it sends the
//   next one when an echo arrives.
// - In an open loop, the worker sends `rate` messages a second over its calls, each at its due
//   time. A tick of a MessageChannel marks the messages that are due, about every few tens of
//   microseconds, since a timer of a worker waits 1 ms at least. A call keeps PACED_IN_FLIGHT_MAX
//   messages on their way at most. A message that waits for space keeps its due time, so its
//   echo's time counts the wait. A call starts its schedule at its first echo: its first message
//   goes at once, so the schedule does not count the handshakes of TLS and WebSocket. The worker
//   also keeps the histogram of each message's lag: from its due time to the moment the call
//   gives it to Buf's client. So a reader sees how much of an echo's time the page added.
//
// The server's route answers a message that finds no space in its response memory with
// resource_exhausted, so a call needs a bound on the messages in flight.
//
// The page posts { base, streams, bytes, inFlight } or { base, streams, bytes, rate } to start
// the calls, and "stop" to end them. The worker posts { received, latency, isolated } each
// REPORT_MS: the echoes of each call so far, the histogram of their times (latency.js), and
// whether the worker's clock has cross-origin isolation. An open loop adds `lag`, the histogram
// of its messages' lag. It posts { done, failures } once each call ended.
import { createClient } from "@connectrpc/connect";
import { createConnectTransport } from "@connectrpc/connect-web";
import { StreamingService } from "./gen/streaming/v1/streaming_pb.js";
import { bucketOf, empty } from "./latency.js";

// Milliseconds between two reports to the page.
const REPORT_MS = 50;
// How the last answer of a Chat call begins, which is no echo.
const GOODBYE = "bye after";
// The messages on their way on one call of an open loop, at most: 64 answers of 64-byte texts
// take about 5 KiB of the route's 16 KiB.
const PACED_IN_FLIGHT_MAX = 64;
const MS_PER_S = 1000;

let running = false;
// The echoes each call read, the histograms of their times and of the open loop's lag, and what
// each call holds: the due times of the messages that wait for their echo, oldest first; in an
// open loop the due times of the messages not sent yet, and the next due time; and the function
// that wakes the call.
let received = [];
let latency = empty();
let lag = empty();
let pace = false;
let calls = [];
const failures = [];

function wake(call) {
  const resume = call.resume;
  call.resume = null;
  if (resume !== null) resume();
}

function sleep(call) {
  return new Promise((resolve) => {
    call.resume = resolve;
  });
}

// The messages of one call of a closed loop: one more while fewer than `inFlight` wait for
// their echo. A message is due when the call gives it to Buf's client.
async function* closed(call, text, inFlight) {
  while (running) {
    if (call.sent.length >= inFlight) {
      await sleep(call);
      continue;
    }
    call.sent.push(performance.now());
    yield { text };
  }
}

// The messages of one call of an open loop: the first one at once, then each message that the
// tick marked as due.
async function* paced(call, text) {
  call.sent.push(performance.now());
  yield { text };
  while (running) {
    if (call.due.length === 0) {
      await sleep(call);
      continue;
    }
    const due = call.due.shift();
    lag[bucketOf(performance.now() - due)] += 1;
    call.sent.push(due);
    yield { text };
  }
}

// Marks each message whose time came, while its call has space, and wakes the call.
function tick(port) {
  if (!running) return;
  const now = performance.now();
  for (const call of calls) {
    while (call.next <= now && call.sent.length + call.due.length < PACED_IN_FLIGHT_MAX) {
      call.due.push(call.next);
      call.next += call.interval;
    }
    if (call.due.length > 0) wake(call);
  }
  port.postMessage(null);
}

function startTicks() {
  const channel = new MessageChannel();
  channel.port1.onmessage = () => tick(channel.port2);
  channel.port2.postMessage(null);
}

// One Chat call: it counts each echo with its time, and lets the next message go.
async function chat(client, index, messages) {
  const call = calls[index];
  for await (const answer of client.chat(messages)) {
    if (answer.text.startsWith(GOODBYE)) continue;
    const now = performance.now();
    latency[bucketOf(now - call.sent.shift())] += 1;
    received[index] += 1;
    if (call.next === Infinity) call.next = now + call.offset;
    wake(call);
  }
}

function report() {
  const paced = pace ? { lag } : {};
  postMessage({ received, latency, isolated: self.crossOriginIsolated, ...paced });
}

// The calls of a stage. In an open loop each call's schedule starts at its first echo, a share
// of an interval later for each call, so the worker's messages spread evenly over time.
function callsOf(options) {
  const interval = (options.streams * MS_PER_S) / (options.rate ?? 1);
  return received.map((_, index) => ({
    sent: [],
    due: [],
    next: Infinity,
    offset: (index * interval) / options.streams,
    interval,
    resume: null,
  }));
}

async function start(options) {
  const client = createClient(StreamingService, createConnectTransport({ baseUrl: options.base }));
  const text = "x".repeat(options.bytes);
  pace = options.rate !== undefined;
  running = true;
  received = new Array(options.streams).fill(0);
  latency = empty();
  lag = empty();
  calls = callsOf(options);
  const reports = setInterval(report, REPORT_MS);
  if (pace) startTicks();
  const ended = calls.map((call, index) => {
    const messages = pace ? paced(call, text) : closed(call, text, options.inFlight);
    return chat(client, index, messages).catch((failure) => failures.push(String(failure)));
  });
  await Promise.all(ended);
  clearInterval(reports);
  report();
  postMessage({ done: true, failures });
}

onmessage = (event) => {
  if (event.data === "stop") {
    running = false;
    for (const call of calls) wake(call);
    return;
  }
  start(event.data);
};
