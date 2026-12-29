package main

import (
	"fmt"
	"sort"
	"strings"
)

const licensesIntro = `Other people's software in AnyMount
===================================

AnyMount's own code is under the MIT License, see AnyMount.txt. The app also
contains the programs below, each under its own license. They are unmodified,
except that debugging data was removed from the ZFS kernel modules. They run in
a separate virtual machine. None of their authors endorse AnyMount or are
responsible for it, and they too give no warranty. The full texts of the GPL,
LGPL, Apache and CDDL licenses are in this folder.

Compiled into the app:

  swift-argument-parser    Apache-2.0 with Runtime Library Exception
    https://github.com/apple/swift-argument-parser
  Go runtime and golang.org/x/sys    BSD-3-Clause, see Go.txt
    https://go.dev

From Alpine Linux %s. "Source" is the exact recipe each program was built from.
It names the original source archive and contains every change made to it:

`

// licenseList describes every package in the image, for people who receive it.
func licenseList(branch string, packages []*pkg) (string, error) {
	sorted := append([]*pkg(nil), packages...)
	sort.Slice(sorted, func(i, j int) bool { return sorted[i].name < sorted[j].name })
	var b strings.Builder
	fmt.Fprintf(&b, licensesIntro, branch)
	for _, p := range sorted {
		if p.license == "" || p.origin == "" || p.commit == "" {
			return "", fmt.Errorf("%s does not state its license or source", p.name)
		}
		fmt.Fprintf(&b, "  %s %s    %s\n    %s\n    Source: https://gitlab.alpinelinux.org/alpine/aports/-/tree/%s/%s/%s\n",
			p.name, p.version, p.license, p.url, p.commit, p.repo, p.origin)
	}
	return b.String(), nil
}
