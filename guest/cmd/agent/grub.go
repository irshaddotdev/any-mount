package main

import (
	"encoding/binary"
	"errors"
	"fmt"
	"log"
	"os"
	"path"
	"time"

	"golang.org/x/sys/unix"
)

// grubPoint is where GRUB's own driver mounts a volume. Nobody but grubVolume
// looks there.
const grubPoint = "/run/grub"

// grubVolume reads old formats with the drivers of the GRUB boot loader, which
// knows many that the kernel has dropped or that Alpine leaves out.
//
// GRUB's program is not made for long use: it has room for 32,768 opened files
// in its lifetime and overwrites its own memory after that, and it gives files
// no lasting identity, which NFS needs. So this puts a second, read-only FUSE
// filesystem in front of it, that numbers the files and replaces the program in
// time. Because nothing changes on the volume, what is known about a file stays
// true. Requests are handled one after the other, as GRUB would anyway.
type grubVolume struct {
	device string
	size   uint64
	fd     int
	done   chan struct{}

	driver *fuseDriver
	opens  int         // files opened since the driver started
	files  []*grubFile // the last ones read, newest last

	nodes  []*grubNode // by node ID, less one
	byPath map[string]uint64
	folder uint64 // the folder that entries belongs to
	names  []string
}

type grubNode struct {
	path  string
	mode  uint32
	size  uint64
	mtime int64
}

type grubFile struct {
	node uint64
	file *os.File
}

const (
	maxGrubOpens = 30000
	keepGrubOpen = 8
)

func grubMount(target *volume, _ bool) (fuseServer, error) {
	v := &grubVolume{device: target.path, byPath: map[string]uint64{}, done: make(chan struct{})}
	if err := os.MkdirAll(grubPoint, 0o755); err != nil {
		return nil, err
	}
	var err error
	if v.size, err = deviceSize(target.path); err != nil {
		return nil, err
	}
	if err := v.start(); err != nil {
		return nil, err
	}
	v.add(&grubNode{path: "/", mode: unix.S_IFDIR | 0o555})
	if v.fd, err = unix.Open("/dev/fuse", unix.O_RDWR|unix.O_CLOEXEC, 0); err != nil {
		v.stop()
		return nil, fmt.Errorf("/dev/fuse: %w", err)
	}
	options := fmt.Sprintf("fd=%d,rootmode=40000,user_id=0,group_id=0,allow_other", v.fd)
	if err := unix.Mount("grub", mountPoint, "fuse", unix.MS_RDONLY|unix.MS_NOSUID|unix.MS_NODEV, options); err != nil {
		unix.Close(v.fd)
		v.stop()
		return nil, err
	}
	go func() {
		v.serve()
		unix.Close(v.fd)
		v.stop()
		close(v.done)
	}()
	return v, nil
}

func deviceSize(device string) (uint64, error) {
	file, err := os.Open(device)
	if err != nil {
		return 0, err
	}
	defer file.Close()
	size, err := file.Seek(0, 2)
	return uint64(size), err
}

func (v *grubVolume) wait() error {
	select {
	case <-v.done:
		return nil
	case <-time.After(100 * time.Second):
		return errors.New("the driver did not finish")
	}
}

func (v *grubVolume) start() (err error) {
	v.opens = 0
	v.driver, err = startFUSE(grubPoint, "grub-mount", v.device, grubPoint, "--", "-f")
	return err
}

func (v *grubVolume) stop() {
	for _, f := range v.files {
		f.file.Close()
	}
	v.files = nil
	if v.driver == nil {
		return
	}
	if err := unix.Unmount(grubPoint, 0); err != nil {
		unix.Unmount(grubPoint, unix.MNT_DETACH)
	}
	// It always ends with a complaint about itself, and has nothing to save.
	select {
	case <-v.driver.done:
	case <-time.After(5 * time.Second):
		v.driver.kill()
	}
	v.driver = nil
}

// retry runs an operation again with a new driver if the current one is gone.
func (v *grubVolume) retry(operation func() error) error {
	if v.driver != nil {
		err := operation()
		if !errors.Is(err, unix.ENOTCONN) && !errors.Is(err, unix.ECONNABORTED) {
			return err
		}
		log.Print("GRUB's driver crashed, starting it again")
	}
	v.stop()
	if err := v.start(); err != nil {
		log.Print(err)
		return unix.EIO
	}
	return operation()
}

func (v *grubVolume) add(n *grubNode) uint64 {
	v.nodes = append(v.nodes, n)
	id := uint64(len(v.nodes))
	v.byPath[n.path] = id
	return id
}

func (v *grubVolume) node(id uint64) *grubNode {
	if id == 0 || id > uint64(len(v.nodes)) {
		return nil
	}
	return v.nodes[id-1]
}

// find returns the ID of a file, asking GRUB about it the first time.
func (v *grubVolume) find(name string) (uint64, error) {
	if id := v.byPath[name]; id != 0 {
		return id, nil
	}
	var info os.FileInfo
	if err := v.retry(func() (err error) {
		info, err = os.Lstat(grubPoint + name)
		return err
	}); err != nil {
		return 0, err
	}
	n := &grubNode{path: name, mode: unix.S_IFREG | 0o444, size: uint64(info.Size()), mtime: info.ModTime().Unix()}
	if info.IsDir() {
		n.mode, n.size = unix.S_IFDIR|0o555, 0
	}
	return v.add(n), nil
}

func (v *grubVolume) read(id uint64, data []byte, offset int64) (int, error) {
	n := 0
	err := v.retry(func() error {
		file, err := v.open(id)
		if err != nil {
			return err
		}
		for n < len(data) {
			count, err := file.ReadAt(data[n:], offset+int64(n))
			n += count
			if count == 0 || err != nil {
				if err != nil && err.Error() != "EOF" {
					return err
				}
				break
			}
		}
		return nil
	})
	return n, err
}

func (v *grubVolume) open(id uint64) (*os.File, error) {
	for i, f := range v.files {
		if f.node == id {
			v.files = append(append(v.files[:i:i], v.files[i+1:]...), f)
			return f.file, nil
		}
	}
	if v.opens >= maxGrubOpens {
		log.Printf("restarting grub-mount after %d opens", v.opens)
		v.stop()
		if err := v.start(); err != nil {
			return nil, err
		}
	}
	v.opens++
	file, err := os.Open(grubPoint + v.node(id).path)
	if err != nil {
		return nil, err
	}
	if len(v.files) == keepGrubOpen {
		v.files[0].file.Close()
		v.files = v.files[1:]
	}
	v.files = append(v.files, &grubFile{node: id, file: file})
	return file, nil
}

// list returns the names in a folder, always in the same order.
func (v *grubVolume) list(id uint64) ([]string, error) {
	if v.folder == id {
		return v.names, nil
	}
	var names []string
	if err := v.retry(func() error {
		folder, err := os.Open(grubPoint + v.node(id).path)
		if err != nil {
			return err
		}
		defer folder.Close()
		names, err = folder.Readdirnames(-1)
		return err
	}); err != nil {
		return nil, err
	}
	v.folder, v.names = id, names
	return names, nil
}

// The part of the kernel's FUSE protocol that a read-only volume needs.
const (
	fuseLookup      = 1
	fuseForget      = 2
	fuseGetattr     = 3
	fuseRead        = 15
	fuseStatfs      = 17
	fuseInit        = 26
	fuseReaddir     = 28
	fuseInterrupt   = 36
	fuseDestroy     = 38
	fuseBatchForget = 42

	fuseInHeader  = 40
	fuseOutHeader = 16
	fuseMaxPages  = 256 // 1 MiB, as much as the Mac asks for at a time

	fuseAsyncRead         = 1 << 0
	fuseExportSupport     = 1 << 4 // files can be found again by number
	fuseNoOpenSupport     = 1 << 17
	fuseMaxPagesFlag      = 1 << 22
	fuseNoOpendirSupport  = 1 << 24
	fuseProtocolMinor     = 31
	fuseValidity          = 24 * 60 * 60 // seconds the kernel may remember things
	fuseMinimumReadBuffer = 8192
)

var le = binary.LittleEndian

func (v *grubVolume) serve() {
	request := make([]byte, 16*fuseMinimumReadBuffer)
	reply := make([]byte, fuseOutHeader+fuseMaxPages*4096)
	for {
		n, err := unix.Read(v.fd, request)
		switch {
		case err == unix.EINTR || err == unix.EAGAIN || err == unix.ENOENT:
			continue
		case err != nil: // ENODEV once it is unmounted
			if err != unix.ENODEV {
				log.Printf("reading from FUSE: %v", err)
			}
			return
		case n < fuseInHeader:
			continue
		}
		operation := le.Uint32(request[4:])
		switch operation {
		case fuseForget, fuseBatchForget, fuseInterrupt:
			continue // these get no answer
		case fuseDestroy:
			return
		}
		length, err := v.handle(operation, le.Uint64(request[16:]), request[fuseInHeader:n], reply[fuseOutHeader:])
		code := unix.Errno(0)
		if err != nil {
			length = 0
			if !errors.As(err, &code) {
				code = unix.EIO
			}
		}
		le.PutUint32(reply[0:], uint32(fuseOutHeader+length))
		le.PutUint32(reply[4:], uint32(-int32(code)))
		copy(reply[8:16], request[8:16])
		if _, err := unix.Write(v.fd, reply[:fuseOutHeader+length]); err != nil && err != unix.ENOENT {
			log.Printf("answering FUSE: %v", err) // ENOENT: it was interrupted
		}
	}
}

// handle answers one request and returns the length of the answer.
func (v *grubVolume) handle(operation uint32, id uint64, in, out []byte) (int, error) {
	n := v.node(id)
	if n == nil && operation != fuseInit && operation != fuseStatfs {
		return 0, unix.ESTALE
	}
	switch operation {
	case fuseInit:
		clear(out[:64])
		le.PutUint32(out[0:], 7)
		le.PutUint32(out[4:], fuseProtocolMinor)
		le.PutUint32(out[8:], 1<<20) // read ahead
		le.PutUint32(out[12:], le.Uint32(in[12:])&
			(fuseAsyncRead|fuseExportSupport|fuseNoOpenSupport|fuseMaxPagesFlag|fuseNoOpendirSupport))
		le.PutUint32(out[20:], 4096) // largest write
		le.PutUint32(out[24:], 1)    // nanoseconds per clock tick
		le.PutUint16(out[28:], fuseMaxPages)
		return 64, nil

	case fuseLookup:
		name := string(in[:max(0, len(in)-1)])
		child := id
		switch name {
		case ".":
		case "..":
			child = v.byPath[path.Dir(n.path)]
		default:
			var err error
			if child, err = v.find(path.Join(n.path, name)); err != nil {
				return 0, err
			}
		}
		clear(out[:128])
		le.PutUint64(out[0:], child)
		le.PutUint64(out[16:], fuseValidity)
		le.PutUint64(out[24:], fuseValidity)
		v.attributes(child, out[40:])
		return 128, nil

	case fuseGetattr:
		clear(out[:104])
		le.PutUint64(out[0:], fuseValidity)
		v.attributes(id, out[16:])
		return 104, nil

	case fuseRead:
		offset, size := le.Uint64(in[8:]), uint64(le.Uint32(in[16:]))
		if offset >= n.size {
			return 0, nil
		}
		size = min(size, n.size-offset, uint64(len(out)))
		count, err := v.read(id, out[:size], int64(offset))
		if err == nil && uint64(count) < size {
			err = unix.EIO // never pass off a part as the whole
		}
		if err != nil {
			log.Printf("%s: read %d of %d bytes at %d: %v", n.path, count, size, offset, err)
		}
		return count, err

	case fuseReaddir:
		names, err := v.list(id)
		if err != nil {
			return 0, err
		}
		limit := min(int(le.Uint32(in[16:])), len(out))
		length := 0
		for i := int(le.Uint64(in[8:])); i < len(names); i++ {
			size := (24 + len(names[i]) + 7) &^ 7
			if length+size > limit {
				break
			}
			// GRUB follows links, and lists those it cannot follow as well.
			child, err := v.find(path.Join(n.path, names[i]))
			if err != nil {
				if !errors.Is(err, unix.ENOENT) {
					log.Printf("%s: %v", path.Join(n.path, names[i]), err)
				}
				continue
			}
			entry := out[length : length+size]
			clear(entry)
			le.PutUint64(entry[0:], child)
			le.PutUint64(entry[8:], uint64(i+1))
			le.PutUint32(entry[16:], uint32(len(names[i])))
			le.PutUint32(entry[20:], v.node(child).mode>>12)
			copy(entry[24:], names[i])
			length += size
		}
		return length, nil

	case fuseStatfs:
		clear(out[:80])
		le.PutUint64(out[0:], v.size/4096)
		le.PutUint32(out[40:], 4096)
		le.PutUint32(out[44:], 255)
		le.PutUint32(out[48:], 4096)
		return 80, nil
	}
	return 0, unix.ENOSYS // the kernel then does without
}

func (v *grubVolume) attributes(id uint64, out []byte) {
	n := v.node(id)
	le.PutUint64(out[0:], id)
	le.PutUint64(out[8:], n.size)
	le.PutUint64(out[16:], (n.size+511)/512)
	for _, at := range []int{24, 32, 40} { // read, changed, created
		le.PutUint64(out[at:], uint64(n.mtime))
	}
	le.PutUint32(out[60:], n.mode)
	le.PutUint32(out[64:], 1) // links
	le.PutUint32(out[80:], 4096)
}
