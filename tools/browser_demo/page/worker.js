// One Web Worker of the page (tools/browser_demo/README.md). It holds Chat calls of
// streaming.v1.StreamingService, each over one WebSocket connection, with Buf's client for the
// browser: createConnectTransport runs a bidirectional call over WebSocket (Connect protocol,
// "WebSocket Streaming RPCs"). Each call keeps `inFlight` messages on their way at most: it
// sends the next one when an echo arrives. The server's route answers a message that finds
// no room in its response memory with resource_exhausted, so a call that sent without that
// bound would end.
//
// The page posts { base, streams, inFlight, bytes } to start the calls and "stop" to end them.
// The worker posts { received } each REPORT_MS, the echoes of each call so far, and
// { done, failures } once each call ended.
import { createClient } from "@connectrpc/connect";
import { createConnectTransport } from "@connectrpc/connect-web";
import { StreamingService } from "./gen/streaming/v1/streaming_pb.js";

// Milliseconds between two reports to the page.
const REPORT_MS = 50;
// How the last answer of a Chat call begins, which is no echo.
const GOODBYE = "bye after";

let running = false;
// The echoes each call read, and what each call holds: the messages that wait for their echo,
// and the function that wakes the call once one of them arrived.
let received = [];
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
    if (call.waiting >= inFlight) {
      await new Promise((resolve) => {
        call.resume = resolve;
      });
      continue;
    }
    call.waiting += 1;
    yield { text };
  }
}

// One Chat call: it counts each echo, and lets the next message go.
async function chat(client, index, text, inFlight) {
  const call = calls[index];
  for await (const answer of client.chat(messages(call, text, inFlight))) {
    if (answer.text.startsWith(GOODBYE)) continue;
    received[index] += 1;
    call.waiting -= 1;
    wake(call);
  }
}

async function start(options) {
  const client = createClient(StreamingService, createConnectTransport({ baseUrl: options.base }));
  const text = "x".repeat(options.bytes);
  running = true;
  received = new Array(options.streams).fill(0);
  calls = received.map(() => ({ waiting: 0, resume: null }));
  const report = setInterval(() => postMessage({ received }), REPORT_MS);
  const ended = calls.map((_, index) =>
    chat(client, index, text, options.inFlight).catch((failure) => failures.push(String(failure))),
  );
  await Promise.all(ended);
  clearInterval(report);
  postMessage({ received });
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
