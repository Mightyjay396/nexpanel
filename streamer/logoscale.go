package main

import (
	"math"
	"runtime"
	"sync"
)

// logoScaler: a smaller I420 picture for a channel taller than logo_max_height (CPU), each output pixel a
// triangle-weighted mean of the source pixels it covers (fixed point, both directions apart)
type logoScaler struct {
	sw, sh, dw, dh int
	luma, chroma   scaleAxes
	tmp            []byte
}

type scaleAxes struct {
	sw, sh, dw, dh int
	h, v           scaleTaps
}

type scaleTaps struct {
	n     int
	start []int
	w     []int32 // n per output pixel, sum 1<<14
}

func newScaleTaps(src, dst int) scaleTaps {
	r := max(float64(src)/float64(dst), 1)
	n := min(int(math.Ceil(2*r))+1, src)
	t := scaleTaps{n: n, start: make([]int, dst), w: make([]int32, dst*n)}
	f := make([]float64, n)
	for i := range dst {
		c := (float64(i)+0.5)*float64(src)/float64(dst) - 0.5
		s := min(max(int(math.Floor(c-r))+1, 0), src-n)
		sum := 0.0
		for k := range f {
			f[k] = max(0, 1-math.Abs(float64(s+k)-c)/r)
			sum += f[k]
		}
		ws := t.w[i*n : (i+1)*n]
		total, best := int32(0), 0
		for k := range f {
			ws[k] = int32(f[k]/sum*(1<<14) + 0.5)
			total += ws[k]
			if ws[k] > ws[best] {
				best = k
			}
		}
		ws[best] += 1<<14 - total
		t.start[i] = s
	}
	return t
}

func newScaleAxes(sw, sh, dw, dh int) scaleAxes {
	return scaleAxes{sw: sw, sh: sh, dw: dw, dh: dh, h: newScaleTaps(sw, dw), v: newScaleTaps(sh, dh)}
}

func newLogoScaler(sw, sh, dw, dh int) *logoScaler {
	return &logoScaler{sw: sw, sh: sh, dw: dw, dh: dh, luma: newScaleAxes(sw, sh, dw, dh),
		chroma: newScaleAxes(sw/2, sh/2, dw/2, dh/2), tmp: make([]byte, dw*sh)}
}

// scale: the picture's crop (x0, y0) into dst, I420 of dw x dh
func (s *logoScaler) scale(dst []byte, p *frame, x0, y0 int) {
	ys, cs := s.dw*s.dh, (s.dw/2)*(s.dh/2)
	s.luma.plane(dst[:ys], p.Y, p.StrideY, x0, y0, s.tmp)
	s.chroma.plane(dst[ys:ys+cs], p.Cb, p.StrideC, x0/2, y0/2, s.tmp)
	s.chroma.plane(dst[ys+cs:ys+2*cs], p.Cr, p.StrideC, x0/2, y0/2, s.tmp)
}

func (a *scaleAxes) plane(dst, src []byte, stride, x0, y0 int, tmp []byte) {
	hn, vn := a.h.n, a.v.n
	bands(a.sh, func(y0b, y1b int) {
		for y := y0b; y < y1b; y++ {
			row := src[(y0+y)*stride+x0:]
			out := tmp[y*a.dw : (y+1)*a.dw]
			for x := range out {
				s := row[a.h.start[x] : a.h.start[x]+hn]
				w := a.h.w[x*hn : (x+1)*hn]
				var acc int32
				for k, v := range s {
					acc += int32(v) * w[k]
				}
				out[x] = byte((acc + 1<<13) >> 14)
			}
		}
	})
	bands(a.dh, func(y0b, y1b int) {
		acc := make([]int32, a.dw)
		for y := y0b; y < y1b; y++ {
			clear(acc)
			for k := 0; k < vn; k++ {
				w := a.v.w[y*vn+k]
				row := tmp[(a.v.start[y]+k)*a.dw : (a.v.start[y]+k+1)*a.dw]
				for x, v := range row {
					acc[x] += int32(v) * w
				}
			}
			out := dst[y*a.dw : (y+1)*a.dw]
			for x := range out {
				out[x] = byte((acc[x] + 1<<13) >> 14)
			}
		}
	})
}

// bands: rows 0..n split over the worker's cores
func bands(n int, f func(a, b int)) {
	k := min(runtime.GOMAXPROCS(0), 16, max(n/32, 1))
	if k <= 1 {
		f(0, n)
		return
	}
	var wg sync.WaitGroup
	for i := range k {
		wg.Add(1)
		go func() {
			defer wg.Done()
			f(i*n/k, (i+1)*n/k)
		}()
	}
	wg.Wait()
}
