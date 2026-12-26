// Draws the page from one frame of timeline.js (tools/browser_demo/README.md). The live page
// and the composition of the recording both call it, so the recording shows the page as a
// person sees it. `create` builds the elements once, and `draw` writes one frame into them: it
// reads nothing but the frame, so a frame drawn twice is the same picture.
const MS_PER_S = 1000;
const PERCENT = 100;
const HALF = 0.5;
// The steps the rate chart's top value takes, in messages a second.
const PEAK_STEP = 10000;
// The chart of times has a log axis from TIME_FLOOR_MS to a top of 1, 2, or 5 times a power of
// ten milliseconds, the least of them over the longest p99 of the run, and a tick at each power
// of ten.
const TIME_FLOOR_MS = 0.05;
const NICE_STEPS = [1, 2, 5];
const DECIMAL = 10;
// The summary rounds each number to 2 significant figures, since runs differ by more than 1%.
const FIGURES = 2;

// One process's share of a core: a label, a bar and the share in words.
function gauge(name, title) {
  const bar = `<div class="track"><i data-id="${name}"></i></div>`;
  return `<div class="gauge"><label>${title}</label>${bar}<em data-id="${name}_text"></em></div>`;
}

function number(name) {
  return `<div><b data-id="${name}"></b><span data-id="${name}_label"></span></div>`;
}

const PAGE = `
<div class="bar"><span class="lights"><i></i><i></i><i></i></span><span class="address" data-id="address"></span></div>
<div class="body">
  <h1>A browser's bidirectional streams over WebSocket</h1>
  <p class="meta" data-id="meta"></p>
  <div class="numbers">${number("first")}${number("second")}${number("third")}${number("fourth")}</div>
  <p class="stage" data-id="stage"></p>
  <div class="charts" data-id="charts">
    <div class="chart"><div class="ticks" data-id="rate_ticks"></div><div class="bars" data-id="bars"></div></div>
    <div class="chart times"><div class="ticks" data-id="time_ticks"></div><div class="bars" data-id="times"></div></div>
  </div>
  <div class="gauges" data-id="gauges">
    ${gauge("server", "connect-zig, its one thread")}
    ${gauge("network", "the browser's network process")}
  </div>
  <table class="summary" data-id="rates"></table>
  <table class="summary" data-id="latencies"></table>
  <p class="caption" data-id="caption"></p>
  <p class="machine" data-id="machine"></p>
</div>`;

function count(value) {
  return Math.round(value).toLocaleString("en-US");
}

function percent(value) {
  return `${Math.round(value * PERCENT)}%`;
}

function share(value) {
  return value === null ? "not measured" : `${percent(value)} of a core`;
}

// A time in milliseconds, with no unit, to 2 significant figures, or a dash for no time.
function ms(value) {
  return value === null ? "–" : figures(value);
}

// A number to FIGURES significant figures, with its zeros: 6.0, not 6.
function figures(value) {
  return value.toLocaleString("en-US", { minimumSignificantDigits: FIGURES, maximumSignificantDigits: FIGURES });
}

// A tick's number, with no zero at its end: 0.1, 1, 10.
function short(value) {
  return value.toLocaleString("en-US");
}

// What one stage does, in words.
export function label(stage) {
  const calls = stage.workers * stage.streams;
  const from = stage.workers > 1 ? ` from ${stage.workers} workers` : "";
  const size = `${count(stage.bytes)}-byte messages`;
  if (stage.pace !== undefined) return `${calls} calls · paced at ${percent(stage.pace)} of the peak · ${size}`;
  const each = calls > 1 ? " on each" : "";
  return `${calls} ${calls > 1 ? "calls" : "call"}${from} · ${stage.inFlight} in flight${each} · ${size}`;
}

// A chart's bars: one group for each stage, with space for each sample the stage takes. A bar of
// the chart of times holds its p50 as an inner bar.
function bars(session, slot) {
  return session.stages
    .map((stage, index) => {
      const slots = Math.round((stage.seconds * MS_PER_S) / session.sample_ms);
      return `<div class="group" style="flex:${slots}" data-stage="${index}">${slot.repeat(slots)}</div>`;
    })
    .join("");
}

function peak(points) {
  const most = points.reduce((top, point) => Math.max(top, point.rate), 0);
  return Math.max(PEAK_STEP, Math.ceil(most / PEAK_STEP) * PEAK_STEP);
}

// The top of the chart of times, in milliseconds.
function slowest(points) {
  const most = points.reduce((top, point) => Math.max(top, point.p99 ?? 0), 0);
  for (let power = 1; ; power *= DECIMAL) {
    const step = NICE_STEPS.find((nice) => nice * power >= most);
    if (step !== undefined) return step * power;
  }
}

// The height of a time on the log axis, as a share of the chart.
function logShare(value, top) {
  if (value === null || value <= TIME_FLOOR_MS) return 0;
  return Math.min(1, Math.log(value / TIME_FLOOR_MS) / Math.log(top / TIME_FLOOR_MS));
}

function tick(share, text) {
  return `<span style="bottom:${share * PERCENT}%"><em>${text}</em></span>`;
}

// A tick at each power of ten from 0.1 ms under the top, and one at the top.
function timeTicks(top) {
  const ticks = [];
  for (let exponent = -1; DECIMAL ** exponent < top; exponent += 1) {
    ticks.push(tick(logShare(DECIMAL ** exponent, top), `${short(DECIMAL ** exponent)} ms`));
  }
  return ticks.join("") + tick(1, `${short(top)} ms · the p99 of an echo, with its p50 in green, on a log axis`);
}

function rateTicks(top) {
  return tick(HALF, count(top * HALF)) + tick(1, `${count(top)} messages a second`);
}

// Draws each bar of a chart: `height(bar, point)` sets the bar of a point, or of none.
function drawBars(container, shown, height) {
  for (const group of container.children) {
    const own = shown.filter((point) => String(point.stage) === group.dataset.stage);
    Array.from(group.children).forEach((bar, index) => height(bar, index < own.length ? own[index] : null));
  }
}

function rateBar(top) {
  return (bar, point) => {
    bar.style.height = `${point === null ? 0 : (point.rate * PERCENT) / top}%`;
  };
}

// A bar of the chart of times: its height is the point's p99, and its inner bar the p50.
function timeBar(top) {
  return (bar, point) => {
    const p99 = logShare(point?.p99 ?? null, top);
    bar.style.height = `${p99 * PERCENT}%`;
    bar.firstChild.style.height = `${p99 > 0 ? (logShare(point.p50, top) * PERCENT) / p99 : 0}%`;
  };
}

// One cell of the summary: the median, with the least and the most of the runs after it.
function cell(spread, format, unit = "") {
  if (spread.median === null) return "–";
  const median = `${format(spread.median)}${unit}`;
  if (spread.least === spread.most) return median;
  return `${median} <small>(${format(spread.least)}–${format(spread.most)})</small>`;
}

function table(columns, rows) {
  const head = `<tr>${columns.map((column) => `<th>${column}</th>`).join("")}</tr>`;
  return head + rows.map((cells) => `<tr>${cells.map((text) => `<td>${text}</td>`).join("")}</tr>`).join("");
}

const RATE_COLUMNS = ["Stage", "Messages a second", "MiB a second", "connect-zig, CPU", "Network process, CPU"];
const TIME_COLUMNS = ["Time of an echo, ms", "Offered a second", "Read a second", "p50", "p99", "p99.9", "Longest", "Pacer's lag, p99"];

function rateRows(rows) {
  return rows
    .filter((row) => row.stage.pace === undefined)
    .map((row) => [label(row.stage), cell(row.rate, figures), cell(row.mib, figures), cell(row.server, percent), cell(row.network, percent)]);
}

const TIME_KEYS = ["p50", "p99", "p999", "longest", "late"];

function timeLabel(stage) {
  return stage.pace === undefined ? `${stage.inFlight} in flight on 1 call` : `Paced at ${percent(stage.pace)} of the peak`;
}

function timeRows(rows) {
  return rows
    .filter((row, index) => index === 0 || row.stage.pace !== undefined)
    .map((row) => [timeLabel(row.stage), cell(row.offered, figures), cell(row.rate, figures), ...TIME_KEYS.map((key) => cell(row[key], ms))]);
}

function caption(runs) {
  const over = runs > 1 ? `The median of ${runs} runs, with the least and the most in parentheses. ` : "";
  const rates = "A rate counts each way, and a CPU share is a share of one core. Each stage leaves out its first 2 s. ";
  const work = "A time holds the browser's work too: Buf's client, the worker, the network process, and TLS. ";
  return `${over}${rates}${work}A paced time starts when its message was due, so it holds the pacer's lag.`;
}

function drawEnd(parts, state) {
  for (const name of ["stage", "charts", "gauges"]) parts[name].hidden = state.done;
  for (const name of ["rates", "latencies", "caption"]) parts[name].hidden = !state.done;
  if (!state.done) return;
  parts.rates.innerHTML = table(RATE_COLUMNS, rateRows(state.summary));
  parts.latencies.innerHTML = table(TIME_COLUMNS, timeRows(state.summary));
  parts.caption.textContent = caption(state.headline.idle.runs);
}

function setNumber(parts, name, value, text) {
  parts[name].textContent = value;
  parts[`${name}_label`].textContent = text;
}

// The four numbers of the last point while the run goes on.
function drawLive(parts, last) {
  setNumber(parts, "first", count(last.rate), "messages a second, each way");
  setNumber(parts, "second", last.mib.toFixed(1), "MiB a second, each way");
  setNumber(parts, "third", ms(last.p50), "ms, p50 of an echo");
  setNumber(parts, "fourth", ms(last.p99), "ms, p99 of an echo");
}

// The three numbers at the end, each with the stage it comes from: the peak, the time of one
// message in flight on one call, and the time at the most load of the open loops.
function drawHeadline(parts, { peak: top, idle, loaded }) {
  const range = top.runs > 1 ? ` (${figures(top.rate.least)}–${figures(top.rate.most)} over ${top.runs} runs)` : "";
  setNumber(parts, "first", figures(top.rate.median), `messages a second at the peak${range}: ${label(top.stage)}`);
  setNumber(parts, "second", `${ms(idle.p50.median)} · ${ms(idle.p99.median)}`, "ms, p50 · p99 of an echo, 1 call with 1 in flight");
  const at = `ms, p50 · p99 of an echo, paced at ${percent(loaded.stage.pace ?? 1)} of the peak`;
  setNumber(parts, "third", `${ms(loaded.p50.median)} · ${ms(loaded.p99.median)}`, at);
}

function drawStage(parts, state) {
  const index = state.last.stage;
  const offered = state.last.offered === null ? "" : ` · ${count(state.last.offered)} a second offered`;
  const echoes = `${count(state.last.echoes)} echoes read`;
  parts.stage.textContent = `Stage ${index + 1} of ${state.stages.length}: ${label(state.stages[index])}${offered} · ${echoes}`;
  const started = state.points.length > 0;
  for (const name of ["server", "network"]) {
    parts[name].style.width = `${Math.min(1, state.last[name] ?? 0) * PERCENT}%`;
    parts[`${name}_text`].textContent = started ? share(state.last[name]) : "";
  }
}

function drawMeta(parts, state) {
  const meta = state.meta;
  const steps = meta.isolated === false ? " · the clock reads in steps of 100 µs" : "";
  parts.address.textContent = meta.page;
  parts.meta.textContent = [meta.browser, meta.client].join(" · ") + (meta.server ? ` → ${meta.server}` : "") + steps;
  const speed = state.speed > 1 ? ` Replayed at ${state.speed} times the speed.` : "";
  parts.machine.textContent = meta.machine ? `Measured on ${meta.machine}, on ${meta.date}.${speed}` : "";
}

// Builds the page in `root`, and returns the function that draws a frame. `all` holds each point
// of the run when it is known, so the charts' scales do not move while a recording plays.
export function create(root, session) {
  root.innerHTML = PAGE;
  const parts = {};
  for (const element of root.querySelectorAll("[data-id]")) parts[element.dataset.id] = element;
  parts.bars.innerHTML = bars(session, "<i></i>");
  parts.times.innerHTML = bars(session, "<i><u></u></i>");
  return function draw(state, all) {
    root.classList.toggle("done", state.done);
    const top = peak(all);
    const longest = slowest(all);
    drawMeta(parts, state);
    if (state.done) drawHeadline(parts, state.headline);
    else drawLive(parts, state.last);
    parts.fourth.parentElement.hidden = state.done;
    drawStage(parts, state);
    parts.rate_ticks.innerHTML = rateTicks(top);
    parts.time_ticks.innerHTML = timeTicks(longest);
    drawBars(parts.bars, state.points, rateBar(top));
    drawBars(parts.times, state.points, timeBar(longest));
    drawEnd(parts, state);
  };
}
