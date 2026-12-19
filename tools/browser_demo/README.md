# A browser's bidirectional streams, recorded

[examples/streaming](../../examples/streaming) shows a recording of a browser that calls `Chat`,
a bidirectional stream, over WebSocket, under a load that grows stage by stage.
[demo.py](demo.py) records the run and renders the recording:

```sh
python3 tools/browser_demo/demo.py [record | render | serve]
```

- `record` builds the example's server in ReleaseSafe and the page of [page/](page), starts
  both, and starts Chrome with no window on the page. It writes the run to
  [session.json](session.json).
- `render` renders [composition.html](composition.html) over that run with
  [HyperFrames](https://github.com/heygen-com/hyperframes) 0.9.52 into
  `examples/streaming/browser.gif`.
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

- Each stage of [stages.js](page/stages.js) opens Web Workers, and each worker opens its calls.
  A call sends the next message when an echo arrives, so it keeps a fixed count of messages on
  their way. The server answers a message that finds no room in its response memory with
  `resource_exhausted`, so a call with no such bound would end.
- The server is the example's `zig build serve`: one thread, over TLS 1.3 with the test
  identity of [examples/harness/tls](../../examples/harness/tls). Its second word permits the
  page's origin, which a browser sends with each WebSocket handshake.
- The example's router answers 8 calls at once, and a text holds 4,096 bytes at most. No stage
  passes either limit.

## The recording

The recording replays a run. [main.js](page/main.js) draws the live page with
[view.js](page/view.js) from the samples it has, and [composition.js](page/composition.js)
draws the same view from the samples of `session.json`, at the time HyperFrames asks for. So
each frame is a function of its time, and each number is one that the run measured.
[timeline.js](page/timeline.js) computes them:

- **Messages a second, each way.** The echoes that the page read in the last second. An echo
  is one message that the browser sent and one that it read.
- **MiB a second, each way.** That rate times the stage's text length. It leaves out each
  message's Connect envelope, its WebSocket frame, and TLS.
- **Each process's share of a core.** The CPU seconds of the process, from `/proc`, over the
  recorder's clock. The server's share is its whole process. The browser's is Chrome's network
  process, which carries each WebSocket connection of a page. A process with several threads
  can pass 100%.
- **The summary.** A stage's row gives the stage's echoes over the stage's time, and each
  process's CPU seconds over that time.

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

## Run it

`record` reads `/proc`, so it runs on Linux. It needs zig, buf (or `BUF` naming it), npm, and
Chrome: `CHROME` names it, or it is `chromium`, `chromium-browser`, or `google-chrome` on the
path. `render` needs what HyperFrames needs: Node 22 or later and FFmpeg. HyperFrames runs with
its telemetry off (`HYPERFRAMES_NO_TELEMETRY` and `DO_NOT_TRACK`), and installs no skill
(`--skip-skills`).

For `serve`, your browser must trust the test CA, `examples/harness/tls/ca.pem`. Chrome with
`--ignore-certificate-errors` and a profile of its own (`--user-data-dir`) reads the page too,
as the recorder's Chrome does. Without the recorder the page shows no share of a core.

`python3 -m unittest tools/browser_demo/demo_test.py` runs the tests of `timeline.js` and of
the script, and `tools/scripts_check.sh` runs them with every other script's.

Record again when the server's WebSocket path, the page, or the client's version changes.
