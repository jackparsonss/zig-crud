package main

import (
	"bytes"
	"flag"
	"fmt"
	"io"
	"log"
	"os"
	"os/exec"
	"path"
	"path/filepath"
	"strings"
	"sync"
)

// deploy copies the bench binary to every machine in the config and each
// server's binary to its machine, and starts a fresh Postgres on each server
// machine. Run it after `make dist`, and again whenever a binary changes.

// provisionScript runs on each server machine. Postgres uses the host's
// network stack (Docker's port mapping would add a proxy hop to every query)
// and listens only on localhost, so the database isn't open to the internet.
// With db_cpus set, Postgres only runs on those CPUs.
func provisionScript(dbCPUs string) string {
	cpuset := ""
	if dbCPUs != "" {
		cpuset = "--cpuset-cpus=" + shellQuote(dbCPUs) + " "
	}
	return fmt.Sprintf(provisionTemplate, cpuset)
}

const provisionTemplate = `set -eu
if ! command -v docker >/dev/null 2>&1; then
  echo "installing docker"
  curl -fsSL https://get.docker.com | sh >/dev/null
fi
docker rm -f notes-db >/dev/null 2>&1 || true
docker run -d --name notes-db --network host --restart unless-stopped %s\
  -e POSTGRES_PASSWORD=postgres -e POSTGRES_DB=notes \
  postgres:17 -c listen_addresses=127.0.0.1 >/dev/null
for i in $(seq 1 60); do
  if docker exec notes-db pg_isready -h 127.0.0.1 -U postgres -d notes >/dev/null 2>&1; then
    echo "postgres is ready"
    exit 0
  fi
  sleep 1
done
echo "postgres didn't start" >&2
exit 1
`

type copyJob struct{ local, remote string }

type hostPlan struct {
	copies    []copyJob
	provision bool
	dbCPUs    string
}

func runDeploy(args []string) {
	flags := flag.NewFlagSet("deploy", flag.ExitOnError)
	configPath := flags.String("config", "bench/bench.json", "benchmark config")
	benchBin := flags.String("bin", "dist/bench", "the bench binary built for the machines")
	flags.Parse(args)

	cfg, err := loadConfig(*configPath)
	if err != nil {
		log.Fatal(err)
	}
	if _, err := os.Stat(*benchBin); err != nil {
		log.Fatalf("%v (run make dist first)", err)
	}

	plans := map[string]*hostPlan{}
	var order []string
	plan := func(host string) *hostPlan {
		if plans[host] == nil {
			plans[host] = &hostPlan{copies: []copyJob{{*benchBin, cfg.RemoteBin}}}
			order = append(order, host)
		}
		return plans[host]
	}
	for _, t := range cfg.Targets {
		if !isLocal(t.Server.Host) {
			p := plan(t.Server.Host)
			if p.provision && p.dbCPUs != t.Server.DBCPUs {
				log.Fatalf("target %s: %s runs one Postgres, but its targets give it different db_cpus", t.Name, t.Server.Host)
			}
			p.provision = true
			p.dbCPUs = t.Server.DBCPUs
			if t.Server.Binary != "" {
				local := cfg.resolve(t.Server.Binary)
				if _, err := os.Stat(local); err != nil {
					log.Fatalf("target %s: %v (run make dist first)", t.Name, err)
				}
				p.copies = append(p.copies, copyJob{local, path.Join(t.Server.Dir, filepath.Base(local))})
			}
		}
		if !isLocal(t.Load.Host) {
			plan(t.Load.Host)
		}
	}
	if len(order) == 0 {
		log.Print("every host is local: nothing to deploy")
		return
	}

	var wg sync.WaitGroup
	failed := false
	var mu sync.Mutex
	for _, host := range order {
		wg.Go(func() {
			if err := deployHost(cfg, host, plans[host]); err != nil {
				fmt.Printf("%s: FAILED: %v\n", host, err)
				mu.Lock()
				failed = true
				mu.Unlock()
				return
			}
			fmt.Printf("%s: done\n", host)
		})
	}
	wg.Wait()
	if failed {
		os.Exit(1)
	}
}

func deployHost(cfg *Config, host string, p *hostPlan) error {
	out := &prefixWriter{prefix: host + ": ", w: os.Stdout}
	ssh := func(stdin io.Reader, command string) error {
		args := append(cfg.sshOptions(), host, command)
		return run(out, stdin, "ssh", args...)
	}

	var dirs, moves []string
	for _, c := range p.copies {
		dirs = append(dirs, shellQuote(path.Dir(c.remote)))
		// Copy to a temporary name and rename, so a binary that's running
		// can still be replaced.
		moves = append(moves, fmt.Sprintf("mv -f %s %s && chmod +x %s",
			shellQuote(c.remote+".new"), shellQuote(c.remote), shellQuote(c.remote)))
	}
	if err := ssh(nil, "mkdir -p "+strings.Join(dirs, " ")); err != nil {
		return err
	}
	for _, c := range p.copies {
		fmt.Fprintf(out, "copying %s\n", filepath.Base(c.local))
		args := append(append([]string{"-q"}, cfg.sshOptions()...), c.local, host+":"+c.remote+".new")
		if err := run(out, nil, "scp", args...); err != nil {
			return err
		}
	}
	if err := ssh(nil, strings.Join(moves, " && ")); err != nil {
		return err
	}
	if p.provision {
		if p.dbCPUs != "" {
			fmt.Fprintf(out, "starting postgres on CPUs %s\n", p.dbCPUs)
		} else {
			fmt.Fprintln(out, "starting postgres")
		}
		return ssh(strings.NewReader(provisionScript(p.dbCPUs)), "sh -s")
	}
	return nil
}

func run(out io.Writer, stdin io.Reader, name string, args ...string) error {
	cmd := exec.Command(name, args...)
	cmd.Stdin = stdin
	cmd.Stdout = out
	cmd.Stderr = out
	return cmd.Run()
}

func shellQuote(s string) string {
	return "'" + strings.ReplaceAll(s, "'", `'\''`) + "'"
}

// prefixWriter labels each line of a command's output with its host.
type prefixWriter struct {
	prefix string
	w      io.Writer
	mu     sync.Mutex
	buf    []byte
}

func (p *prefixWriter) Write(data []byte) (int, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.buf = append(p.buf, data...)
	for {
		i := bytes.IndexByte(p.buf, '\n')
		if i < 0 {
			break
		}
		fmt.Fprintf(p.w, "%s%s\n", p.prefix, p.buf[:i])
		p.buf = p.buf[i+1:]
	}
	return len(data), nil
}
