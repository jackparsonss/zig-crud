package main

import (
	"bufio"
	"context"
	"encoding/base64"
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"os/signal"
	"sync"
	"syscall"
	"time"
)

// Agents run on the benchmark machines, started by the dashboard over ssh.
// They read commands as JSON lines on stdin and write events as JSON lines
// on stdout. When stdin closes (the dashboard quit or ssh dropped) they stop
// whatever they started and exit, so nothing is left running.

type command struct {
	Cmd       string  `json:"cmd"` // start, rate or stop
	Scenario  string  `json:"scenario,omitempty"`
	Conns     int     `json:"conns,omitempty"`
	Rate      float64 `json:"rate"`
	TimeoutMs int     `json:"timeout_ms,omitempty"`
}

type statusEvent struct {
	Type  string `json:"type"` // always "status"
	State string `json:"state"`
	Msg   string `json:"msg,omitempty"`
}

type logEvent struct {
	Type string `json:"type"` // always "log"
	Msg  string `json:"msg"`
}

// emitter writes events to stdout, one JSON object per line.
type emitter struct {
	mu  sync.Mutex
	enc *json.Encoder
}

func newEmitter() *emitter {
	return &emitter{enc: json.NewEncoder(os.Stdout)}
}

func (e *emitter) emit(v any) {
	e.mu.Lock()
	defer e.mu.Unlock()
	_ = e.enc.Encode(v)
}

func (e *emitter) status(state, msg string) {
	e.emit(statusEvent{Type: "status", State: state, Msg: msg})
}

func (e *emitter) log(format string, args ...any) {
	e.emit(logEvent{Type: "log", Msg: fmt.Sprintf(format, args...)})
}

func runAgent(args []string) {
	if len(args) == 0 {
		fatalf("usage: bench agent load|server -spec <base64 JSON>")
	}
	role := args[0]
	flags := flag.NewFlagSet("agent "+role, flag.ExitOnError)
	spec := flags.String("spec", "", "base64url-encoded JSON spec, written by the dashboard")
	flags.Parse(args[1:])

	ctx, cancel := context.WithCancel(context.Background())
	signals := make(chan os.Signal, 1)
	signal.Notify(signals, syscall.SIGINT, syscall.SIGTERM, syscall.SIGHUP)
	go func() {
		<-signals
		cancel()
	}()

	switch role {
	case "load":
		var s agentLoadSpec
		decodeSpec(*spec, &s)
		runLoadAgent(ctx, cancel, s)
	case "server":
		var s agentServerSpec
		decodeSpec(*spec, &s)
		runServerAgent(ctx, cancel, s)
	default:
		fatalf("unknown agent role %q", role)
	}
}

func encodeSpec(v any) string {
	data, err := json.Marshal(v)
	if err != nil {
		panic(err)
	}
	// URL-safe base64 has no characters the remote shell would interpret.
	return base64.RawURLEncoding.EncodeToString(data)
}

func decodeSpec(text string, v any) {
	data, err := base64.RawURLEncoding.DecodeString(text)
	if err == nil {
		err = json.Unmarshal(data, v)
	}
	if err != nil {
		fatalf("invalid -spec: %v", err)
	}
}

// readCommands calls handle for each command on stdin and returns when stdin
// closes.
func readCommands(handle func(command)) {
	scanner := bufio.NewScanner(os.Stdin)
	for scanner.Scan() {
		var c command
		if json.Unmarshal(scanner.Bytes(), &c) == nil {
			handle(c)
		}
	}
}

// everySecond calls f at each wall-clock second boundary, passing the second
// that just ended. Every agent reports on the same boundaries, so samples
// from different machines line up on the dashboard.
func everySecond(ctx context.Context, f func(second int64)) {
	for {
		next := time.Now().Truncate(time.Second).Add(time.Second)
		timer := time.NewTimer(time.Until(next))
		select {
		case <-ctx.Done():
			timer.Stop()
			return
		case <-timer.C:
		}
		f(next.Unix() - 1)
	}
}

func fatalf(format string, args ...any) {
	fmt.Fprintf(os.Stderr, "bench: "+format+"\n", args...)
	os.Exit(1)
}
