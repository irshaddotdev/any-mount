package main

import (
	"bytes"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"strings"
	"time"

	"golang.org/x/sys/unix"
)

const (
	mountPoint = "/mnt"
	cryptName  = "anymount"
)

// mounted describes the result to the host.
type mounted struct {
	Volume   string   `json:"volume"`
	FSType   string   `json:"fsType"`
	Label    string   `json:"label,omitempty"`
	ReadOnly bool     `json:"readOnly"`
	Warnings []string `json:"warnings,omitempty"`
}

type activeMount struct {
	info    mounted
	crypt   bool
	nfs     *nfsServer
	fuse    fuseServer // the driver, if it is a program
	mounted bool
}

func mountVolume(req *request) (_ *activeMount, _ []*volume, err error) {
	target, crypt, volumes, err := open(req)
	if err != nil {
		return nil, volumes, err
	}
	m := &activeMount{crypt: crypt}
	defer func() {
		if err != nil {
			if closeErr := m.close(); closeErr != nil {
				err = fmt.Errorf("%w (and cleaning up failed: %v)", err, closeErr)
			}
		}
	}()
	m.info = mounted{Volume: target.Name, FSType: target.FSType, Label: target.Label, ReadOnly: req.ReadOnly}
	if err := m.mountFilesystem(target, req); err != nil {
		return nil, nil, err
	}
	if m.nfs, err = startNFS(nfsOptions{
		readOnly: m.info.ReadOnly, sync: req.Sync, single: m.fuse != nil, uid: req.OwnerUID, gid: req.OwnerGID,
	}); err != nil {
		return nil, nil, err
	}
	return m, nil, nil
}

// open finds the requested filesystem, unlocking it first if need be. When the
// choice is unclear it returns the candidates with the error.
func open(req *request) (target *volume, crypt bool, volumes []*volume, err error) {
	defer func() {
		if err != nil {
			closeStack(crypt)
			crypt = false
		}
	}()
	if volumes, err = scan(req); err != nil {
		return nil, false, nil, err
	}
	if target, err = choose(volumes, req.Volume); err != nil {
		return nil, false, volumes, err
	}
	if !target.Encrypted {
		return target, false, nil, nil
	}
	if target.FSType == "zfs" {
		return target, false, nil, unlockZFS(target, req.Passphrase)
	}
	if err := unlock(target, req); err != nil {
		return nil, false, nil, err
	}
	crypt = true
	// The container may hold a filesystem directly or an LVM group.
	all, err := scan(req)
	if err != nil {
		return nil, crypt, nil, err
	}
	var inner []*volume
	for _, v := range all {
		if !v.Encrypted || v.FSType == "zfs" {
			inner = append(inner, v)
		}
	}
	selector := req.Volume
	if selector == target.Name || selector == target.UUID || selector == target.Label {
		selector = ""
	}
	if target, err = choose(inner, selector); err != nil {
		return nil, crypt, inner, err
	}
	if target.FSType == "zfs" && target.Encrypted {
		return nil, crypt, nil, &codedError{codeUnsupported, "ZFS encryption inside another encrypted volume is not supported"}
	}
	return target, crypt, nil, nil
}

// closeStack takes down what open put between the disk and the filesystem.
func closeStack(crypt bool) error {
	closeShadows()
	if err := closePools(); err != nil {
		return err
	}
	if _, err := os.Stat("/dev/mapper/control"); err == nil {
		// Best effort: with the filesystem gone, the data is already on disk.
		lvm("vgchange", "-an")
	}
	if crypt {
		return command("cryptsetup", "close", cryptName)
	}
	return nil
}

func choose(volumes []*volume, selector string) (*volume, error) {
	if selector != "" {
		for _, v := range volumes {
			if v.Name == selector || v.UUID == selector || v.Label == selector {
				return v, nil
			}
		}
		return nil, &codedError{codeAmbiguous, fmt.Sprintf("there is no volume %q here", selector)}
	}
	switch len(volumes) {
	case 0:
		return nil, &codedError{codeUnsupported, "no supported filesystem was found"}
	case 1:
		return volumes[0], nil
	}
	return nil, &codedError{codeAmbiguous, "there is more than one volume here"}
}

func unlock(target *volume, req *request) error {
	if req.Passphrase == "" {
		return &codedError{codePassphraseRequired, "the volume is encrypted"}
	}
	kind := "luks"
	if target.FSType == "BitLocker" {
		kind = "bitlk"
	}
	for _, module := range []string{"dm_mod", "dm_crypt"} {
		if err := modprobe(module); err != nil {
			return err
		}
	}
	args := []string{"open", "--type", kind, "--key-file", "-"}
	if req.ReadOnly {
		args = append(args, "--readonly")
	}
	cmd := exec.Command("cryptsetup", append(args, target.path, cryptName)...)
	cmd.Stdin = strings.NewReader(req.Passphrase)
	out, err := cmd.CombinedOutput()
	if err == nil {
		return nil
	}
	var exit *exec.ExitError
	if errors.As(err, &exit) && exit.ExitCode() == 2 {
		return &codedError{codePassphraseWrong, "the passphrase is not correct"}
	}
	return fmt.Errorf("unlocking the volume: %v: %s", err, bytes.TrimSpace(out))
}

// driver says how to mount one filesystem type.
type driver struct {
	kernelName string
	// start runs a driver that is a program, instead of one in the kernel.
	start    func(target *volume, readOnly bool) (fuseServer, error)
	readOnly bool // the format or its driver has no write support
	options  func(req *request) string
	// noReplay reads a volume that was not closed cleanly without first writing
	// its journal back, which a read-only disk does not allow.
	noReplay string
}

func ownerOptions(extra string) func(*request) string {
	return func(req *request) string {
		return fmt.Sprintf("uid=%d,gid=%d,%s", req.UID, req.GID, extra)
	}
}

func fixedOptions(options string) func(*request) string {
	return func(*request) string { return options }
}

// drivers is keyed by blkid's TYPE.
var drivers = map[string]driver{
	// windows_names refuses names Windows could not open again.
	"ntfs":   {kernelName: "ntfs3", options: ownerOptions("dmask=0022,fmask=0022,iocharset=utf8,windows_names")},
	"vfat":   {kernelName: "vfat", options: ownerOptions("umask=0022,utf8=1,shortname=mixed")},
	"ext2":   {kernelName: "ext4", options: fixedOptions("errors=remount-ro")},
	"ext3":   {kernelName: "ext4", options: fixedOptions("errors=remount-ro"), noReplay: "noload"},
	"ext4":   {kernelName: "ext4", options: fixedOptions("errors=remount-ro"), noReplay: "noload"},
	"xfs":    {kernelName: "xfs", options: fixedOptions("nouuid"), noReplay: "norecovery"},
	"btrfs":  {kernelName: "btrfs", noReplay: "rescue=nologreplay"},
	"f2fs":   {kernelName: "f2fs"},
	"jfs":    {kernelName: "jfs", options: fixedOptions("iocharset=utf8")},
	"nilfs2": {kernelName: "nilfs2", noReplay: "norecovery"},
	// Writing UDF corrupted folders in testing. macOS does that well itself.
	"udf":      {kernelName: "udf", readOnly: true, options: ownerOptions("iocharset=utf8")},
	"iso9660":  {kernelName: "iso9660", readOnly: true, options: ownerOptions("iocharset=utf8")},
	"squashfs": {kernelName: "squashfs", readOnly: true},
	"erofs":    {kernelName: "erofs", readOnly: true},
	// loadZFS has loaded this one.
	"zfs":      {kernelName: "zfs"},
	"bcachefs": {start: bcachefsMount, readOnly: true},
	// Made for disks that several servers share. Here there is only one user.
	"gfs2":  {kernelName: "gfs2", options: fixedOptions("lockproto=lock_nolock"), noReplay: "norecovery"},
	"ocfs2": {kernelName: "ocfs2", options: fixedOptions("heartbeat=none")},

	"reiserfs": {start: grubMount, readOnly: true},
	"ufs":      {start: grubMount, readOnly: true},
	"minix":    {start: grubMount, readOnly: true},
	"hfs":      {start: grubMount, readOnly: true},
	"romfs":    {start: grubMount, readOnly: true}, // the kernel has it, but cannot share it over NFS
	"befs":     {start: grubMount, readOnly: true},
}

func (m *activeMount) mountFilesystem(target *volume, req *request) error {
	d, ok := drivers[target.FSType]
	if !ok {
		return &codedError{codeUnsupported, fmt.Sprintf("%s is not supported", target.FSType)}
	}
	if target.FSType == "xfs" && hasOldXFS(target.path) {
		// The kernel has dropped it, and GRUB can show large folders as empty.
		return &codedError{codeUnsupported, "this volume uses the old v4 version of XFS, which is not supported"}
	}
	if target.FSType == "ufs" && hasBigEndianUFS(target.path) {
		// GRUB mixes up the addresses of larger files on these.
		return &codedError{codeUnsupported, "UFS from Sparc and PowerPC computers is not supported"}
	}
	if d.kernelName != "" && d.kernelName != "zfs" {
		if err := modprobe(d.kernelName); err != nil {
			return err
		}
	}
	if target.readOnlyReason != "" {
		m.info.ReadOnly = true
		m.warn(target.readOnlyReason)
	}
	if d.readOnly {
		m.info.ReadOnly = true
	}
	switch target.FSType {
	case "ntfs":
		if !m.info.ReadOnly {
			if reason := ntfsUnsafe(target.path); reason != "" {
				m.info.ReadOnly = true
				m.warn(reason)
			}
		}
	case "btrfs":
		if err := command("btrfs", "device", "scan"); err != nil {
			return err
		}
	case "iso9660":
		m.warn("Accented letters may be missing from file names, because macOS could not open this disc itself.")
	case "jfs":
		// Unlike the others, this driver leaves replaying the journal to its
		// checker. If that fails, so does mounting for writing, handled below.
		if !m.info.ReadOnly {
			_ = command("jfs_fsck", "-a", target.path)
		}
	}
	options := ""
	if d.options != nil {
		options = d.options(req)
	}

	err := m.try(target, d, options, m.info.ReadOnly)
	if err != nil && target.FSType == "btrfs" && strings.Contains(err.Error(), "is missing") {
		return &codedError{codeUnsupported, "this Btrfs volume spans more disks than were named. Name all of them together"}
	}
	if err != nil && m.info.ReadOnly && d.noReplay != "" {
		if m.try(target, d, strings.TrimPrefix(options+","+d.noReplay, ","), true) == nil {
			m.warn("This volume was not closed cleanly, so the last changes made to it may be missing here. " +
				"Mounting it writable once repairs that.")
			return nil
		}
	}
	if err != nil && !m.info.ReadOnly {
		if target.FSType == "ocfs2" {
			// Without its cluster it opens only if the disk cannot be written to.
			if roErr := setReadOnly(target.path); roErr != nil {
				return roErr
			}
		}
		// A volume that is damaged or not cleanly closed is often still readable.
		if roErr := m.try(target, d, options, true); roErr == nil {
			m.info.ReadOnly = true
			if target.FSType == "ocfs2" {
				m.warn("Mounted read-only because this volume belongs to a cluster of servers.")
				return nil
			}
			m.warn(fmt.Sprintf("Mounted read-only because it could not be opened for writing: %v", err))
			return nil
		}
	}
	return err
}

func (m *activeMount) warn(message string) { m.info.Warnings = append(m.info.Warnings, message) }

func (m *activeMount) try(target *volume, d driver, options string, readOnly bool) (err error) {
	if d.start != nil {
		m.fuse, err = d.start(target, readOnly)
		m.mounted = err == nil
		return err
	}
	flags := uintptr(unix.MS_NOSUID | unix.MS_NODEV | unix.MS_NOATIME)
	if readOnly {
		flags |= unix.MS_RDONLY
	}
	logs := newKernelLog()
	defer logs.close()
	err = unix.Mount(target.path, mountPoint, d.kernelName, flags, options)
	if err != nil {
		if detail := logs.read(); detail != "" {
			return fmt.Errorf("%w (%s)", err, detail)
		}
		return err
	}
	m.mounted = true
	return nil
}

// hasOldXFS reports whether the superblock is of a version before 5, from
// before 2013.
func hasOldXFS(device string) bool {
	file, err := os.Open(device)
	if err != nil {
		return false
	}
	defer file.Close()
	var version [2]byte
	if _, err := file.ReadAt(version[:], 100); err != nil {
		return false
	}
	return version[1]&0xF < 5
}

// hasBigEndianUFS looks for the magic number of either version in each of the
// places a superblock can be.
func hasBigEndianUFS(device string) bool {
	file, err := os.Open(device)
	if err != nil {
		return false
	}
	defer file.Close()
	for _, start := range []int64{0, 8 << 10, 64 << 10, 256 << 10} {
		var magic [4]byte
		if _, err := file.ReadAt(magic[:], start+1372); err != nil {
			return false
		}
		switch string(magic[:]) {
		case "\x00\x01\x19\x54", "\x19\x54\x01\x19":
			return true
		}
	}
	return false
}

func setReadOnly(device string) error {
	file, err := os.Open(device)
	if err != nil {
		return err
	}
	defer file.Close()
	return unix.IoctlSetPointerInt(int(file.Fd()), unix.BLKROSET, 1)
}

// ntfsUnsafe asks ntfs-3g whether Windows left the volume in a state where
// writing would corrupt it. The kernel driver does not check for hibernation.
func ntfsUnsafe(device string) string {
	err := exec.Command("ntfs-3g.probe", "--readwrite", device).Run()
	if err == nil {
		return ""
	}
	var exit *exec.ExitError
	if !errors.As(err, &exit) {
		return fmt.Sprintf("Mounted read-only because the volume could not be checked: %v", err)
	}
	switch exit.ExitCode() {
	case 14:
		return "Mounted read-only because Windows is hibernated or was shut down with Fast Startup. " +
			"Restart Windows (not shut down) and eject the drive there to make it writable."
	case 15:
		return "Mounted read-only because Windows did not close this volume cleanly. " +
			"Run \"chkdsk /f\" on it in Windows to make it writable."
	case 13:
		return "Mounted read-only because the volume is damaged. Run \"chkdsk /f\" on it in Windows."
	}
	return fmt.Sprintf("Mounted read-only because the NTFS safety check failed (code %d).", exit.ExitCode())
}

func (m *activeMount) close() error {
	if m.nfs != nil {
		if err := m.nfs.stop(); err != nil {
			return err
		}
		m.nfs = nil
	}
	if m.mounted {
		unix.Sync()
		var err error
		// nfsd drops its last references shortly after its threads exit.
		for range 100 {
			if err = unix.Unmount(mountPoint, 0); err != unix.EBUSY {
				break
			}
			time.Sleep(50 * time.Millisecond)
		}
		if err != nil {
			return fmt.Errorf("unmounting: %w", err)
		}
		m.mounted = false
	}
	if m.fuse != nil {
		if err := m.fuse.wait(); err != nil {
			return err
		}
		m.fuse = nil
	}
	if err := closeStack(m.crypt); err != nil {
		return err
	}
	m.crypt = false
	unix.Sync()
	return nil
}

// kernelLog collects what the kernel says about a failed mount, which is far
// more specific than the error number.
type kernelLog struct{ fd int }

func newKernelLog() *kernelLog {
	fd, err := unix.Open("/dev/kmsg", unix.O_RDONLY|unix.O_NONBLOCK|unix.O_CLOEXEC, 0)
	if err != nil {
		return &kernelLog{fd: -1}
	}
	unix.Seek(fd, 0, unix.SEEK_END)
	return &kernelLog{fd: fd}
}

func (k *kernelLog) read() string {
	if k.fd < 0 {
		return ""
	}
	var lines []string
	buf := make([]byte, 8192)
	for len(lines) < 4 {
		n, err := unix.Read(k.fd, buf)
		if err != nil || n <= 0 {
			break
		}
		// "priority,sequence,time,flags;message\n key=value..."
		if _, message, ok := strings.Cut(string(buf[:n]), ";"); ok {
			message, _, _ = strings.Cut(message, "\n")
			lines = append(lines, message)
		}
	}
	return strings.Join(lines, "; ")
}

func (k *kernelLog) close() {
	if k.fd >= 0 {
		unix.Close(k.fd)
	}
}
