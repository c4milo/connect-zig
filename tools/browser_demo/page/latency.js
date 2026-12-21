// The time of an echo (tools/browser_demo/README.md): from the moment a call gives a message to
// Buf's client to the moment the call reads its echo. A Chat call answers its messages in the
// order it got them, so a call keeps its messages' times in that order and takes the first one
// at each echo. Each time goes to a bucket of a histogram, and a percentile is the upper bound
// of its bucket. The worker and timeline.js share these functions.

// The upper bound of the first bucket, in microseconds. A page with cross-origin isolation
// reads its clock in steps of 5 microseconds, and a page without it in steps of 100.
export const FIRST_US = 4;
// Buckets for each doubling of the time: each bucket is 2^(1/8) times as long as the one before,
// so a percentile is at most 9% above the time it stands for.
export const PER_DOUBLING = 8;
// The count of buckets. The last one starts at 4 µs times 2^(143/8), about 0.96 s, and holds
// each longer time.
export const BUCKETS = 145;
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
