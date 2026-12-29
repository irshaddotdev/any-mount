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

// With its type spelled out, as the compiler gives up on working it out.
private let rarer: [(Int, [UInt8], Filesystem)] = [
    (0x4000 + 200, ascii("pool_guid"), .zfs),
    (0x10000, [0x01, 0x16, 0x19, 0x70, 0, 0, 0, 1], .gfs2),
    (4096, ascii("OCFSV2"), .ocfs2),
    (0x10034, ascii("ReIsEr2Fs"), .reiserfs),
    (0x10000, ascii("ReIsEr4"), .reiser4),
    (8192 + 1372, [0x54, 0x19, 0x01, 0x00], .ufs),
    (65536 + 1372, [0x19, 0x01, 0x54, 0x19], .ufs),
    (512 + 32, ascii("1SFB"), .befs),
    (0, ascii("-rom1fs-"), .romfs),
    (0, [0x45, 0x3D, 0xCD, 0x28], .cramfs),
    (0, [0x44, 0x4F, 0x53, 1], .affs),
    (3, ascii("ReFS"), .refs),
]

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

    @Test(arguments: rarer)
    func rarerMagic(offset: Int, bytes: [UInt8], expected: Filesystem) {
        #expect(Filesystem.detect(in: header([(offset, bytes)])) == expected)
    }

    @Test func bcachefs() {
        let magic: [UInt8] = [
            0xC6, 0x85, 0x73, 0xF6, 0x66, 0xCE, 0x90, 0xA9, 0xD9, 0x6A, 0x60, 0xCF, 0x80, 0x3D, 0xF7, 0xEF,
        ]
        #expect(Filesystem.detect(in: header([(4096 + 24, magic)])) == .bcachefs)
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

    @Test func oldMacFormatCanWrapTheNewerOne() {
        #expect(Filesystem.detect(in: header([(1024, ascii("BD"))])) == .hfs)
        #expect(Filesystem.detect(in: header([(1024, ascii("BD")), (1024 + 124, ascii("H+"))])) == .hfsplus)
    }

    @Test func minixNeedsMoreThanItsShortMagic() {
        let magic: (Int, [UInt8]) = (1024 + 16, [0x8F, 0x13])
        let sizes: (Int, [UInt8]) = (1024, [0xE0, 2, 0, 8, 1, 0, 1, 0, 27, 0, 0, 0])
        #expect(Filesystem.detect(in: header([magic, sizes])) == .minix)
        #expect(Filesystem.detect(in: header([magic])) == nil)
        #expect(Filesystem.detect(in: header([(1024 + 24, [0x5A, 0x4D, 0, 0, 0, 16])])) == .minix)
        #expect(Filesystem.detect(in: header([(1024 + 24, [0x5A, 0x4D])])) == nil)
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
