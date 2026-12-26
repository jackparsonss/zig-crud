package main

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"slices"
)

// Config describes the machines in a benchmark: for each server under test,
// where it runs and where its load generator runs. See bench.example.json.
type Config struct {
	Title string `json:"title"`
	// RemoteBin is where deploy puts the bench binary on each machine,
	// relative to the ssh user's home directory.
	RemoteBin string `json:"remote_bin"`
	// SSHArgs are extra options for every ssh and scp call, for example
	// ["-i", "~/.ssh/bench"] or ["-F", "bench/ssh_config"].
	SSHArgs []string `json:"ssh_args,omitempty"`
	Targets []Target `json:"targets"`
	// Run fills in the dashboard's controls, and is what -autostart runs.
	Run RunSpec `json:"run"`

	dir string // the config file's directory
}

type Target struct {
	Name   string     `json:"name"`
	Color  string     `json:"color,omitempty"`
	Server ServerSpec `json:"server"`
	Load   LoadSpec   `json:"load"`
}

// ServerSpec says how to start one server under test.
type ServerSpec struct {
	// Host is an ssh destination such as root@203.0.113.10, or "local".
	Host string `json:"host"`
	// Binary is a local file that deploy copies into Dir.
	Binary string `json:"binary,omitempty"`
	// Dir is where the server runs: relative to the ssh user's home on a
	// remote host, or to the config file locally.
	Dir     string            `json:"dir"`
	Command string            `json:"command"`
	Env     map[string]string `json:"env,omitempty"`
	// Setup runs before the server starts, for example to empty the database.
	Setup string `json:"setup,omitempty"`
	// CPUs pins the server to these CPUs, as a list like "0,1" or "0-3", and
	// DBCPUs pins its Postgres to others, so neither takes CPU time from the
	// other and the race measures the server alone. Empty: they share the
	// whole machine. deploy applies DBCPUs when it starts Postgres.
	CPUs   string `json:"cpus,omitempty"`
	DBCPUs string `json:"db_cpus,omitempty"`
}

func (s ServerSpec) checkCPUs() error {
	cpus, err := parseCPUList(s.CPUs)
	if err != nil {
		return fmt.Errorf("cpus: %w", err)
	}
	dbCPUs, err := parseCPUList(s.DBCPUs)
	if err != nil {
		return fmt.Errorf("db_cpus: %w", err)
	}
	for _, c := range cpus {
		if slices.Contains(dbCPUs, c) {
			return fmt.Errorf("cpus %q and db_cpus %q share CPU %d", s.CPUs, s.DBCPUs, c)
		}
	}
	return nil
}

// LoadSpec says where the load generator for a server runs and the URL it
// uses to reach the server, typically over the provider's private network.
type LoadSpec struct {
	Host string `json:"host"`
	URL  string `json:"url"`
}

// RunSpec is one load test: a scenario and a rate that ramps from StartRate
// to EndRate over RampSecs, in Steps equal steps (0 for a smooth ramp), then
// holds for HoldSecs (0 holds until stopped).
type RunSpec struct {
	Scenario  string  `json:"scenario"`
	Conns     int     `json:"conns"`
	StartRate float64 `json:"start_rate"`
	EndRate   float64 `json:"end_rate"`
	RampSecs  float64 `json:"ramp_s"`
	Steps     int     `json:"steps"`
	HoldSecs  float64 `json:"hold_s"`
	TimeoutMs int     `json:"timeout_ms"`
}

var scenarios = []string{"whoami", "get", "list", "create", "login"}

// Brand-leaning colors for the servers, checked as a set for colorblind
// separation on the dashboard's dark background. zig-epoll is the second Zig
// server; violet keeps it apart from all three.
var defaultColors = map[string]string{
	"zig":       "#D48A0A",
	"zig-epoll": "#8B7CF6",
	"go":        "#00ADD8",
	"rust":      "#E5556F",
}

// Colors for other target names, in a fixed order.
var fallbackColors = []string{"#338ced", "#00a888", "#9887ef", "#0aac23", "#e76624"}

func loadConfig(path string) (*Config, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	cfg := &Config{}
	if err := json.Unmarshal(data, cfg); err != nil {
		return nil, fmt.Errorf("%s: %w", path, err)
	}
	abs, err := filepath.Abs(path)
	if err != nil {
		return nil, err
	}
	cfg.dir = filepath.Dir(abs)

	if cfg.Title == "" {
		cfg.Title = "Zig vs Go vs Rust"
	}
	if cfg.RemoteBin == "" {
		cfg.RemoteBin = "bench/bench"
	}
	if len(cfg.Targets) == 0 {
		return nil, fmt.Errorf("%s: no targets", path)
	}
	seen := map[string]bool{}
	for i := range cfg.Targets {
		t := &cfg.Targets[i]
		if t.Name == "" || seen[t.Name] {
			return nil, fmt.Errorf("%s: target %d needs a unique name", path, i+1)
		}
		seen[t.Name] = true
		if t.Server.Host == "" || t.Server.Command == "" || t.Load.Host == "" || t.Load.URL == "" {
			return nil, fmt.Errorf("%s: target %q needs server.host, server.command, load.host and load.url", path, t.Name)
		}
		if err := t.Server.checkCPUs(); err != nil {
			return nil, fmt.Errorf("%s: target %q: %w", path, t.Name, err)
		}
		if t.Color == "" {
			t.Color = defaultColors[t.Name]
		}
		if t.Color == "" {
			t.Color = fallbackColors[i%len(fallbackColors)]
		}
		if t.Server.Dir == "" {
			t.Server.Dir = "bench"
			if isLocal(t.Server.Host) {
				t.Server.Dir = "."
			}
		}
		if isLocal(t.Server.Host) {
			t.Server.Dir = cfg.resolve(t.Server.Dir)
		}
	}
	cfg.Run = cfg.Run.withDefaults()
	return cfg, nil
}

func (r RunSpec) withDefaults() RunSpec {
	if r.Scenario == "" {
		r.Scenario = "get"
	}
	if r.Conns <= 0 {
		r.Conns = 256
	}
	if r.EndRate <= 0 {
		r.EndRate = 20000
	}
	if r.RampSecs <= 0 {
		r.RampSecs = 300
	}
	if r.TimeoutMs <= 0 {
		r.TimeoutMs = 5000
	}
	return r
}

func (r RunSpec) validate() error {
	known := false
	for _, s := range scenarios {
		known = known || s == r.Scenario
	}
	switch {
	case !known:
		return fmt.Errorf("unknown scenario %q", r.Scenario)
	case r.Conns < 1 || r.Conns > 20000:
		return fmt.Errorf("connections must be between 1 and 20000")
	case r.StartRate < 0 || r.EndRate < 0:
		return fmt.Errorf("rates can't be negative")
	case r.RampSecs < 0 || r.HoldSecs < 0 || r.Steps < 0:
		return fmt.Errorf("durations and steps can't be negative")
	}
	return nil
}

// rateAt returns the target rate elapsed seconds into the run, and whether
// the run is over.
func (r RunSpec) rateAt(elapsed float64) (rate float64, done bool) {
	if r.HoldSecs > 0 && elapsed >= r.RampSecs+r.HoldSecs {
		return r.EndRate, true
	}
	if r.RampSecs <= 0 || elapsed >= r.RampSecs {
		return r.EndRate, false
	}
	progress := elapsed / r.RampSecs
	if r.Steps >= 2 {
		// A staircase: Steps levels from StartRate to EndRate, equally long.
		step := min(int(progress*float64(r.Steps)), r.Steps-1)
		progress = float64(step) / float64(r.Steps-1)
	}
	return r.StartRate + (r.EndRate-r.StartRate)*progress, false
}

// sshOptions are the options for every ssh and scp call. A new machine's
// host key is accepted on first use, so a freshly rented server works without
// a manual ssh first; a changed key is still refused.
func (c *Config) sshOptions() []string {
	opts := []string{"-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=accept-new"}
	return append(opts, c.SSHArgs...)
}

func (c *Config) resolve(path string) string {
	if filepath.IsAbs(path) {
		return path
	}
	return filepath.Join(c.dir, path)
}

func isLocal(host string) bool {
	return host == "local" || host == "localhost"
}
