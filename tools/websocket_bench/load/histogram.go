// The count of the open loop's durations: the time of each echo and the lateness of each send.
// Buckets that keep 1/32 of a value give the percentiles, and bins of 1/20 of a decade give the
// distribution of the result line. colibri's WebSocket load (bench/websocket/load) counts the
// same way, so the two tools' bins compare.
package main

import (
	"math"
	"math/bits"
	"sort"
	"strconv"
	"strings"
)

const (
	// Each power of two of a histogram's range holds this many buckets, so a bucket is 1/32 of
	// its value wide at most.
	histogramSubBits = 5
	histogramBuckets = 64 << histogramSubBits
	// The result line counts its echoes in bins that are each this share of a decade wide, from
	// 1 µs: bin b holds the times from 10^(b/20) µs up to 10^((b+1)/20) µs. The first bin also
	// holds each shorter time.
	binsPerDecade = 20
	// The decades that the bins reach, to 100 s. The last bin also holds each longer time.
	binDecades = 8
	binCount   = binsPerDecade * binDecades

	nanosecondsPerMicrosecond = 1000.0
)

// The shortest time of each bin, in nanoseconds.
var binFloors = floorsOfBins()

func floorsOfBins() [binCount]int64 {
	var floors [binCount]int64
	for bin := 1; bin < binCount; bin++ {
		floors[bin] = int64(math.Round(nanosecondsPerMicrosecond * math.Pow(10, float64(bin)/binsPerDecade)))
	}
	return floors
}

// The bin of a duration: the last one whose shortest time is the duration or under it, and the
// first one for a duration under each.
func binOf(nanoseconds int64) int {
	return max(sort.Search(binCount, func(bin int) bool { return binFloors[bin] > nanoseconds })-1, 0)
}

// The bin of each bucket's shortest duration. A bucket is 1/32 of its value wide at most, and a
// bin more than 1/9 of its own, so each duration of a bucket lies in that bin or in the next.
var bucketBins = binsOfBuckets()

func binsOfBuckets() [histogramBuckets]uint8 {
	var bins [histogramBuckets]uint8
	longest := bucketOf(math.MaxInt64)
	for bucket := 1; bucket < histogramBuckets; bucket++ {
		// No duration reaches a bucket past the one of the longest.
		bins[bucket] = binCount - 1
		if bucket <= longest {
			bins[bucket] = uint8(binOf(bucketHigh(bucket-1) + 1))
		}
	}
	return bins
}

// The bin of a duration that lies in `bucket`. The bins come from each duration, and not from
// its bucket: a bucket that lies across two bins would count whole in one of them.
func binIn(bucket int, nanoseconds int64) int {
	bin := int(bucketBins[bucket])
	if bin+1 < binCount && nanoseconds >= binFloors[bin+1] {
		bin++
	}
	return bin
}

// A count of durations in nanoseconds: in buckets that are 1/32 of their value wide at most,
// which give the percentiles, and in the bins of the result line.
type histogram struct {
	counts [histogramBuckets]uint64
	binned [binCount]uint64
	total  uint64
	max    int64
}

// The bucket of a duration: its own below 2^histogramSubBits, and above that the bucket of its
// leading histogramSubBits+1 bits.
func bucketOf(nanoseconds int64) int {
	if nanoseconds < 1<<histogramSubBits {
		return int(max(nanoseconds, 0))
	}
	shift := bits.Len64(uint64(nanoseconds)) - 1 - histogramSubBits
	return (shift+1)<<histogramSubBits + int(uint64(nanoseconds)>>shift) - 1<<histogramSubBits
}

// The longest duration of a bucket.
func bucketHigh(bucket int) int64 {
	if bucket < 2<<histogramSubBits {
		return int64(bucket)
	}
	shift := bucket>>histogramSubBits - 1
	low := int64(1<<histogramSubBits+bucket&(1<<histogramSubBits-1)) << shift
	return low + 1<<shift - 1
}

func (h *histogram) add(nanoseconds int64) {
	bucket := bucketOf(nanoseconds)
	h.counts[bucket]++
	h.binned[binIn(bucket, nanoseconds)]++
	h.total++
	h.max = max(h.max, nanoseconds)
}

func (h *histogram) merge(other *histogram) {
	for bucket, count := range other.counts {
		h.counts[bucket] += count
	}
	for bin, count := range other.binned {
		h.binned[bin] += count
	}
	h.total += other.total
	h.max = max(h.max, other.max)
}

// The duration that `share` of the counted ones are at or under, in microseconds: the longest of
// its bucket, and the longest counted one at most. 0 with no duration counted.
func (h *histogram) percentile(share float64) float64 {
	if h.total == 0 {
		return 0
	}
	rank := uint64(share * float64(h.total))
	if float64(rank) < share*float64(h.total) {
		rank++
	}
	seen := uint64(0)
	for bucket, count := range h.counts {
		seen += count
		if seen >= max(rank, 1) {
			return float64(min(bucketHigh(bucket), h.max)) / nanosecondsPerMicrosecond
		}
	}
	return float64(h.max) / nanosecondsPerMicrosecond
}

// The first bin that holds a duration, and the count of each bin from it to the last one that
// holds a duration. 0 and no count with no duration counted.
func (h *histogram) bins() (int, []uint64) {
	first, last := binCount, -1
	for bin, count := range h.binned {
		if count != 0 {
			first, last = min(first, bin), bin
		}
	}
	if last < 0 {
		return 0, nil
	}
	return first, h.binned[first : last+1]
}

// The counts, joined by commas.
func joinCounts(counts []uint64) string {
	texts := make([]string, len(counts))
	for index, count := range counts {
		texts[index] = strconv.FormatUint(count, 10)
	}
	return strings.Join(texts, ",")
}
