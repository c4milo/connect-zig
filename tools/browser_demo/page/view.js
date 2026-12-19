// Draws the page from one frame of timeline.js (tools/browser_demo/README.md). The live page
// and the composition of the recording both call it, so the recording shows the page as a
// person sees it. `create` builds the elements once, and `draw` writes one frame into them: it
// reads nothing but the frame, so a frame drawn twice is the same picture.
const MS_PER_S = 1000;
const PERCENT = 100;
// The steps the chart's top value takes, in messages a second.
const PEAK_STEP = 10000;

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
    <div><b data-id="echoes"></b><span data-id="echoes_label"></span></div>
  </div>
  <p class="stage" data-id="stage"></p>
  <div class="chart"><span class="peak" data-id="peak"></span><div class="bars" data-id="bars"></div></div>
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

// What one stage does, in words.
export function label(stage) {
  const calls = stage.workers * stage.streams;
  const from = stage.workers > 1 ? ` from ${stage.workers} workers` : "";
  const each = calls > 1 ? " on each" : "";
  const size = `${count(stage.bytes)}-byte messages`;
  return `${calls} ${calls > 1 ? "calls" : "call"}${from} · ${stage.inFlight} in flight${each} · ${size}`;
}

// The chart's bars: one group for each stage, with room for each sample the stage takes.
function bars(session) {
  return session.stages
    .map((stage, index) => {
      const slots = Math.round((stage.seconds * MS_PER_S) / session.sample_ms);
      return `<div class="group" style="flex:${slots}" data-stage="${index}">${"<i></i>".repeat(slots)}</div>`;
    })
    .join("");
}

function peak(points) {
  const most = points.reduce((top, point) => Math.max(top, point.rate), 0);
  return Math.max(PEAK_STEP, Math.ceil(most / PEAK_STEP) * PEAK_STEP);
}

function drawBars(parts, shown, top) {
  for (const group of parts.bars.children) {
    const own = shown.filter((point) => String(point.stage) === group.dataset.stage);
    Array.from(group.children).forEach((bar, index) => {
      const height = index < own.length ? (own[index].rate * PERCENT) / top : 0;
      bar.style.height = `${height}%`;
    });
  }
}

// One gauge: `value` is the process's share of a core, and the text is empty before a run's
// first point.
function drawGauge(parts, name, value, started) {
  parts[name].style.width = `${Math.min(1, value ?? 0) * PERCENT}%`;
  parts[`${name}_text`].textContent = started ? share(value) : "";
}

function row(entry) {
  if (entry.rate === null) return "";
  const shares = [share(entry.server), share(entry.network)];
  const cells = [label(entry.stage), count(entry.rate), entry.mib.toFixed(1), ...shares];
  return `<tr>${cells.map((cell) => `<td>${cell}</td>`).join("")}</tr>`;
}

const COLUMNS = ["Stage", "Messages a second, each way", "MiB a second, each way", "connect-zig", "Network process"];
const HEAD = `<tr>${COLUMNS.map((column) => `<th>${column}</th>`).join("")}</tr>`;

// What each process ran at in the stage of the most messages a second, where a recorder read both.
function verdict(best) {
  if (best.server === null || best.network === null) return "";
  const server = `connect-zig's one thread ran at ${percent(best.server)} of a core`;
  return `At the most messages a second, ${server}, and the browser's network process at ${percent(best.network)}.`;
}

function drawEnd(parts, state) {
  parts.gauges.hidden = state.done;
  parts.stage.hidden = state.done;
  parts.summary.hidden = !state.done;
  parts.verdict.hidden = !state.done;
  if (!state.done) return;
  parts.summary.innerHTML = HEAD + state.summary.map(row).join("");
  parts.verdict.textContent = verdict(state.best);
}

// The three numbers: those of the last point while the run goes on, and at its end the most a
// stage held, which the labels then say.
function drawNumbers(parts, state) {
  const shown = state.done ? state.best : state.last;
  const most = state.done ? ", at most" : "";
  parts.rate.textContent = count(shown.rate);
  parts.rate_label.textContent = `messages a second, each way${most}`;
  parts.mib.textContent = shown.mib.toFixed(1);
  parts.mib_label.textContent = `MiB a second, each way${most}`;
  parts.echoes.textContent = count(state.last.echoes);
  parts.echoes_label.textContent = state.done ? "echoes read" : "echoes read so far";
}

function drawStage(parts, state) {
  const index = state.last.stage;
  parts.stage.textContent = `Stage ${index + 1} of ${state.stages.length}: ${label(state.stages[index])}`;
  const started = state.points.length > 0;
  drawGauge(parts, "server", state.last.server, started);
  drawGauge(parts, "network", state.last.network, started);
}

function drawMeta(parts, meta) {
  parts.address.textContent = meta.page;
  parts.meta.textContent = [meta.browser, meta.client].join(" · ") + (meta.server ? ` → ${meta.server}` : "");
  parts.machine.textContent = meta.machine ? `Measured on ${meta.machine}, on ${meta.date}.` : "";
}

// Builds the page in `root`, and returns the function that draws a frame. `all` holds each point
// of the run when it is known, so the chart's scale does not move while a recording plays.
export function create(root, session) {
  root.innerHTML = PAGE;
  const parts = {};
  for (const element of root.querySelectorAll("[data-id]")) parts[element.dataset.id] = element;
  parts.bars.innerHTML = bars(session);
  return function draw(state, all) {
    const top = peak(all);
    drawMeta(parts, state.meta);
    drawNumbers(parts, state);
    drawStage(parts, state);
    parts.peak.textContent = `${count(top)} a second`;
    drawBars(parts, state.points, top);
    drawEnd(parts, state);
  };
}
