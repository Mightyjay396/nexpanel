package main

import (
	"net"

	"golang.org/x/sys/unix"
)

// tcpAcked: bytes of this socket its other end acknowledged (TCP_INFO), through TLS and other wrappers
func tcpAcked(c net.Conn) (int64, bool) {
	for i := 0; i < 4; i++ {
		switch x := c.(type) {
		case *net.TCPConn:
			raw, err := x.SyscallConn()
			if err != nil {
				return 0, false
			}
			var acked int64
			ok := false
			raw.Control(func(fd uintptr) {
				if ti, err := unix.GetsockoptTCPInfo(int(fd), unix.IPPROTO_TCP, unix.TCP_INFO); err == nil {
					acked, ok = int64(ti.Bytes_acked), true
				}
			})
			return acked, ok
		case interface{ NetConn() net.Conn }:
			c = x.NetConn()
		default:
			return 0, false
		}
	}
	return 0, false
}
