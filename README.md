# AnyMount

Mount Windows and Linux disks on a Mac, with full read and write access.
AnyMount is a menu-bar app and a command-line tool. It needs no kernel
extension, no system extension and no changes to macOS security settings.

| Filesystem | Read | Write | Driver |
|---|---|---|---|
| NTFS | yes | yes | Linux `ntfs3` |
| FAT12, FAT16, FAT32 | yes | yes | macOS (`--linux` for the Linux one) |
| exFAT ("FAT64") | yes | yes | macOS |
| ext2, ext3, ext4 | yes | yes | Linux |
| Btrfs, including multi-disk | yes | yes | Linux |
| XFS, F2FS, JFS, NILFS2 | yes | yes | Linux |
| SquashFS, EROFS | yes | no, by design of the format | Linux |
| UDF | yes | yes | macOS, or Linux read-only |
| ISO 9660 | yes | no, by design of the format | macOS, or Linux |
| Mac OS Extended, APFS | yes | yes | macOS |

These layers are opened on the way: LUKS and BitLocker encryption (it asks for
the passphrase), LVM, and Linux software RAID. BitLocker has not been tested yet
with a real disk.

Not supported: ZFS, ReFS, bcachefs, ReiserFS, and XFS in the old v4 format.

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
anymount mount disk4s1 disk5s1        # all members of a RAID array or Btrfs volume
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

**File owners on Linux disks.** You can read and change everything regardless of
owner. New files belong to root, unless you say who should own them:
`--owner 1000` is the first user on most Linux systems.

**One volume at a time per disk.** To use another partition of the same disk,
unmount the first. Arrays that span several disks can only be mounted from the
command line.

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
- The guest is made from unmodified Alpine Linux packages. The build checks their
  signatures against the key in [`guest/keys`](guest/keys).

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
crashes, encryption, RAID, LVM, hibernated Windows volumes, files over 4 GB and
disks with 4K sectors.

## Licenses of bundled software

The app contains the Linux kernel and tools under the GPL and other licenses. If
you distribute it, you must also offer their source code. The exact package
versions are listed in `Contents/Resources/guest/manifest.json`; Alpine
publishes the sources.
