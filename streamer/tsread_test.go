package main

import (
	"bytes"
	"math/rand"
	"testing"
)

// trPkt: one 188-byte packet of pid with continuity counter cc; payload=false: adaptation field only; disc: with the
// discontinuity indicator
func trPkt(pid int, cc int, payload, disc bool, rnd *rand.Rand) []byte {
	p := make([]byte, 188)
	p[0], p[1], p[2] = 0x47, byte(pid>>8)&0x1f, byte(pid)
	afc := byte(1)
	if !payload {
		afc = 2
	} else if disc {
		afc = 3
	}
	p[3] = afc<<4 | byte(cc&15)
	i := 4
	if afc&2 != 0 {
		n := 183
		if payload {
			n = 7
		}
		p[4] = byte(n)
		if disc {
			p[5] = 0x80
		}
		for j := 6; j < 5+n; j++ {
			p[j] = 0xff
		}
		i = 5 + n
	}
	for ; i < 188; i++ {
		p[i] = byte(rnd.Intn(256)) // payload: may hold 0x47 bytes, like real video
	}
	return p
}

// trStream: n packets over 3 PIDs with correct continuity counters
func trStream(n int, seed int64) [][]byte {
	rnd := rand.New(rand.NewSource(seed))
	cc := map[int]int{}
	var out [][]byte
	for i := 0; i < n; i++ {
		pid := []int{0x100, 0x101, 0x100, 0x102}[i%4]
		out = append(out, trPkt(pid, cc[pid], true, false, rnd))
		cc[pid]++
	}
	return out
}

func trJoin(ps [][]byte) []byte { return bytes.Join(ps, nil) }

// feedChunks: b pushed in pieces of random sizes; returns what came out and, per push, whether every whole packet
// received by then was out (nothing held back on a clean stream)
func feedChunks(t *testing.T, r *tsReader, b []byte, seed int64, step int) (out []byte, held int) {
	rnd := rand.New(rand.NewSource(seed))
	in := 0
	for len(b) > 0 {
		n := 1 + rnd.Intn(3000)
		if n > len(b) {
			n = len(b)
		}
		r.push(b[:n], func(p []byte) { out = append(out, p...) })
		in += n
		b = b[n:]
		if want := in / step * 188; step == 192 && in >= 4 {
			want = (in - 4) / step * 188 // M2TS: each packet's 4-byte prefix comes before it
			if r.step != 0 && len(out) < want {
				held++
			}
		} else if r.step != 0 && len(out) < want {
			held++
		}
	}
	return out, held
}

func trAligned(t *testing.T, out []byte) {
	t.Helper()
	if len(out)%188 != 0 {
		t.Fatalf("output not whole packets: %d bytes", len(out))
	}
	for i := 0; i < len(out); i += 188 {
		if out[i] != 0x47 {
			t.Fatalf("packet %d of the output does not start with the sync byte", i/188)
		}
	}
}

func TestTSReaderCleanIsInstantAndUntouched(t *testing.T) {
	for _, seed := range []int64{1, 2, 3} {
		var e tsErrs
		r := newTSReader(&e)
		in := trJoin(trStream(3000, seed))
		out, held := feedChunks(t, r, in, seed, 188)
		if !bytes.Equal(out, in) {
			t.Fatalf("clean stream changed: %d bytes in, %d out", len(in), len(out))
		}
		if held != 0 {
			t.Fatalf("clean stream held back whole packets after %d reads (zapping must stay instant)", held)
		}
		if c := e.counts(); c != [4]int64{} {
			t.Fatalf("errors on a clean stream: %v", c)
		}
	}
}

func TestTSReaderFirstPacketsGoOutAtOnce(t *testing.T) {
	var e tsErrs
	r := newTSReader(&e)
	in := trJoin(trStream(40, 9))
	var out []byte
	r.push(in[:188*10], func(p []byte) { out = append(out, p...) }) // first read of a channel: 10 packets
	if len(out) != 188*10 {
		t.Fatalf("first read: %d of 10 packets out", len(out)/188)
	}
}

func TestTSReader192And204(t *testing.T) {
	ps := trStream(1000, 4)
	for _, st := range []int{192, 204} {
		var b []byte
		for _, p := range ps {
			pre := make([]byte, st-188)
			if st == 192 {
				b = append(b, pre...) // M2TS: 4-byte timestamp first
				b = append(b, p...)
			} else {
				b = append(b, p...) // 204: 16 Reed-Solomon bytes after
				b = append(b, pre...)
			}
		}
		var e tsErrs
		r := newTSReader(&e)
		out, held := feedChunks(t, r, b, 5, st)
		want := trJoin(ps)
		if st == 192 {
			want = want[:len(want)-188] // the last one goes out with the next read (its successor's 4-byte prefix), as before
		}
		if !bytes.Equal(out, want) {
			t.Fatalf("%d-byte packets: %d packets out of %d", st, len(out)/188, len(ps))
		}
		if held != 0 || e.counts() != [4]int64{} {
			t.Fatalf("%d-byte packets: held %d, errors %v", st, held, e.counts())
		}
	}
}

func TestTSReaderDamagedPacketDropped(t *testing.T) {
	ps := trStream(500, 6)
	ps[200] = append([]byte(nil), ps[200]...)
	ps[200][0] = 0x00 // a bad sync byte in the middle of a read
	var e tsErrs
	r := newTSReader(&e)
	out, _ := feedChunks(t, r, trJoin(ps), 7, 188)
	trAligned(t, out)
	want := trJoin(append(append([][]byte{}, ps[:200]...), ps[201:]...))
	if !bytes.Equal(out, want) {
		t.Fatalf("damaged packet: %d packets out, want %d", len(out)/188, len(ps)-1)
	}
	if e.damaged.Load() != 1 || e.resync.Load() != 0 {
		t.Fatalf("counts %v, want 1 damaged", e.counts())
	}
	if e.cc.Load() != 1 {
		t.Fatalf("the dropped packet is a lost packet for its PID: cc %d", e.cc.Load())
	}
}

func TestTSReaderTornStreamRealigned(t *testing.T) {
	ps := trStream(600, 8)
	b := trJoin(ps[:300])
	b = append(b, ps[300][:100]...) // a torn packet: 100 bytes then the next packets
	b = append(b, trJoin(ps[301:])...)
	var e tsErrs
	r := newTSReader(&e)
	var out []byte
	r.push(b, func(p []byte) { out = append(out, p...) }) // all in one read: the old code sent the rest misaligned
	trAligned(t, out)
	want := trJoin(append(append([][]byte{}, ps[:300]...), ps[301:]...))
	if !bytes.Equal(out, want) {
		t.Fatalf("torn stream: %d packets out, want %d", len(out)/188, len(ps)-1)
	}
	if e.resync.Load() != 1 {
		t.Fatalf("counts %v, want 1 realignment", e.counts())
	}
}

func TestTSReaderKeepsBytesBetweenReads(t *testing.T) {
	ps := trStream(400, 10)
	b := trJoin(ps[:200])
	garbage := bytes.Repeat([]byte{0x00}, 150)
	var e tsErrs
	r := newTSReader(&e)
	var out []byte
	emit := func(p []byte) { out = append(out, p...) }
	r.push(append(append(b, garbage...), ps[200][:120]...), emit) // garbage then the start of a good packet
	r.push(append(ps[200][120:], trJoin(ps[201:])...), emit)      // the rest of it next read
	trAligned(t, out)
	if !bytes.Equal(out, trJoin(ps)) {
		t.Fatalf("bytes across reads: %d packets out, want %d (none of the good ones lost)", len(out)/188, len(ps))
	}
}

func TestTSReaderContinuity(t *testing.T) {
	rnd := rand.New(rand.NewSource(11))
	var ps [][]byte
	for i := 0; i < 20; i++ {
		ps = append(ps, trPkt(0x100, i, true, false, rnd))
	}
	k := len(ps)
	ps = append(ps, trPkt(0x100, 19, true, false, rnd))  // duplicate: allowed
	ps = append(ps, trPkt(0x100, 19, false, false, rnd)) // adaptation only: same counter
	ps = append(ps, trPkt(0x100, 5, true, true, rnd))    // discontinuity indicator: a jump allowed
	ps = append(ps, trPkt(0x1fff, 3, true, false, rnd))  // null packets: not checked
	ps = append(ps, trPkt(0x1fff, 9, true, false, rnd))
	ps = append(ps, trPkt(0x100, 6, true, false, rnd))
	var e tsErrs
	r := newTSReader(&e)
	r.push(trJoin(ps), func([]byte) {})
	if c := e.counts(); c != [4]int64{} {
		t.Fatalf("legal counters counted as errors: %v (after %d packets)", c, k)
	}
	lost := []byte{}
	lost = append(lost, trPkt(0x100, 8, true, false, rnd)...) // 7 skipped: a lost packet
	tei := trPkt(0x101, 0, true, false, rnd)
	tei[1] |= 0x80
	r.push(append(lost, tei...), func([]byte) {})
	r.push(trJoin([][]byte{trPkt(0x100, 9, true, false, rnd), trPkt(0x100, 10, true, false, rnd), trPkt(0x100, 11, true, false, rnd)}), func([]byte) {})
	if e.cc.Load() != 1 || e.tei.Load() != 1 {
		t.Fatalf("counts %v, want 1 lost packet and 1 marked damaged", e.counts())
	}
	if s := tsErrText([4]int64{12, 0, 1, 2}); s != "12 lost packets, 1 bad packet dropped, 2 realignments" {
		t.Fatalf("text %q", s)
	}
}

func BenchmarkTSReader(b *testing.B) {
	in := trJoin(trStream(512*8, 12))
	var e tsErrs
	r := newTSReader(&e)
	b.SetBytes(int64(len(in)))
	for i := 0; i < b.N; i++ {
		for j := 0; j < len(in); j += 188 * 512 {
			r.push(in[j:min(len(in), j+188*512)], func([]byte) {})
		}
	}
}

// oldAlign: the alignment copyTS had before tsReader (sync byte checked at the start of each read only), to compare
func oldAlign(chunks [][]byte, emit func([]byte)) {
	var pend []byte
	step := 0
	for _, c := range chunks {
		pend = append(pend, c...)
		if step == 0 {
			if st, i := tsStep(pend); i >= 0 {
				step, pend = st, pend[i:]
			}
		}
		for step > 0 && len(pend) >= step && pend[0] != 0x47 {
			i := indexSyncStep(pend, step)
			if i < 0 {
				pend = pend[:0]
				break
			}
			pend = pend[i:]
		}
		if step == 0 {
			continue
		}
		if full := len(pend) / step * step; full > 0 {
			emit(pend[:full])
			pend = append(pend[:0], pend[full:]...)
		}
	}
}

// randomDamage: a stream of 300 packets damaged from packet 20 on; kind per packet: 0 clean, 1 garbage before it,
// 2 torn, 3 a byte overwritten
func randomDamage(seed int64) (ps [][]byte, b []byte, kind []int) {
	rnd := rand.New(rand.NewSource(seed))
	ps = trStream(300, seed)
	b = trJoin(ps[:20])
	kind = make([]int, len(ps)+2)
	for i := 20; i < len(ps); i++ {
		switch rnd.Intn(12) {
		case 0:
			g := make([]byte, 1+rnd.Intn(400))
			rnd.Read(g)
			for k := range g {
				if g[k] == 0x47 {
					g[k] = 0
				}
			}
			b = append(append(b, g...), ps[i]...)
			kind[i] = 1
		case 1:
			b = append(b, ps[i][:1+rnd.Intn(187)]...)
			kind[i] = 2
		case 2:
			q := append([]byte(nil), ps[i]...)
			q[rnd.Intn(188)] = byte(rnd.Intn(256))
			b = append(b, q...)
			kind[i] = 3
		default:
			b = append(b, ps[i]...)
		}
	}
	return
}

// TestTSReaderRandomDamage: 500 streams damaged at random (garbage, torn packets, bytes overwritten) read in random
// pieces: every packet out aligned, no good packet lost with no damage within 2 packets of it; compared to oldAlign
func TestTSReaderRandomDamage(t *testing.T) {
	var good, lostNew, lostOld, badNew, badOld int
	for seed := int64(0); seed < 500; seed++ {
		ps, b, kind := randomDamage(seed)
		var e tsErrs
		r := newTSReader(&e)
		out, _ := feedChunks(t, r, b, seed, 188)
		trAligned(t, out)
		rr := rand.New(rand.NewSource(seed)) // the same pieces for the old way
		var chunks [][]byte
		for rest := b; len(rest) > 0; {
			n := min(len(rest), 1+rr.Intn(3000))
			chunks, rest = append(chunks, rest[:n]), rest[n:]
		}
		var old []byte
		oldAlign(chunks, func(p []byte) { old = append(old, p...) })
		set := func(o []byte) (map[string]bool, int) {
			m, bad := map[string]bool{}, 0
			for i := 0; i+188 <= len(o); i += 188 {
				m[string(o[i:i+188])] = true
				if o[i] != 0x47 {
					bad++
				}
			}
			return m, bad
		}
		gn, bn := set(out)
		gold, bo := set(old)
		badNew, badOld = badNew+bn, badOld+bo
		for i := 2; i < len(ps)-6; i++ { // the last ones: nothing after them to confirm them (a live stream goes on)
			if kind[i] != 0 {
				continue
			}
			good++
			if !gn[string(ps[i])] {
				lostNew++
				if kind[i-2] == 0 && kind[i-1] == 0 && kind[i+1] == 0 && kind[i+2] == 0 {
					t.Fatalf("seed %d: good packet %d lost with no damage near it", seed, i)
				}
			}
			if !gold[string(ps[i])] {
				lostOld++
			}
		}
	}
	t.Logf("good packets: %d | lost: new %d, old %d | misaligned packets sent: new %d, old %d", good, lostNew, lostOld, badNew, badOld)
	if badNew != 0 || lostNew*4 > lostOld {
		t.Fatalf("new reader not clearly better: lost %d vs %d, misaligned %d", lostNew, lostOld, badNew)
	}
}
