package main

import (
	"bufio"
	"encoding/json"
	"errors"
	"io"
	"log"
	"os"
	"time"

	"golang.org/x/sys/unix"
)

// The control protocol is one JSON object per line in each direction. Requests
// are handled strictly in order.

type request struct {
	Op         string `json:"op"`
	Volume     string `json:"volume,omitempty"`
	FSType     string `json:"fsType,omitempty"`
	ReadOnly   bool   `json:"readOnly,omitempty"`
	Sync       bool   `json:"sync,omitempty"`
	Passphrase string `json:"passphrase,omitempty"`
	Label      string `json:"label,omitempty"`
	UID        int    `json:"uid,omitempty"`
	GID        int    `json:"gid,omitempty"`
	// OwnerUID and OwnerGID are who the Mac's requests act as on filesystems
	// that store Unix owners. Zero means root.
	OwnerUID int `json:"ownerUID,omitempty"`
	OwnerGID int `json:"ownerGID,omitempty"`
	// Time is the Mac's clock in seconds, sent with every ping.
	Time int64 `json:"time,omitempty"`
}

type response struct {
	OK      bool         `json:"ok"`
	Code    string       `json:"code,omitempty"`
	Error   string       `json:"error,omitempty"`
	Volumes []*volume    `json:"volumes,omitempty"`
	Mount   *mounted     `json:"mount,omitempty"`
	Check   *checkResult `json:"check,omitempty"`
}

// codedError carries a stable code the host acts on.
type codedError struct{ code, message string }

func (e *codedError) Error() string { return e.message }

const (
	codePassphraseRequired = "passphrase-required"
	codePassphraseWrong    = "passphrase-wrong"
	codeAmbiguous          = "ambiguous"
	codeUnsupported        = "unsupported"
)

func serveControl(listener *vsockListener) error {
	server := &server{}
	for {
		conn, err := listener.accept()
		if err != nil {
			return err
		}
		done := server.session(conn)
		conn.Close()
		if done {
			return nil
		}
	}
}

type server struct{ current *activeMount }

// session handles one host connection and reports whether to power off.
func (s *server) session(conn *os.File) bool {
	reader := bufio.NewReader(conn)
	for {
		line, err := reader.ReadBytes('\n')
		if err != nil {
			if !errors.Is(err, io.EOF) {
				log.Printf("control: %v", err)
			}
			return false
		}
		var req request
		var resp response
		if err := json.Unmarshal(line, &req); err != nil {
			resp.Error = "malformed request"
		} else {
			resp = s.handle(&req)
		}
		out, err := json.Marshal(resp)
		if err != nil {
			log.Printf("control: %v", err)
			return false
		}
		if _, err := conn.Write(append(out, '\n')); err != nil {
			log.Printf("control: %v", err)
			return false
		}
		if req.Op == "poweroff" && resp.OK {
			// Switching off now could take the answer down with it. The host
			// hangs up once it has read it.
			conn.SetReadDeadline(time.Now().Add(2 * time.Second))
			reader.ReadByte()
			return true
		}
	}
}

func (s *server) handle(req *request) response {
	var resp response
	var err error
	switch req.Op {
	case "ping":
		syncClock(req.Time)
	case "mount":
		if s.current != nil {
			err = errors.New("a volume is already mounted")
			break
		}
		s.current, resp.Volumes, err = mountVolume(req)
		if err == nil {
			resp.Mount = &s.current.info
		}
	case "check":
		if s.current != nil {
			err = errors.New("a volume is mounted")
			break
		}
		resp.Check, resp.Volumes, err = check(req)
	case "format":
		if s.current != nil {
			err = errors.New("a volume is mounted")
			break
		}
		err = format(req)
	case "unmount", "poweroff":
		if s.current != nil {
			if err = s.current.close(); err == nil {
				s.current = nil
			}
		}
	default:
		err = errors.New("unknown operation " + req.Op)
	}
	if err != nil {
		resp.Error = err.Error()
		var coded *codedError
		if errors.As(err, &coded) {
			resp.Code = coded.code
		}
		return resp
	}
	resp.OK = true
	return resp
}

// syncClock follows the Mac's clock, because the guest's stands still while the
// Mac sleeps and file dates would fall behind.
func syncClock(seconds int64) {
	if seconds == 0 {
		return
	}
	if drift := time.Since(time.Unix(seconds, 0)); drift.Abs() < 2*time.Second {
		return
	}
	if err := unix.Settimeofday(&unix.Timeval{Sec: seconds}); err != nil {
		log.Printf("setting the clock: %v", err)
	}
}
