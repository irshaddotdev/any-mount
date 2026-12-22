package main

import (
	"fmt"
	"io"
	"log"
	"net"
	"os"
	"sync"

	"golang.org/x/sys/unix"
)

type vsockListener struct {
	fd   int
	port uint32
}

func listenVsock(port uint32) (*vsockListener, error) {
	fd, err := unix.Socket(unix.AF_VSOCK, unix.SOCK_STREAM|unix.SOCK_CLOEXEC, 0)
	if err != nil {
		return nil, fmt.Errorf("vsock: %w", err)
	}
	if err := unix.Bind(fd, &unix.SockaddrVM{CID: unix.VMADDR_CID_ANY, Port: port}); err != nil {
		unix.Close(fd)
		return nil, fmt.Errorf("vsock bind %d: %w", port, err)
	}
	if err := unix.Listen(fd, 16); err != nil {
		unix.Close(fd)
		return nil, fmt.Errorf("vsock listen %d: %w", port, err)
	}
	return &vsockListener{fd: fd, port: port}, nil
}

// accept returns the connection as a file on the runtime poller, so blocked
// reads do not pin threads.
func (l *vsockListener) accept() (*os.File, error) {
	for {
		fd, _, err := unix.Accept4(l.fd, unix.SOCK_CLOEXEC|unix.SOCK_NONBLOCK)
		if err == unix.EINTR || err == unix.ECONNABORTED {
			continue
		}
		if err != nil {
			return nil, err
		}
		return os.NewFile(uintptr(fd), fmt.Sprintf("vsock:%d", l.port)), nil
	}
}

// relayVsock forwards connections on a vsock port to the same TCP port on the
// guest's loopback interface.
func relayVsock(port uint32) error {
	listener, err := listenVsock(port)
	if err != nil {
		return err
	}
	go func() {
		for {
			conn, err := listener.accept()
			if err != nil {
				log.Printf("relay %d: %v", port, err)
				return
			}
			go relay(conn, port)
		}
	}()
	return nil
}

func relay(host *os.File, port uint32) {
	defer host.Close()
	conn, err := net.Dial("tcp", fmt.Sprintf("127.0.0.1:%d", port))
	if err != nil {
		log.Printf("relay %d: %v", port, err)
		return
	}
	service := conn.(*net.TCPConn)
	defer service.Close()

	var wg sync.WaitGroup
	wg.Add(1)
	go func() {
		defer wg.Done()
		io.CopyBuffer(struct{ io.Writer }{service}, struct{ io.Reader }{host}, make([]byte, 1<<20))
		service.CloseWrite()
	}()
	io.CopyBuffer(struct{ io.Writer }{host}, struct{ io.Reader }{service}, make([]byte, 1<<20))
	// The service is done; unblock the other direction.
	if raw, err := host.SyscallConn(); err == nil {
		raw.Control(func(fd uintptr) { unix.Shutdown(int(fd), unix.SHUT_RDWR) })
	}
	wg.Wait()
}
