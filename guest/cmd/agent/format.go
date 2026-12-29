package main

import (
	"bytes"
	"fmt"
	"os/exec"
	"strings"
)

// formatters create a filesystem on the only disk. The host offers this for
// disk image files, never for physical devices.
var formatters = map[string]func(label string) []string{
	"ntfs":  func(l string) []string { return []string{"mkntfs", "--fast", "--force", "--label", l} },
	"ext2":  func(l string) []string { return []string{"mke2fs", "-q", "-F", "-t", "ext2", "-L", l} },
	"ext3":  func(l string) []string { return []string{"mke2fs", "-q", "-F", "-t", "ext3", "-L", l} },
	"ext4":  func(l string) []string { return []string{"mke2fs", "-q", "-F", "-t", "ext4", "-L", l} },
	"xfs":   func(l string) []string { return []string{"mkfs.xfs", "-q", "-f", "-L", l} },
	"btrfs": func(l string) []string { return []string{"mkfs.btrfs", "-q", "-f", "-L", l} },
	"f2fs":  func(l string) []string { return []string{"mkfs.f2fs", "-q", "-f", "-l", l} },
	"jfs":   func(l string) []string { return []string{"jfs_mkfs", "-q", "-L", l} },
	"nilfs2": func(l string) []string {
		return []string{"mkfs.nilfs2", "-q", "-f", "-L", l}
	},
	"fat32": func(l string) []string { return []string{"mkfs.fat", "-F", "32", "-n", strings.ToUpper(l)} },
	"exfat": func(l string) []string { return []string{"mkfs.exfat", "-q", "-L", l} },
}

func format(req *request) error {
	formatter, ok := formatters[req.FSType]
	if !ok && req.FSType != "zfs" {
		return &codedError{codeUnsupported, fmt.Sprintf("cannot create %s", req.FSType)}
	}
	device := "/dev/vda"
	if req.Passphrase != "" {
		for _, module := range []string{"dm_mod", "dm_crypt"} {
			if err := modprobe(module); err != nil {
				return err
			}
		}
		if err := withPassphrase(req.Passphrase, "luksFormat", "--type", "luks2", "--batch-mode", "--key-file", "-", device); err != nil {
			return err
		}
		if err := withPassphrase(req.Passphrase, "open", "--type", "luks", "--key-file", "-", device, cryptName); err != nil {
			return err
		}
		defer command("cryptsetup", "close", cryptName)
		device = "/dev/mapper/" + cryptName
	}
	if req.FSType == "zfs" {
		return formatZFS(req.Label, device)
	}
	argv := append(formatter(req.Label), device)
	return command(argv[0], argv[1:]...)
}

func withPassphrase(passphrase string, args ...string) error {
	cmd := exec.Command("cryptsetup", args...)
	cmd.Stdin = strings.NewReader(passphrase)
	if out, err := cmd.CombinedOutput(); err != nil {
		return fmt.Errorf("cryptsetup %s: %v: %s", args[0], err, bytes.TrimSpace(out))
	}
	return nil
}
