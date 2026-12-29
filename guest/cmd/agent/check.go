package main

import (
	"bytes"
	"errors"
	"fmt"
	"os/exec"
)

// checkers verify a filesystem without changing it, keyed by blkid's TYPE.
var checkers = map[string][]string{
	"ntfs":  {"ntfsfix", "--no-action"},
	"ext2":  {"e2fsck", "-f", "-n"},
	"ext3":  {"e2fsck", "-f", "-n"},
	"ext4":  {"e2fsck", "-f", "-n"},
	"btrfs": {"btrfs", "check", "--readonly"},
	"xfs":   {"xfs_repair", "-n"},
	"f2fs":  {"fsck.f2fs", "--dry-run"},
	"jfs":   {"jfs_fsck", "-n", "-f"},
	"vfat":  {"fsck.fat", "-n"},
	"exfat": {"fsck.exfat", "-n"},

	"bcachefs": {"bcachefs", "fsck", "-n"},
}

type checkResult struct {
	FSType string `json:"fsType"`
	Clean  bool   `json:"clean"`
	Report string `json:"report"`
}

// check runs the filesystem's own checker on an unmounted volume.
func check(req *request) (*checkResult, []*volume, error) {
	target, crypt, volumes, err := open(req)
	if err != nil {
		return nil, volumes, err
	}
	defer closeStack(crypt)
	if target.FSType == "zfs" {
		report, clean, err := checkZFS(target)
		if err != nil {
			return nil, nil, err
		}
		return &checkResult{FSType: target.FSType, Clean: clean, Report: report}, nil, nil
	}
	argv, ok := checkers[target.FSType]
	if !ok {
		return nil, nil, &codedError{codeUnsupported, fmt.Sprintf("there is no checker for %s", target.FSType)}
	}
	out, err := exec.Command(argv[0], append(argv[1:len(argv):len(argv)], target.devices...)...).CombinedOutput()
	var exit *exec.ExitError
	if err != nil && !errors.As(err, &exit) {
		return nil, nil, err
	}
	return &checkResult{FSType: target.FSType, Clean: err == nil, Report: string(bytes.TrimSpace(out))}, nil, nil
}
