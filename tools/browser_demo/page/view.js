// Draws the page from one frame of timeline.js (tools/browser_demo/README.md). The live page
// and the composition of the recording both call it, so the recording shows the page as a
// person sees it. `create` builds the elements once, and `draw` writes one frame into them: it
// reads nothing but the frame, so a frame drawn twice is the same picture.
const MS_PER_S = 1000;
const PERCENT = 100;
// The steps the chart's top value takes, in messages a second.
const PEAK_STEP = 10000;
// The top of the chart of times is 1, 2, or 5 times a power of ten milliseconds, the least of
// them over the longest p99 of the run.
const NICE_STEPS = [1, 2, 5];
const DECIMAL = 10;
// A time under 1 ms shows two decimals, one under 10 ms one decimal, and a longer one none.
const ONE_DECIMAL_MS = 10;
const TWO_DECIMALS = 2;

// One process's share of a core: a label, a bar and the share in words.
function gauge(name, title) {
  const bar = `<div class="track"><i data-id="${name}"></i></div>`;
  return `<div class="gauge"><label>${title}</label>${bar}<em data-id="${name}_text"></em></div>`;
}

const PAGE = `
<div class="bar"><span class="lights"><i></i><i></i><i></i></span><span class="address" data-id="address"></span></div>
<div class="body">
  <h1>A browser's bidirectional streams over WebSocket</h1>
  <p class="meta" data-id="meta"></p>
  <div class="numbers">
    <div><b data-id="rate"></b><span data-id="rate_label"></span></div>
    <div><b data-id="mib"></b><span data-id="mib_label"></span></div>
    <div><b data-id="p50"></b><span data-id="p50_label"></span></div>
    <div><b data-id="p99"></b><span data-id="p99_label"></span></div>
  </div>
  <p class="stage" data-id="stage"></p>
  <div class="chart"><span class="peak" data-id="peak"></span><div class="bars" data-id="bars"></div></div>
  <div class="chart times"><span class="peak" data-id="slowest"></span><div class="bars" data-id="times"></div></div>
  <div class="gauges" data-id="gauges">
    ${gauge("server", "connect-zig, its one thread")}
    ${gauge("network", "the browser's network process")}
  </div>
  <table class="summary" data-id="summary"></table>
  <p class="verdict" data-id="verdict"></p>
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

// A time in milliseconds, with no unit, or a dash where the session holds no times.
function ms(value) {
  if (value === null) return "–";
  if (value < 1) return value.toFixed(TWO_DECIMALS);
  return value.toFixed(value < ONE_DECIMAL_MS ? 1 : 0);
}

function shareCell(value) {
  return value === null ? "not measured" : percent(value);
}

function msCell(value) {
  return value === null ? "–" : `${ms(value)} ms`;
}

// What one stage does, in words.
export function label(stage) {
  const calls = stage.workers * stage.streams;
  const from = stage.workers > 1 ? ` from ${stage.workers} workers` : "";
  const each = calls > 1 ? " on each" : "";
  const size = `${count(stage.bytes)}-byte messages`;
  return `${calls} ${calls > 1 ? "calls" : "call"}${from} · ${stage.inFlight} in flight${each} · ${size}`;
}

// A chart's bars: one group for each stage, with room for each sample the stage takes. A bar of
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
  for (let power = 1e-3; ; power *= DECIMAL) {
    const step = NICE_STEPS.find((nice) => nice * power >= most);
    if (step !== undefined) return step * power;
  }
}

// Draws each bar of a chart: `heights(point)` gives the bar's share of the chart's height.
function drawBars(container, shown, heights) {
  for (const group of container.children) {
    const own = shown.filter((point) => String(point.stage) === group.dataset.stage);
    Array.from(group.children).forEach((bar, index) => heights(bar, index < own.length ? own[index] : null));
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
    const p99 = point?.p99 ?? 0;
    bar.style.height = `${(p99 * PERCENT) / top}%`;
    bar.firstChild.style.height = `${p99 > 0 ? (point.p50 * PERCENT) / p99 : 0}%`;
  };
}

// One gauge: `value` is the process's share of a core, and the text is empty before a run's
// first point.
function drawGauge(parts, name, value, started) {
  parts[name].style.width = `${Math.min(1, value ?? 0) * PERCENT}%`;
  parts[`${name}_text`].textContent = started ? share(value) : "";
}

function row(entry) {
  if (entry.rate === null) return "";
  const times = [msCell(entry.p50), msCell(entry.p99)];
  const shares = [shareCell(entry.server), shareCell(entry.network)];
  const cells = [label(entry.stage), count(entry.rate), entry.mib.toFixed(1), ...times, ...shares];
  return `<tr>${cells.map((cell) => `<td>${cell}</td>`).join("")}</tr>`;
}

const COLUMNS = [
  "Stage",
  "Messages a second, each way",
  "MiB a second, each way",
  "Echo p50",
  "Echo p99",
  "connect-zig, share of a core",
  "Network process, share of a core",
];
const HEAD = `<tr>${COLUMNS.map((column) => `<th>${column}</th>`).join("")}</tr>`;

// The echoes the page read, and what each process ran at in the stage of the most messages a
// second, where a recorder read both.
function verdict(best, echoes) {
  const read = `The page read ${count(echoes)} echoes.`;
  if (best.server === null || best.network === null) return read;
  const server = `connect-zig's one thread ran at ${percent(best.server)} of a core`;
  const network = `the browser's network process at ${percent(best.network)}`;
  return `${read} At the most messages a second, ${server}, and ${network}.`;
}

function drawEnd(parts, state) {
  parts.gauges.hidden = state.done;
  parts.stage.hidden = state.done;
  parts.summary.hidden = !state.done;
  parts.verdict.hidden = !state.done;
  if (!state.done) return;
  parts.summary.innerHTML = HEAD + state.summary.map(row).join("");
  parts.verdict.textContent = verdict(state.best, state.last.echoes);
}

// The four numbers: those of the last point while the run goes on, and at its end the most a
// stage held of each rate and the least a stage held of each time, which the labels then say.
function drawNumbers(parts, state) {
  const shown = state.done ? state.best : state.last;
  const most = state.done ? ", at most" : "";
  const least = state.done ? ", at least" : "";
  parts.rate.textContent = count(shown.rate);
  parts.rate_label.textContent = `messages a second, each way${most}`;
  parts.mib.textContent = shown.mib.toFixed(1);
  parts.mib_label.textContent = `MiB a second, each way${most}`;
  parts.p50.textContent = ms(shown.p50);
  parts.p50_label.textContent = `ms, p50 of an echo${least}`;
  parts.p99.textContent = ms(shown.p99);
  parts.p99_label.textContent = `ms, p99 of an echo${least}`;
}

function drawStage(parts, state) {
  const index = state.last.stage;
  const echoes = `${count(state.last.echoes)} echoes read`;
  parts.stage.textContent = `Stage ${index + 1} of ${state.stages.length}: ${label(state.stages[index])} · ${echoes}`;
  const started = state.points.length > 0;
  drawGauge(parts, "server", state.last.server, started);
  drawGauge(parts, "network", state.last.network, started);
}

function drawMeta(parts, meta) {
  parts.address.textContent = meta.page;
  const steps = meta.isolated === false ? " · the clock reads in steps of 100 µs" : "";
  parts.meta.textContent = [meta.browser, meta.client].join(" · ") + (meta.server ? ` → ${meta.server}` : "") + steps;
  parts.machine.textContent = meta.machine ? `Measured on ${meta.machine}, on ${meta.date}.` : "";
}

// Builds the page in `root`, and returns the function that draws a frame. `all` holds each point
// of the run when it is known, so the chart's scale does not move while a recording plays.
export function create(root, session) {
  root.innerHTML = PAGE;
  const parts = {};
  for (const element of root.querySelectorAll("[data-id]")) parts[element.dataset.id] = element;
  parts.bars.innerHTML = bars(session, "<i></i>");
  parts.times.innerHTML = bars(session, "<i><u></u></i>");
  return function draw(state, all) {
    const top = peak(all);
    const longest = slowest(all);
    drawMeta(parts, state.meta);
    drawNumbers(parts, state);
    drawStage(parts, state);
    parts.peak.textContent = `${count(top)} messages a second`;
    parts.slowest.textContent = `${ms(longest)} ms · the p99 of an echo, with its p50 in green`;
    drawBars(parts.bars, state.points, rateBar(top));
    drawBars(parts.times, state.points, timeBar(longest));
    drawEnd(parts, state);
  };
}
