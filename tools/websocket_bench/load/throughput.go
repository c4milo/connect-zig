// The closed loop of -mode throughput. Each connection keeps -in-flight messages on their way: it
// writes every message that its window has space for in one write, and then reads echoes. So the
// server reads several messages at once when it is the slower side. The tool counts the echoes
// whose read ends inside -duration, after -warmup. At the end of that time each connection sends
// C at once. The server answers in order, so the echoes on their way still come before its
// goodbye, and the goodbye names each message that the connection sent.
package main

import (
	"fmt"
	"sync"
	"time"
)

// What one connection, or all of them, counted.
type closedCount struct {
	sent, echoed, counted int
}

// Runs the closed loop of one connection from `start`, and then ends its call.
func (c *connection) closedRun(run *options, start time.Time) (closedCount, error) {
	count, err := c.closedLoop(run, start)
	if err == nil {
		err = c.endStream()
	}
	if err == nil {
		err = c.readToClose()
	}
	count.echoed = c.echoed
	return count, err
}

// Sends and reads until the run's time ends.
func (c *connection) closedLoop(run *options, start time.Time) (closedCount, error) {
	warm, end := start.Add(run.warmUp), start.Add(run.warmUp+run.duration)
	var count closedCount
	// Bounded: the run's time ends the loop, and the read deadline ends a read.
	for range passesOf(run.warmUp + run.duration) {
		if !time.Now().Before(end) {
			return count, nil
		}
		if space := run.inFlight - (count.sent - c.echoed); space > 0 {
			if err := c.sendBodies(space); err != nil {
				return count, err
			}
			count.sent += space
		}
		before := c.echoed
		if err := c.receive(); err != nil {
			return count, err
		}
		// An echo counts when its read ended inside the measured time.
		if now := time.Now(); !now.Before(warm) && now.Before(end) {
			count.counted += c.echoed - before
		}
	}
	return count, errPasses
}

// Opens each connection, runs every closed loop at once, and returns the result line.
func throughput(run *options) (string, []error) {
	connections, err := connectAll(run, run.inFlight)
	if err != nil {
		return "", []error{err}
	}
	defer closeAll(connections)
	start := time.Now()
	deadline := start.Add(run.warmUp + run.duration + drainWait + closeWait)
	counts, failures := make([]closedCount, len(connections)), make([]error, len(connections))
	var group sync.WaitGroup
	for index, c := range connections {
		c.conn.SetDeadline(deadline)
		group.Add(1)
		go func() {
			defer group.Done()
			counts[index], failures[index] = c.closedRun(run, start)
		}()
	}
	group.Wait()
	var whole closedCount
	var failed []error
	for index := range connections {
		whole.sent += counts[index].sent
		whole.echoed += counts[index].echoed
		whole.counted += counts[index].counted
		if failures[index] != nil {
			failed = append(failed, fmt.Errorf("connection %d: %w", index, failures[index]))
		}
	}
	if len(failed) > 0 {
		return "", failed
	}
	return throughputLine(run.duration, whole), nil
}

// The result line of a closed loop.
func throughputLine(duration time.Duration, count closedCount) string {
	return fmt.Sprintf("throughput seconds=%.3f sent=%d echoed=%d counted=%d messages_per_second=%.1f",
		duration.Seconds(), count.sent, count.echoed, count.counted, float64(count.counted)/duration.Seconds())
}
