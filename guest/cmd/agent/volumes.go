package main

import (
	"bytes"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
)

// volume is a block device that holds something mountable.
type volume struct {
	Name      string `json:"name"` // "vda1", or "group/volume" for LVM
	FSType    string `json:"fsType"`
	Label     string `json:"label,omitempty"`
	UUID      string `json:"uuid,omitempty"`
	Encrypted bool   `json:"encrypted,omitempty"`
	path      string
	devices   []string // all that carry it, if it spans several
	// readOnlyReason is set when it can only be read.
	readOnlyReason string
}

const lvmConfig = "activation{udev_sync=0 udev_rules=0 verify_udev_operations=1} " +
	"devices{obtain_device_list_from_udev=0 use_devicesfile=0} global{use_lvmpolld=0} backup{backup=0 archive=0}"

func lvm(args ...string) error {
	return command("lvm", append(args, "--config", lvmConfig)...)
}

// scan assembles RAID arrays, LVM groups and ZFS pools, then lists what can be
// mounted. For a check it leaves pools closed and lists them as one volume each.
func scan(req *request) ([]*volume, error) {
	var out []*volume
	raid, group := false, false
	inspect := func() error {
		out, raid, group = nil, false, false
		devices, err := blockDevices()
		if err != nil {
			return err
		}
		formatted := map[string]bool{}
		for _, device := range devices { // sorted, so disks precede their partitions
			tags, err := probe(device)
			if err != nil {
				return err
			}
			switch tags["TYPE"] {
			case "", "swap":
				continue
			case "linux_raid_member":
				raid = true
				continue
			case "LVM2_member":
				group = true
				continue
			}
			// exFAT and some USB sticks carry a decoy partition table inside
			// the filesystem. The outer filesystem is the real one.
			if whole := parentDisk(device); whole != "" && formatted[whole] {
				continue
			}
			formatted[device] = true
			// A device that something else is stacked on is not itself a target.
			if hasHolders(device) && tags["USAGE"] != "crypto" {
				continue
			}
			out = append(out, &volume{
				Name: displayName(device), path: device, devices: []string{device}, FSType: tags["TYPE"],
				Label: tags["LABEL"], UUID: tags["UUID"],
				Encrypted: tags["USAGE"] == "crypto",
			})
		}
		return nil
	}
	if err := inspect(); err != nil {
		return nil, err
	}
	if raid {
		for _, module := range []string{"raid1", "raid0", "raid10", "raid456"} {
			modprobe(module)
		}
		// A degraded array still assembles; mdadm's exit code is not useful here.
		command("mdadm", "--assemble", "--scan", "--no-degraded")
		if err := inspect(); err != nil {
			return nil, err
		}
	}
	if group {
		if err := modprobe("dm_mod"); err != nil {
			return nil, err
		}
		if err := lvm("vgchange", "-ay"); err != nil {
			return nil, err
		}
		if err := inspect(); err != nil {
			return nil, err
		}
	}
	if len(out) == 0 && raid {
		return nil, &codedError{codeUnsupported,
			"this disk belongs to a RAID array, and other members are missing. Name all of its disks together"}
	}
	out = mergeMultiDevice(out)
	var pools []string
	for _, v := range out {
		if v.FSType == "zfs_member" {
			pools = append(pools, v.devices...)
			v.Name, v.FSType = v.Label, "zfs"
		}
	}
	if len(pools) == 0 || req.Op == "check" {
		return out, nil
	}
	datasets, err := importPools(pools, req.ReadOnly)
	if err != nil {
		return nil, err
	}
	for _, v := range out {
		if v.FSType != "zfs" {
			datasets = append(datasets, v)
		}
	}
	return datasets, nil
}

// mergeMultiDevice keeps one entry per filesystem when several devices carry
// the same one, as Btrfs, bcachefs and ZFS do.
func mergeMultiDevice(volumes []*volume) []*volume {
	seen := map[string]*volume{}
	out := volumes[:0]
	for _, v := range volumes {
		switch v.FSType {
		case "btrfs", "bcachefs", "zfs_member":
			if first := seen[v.UUID]; first != nil {
				first.devices = append(first.devices, v.devices...)
				continue
			}
			seen[v.UUID] = v
		}
		out = append(out, v)
	}
	return out
}

func blockDevices() ([]string, error) {
	entries, err := os.ReadDir("/sys/class/block")
	if err != nil {
		return nil, err
	}
	var out []string
	for _, entry := range entries {
		name := entry.Name()
		if strings.HasPrefix(name, "vd") || strings.HasPrefix(name, "md") || strings.HasPrefix(name, "dm-") {
			out = append(out, "/dev/"+name)
		}
	}
	sort.Strings(out)
	return out, nil
}

// parentDisk returns the disk a partition is on, or "" for a whole disk.
func parentDisk(device string) string {
	link := filepath.Join("/sys/class/block", filepath.Base(device))
	if _, err := os.Stat(filepath.Join(link, "partition")); err != nil {
		return ""
	}
	target, err := filepath.EvalSymlinks(link)
	if err != nil {
		return ""
	}
	return "/dev/" + filepath.Base(filepath.Dir(target))
}

func hasHolders(device string) bool {
	entries, _ := os.ReadDir(filepath.Join("/sys/class/block", filepath.Base(device), "holders"))
	return len(entries) > 0
}

// displayName turns device-mapper nodes back into "group/volume" names.
func displayName(device string) string {
	base := filepath.Base(device)
	raw, err := os.ReadFile(filepath.Join("/sys/class/block", base, "dm/name"))
	if err != nil {
		return base
	}
	return lvmName(strings.TrimSpace(string(raw)))
}

// lvmName decodes a device-mapper name: a single dash separates group from
// volume, and a doubled dash is a literal one.
func lvmName(name string) string {
	const placeholder = "\x00"
	name = strings.ReplaceAll(name, "--", placeholder)
	name = strings.Replace(name, "-", "/", 1)
	return strings.ReplaceAll(name, placeholder, "-")
}

// probe reads filesystem signatures straight from the device.
func probe(device string) (map[string]string, error) {
	cmd := exec.Command("blkid", "-p", "-o", "export", device)
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	out, err := cmd.Output()
	tags := map[string]string{}
	if err != nil {
		var exit *exec.ExitError
		if errors.As(err, &exit) && exit.ExitCode() == 2 {
			return tags, nil // nothing recognised
		}
		return nil, fmt.Errorf("blkid %s: %v %s", device, err, bytes.TrimSpace(stderr.Bytes()))
	}
	for _, line := range strings.Split(string(out), "\n") {
		if key, value, ok := strings.Cut(line, "="); ok {
			tags[key] = unescapeBlkid(value)
		}
	}
	return tags, nil
}

// unescapeBlkid undoes the backslash quoting of "blkid -o export".
func unescapeBlkid(value string) string {
	var out strings.Builder
	for i := 0; i < len(value); i++ {
		if value[i] == '\\' && i+1 < len(value) {
			i++
		}
		out.WriteByte(value[i])
	}
	return out.String()
}

func command(name string, args ...string) error {
	out, err := exec.Command(name, args...).CombinedOutput()
	if err != nil {
		return fmt.Errorf("%s: %v: %s", name, err, bytes.TrimSpace(out))
	}
	return nil
}
