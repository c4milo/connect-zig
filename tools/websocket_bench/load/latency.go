// The open loop of -mode latency: the load at a fixed rate, with each echo timed from the instant
// that its message was planned for (colibri decision 193 as amended on 2026-12-20).
//
// The plan holds rate*(warm-up+duration) messages. Message j leaves j/rate seconds after the
// start, on connection j modulo the connections. -window is each connection's window: a message
// that finds the window full at its instant waits for an echo, and still counts from that instant.
// The plan sends nothing after its time: a message that still waits then is planned and not sent.
// The run then reads the echoes of the messages on their way, and ends each call.
//
// Each of -workers goroutines owns a share of the connections. It sends what is due on each of
// them, in turns, with no wait between two turns. So the turn that first finds a message due finds
// it late by the tool's own work alone, and a message with no space at that turn waits for the
// server. A goroutine for each connection reads its echoes, and times each one at the end of its
// read. The result names the side that was the limit, with the shares and the order of paila's
// design §9, as colibri's load does:
//
//   - late: of the messages that a turn found due, the share that the first such turn found
//     lateFrom late or more. From lateShareMax, the tool was the limit.
//   - waited: of the planned messages, the share that had no space at the turn that first found
//     them due, or that no turn found due. From waitedShareMax, and with the tool not the limit,
//     the server was.
//
// Only the messages whose planned instant is inside -duration, after -warmup, count.
package main

import (
	"errors"
	"fmt"
	"runtime"
	"sync"
	"sync/atomic"
	"time"
)

const (
	// A message that a turn first finds this late or more is late by the tool's own work:
	// paila's tool_lateness_ns_max.
	lateFrom = 100 * time.Microsecond
	// The shares from which a result names the tool, or the server, the limit: paila's
	// tool_late_share_max and server_waited_share_max.
	lateShareMax   = 0.1
	waitedShareMax = 0.1
	// The highest rate, and the most messages of a plan. With both, the product of a planned
	// instant stays inside 64 bits.
	rateMax = 10_000_000
	planMax = 1 << 31

	nanosecondsPerSecond = 1_000_000_000
	// How often the run looks, after the plan's time, whether each message has its echo.
	drainPoll = time.Millisecond
)

// The plan of one connection: its message k leaves (k*stride+first)/rate seconds after the start.
type schedule struct {
	rate, stride, first int64
	// The connection's messages in the plan, and its first message whose instant is at the end
	// of the warm-up or after it.
	planned, measuredFrom int
}

// The plan of the connection that takes each message of `total` at `rate` whose number is
// `first` modulo `stride`. The messages before `warmUp` nanoseconds count in no result.
func newSchedule(rate, total, stride, first int, warmUp int64) schedule {
	plan := schedule{rate: int64(rate), stride: int64(stride), first: int64(first)}
	plan.planned = plan.countBelow(int64(total))
	// Message j counts when floor(j*1e9/rate) >= warmUp, so when j*1e9 >= warmUp*rate.
	plan.measuredFrom = min(plan.countBelow(ceilDiv(warmUp*plan.rate, nanosecondsPerSecond)), plan.planned)
	return plan
}

// The connection's messages among the messages of the plan below `number`.
func (plan *schedule) countBelow(number int64) int {
	if number <= plan.first {
		return 0
	}
	return int((number-plan.first-1)/plan.stride) + 1
}

// The planned instant of the connection's message k, in nanoseconds from the start.
func (plan *schedule) instant(k int) int64 {
	return (int64(k)*plan.stride + plan.first) * nanosecondsPerSecond / plan.rate
}

// The connection's messages whose instant is `now` or before.
func (plan *schedule) dueBy(now int64) int {
	if now < 0 {
		return 0
	}
	// Message j is due when floor(j*1e9/rate) <= now, so when j*1e9 < (now+1)*rate.
	return min(plan.countBelow(ceilDiv((now+1)*plan.rate, nanosecondsPerSecond)), plan.planned)
}

// The connection's messages from `from` to `to`, `to` excluded, that count in the result.
func (plan *schedule) measured(from, to int) int {
	return max(to-max(from, plan.measuredFrom), 0)
}

func ceilDiv(dividend, divisor int64) int64 {
	return (dividend + divisor - 1) / divisor
}

// What a sender or a reader counted.
type tally struct {
	// The time from each echo's planned instant to its read, and the lateness of each message
	// at the turn that first found it due.
	latency, own histogram
	sent, echoed int
	// The echoes read inside the run's time.
	inTime int
	// The messages that left at the turn that first found them due, and the messages that such a
	// turn found lateFrom late or more.
	free, late int
}

func (t *tally) merge(other *tally) {
	t.latency.merge(&other.latency)
	t.own.merge(&other.own)
	t.sent += other.sent
	t.echoed += other.echoed
	t.inTime += other.inTime
	t.free += other.free
	t.late += other.late
}

// One connection of the open loop, with its plan and the window of its messages.
type paced struct {
	c      *connection
	plan   schedule
	window int
	// The messages sent, and the ones that a turn has found due. The sender owns both.
	next, seen int
}

// Counts the lateness of each measured message up to `due` that this turn, at `now`, is the
// first to find due.
func (p *paced) find(now int64, due int, t *tally) {
	for k := max(p.seen, p.plan.measuredFrom); k < due; k++ {
		lateness := now - p.plan.instant(k)
		t.own.add(lateness)
		if lateness >= int64(lateFrom) {
			t.late++
		}
	}
	p.seen = max(p.seen, due)
}

// Sends the messages that are due at `now` and that the window has space for.
func (p *paced) turn(now int64, t *tally) error {
	first := p.seen
	p.find(now, p.plan.dueBy(now), t)
	count := min(p.seen-p.next, p.window-(p.next-int(p.c.acked.Load())))
	if count <= 0 {
		return nil
	}
	from := p.next
	p.next += count
	t.sent += p.plan.measured(from, p.next)
	// A message that leaves at the turn that first found it due had space: it did not wait.
	t.free += p.plan.measured(max(from, first), p.next)
	return p.c.sendBodies(count)
}

// One worker's part of the run: it sends what is due on each of its connections, in turns,
// until the plan's time `end` is over.
func pace(group []*paced, clock func() int64, end int64, t *tally) error {
	for range passesOf(time.Duration(end)) {
		if clock() >= end {
			return nil
		}
		for _, p := range group {
			if err := p.turn(clock(), t); err != nil {
				return err
			}
		}
	}
	return errPasses
}

// Reads the echoes of one connection until the server's Close frame. It times each echo from its
// planned instant to the end of its read, and then lets the sender use the space.
func (p *paced) read(clock func() int64, end int64, t *tally, passes int) error {
	for range passes {
		if p.c.closed {
			return p.c.answerClose()
		}
		before := p.c.echoed
		if err := p.c.receive(); err != nil {
			return err
		}
		now := clock()
		for k := max(before, p.plan.measuredFrom); k < p.c.echoed; k++ {
			t.latency.add(now - p.plan.instant(k))
			t.echoed++
			if now <= end {
				t.inTime++
			}
		}
		p.c.acked.Store(int64(p.c.echoed))
	}
	return errPasses
}

// The reader of each connection, and what each one counted.
type readers struct {
	group    sync.WaitGroup
	tallies  []tally
	failures []error
	// Whether each reader returned, and how many did.
	done  []atomic.Bool
	ended atomic.Int32
}

func startReaders(all []*paced, clock func() int64, end int64, passes int) *readers {
	r := &readers{tallies: make([]tally, len(all)), failures: make([]error, len(all)), done: make([]atomic.Bool, len(all))}
	for index, p := range all {
		r.group.Add(1)
		go func() {
			defer r.group.Done()
			r.failures[index] = p.read(clock, end, &r.tallies[index], passes)
			r.done[index].Store(true)
			r.ended.Add(1)
		}()
	}
	return r
}

// Runs each worker on a thread of its own until the plan's time is over, and returns what they
// counted.
func sendAll(workers int, all []*paced, clock func() int64, end int64) (tally, error) {
	tallies, failures := make([]tally, workers), make([]error, workers)
	var group sync.WaitGroup
	for worker := range workers {
		var own []*paced
		for index := worker; index < len(all); index += workers {
			own = append(own, all[index])
		}
		group.Add(1)
		go func() {
			defer group.Done()
			runtime.LockOSThread()
			failures[worker] = pace(own, clock, end, &tallies[worker])
		}()
	}
	group.Wait()
	var whole tally
	for worker := range tallies {
		whole.merge(&tallies[worker])
	}
	return whole, errors.Join(failures...)
}

// Waits until each message that left has its echo, a reader returns, or drainWait passes.
func drain(all []*paced, r *readers) {
	for range drainWait / drainPoll {
		if r.ended.Load() > 0 || acked(all) {
			return
		}
		time.Sleep(drainPoll)
	}
}

func acked(all []*paced) bool {
	for _, p := range all {
		if int(p.c.acked.Load()) != p.next {
			return false
		}
	}
	return true
}

// Ends each call whose messages each have their echo, and closes each other connection. It
// waits for each reader, and returns the failures.
func finish(all []*paced, r *readers) []error {
	drain(all, r)
	stuck := make([]int, len(all))
	var failed []error
	for index, p := range all {
		if r.done[index].Load() {
			continue
		}
		stuck[index] = p.next - int(p.c.acked.Load())
		if stuck[index] > 0 {
			p.c.conn.Close()
		} else if err := p.c.endStream(); err != nil {
			failed = append(failed, fmt.Errorf("connection %d: %w", index, err))
		}
	}
	r.group.Wait()
	for index := range all {
		if stuck[index] > 0 {
			failed = append(failed, fmt.Errorf("connection %d: %d messages had no echo %s after the run's time", index, stuck[index], drainWait))
		} else if r.failures[index] != nil {
			failed = append(failed, fmt.Errorf("connection %d: %w", index, r.failures[index]))
		}
	}
	return failed
}

// Opens each connection, runs the plan, and returns the result line.
func latency(run *options) (string, []error) {
	connections, err := connectAll(run, run.window)
	if err != nil {
		return "", []error{err}
	}
	defer closeAll(connections)
	span := run.warmUp + run.duration
	end := span.Nanoseconds()
	total := int(int64(run.rate) * end / nanosecondsPerSecond)
	all := make([]*paced, len(connections))
	planned := 0
	for index, c := range connections {
		all[index] = &paced{c: c, window: run.window, plan: newSchedule(run.rate, total, len(connections), index, run.warmUp.Nanoseconds())}
		planned += all[index].plan.planned - all[index].plan.measuredFrom
	}
	start := time.Now()
	clock := func() int64 { return time.Since(start).Nanoseconds() }
	for _, c := range connections {
		c.conn.SetDeadline(start.Add(span + drainWait + closeWait))
	}
	r := startReaders(all, clock, end, passesOf(span+drainWait+closeWait))
	whole, err := sendAll(run.workers, all, clock, end)
	failed := finish(all, r)
	if err != nil {
		failed = append(failed, err)
	}
	if len(failed) > 0 {
		return "", failed
	}
	for index := range r.tallies {
		whole.merge(&r.tallies[index])
	}
	return latencyLine(run, planned, &whole), nil
}

// The side that was the limit of a run, by its two shares.
func limitOf(late, waited float64) string {
	switch {
	case late >= lateShareMax:
		return "tool"
	case waited >= waitedShareMax:
		return "server"
	}
	return "none"
}

func share(part, whole int) float64 {
	if whole == 0 {
		return 0
	}
	return float64(part) / float64(whole)
}

// The result line of a run that planned `planned` measured messages.
func latencyLine(run *options, planned int, t *tally) string {
	late, waited := share(t.late, int(t.own.total)), share(planned-t.free, planned)
	first, counts := t.latency.bins()
	return fmt.Sprintf("latency rate=%d seconds=%.3f planned=%d sent=%d echoed=%d reached=%.1f "+
		"p50_us=%.1f p90_us=%.1f p99_us=%.1f p999_us=%.1f max_us=%.1f own_late_p999_us=%.1f "+
		"late_share=%.4f waited_share=%.4f limit=%s bins_per_decade=%d bins_first=%d bins=%s",
		run.rate, run.duration.Seconds(), planned, t.sent, t.echoed, float64(t.inTime)/run.duration.Seconds(),
		t.latency.percentile(0.5), t.latency.percentile(0.9), t.latency.percentile(0.99), t.latency.percentile(0.999),
		float64(t.latency.max)/nanosecondsPerMicrosecond, t.own.percentile(0.999),
		late, waited, limitOf(late, waited), binsPerDecade, first, joinCounts(counts))
}
