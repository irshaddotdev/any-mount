package main

import (
	"fmt"
	"net"
	"os"
	"os/exec"
	"strconv"
	"time"

	"golang.org/x/sys/unix"
)

// nfsServer is the kernel's NFSv3 server plus the user-space daemons it needs,
// all listening on loopback only.
type nfsServer struct {
	daemons []*exec.Cmd
}

func startNFS(readOnly bool, uid, gid int) (_ *nfsServer, err error) {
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
	if readOnly {
		access = "ro"
	}
	// Every request acts as one user. macOS user IDs mean nothing on this disk.
	export := fmt.Sprintf("%s 127.0.0.1(%s,sync,no_subtree_check,insecure,all_squash,anonuid=%d,anongid=%d,fsid=1)\n",
		mountPoint, access, uid, gid)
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
	if err := s.daemon("nfsdcld", "-F"); err != nil {
		return nil, err
	}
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
	if err := command("rpc.nfsd", "-V", "3", "-N", "4", "-H", "127.0.0.1", "8"); err != nil {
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
	return s, nil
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
