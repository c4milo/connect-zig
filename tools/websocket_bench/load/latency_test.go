package main

import (
	"bytes"
	"slices"
	"strings"
	"testing"
	"time"
)

// The plans of `connections` connections that share `total` messages at `rate`.
func plans(rate, total, connections int, warmUp int64) []schedule {
	all := make([]schedule, connections)
	for index := range all {
		all[index] = newSchedule(rate, total, connections, index, warmUp)
	}
	return all
}

func TestPlanSpreadsTheMessagesOverConnections(t *testing.T) {
	// 7 messages a second plans no instant on a whole nanosecond after the first.
	for _, rate := range []int{1000, 7} {
		const total, connections = 25, 3
		var instants []int64
		for _, plan := range plans(rate, total, connections, 0) {
			for k := range plan.planned {
				instants = append(instants, plan.instant(k))
			}
		}
		slices.Sort(instants)
		if len(instants) != total {
			t.Fatalf("the connections plan %d messages at %d a second, not %d", len(instants), rate, total)
		}
		// Message j leaves j/rate seconds after the start.
		for number, instant := range instants {
			if instant != int64(number)*nanosecondsPerSecond/int64(rate) {
				t.Fatalf("message %d at %d a second is planned at %d ns", number, rate, instant)
			}
		}
	}
	// A plan of fewer messages than connections leaves the last ones none.
	if last := newSchedule(1000, 2, 3, 2, 0); last.planned != 0 || last.dueBy(9_000_000_000) != 0 {
		t.Fatal("a connection past the plan's messages plans one")
	}
}

// The instants around each planned instant of `plan`, and some others.
func instantsAround(plan schedule) []int64 {
	nows := []int64{-1, 0, 1, 1 << 40}
	for k := range plan.planned {
		at := plan.instant(k)
		nows = append(nows, at-1, at, at+1)
	}
	return nows
}

// The messages of `plan` whose instant is before `limit`, counted one by one.
func countBefore(plan schedule, limit int64) int {
	count := 0
	for k := range plan.planned {
		if plan.instant(k) < limit {
			count++
		}
	}
	return count
}

func TestDueByCountsEachInstantAtOrBeforeNow(t *testing.T) {
	for _, rate := range []int{1000, 7, 3} {
		for index, plan := range plans(rate, 25, 3, 0) {
			for _, now := range instantsAround(plan) {
				if due, got := countBefore(plan, now+1), plan.dueBy(now); got != due {
					t.Fatalf("at %d ns, at %d a second, connection %d has %d messages due, and dueBy says %d", now, rate, index, due, got)
				}
			}
		}
	}
}

func TestTheWarmUpsMessagesCountInNoResult(t *testing.T) {
	for _, warmUp := range []int64{0, 1, 142_857_142, 142_857_143, 1_000_000_000, 5_000_000_000} {
		for index, plan := range plans(7, 25, 3, warmUp) {
			before := countBefore(plan, warmUp)
			if plan.measuredFrom != before {
				t.Fatalf("with a warm-up of %d ns, connection %d counts from message %d, not %d", warmUp, index, plan.measuredFrom, before)
			}
			if got := plan.measured(0, plan.planned); got != plan.planned-before {
				t.Fatalf("with a warm-up of %d ns, connection %d counts %d messages, not %d", warmUp, index, got, plan.planned-before)
			}
		}
	}
	plan := newSchedule(1000, 100, 1, 0, 3_000_000)
	if plan.measured(1, 5) != 2 || plan.measured(5, 3) != 0 || plan.measured(0, 2) != 0 {
		t.Fatal("measured counts messages of the warm-up")
	}
}

// One connection at 1,000 messages a second with a window of 2, whose frames go to a pipe.
func pacedOnPipe(warmUp int64) (*paced, func() []byte) {
	c, finish := pipeConnection(0)
	frame := appendFrame(nil, opcodeBinary, bodyMessage([]byte("hi")), testKey)
	c.frameLen, c.batch = len(frame), bytes.Repeat(frame, 2)
	return &paced{c: c, window: 2, plan: newSchedule(1000, 100, 1, 0, warmUp)}, finish
}

func TestATurnSendsWhatIsDueAndCountsTheLateAndTheWaited(t *testing.T) {
	p, finish := pacedOnPipe(0)
	var counted tally
	// At its instant, message 0 has space, and is not late.
	if err := p.turn(0, &counted); err != nil || p.next != 1 || counted.free != 1 || counted.late != 0 {
		t.Fatalf("the first turn sent %d messages, %d free and %d late, %v", p.next, counted.free, counted.late, err)
	}
	// At 5.2 ms messages 1 to 5 are due, from 4.2 ms late to 0.2 ms late. The window has space for
	// one, which this turn is the first to find due: it leaves free, and the rest wait.
	if err := p.turn(5_200_000, &counted); err != nil || p.next != 2 || counted.free != 2 || counted.late != 5 {
		t.Fatalf("the second turn sent %d messages, %d free and %d late, %v", p.next, counted.free, counted.late, err)
	}
	// Two echoes give space for two more, which waited.
	p.c.acked.Store(2)
	if err := p.turn(5_200_000, &counted); err != nil || p.next != 4 || counted.free != 2 || counted.sent != 4 || counted.own.total != 6 {
		t.Fatalf("the third turn sent %d messages, %d free, %d counted, %v", p.next, counted.free, counted.own.total, err)
	}
	if p.c.sent.Load() != 4 || len(finish()) != 4*p.c.frameLen {
		t.Fatalf("the turns let %d messages go", p.c.sent.Load())
	}
	// Of 100 planned messages, 2 left free and 5 of 6 found due were late.
	line := latencyLine(&options{rate: 1000, duration: time.Second}, 100, &counted)
	if !strings.Contains(line, " late_share=0.8333 waited_share=0.9800 limit=tool ") {
		t.Fatalf("the turns read as %q", line)
	}
}

func TestAMessageLateFromItsBoundIsLate(t *testing.T) {
	p, finish := pacedOnPipe(0)
	defer finish()
	var counted tally
	// Message 0 is due at 0 ns, and message 1 at 1 ms.
	if err := p.turn(int64(lateFrom)-1, &counted); err != nil || counted.late != 0 {
		t.Fatalf("a message found 1 ns before lateFrom counts %d late, %v", counted.late, err)
	}
	if err := p.turn(1_000_000+int64(lateFrom), &counted); err != nil || counted.late != 1 {
		t.Fatalf("a message found lateFrom late counts %d late, %v", counted.late, err)
	}
}

func TestATurnCountsNoMessageOfTheWarmUp(t *testing.T) {
	p, finish := pacedOnPipe(3_000_000)
	defer finish()
	var counted tally
	steps := []struct {
		now   int64
		acked int64
	}{{0, 0}, {5_200_000, 0}, {5_200_000, 2}}
	for _, step := range steps {
		p.c.acked.Store(step.acked)
		if err := p.turn(step.now, &counted); err != nil {
			t.Fatal(err)
		}
	}
	// Messages 3 to 5 count: 3 left at the third turn, which did not first find it due.
	if p.next != 4 || counted.sent != 1 || counted.free != 0 || counted.late != 3 || counted.own.total != 3 {
		t.Fatalf("the turns sent %d, counted %d sent, %d free, %d late of %d", p.next, counted.sent, counted.free, counted.late, counted.own.total)
	}
}

func TestPaceSendsUntilThePlansTimeEnds(t *testing.T) {
	p, finish := pacedOnPipe(0)
	now := int64(0)
	// Each read of the clock moves it 0.4 ms on.
	clock := func() int64 {
		now += 400_000
		return now
	}
	var counted tally
	if err := pace([]*paced{p}, clock, 3_000_000, &counted); err != nil {
		t.Fatal(err)
	}
	// No echo comes, so the window of 2 holds messages 0 and 1, and the others wait. The last
	// turn ran at 3.2 ms, and found messages 0 to 3 due.
	if p.next != 2 || counted.sent != 2 || p.seen != 4 {
		t.Fatalf("pace sent %d messages and found %d due", p.next, p.seen)
	}
	finish()
}

func TestLimitNamesTheToolFirst(t *testing.T) {
	cases := []struct {
		late, waited float64
		want         string
	}{{0.1, 0.9, "tool"}, {0.1, 0, "tool"}, {0.0999, 0.1, "server"}, {0, 1, "server"}, {0.0999, 0.0999, "none"}, {0, 0, "none"}}
	for _, test := range cases {
		if got := limitOf(test.late, test.waited); got != test.want {
			t.Fatalf("late %v and waited %v name %q, not %q", test.late, test.waited, got, test.want)
		}
	}
}

// The keys of a result line, in order, and the value of each.
func fields(t *testing.T, line string) ([]string, map[string]string) {
	t.Helper()
	parts := strings.Split(line, " ")
	keys, values := []string{parts[0]}, map[string]string{}
	for _, part := range parts[1:] {
		key, value, found := strings.Cut(part, "=")
		if !found {
			t.Fatalf("the field %q of %q holds no =", part, line)
		}
		keys = append(keys, key)
		values[key] = value
	}
	return keys, values
}

func TestTheLatencyLineHoldsEachKeyInItsOrder(t *testing.T) {
	var counted tally
	for value := int64(1); value <= 1000; value++ {
		counted.latency.add(value * 1000)
	}
	counted.sent, counted.echoed, counted.inTime, counted.free = 1000, 1000, 990, 1000
	keys, values := fields(t, latencyLine(&options{rate: 500, duration: 2 * time.Second}, 1000, &counted))
	want := []string{"latency", "rate", "seconds", "planned", "sent", "echoed", "reached", "p50_us", "p90_us", "p99_us", "p999_us",
		"max_us", "own_late_p999_us", "late_share", "waited_share", "limit", "bins_per_decade", "bins_first", "bins"}
	if !slices.Equal(keys, want) {
		t.Fatalf("the latency line's keys are %v", keys)
	}
	if values["rate"] != "500" || values["seconds"] != "2.000" || values["reached"] != "495.0" || values["max_us"] != "1000.0" || values["limit"] != "none" {
		t.Fatalf("the latency line's values are %v", values)
	}
	// 1 µs to 1,000 µs reach from bin 0 to bin 60, whose floor is 1,000 µs: 61 counts.
	if values["bins_first"] != "0" || len(strings.Split(values["bins"], ",")) != 61 {
		t.Fatalf("the bins start at %s and hold %q", values["bins_first"], values["bins"])
	}
}
