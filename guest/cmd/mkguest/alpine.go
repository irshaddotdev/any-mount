package main

import (
	"archive/tar"
	"bufio"
	"bytes"
	"compress/gzip"
	"crypto"
	"crypto/rsa"
	"crypto/sha1"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/hex"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"
)

// pkg is one package record from an Alpine APKINDEX.
type pkg struct {
	name     string
	version  string
	repo     string
	checksum []byte // SHA-1 of the package's control segment
	depends  []string
	provides []string

	// For the list of licenses: the recipe it was built from and its website.
	license, origin, commit, url string
}

func (p *pkg) filename() string { return p.name + "-" + p.version + ".apk" }

// repository is a verified set of package records.
type repository struct {
	mirror, branch, arch string
	cacheDir             string
	keys                 map[string]*rsa.PublicKey
	byName               map[string]*pkg
	providers            map[string][]*pkg
}

func loadKeys(dir string) (map[string]*rsa.PublicKey, error) {
	paths, err := filepath.Glob(filepath.Join(dir, "*.rsa.pub"))
	if err != nil {
		return nil, err
	}
	keys := map[string]*rsa.PublicKey{}
	for _, path := range paths {
		raw, err := os.ReadFile(path)
		if err != nil {
			return nil, err
		}
		block, _ := pem.Decode(raw)
		if block == nil {
			return nil, fmt.Errorf("%s: not a PEM file", path)
		}
		parsed, err := x509.ParsePKIXPublicKey(block.Bytes)
		if err != nil {
			return nil, fmt.Errorf("%s: %w", path, err)
		}
		key, ok := parsed.(*rsa.PublicKey)
		if !ok {
			return nil, fmt.Errorf("%s: not an RSA key", path)
		}
		keys[filepath.Base(path)] = key
	}
	if len(keys) == 0 {
		return nil, fmt.Errorf("no signing keys in %s", dir)
	}
	return keys, nil
}

func (r *repository) url(repo, file string) string {
	return fmt.Sprintf("%s/%s/%s/%s/%s", r.mirror, r.branch, repo, r.arch, file)
}

// load downloads and verifies the index of each repo, then merges them.
func (r *repository) load(repos ...string) error {
	r.byName = map[string]*pkg{}
	r.providers = map[string][]*pkg{}
	for _, repo := range repos {
		raw, err := httpGet(r.url(repo, "APKINDEX.tar.gz"))
		if err != nil {
			return err
		}
		index, err := r.verifyIndex(raw)
		if err != nil {
			return fmt.Errorf("%s index: %w", repo, err)
		}
		if err := r.parseIndex(repo, index); err != nil {
			return fmt.Errorf("%s index: %w", repo, err)
		}
	}
	return nil
}

// verifyIndex checks the RSA signature over the index and returns its text.
//
// An APKINDEX.tar.gz is two concatenated gzip members: a tar holding
// ".SIGN.RSA[256].<key name>", then the signed payload.
func (r *repository) verifyIndex(raw []byte) (string, error) {
	members, err := splitGzip(raw)
	if err != nil {
		return "", err
	}
	if len(members) != 2 {
		return "", fmt.Errorf("expected 2 gzip members, found %d", len(members))
	}
	sigFiles, err := untarAll(members[0].plain)
	if err != nil {
		return "", err
	}
	verified := false
	for name, sig := range sigFiles {
		var hash crypto.Hash
		var digest []byte
		var keyName string
		if rest, ok := strings.CutPrefix(name, ".SIGN.RSA256."); ok {
			sum := sha256.Sum256(members[1].raw)
			hash, digest, keyName = crypto.SHA256, sum[:], rest
		} else if rest, ok := strings.CutPrefix(name, ".SIGN.RSA."); ok {
			sum := sha1.Sum(members[1].raw)
			hash, digest, keyName = crypto.SHA1, sum[:], rest
		} else {
			continue
		}
		key, ok := r.keys[keyName]
		if !ok {
			continue
		}
		if err := rsa.VerifyPKCS1v15(key, hash, digest, sig); err != nil {
			return "", fmt.Errorf("signature by %s is invalid: %w", keyName, err)
		}
		verified = true
	}
	if !verified {
		return "", errors.New("not signed by a trusted key")
	}
	files, err := untarAll(members[1].plain)
	if err != nil {
		return "", err
	}
	index, ok := files["APKINDEX"]
	if !ok {
		return "", errors.New("APKINDEX missing from archive")
	}
	return string(index), nil
}

func (r *repository) parseIndex(repo, index string) error {
	for _, record := range strings.Split(index, "\n\n") {
		p := &pkg{repo: repo}
		for _, line := range strings.Split(record, "\n") {
			if len(line) < 2 || line[1] != ':' {
				continue
			}
			value := line[2:]
			switch line[0] {
			case 'P':
				p.name = value
			case 'V':
				p.version = value
			case 'D':
				p.depends = strings.Fields(value)
			case 'p':
				p.provides = strings.Fields(value)
			case 'L':
				p.license = value
			case 'o':
				p.origin = value
			case 'c':
				p.commit = value
			case 'U':
				p.url = value
			case 'C':
				sum, err := base64.StdEncoding.DecodeString(strings.TrimPrefix(value, "Q1"))
				if err != nil || !strings.HasPrefix(value, "Q1") {
					return fmt.Errorf("%s: unsupported checksum %q", p.name, value)
				}
				p.checksum = sum
			}
		}
		if p.name == "" {
			continue
		}
		if _, dup := r.byName[p.name]; dup {
			continue
		}
		r.byName[p.name] = p
		for _, provided := range p.provides {
			key := stripVersion(provided)
			r.providers[key] = append(r.providers[key], p)
		}
	}
	return nil
}

// resolve returns the named packages and their transitive dependencies,
// leaving out anything in skip.
func (r *repository) resolve(names []string, skip map[string]bool) ([]*pkg, error) {
	var out []*pkg
	seen := map[string]bool{}
	var visit func(want, by string) error
	visit = func(want, by string) error {
		if strings.HasPrefix(want, "!") {
			return nil
		}
		want = stripVersion(want)
		if skip[want] || strings.HasPrefix(want, "/") {
			return nil
		}
		p := r.byName[want]
		if p == nil {
			candidates := r.providers[want]
			for _, c := range candidates {
				if seen[c.name] {
					return nil
				}
			}
			if len(candidates) == 0 {
				return fmt.Errorf("nothing provides %q (needed by %s)", want, by)
			}
			p = candidates[0]
		}
		if seen[p.name] || skip[p.name] {
			return nil
		}
		seen[p.name] = true
		out = append(out, p)
		for _, dep := range p.depends {
			if err := visit(dep, p.name); err != nil {
				return err
			}
		}
		return nil
	}
	for _, name := range names {
		if err := visit(name, "the image"); err != nil {
			return nil, err
		}
	}
	return out, nil
}

// fetch downloads a package, verifies it against the signed index, and returns
// its file tree as an uncompressed tar.
func (r *repository) fetch(p *pkg) ([]byte, error) {
	path := filepath.Join(r.cacheDir, p.filename())
	raw, err := os.ReadFile(path)
	if err == nil {
		if data, err := verifyPackage(raw, p); err == nil {
			return data, nil
		}
	}
	log.Printf("downloading %s", p.filename())
	raw, err = httpGet(r.url(p.repo, p.filename()))
	if err != nil {
		return nil, err
	}
	data, err := verifyPackage(raw, p)
	if err != nil {
		return nil, fmt.Errorf("%s: %w", p.filename(), err)
	}
	if err := os.WriteFile(path, raw, 0o644); err != nil {
		return nil, err
	}
	return data, nil
}

// verifyPackage walks the chain of trust: the signed index names the SHA-1 of
// the control segment, and the control segment names the SHA-256 of the data.
func verifyPackage(raw []byte, p *pkg) ([]byte, error) {
	members, err := splitGzip(raw)
	if err != nil {
		return nil, err
	}
	if len(members) != 3 {
		return nil, fmt.Errorf("expected 3 gzip members, found %d", len(members))
	}
	control, data := members[1], members[2]
	if sum := sha1.Sum(control.raw); !bytes.Equal(sum[:], p.checksum) {
		return nil, errors.New("control segment does not match the signed index")
	}
	files, err := untarAll(control.plain)
	if err != nil {
		return nil, err
	}
	want := ""
	scanner := bufio.NewScanner(bytes.NewReader(files[".PKGINFO"]))
	for scanner.Scan() {
		if value, ok := strings.CutPrefix(scanner.Text(), "datahash = "); ok {
			want = value
		}
	}
	sum := sha256.Sum256(data.raw)
	if want == "" || hex.EncodeToString(sum[:]) != want {
		return nil, errors.New("data segment does not match its recorded hash")
	}
	return data.plain, nil
}

type gzipMember struct{ raw, plain []byte }

// splitGzip separates concatenated gzip members, keeping the raw bytes of each
// because signatures and hashes cover the compressed form.
func splitGzip(raw []byte) ([]gzipMember, error) {
	var out []gzipMember
	reader := bytes.NewReader(raw)
	for reader.Len() > 0 {
		start := len(raw) - reader.Len()
		zr, err := gzip.NewReader(reader)
		if err != nil {
			return nil, err
		}
		zr.Multistream(false)
		plain, err := io.ReadAll(zr)
		if err != nil {
			return nil, err
		}
		end := len(raw) - reader.Len()
		out = append(out, gzipMember{raw: raw[start:end], plain: plain})
	}
	return out, nil
}

func untarAll(data []byte) (map[string][]byte, error) {
	files := map[string][]byte{}
	tr := tar.NewReader(bytes.NewReader(data))
	for {
		header, err := tr.Next()
		// Control segments are cut without the tar end-of-archive marker.
		if err == io.EOF || errors.Is(err, io.ErrUnexpectedEOF) {
			return files, nil
		}
		if err != nil {
			return nil, err
		}
		body, err := io.ReadAll(tr)
		if err != nil {
			return nil, err
		}
		files[header.Name] = body
	}
}

func stripVersion(s string) string {
	if i := strings.IndexAny(s, "=<>~"); i >= 0 {
		return s[:i]
	}
	return s
}

func httpGet(url string) ([]byte, error) {
	client := &http.Client{Timeout: 10 * time.Minute}
	var lastErr error
	for attempt := range 3 {
		if attempt > 0 {
			time.Sleep(time.Duration(attempt) * 2 * time.Second)
		}
		resp, err := client.Get(url)
		if err != nil {
			lastErr = err
			continue
		}
		body, err := io.ReadAll(resp.Body)
		resp.Body.Close()
		if resp.StatusCode != http.StatusOK {
			lastErr = fmt.Errorf("GET %s: %s", url, resp.Status)
			if resp.StatusCode < 500 {
				return nil, lastErr
			}
			continue
		}
		if err != nil {
			lastErr = err
			continue
		}
		return body, nil
	}
	return nil, lastErr
}
