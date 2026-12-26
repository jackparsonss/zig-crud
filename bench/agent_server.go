package main

import (
	"bufio"
	"context"
	"io"
	"maps"
	"os"
	"os/exec"
	"runtime"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"time"
)

// The server agent starts the server under test and reports its CPU and
// memory every second, along with Postgres's CPU and the machine's. With
// cpus and db_cpus set, the server runs on its own CPUs and Postgres on
// others, and each one's CPU is reported as a share of its own CPUs.

type agentServerSpec struct {
	ServerSpec
}

type serverEvent struct {
	Type    string  `json:"type"` // always "server"
	T       int64   `json:"t"`
	Alive   bool    `json:"alive"`
	CPU     float64 `json:"cpu"`      // the server process, % of one core
	RSSMB   float64 `json:"rss_mb"`   // resident memory
	Threads int     `json:"threads"`  // OS threads
	PGCPU   float64 `json:"pg_cpu"`   // every postgres process, % of one core
	SysCPU  float64 `json:"sys_cpu"`  // the whole machine, % of all cores
	Steal   float64 `json:"steal"`    // % of CPU time taken by the hypervisor
	Cores   int     `json:"cores"`    // CPUs the server may run on
	DBCores int     `json:"db_cores"` // CPUs Postgres may run on
}

func runServerAgent(ctx context.Context, cancel context.CancelFunc, spec agentServerSpec) {
	em := newEmitter()
	go func() {
		readCommands(func(command) {})
		cancel()
	}()

	if spec.Setup != "" {
		em.status("setup", spec.Setup)
		setup := exec.CommandContext(ctx, "sh", "-c", spec.Setup)
		setup.Dir = spec.Dir
		out, err := setup.CombinedOutput()
		for line := range strings.Lines(string(out)) {
			em.log("setup: %s", strings.TrimRight(line, "\n"))
		}
		if err != nil {
			em.log("setup failed: %v", err)
		}
	}

	dbCPUs, _ := parseCPUList(spec.DBCPUs) // checked when the config loaded
	if dbCPUs != nil {
		checkDBPinning(em, dbCPUs)
	}

	// Raise the open-file limit to the hard limit for the server, so a
	// thousand connections don't run it out of file descriptors. Go raises
	// its own limit at startup, but Zig and Rust don't. taskset execs the
	// server, so it keeps the shell's pid. Go and tokio size their thread
	// pools from the CPUs they're allowed, so both follow the pinning.
	command := spec.Command
	if spec.CPUs != "" {
		command = "taskset -c " + shellQuote(spec.CPUs) + " " + command
	}
	cmd := exec.Command("sh", "-c", "ulimit -n $(ulimit -Hn) 2>/dev/null; exec "+command)
	cmd.Dir = spec.Dir
	cmd.Env = os.Environ()
	for _, name := range slices.Sorted(maps.Keys(spec.Env)) {
		cmd.Env = append(cmd.Env, name+"="+spec.Env[name])
	}
	stdout, _ := cmd.StdoutPipe()
	stderr, _ := cmd.StderrPipe()
	if err := cmd.Start(); err != nil {
		em.status("error", "failed to start the server: "+err.Error())
		<-ctx.Done()
		return
	}
	logs := newLogLimiter(em)
	go logs.forward(stdout)
	go logs.forward(stderr)
	em.status("running", command)

	exited := make(chan struct{})
	go func() {
		err := cmd.Wait()
		msg := "server exited"
		if err != nil {
			msg += ": " + err.Error()
		}
		em.status("exited", msg)
		close(exited)
	}()

	pid := cmd.Process.Pid
	proc := processCPU{pid: pid}
	pg := commandCPU{name: "postgres"}
	var sys systemCPU
	go everySecond(ctx, func(second int64) {
		alive := true
		select {
		case <-exited:
			alive = false
		default:
		}
		ev := serverEvent{Type: "server", T: second, Alive: alive, Cores: runtime.NumCPU(), DBCores: runtime.NumCPU()}
		if len(dbCPUs) > 0 {
			ev.DBCores = len(dbCPUs)
		}
		if alive {
			if cpus := allowedCPUs(pid); len(cpus) > 0 {
				ev.Cores = len(cpus)
			}
			ev.CPU = proc.sample(1)
			rss, threads := processMemory(pid)
			ev.RSSMB = float64(rss) / (1 << 20)
			ev.Threads = threads
		}
		ev.PGCPU = pg.sample(1)
		ev.SysCPU, ev.Steal = sys.sample()
		em.emit(ev)
	})

	<-ctx.Done()
	_ = cmd.Process.Signal(syscall.SIGTERM)
	select {
	case <-exited:
	case <-time.After(3 * time.Second):
		_ = cmd.Process.Kill()
		<-exited
	}
}

// checkDBPinning warns when Postgres isn't on the CPUs the config gives it,
// for example when db_cpus changed without a new deploy. The server and
// Postgres would then share CPUs, which the race is set up to prevent.
func checkDBPinning(em *emitter, want []int) {
	pid := oldestProcess("postgres")
	if pid == 0 {
		em.log("WARNING: no Postgres is running to check it's on CPUs %s; run make deploy", formatCPUList(want))
		return
	}
	if got := allowedCPUs(pid); !slices.Equal(got, want) {
		em.log("WARNING: Postgres runs on CPUs %s, not db_cpus %s; run make deploy again so they don't share CPUs with the server",
			formatCPUList(got), formatCPUList(want))
	}
}

func formatCPUList(cpus []int) string {
	parts := make([]string, len(cpus))
	for i, c := range cpus {
		parts[i] = strconv.Itoa(c)
	}
	return strings.Join(parts, ",")
}

// logLimiter forwards the server's output as log events, at most a few dozen
// lines a second so a server logging every request can't flood the dashboard.
type logLimiter struct {
	em     *emitter
	tokens chan struct{}
}

func newLogLimiter(em *emitter) *logLimiter {
	l := &logLimiter{em: em, tokens: make(chan struct{}, 40)}
	go func() {
		for range time.Tick(25 * time.Millisecond) {
			select {
			case l.tokens <- struct{}{}:
			default:
			}
		}
	}()
	return l
}

func (l *logLimiter) forward(r io.Reader) {
	scanner := bufio.NewScanner(r)
	scanner.Buffer(make([]byte, 64<<10), 1<<20)
	for scanner.Scan() {
		select {
		case <-l.tokens:
			l.em.log("%s", scanner.Text())
		default: // over the limit: drop the line
		}
	}
}
