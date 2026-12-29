# AnyMount

Mount Windows and Linux disks on a Mac, with full read and write access.
AnyMount is a menu-bar app and a command-line tool. It needs no kernel
extension, no system extension and no changes to macOS security settings.

Free to use, with no warranty: see [License and disclaimer](#license-and-disclaimer).

| Filesystem | Read | Write | Driver |
|---|---|---|---|
| NTFS | yes | yes | Linux `ntfs3` |
| FAT12, FAT16, FAT32 | yes | yes | macOS (`--linux` for the Linux one) |
| exFAT ("FAT64") | yes | yes | macOS |
| ext2, ext3, ext4 | yes | yes | Linux |
| Btrfs, including multi-disk | yes | yes | Linux |
| XFS, F2FS, JFS, NILFS2 | yes | yes | Linux |
| ZFS, including multi-disk and encrypted | yes | yes | OpenZFS |
| bcachefs, including multi-disk | yes | no | bcachefs-tools |
| GFS2, OCFS2 (not while in use by a cluster) | yes | yes | Linux |
| ReiserFS, UFS, Minix, HFS, BeOS/Haiku BFS, romfs | yes | no | GRUB |
| SquashFS, EROFS | yes | no, by design of the format | Linux |
| UDF | yes | yes | macOS, or Linux read-only |
| ISO 9660 | yes | no, by design of the format | macOS, or Linux |
| Mac OS Extended, APFS | yes | yes | macOS |

These layers are opened on the way: LUKS and BitLocker encryption (it asks for
the passphrase), LVM, and Linux software RAID. BitLocker has not been tested yet
with a real disk.

Not supported: ReFS, Reiser4, cramfs, Amiga disks, UFS from Sparc and PowerPC
computers, encrypted bcachefs, and XFS in the old v4 format (before about 2015).

## Requirements

- A Mac with Apple silicon and macOS 14 or later (developed and tested on macOS 27)
- To build: Xcode, Go 1.26 or later, and an internet connection for the first build

## Install

Download the app from [Releases](https://github.com/irshadelevision/any-mount/releases)
and follow the steps there, or build it yourself:

```sh
make                 # builds build/AnyMount.app
sudo make install    # copies it to /Applications and links /usr/local/bin/anymount
```

`make install PREFIX=$HOME/.local` puts the command elsewhere, without `sudo`.
`make uninstall` removes both.

The build is signed for your own Mac only. To give the app to other people, sign
it with an Apple Developer ID (`make IDENTITY="Developer ID Application: …"`)
and notarize it.

To publish a release, set the version in `Sources/anymount/AnyMount.swift`,
describe it in `CHANGELOG.md`, run `make test-integration`, commit, and push a
matching tag such as `v0.2.0`. GitHub Actions builds and publishes it.

## Use

Open AnyMount and click its icon in the menu bar to see your disks, or use the
command line:

```sh
anymount                              # list disks
anymount mount disk4s1                # mount on ~/Volumes/NAME
anymount mount disk4s1 --read-only
anymount mount linux.img --at ~/linux # raw disk images work too
anymount mount disk4s1 disk5s1        # all members of an array or pool
anymount unmount disk4s1 --eject      # always do this before unplugging
anymount check disk4s1                # look for damage, changes nothing
anymount create test.img --size 1g --fs ext4
```

`anymount help mount` explains all options. For a physical disk, macOS asks for
an administrator password, because raw disk access needs one.

## Good to know

**Eject before unplugging.** Changes reach the disk within about two seconds. If
you pull a disk out in the middle of writing, the newest changes are lost. Linux
filesystems repair themselves at the next mount; NTFS may stay read-only until
Windows has checked it. `--sync` finishes each change before continuing, which
is safer but much slower with many small files.

**NTFS from a Windows PC.** If Windows is hibernated or was shut down with Fast
Startup, or the volume is damaged, it is mounted read-only and you are told why.
Writing to it in that state could destroy data. Restart Windows (rather than
shutting it down) or run `chkdsk /f` there. File names that Windows cannot open,
such as `a:b`, are refused.

**What you can do with files.** On every filesystem marked as writable above you
can open, edit, save, rename and delete files, and run scripts, programs and Mac
apps straight from the disk. On ext4 and other Linux filesystems a script runs
only if it is marked as a program, as on Linux: `chmod +x FILE` does that.

**File owners on Linux disks.** On the Mac all files look like your own, and you
can change them whoever owns them. On the disk they keep their Linux owner when
you edit them. New files belong to root there, and so do files that an app saves
by replacing the old one, as many Mac apps do. If you use the disk with Linux
too, say who should own them: `--owner 1000` is the first user on most systems.

**One volume at a time per disk.** To use another partition of the same disk,
unmount the first. Arrays that span several disks can only be mounted from the
command line.

**ZFS.** A pool with several datasets works like a disk with several volumes: the
app lets you choose, and on the command line you name one with
`--volume pool/dataset`. A pool that was not exported on its own machine is
opened anyway, so do not connect a disk that another computer is using. Disks
inside a pool (zvols) and datasets locked with a key file cannot be opened. New
pools use the features of OpenZFS 2.1, so that older systems can open them too.

**Old formats.** ReiserFS, UFS, Minix, HFS, BFS and romfs are for getting files
off old disks. Links are shown as the files they point to, and links that lead
nowhere are left out, as are most links on UFS. On a damaged disk, files may be
missing from a folder without a warning. ReiserFS is slow with many small files.

**`._` files.** macOS stores extra attributes in files beginning with `._` on
disks that are not its own. `dot_clean -m FOLDER` removes them.

**FAT32 on macOS 27.** While testing, macOS's own FAT driver sometimes wrote a
duplicate `._` directory entry that Linux's checker reports. Files were not
affected. `--linux` avoids it.

## How it works

FAT, exFAT, UDF, ISO and Apple formats are handed to macOS. For everything else AnyMount
uses the drivers that Linux itself uses, instead of reimplementing them:

```
Finder, apps ──► macOS NFS client ──► private Unix socket ──► vsock ──┐
                                                                      ▼
your disk ◄── file descriptor ◄── Virtualization.framework ◄── tiny Linux guest
```

- Each mount runs its own Linux virtual machine. It starts in about half a
  second, uses at most 1 GB of memory (3 GB for encrypted disks) and disappears
  on unmount.
- The guest has **no network device** and sees only the disk you chose. A
  maliciously crafted filesystem attacks a throwaway machine, not your Mac's kernel.
- The disk is opened by macOS's own `authopen` after you enter your password.
  AnyMount itself does not need to run as root.
- The volume is reached through sockets in a folder only you can open. No
  network port is used.
- The guest is made from unmodified Alpine Linux packages, except that debugging
  data is removed from the ZFS modules. The build checks the signatures against
  the key in [`guest/keys`](guest/keys).

| Folder | Contents |
|---|---|
| `Sources/AnyMountKit` | Disks, virtual machine, mounting (Swift) |
| `Sources/anymount` | Command-line tool |
| `Sources/AnyMountUI`, `Sources/AnyMountApp` | Menu-bar app |
| `guest/cmd/agent` | The program that runs inside the guest (Go) |
| `guest/cmd/mkguest` | Builds the guest image, without Docker or root (Go) |

Logs are in `~/.anymount/logs`, one for each disk.

## Tests

```sh
make test-unit
make test-integration                          # everything, two to three minutes
Tests/integration/run.py ntfs ext4 unplugged   # some of it
```

The integration tests attach disk images as real block devices, mount them, work
on them, and then run each filesystem's own checker. They cover unplugging,
crashes, encryption, RAID, LVM, ZFS pools, hibernated Windows volumes, files over 4 GB and
disks with 4K sectors.

## License and disclaimer

AnyMount is free. Anyone may use, copy, change, share and even sell it, privately
or commercially, under the [MIT License](LICENSE).

**You use it entirely at your own risk.**

- It is provided "as is", **without warranty of any kind**. Nobody promises that
  it works, is free of errors, suits your purpose, or will be supported or updated.
- The author and contributors are **not liable** for any claim, damage or loss
  that comes from using it or being unable to use it. That includes lost or
  damaged data, damaged disks or computers, downtime and lost income.
- AnyMount writes directly to disks. **Keep a backup** of everything that matters
  before you mount a disk.
- You are responsible for having the right to open the disks you use it with, and
  for following the laws that apply to you.
- If you do not accept these terms, do not use AnyMount.

This applies to every version, including those released before the license was
added, as far as the law allows. If this summary and the [license](LICENSE)
differ, the license counts.

AnyMount is an independent project. It is not made, endorsed or supported by
Apple, Microsoft, the Linux Foundation, Alpine Linux or anyone else whose
products it works with. Their names and trademarks belong to them.

### Software from others

The app contains the Linux kernel and other programs under their own licenses,
mostly the GPL. `Contents/Resources/Licenses` in the app has the license texts,
and `THIRD-PARTY.txt` there lists every program with its license and exact
source. If you pass the app on, you must follow those licenses too; the GPL also
requires you to make the source code of its programs available.
