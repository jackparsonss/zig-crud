package main

import (
	"bufio"
	"context"
	"embed"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"io/fs"
	"log"
	"maps"
	"net/http"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"sync"
	"syscall"
	"time"
)

// The dashboard starts an agent per server and per load generator, over ssh
// for remote machines, and relays their events to the browser over
// Server-Sent Events. It also drives the load: every second it works out the
// target rate from the run's ramp and sends it to every load agent at once,
// so all the servers see the same load at the same time.

//go:embed web
var webFiles embed.FS

type event = map[string]any

type hub struct {
	cfg    *Config
	replay bool

	mu       sync.Mutex
	clients  map[chan []byte]struct{}
	hello    []byte
	statuses map[string][]byte // latest status per target/role
	logs     [][]byte          // the last few hundred log lines
	history  [][]byte          // metrics since the current run started
	loadIdle map[string]bool   // load agents that are set up and idle
	agents   []*agentProc
	run      *activeRun
	record   *recorder
}

type agentProc struct {
	target, role string
	cmd          *exec.Cmd
	mu           sync.Mutex
	stdin        io.WriteCloser
	exited       chan struct{}
}

type activeRun struct {
	spec   RunSpec
	start  time.Time // moved forward by however long the run was held
	heldAt time.Time // zero unless held
	manual bool      // the rate was set by hand, overriding the ramp
	rate   float64
	cancel context.CancelFunc
}

func runDashboard(args []string) {
	flags := flag.NewFlagSet("dashboard", flag.ExitOnError)
	configPath := flags.String("config", "bench/local.json", "benchmark config")
	addr := flags.String("addr", "127.0.0.1:9000", "address to serve the dashboard on")
	recordDir := flags.String("record", "runs", `directory to record events in ("" to disable)`)
	replayPath := flags.String("replay", "", "replay a recording instead of running agents")
	speed := flags.Float64("speed", 1, "replay speed")
	autostart := flags.Bool("autostart", false, "start the config's run once every load agent is ready")
	open := flags.Bool("open", false, "open the dashboard in a browser")
	flags.Parse(args)

	h := &hub{
		clients:  map[chan []byte]struct{}{},
		statuses: map[string][]byte{},
		loadIdle: map[string]bool{},
		replay:   *replayPath != "",
	}

	if h.replay {
		go h.playRecording(*replayPath, *speed)
	} else {
		cfg, err := loadConfig(*configPath)
		if err != nil {
			log.Fatal(err)
		}
		h.cfg = cfg
		h.setHello()
		if *recordDir != "" {
			if h.record, err = newRecorder(*recordDir, h.hello); err != nil {
				log.Fatal(err)
			}
			log.Printf("recording to %s", h.record.path)
		}
		h.startAgents()
		if *autostart {
			go h.autostart()
		}
	}

	mux := http.NewServeMux()
	web, _ := fs.Sub(webFiles, "web")
	mux.Handle("GET /", http.FileServerFS(web))
	mux.HandleFunc("GET /events", h.serveEvents)
	mux.HandleFunc("POST /api/start", h.handleStart)
	mux.HandleFunc("POST /api/stop", h.handleStop)
	mux.HandleFunc("POST /api/hold", h.handleHold)
	mux.HandleFunc("POST /api/rate", h.handleRate)
	server := &http.Server{Addr: *addr, Handler: mux}

	go func() {
		signals := make(chan os.Signal, 1)
		signal.Notify(signals, syscall.SIGINT, syscall.SIGTERM)
		<-signals
		log.Print("shutting down")
		h.shutdown()
		os.Exit(0)
	}()

	url := "http://" + *addr
	log.Printf("dashboard on %s", url)
	if *open {
		go openBrowser(url)
	}
	log.Fatal(server.ListenAndServe())
}

func (h *hub) setHello() {
	type target struct {
		Name  string `json:"name"`
		Color string `json:"color"`
	}
	hello := struct {
		Type      string   `json:"type"`
		Title     string   `json:"title"`
		Targets   []target `json:"targets"`
		Run       RunSpec  `json:"run"`
		Scenarios []string `json:"scenarios"`
		Replay    bool     `json:"replay"`
	}{Type: "hello", Title: h.cfg.Title, Run: h.cfg.Run, Scenarios: scenarios}
	// Hosts stay out of the browser, so a screen recording doesn't show IPs.
	for _, t := range h.cfg.Targets {
		hello.Targets = append(hello.Targets, target{t.Name, t.Color})
	}
	h.hello, _ = json.Marshal(hello)
}

func (h *hub) startAgents() {
	for _, t := range h.cfg.Targets {
		h.agents = append(h.agents,
			h.startAgent(t.Name, "server", t.Server.Host, agentServerSpec{t.Server}),
			h.startAgent(t.Name, "load", t.Load.Host, agentLoadSpec{Name: t.Name, URL: t.Load.URL}),
		)
	}
}

func (h *hub) startAgent(target, role, host string, spec any) *agentProc {
	args := []string{"agent", role, "-spec", encodeSpec(spec)}
	var cmd *exec.Cmd
	if isLocal(host) {
		exe, err := os.Executable()
		if err != nil {
			log.Fatal(err)
		}
		cmd = exec.Command(exe, args...)
	} else {
		sshArgs := append(h.cfg.sshOptions(),
			"-o", "ServerAliveInterval=5",
			"-o", "ServerAliveCountMax=3",
			host, h.cfg.RemoteBin,
		)
		cmd = exec.Command("ssh", append(sshArgs, args...)...)
	}

	p := &agentProc{target: target, role: role, cmd: cmd, exited: make(chan struct{})}
	p.stdin, _ = cmd.StdinPipe()
	stdout, _ := cmd.StdoutPipe()
	stderr, _ := cmd.StderrPipe()
	h.publish(event{"type": "status", "target": target, "role": role, "state": "starting"})
	if err := cmd.Start(); err != nil {
		h.publish(event{"type": "status", "target": target, "role": role, "state": "error", "msg": err.Error()})
		close(p.exited)
		return p
	}

	var wg sync.WaitGroup
	wg.Add(2)
	go func() {
		defer wg.Done()
		scanner := bufio.NewScanner(stdout)
		scanner.Buffer(make([]byte, 64<<10), 4<<20)
		for scanner.Scan() {
			var ev event
			if json.Unmarshal(scanner.Bytes(), &ev) != nil {
				continue
			}
			ev["target"] = target
			ev["role"] = role
			h.publish(ev)
		}
	}()
	go func() {
		// ssh's own errors ("Permission denied", "Connection refused") and
		// any agent crash land here.
		defer wg.Done()
		scanner := bufio.NewScanner(stderr)
		for scanner.Scan() {
			h.publish(event{"type": "log", "target": target, "role": role, "msg": scanner.Text()})
		}
	}()
	go func() {
		wg.Wait()
		err := cmd.Wait()
		msg := "agent exited"
		if err != nil {
			msg += ": " + err.Error()
		}
		h.publish(event{"type": "status", "target": target, "role": role, "state": "disconnected", "msg": msg})
		close(p.exited)
	}()
	return p
}

func (p *agentProc) send(c command) {
	data, _ := json.Marshal(c)
	p.mu.Lock()
	defer p.mu.Unlock()
	_, _ = p.stdin.Write(append(data, '\n'))
}

func (h *hub) sendLoads(c command) {
	for _, a := range h.agents {
		if a.role == "load" {
			a.send(c)
		}
	}
}

// publish records an event and sends it to every browser.
func (h *hub) publish(ev event) {
	data, err := json.Marshal(ev)
	if err != nil {
		return
	}
	typ, _ := ev["type"].(string)

	h.mu.Lock()
	defer h.mu.Unlock()
	switch typ {
	case "status":
		key := fmt.Sprint(ev["target"], "/", ev["role"])
		h.statuses[key] = data
		if ev["role"] == "load" {
			h.loadIdle[fmt.Sprint(ev["target"])] = ev["state"] == "ready"
		}
	case "log":
		h.logs = append(h.logs, data)
		if len(h.logs) > 300 {
			h.logs = slices.Delete(h.logs, 0, len(h.logs)-300)
		}
	case "run":
		if ev["state"] == "running" {
			h.history = nil // each run starts with clean charts
		}
		h.history = append(h.history, data)
	default:
		h.history = append(h.history, data)
	}
	if h.record != nil {
		h.record.write(data)
	}
	for client := range h.clients {
		select {
		case client <- data:
		default:
			// Too far behind: drop it. The browser reconnects and gets
			// the history again.
			delete(h.clients, client)
			close(client)
		}
	}
}

func (h *hub) serveEvents(w http.ResponseWriter, r *http.Request) {
	flusher, ok := w.(http.Flusher)
	if !ok {
		http.Error(w, "streaming unsupported", http.StatusInternalServerError)
		return
	}
	w.Header().Set("Content-Type", "text/event-stream")
	w.Header().Set("Cache-Control", "no-cache")

	client := make(chan []byte, 4096)
	h.mu.Lock()
	initial := [][]byte{h.hello}
	for _, key := range slices.Sorted(maps.Keys(h.statuses)) {
		initial = append(initial, h.statuses[key])
	}
	initial = append(initial, h.logs...)
	initial = append(initial, h.history...)
	h.clients[client] = struct{}{}
	h.mu.Unlock()

	defer func() {
		h.mu.Lock()
		if _, ok := h.clients[client]; ok {
			delete(h.clients, client)
			close(client)
		}
		h.mu.Unlock()
	}()

	bw := bufio.NewWriter(w)
	for _, data := range initial {
		if data != nil {
			writeSSE(bw, data)
		}
	}
	bw.Flush()
	flusher.Flush()

	ping := time.NewTicker(15 * time.Second)
	defer ping.Stop()
	for {
		select {
		case <-r.Context().Done():
			return
		case data, ok := <-client:
			if !ok {
				return
			}
			writeSSE(bw, data)
			// Send whatever else is already queued in the same write.
			for len(client) > 0 {
				writeSSE(bw, <-client)
			}
		case <-ping.C:
			bw.WriteString(": ping\n\n")
		}
		if bw.Flush() != nil {
			return
		}
		flusher.Flush()
	}
}

func writeSSE(w *bufio.Writer, data []byte) {
	w.WriteString("data: ")
	w.Write(data)
	w.WriteString("\n\n")
}

// Run control.

func (h *hub) startRun(spec RunSpec) error {
	if err := spec.validate(); err != nil {
		return err
	}
	ctx, cancel := context.WithCancel(context.Background())
	run := &activeRun{spec: spec, start: time.Now(), cancel: cancel}
	run.rate, _ = spec.rateAt(0)

	h.mu.Lock()
	if h.run != nil {
		h.run.cancel()
	}
	h.run = run
	h.mu.Unlock()

	h.publish(event{"type": "run", "state": "running", "spec": spec, "start_ms": run.start.UnixMilli()})
	h.sendLoads(command{Cmd: "start", Scenario: spec.Scenario, Conns: spec.Conns, Rate: run.rate, TimeoutMs: spec.TimeoutMs})
	h.publishControl(run.start.Unix(), run, "ramp", 0)
	go everySecond(ctx, func(ended int64) { h.step(run, ended+1) })
	return nil
}

// step sets the rate for the second that is starting.
func (h *hub) step(run *activeRun, second int64) {
	h.mu.Lock()
	if h.run != run {
		h.mu.Unlock()
		return
	}
	now := time.Now()
	phase := "held"
	elapsed := run.heldAt.Sub(run.start).Seconds()
	done := false
	if run.heldAt.IsZero() {
		elapsed = now.Sub(run.start).Seconds()
		if run.manual {
			phase = "manual"
		} else {
			run.rate, done = run.spec.rateAt(elapsed)
			phase = "ramp"
			if elapsed >= run.spec.RampSecs {
				phase = "hold"
			}
		}
	}
	h.mu.Unlock()

	if done {
		h.stopRun("finished")
		return
	}
	h.sendLoads(command{Cmd: "rate", Rate: run.rate})
	h.publishControl(second, run, phase, elapsed)
}

func (h *hub) publishControl(second int64, run *activeRun, phase string, elapsed float64) {
	h.publish(event{
		"type":    "control",
		"t":       second,
		"rate":    run.rate,
		"phase":   phase,
		"elapsed": elapsed,
		"total":   run.spec.RampSecs + run.spec.HoldSecs,
	})
}

func (h *hub) stopRun(reason string) bool {
	h.mu.Lock()
	run := h.run
	h.run = nil
	h.mu.Unlock()
	if run == nil {
		return false
	}
	run.cancel()
	h.sendLoads(command{Cmd: "stop"})
	h.publish(event{"type": "run", "state": "stopped", "reason": reason})
	return true
}

// toggleHold freezes the ramp at its current rate, or resumes it from where
// it was frozen.
func (h *hub) toggleHold() (held bool, err error) {
	h.mu.Lock()
	defer h.mu.Unlock()
	run := h.run
	if run == nil {
		return false, errors.New("no run in progress")
	}
	if run.heldAt.IsZero() {
		run.heldAt = time.Now()
		return true, nil
	}
	run.start = run.start.Add(time.Since(run.heldAt))
	run.heldAt = time.Time{}
	return false, nil
}

func (h *hub) setRate(rate float64) error {
	if rate < 0 {
		return errors.New("rate can't be negative")
	}
	h.mu.Lock()
	run := h.run
	if run == nil {
		h.mu.Unlock()
		return errors.New("no run in progress")
	}
	run.manual = true
	run.heldAt = time.Time{}
	run.rate = rate
	elapsed := time.Since(run.start).Seconds()
	h.mu.Unlock()

	h.sendLoads(command{Cmd: "rate", Rate: rate})
	h.publishControl(time.Now().Unix(), run, "manual", elapsed)
	return nil
}

func (h *hub) autostart() {
	for {
		time.Sleep(500 * time.Millisecond)
		h.mu.Lock()
		ready := len(h.loadIdle) == len(h.cfg.Targets)
		for _, idle := range h.loadIdle {
			ready = ready && idle
		}
		h.mu.Unlock()
		if ready {
			log.Printf("every load agent is ready: starting %s", h.cfg.Run.Scenario)
			if err := h.startRun(h.cfg.Run); err != nil {
				log.Printf("autostart: %v", err)
			}
			return
		}
	}
}

func (h *hub) handleStart(w http.ResponseWriter, r *http.Request) {
	if h.refuseReplay(w) {
		return
	}
	var spec RunSpec
	if err := json.NewDecoder(r.Body).Decode(&spec); err != nil {
		http.Error(w, err.Error(), http.StatusBadRequest)
		return
	}
	if err := h.startRun(spec); err != nil {
		http.Error(w, err.Error(), http.StatusBadRequest)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

func (h *hub) handleStop(w http.ResponseWriter, r *http.Request) {
	if h.refuseReplay(w) {
		return
	}
	h.stopRun("stopped")
	w.WriteHeader(http.StatusNoContent)
}

func (h *hub) handleHold(w http.ResponseWriter, r *http.Request) {
	if h.refuseReplay(w) {
		return
	}
	held, err := h.toggleHold()
	if err != nil {
		http.Error(w, err.Error(), http.StatusConflict)
		return
	}
	json.NewEncoder(w).Encode(map[string]bool{"held": held})
}

func (h *hub) handleRate(w http.ResponseWriter, r *http.Request) {
	if h.refuseReplay(w) {
		return
	}
	var body struct {
		Rate float64 `json:"rate"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		http.Error(w, err.Error(), http.StatusBadRequest)
		return
	}
	if err := h.setRate(body.Rate); err != nil {
		http.Error(w, err.Error(), http.StatusConflict)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

func (h *hub) refuseReplay(w http.ResponseWriter) bool {
	if h.replay {
		http.Error(w, "replaying a recording", http.StatusConflict)
	}
	return h.replay
}

// shutdown stops the load and closes every agent's stdin, which makes it stop
// its server or load generator and exit.
func (h *hub) shutdown() {
	h.stopRun("dashboard stopped")
	for _, a := range h.agents {
		a.stdin.Close()
	}
	deadline := time.After(5 * time.Second)
	for _, a := range h.agents {
		select {
		case <-a.exited:
		case <-deadline:
			if a.cmd.Process != nil {
				a.cmd.Process.Kill()
			}
		}
	}
	if h.record != nil {
		h.record.close()
	}
}

// Recording and replay.

type recorder struct {
	path  string
	mu    sync.Mutex
	file  *os.File
	w     *bufio.Writer
	start time.Time
}

type recordLine struct {
	At    int64           `json:"at"` // ms since the recording started
	Event json.RawMessage `json:"e"`
}

func newRecorder(dir string, hello []byte) (*recorder, error) {
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return nil, err
	}
	path := filepath.Join(dir, time.Now().Format("2006-01-02T15-04-05")+".jsonl")
	file, err := os.Create(path)
	if err != nil {
		return nil, err
	}
	r := &recorder{path: path, file: file, w: bufio.NewWriter(file), start: time.Now()}
	r.write(hello)
	go func() {
		for range time.Tick(time.Second) {
			r.mu.Lock()
			r.w.Flush()
			r.mu.Unlock()
		}
	}()
	return r, nil
}

func (r *recorder) write(data []byte) {
	line, _ := json.Marshal(recordLine{At: time.Since(r.start).Milliseconds(), Event: data})
	r.mu.Lock()
	r.w.Write(append(line, '\n'))
	r.mu.Unlock()
}

func (r *recorder) close() {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.w.Flush()
	r.file.Close()
}

// playRecording publishes a recorded session's events with their original
// timing, scaled by speed.
func (h *hub) playRecording(path string, speed float64) {
	file, err := os.Open(path)
	if err != nil {
		log.Fatal(err)
	}
	defer file.Close()
	scanner := bufio.NewScanner(file)
	scanner.Buffer(make([]byte, 64<<10), 4<<20)
	start := time.Now()
	for scanner.Scan() {
		var line recordLine
		if json.Unmarshal(scanner.Bytes(), &line) != nil {
			continue
		}
		var ev event
		if json.Unmarshal(line.Event, &ev) != nil {
			continue
		}
		if ev["type"] == "hello" {
			ev["replay"] = true
			h.mu.Lock()
			h.hello, _ = json.Marshal(ev)
			h.mu.Unlock()
			continue
		}
		time.Sleep(time.Until(start.Add(time.Duration(float64(line.At)/speed) * time.Millisecond)))
		h.publish(ev)
	}
	log.Print("replay finished")
}

func openBrowser(url string) {
	name := "xdg-open"
	if runtime.GOOS == "darwin" {
		name = "open"
	}
	if err := exec.Command(name, url).Start(); err != nil {
		log.Printf("open %s in a browser: %v", url, strings.TrimSpace(err.Error()))
	}
}
