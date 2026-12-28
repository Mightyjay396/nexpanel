//go:build !linux

package main

import "net"

func tcpAcked(net.Conn) (int64, bool) { return 0, false }
