package main

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/url"
	"strings"
	"time"
)

// Radio stations: Icecast / Shoutcast MP3 or AAC streams are put into MPEG-TS natively (audio copied as it is).

func audioCodec(ct string, br *bufio.Reader) string {
	ct = strings.ToLower(strings.TrimSpace(strings.SplitN(ct, ";", 2)[0]))
	switch ct {
	case "audio/mpeg", "audio/mp3", "audio/mpeg3":
		return "mp3"
	case "audio/aac", "audio/aacp", "audio/x-aac", "audio/aac-adts":
		return "aac"
	}
	if strings.HasPrefix(ct, "audio/") || ct == "application/octet-stream" || ct == "" {
		if b, _ := br.Peek(4); len(b) == 4 {
			if b[0] == 'I' && b[1] == 'D' && b[2] == '3' {
				return "mp3"
			}
			if b[0] == 0xFF && b[1]&0xF6 == 0xF0 {
				return "aac"
			}
			if b[0] == 0xFF && b[1]&0xE0 == 0xE0 && b[1]&0x06 != 0 && strings.HasPrefix(ct, "audio/") {
				return "mp3"
			}
		}
	}
	return ""
}

// mpaFrame returns the frame size and samples of an MPEG audio frame header (0 if not a header)
func mpaFrame(b []byte) (size, samples, rate int) {
	if len(b) < 4 || b[0] != 0xFF || b[1]&0xE0 != 0xE0 {
		return 0, 0, 0
	}
	ver, layer := int(b[1]>>3)&3, int(b[1]>>1)&3
	bi, si, pad := int(b[2]>>4), int(b[2]>>2)&3, int(b[2]>>1)&1
	if ver == 1 || layer == 0 || bi == 0 || bi == 15 || si == 3 {
		return 0, 0, 0
	}
	rate = []int{44100, 48000, 32000}[si]
	if ver == 2 {
		rate /= 2
	} else if ver == 0 {
		rate /= 4
	}
	// layer bits: 3 = Layer I, 2 = Layer II, 1 = Layer III
	v1 := ver == 3
	var kbps int
	switch {
	case v1 && layer == 3:
		kbps = []int{0, 32, 64, 96, 128, 160, 192, 224, 256, 288, 320, 352, 384, 416, 448}[bi]
	case v1 && layer == 2:
		kbps = []int{0, 32, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384}[bi]
	case v1:
		kbps = []int{0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320}[bi]
	case layer == 3:
		kbps = []int{0, 32, 48, 56, 64, 80, 96, 112, 128, 144, 160, 176, 192, 224, 256}[bi]
	default:
		kbps = []int{0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160}[bi]
	}
	switch {
	case layer == 3:
		return (12*kbps*1000/rate + pad) * 4, 384, rate
	case layer == 1 && !v1:
		return 72*kbps*1000/rate + pad, 576, rate
	default:
		return 144*kbps*1000/rate + pad, 1152, rate
	}
}

func adtsFrame(b []byte) (size, samples, rate int) {
	if len(b) < 7 || b[0] != 0xFF || b[1]&0xF6 != 0xF0 {
		return 0, 0, 0
	}
	fi := int(b[2]>>2) & 15
	if fi >= len(aacRates) {
		return 0, 0, 0
	}
	size = int(b[3]&3)<<11 | int(b[4])<<3 | int(b[5]>>5)
	if size < 7 {
		return 0, 0, 0
	}
	return size, 1024 * (int(b[6]&3) + 1), aacRates[fi]
}

// pullAudio frames the audio stream and muxes it (PAT/PMT every second so players and the HLS segmenter can join)
func (h *Hub) pullAudio(ctx context.Context, cancel context.CancelFunc, r io.Reader, codec string, onData func()) error {
	stall := h.stallWith(time.Duration(cfg().StallTimeout)*time.Second, 3*time.Second, 8*time.Second)
	timer := time.AfterFunc(stall, cancel)
	defer timer.Stop()
	tr := &mp4Track{kind: "soun", codec: codec, raw: true}
	m := newTSMux([]*mp4Track{tr})
	st := m.streams[0]
	frame := mpaFrame
	if codec == "aac" {
		frame = adtsFrame
	}
	buf := make([]byte, 0, 64<<10)
	tmp := make([]byte, 16<<10)
	pts := int64(90000 * 10)
	first := true
	for {
		n, err := r.Read(tmp)
		if n > 0 {
			timer.Reset(stall)
			buf = append(buf, tmp[:n]...)
			// skip ID3 tags
			if len(buf) >= 10 && buf[0] == 'I' && buf[1] == 'D' && buf[2] == '3' {
				sz := 10 + int(buf[6]&0x7f)<<21 | int(buf[7]&0x7f)<<14 | int(buf[8]&0x7f)<<7 | int(buf[9]&0x7f)
				if len(buf) < sz {
					continue
				}
				buf = buf[sz:]
			}
			var ss []muxSample
			i := 0
			for i+7 <= len(buf) {
				size, samples, rate := frame(buf[i:])
				if size == 0 || rate == 0 {
					i++
					continue
				}
				if i+size > len(buf) {
					break
				}
				// next header must follow (or end of buffer) to accept the frame
				if j := i + size; j+4 <= len(buf) {
					if s2, _, _ := frame(buf[j:]); s2 == 0 {
						i++
						continue
					}
				}
				ss = append(ss, muxSample{st: st, pts: pts, dts: pts, data: append([]byte{}, buf[i:i+size]...)})
				pts += int64(samples) * 90000 / int64(rate)
				i += size
			}
			buf = append(buf[:0], buf[i:]...)
			if len(ss) > 0 {
				m.write(ss)
				out := m.take()
				h.feed(out)
				m.recycle(out)
				if first {
					first = false
					onData()
				}
			}
			if len(buf) > 1<<20 {
				return errors.New("not an audio stream")
			}
		}
		if err != nil {
			if ctx.Err() != nil {
				return errors.New("no data (stalled)")
			}
			if err == io.EOF {
				return nil
			}
			return shortErr(err)
		}
	}
}

// pullICY speaks to Shoutcast v1 servers (status line "ICY 200 OK") over a plain TCP connection
func (h *Hub) pullICY(ctx context.Context, cancel context.CancelFunc, src string, c *Content, onData func()) error {
	u, err := url.Parse(src)
	if err != nil || u.Scheme != "http" {
		return errors.New("unsupported radio address")
	}
	host := u.Host
	if u.Port() == "" {
		host += ":80"
	}
	d := net.Dialer{Timeout: 10 * time.Second}
	conn, err := d.DialContext(ctx, "tcp", host)
	if err != nil {
		return shortErr(err)
	}
	defer conn.Close()
	go func() { <-ctx.Done(); conn.Close() }()
	ua := c.UserAgent
	if ua == "" {
		ua = "NexPanel/" + engineVersion
	}
	fmt.Fprintf(conn, "GET %s HTTP/1.0\r\nHost: %s\r\nUser-Agent: %s\r\nIcy-MetaData: 0\r\nAccept: */*\r\n\r\n", u.RequestURI(), u.Host, ua)
	br := bufio.NewReaderSize(conn, 64<<10)
	status, err := br.ReadString('\n')
	if err != nil {
		return shortErr(err)
	}
	if !strings.Contains(status, " 200") {
		return fmt.Errorf("radio answered %s", strings.TrimSpace(status))
	}
	ct := ""
	for {
		line, err := br.ReadString('\n')
		if err != nil {
			return shortErr(err)
		}
		line = strings.TrimSpace(line)
		if line == "" {
			break
		}
		if k, v, ok := strings.Cut(line, ":"); ok && strings.EqualFold(strings.TrimSpace(k), "content-type") {
			ct = strings.TrimSpace(v)
		}
	}
	codec := audioCodec(ct, br)
	if codec == "" {
		codec = "mp3"
	}
	return h.pullAudio(ctx, cancel, br, codec, onData)
}
