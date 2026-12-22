import Foundation
import Testing

@testable import AnyMountKit

/// A blank device header with bytes placed at given offsets.
private func header(_ pieces: [(Int, [UInt8])]) -> Data {
    var data = Data(count: Filesystem.probeLength)
    for (offset, bytes) in pieces { data.replaceSubrange(offset..<offset + bytes.count, with: bytes) }
    return data
}

private func ascii(_ text: String) -> [UInt8] { Array(text.utf8) }

@Suite struct FilesystemDetection {
    @Test(arguments: [
        (3, ascii("NTFS    "), Filesystem.ntfs),
        (3, ascii("EXFAT   "), .exfat),
        (3, ascii("-FVE-FS-"), .bitlocker),
        (0, ascii("XFSB"), .xfs),
        (0, [0x4C, 0x55, 0x4B, 0x53, 0xBA, 0xBE], .luks),
        (0x10040, ascii("_BHRfS_M"), .btrfs),
        (0x8000, ascii("JFS1"), .jfs),
        (1024, [0x10, 0x20, 0xF5, 0xF2], .f2fs),
        (0, ascii("hsqs"), .squashfs),
        (32, ascii("NXSB"), .apfs),
        (1024, ascii("H+"), .hfsplus),
        (4086, ascii("SWAPSPACE2"), .swap),
        (0x8001, ascii("CD001"), .iso9660),
        (512, ascii("EFI PART"), .partitionTable),
    ])
    func magic(offset: Int, bytes: [UInt8], expected: Filesystem) {
        #expect(Filesystem.detect(in: header([(offset, bytes)])) == expected)
    }

    @Test func extGenerations() {
        let magic = (1024 + 56, [UInt8(0x53), 0xEF])
        #expect(Filesystem.detect(in: header([magic])) == .ext2)
        #expect(Filesystem.detect(in: header([magic, (1024 + 92, [0x04])])) == .ext3)
        #expect(Filesystem.detect(in: header([magic, (1024 + 92, [0x04]), (1024 + 96, [0x40])])) == .ext4)
    }

    @Test func lvmLabelMaySitInAnyOfTheFirstSectors() {
        for sector in 0..<4 {
            let data = header([(sector * 512, ascii("LABELONE")), (sector * 512 + 24, ascii("LVM2 001"))])
            #expect(Filesystem.detect(in: data) == .lvm)
        }
    }

    @Test func fatIsNotMistakenForAPartitionTable() {
        let boot: (Int, [UInt8]) = (510, [0x55, 0xAA])
        #expect(Filesystem.detect(in: header([boot, (82, ascii("FAT32   "))])) == .fat)
        #expect(Filesystem.detect(in: header([boot, (446 + 4, [0x83])])) == .partitionTable)
        #expect(Filesystem.detect(in: header([boot])) == nil)
    }

    @Test func bitLockerToGoIsNotMistakenForFAT() {
        let identifier: [UInt8] = [
            0x3B, 0xD6, 0x67, 0x49, 0x29, 0x2E, 0xD8, 0x4A, 0x83, 0x99, 0xF6, 0xA3, 0x39, 0xE3, 0xD0, 0x01,
        ]
        let data = header([
            (3, ascii("MSWIN4.1")), (82, ascii("FAT32   ")), (424, identifier), (510, [0x55, 0xAA]),
        ])
        #expect(Filesystem.detect(in: data) == .bitlocker)
    }

    @Test func blankAndShortDevicesAreUnknown() {
        #expect(Filesystem.detect(in: header([])) == nil)
        #expect(Filesystem.detect(in: Data()) == nil)
        #expect(Filesystem.detect(in: Data(count: 512)) == nil)
    }
}

@Suite struct Names {
    @Test(arguments: [
        ("disk4s1", "disk4s1"), ("/dev/disk4", "disk4"), ("/dev/rdisk12s3", "disk12s3"), ("disk3s1s1", "disk3s1s1"),
    ])
    func diskIdentifiers(input: String, expected: String) {
        #expect(DiskCatalog.bsdName(from: input) == expected)
    }

    @Test(arguments: ["disk", "disk4s", "sda1", "disk4s1; rm", "../disk4", "/tmp/disk4", ""])
    func rejectsOtherText(input: String) {
        #expect(DiskCatalog.bsdName(from: input) == nil)
    }

    @Test(arguments: [
        ("Backup", "Backup"), ("a/b:c", "a-b-c"), ("../../etc", "-..-etc"), ("..", "Untitled"), ("", "Untitled"),
        ("  ", "Untitled"), ("Données 写真", "Données 写真"), ("line\nbreak", "line-break"),
    ])
    func volumeLabelsCannotLeaveTheirFolder(label: String, expected: String) {
        #expect(MountTable.safeName(label) == expected)
    }
}
