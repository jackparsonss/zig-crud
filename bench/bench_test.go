package main

import (
	"bufio"
	"math"
	"slices"
	"strings"
	"testing"
	"time"
)

func TestHistogramPercentiles(t *testing.T) {
	var h histogram
	for i := 1; i <= 1000; i++ {
		h.record(time.Duration(i) * time.Millisecond)
	}
	for _, c := range []struct{ p, want float64 }{{0.5, 500}, {0.9, 900}, {0.99, 990}, {1, 1000}} {
		got := h.percentile(c.p)
		if math.Abs(got-c.want)/c.want > 0.02 {
			t.Errorf("p%v = %v ms, want about %v", c.p*100, got, c.want)
		}
	}
	if h.maxMillis() != 1000 {
		t.Errorf("max = %v, want 1000", h.maxMillis())
	}
}

func TestHistogramBucketsAreContiguous(t *testing.T) {
	prev := -1
	for v := uint64(0); v < 1<<20; v++ {
		i := histIndex(v)
		if i != prev && i != prev+1 {
			t.Fatalf("value %d jumps from bucket %d to %d", v, prev, i)
		}
		if lo := histValue(i); v < 64 && lo != v {
			t.Fatalf("bucket %d holds %d, value is %d", i, v, lo)
		}
		prev = i
	}
}

func TestRateAt(t *testing.T) {
	smooth := RunSpec{StartRate: 0, EndRate: 1000, RampSecs: 100}
	if r, _ := smooth.rateAt(50); r != 500 {
		t.Errorf("smooth ramp at 50s = %v, want 500", r)
	}
	steps := RunSpec{StartRate: 1000, EndRate: 5000, RampSecs: 100, Steps: 5, HoldSecs: 10}
	for _, c := range []struct{ at, want float64 }{{0, 1000}, {19, 1000}, {20, 2000}, {99, 5000}, {105, 5000}} {
		if r, done := steps.rateAt(c.at); r != c.want || done {
			t.Errorf("steps at %vs = %v (done %v), want %v", c.at, r, done, c.want)
		}
	}
	if _, done := steps.rateAt(110); !done {
		t.Error("run should be done after ramp + hold")
	}
}

func TestReadResponse(t *testing.T) {
	cases := []struct {
		raw       string
		status    int
		keepAlive bool
	}{
		{"HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\n{}", 200, true},
		{"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", 404, false},
		{"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n0\r\n\r\n", 200, true},
		{"HTTP/1.0 201 Created\r\nContent-Length: 1\r\n\r\nx", 201, false},
	}
	for _, c := range cases {
		// A second response follows, to check the first was read exactly.
		r := bufio.NewReader(strings.NewReader(c.raw + "HTTP/1.1 204 No Content\r\nContent-Length: 0\r\n\r\n"))
		status, keepAlive, err := readResponse(r)
		if err != nil || status != c.status || keepAlive != c.keepAlive {
			t.Errorf("%q: got %d %v %v", c.raw, status, keepAlive, err)
			continue
		}
		if next, _, err := readResponse(r); err != nil || next != 204 {
			t.Errorf("%q: response not fully consumed: %d %v", c.raw, next, err)
		}
	}
}

func TestParseCPUList(t *testing.T) {
	for _, c := range []struct {
		in   string
		want []int
	}{
		{"", nil},
		{"0,1", []int{0, 1}},
		{"2-3", []int{2, 3}},
		{"3,0-1,1", []int{0, 1, 3}},
	} {
		got, err := parseCPUList(c.in)
		if err != nil || !slices.Equal(got, c.want) {
			t.Errorf("parseCPUList(%q) = %v, %v; want %v", c.in, got, err, c.want)
		}
	}
	for _, bad := range []string{"a", "1-", "3-1", "-1", "0,,1", "0; rm -rf /"} {
		if _, err := parseCPUList(bad); err == nil {
			t.Errorf("parseCPUList(%q) accepted a bad list", bad)
		}
	}
}

func TestCheckCPUs(t *testing.T) {
	ok := []ServerSpec{{}, {CPUs: "0,1"}, {CPUs: "0,1", DBCPUs: "2,3"}, {CPUs: "0-1", DBCPUs: "2-7"}}
	for _, s := range ok {
		if err := s.checkCPUs(); err != nil {
			t.Errorf("%+v: %v", s, err)
		}
	}
	bad := []ServerSpec{{CPUs: "0,1", DBCPUs: "1,2"}, {CPUs: "x"}, {DBCPUs: "2-"}}
	for _, s := range bad {
		if err := s.checkCPUs(); err == nil {
			t.Errorf("%+v: accepted", s)
		}
	}
}

func TestProvisionScriptPinsPostgres(t *testing.T) {
	if s := provisionScript(""); strings.Contains(s, "cpuset") || !strings.Contains(s, "--restart unless-stopped \\\n") {
		t.Errorf("unpinned script:\n%s", s)
	}
	if s := provisionScript("2,3"); !strings.Contains(s, "--restart unless-stopped --cpuset-cpus='2,3' \\\n") {
		t.Errorf("pinned script:\n%s", s)
	}
}
