// Command mkguest builds the Linux guest that AnyMount boots: an uncompressed
// arm64 kernel image and an initramfs holding only the filesystem drivers, the
// tools that go with them, and the AnyMount agent.
//
// It runs on macOS with nothing but Go installed. Packages come from Alpine
// Linux and are verified against the signing keys committed in guest/keys.
package main

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"debug/elf"
	"encoding/binary"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"os"
	"path"
	"path/filepath"
	"sort"
	"strings"
)

const (
	kernelPackage = "linux-virt"
	zfsPackage    = "zfs-virt" // modules built for exactly that kernel
)

// Packages whose programs or modules end up in the image.
var packages = []string{
	kernelPackage, "musl", "busybox-static", "kmod", "blkid",
	"nfs-utils", "rpcbind",
	"ntfs-3g", "ntfs-3g-progs",
	"e2fsprogs", "btrfs-progs", "xfsprogs", "f2fs-tools",
	"jfsutils", "nilfs-utils", "dosfstools", "exfatprogs",
	"cryptsetup", "lvm2", "device-mapper", "mdadm",
	zfsPackage, "zfs", "bcachefs-tools", "grub-mount",
}

// Dependencies that are only needed by scripts we do not ship.
var skipPackages = map[string]bool{
	"python3": true, "initramfs-generator": true, "linux-firmware-any": true,
	"mkinitfs": true, "lsblk": true, "busybox": true,
}

// Programs copied into the image; the shared libraries they need follow.
var programs = []string{
	"modprobe", "blkid",
	"rpcbind", "rpc.mountd", "rpc.nfsd", "exportfs", "nfsdcld",
	"ntfs-3g.probe", "ntfsfix", "mkntfs",
	"mke2fs", "e2fsck", "mkfs.btrfs", "btrfs", "mkfs.xfs", "xfs_repair",
	"mkfs.f2fs", "fsck.f2fs", "jfs_mkfs", "jfs_fsck", "mkfs.nilfs2",
	"mkfs.fat", "fsck.fat", "mkfs.exfat", "fsck.exfat",
	"cryptsetup", "lvm", "dmsetup", "mdadm",
	"zpool", "zfs", "zdb", "bcachefs", "grub-mount",
}

// Kernel modules to include. An entry ending in "/" takes the whole directory;
// everything they depend on is added automatically.
var modules = []string{
	"kernel/fs/btrfs/", "kernel/fs/erofs/", "kernel/fs/exfat/",
	"kernel/fs/ext4/", "kernel/fs/f2fs/", "kernel/fs/fat/",
	"kernel/fs/fuse/fuse.ko", "kernel/fs/isofs/", "kernel/fs/jfs/",
	"kernel/fs/nfsd/", "kernel/fs/nilfs2/", "kernel/fs/nls/",
	"kernel/fs/ntfs/", "kernel/fs/ntfs3/", "kernel/fs/squashfs/",
	"kernel/fs/udf/", "kernel/fs/xfs/", "kernel/fs/gfs2/", "kernel/fs/ocfs2/",
	"kernel/arch/arm64/crypto/", "kernel/crypto/", "kernel/lib/crypto/",
	"kernel/drivers/md/",
	"kernel/drivers/block/virtio_blk.ko", "kernel/drivers/block/loop.ko",
	"kernel/net/vmw_vsock/vmw_vsock_virtio_transport.ko",
	"kernel/drivers/char/hw_random/virtio-rng.ko",
}

func main() {
	log.SetFlags(0)
	log.SetPrefix("mkguest: ")
	var (
		out    = flag.String("out", "build/guest", "output directory")
		cache  = flag.String("cache", "build/cache", "download cache directory")
		keys   = flag.String("keys", "guest/keys", "directory of trusted Alpine signing keys")
		agent  = flag.String("agent", "", "path to the linux/arm64 agent binary")
		mirror = flag.String("mirror", "https://dl-cdn.alpinelinux.org/alpine", "Alpine mirror")
		branch = flag.String("branch", "v3.25", "Alpine release branch")
	)
	flag.Parse()
	if *agent == "" {
		log.Fatal("-agent is required")
	}
	if err := build(*out, *cache, *keys, *agent, *mirror, *branch); err != nil {
		log.Fatal(err)
	}
}

func build(out, cache, keyDir, agentPath, mirror, branch string) error {
	for _, dir := range []string{out, cache} {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			return err
		}
	}
	keys, err := loadKeys(keyDir)
	if err != nil {
		return err
	}
	repo := &repository{mirror: mirror, branch: branch, arch: "aarch64", cacheDir: cache, keys: keys}
	log.Printf("reading the Alpine %s package index", branch)
	if err := repo.load("main", "community"); err != nil {
		return err
	}
	resolved, err := repo.resolve(packages, skipPackages)
	if err != nil {
		return err
	}
	tree := newTree()
	versions := map[string]string{}
	for _, p := range resolved {
		data, err := repo.fetch(p)
		if err != nil {
			return err
		}
		if err := tree.addTar(data); err != nil {
			return fmt.Errorf("%s: %w", p.name, err)
		}
		versions[p.name] = p.version
	}

	kernel, err := tree.kernelImage()
	if err != nil {
		return err
	}
	agent, err := os.ReadFile(agentPath)
	if err != nil {
		return err
	}
	image, err := tree.initramfs(agent)
	if err != nil {
		return err
	}
	if err := os.WriteFile(filepath.Join(out, "kernel"), kernel, 0o644); err != nil {
		return err
	}
	if err := os.WriteFile(filepath.Join(out, "initrd"), image, 0o644); err != nil {
		return err
	}
	manifest, err := json.MarshalIndent(map[string]any{
		"alpineBranch": branch, "kernel": versions[kernelPackage], "packages": versions,
	}, "", "  ")
	if err != nil {
		return err
	}
	if err := os.WriteFile(filepath.Join(out, "manifest.json"), append(manifest, '\n'), 0o644); err != nil {
		return err
	}
	licenses, err := licenseList(branch, resolved)
	if err != nil {
		return err
	}
	if err := os.WriteFile(filepath.Join(out, "THIRD-PARTY.txt"), []byte(licenses), 0o644); err != nil {
		return err
	}
	log.Printf("kernel %d MiB, initramfs %d MiB", len(kernel)>>20, len(image)>>20)
	return nil
}

// node is a file or symlink from a package.
type node struct {
	mode int64
	link string
	data []byte
}

// tree is the merged content of all packages, keyed by path without a leading
// slash. /bin, /sbin and /lib are folded into /usr, as the guest does.
type tree struct{ nodes map[string]*node }

func newTree() *tree { return &tree{nodes: map[string]*node{}} }

func (t *tree) addTar(data []byte) error {
	tr := tar.NewReader(bytes.NewReader(data))
	for {
		header, err := tr.Next()
		if err == io.EOF {
			return nil
		}
		if err != nil {
			return err
		}
		name := foldUsr(path.Clean(header.Name))
		switch header.Typeflag {
		case tar.TypeReg:
			body, err := io.ReadAll(tr)
			if err != nil {
				return err
			}
			t.nodes[name] = &node{mode: header.Mode & 0o7777, data: body}
		case tar.TypeLink:
			target, ok := t.nodes[foldUsr(path.Clean(header.Linkname))]
			if !ok {
				return fmt.Errorf("hard link %s has no target %s", header.Name, header.Linkname)
			}
			t.nodes[name] = target
		case tar.TypeSymlink:
			t.nodes[name] = &node{link: header.Linkname}
		}
	}
}

func foldUsr(name string) string {
	for _, prefix := range []string{"bin/", "sbin/", "lib/"} {
		if strings.HasPrefix(name, prefix) {
			return "usr/" + name
		}
	}
	return name
}

// find follows symlinks to the regular file behind name.
func (t *tree) find(name string) (string, *node, error) {
	for range 16 {
		n, ok := t.nodes[name]
		if !ok {
			return "", nil, fmt.Errorf("%s is not in any package", name)
		}
		if n.link == "" {
			return name, n, nil
		}
		if strings.HasPrefix(n.link, "/") {
			name = foldUsr(strings.TrimPrefix(path.Clean(n.link), "/"))
		} else {
			name = foldUsr(path.Join(path.Dir(name), n.link))
		}
	}
	return "", nil, fmt.Errorf("%s: too many symlinks", name)
}

// kernelImage unwraps the EFI zboot container. Virtualization.framework only
// boots an uncompressed arm64 Image.
func (t *tree) kernelImage() ([]byte, error) {
	var raw []byte
	for name, n := range t.nodes {
		if strings.HasPrefix(name, "boot/vmlinuz") && n.link == "" {
			raw = n.data
		}
	}
	if raw == nil {
		return nil, errors.New("no kernel in " + kernelPackage)
	}
	if len(raw) > 64 && string(raw[4:8]) == "zimg" {
		offset := binary.LittleEndian.Uint32(raw[8:])
		size := binary.LittleEndian.Uint32(raw[12:])
		if kind := string(bytes.TrimRight(raw[24:32], "\x00")); kind != "gzip" {
			return nil, fmt.Errorf("kernel uses unsupported %s compression", kind)
		}
		if uint64(offset)+uint64(size) > uint64(len(raw)) {
			return nil, errors.New("kernel zboot header is out of range")
		}
		raw = raw[offset : offset+size]
	}
	if len(raw) > 2 && raw[0] == 0x1f && raw[1] == 0x8b {
		members, err := splitGzip(raw)
		if err != nil {
			return nil, fmt.Errorf("unpacking the kernel: %w", err)
		}
		raw = members[0].plain
	}
	if len(raw) < 64 || string(raw[56:60]) != "ARM\x64" {
		return nil, errors.New("the kernel is not an arm64 Image")
	}
	return raw, nil
}

// initramfs assembles the guest root filesystem.
func (t *tree) initramfs(agent []byte) ([]byte, error) {
	var buf bytes.Buffer
	zw, err := gzip.NewWriterLevel(&buf, gzip.BestCompression)
	if err != nil {
		return nil, err
	}
	w := &cpioWriter{w: zw}
	for _, dir := range []string{
		"dev", "etc", "mnt", "proc", "run", "sys", "tmp", "root", "usr", "usr/bin", "usr/lib",
		"var", "var/lib", "var/lib/nfs", "var/lib/nfs/rpc_pipefs", "var/lib/nfs/nfsdcld", "var/lib/nfs/v4recovery",
	} {
		w.dir(dir)
	}
	w.symlink("bin", "usr/bin")
	w.symlink("sbin", "usr/bin")
	w.symlink("lib", "usr/lib")
	w.symlink("usr/sbin", "bin")
	w.symlink("var/run", "../run")
	w.symlink("etc/mtab", "../proc/self/mounts")
	w.charDevice("dev/console", 5, 1)
	w.charDevice("dev/null", 1, 3)
	w.file("init", 0o755, agent)

	w.file("etc/passwd", 0o644, []byte("root:x:0:0:root:/root:/bin/sh\nrpc:x:32:32::/run:/bin/false\nnobody:x:65534:65534::/:/bin/false\n"))
	w.file("etc/group", 0o644, []byte("root:x:0:\nrpc:x:32:\nnobody:x:65534:\n"))
	w.file("etc/hosts", 0o644, []byte("127.0.0.1 localhost\n"))
	w.file("etc/netconfig", 0o644, []byte("udp tpi_clts v inet udp - -\ntcp tpi_cots_ord v inet tcp - -\nlocal tpi_cots_ord - loopback - - -\n"))
	w.file("etc/services", 0o644, []byte("sunrpc 111/tcp rpcbind\nsunrpc 111/udp rpcbind\nnfs 2049/tcp\nmountd 20048/tcp\n"))
	w.file("etc/rpc", 0o644, []byte("portmapper 100000\nnfs 100003\nmountd 100005\n"))
	w.file("etc/protocols", 0o644, []byte("tcp 6 TCP\nudp 17 UDP\n"))
	for _, name := range []string{"etc/lvm/lvm.conf", "etc/mke2fs.conf"} {
		if n, ok := t.nodes[name]; ok {
			w.dir(path.Dir(name))
			w.file(name, 0o644, n.data)
		}
	}

	// Programs and the shared libraries they load.
	libraries := map[string]bool{}
	written := map[string]bool{}
	for _, program := range programs {
		_, n, err := t.findProgram(program)
		if err != nil {
			return nil, err
		}
		if !written[program] {
			written[program] = true
			w.file("usr/bin/"+program, 0o755, n.data)
		}
		if err := t.collectLibraries(program, n.data, libraries); err != nil {
			return nil, err
		}
	}
	for _, library := range sortedKeys(libraries) {
		_, n, err := t.find("usr/lib/" + library)
		if err != nil {
			return nil, err
		}
		w.file("usr/lib/"+library, 0o755, n.data)
	}
	_, busybox, err := t.find("usr/bin/busybox.static")
	if err != nil {
		return nil, err
	}
	w.file("usr/bin/busybox", 0o755, busybox.data)
	w.symlink("usr/bin/sh", "busybox")

	if err := t.addModules(w); err != nil {
		return nil, err
	}
	if err := t.addZFS(w); err != nil {
		return nil, err
	}
	if err := w.close(); err != nil {
		return nil, err
	}
	if err := zw.Close(); err != nil {
		return nil, err
	}
	return buf.Bytes(), nil
}

func (t *tree) findProgram(name string) (string, *node, error) {
	for _, dir := range []string{"usr/bin/", "usr/sbin/"} {
		if _, ok := t.nodes[dir+name]; ok {
			return t.find(dir + name)
		}
	}
	return "", nil, fmt.Errorf("program %s is not in any package", name)
}

func (t *tree) collectLibraries(name string, binary []byte, into map[string]bool) error {
	file, err := elf.NewFile(bytes.NewReader(binary))
	if err != nil {
		return fmt.Errorf("%s: %w", name, err)
	}
	needed, err := file.ImportedLibraries()
	if err != nil {
		return fmt.Errorf("%s: %w", name, err)
	}
	if section := file.Section(".interp"); section != nil {
		interp, err := section.Data()
		if err != nil {
			return err
		}
		needed = append(needed, path.Base(strings.TrimRight(string(interp), "\x00")))
	}
	for _, library := range needed {
		if into[library] {
			continue
		}
		into[library] = true
		_, n, err := t.find("usr/lib/" + library)
		if err != nil {
			return fmt.Errorf("%s needs %w", name, err)
		}
		if err := t.collectLibraries(library, n.data, into); err != nil {
			return err
		}
	}
	return nil
}

// addModules writes the selected kernel modules, their dependencies, and the
// index files modprobe reads.
func (t *tree) addModules(w *cpioWriter) error {
	root := ""
	for name := range t.nodes {
		if strings.HasPrefix(name, "usr/lib/modules/") && strings.HasSuffix(name, "/modules.dep") {
			root = path.Dir(name)
		}
	}
	if root == "" {
		return errors.New("no kernel modules found")
	}
	depends := map[string][]string{}
	for _, line := range strings.Split(string(t.nodes[root+"/modules.dep"].data), "\n") {
		if module, deps, ok := strings.Cut(line, ":"); ok {
			depends[module] = strings.Fields(deps)
		}
	}
	wanted := map[string]bool{}
	var want func(string)
	want = func(module string) {
		if wanted[module] {
			return
		}
		wanted[module] = true
		for _, dep := range depends[module] {
			want(dep)
		}
	}
	for _, pattern := range modules {
		matched := false
		for module := range depends {
			if strings.HasSuffix(pattern, "/") && strings.HasPrefix(module, pattern) ||
				strings.TrimSuffix(module, ".gz") == pattern {
				want(module)
				matched = true
			}
		}
		if !matched {
			log.Printf("note: no kernel module matches %s", pattern)
		}
	}

	dirs := map[string]bool{}
	mkdirs := func(name string) {
		var missing []string
		for dir := path.Dir(name); dir != "usr/lib"; dir = path.Dir(dir) {
			missing = append(missing, dir)
		}
		for i := len(missing) - 1; i >= 0; i-- {
			if !dirs[missing[i]] {
				dirs[missing[i]] = true
				w.dir(missing[i])
			}
		}
	}
	for _, module := range sortedKeys(wanted) {
		n, ok := t.nodes[root+"/"+module]
		if !ok {
			return fmt.Errorf("kernel module %s is missing", module)
		}
		mkdirs(root + "/" + module)
		w.file(root+"/"+module, 0o644, n.data)
	}
	for _, name := range sortedKeys(t.nodes) {
		if path.Dir(name) == root && strings.HasPrefix(path.Base(name), "modules.") {
			mkdirs(name)
			w.file(name, 0o644, t.nodes[name].data)
		}
	}
	return nil
}

func sortedKeys[V any](m map[string]V) []string {
	keys := make([]string, 0, len(m))
	for key := range m {
		keys = append(keys, key)
	}
	sort.Strings(keys)
	return keys
}

// cpioWriter emits the "newc" format the kernel unpacks as its root.
type cpioWriter struct {
	w     io.Writer
	inode uint32
	err   error
}

const (
	modeDir     = 0o040000
	modeFile    = 0o100000
	modeSymlink = 0o120000
	modeChar    = 0o020000
)

func (c *cpioWriter) entry(name string, mode uint32, major, minor uint32, data []byte) {
	if c.err != nil {
		return
	}
	c.inode++
	links := uint32(1)
	if mode&0o170000 == modeDir {
		links = 2
	}
	header := fmt.Sprintf("070701%08X%08X%08X%08X%08X%08X%08X%08X%08X%08X%08X%08X%08X",
		c.inode, mode, 0, 0, links, 0, len(data), 0, 0, major, minor, len(name)+1, 0)
	c.write([]byte(header + name + "\x00"))
	c.pad(len(header) + len(name) + 1)
	c.write(data)
	c.pad(len(data))
}

func (c *cpioWriter) write(data []byte) {
	if c.err == nil {
		_, c.err = c.w.Write(data)
	}
}

func (c *cpioWriter) pad(written int) { c.write(make([]byte, (4-written%4)%4)) }

func (c *cpioWriter) dir(name string) { c.entry(name, modeDir|0o755, 0, 0, nil) }
func (c *cpioWriter) file(name string, mode uint32, data []byte) {
	c.entry(name, modeFile|mode, 0, 0, data)
}
func (c *cpioWriter) symlink(name, target string) {
	c.entry(name, modeSymlink|0o777, 0, 0, []byte(target))
}
func (c *cpioWriter) charDevice(name string, major, minor uint32) {
	c.entry(name, modeChar|0o600, major, minor, nil)
}

func (c *cpioWriter) close() error {
	c.entry("TRAILER!!!", 0, 0, 0, nil)
	return c.err
}
