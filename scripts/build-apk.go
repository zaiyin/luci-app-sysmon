// build-apk.go — tulis satu paket .apk (format v3/ADB, apk-tools 3) dari
// direktori stage. Dipakai oleh scripts/build-apk.sh (repack .ipk -> .apk).
//
// Memakai github.com/M0Rf30/pkgformat/apk/adb (WritePackage) — pustaka yang
// menulis .apk v3 dengan cara yang sama seperti "apk mkpkg", teruji terhadap
// apk-tools 3.0.9. Paket TIDAK ditandatangani (unsigned); install di router
// memakai "apk add --allow-untrusted".
//
// Isi paket (file + mode + pemilik) diambil apa adanya dari stage dir:
// direktori + file biasa dipertahankan modenya, pemilik root:root, mtime
// dipertahankan dari stage. Symlink dipertahankan (target dicatat).
// Metadata (.conffiles/.conffiles_static/.list) dibuat oleh build-apk.sh
// di dalam stage sebelum program ini dipanggil.
package main

import (
	"bytes"
	"crypto/sha256"
	"flag"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"github.com/M0Rf30/pkgformat/apk/adb"
)

func main() {
	stage := flag.String("stage", "", "direktori stage (isi paket, path relatif tanpa leading /)")
	out := flag.String("out", "", "path file .apk keluaran")
	name := flag.String("name", "", "nama paket")
	version := flag.String("version", "", "versi apk, format <ver>-r<rel> (cth 1.0.0-r4)")
	arch := flag.String("arch", "x86_64", "arsitektur")
	license := flag.String("license", "GPL-3.0", "lisensi")
	origin := flag.String("origin", "", "origin (feed/path paket)")
	url := flag.String("url", "", "URL homepage")
	maintainer := flag.String("maintainer", "Muse <muse@local>", "maintainer")
	desc := flag.String("desc", "", "deskripsi satu baris")
	depends := flag.String("depends", "", "depends, dipisah koma")
	recommends := flag.String("recommends", "", "recommends, dipisah koma")
	postinstall := flag.String("postinstall", "", "file skrip post-install")
	predeinstall := flag.String("predeinstall", "", "file skrip pre-deinstall")
	postupgrade := flag.String("postupgrade", "", "file skrip post-upgrade")
	verify := flag.Bool("verify", true, "verifikasi ulang .apk hasil tulis (parse + bandingkan isi)")
	flag.Parse()

	if *stage == "" || *out == "" || *name == "" || *version == "" {
		fmt.Fprintln(os.Stderr, "ERROR: -stage, -out, -name, -version wajib diisi")
		flag.Usage()
		os.Exit(1)
	}

	split := func(s string) []string {
		if strings.TrimSpace(s) == "" {
			return nil
		}
		var out []string
		for _, p := range strings.Split(s, ",") {
			if p = strings.TrimSpace(p); p != "" {
				out = append(out, p)
			}
		}
		return out
	}

	readScript := func(path, label string) string {
		if path == "" {
			return ""
		}
		b, err := os.ReadFile(path)
		if err != nil {
			fatalf("baca skrip %s (%s): %v", label, path, err)
		}
		return string(b)
	}

	files, err := filesFromStage(*stage)
	if err != nil {
		fatalf("stage %s: %v", *stage, err)
	}
	fmt.Printf("stage %s: %d entri (file+dir)\n", *stage, len(files))

	spec := &adb.Spec{
		Info: adb.Info{
			Name:        *name,
			Version:     *version,
			Arch:        *arch,
			License:     *license,
			Origin:      *origin,
			URL:         *url,
			Maintainer:  *maintainer,
			Description: *desc,
			Depends:     split(*depends),
			Recommends:  split(*recommends),
			BuildTime:   uint64(time.Now().Unix()),
		},
		Scripts: adb.Scripts{
			PostInstall:  readScript(*postinstall, "post-install"),
			PreDeinstall: readScript(*predeinstall, "pre-deinstall"),
			PostUpgrade:  readScript(*postupgrade, "post-upgrade"),
		},
		Files: files,
	}

	var buf bytes.Buffer
	written, err := adb.WritePackage(&buf, spec, adb.WriteOptions{})
	if err != nil {
		fatalf("WritePackage: %v", err)
	}
	if err := os.WriteFile(*out, buf.Bytes(), 0644); err != nil {
		fatalf("tulis %s: %v", *out, err)
	}
	sum := sha256.Sum256(buf.Bytes())
	fmt.Printf("OK: %s (%d byte)\n", *out, len(buf.Bytes()))
	fmt.Printf("sha256: %x\n", sum)
	fmt.Printf("info: name=%s version=%s arch=%s installed-size=%d depends=%v recommends=%v\n",
		written.Info.Name, written.Info.Version, written.Info.Arch,
		written.Info.InstalledSize, written.Info.Depends, written.Info.Recommends)

	if *verify {
		if err := verifyPackage(*out, files); err != nil {
			fatalf("verifikasi %s: %v", *out, err)
		}
		fmt.Printf("VERIFY OK: %s (isi + hash file cocok dengan stage)\n", *out)
	}
}

func fatalf(format string, args ...any) {
	fmt.Fprintf(os.Stderr, "ERROR: "+format+"\n", args...)
	os.Exit(1)
}

// filesFromStage membaca seluruh tree stage (lexical order): direktori
// dipertahankan modenya, file biasa dibaca isinya. Pemilik root:root,
// mtime dipertahankan dari filesystem.
func filesFromStage(stage string) ([]adb.File, error) {
	stage = filepath.Clean(stage)
	var files []adb.File
	err := filepath.WalkDir(stage, func(p string, d fs.DirEntry, walkErr error) error {
		if walkErr != nil {
			return walkErr
		}
		if p == stage {
			return nil
		}
		rel, err := filepath.Rel(stage, p)
		if err != nil {
			return err
		}
		rel = filepath.ToSlash(rel)
		info, err := d.Info()
		if err != nil {
			return err
		}
		f := adb.File{
			Name:    rel,
			Mode:    info.Mode(),
			ModTime: info.ModTime(),
			Uname:   "root",
			Gname:   "root",
		}
		switch {
		case info.Mode()&fs.ModeDir != 0:
			// direktori: tidak ada konten
		case info.Mode()&fs.ModeSymlink != 0:
			target, err := os.Readlink(p)
			if err != nil {
				return err
			}
			f.LinkTarget = target
			f.Size = int64(len(target))
		case info.Mode().IsRegular():
			f.Size = info.Size()
			path := p // tangkap untuk closure
			f.Open = func() (io.ReadCloser, error) {
				return os.Open(path)
			}
		default:
			return fmt.Errorf("%s: tipe file tidak didukung (%s)", rel, info.Mode())
		}
		files = append(files, f)
		return nil
	})
	if err != nil {
		return nil, err
	}
	// urutan deterministik (WalkDir sudah lexical, tapi pastikan)
	sort.Slice(files, func(i, j int) bool { return files[i].Name < files[j].Name })
	return files, nil
}

// verifyPackage membaca kembali .apk, lalu membandingkan daftar file +
// sha256 tiap file reguler dengan stage (yang dipakai membangunnya).
func verifyPackage(apkPath string, want []adb.File) error {
	fh, err := os.Open(apkPath)
	if err != nil {
		return err
	}
	defer fh.Close()
	pkg, err := adb.ParsePackage(fh, adb.ReadOptions{})
	if err != nil {
		return fmt.Errorf("ParsePackage: %w", err)
	}

	// kumpulkan file reguler yang diharapkan (nama -> sha256 isi)
	wantHash := map[string]string{}
	var wantNames []string
	for _, f := range want {
		if f.Mode.IsRegular() && f.Mode.Type() == 0 {
			rc, err := f.Open()
			if err != nil {
				return err
			}
			h := sha256.New()
			if _, err := io.Copy(h, rc); err != nil {
				rc.Close()
				return err
			}
			rc.Close()
			wantHash[f.Name] = fmt.Sprintf("%x", h.Sum(nil))
			wantNames = append(wantNames, f.Name)
		}
	}

	// kumpulkan file dari paket hasil parse (nama -> sha256 isi)
	gotHash := map[string]string{}
	for _, d := range pkg.Paths {
		for _, fe := range d.Files {
			full := fe.Name
			if d.Name != "" {
				full = d.Name + "/" + fe.Name
			}
			if len(fe.Hash) == 32 { // SHA-256
				gotHash[full] = fmt.Sprintf("%x", fe.Hash)
			} else if len(fe.Hash) > 0 {
				gotHash[full] = fmt.Sprintf("hash-len-%d:%x", len(fe.Hash), fe.Hash)
			}
		}
	}

	if len(gotHash) != len(wantHash) {
		return fmt.Errorf("jumlah file reguler berbeda: paket=%d stage=%d", len(gotHash), len(wantHash))
	}
	for name, wh := range wantHash {
		gh, ok := gotHash[name]
		if !ok {
			return fmt.Errorf("file %s hilang di paket", name)
		}
		if gh != wh {
			return fmt.Errorf("hash %s berbeda: paket=%s stage=%s", name, gh, wh)
		}
	}
	_ = wantNames
	return nil
}
