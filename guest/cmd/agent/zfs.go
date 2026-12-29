package main

import (
	"bytes"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path"
	"strings"

	"golang.org/x/sys/unix"
)

// zfsLoaded says whether there may be pools to close.
var zfsLoaded bool

func loadZFS() error {
	if zfsLoaded {
		return nil
	}
	for _, module := range []struct{ name, options string }{
		// Pools that guard against use by two machines want to know who opens them.
		{"spl", "spl_hostid=0x414d4e54"},
		// ZFS would otherwise claim most of the guest's memory as its cache.
		{"zfs", "zfs_arc_max=268435456 zvol_inhibit_dev=1"},
	} {
		file, err := os.Open("/usr/lib/zfs/" + module.name + ".ko")
		if err != nil {
			return err
		}
		err = unix.FinitModule(int(file.Fd()), module.options, 0)
		file.Close()
		if err != nil && err != unix.EEXIST {
			return fmt.Errorf("loading %s: %w", module.name, err)
		}
	}
	zfsLoaded = true
	return nil
}

// importPools opens the pools on the given devices and lists what can be
// mounted from them. Nothing is mounted yet.
func importPools(devices []string, readOnly bool) ([]*volume, error) {
	if err := loadZFS(); err != nil {
		return nil, err
	}
	// Forced, because a pool that was not exported on its own machine counts as
	// in use there. The disk is here now, so it is not.
	args := []string{"import", "-a", "-f", "-N", "-o", "cachefile=none"}
	for _, device := range devices {
		args = append(args, "-d", device)
	}
	open := func(extra ...string) (bool, error) {
		err := command("zpool", append(args, extra...)...)
		out, listErr := exec.Command("zpool", "list", "-H", "-o", "name").Output()
		if listErr != nil {
			return false, fmt.Errorf("zpool list: %w", listErr)
		}
		return len(bytes.TrimSpace(out)) > 0, err
	}
	reason := ""
	opened, err := false, error(nil)
	if !readOnly {
		if opened, err = open(); !opened {
			reason = fmt.Sprintf("Mounted read-only because the pool could not be opened for writing: %v", err)
		}
	}
	if !opened {
		if opened, err = open("-o", "readonly=on"); !opened {
			// Without "-a" this only shows the pools and their state.
			list := []string{"import"}
			for _, device := range devices {
				list = append(list, "-d", device)
			}
			state, _ := exec.Command("zpool", list...).CombinedOutput()
			if bytes.Contains(state, []byte("UNAVAIL")) || bytes.Contains(state, []byte("missing")) {
				return nil, &codedError{codeUnsupported,
					"this ZFS pool is damaged or spans more disks than were named. Name all of them together"}
			}
			return nil, fmt.Errorf("opening the ZFS pool: %w", err)
		}
	}

	out, err := exec.Command("zfs", "list", "-H", "-t", "filesystem", "-o", "name,canmount,mountpoint,keystatus").Output()
	if err != nil {
		return nil, fmt.Errorf("zfs list: %w", err)
	}
	var all, usable []*volume
	for _, line := range strings.Split(strings.TrimSpace(string(out)), "\n") {
		fields := strings.Split(line, "\t")
		if len(fields) != 4 {
			continue
		}
		v := &volume{
			Name: fields[0], path: fields[0], FSType: "zfs", Label: path.Base(fields[0]),
			Encrypted: fields[3] == "unavailable", readOnlyReason: reason,
		}
		all = append(all, v)
		// The others only group what is below them.
		if fields[1] != "off" && fields[2] != "none" {
			usable = append(usable, v)
		}
	}
	if len(usable) == 0 {
		return all, nil
	}
	return usable, nil
}

func unlockZFS(target *volume, passphrase string) error {
	if passphrase == "" {
		return &codedError{codePassphraseRequired, "the volume is encrypted"}
	}
	out, err := exec.Command("zfs", "get", "-H", "-o", "value", "keyformat,encryptionroot", target.path).Output()
	if err != nil {
		return fmt.Errorf("zfs get: %w", err)
	}
	format, root, _ := strings.Cut(strings.TrimSpace(string(out)), "\n")
	if format == "raw" {
		return &codedError{codeUnsupported, "this volume is locked with a key file, which is not supported"}
	}
	cmd := exec.Command("zfs", "load-key", "-L", "prompt", root)
	cmd.Stdin = strings.NewReader(passphrase + "\n")
	out, err = cmd.CombinedOutput()
	if err == nil {
		return nil
	}
	// Passphrases have a minimum length, so a wrong one can also be "too short".
	if text := string(out); strings.Contains(text, "Incorrect key") || strings.Contains(text, "too short") ||
		strings.Contains(text, "Invalid hex") {
		return &codedError{codePassphraseWrong, "the passphrase is not correct"}
	}
	return fmt.Errorf("unlocking the volume: %v: %s", err, bytes.TrimSpace(out))
}

// closePools writes out and releases every pool, so that other systems see
// that it is no longer in use.
func closePools() error {
	if !zfsLoaded {
		return nil
	}
	return command("zpool", "export", "-a")
}

// checkZFS verifies the checksums of all metadata of a pool that is not open.
func checkZFS(target *volume) (string, bool, error) {
	if err := loadZFS(); err != nil {
		return "", false, err
	}
	args := []string{"-e", "-c"}
	for _, device := range target.devices {
		args = append(args, "-p", device)
	}
	out, err := exec.Command("zdb", append(args, target.Name)...).CombinedOutput()
	var exit *exec.ExitError
	if err != nil && !errors.As(err, &exit) {
		return "", false, err
	}
	var report []string
	for _, line := range strings.Split(string(out), "\n") {
		line = line[strings.LastIndexByte(line, '\r')+1:] // progress overwrites itself
		if !strings.Contains(line, "loading concrete vdev") {
			report = append(report, line)
		}
	}
	return strings.TrimSpace(strings.Join(report, "\n")), err == nil, nil
}

// zfsFeatures is what new pools use: everything OpenZFS 2.1 knows on every
// platform, so that systems from 2021 on can open them.
var zfsFeatures = strings.Fields(`allocation_classes async_destroy bookmark_v2 bookmark_written bookmarks
	device_rebuild device_removal draid embedded_data empty_bpobj enabled_txg encryption extensible_dataset
	filesystem_limits hole_birth large_blocks large_dnode livelist log_spacemap lz4_compress
	multi_vdev_crash_dump obsolete_counts project_quota redacted_datasets redaction_bookmarks resilver_defer
	spacemap_histogram spacemap_v2 userobj_accounting zpool_checkpoint zstd_compress`)

func formatZFS(label, device string) error {
	if err := loadZFS(); err != nil {
		return err
	}
	args := []string{"create", "-f", "-d", "-o", "cachefile=none", "-R", "/run/pool", "-O", "compression=lz4"}
	for _, feature := range zfsFeatures {
		args = append(args, "-o", "feature@"+feature+"=enabled")
	}
	if err := command("zpool", append(args, label, device)...); err != nil {
		return err
	}
	return closePools()
}
