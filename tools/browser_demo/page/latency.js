// The time of an echo (tools/browser_demo/README.md): from the moment a message was due to the
// moment its call reads its echo. In a closed loop a message is due when the call gives it to
// Buf's client. In an open loop it is due at its place in the schedule, so a message that waits
// for the browser counts that wait. A Chat call answers its messages in the order it got them,
// so a call keeps its messages' times in that order and takes the first one at each echo.
//
// Each time goes to a bucket of a histogram, and a percentile is the upper bound of its bucket.
// The worker and timeline.js share these functions. A session holds each histogram packed: the
// first bucket with a time, then the count of each bucket from it to the last bucket with a time.

// The upper bound of the first bucket, in microseconds. A page with cross-origin isolation
// reads its clock in steps of 5 microseconds, and a page without it in steps of 100.
export const FIRST_US = 4;
// Buckets for each doubling of the time: each bucket is 2^(1/16) times as long as the one
// before, so a percentile is at most 4.4% above the time it stands for.
export const PER_DOUBLING = 16;
// The count of buckets. The last one starts at 4 µs times 2^(287/16), about 1.0 s, and holds
// each longer time.
export const BUCKETS = 289;
const US_PER_MS = 1000;

// A histogram with no time in it.
export function empty() {
  return new Array(BUCKETS).fill(0);
}

// The bucket of a time of `ms` milliseconds.
export function bucketOf(ms) {
  const us = ms * US_PER_MS;
  if (us < FIRST_US) return 0;
  return Math.min(BUCKETS - 1, Math.floor(Math.log2(us / FIRST_US) * PER_DOUBLING) + 1);
}

// The time a bucket stands for, in milliseconds: its upper bound, and for the last bucket its
// lower bound.
export function timeOf(bucket) {
  const exponent = Math.min(bucket, BUCKETS - 2) / PER_DOUBLING;
  return (FIRST_US * 2 ** exponent) / US_PER_MS;
}

// The bucket-by-bucket sum of two histograms.
export function add(into, from) {
  return into.map((count, index) => count + from[index]);
}

// The times in `later` that `earlier` does not hold, where both count from the same start.
export function since(later, earlier) {
  return later.map((count, index) => count - earlier[index]);
}

// A histogram as a session holds it, packed. A histogram with no time packs to an empty list.
export function pack(histogram) {
  const first = histogram.findIndex((count) => count > 0);
  if (first < 0) return [];
  return [first, ...histogram.slice(first, histogram.findLastIndex((count) => count > 0) + 1)];
}

// The histogram of a packed one.
export function unpack(packed) {
  const histogram = empty();
  packed.slice(1).forEach((count, index) => {
    histogram[packed[0] + index] = count;
  });
  return histogram;
}

// The time under which a share `q` of the histogram's times fall, in milliseconds, or null for
// a histogram with no time: the bucket of the time of rank ⌈q × count⌉.
export function percentile(histogram, q) {
  const count = histogram.reduce((total, value) => total + value, 0);
  if (count === 0) return null;
  const rank = Math.ceil(q * count);
  let seen = 0;
  for (const [bucket, value] of histogram.entries()) {
    seen += value;
    if (seen >= rank) return timeOf(bucket);
  }
  return timeOf(BUCKETS - 1);
}

// The longest time of the histogram, as the time of its bucket, or null for no time.
export function longest(histogram) {
  const bucket = histogram.findLastIndex((count) => count > 0);
  return bucket < 0 ? null : timeOf(bucket);
}
