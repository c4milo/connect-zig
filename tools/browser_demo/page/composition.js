// The composition of the recording (tools/browser_demo/README.md): the page's own view, drawn
// from a recorded run. The session is the JSON in #session, which demo.py records from a real
// run and writes there with the duration. render(t) draws the page from the time alone, so
// HyperFrames may render any frame in any order.
import { gsap } from "gsap";
import { frame, points } from "./timeline.js";
import { create } from "./view.js";

const MS_PER_S = 1000;

const session = JSON.parse(document.getElementById("session").textContent);
const root = document.getElementById("root");
const duration = Number(root.dataset.duration);
const all = points(session);
const draw = create(root, session);

// The points the page had at time t: none through the lead, then one more each sample
// interval over the replay's speed, in the order the run took them. The summary shows once the
// last point did.
function render(t) {
  const played = (t - session.timing.lead_s) * session.timing.speed;
  const shown = Math.floor((played * MS_PER_S) / session.sample_ms);
  const count = Math.min(all.length, Math.max(0, shown));
  draw(frame(session, all, count, shown > all.length), all);
}

const clock = { t: 0 };
const timeline = gsap.timeline({ paused: true });
timeline.to(clock, { t: duration, duration, ease: "none", onUpdate: () => render(clock.t) }, 0);
window.gsap = gsap;
window.__timelines = window.__timelines || {};
window.__timelines.main = timeline;
render(0);
timeline.seek(0);
