package main

import (
	"math/bits"
	"time"
)

// histogram counts latencies in microseconds. Values under 64µs get a bucket
// each; above that every power of two is split into 64 buckets, so any
// percentile is within about 1.5% of the true value.
type histogram struct {
	counts [histBuckets]uint64
	total  uint64
	max    uint64
}

const (
	histSubBits = 6
	histSub     = 1 << histSubBits
	// Enough buckets for 2^40µs (12 days); longer values land in the last one.
	histBuckets = histSub * (40 - histSubBits + 2)
)

func histIndex(v uint64) int {
	if v < histSub {
		return int(v)
	}
	shift := bits.Len64(v) - 1 - histSubBits
	i := histSub*shift + int(v>>shift)
	return min(i, histBuckets-1)
}

// histValue returns the midpoint of bucket i.
func histValue(i int) uint64 {
	if i < histSub {
		return uint64(i)
	}
	shift := i/histSub - 1
	low := uint64(i-histSub*shift) << shift
	return low + (uint64(1)<<shift)/2
}

func (h *histogram) record(d time.Duration) {
	v := uint64(max(d.Microseconds(), 0))
	h.counts[histIndex(v)]++
	h.total++
	h.max = max(h.max, v)
}

func (h *histogram) merge(o *histogram) {
	for i, c := range o.counts {
		h.counts[i] += c
	}
	h.total += o.total
	h.max = max(h.max, o.max)
}

func (h *histogram) reset() {
	*h = histogram{}
}

// percentile returns the p-th percentile (0 < p <= 1) in milliseconds.
func (h *histogram) percentile(p float64) float64 {
	if h.total == 0 {
		return 0
	}
	rank := uint64(p*float64(h.total) + 0.5)
	rank = max(rank, 1)
	var seen uint64
	for i, c := range h.counts {
		seen += c
		if seen >= rank {
			return float64(min(histValue(i), h.max)) / 1000
		}
	}
	return float64(h.max) / 1000
}

func (h *histogram) maxMillis() float64 {
	return float64(h.max) / 1000
}
