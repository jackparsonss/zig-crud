// Command bench runs the cross-language benchmark. The dashboard runs on your
// machine; agents on the benchmark machines start the servers, generate load
// and report back over ssh.
//
//	bench dashboard -config bench/bench.json -open   start everything, serve the dashboard
//	bench deploy -config bench/bench.json            copy binaries out, start Postgres
//	bench agent load|server -spec ...                started by the dashboard
package main

import (
	"fmt"
	"os"
)

func main() {
	if len(os.Args) < 2 {
		usage()
	}
	switch os.Args[1] {
	case "dashboard":
		runDashboard(os.Args[2:])
	case "deploy":
		runDeploy(os.Args[2:])
	case "agent":
		runAgent(os.Args[2:])
	default:
		usage()
	}
}

func usage() {
	fmt.Fprint(os.Stderr, `usage:
  bench dashboard [-config file] [-addr host:port] [-autostart] [-open] [-record dir]
  bench dashboard -replay runs/<file>.jsonl [-speed 2]
  bench deploy [-config file] [-bin dist/bench]
  bench agent load|server -spec <base64>   (started by the dashboard)
`)
	os.Exit(2)
}
