package main

import (
	"bytes"
	"fmt"
	"os"
	"slices"
	"strconv"
	"strings"
)

// CPU and memory readings from /proc. Process CPU is reported as a
// percentage of one core (200 = two cores busy), machine CPU as a percentage
// of all cores.

// clockTicks is USER_HZ, the unit of /proc CPU times: 100 on every
// mainstream Linux build.
const clockTicks = 100

// processTicks returns a process's user + system CPU time in clock ticks,
// summed over all its threads.
func processTicks(pid int) (uint64, bool) {
	data, err := os.ReadFile("/proc/" + strconv.Itoa(pid) + "/stat")
	if err != nil {
		return 0, false
	}
	// The command name in parentheses may contain spaces; fields start after it.
	end := bytes.LastIndexByte(data, ')')
	if end < 0 {
		return 0, false
	}
	fields := strings.Fields(string(data[end+1:]))
	if len(fields) < 13 {
		return 0, false
	}
	utime, err1 := strconv.ParseUint(fields[11], 10, 64)
	stime, err2 := strconv.ParseUint(fields[12], 10, 64)
	if err1 != nil || err2 != nil {
		return 0, false
	}
	return utime + stime, true
}

// processMemory returns a process's resident set size in bytes and its
// thread count.
func processMemory(pid int) (rss uint64, threads int) {
	data, err := os.ReadFile("/proc/" + strconv.Itoa(pid) + "/status")
	if err != nil {
		return 0, 0
	}
	for line := range strings.Lines(string(data)) {
		name, value, ok := strings.Cut(line, ":")
		if !ok {
			continue
		}
		fields := strings.Fields(value)
		if len(fields) == 0 {
			continue
		}
		switch name {
		case "VmRSS":
			kb, _ := strconv.ParseUint(fields[0], 10, 64)
			rss = kb * 1024
		case "Threads":
			threads, _ = strconv.Atoi(fields[0])
		}
	}
	return rss, threads
}

// allowedCPUs returns the CPUs a process may run on, which are fewer than
// the machine has if it was started with taskset or in a cgroup.
func allowedCPUs(pid int) []int {
	data, err := os.ReadFile("/proc/" + strconv.Itoa(pid) + "/status")
	if err != nil {
		return nil
	}
	for line := range strings.Lines(string(data)) {
		if list, ok := strings.CutPrefix(line, "Cpus_allowed_list:"); ok {
			cpus, _ := parseCPUList(strings.TrimSpace(list))
			return cpus
		}
	}
	return nil
}

// parseCPUList reads a CPU list in the kernel's and taskset's format, such
// as "0,1" or "0-3,8", into sorted CPU numbers. An empty list is nil.
func parseCPUList(list string) ([]int, error) {
	var cpus []int
	if list == "" {
		return nil, nil
	}
	for part := range strings.SplitSeq(list, ",") {
		lo, hi, isRange := strings.Cut(part, "-")
		if !isRange {
			hi = lo
		}
		a, err1 := strconv.Atoi(lo)
		b, err2 := strconv.Atoi(hi)
		if err1 != nil || err2 != nil || a < 0 || b < a || b > 4095 {
			return nil, fmt.Errorf("%q isn't a CPU list like 0,1 or 0-3", list)
		}
		for c := a; c <= b; c++ {
			if !slices.Contains(cpus, c) {
				cpus = append(cpus, c)
			}
		}
	}
	slices.Sort(cpus)
	return cpus, nil
}

// processCPU turns successive tick readings into a CPU percentage.
type processCPU struct {
	pid       int
	lastTicks uint64
	started   bool
}

// sample returns the CPU used since the last call, as a percentage of one
// core over intervalSecs.
func (p *processCPU) sample(intervalSecs float64) float64 {
	ticks, ok := processTicks(p.pid)
	if !ok {
		return 0
	}
	defer func() { p.lastTicks, p.started = ticks, true }()
	if !p.started || ticks < p.lastTicks {
		return 0
	}
	return float64(ticks-p.lastTicks) / clockTicks / intervalSecs * 100
}

// systemCPU tracks whole-machine CPU use and steal time from /proc/stat.
type systemCPU struct {
	total, idle, steal uint64
	started            bool
}

// sample returns machine-wide busy and steal percentages since the last call.
// Steal is time the hypervisor gave this VM's CPUs to someone else: on a
// shared VPS it means a noisy neighbor.
func (s *systemCPU) sample() (busy, steal float64) {
	data, err := os.ReadFile("/proc/stat")
	if err != nil {
		return 0, 0
	}
	line, _, _ := strings.Cut(string(data), "\n")
	fields := strings.Fields(line)
	if len(fields) < 9 || fields[0] != "cpu" {
		return 0, 0
	}
	var v [8]uint64 // user nice system idle iowait irq softirq steal
	var total uint64
	for i := range v {
		v[i], _ = strconv.ParseUint(fields[i+1], 10, 64)
		total += v[i]
	}
	idle := v[3] + v[4]
	stealNow := v[7]

	defer func() { s.total, s.idle, s.steal, s.started = total, idle, stealNow, true }()
	if !s.started || total <= s.total {
		return 0, 0
	}
	dt := float64(total - s.total)
	busy = (dt - float64(idle-s.idle)) / dt * 100
	steal = float64(stealNow-s.steal) / dt * 100
	return busy, steal
}

// oldestProcess returns the lowest pid with a given command name, such as
// the postmaster for "postgres", or 0 if there's none.
func oldestProcess(name string) int {
	entries, err := os.ReadDir("/proc")
	if err != nil {
		return 0
	}
	oldest := 0
	for _, entry := range entries {
		pid, err := strconv.Atoi(entry.Name())
		if err != nil || (oldest != 0 && pid >= oldest) {
			continue
		}
		if comm, err := os.ReadFile("/proc/" + entry.Name() + "/comm"); err == nil && strings.TrimSpace(string(comm)) == name {
			oldest = pid
		}
	}
	return oldest
}

// commandCPU sums the CPU used by every process with a given command name,
// such as all the postgres backends.
type commandCPU struct {
	name  string
	ticks map[int]uint64
}

func (c *commandCPU) sample(intervalSecs float64) float64 {
	entries, err := os.ReadDir("/proc")
	if err != nil {
		return 0
	}
	next := make(map[int]uint64, len(c.ticks))
	var delta uint64
	for _, entry := range entries {
		pid, err := strconv.Atoi(entry.Name())
		if err != nil {
			continue
		}
		comm, err := os.ReadFile("/proc/" + entry.Name() + "/comm")
		if err != nil || strings.TrimSpace(string(comm)) != c.name {
			continue
		}
		ticks, ok := processTicks(pid)
		if !ok {
			continue
		}
		next[pid] = ticks
		// A process missing from the last sample started since then, so all
		// its time falls in this interval.
		if prev, seen := c.ticks[pid]; seen && ticks >= prev {
			delta += ticks - prev
		} else if !seen && c.ticks != nil {
			delta += ticks
		}
	}
	first := c.ticks == nil
	c.ticks = next
	if first {
		return 0
	}
	return float64(delta) / clockTicks / intervalSecs * 100
}
