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
import hashlib
import json
import mmap
import os
import random
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import traceback
import unicodedata

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
TOOL = os.environ.get("ANYMOUNT", os.path.join(ROOT, ".build/debug/anymount"))
os.environ.setdefault("ANYMOUNT_GUEST_DIR", os.path.join(ROOT, "build/guest"))

UNIX = {"links", "modes", "emoji"}
FORMATS = {  # name: (image size, features)
    "ext4": ("300m", UNIX), "ext3": ("300m", UNIX), "ext2": ("300m", UNIX),
    "btrfs": ("400m", UNIX), "xfs": ("400m", UNIX), "f2fs": ("400m", UNIX),
    "jfs": ("300m", {"links", "modes"}), "nilfs2": ("400m", UNIX), "ntfs": ("300m", {"links", "emoji"}),
    "exfat": ("300m", {"emoji"}), "fat32": ("300m", {"emoji"}),
}


def run(*argv, stdin=None, ok=True, timeout=30):
    try:
        done = subprocess.run(argv, input=stdin, capture_output=True, text=True, timeout=timeout)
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

    def __init__(self, image, readonly=False):
        argv = ["hdiutil", "attach", "-nomount", "-imagekey", "diskimage-class=CRawDiskImage", image]
        self.name = run(*argv, *(["-readonly"] if readonly else [])).stdout.split()[0].removeprefix("/dev/")

    def __enter__(self):
        return self.name

    def __exit__(self, *_):
        for _ in range(20):
            if run("hdiutil", "detach", self.name, ok=False).returncode == 0:
                return
            time.sleep(0.5)
        run("hdiutil", "detach", "-force", self.name, ok=False)


def image_in(work):
    """A path no other test uses, since "list" shows only the file name."""
    return f"{work}/{os.path.basename(work)}.img"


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


def filesystem_test(name, *mount_options):
    size, features = FORMATS[name]
    native = name in ("fat32", "exfat") and not mount_options

    def test(work):
        image, top = image_in(work), f"{work}/mnt"
        tool("create", image, "--size", size, "--fs", name, "--label", "TESTDISK")
        with Disk(image) as disk:
            tool("mount", disk, "--at", top, "--no-browse", *mount_options)
            files = populate(top, features)
            verify(top, files, features)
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
            elif name != "nilfs2":  # has no checker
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


def server_pid(image):
    """The process serving an image, from the state it keeps on disk."""
    for path in glob.glob(os.path.expanduser("~/.anymount/run/*/state.json")):
        with open(path) as f:
            state = json.load(f)
        if state["sources"] == [os.path.realpath(image)]:
            return state["pid"]
    raise AssertionError(f"nothing serves {image}")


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
    expect_failure("Unknown format", "create", f"{work}/x.img", "--size", "10m", "--fs", "zfs")
    expect_failure("not a disk image file", "mount", work)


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
    """--owner makes new files belong to that Unix user."""
    image, top = image_in(work), f"{work}/mnt"
    tool("create", image, "--size", "200m", "--fs", "ext4")
    tool("mount", image, "--at", top, "--no-browse")
    os.mkdir(f"{top}/home")
    os.chmod(f"{top}/home", 0o777)
    tool("unmount", image)
    tool("mount", image, "--at", top, "--no-browse", "--owner", "1000:1001")
    open(f"{top}/home/mine", "w").close()
    info = os.stat(f"{top}/home/mine")
    assert (info.st_uid, info.st_gid) == (1000, 1001), info
    tool("unmount", image)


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
