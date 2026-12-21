// One Web Worker of the page (tools/browser_demo/README.md). It holds Chat calls of
// streaming.v1.StreamingService, each over one WebSocket connection, with Buf's client for the
// browser: createConnectTransport runs a bidirectional call over WebSocket (Connect protocol,
// "WebSocket Streaming RPCs"). Each call keeps `inFlight` messages on their way at most: it
// sends the next one when an echo arrives. The server's route answers a message that finds
// no room in its response memory with resource_exhausted, so a call that sent without that
// bound would end.
//
// The page posts { base, streams, inFlight, bytes } to start the calls and "stop" to end them.
// The worker posts { received, latency, isolated } each REPORT_MS: the echoes of each call so
// far, the histogram of their times (latency.js), and whether the worker's clock has
// cross-origin isolation. It posts { done, failures } once each call ended.
import { createClient } from "@connectrpc/connect";
import { createConnectTransport } from "@connectrpc/connect-web";
import { StreamingService } from "./gen/streaming/v1/streaming_pb.js";
import { bucketOf, empty } from "./latency.js";

// Milliseconds between two reports to the page.
const REPORT_MS = 50;
// How the last answer of a Chat call begins, which is no echo.
const GOODBYE = "bye after";

let running = false;
// The echoes each call read, the histogram of their times, and what each call holds: the times
// at which it gave each message that waits for its echo, oldest first, and the function that
// wakes the call once an echo arrived.
let received = [];
let latency = empty();
let calls = [];
const failures = [];

function wake(call) {
  const resume = call.resume;
  call.resume = null;
  if (resume !== null) resume();
}

// The messages of one call: one more while fewer than `inFlight` wait for their echo.
async function* messages(call, text, inFlight) {
  while (running) {
    if (call.sent.length >= inFlight) {
      await new Promise((resolve) => {
        call.resume = resolve;
      });
      continue;
    }
    call.sent.push(performance.now());
    yield { text };
  }
}

// One Chat call: it counts each echo with its time, and lets the next message go.
async function chat(client, index, text, inFlight) {
  const call = calls[index];
  for await (const answer of client.chat(messages(call, text, inFlight))) {
    if (answer.text.startsWith(GOODBYE)) continue;
    latency[bucketOf(performance.now() - call.sent.shift())] += 1;
    received[index] += 1;
    wake(call);
  }
}

function report() {
  postMessage({ received, latency, isolated: self.crossOriginIsolated });
}

async function start(options) {
  const client = createClient(StreamingService, createConnectTransport({ baseUrl: options.base }));
  const text = "x".repeat(options.bytes);
  running = true;
  received = new Array(options.streams).fill(0);
  latency = empty();
  calls = received.map(() => ({ sent: [], resume: null }));
  const reports = setInterval(report, REPORT_MS);
  const ended = calls.map((_, index) =>
    chat(client, index, text, options.inFlight).catch((failure) => failures.push(String(failure))),
  );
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
