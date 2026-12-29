package main

import (
	"fmt"
	"log"
	"net"
	"os"
	"os/exec"
	"strconv"
	"strings"
	"time"

	"golang.org/x/sys/unix"
)

// nfsServer is the kernel's NFSv3 server plus the user-space daemons it needs,
// all listening on loopback only.
type nfsServer struct {
	daemons []*exec.Cmd
	flusher chan struct{} // closed to stop the flusher
}

type nfsOptions struct {
	readOnly bool
	// sync makes every change durable before it is acknowledged. That costs a
	// disk flush per file, which makes copying many files over 20 times slower.
	sync     bool
	uid, gid int
	// single handles one request at a time. With FUSE, several reads of one file
	// at once make the kernel's server put the Mac off, again and again.
	single bool
}

func startNFS(options nfsOptions) (_ *nfsServer, err error) {
	s := &nfsServer{}
	defer func() {
		if err != nil {
			s.stop()
		}
	}()
	if err := modprobe("nfsd"); err != nil {
		return nil, err
	}
	if err := unix.Mount("nfsd", "/proc/fs/nfsd", "nfsd", 0, ""); err != nil && err != unix.EBUSY {
		return nil, fmt.Errorf("mounting nfsd control files: %w", err)
	}
	access := "rw"
	if options.readOnly {
		access = "ro"
	}
	durability := "async"
	if options.sync {
		durability = "sync"
	}
	// Every request acts as one user. macOS user IDs mean nothing on this disk.
	export := fmt.Sprintf("%s 127.0.0.1(%s,%s,no_subtree_check,insecure,all_squash,anonuid=%d,anongid=%d,fsid=1)\n",
		mountPoint, access, durability, options.uid, options.gid)
	if err := os.WriteFile("/etc/exports", []byte(export), 0o644); err != nil {
		return nil, err
	}
	for _, name := range []string{"etab", "rmtab"} {
		if err := os.WriteFile("/var/lib/nfs/"+name, nil, 0o644); err != nil {
			return nil, err
		}
	}
	// The kernel waits a full second for this NFSv4 helper when it is missing,
	// even though only NFSv3 is served.
	const pipes = "/var/lib/nfs/rpc_pipefs"
	if err := unix.Mount("rpc_pipefs", pipes, "rpc_pipefs", 0, ""); err != nil && err != unix.EBUSY {
		return nil, fmt.Errorf("mounting %s: %w", pipes, err)
	}
	cld := exec.Command("nfsdcld", "-F") // no output: it complains endlessly once nfsd stops
	if err := cld.Start(); err != nil {
		return nil, err
	}
	s.daemons = append(s.daemons, cld)
	if err := s.daemon("rpcbind", "-f", "-w", "-h", "127.0.0.1"); err != nil {
		return nil, err
	}
	if err := waitForPort(111); err != nil {
		return nil, err
	}
	if err := command("exportfs", "-ra"); err != nil {
		return nil, err
	}
	if err := os.WriteFile("/proc/fs/nfsd/max_block_size", []byte("1048576\n"), 0); err != nil {
		return nil, fmt.Errorf("setting the NFS block size: %w", err)
	}
	threads := "8"
	if options.single {
		threads = "1"
	}
	if err := command("rpc.nfsd", "-V", "3", "-N", "4", "-H", "127.0.0.1", threads); err != nil {
		return nil, err
	}
	if err := s.daemon("rpc.mountd", "-F", "-V", "3", "-N", "4", "-p", strconv.Itoa(mountPort)); err != nil {
		return nil, err
	}
	for _, port := range []int{nfsPort, mountPort} {
		if err := waitForPort(port); err != nil {
			return nil, err
		}
	}
	if !options.readOnly && !options.sync {
		s.flusher = make(chan struct{})
		go flushChanges(s.flusher)
	}
	return s, nil
}

// flushInterval bounds how much is lost if the disk is pulled out.
const flushInterval = 2 * time.Second

// flushChanges writes the volume out soon after anything changes on it. It
// leaves an idle disk alone, so that it can spin down.
func flushChanges(stop <-chan struct{}) {
	root, err := os.Open(mountPoint)
	if err != nil {
		log.Printf("flusher: %v", err)
		return
	}
	defer root.Close()
	var flushed uint64
	for {
		select {
		case <-stop:
			return
		case <-time.After(flushInterval):
		}
		raw, err := os.ReadFile("/proc/net/rpc/nfsd")
		if err != nil {
			log.Printf("flusher: %v", err)
			return
		}
		if changes := countChanges(string(raw)); changes != flushed {
			if err := unix.Syncfs(int(root.Fd())); err != nil {
				log.Printf("flusher: %v", err)
			}
			flushed = changes
		}
	}
}

// countChanges totals the NFSv3 calls that alter a volume, from nfsd's
// statistics: "proc3 22" and then one counter per procedure.
func countChanges(stats string) uint64 {
	var total uint64
	for _, line := range strings.Split(stats, "\n") {
		fields := strings.Fields(line)
		if len(fields) < 2 || fields[0] != "proc3" {
			continue
		}
		counters := fields[2:]
		// SETATTR, then WRITE to LINK.
		for _, procedure := range []int{2, 7, 8, 9, 10, 11, 12, 13, 14, 15} {
			if procedure < len(counters) {
				n, _ := strconv.ParseUint(counters[procedure], 10, 64)
				total += n
			}
		}
	}
	return total
}

func (s *nfsServer) daemon(name string, args ...string) error {
	cmd := exec.Command(name, args...)
	cmd.Stdout, cmd.Stderr = os.Stdout, os.Stderr
	if err := cmd.Start(); err != nil {
		return err
	}
	s.daemons = append(s.daemons, cmd)
	return nil
}

func (s *nfsServer) stop() error {
	if s.flusher != nil {
		close(s.flusher)
		s.flusher = nil
	}
	if _, err := os.Stat("/proc/fs/nfsd/threads"); err == nil {
		if err := os.WriteFile("/proc/fs/nfsd/threads", []byte("0\n"), 0); err != nil {
			return fmt.Errorf("stopping nfsd: %w", err)
		}
		// Unexporting drops the references that would keep the volume busy.
		if err := command("exportfs", "-ua"); err != nil {
			return err
		}
		if err := command("exportfs", "-f"); err != nil {
			return err
		}
	}
	for _, daemon := range s.daemons {
		daemon.Process.Kill()
		daemon.Wait()
	}
	s.daemons = nil
	return nil
}

func waitForPort(port int) error {
	address := fmt.Sprintf("127.0.0.1:%d", port)
	var err error
	for range 500 {
		var conn net.Conn
		if conn, err = net.Dial("tcp", address); err == nil {
			conn.Close()
			return nil
		}
		time.Sleep(10 * time.Millisecond)
	}
	return fmt.Errorf("service on port %d did not start: %w", port, err)
}
