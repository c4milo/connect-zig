# A browser's bidirectional streams, recorded

[examples/streaming](../../examples/streaming) shows a recording of a browser that calls `Chat`,
a bidirectional stream, over WebSocket. The page runs nine stages. Five closed loops find the
most messages a second, and four open loops send a fixed share of that rate. The page measures
the rate of the echoes and the time of each echo. [demo.py](demo.py) records five runs and
renders the recording:

```sh
python3 tools/browser_demo/demo.py [record | render | serve]
```

- `record` builds the example's server in ReleaseSafe and the page of [page/](page). It runs
  the page five times, each time with a new server and a new Chrome with no window. It writes
  [session.json](session.json): each run's window of each stage, and each sample of the run
  whose peak is the median of the five.
- `render` renders [composition.html](composition.html) over that run with
  [HyperFrames](https://github.com/heygen-com/hyperframes) 0.9.52 into
  `examples/streaming/browser.mp4`, at 30 frames a second. The recording replays the run at
  three times its speed.
- `serve` starts the server and the page for your own browser, prints the page's address, and
  runs until you interrupt it. It records nothing.

With no word, it records and renders.

## The page

The page is what a browser's program is. [worker.js](page/worker.js) calls `Chat` with Buf's
client for the browser, [@connectrpc/connect-web](https://www.npmjs.com/package/@connectrpc/connect-web),
whose `createConnectTransport` runs a bidirectional call over one WebSocket connection. The
script builds the page in a scratch folder: `npm ci` installs the packages that
[package-lock.json](page/package-lock.json) pins, `buf generate` writes the client's code from
the example's schema, and esbuild bundles it.

- Each stage of [stages.js](page/stages.js) runs for 10 s. It opens Web Workers, and each
  worker opens its calls. The server answers a message that finds no space in its response
  memory with `resource_exhausted`, so each call keeps a bound on the messages on their way.
- In a closed loop, a call sends the next message when an echo arrives, so it keeps a fixed
  count of messages on their way. These stages find the most messages a second.
- In an open loop, the workers send a share of the rate that the third stage held in this run:
  25%, 50%, 75%, or 90%. Each message has a due time, evenly spaced, whatever the echoes do. A
  tick of a `MessageChannel` sends each message that is due, since a worker's timer waits 1 ms
  at least. The tick runs without a pause, so each worker of an open loop takes one core. A call
  keeps 64 messages on their way at most, and a message that waits for space keeps its due time.
- The server is the example's `zig build serve`: one thread, over TLS 1.3 with the test
  identity of [examples/harness/tls](../../examples/harness/tls). Its second word permits the
  page's origin, which a browser sends with each WebSocket handshake.
- The example's router answers 8 calls at once, and a text holds 4,096 bytes at most. No stage
  passes either limit.
- A call notes the due time of each message, and takes the oldest one at each echo, since
  `Chat` answers in order. In a closed loop a message is due when the call gives it to Buf's
  client. In an open loop it is due at its place in the schedule, so its time holds the wait for
  the page, and a slow echo does not hide the messages behind it (coordinated omission). Each
  call starts its schedule at its first echo, so the time leaves out the handshakes.
- [latency.js](page/latency.js) puts each time in a bucket of a histogram, with 16 buckets for
  each doubling. Each sample holds the sum of the workers' histograms, from the first bucket with
  a time to the last. An open loop also keeps the histogram of each message's lag: from its due
  time to the moment the call gives it to Buf's client.
- The script serves the page with the headers of cross-origin isolation:
  `Cross-Origin-Opener-Policy: same-origin` and `Cross-Origin-Embedder-Policy: require-corp`.
  With them, Chrome's clock reads in steps of 5 µs, where it reads in steps of 100 µs without
  them. The WebSocket connection to the server's other origin still opens. The session's
  `meta.isolated` says whether each worker's clock had the isolation.

## The recording

The recording replays one run, and its end shows the summary of the five.
[main.js](page/main.js) draws the live page with [view.js](page/view.js) from the samples it
has, and [composition.js](page/composition.js) draws the same view from the samples of
`session.json`, at the time HyperFrames asks for. So each frame is a function of its time, and
each number is one that a run measured. [timeline.js](page/timeline.js) computes them:

- **Messages a second, each way.** The echoes that the page read in the last second. An echo
  is one message that the browser sent and one that it read.
- **MiB a second, each way.** That rate times the stage's text length. It leaves out each
  message's Connect envelope, its WebSocket frame, and TLS.
- **The time of an echo, p50 and p99.** Of the echoes that the page read in the last second,
  half took the p50 or less, and 99 in 100 took the p99 or less. A percentile is the upper
  bound of its bucket, so it is at most 4.4% above the time it stands for. The second chart
  shows the p99 of each sample as a bar, with its p50 in green, on a log axis from 0.05 ms.
- **Each process's share of a core.** The CPU seconds of the process, from `/proc`, over the
  recorder's clock. The server's share is its whole process. The browser's is Chrome's network
  process, which carries each WebSocket connection of a page. A process with several threads
  can pass 100%.
- **A stage's window.** Each stage's numbers leave out its first 2 s. In that time the calls
  open, and the code of the stage's new workers warms up. With a cut at 1 s, each open loop of
  the first runs still held a slow patch at 1.0 to 1.25 s.
- **The summary.** For each run, a stage gives its echoes over its window, the p50, the p99, the
  p99.9, and the longest of those echoes, and each process's CPU seconds over that time. An open
  loop also gives the rate it offered and the p99 of its lag. The table shows the median of the
  five runs, and the least and the most in parentheses, to 2 significant figures. The first
  table holds the closed loops' rates, and the second the times of the first stage and of the
  open loops.
- **The large numbers at the end.** The median rate of the third stage, which the open loops
  follow, with its range. Beside it, the p50 and the p99 of the first stage, one message in
  flight on one call, and those of the open loop at 90% of that rate. Each number names its
  stage, since no stage holds the best of each.

The line under the title names the browser, the client, and connect-zig's version and commit.
`record` refuses a tree whose server files hold a change that no commit holds, so the commit
names the code that ran. The last line names the machine and the date.

## What it does not show

- The browser and the server share one machine's cores, over the loopback device. No network
  is between them.
- Where Chrome's network process runs at a whole core, the browser sets the rate, and the
  recording shows no limit of connect-zig.
- The server's TLS runs under the harness's crypto context, which states no CPU feature. A
  program that states its CPU's features runs chapulin's faster paths.
- `Sum`, the example's client stream, runs over WebSocket too. The page does not call it.
- The time of an echo is not the server's time alone. It holds the work of Buf's client and of
  the worker's event loop, Chrome's network process, TLS at both ends, and the loopback device.
- In a closed loop, a call with 16 messages in flight sends its next message at each echo. So a
  message waits behind the 15 before it, and the time of the stage is close to the messages in
  flight over the messages a second (Little's law). The open loops give the time under a known
  load.
- An open loop's time holds the pacer's lag. The worker's event loop stops at times, for its
  garbage collector or a batch of echoes, and the messages that come due wait. The lag column
  gives the size of that part.
- An open loop sends each message alone on 8 connections, and its round trip is longer than
  that of one message in flight on one call. Its p99 changes little from 25% to 90% of the peak.
  A capture of the loopback device put connect-zig's part at 26 µs at the p50 and 1.7 ms at the
  p99. Each worker's garbage collector and the virtual machine give the rest: the machine wakes
  a thread that sleeps up to 4 ms late. The p50 moves a lot from run to run, so the table gives
  each range. Steps 80 and 81 of [docs/design.md](../../docs/design.md) give the numbers.

## Run it

`record` reads `/proc`, so it runs on Linux, and takes about 11 minutes. It needs zig, buf (or `BUF`
naming it), npm, and Chrome: `CHROME` names it, or it is `chromium`, `chromium-browser`, or
`google-chrome` on the path. Where `/proc/cpuinfo` names no CPU model, as in a virtual machine on
Apple silicon, `MACHINE` names it for the recording's last line. `render` needs what HyperFrames
needs: Node 22 or later and FFmpeg. HyperFrames runs with its telemetry off
(`HYPERFRAMES_NO_TELEMETRY` and `DO_NOT_TRACK`), and installs no skill (`--skip-skills`).

For `serve`, your browser must trust the test CA, `examples/harness/tls/ca.pem`. Chrome with
`--ignore-certificate-errors` and a profile of its own (`--user-data-dir`) reads the page too,
as the recorder's Chrome does. Without the recorder the page shows no share of a core.

`python3 -m unittest tools/browser_demo/demo_test.py` runs the tests of `timeline.js`, of
`latency.js`, and of the script, and `tools/scripts_check.sh` runs them with every other
script's.

Record again when the server's WebSocket path, the page, or the client's version changes.
