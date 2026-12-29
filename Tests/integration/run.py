#!/usr/bin/env python3
"""End-to-end tests: real block devices, real guests, real mounts.

For each filesystem this creates an image, attaches it as a disk, mounts it,
works on it the way people and programs do, and then proves that the data
survived a remount and that the filesystem's own checker finds no damage.

    Tests/integration/run.py [--jobs N] [name ...]
"""
import argparse
import concurrent.futures
import errno
import fcntl
import glob
import gzip
import hashlib
import json
import lzma
import mmap
import os
import plistlib
import random
import re
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import time
import traceback
import unicodedata
import uuid
import zlib

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
TOOL = os.environ.get("ANYMOUNT", os.path.join(ROOT, ".build/debug/anymount"))
os.environ.setdefault("ANYMOUNT_GUEST_DIR", os.path.join(ROOT, "build/guest"))

UNIX = {"links", "modes", "emoji"}
FORMATS = {  # name: (image size, features)
    "ext4": ("300m", UNIX), "ext3": ("300m", UNIX), "ext2": ("300m", UNIX),
    "btrfs": ("400m", UNIX), "xfs": ("400m", UNIX), "f2fs": ("400m", UNIX),
    "jfs": ("300m", {"links", "modes"}), "nilfs2": ("400m", UNIX), "ntfs": ("300m", {"links", "emoji"}),
    "zfs": ("450m", UNIX),
    "gfs2": (None, UNIX), "ocfs2": (None, UNIX),  # from fixtures
    "exfat": ("300m", {"emoji"}), "fat32": ("300m", {"emoji"}),
}
NO_CHECKER = {"nilfs2", "gfs2", "ocfs2"}


def run(*argv, stdin=None, ok=True, timeout=30, env=None):
    try:
        done = subprocess.run(argv, input=stdin, capture_output=True, text=True, timeout=timeout, env=env)
    except subprocess.TimeoutExpired:
        raise AssertionError(f"{' '.join(argv)} took over {timeout} s\n{stuck_processes()}") from None
    if ok and done.returncode != 0:
        raise AssertionError(f"{' '.join(argv)} failed ({done.returncode}): {done.stdout}{done.stderr}")
    return done


def stuck_processes():
    """Stack samples of everything of ours that is still running."""
    report = []
    pids = subprocess.run(["pgrep", "-f", TOOL + "|mount_nfs|anymount __serve"], capture_output=True, text=True)
    for pid in pids.stdout.split():
        command = subprocess.run(["ps", "-o", "command=", "-p", pid], capture_output=True, text=True).stdout.strip()
        sample = subprocess.run(["sample", pid, "1", "-mayDie"], capture_output=True, text=True).stdout
        frames = [line for line in sample.splitlines() if "(in " in line and "libsystem_pthread" not in line]
        report.append(f"--- {pid} {command}\n" + "\n".join(frames[:60]))
    return "\n".join(report)


def tool(*argv, **kwargs):
    return run(TOOL, *argv, **kwargs)


def expect_failure(text, *argv, **kwargs):
    done = tool(*argv, ok=False, **kwargs)
    output = done.stdout + done.stderr
    assert done.returncode != 0, f"{argv} should have failed: {output}"
    assert text in output, f"expected {text!r} in: {output}"


class Disk:
    """A disk image attached as a block device, the way a USB drive appears."""

    def __init__(self, image, *options, automount=False):
        argv = ["hdiutil", "attach", "-imagekey", "diskimage-class=CRawDiskImage", image, *options]
        self.name = run(*argv, *([] if automount else ["-nomount"])).stdout.split()[0].removeprefix("/dev/")

    def __enter__(self):
        return self.name

    def unplug(self):
        """Makes the disk vanish while in use, by ending the process behind it."""
        images = plistlib.loads(run("hdiutil", "info", "-plist").stdout.encode())["images"]
        [helper] = [image["hdid-pid"] for image in images
                    if any(entity["dev-entry"] == f"/dev/{self.name}" for entity in image["system-entities"])]
        os.kill(helper, signal.SIGKILL)
        self.name = None

    def __exit__(self, error, *_):
        if self.name is None:
            return
        if error is not None:  # a failed test leaves its volume mounted
            tool("unmount", self.name, "--force", ok=False)
        for _ in range(20):
            if run("hdiutil", "detach", self.name, ok=False).returncode == 0:
                return
            time.sleep(0.5)
        run("hdiutil", "detach", "-force", self.name, ok=False)


def image_in(work):
    """A path no other test uses, since "list" shows only the file name."""
    return f"{work}/{os.path.basename(work)}.img"


def blank(work, *names, megabytes):
    paths = [f"{work}/{os.path.basename(work)}-{name}.img" for name in names]
    for path in paths:
        with open(path, "wb") as f:
            f.truncate(megabytes << 20)
    return paths


def fixture(name, image):
    """Unpacks a disk that the guest has no program to create.

    They were made in Debian 12 with makefs (UFS), hfsutils, genromfs, and the
    mkfs programs of the others, whose files Linux 6.1 then wrote. "ocfs2" and
    "gfs2" are empty, "ocfs2-cluster" is set up for several servers, and
    "ufs1be" has the byte order of Sparc.
    """
    with lzma.open(f"{ROOT}/Tests/integration/fixtures/{name}.img.xz") as source, open(image, "wb") as f:
        while chunk := source.read(1 << 20):
            if any(chunk):
                f.write(chunk)
            else:
                f.seek(len(chunk), os.SEEK_CUR)
        f.truncate()


def lay_out(work, images, script):
    """Prepares disks with a shell script run as root inside the guest.

    It boots the normal guest with the script layered on top, which hands over
    to the agent when done. That gives us RAID, LVM and the like without needing
    a Linux machine to make them.
    """
    guest, overlay = f"{work}/guest", f"{work}/overlay"
    os.makedirs(guest, exist_ok=True)
    os.makedirs(overlay, exist_ok=True)
    init = f"""#!/bin/sh
export PATH=/usr/bin
b=busybox
$b mount -t proc proc /proc; $b mount -t sysfs sys /sys; $b mount -t devtmpfs dev /dev
for m in virtio_blk virtio_rng dm_mod dm_crypt raid1 ext4 xfs btrfs fuse; do modprobe $m; done
C='activation{{udev_sync=0 udev_rules=0}} devices{{obtain_device_list_from_udev=0 use_devicesfile=0}}'
seed() {{ $b mount $1 /mnt && echo $2 > /mnt/hello; $b umount /mnt; }}
( set -ex
{script}
)
[ $? = 0 ] && echo LAID OUT > /dev/console
exec /agent
"""
    with open(f"{overlay}/init", "w") as f:
        f.write(init)
    os.chmod(f"{overlay}/init", 0o755)
    shutil.copy(f"{ROOT}/build/agent", f"{overlay}/agent")
    os.chmod(f"{overlay}/agent", 0o755)
    archive = subprocess.run(["cpio", "-o", "-H", "newc"], cwd=overlay, input=b"init\nagent\n", capture_output=True).stdout
    source = os.environ["ANYMOUNT_GUEST_DIR"]
    shutil.copy(f"{source}/kernel", guest)
    with open(f"{source}/initrd", "rb") as base, open(f"{guest}/initrd", "wb") as out:
        out.write(base.read() + gzip.compress(archive, 1))
    # Mounting may or may not succeed here; the layout is what counts.
    top = f"{work}/setup"
    tool("mount", *images, "--at", top, "--no-browse", ok=False, stdin="", env={**os.environ, "ANYMOUNT_GUEST_DIR": guest})
    if os.path.ismount(top):
        tool("unmount", top)
    first = images[0]
    log_name = f"image-{hashlib.sha256(first.encode()).hexdigest()[:12]}" if first.startswith("/") else first
    with open(os.path.expanduser(f"~/.anymount/logs/{log_name}.log")) as f:
        log = f.read()
    assert "LAID OUT" in log, f"preparing the disks failed:\n{log}"


def write_gpt(path, partitions):
    """Writes a partition table: [(type GUID, first MiB, size in MiB), ...]."""
    sectors = os.path.getsize(path) // 512
    entries = b""
    for index, (kind, first, size) in enumerate(partitions):
        start = first * 2048
        entries += struct.pack("<16s16sQQQ72s", uuid.UUID(kind).bytes_le, uuid.UUID(int=index + 1).bytes_le,
                               start, start + size * 2048 - 1, 0, f"part{index + 1}".encode("utf-16-le"))
    entries = entries.ljust(128 * 128, b"\0")

    def head(own, other, table):
        def pack(crc):
            return struct.pack("<8sIIIIQQQQ16sQIII", b"EFI PART", 0x10000, 92, crc, 0, own, other, 34, sectors - 34,
                               uuid.UUID(int=99).bytes_le, table, 128, 128, zlib.crc32(entries))
        return pack(zlib.crc32(pack(0))).ljust(512, b"\0")

    protective = bytes(446) + struct.pack("<B3sB3sII", 0, b"\0\2\0", 0xEE, b"\xff" * 3, 1, sectors - 1)
    with open(path, "r+b") as f:
        f.write(protective.ljust(510, b"\0") + b"\x55\xaa" + head(1, sectors - 1, 2) + entries)
        f.seek((sectors - 33) * 512)
        f.write(entries + head(sectors - 1, 1, sectors - 33))


def check_hello(target, top, want, *options, **kwargs):
    """Mounts, reads the marker, writes, and unmounts."""
    tool("mount", *target, "--at", top, "--no-browse", *options, **kwargs)
    with open(f"{top}/hello") as f:
        assert f.read().strip() == want
    with open(f"{top}/written", "w") as f:
        f.write("ok")
    tool("unmount", top)


def digest(path):
    sha = hashlib.sha256()
    with open(path, "rb") as f:
        while chunk := f.read(1 << 20):
            sha.update(chunk)
    return sha.hexdigest()


def populate(top, features):
    """Exercises the volume and returns {relative path: sha256}."""
    rng = random.Random(7)
    files = {}

    def put(name, data):
        path = os.path.join(top, name)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "wb") as f:
            f.write(data)
        files[name] = hashlib.sha256(data).hexdigest()

    put("empty", b"")
    for i in range(200):
        put(f"many/{i % 10}/file {i}.txt", rng.randbytes(rng.randrange(1, 20000)))
    put("large.bin", rng.randbytes(48 << 20))
    # JFS stores 16-bit characters and has no room for emoji.
    put("unicode/Ünïcödé 写真" + (" 🎉" if "emoji" in features else "") + ".txt", "é".encode())
    put("unicode/" + unicodedata.normalize("NFD", "décomposé.txt"), b"nfd")
    files["unicode/" + unicodedata.normalize("NFC", "décomposé.txt")] = files.pop(
        "unicode/" + unicodedata.normalize("NFD", "décomposé.txt"))
    put("long/" + "n" * 200 + ".txt", b"long name")

    # Replace a file the way editors save: write beside it, then rename over it.
    put("document.txt", b"old")
    put("document.tmp", b"new contents")
    os.replace(f"{top}/document.tmp", f"{top}/document.txt")
    files["document.txt"] = files.pop("document.tmp")

    # Overwrite in the middle, append, and truncate.
    put("edited.bin", bytes(300000))
    with open(f"{top}/edited.bin", "r+b") as f:
        f.seek(150000)
        f.write(b"middle")
        f.seek(0, os.SEEK_END)
        f.write(b"end")
        f.truncate(300002)
        f.flush()
        os.fsync(f.fileno())
    expected = bytearray(300002)
    expected[150000:150006], expected[300000:] = b"middle", b"en"
    files["edited.bin"] = hashlib.sha256(expected).hexdigest()

    # Databases and compilers write through memory maps.
    put("mapped.bin", bytes(1 << 20))
    with open(f"{top}/mapped.bin", "r+b") as f, mmap.mmap(f.fileno(), 0) as m:
        m[500000:500006] = b"mapped"
        m.flush()
    expected = bytearray(1 << 20)
    expected[500000:500006] = b"mapped"
    files["mapped.bin"] = hashlib.sha256(expected).hexdigest()

    with open(f"{top}/empty", "rb") as f:
        fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)

    # Rename a folder, delete another.
    os.rename(f"{top}/many/3", f"{top}/many/three")
    for name in [n for n in files if n.startswith("many/3/")]:
        files["many/three" + name[len("many/3"):]] = files.pop(name)
    shutil.rmtree(f"{top}/many/4")
    for name in [n for n in files if n.startswith("many/4/")]:
        del files[name]
    try:
        os.rmdir(f"{top}/many/5")
        raise AssertionError("removed a folder that was not empty")
    except OSError as error:
        assert error.errno == errno.ENOTEMPTY, error

    if "links" in features:
        os.symlink("document.txt", f"{top}/link")
        os.link(f"{top}/document.txt", f"{top}/hard")
        files["link"] = files["hard"] = files["document.txt"]
    if "modes" in features:
        put("script.sh", b"#!/bin/sh\n")
        os.chmod(f"{top}/script.sh", 0o750)

    old = 1_000_000_000
    os.utime(f"{top}/document.txt", (old, old))
    return files


def verify(top, files, features):
    listed = set()
    for folder, _, names in os.walk(top):
        for name in names:
            path = os.path.relpath(os.path.join(folder, name), top)
            if not name.startswith("._") and not re.match(r"(\.nilfs|lost\+found|\.fseventsd|\.Spotlight|\.Trash)", path):
                listed.add(unicodedata.normalize("NFC", path))
    assert listed == set(files), f"listing differs: {sorted(listed ^ set(files))[:5]}"
    for name, want in files.items():
        assert digest(os.path.join(top, name)) == want, f"{name} changed"
    assert os.stat(f"{top}/document.txt").st_mtime == 1_000_000_000, "modification time was lost"
    if "links" in features:
        assert os.readlink(f"{top}/link") == "document.txt"
        assert os.stat(f"{top}/hard").st_nlink == 2
    if "modes" in features:
        assert os.stat(f"{top}/script.sh").st_mode & 0o777 == 0o750


# What Finder and document-based apps ask before they let you do something, and
# how they save: all through Foundation, which has its own ideas about access.
FOUNDATION = """
ObjC.import('Foundation')
function run([top]) {
    const fm = $.NSFileManager.defaultManager, path = top + '/app document.txt', failed = []
    const check = (what, ok) => { if (!ok) failed.push(what) }
    const save = (text, atomically) => $(text).writeToFileAtomicallyEncodingError(path, atomically, 4, null)
    const load = () => ObjC.unwrap($.NSString.stringWithContentsOfFileEncodingError(path, 4, null))
    check('create', save('one', false))
    check('save atomically', save('two', true) && load() === 'two')
    check('readable', fm.isReadableFileAtPath(path))
    check('writable', fm.isWritableFileAtPath(path))
    check('deletable', fm.isDeletableFileAtPath(path))
    check('folder writable', fm.isWritableFileAtPath(top))
    $('three').writeToFileAtomicallyEncodingError(top + '/app draft.txt', false, 4, null)
    check('replace item', fm.replaceItemAtURLWithItemAtURLBackupItemNameOptionsResultingItemURLError(
        $.NSURL.fileURLWithPath(path), $.NSURL.fileURLWithPath(top + '/app draft.txt'), $(), 0, null, null)
        && load() === 'three')
    check('copy', fm.copyItemAtPathToPathError(path, top + '/app copy.txt', null))
    check('move', fm.moveItemAtPathToPathError(top + '/app copy.txt', top + '/app moved.txt', null))
    check('delete', fm.removeItemAtPathError(top + '/app moved.txt', null) && fm.removeItemAtPathError(path, null))
    return failed.length ? 'failed: ' + failed.join(', ') : 'ok'
}
"""


def program(work):
    """A small compiled program with a library beside it."""
    folder = f"{work}/program"
    os.makedirs(folder)
    with open(f"{folder}/lib.c", "w") as f:
        f.write("int answer(void) { return 42; }\n")
    with open(f"{folder}/main.c", "w") as f:
        f.write('#include <stdio.h>\nint answer(void);\nint main(void) { printf("%d\\n", answer()); }\n')
    run("cc", "-dynamiclib", "-o", f"{folder}/libanswer.dylib", f"{folder}/lib.c", "-install_name", "@rpath/libanswer.dylib")
    run("cc", "-o", f"{folder}/main", f"{folder}/main.c", f"{folder}/libanswer.dylib", "-rpath", "@executable_path")
    return folder


def use(top, work):
    """Runs programs from the volume and works on it like Mac apps do."""
    with open(f"{top}/run me.sh", "w") as f:
        f.write('#!/bin/sh\necho "ran $1"\n')
    os.chmod(f"{top}/run me.sh", 0o755)
    assert os.access(f"{top}/run me.sh", os.R_OK | os.W_OK | os.X_OK), "a script is not executable"
    assert run(f"{top}/run me.sh", "here").stdout == "ran here\n"

    source = program(work)
    shutil.copytree(source, f"{top}/program")
    assert run(f"{top}/program/main").stdout == "42\n"
    # Compile on the volume itself, then run the result.
    run("cc", "-o", f"{top}/program/again", f"{top}/program/main.c", f"{top}/program/libanswer.dylib", "-rpath", "@executable_path")
    assert run(f"{top}/program/again").stdout == "42\n"

    done = run("osascript", "-l", "JavaScript", "-e", FOUNDATION, top)
    assert done.stdout == "ok\n", done.stdout + done.stderr

    run("sed", "-i", "", "s/ran/did/", f"{top}/run me.sh")
    assert run(f"{top}/run me.sh", "it").stdout == "did it\n", "not executable after an edit"

    repository = f"{top}/repository"
    git = ["git", "-C", repository, "-c", "user.name=t", "-c", "user.email=t@example.invalid", "-c", "commit.gpgsign=false"]
    # git refuses to work in a folder that seems to belong to somebody else.
    assert os.stat(top).st_uid == os.stat(f"{top}/run me.sh").st_uid == os.getuid()
    run("git", "init", "-q", repository)
    for text in ("one", "two"):
        with open(f"{repository}/file", "w") as f:
            f.write(text)
        run(*git, "add", ".")
        run(*git, "commit", "-qm", text)
    assert run(*git, "log", "--format=%s").stdout == "two\none\n"
    assert run(*git, "status", "--porcelain").stdout == ""
    for name in ("program", "repository"):
        shutil.rmtree(f"{top}/{name}")
    os.remove(f"{top}/run me.sh")
    shutil.rmtree(source)


def filesystem_test(name, *mount_options):
    size, features = FORMATS[name]
    native = name in ("fat32", "exfat") and not mount_options

    def test(work):
        image, top = image_in(work), f"{work}/mnt"
        if size:
            tool("create", image, "--size", size, "--fs", name, "--label", "TESTDISK")
        else:
            fixture(name, image)
        with Disk(image) as disk:
            tool("mount", disk, "--at", top, "--no-browse", *mount_options)
            files = populate(top, features)
            verify(top, files, features)
            use(top, work)
            free = shutil.disk_usage(top)
            assert 200 << 20 < free.total < 420 << 20, f"odd capacity {free}"
            tool("unmount", disk)
            assert not os.path.ismount(top)

            tool("mount", disk, "--at", top, "--no-browse", "--read-only", *mount_options)
            verify(top, files, features)
            try:
                open(f"{top}/new", "w").close()
                raise AssertionError("wrote to a read-only mount")
            except OSError as error:
                assert error.errno == errno.EROFS, error
            tool("unmount", disk)
            if name == "fat32" and native:
                # macOS 27.3's FAT driver itself writes a duplicate "._" entry
                # here. Apple's checker accepts it, Linux's does not.
                run("fsck_msdos", "-n", f"/dev/r{disk}")
            elif name not in NO_CHECKER:
                tool("check", disk)

    return test


def test_encrypted(work):
    """LUKS2: wrong and missing passphrases are refused, the right one works."""
    secret = "pass " + os.urandom(8).hex()
    image, top = image_in(work), f"{work}/mnt"
    tool("create", image, "--size", "200m", "--fs", "ext4", "--encrypt", "--passphrase-stdin", stdin=secret + "\n")
    with open(image, "rb") as f:
        assert f.read(4) == b"LUKS"
    with Disk(image) as disk:
        expect_failure("not correct", "mount", disk, "--at", top, "--passphrase-stdin", stdin="wrong\n")
        expect_failure("passphrase", "mount", disk, "--at", top, stdin="")
        tool("mount", disk, "--at", top, "--no-browse", "--passphrase-stdin", stdin=secret + "\n")
        processes = run("ps", "-axwwo", "command").stdout
        assert secret not in processes, "the passphrase shows in the process list"
        with open(f"{top}/secret", "w") as f:
            f.write("s")
        tool("unmount", disk)
        tool("check", disk, "--passphrase-stdin", stdin=secret + "\n")


def test_image_file(work):
    """An image mounts without attaching it, and only once."""
    image, top = f"{work}/disk image.img", f"{work}/mnt point"
    tool("create", image, "--size", "200m", "--fs", "btrfs")
    expect_failure("File exists", "create", image, "--size", "200m", "--fs", "ext4")
    tool("mount", image, "--at", top, "--no-browse")
    expect_failure("already mounted", "mount", image)
    expect_failure("Unmount it first", "check", image)
    assert "disk image.img" in tool("list").stdout
    tool("unmount", image)
    assert not os.path.exists(top), "the mount folder was left behind"


def test_native_image(work):
    """An image macOS can mount itself is attached, and detached afterwards."""
    image, top = image_in(work), f"{work}/mnt"
    tool("create", image, "--size", "100m", "--fs", "exfat", "--label", "Native")
    tool("mount", image, "--at", top, "--no-browse")
    with open(f"{top}/f", "w") as f:
        f.write("native")
    expect_failure("already mounted", "mount", image)
    tool("unmount", image)
    assert image not in run("hdiutil", "info").stdout, "the image is still attached"
    tool("check", image)


def read_tree(top):
    names = {}
    for folder, _, files in os.walk(top):
        for name in files:
            if not name.startswith("._"):
                path = os.path.join(folder, name)
                with open(path, "rb") as f:
                    names[unicodedata.normalize("NFC", os.path.relpath(path, top))] = f.read()
    return names


def test_compressed(work):
    """SquashFS and EROFS, read-only by design. The fixtures come from Linux."""
    top = f"{work}/mnt"
    expected = {"hello": b"hello\n", "folder/Ünï 🙂": b"inner\n",
                "numbers": "".join(f"{i}\n" for i in range(1, 100001)).encode()}
    for name in ("squashfs", "erofs"):
        image = f"{work}/{name}.img"
        with gzip.open(f"{ROOT}/Tests/integration/fixtures/{name}.img.gz") as source, open(image, "wb") as f:
            f.write(source.read())
        assert "read-only" in tool("mount", image, "--at", top, "--no-browse").stdout
        assert read_tree(top) == expected, f"{name}: {list(read_tree(top))}"
        tool("unmount", image)


def test_old_formats(work):
    """Formats that can only be read, through GRUB."""
    top = f"{work}/mnt"
    numbers = "".join(f"{i}\n" for i in range(1, 100001)).encode()
    for name in ("ufs1", "ufs2", "hfs", "minix1", "minix2", "minix3", "reiserfs", "romfs"):
        image = f"{work}/{os.path.basename(work)}-{name}.img"
        fixture(name, image)
        assert "read-only" in tool("mount", image, "--at", top, "--no-browse").stdout
        inner = "folder/inner" if name == "hfs" or name.startswith("minix") else "folder/Ünï 🙂"
        expected = {"hello": b"hello\n", inner: b"inner\n", "numbers": numbers}
        if name not in ("hfs", "ufs1", "ufs2"):  # HFS has no links, those of UFS cannot be followed
            expected["link"] = b"hello\n"
        assert read_tree(top) == expected, f"{name}: {list(read_tree(top))}"
        with open(f"{top}/numbers", "rb") as f:
            f.seek(400_001)
            assert f.read(1000) == numbers[400_001:401_001], name
        try:
            open(f"{top}/new", "w").close()
            raise AssertionError(f"wrote to {name}")
        except OSError as error:
            assert error.errno == errno.EROFS, error
        tool("unmount", image)


def test_cluster(work):
    """OCFS2 that belongs to a cluster can be read, but not written to."""
    image, top = image_in(work), f"{work}/mnt"
    fixture("ocfs2-cluster", image)
    before = digest(image)
    done = tool("mount", image, "--at", top, "--no-browse")
    assert "read-only" in done.stdout and "cluster" in done.stdout + done.stderr, done
    tool("unmount", image)
    assert digest(image) == before, "the disk was written to"


def test_iso(work):
    top, source = f"{work}/mnt", f"{work}/source"
    os.makedirs(f"{source}/folder")
    files = {"hello": b"hello\n", "folder/Ünï 🙂": b"inner\n", "big": os.urandom(3 << 20)}
    for name, data in files.items():
        with open(f"{source}/{name}", "wb") as f:
            f.write(data)
    image = f"{work}/plain.iso"
    run("hdiutil", "makehybrid", "-quiet", "-iso", "-joliet", "-o", image, source)

    # The way Linux installers are made: also a partitioned disk, for USB sticks.
    hybrid = f"{work}/hybrid.iso"
    shutil.copy(image, hybrid)
    with open(hybrid, "r+b") as f:
        f.seek(446)
        f.write(struct.pack("<B3sB3sII", 0x80, b"\0\2\0", 0x17, b"\xff\xff\xff", 0, os.path.getsize(image) // 512))
        f.seek(510)
        f.write(b"\x55\xaa")

    for path in (image, hybrid):
        assert "read-only" in tool("mount", path, "--at", top, "--no-browse").stdout
        assert read_tree(top) == files, f"{path}: {list(read_tree(top))}"
        tool("unmount", path)
        assert path not in run("hdiutil", "info").stdout, f"{path} is still attached"
        done = tool("mount", path, "--linux", "--at", top, "--no-browse")
        assert "read-only" in done.stdout and "may be missing" in done.stderr, done
        assert read_tree(top)["big"] == files["big"]
        tool("unmount", path)


def test_udf(work):
    image, top = image_in(work), f"{work}/mnt"
    blank_image = blank(work, "udf", megabytes=200)[0]
    os.rename(blank_image, image)
    with Disk(image) as disk:
        run("/sbin/newfs_udf", "-v", "Disc", "-r", "2.01", f"/dev/{disk}")
    files = {"Ünï 🙂": b"hi", "folder/big": os.urandom(30 << 20)}
    with Disk(image) as disk:
        assert "read-only" not in tool("mount", disk, "--at", top, "--no-browse").stdout
        os.mkdir(f"{top}/folder")
        for name, data in files.items():
            with open(f"{top}/{name}", "wb") as f:
                f.write(data)
        use(top, work)
        tool("unmount", disk)
        run("/sbin/fsck_udf", "-n", f"/dev/{disk}")
        for options in ([], ["--linux"]):
            done = tool("mount", disk, "--at", top, "--no-browse", *options)
            assert ("read-only" in done.stdout) == bool(options), done
            assert read_tree(top) == files, f"{options}: {list(read_tree(top))}"
            tool("unmount", disk)


def test_raid(work):
    """A two-disk mirror, whole and with a member missing."""
    images, top = blank(work, "a", "b", megabytes=150), f"{work}/mnt"
    lay_out(work, images, """
mdadm --create /dev/md77 --run --metadata=1.2 --level=1 --raid-devices=2 /dev/vda /dev/vdb
mke2fs -q -t ext4 -L Mirror /dev/md77; seed /dev/md77 raid; mdadm --stop /dev/md77""")
    check_hello(images, top, "raid")
    expect_failure("RAID", "mount", images[0])


def test_btrfs_pool(work):
    """A Btrfs filesystem that spans two disks."""
    images, top = blank(work, "a", "b", megabytes=300), f"{work}/mnt"
    lay_out(work, images, """
mkfs.btrfs -q -f -L Pool -d raid1 -m raid1 /dev/vda /dev/vdb; btrfs device scan; seed /dev/vda pool""")
    check_hello(images, top, "pool")
    expect_failure("more disks", "mount", images[0])


def test_bcachefs(work):
    """Read-only: a filesystem on two disks, and one that was not closed."""
    images, top = blank(work, "a", "b", megabytes=300), f"{work}/mnt"
    lay_out(work, images, """
bcachefs format -q --replicas=2 -L Pool /dev/vda /dev/vdb
bcachefs fusemount -f /dev/vda:/dev/vdb /mnt & $b sleep 3; echo pool > /mnt/hello; $b umount /mnt; wait""")
    before = [digest(image) for image in images]
    assert "read-only" in tool("mount", *images, "--at", top, "--no-browse").stdout
    assert read_tree(top) == {"hello": b"pool\n"}
    tool("unmount", images[0])
    expect_failure("more disks", "mount", images[0])
    tool("check", *images)
    # A disk that cannot be written to at all, such as a locked SD card.
    tool("mount", *images, "--at", top, "--no-browse", "--read-only")
    assert read_tree(top) == {"hello": b"pool\n"}
    tool("unmount", images[0])

    [open_one] = blank(work, "c", megabytes=300)
    lay_out(work, [open_one], """
bcachefs format -q /dev/vda; bcachefs fusemount -f /dev/vda /mnt & $b sleep 2
$b mkdir /mnt/folder; echo open | $b dd of=/mnt/folder/file conv=fsync; $b cp /usr/bin/busybox /mnt/big; $b sleep 3
$b killall -9 bcachefs; $b umount -l /mnt""")
    before.append(digest(open_one))
    tool("mount", open_one, "--at", top, "--no-browse")
    files = read_tree(top)
    assert files["folder/file"] == b"open\n" and len(files["big"]) > 500_000, list(files)
    tool("unmount", open_one)

    # Inside LUKS, which can only be closed once nothing is left above it.
    [locked] = blank(work, "d", megabytes=300)
    lay_out(work, [locked], """
printf secret | cryptsetup luksFormat -q --type luks2 --pbkdf-memory 65536 /dev/vda -
printf secret | cryptsetup open /dev/vda box -; bcachefs format -q /dev/mapper/box
bcachefs fusemount -f /dev/mapper/box /mnt & $b sleep 2; echo locked > /mnt/hello; $b umount /mnt; wait; cryptsetup close box""")
    tool("mount", locked, "--at", top, "--no-browse", "--passphrase-stdin", stdin="secret\n")
    assert read_tree(top) == {"hello": b"locked\n"}
    tool("unmount", locked)
    assert [digest(image) for image in (*images, open_one)] == before, "a disk was written to"


ZFS = "$b insmod /usr/lib/zfs/spl.ko; $b insmod /usr/lib/zfs/zfs.ko\n"


def test_zfs_pool(work):
    """A ZFS mirror with a missing disk, and a pool that needs all of them."""
    top = f"{work}/mnt"
    mirror, stripe = blank(work, "a", "b", megabytes=200), blank(work, "c", "d", megabytes=200)
    for images, kind in ((mirror, "mirror"), (stripe, "")):
        lay_out(work, images, ZFS + f"""zpool create -f -O mountpoint=legacy -o cachefile=none tank {kind} /dev/vda /dev/vdb
$b mount -t zfs tank /mnt; echo pool > /mnt/hello; $b umount /mnt; zpool sync; zpool export tank""")
        check_hello(images, top, "pool")
        tool("check", *images)
    check_hello(mirror[1:], top, "pool")
    check_hello(mirror, top, "pool")
    expect_failure("more disks", "mount", stripe[0])


def test_zfs_datasets(work):
    """Several datasets, one of them encrypted, chosen by name."""
    images, top = blank(work, "a", megabytes=300), f"{work}/mnt"
    secret = "correct horse"
    lay_out(work, images, ZFS + f"""zpool create -f -O mountpoint=none -o cachefile=none tank /dev/vda
zfs create -o mountpoint=legacy tank/home; zfs create -o mountpoint=legacy -o readonly=on tank/fixed
echo '{secret}' | zfs create -o mountpoint=legacy -o encryption=on -o keyformat=passphrase tank/vault
for n in home vault; do $b mount -t zfs tank/$n /mnt; echo $n > /mnt/hello; $b umount /mnt; done; zpool export tank""")
    expect_failure("tank/home", "mount", images[0])
    check_hello(images, top, "home", "--volume", "tank/home")
    vault = ["mount", images[0], "--at", top, "--no-browse", "--volume", "tank/vault"]
    expect_failure("passphrase", *vault, stdin="")
    expect_failure("not correct", *vault, "--passphrase-stdin", stdin="wrong horse\n")
    check_hello(images, top, "vault", "--volume", "tank/vault", "--passphrase-stdin", stdin=secret + "\n")
    expect_failure("tank/vault", "mount", images[0], "--volume", "nope")
    # ZFS puts a partition table on a disk that it gets as a whole.
    with Disk(images[0]) as disk:
        assert re.search(rf"{disk}s1 .*ZFS", tool("list").stdout)
        check_hello([f"{disk}s1"], top, "home", "--volume", "tank/home")


def test_damage(work):
    """The checker notices damage to filesystems that keep checksums."""
    for name in ("zfs", "btrfs"):
        image, top = f"{work}/{os.path.basename(work)}-{name}.img", f"{work}/{name}"
        tool("create", image, "--size", "300m", "--fs", name)
        tool("mount", image, "--at", top, "--no-browse")
        for i in range(300):
            os.makedirs(f"{top}/{i}")
            with open(f"{top}/{i}/file", "wb") as f:
                f.write(os.urandom(2000))
        tool("unmount", image)
        tool("check", image)
        # Enough of it that the second copy of some metadata is hit too. The ends
        # stay whole, where the superblocks are.
        with open(image, "r+b") as f:
            for offset in range(8 << 20, 290 << 20, 64 << 10):
                f.seek(offset)
                if any(block := f.read(40 << 10)):
                    f.seek(offset)
                    f.write(bytes(b ^ 0xFF for b in block))
        done = tool("check", image, ok=False)
        assert done.returncode != 0, f"{name}: damage went unnoticed: {done.stdout}"


def test_lvm(work):
    """An LVM group with two volumes, chosen by name or label."""
    images, top = blank(work, "a", megabytes=400), f"{work}/mnt"
    lay_out(work, images, """
lvm pvcreate --config "$C" /dev/vda; lvm vgcreate --config "$C" am-test /dev/vda
lvm lvcreate --config "$C" -n root -L 120m am-test; lvm lvcreate --config "$C" -n my-home -L 120m am-test
mke2fs -q -t ext4 -L Root /dev/mapper/am--test-root; seed /dev/mapper/am--test-root root
mkfs.btrfs -q -L Home /dev/mapper/am--test-my--home; seed /dev/mapper/am--test-my--home home
lvm vgchange --config "$C" -an am-test""")
    expect_failure("am-test/my-home", "mount", images[0])
    check_hello(images, top, "root", "--volume", "am-test/root")
    check_hello(images, top, "home", "--volume", "Home")
    expect_failure("am-test/root", "mount", images[0], "--volume", "nope")
    tool("check", images[0], "--volume", "am-test/my-home")


def test_encrypted_lvm(work):
    """LUKS around LVM, as Linux installers set it up."""
    images, top = blank(work, "a", megabytes=300), f"{work}/mnt"
    lay_out(work, images, """
printf secret | cryptsetup luksFormat -q --type luks2 --pbkdf-memory 65536 /dev/vda -
printf secret | cryptsetup open /dev/vda box -
lvm pvcreate --config "$C" /dev/mapper/box; lvm vgcreate --config "$C" vault /dev/mapper/box
lvm lvcreate --config "$C" -n root -L 120m vault; mkfs.xfs -q -f /dev/mapper/vault-root || mke2fs -q -t ext4 /dev/mapper/vault-root
seed /dev/mapper/vault-root vault; lvm vgchange --config "$C" -an vault; cryptsetup close box""")
    check_hello(images, top, "vault", "--passphrase-stdin", stdin="secret\n")


def test_partitions(work):
    """A partitioned disk, as a device and as an image file."""
    (image,), top = blank(work, "a", megabytes=700), f"{work}/mnt"
    write_gpt(image, [
        ("C12A7328-F81F-11D2-BA4B-00A0C93EC93B", 1, 40),
        ("EBD0A0A2-B9E5-4433-87C0-68B6B72699C7", 41, 200),
        ("0FC63DAF-8483-4772-8E79-3D69D8477DE4", 241, 400),
    ])
    lay_out(work, [image], """
mkfs.fat -F 32 /dev/vda1; mkntfs -Q -F -L Windows /dev/vda2; mkfs.xfs -q -f -L Linux /dev/vda3; seed /dev/vda3 linux""")
    check_hello([image], top, "linux", "--volume", "vda3")
    expect_failure("Windows", "mount", image)
    with Disk(image) as disk:
        expect_failure("Name one", "mount", disk)
        listing = tool("list").stdout
        assert re.search(rf"{disk}s2 .*NTFS +Windows", listing), listing
        assert re.search(rf"{disk}s3 .*XFS", listing), listing
        check_hello([f"{disk}s3"], top, "linux")
        tool("mount", f"{disk}s2", "--at", top, "--no-browse")
        with open(f"{top}/from mac.txt", "w") as f:
            f.write("hello Windows")
        tool("unmount", f"/dev/{disk}s2")


def test_takeover(work):
    """macOS mounts NTFS read-only by itself; mounting it makes it writable."""
    image, top = image_in(work), f"{work}/mnt"
    label = "AM" + os.urandom(3).hex()
    tool("create", image, "--size", "100m", "--fs", "ntfs", "--label", label)
    with Disk(image, automount=True) as disk:
        for _ in range(50):
            if os.path.ismount(f"/Volumes/{label}"):
                break
            time.sleep(0.1)
        else:
            raise AssertionError("macOS did not mount the volume by itself")
        assert "read-only by macOS" in tool("list").stdout
        tool("mount", disk, "--at", top, "--no-browse")
        assert not os.path.ismount(f"/Volumes/{label}")
        with open(f"{top}/f", "w") as f:
            f.write("writable")
        tool("unmount", disk)


def unplug(work, name):
    """Pulls a disk out in the middle of writing and checks what is left of it."""
    image, top = f"{work}/{os.path.basename(work)}-{name}.img", f"{work}/{name}"
    tool("create", image, "--size", "400m", "--fs", name)
    attached = Disk(image)
    with attached as disk:
        tool("mount", disk, "--at", top, "--no-browse")
        with open(f"{top}/saved", "w") as f:
            f.write("safe")
        server = server_pid(disk)
        time.sleep(5)
        with open(f"{top}/unsaved", "wb") as f:
            f.write(os.urandom(5 << 20))
        attached.unplug()
        started = time.time()
        # The server too: as long as it holds the lost disk, macOS is slow with others.
        while os.path.ismount(top) or is_running(server):
            assert time.time() - started < 20, f"{name}: still running 20 s after the disk went away"
            time.sleep(0.1)

    # Read-only, the journal stays as it is, so recent files may be missing, but
    # not without saying so.
    mounted = tool("mount", image, "--at", top, "--no-browse", "--read-only")
    if not os.path.exists(f"{top}/saved"):
        assert "may be missing" in mounted.stdout + mounted.stderr, f"{name}: files are missing without a warning"
    tool("unmount", image)

    mounted = tool("mount", image, "--at", top, "--no-browse").stdout
    with open(f"{top}/saved") as f:
        assert f.read() == "safe", f"{name}: saved data was lost"
    tool("unmount", image)
    # Linux filesystems replay their journal. NTFS may need chkdsk, and must not
    # be written to until then.
    if name == "ntfs":
        clean = tool("check", image, ok=False).returncode == 0
        assert clean or "read-only" in mounted, "a damaged NTFS volume was mounted writable"
        return
    assert "read-only" not in mounted, f"{name}: {mounted}"
    if name not in NO_CHECKER:
        tool("check", image)


def test_unplugged(work):
    """Pulling the disk out must not hang the Mac or ruin the filesystem."""
    for name in ("ext4", "ntfs", "jfs"):
        unplug(work, name)


def test_unplugged_more(work):
    for name in ("xfs", "btrfs", "f2fs", "nilfs2"):
        unplug(work, name)


def test_unplugged_zfs(work):
    unplug(work, "zfs")


def test_large_sectors(work):
    """Many large hard disks have 4096-byte sectors."""
    top = f"{work}/mnt"
    images = blank(work, "ext4", "ntfs", megabytes=300)
    formats = ["mke2fs -q -t ext4 -b 4096 /dev/vda", "mkntfs -Q -F /dev/vda"]
    for image, command in zip(images, formats):
        with Disk(image, "-blocksize", "4096") as disk:
            lay_out(work, [disk], f"[ $($b cat /sys/block/vda/queue/logical_block_size) = 4096 ]\n{command}")
            tool("mount", disk, "--at", top, "--no-browse")
            data = os.urandom(5 << 20)
            with open(f"{top}/f", "wb") as f:
                f.write(data)
            tool("unmount", disk)
            tool("mount", disk, "--at", top, "--no-browse")
            with open(f"{top}/f", "rb") as f:
                assert f.read() == data
            tool("unmount", disk)
            tool("check", disk)


def test_huge_file(work):
    """Offsets beyond 4 GiB, which 32-bit mistakes would wrap around."""
    image, top = image_in(work), f"{work}/mnt"
    for name in ("ntfs", "ext4"):
        tool("create", image, "--size", "8g", "--fs", name)
        tool("mount", image, "--at", top, "--no-browse")
        with open(f"{top}/huge", "wb") as f:
            for offset in (0, (4 << 30) - 3, 5 << 30):
                f.seek(offset)
                f.write(b"mark%d" % offset)
        tool("unmount", image)
        tool("mount", image, "--at", top, "--no-browse", "--read-only")
        assert os.path.getsize(f"{top}/huge") == (5 << 30) + len(b"mark%d" % (5 << 30))
        with open(f"{top}/huge", "rb") as f:
            for offset in (0, (4 << 30) - 3, 5 << 30):
                f.seek(offset)
                want = b"mark%d" % offset
                assert f.read(len(want)) == want
        tool("unmount", image)
        os.unlink(image)


def test_other_disks(work):
    """Holding one disk must not slow macOS down when others come and go."""
    image, other, top = image_in(work), f"{work}/other.img", f"{work}/mnt"
    tool("create", image, "--size", "100m", "--fs", "ext4")
    with open(other, "wb") as f:
        f.truncate(50 << 20)
    with Disk(image) as disk:
        tool("mount", disk, "--at", top, "--no-browse")
        start = time.monotonic()
        with Disk(other):
            pass
        assert time.monotonic() - start < 5, "attaching another disk stalled"
        done = run("diskutil", "mount", disk, ok=False)
        assert done.returncode != 0, "macOS mounted a disk that is in use"
        tool("unmount", disk)


def test_sync(work):
    """With --sync, data is on the disk as soon as the file is closed."""
    image, top = image_in(work), f"{work}/mnt"
    tool("create", image, "--size", "200m", "--fs", "ext4")
    tool("mount", image, "--at", top, "--no-browse", "--sync")
    with open(f"{top}/f", "w") as f:
        f.write("durable")
    os.kill(server_pid(image), signal.SIGKILL)
    time.sleep(1)
    run("/sbin/umount", "-f", top)
    tool("mount", image, "--at", top, "--no-browse")
    with open(f"{top}/f") as f:
        assert f.read() == "durable"
    tool("unmount", image)


def test_busy(work):
    """An open file blocks unmounting unless forced, and nothing is lost."""
    image, top = image_in(work), f"{work}/mnt"
    tool("create", image, "--size", "200m", "--fs", "ext4")
    tool("mount", image, "--at", top, "--no-browse")
    with open(f"{top}/open", "w") as f:
        f.write("written")
        f.flush()
        os.fsync(f.fileno())
        expect_failure("in use", "unmount", image)
        assert os.path.ismount(top)
        tool("unmount", image, "--force")
    tool("mount", image, "--at", top, "--no-browse")
    with open(f"{top}/open") as f:
        assert f.read() == "written"
    tool("unmount", image)


def test_eject_outside(work):
    """Ejecting in Finder or with umount also shuts the guest down cleanly."""
    image, top = image_in(work), f"{work}/mnt"
    tool("create", image, "--size", "200m", "--fs", "ext4")
    tool("mount", image, "--at", top, "--no-browse")
    with open(f"{top}/f", "wb") as f:
        f.write(os.urandom(20 << 20))
    run("/sbin/umount", top)
    for _ in range(100):
        if os.path.basename(image) not in tool("list").stdout:
            break
        time.sleep(0.2)
    else:
        raise AssertionError("the guest is still running")
    tool("check", image)


def is_running(pid):
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False


def server_pid(source):
    """The process serving an image or disk, from the state it keeps on disk."""
    for path in glob.glob(os.path.expanduser("~/.anymount/run/*/state.json")):
        with open(path) as f:
            state = json.load(f)
        # The volume can be a partition of the disk.
        if state["sources"] == [os.path.realpath(source)] or re.fullmatch(rf"{source}(s\d+)?", state["sources"][0]):
            return state["pid"]
    raise AssertionError(f"nothing serves {source}")


def test_terminate(work):
    """Logging out ends the server with SIGTERM; the volume must stay clean."""
    image, top = image_in(work), f"{work}/mnt"
    tool("create", image, "--size", "200m", "--fs", "ext4")
    tool("mount", image, "--at", top, "--no-browse")
    with open(f"{top}/f", "wb") as f:
        f.write(os.urandom(20 << 20))
    os.kill(server_pid(image), signal.SIGTERM)
    for _ in range(100):
        if not os.path.ismount(top) and os.path.basename(image) not in tool("list").stdout:
            break
        time.sleep(0.2)
    else:
        raise AssertionError("the server did not stop")
    tool("check", image)


def test_killed_server(work):
    """After a crash of the server the disk can be mounted again."""
    image, top = image_in(work), f"{work}/mnt"
    tool("create", image, "--size", "200m", "--fs", "ext4")
    tool("mount", image, "--at", top, "--no-browse")
    with open(f"{top}/f", "w") as f:
        f.write("kept")
    time.sleep(5)  # changes reach the disk within a few seconds
    os.kill(server_pid(image), signal.SIGKILL)
    time.sleep(1)
    assert os.path.basename(image) not in tool("list").stdout
    run("/sbin/umount", "-f", top)
    tool("mount", image, "--at", top, "--no-browse")
    with open(f"{top}/f") as f:
        assert f.read() == "kept", "data that should have been written out is gone"
    tool("unmount", image)


def test_refusals(work):
    """Things that cannot be mounted say why."""
    blank = f"{work}/blank.img"
    with open(blank, "wb") as f:
        f.truncate(10 << 20)
    expect_failure("no supported filesystem", "mount", blank)
    with open(f"{work}/odd.img", "wb") as f:
        f.write(b"x" * 1000)
    expect_failure("not a raw disk image", "mount", f"{work}/odd.img")
    expect_failure("There is no disk or image", "mount", f"{work}/missing.img")
    expect_failure("There is no disk", "mount", "disk999s1")
    expect_failure("is not mounted", "unmount", "disk999s1")
    expect_failure("Unknown format", "create", f"{work}/x.img", "--size", "10m", "--fs", "refs")
    expect_failure("not a disk image file", "mount", work)
    for name, reason in (("xfs4", "old v4 version"), ("ufs1be", "Sparc")):
        fixture(name, f"{work}/{name}.img")
        expect_failure(reason, "mount", f"{work}/{name}.img")


def test_hibernated_windows(work):
    """A hibernated Windows volume must come up read-only."""
    image, top = image_in(work), f"{work}/mnt"
    tool("create", image, "--size", "200m", "--fs", "ntfs", "--label", "Windows")
    tool("mount", image, "--at", top, "--no-browse")
    os.mkdir(f"{top}/Windows")
    with open(f"{top}/hiberfil.sys", "wb") as f:
        f.write(b"HIBR" + bytes(8188))
    tool("unmount", image)
    done = tool("mount", image, "--at", top, "--no-browse")
    assert "Fast Startup" in done.stdout + done.stderr, done
    try:
        open(f"{top}/new", "w").close()
        raise AssertionError("a hibernated volume was writable")
    except OSError as error:
        assert error.errno == errno.EROFS, error
    tool("unmount", image)


def test_owner(work):
    """--owner makes new files belong to that Unix user, seen from Linux."""
    [image] = blank(work, "owner", megabytes=200)
    top = f"{work}/mnt"
    lay_out(work, [image], "mke2fs -q -t ext4 /dev/vda; $b mount /dev/vda /mnt; $b mkdir -m 777 /mnt/home; $b umount /mnt")
    tool("mount", image, "--at", top, "--no-browse", "--owner", "1000:1001")
    open(f"{top}/home/mine", "w").close()
    assert os.stat(f"{top}/home/mine").st_uid == os.getuid(), "on the Mac everything should look like your own"
    tool("unmount", image)
    lay_out(work, [image], "$b mount /dev/vda /mnt; [ $($b stat -c %u:%g /mnt/home/mine) = 1000:1001 ]; $b umount /mnt")


def test_other_users_files(work):
    """A disk from a Linux machine, with private files of a user there."""
    [image] = blank(work, "home", megabytes=200)
    top = f"{work}/mnt"
    lay_out(work, [image], """mke2fs -q -t ext4 /dev/vda; $b mount /dev/vda /mnt; h=/mnt/home/ann
$b mkdir -p $h; echo private > $h/notes; echo locked > $h/locked
for n in tool secret plain; do printf '#!/bin/sh\\necho %s\\n' $n > $h/$n; done
$b chmod 600 $h/notes; $b chmod 444 $h/locked; $b chmod 755 $h/tool; $b chmod 700 $h $h/secret; $b chmod 644 $h/plain
$b chown -R 1000:1000 $h; echo config > /mnt/config; $b umount /mnt""")
    tool("mount", image, "--at", top, "--no-browse")
    home = f"{top}/home/ann"
    for path in (home, f"{home}/notes", f"{home}/locked", f"{top}/config"):
        assert os.access(path, os.R_OK | os.W_OK), f"no access to {path}"
    with open(f"{home}/notes", "r+") as f:
        assert f.read() == "private\n"
        f.write("edited\n")
    with open(f"{home}/locked", "a") as f:
        f.write("edited\n")
    for name in ("tool", "secret"):
        assert run(f"{home}/{name}").stdout == f"{name}\n"
    # As on Linux, a file runs only if it is marked as a program.
    assert not os.access(f"{home}/plain", os.X_OK)
    os.chmod(f"{home}/plain", 0o755)
    assert run(f"{home}/plain").stdout == "plain\n"
    with open(f"{home}/new", "w") as f:
        f.write("new")
    os.rename(f"{home}/secret", f"{home}/renamed")
    os.remove(f"{home}/tool")
    tool("unmount", image)
    lay_out(work, [image], """$b mount /dev/vda /mnt; h=/mnt/home/ann
for n in . notes locked plain renamed; do [ $($b stat -c %u:%g $h/$n) = 1000:1000 ]; done
[ $($b stat -c %a $h/notes) = 600 ]; [ "$($b tail -n 1 $h/notes)" = edited ]; [ ! -e $h/tool ]; $b umount /mnt""")
    tool("check", image)


def test_apps(work):
    """Mac apps copied to the disk keep their signature and can be opened."""
    contents = f"{work}/Hello.app/Contents"
    os.makedirs(f"{contents}/MacOS")
    with open(f"{contents}/Info.plist", "wb") as f:
        plistlib.dump({"CFBundleExecutable": "Hello", "CFBundleIdentifier": "local.anymount.test",
                       "CFBundlePackageType": "APPL", "LSUIElement": True}, f)
    with open(f"{work}/hello.c", "w") as f:
        f.write('#include <stdio.h>\nint main(int n, char **a) { FILE *f = fopen("%s/proof", "w"); fputs(a[0], f); }\n' % work)
    run("cc", "-o", f"{contents}/MacOS/Hello", f"{work}/hello.c")
    run("codesign", "-s", "-", f"{work}/Hello.app")
    for name in ("ntfs", "ext4", "exfat"):
        image, top = f"{work}/{os.path.basename(work)}-{name}.img", f"{work}/{name}"
        tool("create", image, "--size", "200m", "--fs", name)
        tool("mount", image, "--at", top, "--no-browse")
        run("ditto", f"{work}/Hello.app", f"{top}/Hello.app")
        run("codesign", "--verify", "--deep", "--strict", f"{top}/Hello.app")
        run("open", "-g", "-n", "-W", f"{top}/Hello.app")
        with open(f"{work}/proof") as f:
            assert f.read() == f"{top}/Hello.app/Contents/MacOS/Hello"
        os.remove(f"{work}/proof")
        tool("unmount", image)


def test_windows_files(work):
    """Files marked read-only in Windows can be edited after unlocking them."""
    image, top = image_in(work), f"{work}/mnt"
    tool("create", image, "--size", "200m", "--fs", "ntfs")
    tool("mount", image, "--at", top, "--no-browse")
    with open(f"{top}/setup.sh", "w") as f:
        f.write("#!/bin/sh\necho installed\n")
    os.chmod(f"{top}/setup.sh", 0o444)
    tool("unmount", image)
    tool("mount", image, "--at", top, "--no-browse")
    assert os.stat(f"{top}/setup.sh").st_mode & 0o222 == 0, "the read-only mark was lost"
    os.chmod(f"{top}/setup.sh", 0o755)
    with open(f"{top}/setup.sh", "a") as f:
        f.write("echo edited\n")
    assert run(f"{top}/setup.sh").stdout == "installed\nedited\n"
    tool("unmount", image)
    tool("check", image)


TESTS = {name: filesystem_test(name) for name in FORMATS}
TESTS["fat32-linux"] = filesystem_test("fat32", "--linux")
TESTS.update({name[5:].replace("_", "-"): value for name, value in list(globals().items()) if name.startswith("test_")})


def attempt(name):
    # Unix sockets and mount points need short paths.
    work = tempfile.mkdtemp(prefix=f"am-{name}-", dir="/private/tmp")
    start = time.monotonic()
    try:
        TESTS[name](work)
        return name, time.monotonic() - start, None
    except Exception:
        return name, time.monotonic() - start, traceback.format_exc()
    finally:
        for mount in (f"{work}/mnt", f"{work}/mnt point"):
            if os.path.ismount(mount):
                tool("unmount", mount, "--force", ok=False)
        shutil.rmtree(work, ignore_errors=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--jobs", type=int, default=4)
    parser.add_argument("names", nargs="*", metavar="name", help=", ".join(TESTS))
    args = parser.parse_args()
    unknown = set(args.names) - set(TESTS)
    if unknown:
        parser.error(f"no such test: {', '.join(sorted(unknown))}")
    failed = 0
    with concurrent.futures.ThreadPoolExecutor(args.jobs) as pool:
        for name, seconds, error in pool.map(attempt, args.names or TESTS):
            print(f"{'FAIL' if error else 'ok':4}  {name:22} {seconds:5.1f}s", flush=True)
            if error:
                failed += 1
                print(error, flush=True)
    print(f"{failed} failed" if failed else "All tests passed")
    return bool(failed)


if __name__ == "__main__":
    sys.exit(main())
