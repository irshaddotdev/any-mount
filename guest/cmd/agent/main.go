// Command agent is PID 1 inside the AnyMount guest. It mounts one volume with
// the kernel's own driver and serves it over NFS to the Mac.
//
// The guest has no network device. The host reaches it over vsock: one port
// carries the control protocol, two more are relayed to the NFS and MOUNT
// services on the guest's loopback interface.
package main

import (
	"fmt"
	"log"
	"os"
	"os/exec"

	"golang.org/x/sys/unix"
)

const (
	controlPort = 1024
	nfsPort     = 2049
	mountPort   = 20048
)

func main() {
	log.SetFlags(0)
	log.SetPrefix("agent: ")
	if err := run(); err != nil {
		log.Printf("fatal: %v", err)
	}
	powerOff()
}

func run() error {
	if err := setupSystem(); err != nil {
		return err
	}
	listener, err := listenVsock(controlPort)
	if err != nil {
		return err
	}
	for _, port := range []uint32{nfsPort, mountPort} {
		if err := relayVsock(port); err != nil {
			return err
		}
	}
	log.Print("ready")
	return serveControl(listener)
}

func setupSystem() error {
	os.Setenv("PATH", "/usr/bin")
	os.Setenv("HOME", "/root")
	os.Setenv("LC_ALL", "C.UTF-8")
	for _, m := range []struct{ source, target, kind string }{
		{"proc", "/proc", "proc"},
		{"sysfs", "/sys", "sysfs"},
		{"devtmpfs", "/dev", "devtmpfs"},
		{"tmpfs", "/run", "tmpfs"},
		{"tmpfs", "/tmp", "tmpfs"},
	} {
		err := unix.Mount(m.source, m.target, m.kind, unix.MS_NOSUID, "")
		if err != nil && err != unix.EBUSY {
			return fmt.Errorf("mounting %s: %w", m.target, err)
		}
	}
	// Without a source of randomness, anything that makes a UUID or a key waits
	// seconds for the kernel to gather its own.
	for _, module := range []string{"virtio_blk", "vmw_vsock_virtio_transport", "virtio_rng"} {
		if err := modprobe(module); err != nil {
			return err
		}
	}
	return loopbackUp()
}

func modprobe(module string) error {
	out, err := exec.Command("modprobe", module).CombinedOutput()
	if err != nil {
		return fmt.Errorf("modprobe %s: %v: %s", module, err, out)
	}
	return nil
}

func loopbackUp() error {
	fd, err := unix.Socket(unix.AF_INET, unix.SOCK_DGRAM|unix.SOCK_CLOEXEC, 0)
	if err != nil {
		return err
	}
	defer unix.Close(fd)
	req, err := unix.NewIfreq("lo")
	if err != nil {
		return err
	}
	req.SetUint16(unix.IFF_UP | unix.IFF_RUNNING)
	if err := unix.IoctlIfreq(fd, unix.SIOCSIFFLAGS, req); err != nil {
		return fmt.Errorf("bringing up loopback: %w", err)
	}
	return nil
}

func powerOff() {
	unix.Sync()
	unix.Reboot(unix.LINUX_REBOOT_CMD_POWER_OFF)
	select {}
}
