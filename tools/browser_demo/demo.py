#!/usr/bin/env python3
"""Records a browser's bidirectional streams over WebSocket, and renders the run as a GIF and an MP4.

    python3 tools/browser_demo/demo.py [record | render | serve]

`record` builds the streaming example's server and the page of tools/browser_demo/page. It runs
the page RUNS times, each time with a new server and a new Chrome. The page runs each stage of
page/stages.js for real, from Web Workers, with Buf's client for the browser, and posts each
sample of the echoes it counted, with the histogram of their times. The script serves the page
with cross-origin isolation, so the page's clock reads in steps of 5 microseconds. It keeps each
sample with its own clock, the CPU seconds of the server and the CPU seconds of Chrome's network
process. It writes tools/browser_demo/session.json: each run's window of each stage, and each
sample of the run whose peak is the median, which the recording replays. It reads /proc, so it
records on Linux. Where /proc/cpuinfo names no CPU model, as in a virtual machine, `MACHINE`
names it.

`render` renders composition.html over that session with HyperFrames into
examples/streaming/browser.gif and examples/streaming/browser.mp4. With no word, the script
records and renders.

`serve` starts the server and the page for a person's own browser, prints the page's address,
and runs until it is interrupted. It records nothing.

It needs zig, buf (or `BUF` naming it), and npm. `record` needs Chrome too: `CHROME` names it, or
it is `chromium`, `chromium-browser` or `google-chrome` on the path. `render` needs what
HyperFrames needs: Node 22 or later and FFmpeg. HyperFrames runs with its telemetry off.
"""

import datetime
import http.server
import json
import os
import pathlib
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time

ROOT = pathlib.Path(__file__).resolve().parents[2]
HERE = ROOT / "tools" / "browser_demo"
PAGE = HERE / "page"
SESSION = HERE / "session.json"
TEMPLATE = HERE / "composition.html"
EXAMPLE = ROOT / "examples" / "streaming"
GIF = EXAMPLE / "browser.gif"
MP4 = EXAMPLE / "browser.mp4"
HYPERFRAMES = "hyperframes@0.9.52"
# Frames a second of the GIF and of the MP4.
GIF_FPS = "12"
MP4_FPS = "30"
# The headers of cross-origin isolation, which give the page and its workers a clock in steps of
# 5 microseconds. A WebSocket connection to the server's other origin still opens under them.
ISOLATION = {"Cross-Origin-Opener-Policy": "same-origin", "Cross-Origin-Embedder-Policy": "require-corp"}
# The seconds the recording shows the page before the first sample, the summary at the end, and
# how many times as fast as the run the recording replays it.
TIMING = {"lead_s": 1.5, "hold_s": 10.0, "speed": 3}
# The runs of one recording. The summary gives the median of each number over them, and the
# recording replays the run whose peak is the median.
RUNS = 5
# The files the server is built from, whose commit a recording names: these paths, but their
# documents and recordings.
SERVER_PATHS = ["build.zig", "build.zig.zon", "build", "src", "examples/streaming", "examples/harness"]
SERVER_PATHS += [":(exclude)*.md", ":(exclude)*.gif", ":(exclude)*.mp4"]
CHROME_NAMES = ["chromium", "chromium-browser", "google-chrome"]
NETWORK_PROCESS = "--utility-sub-type=network.mojom.NetworkService"
# The most processes between Chrome and one that it started, which a walk to the first reads.
ANCESTORS_MAX = 16
SERVE_WAIT_S = 120
# The seconds the page may take past the seconds of its stages.
PAGE_SPARE_S = 60
MS_PER_S = 1000


def run(command, cwd, **options):
    return subprocess.run(command, cwd=cwd, check=True, **options)


def output_of(command, cwd=ROOT):
    return subprocess.run(command, cwd=cwd, check=True, capture_output=True, text=True).stdout.strip()


def cpu_seconds(pid):
    """The CPU seconds a process ran, in user and in kernel mode."""
    fields = pathlib.Path(f"/proc/{pid}/stat").read_text().rsplit(") ", 1)[1].split()
    return (int(fields[11]) + int(fields[12])) / os.sysconf("SC_CLK_TCK")


def started_by(pid, ancestor):
    """Whether `ancestor` is `pid`, or started it, or started a process that did."""
    for _ in range(ANCESTORS_MAX):
        if pid in (ancestor, 0):
            return pid == ancestor
        pid = int(pathlib.Path(f"/proc/{pid}/stat").read_text().rsplit(") ", 1)[1].split()[1])
    return False


def is_network_process(pid, chrome):
    try:
        # Chrome writes a child's command line anew, with a space between two words and no NUL.
        words = pathlib.Path(f"/proc/{pid}/cmdline").read_bytes().decode(errors="replace").replace("\0", " ")
        return NETWORK_PROCESS in words.split() and started_by(pid, chrome)
    except OSError:
        return False


def network_pid(chrome):
    """The network process of the Chrome with the process id `chrome`, or None before it starts."""
    pids = [int(entry.name) for entry in pathlib.Path("/proc").iterdir() if entry.name.isdigit()]
    return next((pid for pid in pids if is_network_process(pid, chrome)), None)


def machine():
    """The CPU model and the cores of this machine, as the recording names them. `MACHINE` names
    the model where /proc/cpuinfo names none."""
    models = re.findall(r"^model name\s*:\s*(.+)$", pathlib.Path("/proc/cpuinfo").read_text(), re.MULTILINE)
    named = re.sub(r"\s+", " ", models[0]) if models else None
    model = named or os.environ.get("MACHINE") or os.uname().machine
    return f"{model}, {os.cpu_count()} cores, {os.uname().sysname}"


def server_version():
    """connect-zig's version and commit, which a tree with changes to the server's files has not."""
    changed = output_of(["git", "status", "--porcelain", "--", *SERVER_PATHS])
    if changed:
        raise SystemExit("commit the server's files first, so the recording names their commit:\n" + changed)
    version = output_of(["sh", "tools/version.sh"])
    if version == "unknown":
        raise SystemExit("no tag in this checkout's history: the recording names no version")
    return f"connect-zig {version}, commit {output_of(['git', 'rev-parse', '--short', 'HEAD'])}"


def chrome_path():
    names = [os.environ["CHROME"]] if "CHROME" in os.environ else CHROME_NAMES
    found = [path for path in map(shutil.which, names) if path]
    if not found:
        raise SystemExit("no Chrome: name one with CHROME")
    return found[0]


def build_page(scratch):
    """Bundles the page and the composition's script in a copy, and returns the folder to serve."""
    page = scratch / "page"
    shutil.copytree(PAGE, page)
    run(["npm", "ci", "--silent", "--no-audit", "--no-fund"], cwd=page)
    proto = str(EXAMPLE / "proto")
    run([os.environ.get("BUF", "buf"), "generate", proto, "--template", "buf.gen.yaml"], cwd=page)
    client = json.loads((PAGE / "package.json").read_text())["dependencies"]["@connectrpc/connect-web"]
    esbuild = ["node_modules/.bin/esbuild", "--bundle", "--log-level=warning"]
    define = "--define:CLIENT_VERSION=" + json.dumps(client)
    run([*esbuild, "main.js", "worker.js", "--format=esm", "--outdir=dist", define], cwd=page)
    run([*esbuild, "composition.js", "--format=iife", "--outfile=dist/composition.js"], cwd=page)
    for name in ["index.html", "view.css"]:
        shutil.copy(page / name, page / "dist" / name)
    return page / "dist"


class Recorder:
    """The samples of one run, each with this script's clock and the CPU seconds of two processes."""

    def __init__(self):
        self.server_pid = None
        self.chrome_pid = None
        self.network = None
        self.samples = []
        self.result = None
        self.done = threading.Event()

    def sample(self, taken):
        self.network = self.network or network_pid(self.chrome_pid)
        taken["ms"] = round(taken["ms"], 1)
        taken["wall_s"] = round(time.monotonic(), 3)
        taken["server_s"] = cpu_seconds(self.server_pid)
        if self.network is not None:
            taken["network_s"] = cpu_seconds(self.network)
        self.samples.append(taken)

    def finish(self, result):
        self.result = result
        self.done.set()


def handler_of(recorder, folder):
    """The handler of the page's server: the page's files, and the samples the page posts."""

    class Handler(http.server.SimpleHTTPRequestHandler):
        def __init__(self, *args, **options):
            super().__init__(*args, directory=str(folder), **options)

        def do_POST(self):
            body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            take = {"/sample": recorder.sample, "/done": recorder.finish}.get(self.path) if recorder else None
            if take is None:
                self.send_error(http.HTTPStatus.NOT_FOUND)
                return
            take(body)
            self.send_response(http.HTTPStatus.NO_CONTENT)
            self.end_headers()

        def end_headers(self):
            for name, value in ISOLATION.items():
                self.send_header(name, value)
            super().end_headers()

        def log_message(self, *args):
            pass

    return Handler


def start_server(origin, log):
    """Starts the streaming example's server, which permits `origin`, and returns it with its port."""
    command = [str(EXAMPLE / "zig-out" / "bin" / "streaming-server"), "0", origin]
    server = subprocess.Popen(command, cwd=EXAMPLE, stdout=log, stderr=subprocess.STDOUT)
    deadline = time.monotonic() + SERVE_WAIT_S
    while time.monotonic() < deadline and server.poll() is None:
        ports = re.findall(r"^listening on port (\d+)$", pathlib.Path(log.name).read_text(), re.MULTILINE)
        if ports:
            return server, ports[0]
        time.sleep(0.1)
    server.kill()
    raise SystemExit("the server printed no port:\n" + pathlib.Path(log.name).read_text())


def start_chrome(profile, url):
    """Starts Chrome with no window on `url`. The server's certificate is the harness's test one."""
    command = [chrome_path(), "--headless=new", "--disable-gpu", "--ignore-certificate-errors", "--no-first-run"]
    command += ["--disable-component-update", "--disable-background-networking", "--disable-sync"]
    # Chrome's sandbox does not start for root, as in a container.
    command += ["--no-sandbox"] if os.geteuid() == 0 else []
    command += [f"--user-data-dir={profile}", url]
    return subprocess.Popen(command, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def start_both(recorder, folder, log):
    """Binds the page's server to a port the system chooses, and starts the streaming example's
    server, which permits the page's origin. It returns both, with the page's address."""
    pages = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler_of(recorder, folder))
    origin = f"http://127.0.0.1:{pages.server_address[1]}"
    server, port = start_server(origin, log)
    return pages, server, f"{origin}/index.html?base=https://127.0.0.1:{port}"


def run_page(recorder, folder, profile, log):
    """Serves the page, starts the server and Chrome, and waits for the page's last report."""
    pages, server, address = start_both(recorder, folder, log)
    threading.Thread(target=pages.serve_forever, daemon=True).start()
    recorder.server_pid = server.pid
    chrome = start_chrome(profile, address + "&record")
    recorder.chrome_pid = chrome.pid
    try:
        stages = json.loads(output_of(["node", "-e", STAGES_SCRIPT], cwd=PAGE))
        if not recorder.done.wait(sum(stage["seconds"] for stage in stages) + PAGE_SPARE_S):
            raise SystemExit("the page did not finish:\n" + pathlib.Path(log.name).read_text())
    finally:
        chrome.terminate()
        chrome.wait()
        server.terminate()
        server.wait()
        pages.shutdown()
        pages.server_close()


# Prints page/stages.js's stages as JSON, for the time the page may take.
STAGES_SCRIPT = 'import("./stages.js").then((stages) => console.log(JSON.stringify(stages.STAGES)))'


def build_server():
    """Builds the streaming example's server in ReleaseSafe, with this tree's packages and cache."""
    run(["zig", "build", "-Drelease", "--system", "../../zig-pkg", "--cache-dir", "../../.zig-cache"], cwd=EXAMPLE)


def interrupted(*_):
    raise KeyboardInterrupt


def serve():
    """Runs the server and the page for a person's own browser, until it is interrupted."""
    build_server()
    # A signal that ends the script ends the server it started too.
    signal.signal(signal.SIGTERM, interrupted)
    with tempfile.TemporaryDirectory() as scratch, tempfile.NamedTemporaryFile("w+") as log:
        pages, server, address = start_both(None, build_page(pathlib.Path(scratch)), log)
        print(f"open {address}", flush=True)
        print("in a browser that trusts examples/harness/tls/ca.pem, the server's test CA", flush=True)
        try:
            pages.serve_forever()
        except KeyboardInterrupt:
            pass
        finally:
            server.terminate()
            server.wait()


def record_run(folder, profile):
    """Runs the page once, with a new server and a new Chrome, and returns its recorder."""
    with tempfile.NamedTemporaryFile("w+") as log:
        recorder = Recorder()
        run_page(recorder, folder, profile, log)
    if recorder.result["failures"]:
        raise SystemExit("a call failed:\n" + "\n".join(recorder.result["failures"]))
    print(f"run of {len(recorder.samples)} samples", flush=True)
    return recorder


def windows_of(recorder):
    """A run's window of each stage: the two samples that the page names by stage and time. The
    recorder keeps each sample's time to 0.1 ms, so a window's times are rounded the same way."""
    by_time = {(sample["stage"], sample["ms"]): sample for sample in recorder.samples}

    def find(end):
        return by_time[(end["stage"], round(end["ms"], 1))]

    return [
        window and {"from": find(window["from"]), "to": find(window["to"])} for window in recorder.result["windows"]
    ]


def peak_rate(windows, stages):
    """The messages a second of the stage that the open loops follow, over its window."""
    window = windows[next(stage["of"] for stage in stages if "pace" in stage)]
    echoes = sum(window["to"]["received"]) - sum(window["from"]["received"])
    return echoes * MS_PER_S / (window["to"]["ms"] - window["from"]["ms"])


def median_run(runs, stages):
    """The index of the run whose peak is the median of the runs' peaks."""
    order = sorted(range(len(runs)), key=lambda index: peak_rate(runs[index], stages))
    return order[len(order) // 2]


def record():
    """Runs the page RUNS times for real, and writes the session."""
    server = server_version()
    build_server()
    # Chrome may still write its profile as it ends, so a file that stays is no error.
    scratch_folder = tempfile.TemporaryDirectory(ignore_cleanup_errors=True)
    with scratch_folder as scratch:
        folder = build_page(pathlib.Path(scratch))
        recorders = [record_run(folder, pathlib.Path(scratch) / f"profile-{number}") for number in range(RUNS)]
    result = recorders[0].result
    runs = [windows_of(recorder) for recorder in recorders]
    chosen = recorders[median_run(runs, result["stages"])]
    meta = dict(chosen.result["meta"], server=server, machine=machine(), date=datetime.date.today().isoformat())
    session = {"meta": meta, "timing": TIMING, "sample_ms": result["sample_ms"], "stages": result["stages"]}
    session["runs"] = runs
    session["samples"] = chosen.samples
    SESSION.write_text(session_text(session))
    print(f"recorded {len(runs)} runs of {len(result['stages'])} stages")


def session_text(session):
    """The session as JSON, with each run and each sample on a line of its own."""
    listed = [key for key in ["runs", "samples"] if key in session]
    head = json.dumps({key: value for key, value in session.items() if key not in listed}, indent=1)
    parts = [head[:-2]]
    for key in listed:
        rows = ",\n".join("  " + json.dumps(item, separators=(",", ":")) for item in session[key])
        parts.append(f'"{key}": [\n{rows}\n ]')
    return ",\n ".join(parts) + "\n}\n"


def duration(session):
    """The recording's length: the lead, one sample interval for each point at the replay's
    speed, and the hold."""
    points = sum(1 for sample in session["samples"] if sample["ms"] != 0)
    timing = session["timing"]
    played = points * session["sample_ms"] / MS_PER_S / timing["speed"]
    return round(timing["lead_s"] + played + timing["hold_s"], 1)


def composition(session, dist):
    """The composition's page: the template with the style, the script, the session and the duration."""
    page = TEMPLATE.read_text().replace("__DURATION__", str(duration(session)))
    page = page.replace("__STYLE__", (dist / "view.css").read_text())
    page = page.replace("__SESSION__", json.dumps(session).replace("</", "<\\/"))
    return page.replace("__SCRIPT__", (dist / "composition.js").read_text().replace("</script", "<\\/script"))


def render():
    """Renders the session with HyperFrames into examples/streaming/browser.gif and browser.mp4."""
    session = json.loads(SESSION.read_text())
    env = dict(os.environ, HYPERFRAMES_NO_TELEMETRY="1", DO_NOT_TRACK="1", HYPERFRAMES_SKIP_SKILLS="1")
    hyperframes = ["npx", "-y", HYPERFRAMES]
    with tempfile.TemporaryDirectory() as scratch:
        dist = build_page(pathlib.Path(scratch))
        project = pathlib.Path(scratch) / "demo"
        init = [*hyperframes, "init", str(project), "--example", "blank", "--non-interactive", "--skip-skills"]
        subprocess.run(init, env=env, check=True, capture_output=True)
        (project / "index.html").write_text(composition(session, dist))
        gif = ["--format", "gif", "--fps", GIF_FPS, "--gif-loop", "0", "--quiet", "-o", str(GIF)]
        mp4 = ["--format", "mp4", "--fps", MP4_FPS, "--quiet", "-o", str(MP4)]
        for options in [gif, mp4]:
            subprocess.run([*hyperframes, "render", str(project), *options], env=env, check=True)
    for output in [GIF, MP4]:
        print(f"{output.relative_to(ROOT)}: {duration(session)} s, {output.stat().st_size // 1024} KiB")


def main():
    words = sys.argv[1:] or ["record", "render"]
    steps = {"record": record, "render": render, "serve": serve}
    unknown = [word for word in words if word not in steps]
    if unknown:
        raise SystemExit(__doc__)
    for word in words:
        steps[word]()


if __name__ == "__main__":
    main()
