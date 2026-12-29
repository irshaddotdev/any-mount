package main

import (
	"bytes"
	"compress/gzip"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"path"
	"strings"
)

// zfsModules are loaded by the agent itself, in this order: the kernel's module
// index, which modprobe relies on, does not list them.
var zfsModules = []string{"spl", "zfs"}

// addZFS writes the ZFS modules to /usr/lib/zfs. They come with 15 times their
// own size in debugging data, which is left out.
func (t *tree) addZFS(w *cpioWriter) error {
	w.dir("usr/lib/zfs")
	for _, name := range zfsModules {
		found := ""
		for file := range t.nodes {
			if strings.HasPrefix(file, "usr/lib/modules/") && strings.HasSuffix(file, "/extra/"+name+".ko.gz") {
				found = file
			}
		}
		if found == "" {
			return fmt.Errorf("there is no kernel module %s in %s", name, zfsPackage)
		}
		// The modules only load into the kernel they were built for.
		if release := path.Dir(path.Dir(found)); t.nodes[release+"/modules.dep"] == nil {
			return fmt.Errorf("%s does not match %s: %s", zfsPackage, kernelPackage, release)
		}
		zr, err := gzip.NewReader(bytes.NewReader(t.nodes[found].data))
		if err != nil {
			return fmt.Errorf("%s: %w", name, err)
		}
		module, err := io.ReadAll(zr)
		if err != nil {
			return fmt.Errorf("%s: %w", name, err)
		}
		if module, err = withoutDebugData(module); err != nil {
			return fmt.Errorf("%s: %w", name, err)
		}
		w.file("usr/lib/zfs/"+name+".ko", 0o644, module)
	}
	return nil
}

// withoutDebugData empties the debugging sections of a 64-bit little-endian
// relocatable ELF file, such as a kernel module, and closes the gaps. Sections
// keep their numbers, so nothing that refers to them changes. The signature
// after the last section goes too, since it would no longer match.
func withoutDebugData(module []byte) ([]byte, error) {
	const headerSize, sectionSize = 64, 64
	le := binary.LittleEndian
	if len(module) < headerSize || string(module[:6]) != "\x7fELF\x02\x01" {
		return nil, errors.New("not a 64-bit ELF file")
	}
	table := le.Uint64(module[40:])
	count := uint64(le.Uint16(module[60:]))
	names := uint64(le.Uint16(module[62:]))
	size := uint64(len(module))
	if le.Uint16(module[58:]) != sectionSize || table > size || count*sectionSize > size-table || names >= count {
		return nil, errors.New("unexpected section table")
	}
	sections := bytes.Clone(module[table : table+count*sectionSize])
	section := func(i uint64) []byte { return sections[i*sectionSize:][:sectionSize] }
	content := func(header []byte) ([]byte, error) {
		const noBits = 8 // takes up no room in the file
		if le.Uint32(header[4:]) == noBits {
			return nil, nil
		}
		offset, length := le.Uint64(header[24:]), le.Uint64(header[32:])
		if offset > size || length > size-offset {
			return nil, errors.New("a section is out of range")
		}
		return module[offset : offset+length], nil
	}
	nameTable, err := content(section(names))
	if err != nil {
		return nil, err
	}

	out := bytes.Clone(module[:headerSize])
	align := func(to uint64) {
		for to > 1 && uint64(len(out))%to != 0 {
			out = append(out, 0)
		}
	}
	for i := uint64(1); i < count; i++ {
		header := section(i)
		start := le.Uint32(header)
		if uint64(start) >= uint64(len(nameTable)) {
			return nil, errors.New("a section name is out of range")
		}
		name, _, _ := bytes.Cut(nameTable[start:], []byte{0})
		data, err := content(header)
		if err != nil {
			return nil, err
		}
		if bytes.HasPrefix(name, []byte(".debug_")) || bytes.HasPrefix(name, []byte(".rela.debug_")) {
			data = nil
			le.PutUint64(header[32:], 0)
		}
		align(le.Uint64(header[48:]))
		le.PutUint64(header[24:], uint64(len(out)))
		out = append(out, data...)
	}
	align(8)
	le.PutUint64(out[40:], uint64(len(out)))
	return append(out, sections...), nil
}
