# Changes

## 0.2.0

- Read and write ZFS, including pools that span several disks and encrypted
  datasets. `anymount create` can make one.
- Read bcachefs. Writing is off, because its driver outside the Linux kernel
  brought back old contents of edited files in testing.
- Read and write GFS2 and OCFS2, which clusters of servers use.
- Read old formats: ReiserFS, UFS (BSD), Minix, HFS (Mac OS Standard), BFS
  (BeOS and Haiku) and romfs.
- ReFS, Reiser4, cramfs, Amiga disks and other formats that cannot be opened are
  now named instead of called unknown.
- Unmounting right after mounting no longer hangs in rare cases.

The new formats were tested with disk images. Real USB drives and BitLocker disks
have still not been tested, so try it first with a disk you have a backup of. Do
not connect a GFS2 disk that a cluster is still using.

## 0.1.3

- Files on NTFS and Linux disks now look like your own on the Mac, as on other
  external disks. Before, new ones seemed to belong to the system administrator,
  and programs such as git refused to work with them.
- Ejecting a FAT or exFAT disk no longer fails when macOS is still checking a
  file on it for a moment.
- Tested on every writable filesystem: reading, editing and saving files, and
  running scripts, programs and apps from the disk.

Real USB drives and BitLocker disks have still not been tested, so try it first
with a disk you have a backup of.

## 0.1.2

- AnyMount is now officially free to use, under the MIT License, and comes
  without any warranty. The terms are in the app, under About.
- The app lists the license and exact source of all software it contains.

Real USB drives and BitLocker disks have still not been tested, so try it first
with a disk you have a backup of.

## 0.1.1

- The app has an icon: a mountain on a disk drive, with a dark version.

Real USB drives and BitLocker disks have still not been tested, so try it first
with a disk you have a backup of.

## 0.1.0

First release, for Macs with Apple silicon and macOS 14 or later.

- Read and write NTFS, FAT, exFAT, ext2/3/4, Btrfs, XFS, F2FS, JFS, NILFS2 and
  UDF. Read ISO 9660, SquashFS and EROFS.
- Open LUKS and BitLocker encryption, LVM and Linux RAID.
- A menu-bar app, and the `anymount` command.

Tested with disk images. Real USB drives and BitLocker disks have not been tested
yet, so try it first with a disk you have a backup of.
