package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"net"
	"net/http"
	"net/url"
	"os"
	"runtime"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

// The load agent sends requests to one server at a rate the dashboard sets,
// and reports throughput, latency and errors every second.
//
// It is open-loop: requests are scheduled at the target rate whether or not
// earlier ones have finished, and latency is measured from when a request was
// scheduled, not when a connection was free to send it. A closed-loop tester
// (send, wait, repeat) slows down with the server and hides its queueing
// delay; this one shows it, which is what happens to real users.
//
// A request that can't get a connection within maxQueueWait is dropped and
// counted as an error, as k6's arrival-rate executors do. Past a server's
// capacity, throughput then levels off at what it can serve and the excess
// shows up as errors. Waiting longer in a queue would only send requests whose
// deadline has nearly passed: they'd all time out, and a server still working
// at full speed would look like it had stopped.

type agentLoadSpec struct {
	Name string `json:"name"`
	URL  string `json:"url"`
}

type loadEvent struct {
	Type     string           `json:"type"` // always "load"
	T        int64            `json:"t"`
	Running  bool             `json:"running"`
	Scenario string           `json:"scenario,omitempty"`
	Rate     float64          `json:"rate"`   // scheduled requests per second
	OK       int64            `json:"ok"`     // successful responses this second
	Errors   int64            `json:"errors"` // failed requests this second
	Errs     map[string]int64 `json:"errs,omitempty"`
	P50      float64          `json:"p50"` // latency percentiles of successful requests, in ms
	P90      float64          `json:"p90"`
	P99      float64          `json:"p99"`
	P999     float64          `json:"p999"`
	Max      float64          `json:"max"`
	Inflight int64            `json:"inflight"` // requests waiting on the server
	Queued   int              `json:"queued"`   // scheduled requests waiting for a free connection
	Conns    int              `json:"conns"`
	CPU      float64          `json:"cpu"`     // this agent, % of one core
	SysCPU   float64          `json:"sys_cpu"` // this machine, % of all cores
	Steal    float64          `json:"steal"`
	Cores    int              `json:"cores"`
}

type scenarioRequest struct {
	raw  []byte // the whole HTTP request
	want int    // the status that counts as success
}

type loadAgent struct {
	em       *emitter
	base     string // server URL without a trailing slash
	addr     string // host:port to dial
	requests atomic.Pointer[map[string]scenarioRequest]

	mu  sync.Mutex
	run *loadRun

	self processCPU
	sys  systemCPU
}

func runLoadAgent(ctx context.Context, cancel context.CancelFunc, spec agentLoadSpec) {
	u, err := url.Parse(spec.URL)
	if err != nil || u.Host == "" {
		fatalf("invalid load URL %q", spec.URL)
	}
	addr := u.Host
	if u.Port() == "" {
		addr = net.JoinHostPort(u.Hostname(), "80")
	}
	a := &loadAgent{
		em:   newEmitter(),
		base: strings.TrimRight(spec.URL, "/"),
		addr: addr,
		self: processCPU{pid: os.Getpid()},
	}

	go a.prepare(ctx, u.Host)
	go everySecond(ctx, a.report)
	go func() {
		readCommands(a.handle)
		cancel()
	}()
	<-ctx.Done()
	a.stopRun(false)
}

func (a *loadAgent) handle(c command) {
	switch c.Cmd {
	case "start":
		a.startRun(c)
	case "rate":
		if r := a.current(); r != nil {
			r.setRate(c.Rate)
		}
	case "stop":
		a.stopRun(true)
	}
}

func (a *loadAgent) current() *loadRun {
	a.mu.Lock()
	defer a.mu.Unlock()
	return a.run
}

const (
	benchUser     = "bench"
	benchPassword = "bench-password"
)

// prepare registers a user, logs in and makes sure there are notes to read,
// retrying until the server is up. Then it logs in again every half hour,
// since tokens last an hour.
func (a *loadAgent) prepare(ctx context.Context, host string) {
	client := &http.Client{Timeout: 30 * time.Second}
	var token string
	var noteID int
	var lastErr string
	for {
		var err error
		token, noteID, err = setupServer(client, a.base)
		if err == nil {
			break
		}
		if err.Error() != lastErr {
			a.em.status("waiting", err.Error())
			lastErr = err.Error()
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(time.Second):
		}
	}
	a.requests.Store(buildRequests(host, token, noteID))
	a.em.status("ready", "")

	refresh := time.NewTicker(30 * time.Minute)
	defer refresh.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-refresh.C:
		}
		if token, err := login(client, a.base); err == nil {
			a.requests.Store(buildRequests(host, token, noteID))
		} else {
			a.em.log("logging in again failed: %v", err)
		}
	}
}

// setupServer returns a token and the id of a note to fetch, and tops the
// notes table up to 100 rows so the list scenario always returns a full page.
func setupServer(client *http.Client, base string) (string, int, error) {
	credentials := fmt.Sprintf(`{"username":%q,"password":%q}`, benchUser, benchPassword)
	resp, err := client.Post(base+"/user", "application/json", strings.NewReader(credentials))
	if err != nil {
		return "", 0, fmt.Errorf("waiting for the server: %w", err)
	}
	resp.Body.Close() // 201, or 409 if the user exists

	token, err := login(client, base)
	if err != nil {
		return "", 0, err
	}
	var note struct {
		ID int `json:"id"`
	}
	if err := call(client, "POST", base+"/notes", token, "load test target", 201, &note); err != nil {
		return "", 0, err
	}
	var notes []struct{}
	if err := call(client, "GET", base+"/notes", token, "", 200, &notes); err != nil {
		return "", 0, err
	}
	for range max(100-len(notes), 0) {
		var created struct{}
		if err := call(client, "POST", base+"/notes", token, "load test filler", 201, &created); err != nil {
			return "", 0, err
		}
	}
	return token, note.ID, nil
}

func login(client *http.Client, base string) (string, error) {
	credentials := fmt.Sprintf(`{"username":%q,"password":%q}`, benchUser, benchPassword)
	var out struct {
		Token string `json:"token"`
	}
	if err := call(client, "POST", base+"/login", "", credentials, 200, &out); err != nil {
		return "", err
	}
	return out.Token, nil
}

func call(client *http.Client, method, url, token, body string, want int, out any) error {
	req, err := http.NewRequest(method, url, strings.NewReader(body))
	if err != nil {
		return err
	}
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	resp, err := client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	data, _ := io.ReadAll(resp.Body)
	if resp.StatusCode != want {
		return fmt.Errorf("%s %s: status %d: %s", method, url, resp.StatusCode, data)
	}
	return json.Unmarshal(data, out)
}

func buildRequests(host, token string, noteID int) *map[string]scenarioRequest {
	auth := "Authorization: Bearer " + token + "\r\n"
	get := func(path string) []byte {
		return []byte("GET " + path + " HTTP/1.1\r\nHost: " + host + "\r\n" + auth + "\r\n")
	}
	post := func(path, headers, body string) []byte {
		return []byte("POST " + path + " HTTP/1.1\r\nHost: " + host + "\r\n" + headers +
			"Content-Type: application/json\r\nContent-Length: " + strconv.Itoa(len(body)) + "\r\n\r\n" + body)
	}
	credentials := fmt.Sprintf(`{"username":%q,"password":%q}`, benchUser, benchPassword)
	requests := map[string]scenarioRequest{
		"whoami": {get("/whoami"), 200},
		"get":    {get("/notes/" + strconv.Itoa(noteID)), 200},
		"list":   {get("/notes"), 200},
		"create": {post("/notes", auth, "load test note"), 201},
		"login":  {post("/login", "", credentials), 200},
	}
	return &requests
}

// loadRun is one load test: a scheduler issuing requests at the target rate
// and a fixed set of workers, each with its own keep-alive connection.
type loadRun struct {
	agent    *loadAgent
	scenario string
	conns    int
	timeout  time.Duration
	start    time.Time
	rateBits atomic.Uint64

	// Scheduled send times, as offsets from start.
	tickets chan time.Duration
	done    chan struct{}

	shards   [statShards]statShard
	inflight atomic.Int64
	dropped  atomic.Int64 // scheduled requests the queue had no room for
}

const (
	maxQueueWait = 100 * time.Millisecond
	statShards   = 32
	// Far more than maxQueueWait's worth of requests at any realistic rate.
	ticketQueue = 1 << 18
)

// statShard collects results from a slice of the workers, so they don't all
// contend on one lock.
type statShard struct {
	mu   sync.Mutex
	hist histogram
	ok   int64
	errs map[string]int64
}

func (s *statShard) succeed(latency time.Duration) {
	s.mu.Lock()
	s.hist.record(latency)
	s.ok++
	s.mu.Unlock()
}

func (s *statShard) fail(kind string) {
	s.mu.Lock()
	if s.errs == nil {
		s.errs = map[string]int64{}
	}
	s.errs[kind]++
	s.mu.Unlock()
}

func (a *loadAgent) startRun(c command) {
	if a.requests.Load() == nil {
		a.em.status("waiting", "can't start yet: still setting up the server")
		return
	}
	if !slices.Contains(scenarios, c.Scenario) {
		a.em.log("unknown scenario %q", c.Scenario)
		return
	}
	a.stopRun(false)

	r := &loadRun{
		agent:    a,
		scenario: c.Scenario,
		conns:    max(c.Conns, 1),
		timeout:  time.Duration(max(c.TimeoutMs, 100)) * time.Millisecond,
		start:    time.Now(),
		tickets:  make(chan time.Duration, ticketQueue),
		done:     make(chan struct{}),
	}
	r.setRate(c.Rate)
	for i := range r.conns {
		go r.worker(i)
	}
	go r.schedule()

	a.mu.Lock()
	a.run = r
	a.mu.Unlock()
	a.em.status("running", fmt.Sprintf("%s over %d connections", r.scenario, r.conns))
}

func (a *loadAgent) stopRun(report bool) {
	a.mu.Lock()
	r := a.run
	a.run = nil
	a.mu.Unlock()
	if r != nil {
		close(r.done)
		if report {
			a.em.status("ready", "")
		}
	}
}

func (r *loadRun) setRate(rate float64) {
	r.rateBits.Store(math.Float64bits(max(rate, 0)))
}

func (r *loadRun) rate() float64 {
	return math.Float64frombits(r.rateBits.Load())
}

// schedule issues requests at the target rate, checking every millisecond
// how many are due.
func (r *loadRun) schedule() {
	ticker := time.NewTicker(time.Millisecond)
	defer ticker.Stop()
	last := time.Since(r.start)
	due := 0.0
	for {
		select {
		case <-r.done:
			return
		case <-ticker.C:
		}
		now := time.Since(r.start)
		rate := r.rate()
		due += rate * (now - last).Seconds()
		last = now
		n := int(due)
		if n == 0 {
			continue
		}
		due -= float64(n)
		// Spread the due requests evenly over the time since the last tick,
		// so a late tick still measures latency from when each was due.
		gap := time.Duration(float64(time.Second) / rate)
		for i := range n {
			select {
			case r.tickets <- now - time.Duration(n-1-i)*gap:
			default:
				r.dropped.Add(1)
			}
		}
	}
}

func (r *loadRun) worker(id int) {
	conn := httpConn{addr: r.agent.addr}
	defer conn.close()
	shard := &r.shards[id%statShards]
	for {
		// Check done first: select picks at random when both are ready.
		select {
		case <-r.done:
			return
		default:
		}
		var due time.Duration
		select {
		case <-r.done:
			return
		case due = <-r.tickets:
		}

		if time.Since(r.start)-due > min(maxQueueWait, r.timeout) {
			shard.fail("dropped")
			continue
		}
		req := (*r.agent.requests.Load())[r.scenario]
		r.inflight.Add(1)
		status, err := conn.roundTrip(req.raw, r.start.Add(due+r.timeout))
		r.inflight.Add(-1)
		latency := time.Since(r.start) - due

		switch {
		case err != nil:
			shard.fail(classify(err))
		case status != req.want:
			shard.fail("HTTP " + strconv.Itoa(status))
		default:
			shard.succeed(latency)
		}
	}
}

func classify(err error) string {
	var netErr net.Error
	var connErr *connectError
	switch {
	case errors.As(err, &netErr) && netErr.Timeout():
		return "timeout"
	case errors.Is(err, syscall.ECONNREFUSED):
		return "connection refused"
	case errors.As(err, &connErr):
		return "connect failed"
	case errors.Is(err, syscall.ECONNRESET), errors.Is(err, syscall.EPIPE):
		return "connection reset"
	case errors.Is(err, io.EOF), errors.Is(err, io.ErrUnexpectedEOF):
		return "connection closed"
	case errors.Is(err, errMalformed):
		return "malformed response"
	}
	msg := err.Error()
	if len(msg) > 60 {
		msg = msg[:60]
	}
	return msg
}

func (a *loadAgent) report(second int64) {
	ev := loadEvent{Type: "load", T: second, Cores: runtime.NumCPU()}
	ev.CPU = a.self.sample(1)
	ev.SysCPU, ev.Steal = a.sys.sample()

	if r := a.current(); r != nil {
		ev.Running = true
		ev.Scenario = r.scenario
		ev.Conns = r.conns
		ev.Rate = r.rate()

		var merged histogram
		errs := map[string]int64{}
		for i := range r.shards {
			s := &r.shards[i]
			s.mu.Lock()
			merged.merge(&s.hist)
			s.hist.reset()
			ev.OK += s.ok
			s.ok = 0
			for kind, n := range s.errs {
				errs[kind] += n
			}
			clear(s.errs)
			s.mu.Unlock()
		}
		if n := r.dropped.Swap(0); n > 0 {
			errs["dropped"] += n
		}
		for _, n := range errs {
			ev.Errors += n
		}
		if len(errs) > 0 {
			ev.Errs = errs
		}
		ev.P50 = merged.percentile(0.50)
		ev.P90 = merged.percentile(0.90)
		ev.P99 = merged.percentile(0.99)
		ev.P999 = merged.percentile(0.999)
		ev.Max = merged.maxMillis()
		ev.Inflight = r.inflight.Load()
		ev.Queued = len(r.tickets)
	}
	a.em.emit(ev)
}
