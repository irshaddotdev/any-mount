package main

import (
	"bytes"
	"fmt"
	"os"
	"os/exec"
	"strings"
)

// A driver that insists on writing gets a layer over the disk that keeps its
// changes in memory and forgets them in the end. The disk itself is only read.

// shadowSize is ample for a journal. Memory is used only for what is written.
const shadowSize = 256 << 20

type shadowDevice struct{ name, loop string }

var shadows []shadowDevice

// shadow returns the device to use in place of the given one.
func shadow(device string) (string, error) {
	for _, module := range []string{"loop", "dm_mod", "dm_snapshot"} {
		if err := modprobe(module); err != nil {
			return "", err
		}
	}
	name := fmt.Sprintf("shadow%d", len(shadows))
	changes := "/run/" + name
	if err := os.WriteFile(changes, nil, 0o600); err != nil {
		return "", err
	}
	defer os.Remove(changes) // the loop device keeps it open
	if err := os.Truncate(changes, shadowSize); err != nil {
		return "", err
	}
	loop, err := output("busybox", "losetup", "-f")
	if err != nil {
		return "", err
	}
	if err := command("busybox", "losetup", loop, changes); err != nil {
		return "", err
	}
	shadows = append(shadows, shadowDevice{name, loop})
	sectors, err := output("busybox", "blockdev", "--getsz", device)
	if err != nil {
		return "", err
	}
	table := fmt.Sprintf("0 %s snapshot %s %s N 8", sectors, device, loop)
	if err := command("dmsetup", "create", name, "--noudevsync", "--noudevrules", "--table", table); err != nil {
		return "", err
	}
	return "/dev/mapper/" + name, nil
}

// closeShadows lets go of the devices underneath, which others may still have
// to close.
func closeShadows() {
	for _, s := range shadows {
		_ = command("dmsetup", "remove", "--noudevsync", "--noudevrules", s.name)
		_ = command("busybox", "losetup", "-d", s.loop)
	}
	shadows = nil
}

func output(name string, args ...string) (string, error) {
	out, err := exec.Command(name, args...).Output()
	if err != nil {
		return "", fmt.Errorf("%s: %w", strings.Join(append([]string{name}, args...), " "), err)
	}
	return string(bytes.TrimSpace(out)), nil
}
