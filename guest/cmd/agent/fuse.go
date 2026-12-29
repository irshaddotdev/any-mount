package main

import (
	"bytes"
	"fmt"
	"log"
	"os"
	"os/exec"
	"strings"
	"time"

	"golang.org/x/sys/unix"
)

// fuseServer is a mounted volume whose driver is not in the kernel.
type fuseServer interface {
	// wait lets it finish after its volume was unmounted: only then does it
	// write out the last changes.
	wait() error
}

// fuseDriver is a filesystem driver that runs as a program.
type fuseDriver struct {
	name   string
	output bytes.Buffer // only to be read once done is closed
	kill   func() error
	done   chan struct{}
	err    error
}

// startFUSE runs a driver and waits until it has mounted its volume at point.
func startFUSE(point, name string, args ...string) (*fuseDriver, error) {
	if err := modprobe("fuse"); err != nil {
		return nil, err
	}
	var before, now unix.Stat_t
	if err := unix.Stat(point, &before); err != nil {
		return nil, err
	}
	d := &fuseDriver{name: name, done: make(chan struct{})}
	cmd := exec.Command(name, args...)
	cmd.Stdout, cmd.Stderr = &d.output, &d.output
	if err := cmd.Start(); err != nil {
		return nil, err
	}
	d.kill = cmd.Process.Kill
	go func() {
		d.err = cmd.Wait()
		close(d.done)
	}()
	for {
		select {
		case <-d.done:
			lines := strings.Split(strings.TrimSpace(d.output.String()), "\n")
			return nil, fmt.Errorf("%s: %v (%s)", name, d.err, strings.Join(lines[max(0, len(lines)-4):], "; "))
		case <-time.After(10 * time.Millisecond):
		}
		if err := unix.Stat(point, &now); err != nil || now.Dev == before.Dev {
			continue
		}
		// A driver that cannot cope with the volume may only fail now.
		if _, err := os.ReadDir(point); err != nil {
			unix.Unmount(point, unix.MNT_DETACH)
			d.kill()
			<-d.done
			return nil, fmt.Errorf("%s could not read the volume: %w", name, err)
		}
		return d, nil
	}
}

func (d *fuseDriver) wait() error {
	select {
	case <-d.done:
	case <-time.After(100 * time.Second):
		return fmt.Errorf("%s did not finish", d.name)
	}
	if d.err != nil {
		log.Printf("%s: %s", d.name, d.output.String())
		return fmt.Errorf("%s: %w", d.name, d.err)
	}
	return nil
}

// bcachefsMount only reads. Version 1.38 of the driver does not remove a file
// that another one is renamed over, which is how most programs save, so later
// the old contents come back.
func bcachefsMount(target *volume, _ bool) (fuseServer, error) {
	// Even so it writes to the superblock, and fails if that is not possible.
	var devices []string
	for _, device := range target.devices {
		shadowed, err := shadow(device)
		if err != nil {
			return nil, err
		}
		devices = append(devices, shadowed)
	}
	d, err := startFUSE(mountPoint, "bcachefs", "fusemount", "-f", "-o", "ro,nochanges",
		strings.Join(devices, ":"), mountPoint)
	// If a disk is missing the driver looks for it among all others, and finds
	// those that are in use below their shadow.
	if err != nil && (strings.Contains(err.Error(), "insufficient_devices") || strings.Contains(err.Error(), "Resource busy")) {
		return nil, &codedError{codeUnsupported,
			"this bcachefs volume is damaged or spans more disks than were named. Name all of them together"}
	}
	if err != nil {
		return nil, err // not d, which would be a server that is nil inside
	}
	return d, nil
}
