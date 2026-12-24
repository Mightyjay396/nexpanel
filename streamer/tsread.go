package main

import "sync/atomic"

// tsErrs: what a channel's MPEG-TS source got wrong since the channel started (like ffmpeg's continuity and sync
// checks): cc = lost or out-of-order packets, tei = packets the source marked damaged, damaged = packets dropped for a
// bad sync byte between two good ones, resync = alignment lost and found again
type tsErrs struct {
	cc, tei, damaged, resync atomic.Int64
}

func (e *tsErrs) counts() [4]int64 {
	return [4]int64{e.cc.Load(), e.tei.Load(), e.damaged.Load(), e.resync.Load()}
}

// tsReader cuts a source's bytes into whole 188-byte packets (192 M2TS / 204 Reed-Solomon sent on as 188, like ffmpeg
// reads them) and checks the sync byte of every packet like ffmpeg and go-astits: one bad packet between two good ones
// is dropped and the alignment kept, a lost alignment is found again on 3 sync bytes in a row, bytes not checked yet
// wait for the next read. A clean stream waits for nothing: every whole packet read goes out at once (instant zapping).
// One per connection: a new connection's continuity starts afresh.
type tsReader struct {
	step int
	pend []byte
	conv []byte
	cc   [8192]int8 // last continuity counter per PID, -1: none yet
	errs *tsErrs
}

func newTSReader(errs *tsErrs) *tsReader {
	r := &tsReader{errs: errs}
	for i := range r.cc {
		r.cc[i] = -1
	}
	return r
}

// push takes the next bytes read and emits the whole good packets found (slices valid until the next push)
func (r *tsReader) push(b []byte, emit func([]byte)) {
	r.pend = append(r.pend, b...)
	if r.step == 0 {
		st, i := tsStep(r.pend)
		if i < 0 {
			if len(r.pend) > 1<<20 {
				r.pend = append(r.pend[:0], r.pend[len(r.pend)-4096:]...) // no packets in 1 MB: the last bytes kept
			}
			return
		}
		r.step, r.pend = st, r.pend[i:]
	}
	st, p := r.step, r.pend
	run, i := 0, 0 // run: first good packet not emitted yet (188-byte packets go out as slices of p)
	r.conv = r.conv[:0]
	for len(p)-i >= st {
		// a packet is good when the next one (if read already) is in place too: a torn packet starts with a sync
		// byte as well; next out of place but the one after in place: that next one is the damaged one
		if n := len(p) - i; p[i] == 0x47 && (n < 2*st || p[i+st] == 0x47 || n >= 3*st && p[i+2*st] == 0x47) {
			r.check(p[i : i+188])
			if st != 188 {
				r.conv = append(r.conv, p[i:i+188]...)
			}
			i += st
			continue
		}
		if len(p)-i < 3*st {
			break // a damaged packet or a lost alignment: the next read tells
		}
		if st == 188 && i > run {
			emit(p[run:i])
		}
		if p[i] != 0x47 && p[i+st] == 0x47 && p[i+2*st] == 0x47 {
			r.errs.damaged.Add(1) // one damaged packet, the ones around it in place
			i += st
		} else if j := indexSyncStep(p[i:], st); j >= 0 {
			if p[i] == 0x47 && j >= st {
				// a whole packet, then bytes that are no packet: kept (the next sync byte inside it: a torn one)
				r.check(p[i : i+188])
				if st == 188 {
					emit(p[i : i+188])
				} else {
					r.conv = append(r.conv, p[i:i+188]...)
				}
			}
			r.errs.resync.Add(1)
			i += j
		} else if len(p)-i < 32*st {
			break // no alignment in what is read yet: the next read tells (a damaged stream only)
		} else {
			i = len(p) - 2*st // no alignment yet: the last bytes may hold the next sync byte
		}
		run = i
	}
	if st == 188 {
		if i > run {
			emit(p[run:i])
		}
	} else if len(r.conv) > 0 {
		emit(r.conv)
	}
	r.pend = r.pend[:copy(r.pend, p[i:])]
}

// check: the transport error indicator and the continuity counter (+1 per packet with payload, same without; one
// duplicate allowed; not checked across a discontinuity indicator or on the null PID), like ffmpeg's mpegts demuxer
func (r *tsReader) check(p []byte) {
	if p[1]&0x80 != 0 {
		r.errs.tei.Add(1)
		return
	}
	pid := int(p[1]&0x1f)<<8 | int(p[2])
	if pid == 0x1fff {
		return
	}
	afc, cc := p[3]>>4&3, int8(p[3]&15)
	payload := afc&1 != 0
	disc := afc&2 != 0 && p[4] > 0 && p[5]&0x80 != 0
	if last := r.cc[pid]; last >= 0 && !disc {
		want := last
		if payload {
			want = (last + 1) & 15
		}
		if cc != want && !(payload && cc == last) {
			r.errs.cc.Add(1)
		}
	}
	r.cc[pid] = cc
}
