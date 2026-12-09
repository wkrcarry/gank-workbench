// Serve a single authorized directory over stdin/stdout, with no TCP listener.
package main

import (
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/pkg/sftp"
)

type project struct {
	root     *os.Root
	writable bool
}
type stdio struct {
	io.Reader
	io.Writer
}

func (stdio) Close() error { return nil }

func relative(name string) (string, error) {
	if !strings.HasPrefix(name, "/") || strings.ContainsAny(name, "\\:\x00") {
		return "", fs.ErrInvalid
	}
	name = strings.TrimPrefix(name, "/")
	if name == "" {
		return ".", nil
	}
	return filepath.Localize(name)
}

func (p project) open(r *sftp.Request) (*os.File, error) {
	name, err := relative(r.Filepath)
	if err != nil {
		return nil, err
	}
	f := r.Pflags()
	if !p.writable && (f.Write || f.Creat || f.Trunc || f.Excl || f.Append) {
		return nil, fs.ErrPermission
	}
	flags := os.O_RDONLY
	if f.Read && f.Write {
		flags = os.O_RDWR
	} else if f.Write {
		flags = os.O_WRONLY
	}
	if f.Creat {
		flags |= os.O_CREATE
	}
	if f.Trunc {
		flags |= os.O_TRUNC
	}
	if f.Excl {
		flags |= os.O_EXCL
	}
	return p.root.OpenFile(name, flags, 0666)
}
func (p project) Fileread(r *sftp.Request) (io.ReaderAt, error)           { return p.open(r) }
func (p project) Filewrite(r *sftp.Request) (io.WriterAt, error)          { return p.open(r) }
func (p project) OpenFile(r *sftp.Request) (sftp.WriterAtReaderAt, error) { return p.open(r) }

func (p project) Filecmd(r *sftp.Request) error {
	if !p.writable {
		return fs.ErrPermission
	}
	name, err := relative(r.Filepath)
	if err != nil {
		return err
	}
	switch r.Method {
	case "Mkdir":
		return p.root.Mkdir(name, 0777)
	case "Rmdir", "Remove":
		return p.root.Remove(name)
	case "Rename", "PosixRename":
		dest, err := relative(r.Target)
		if err != nil {
			return err
		}
		return p.root.Rename(name, dest)
	case "Setstat":
		attrs, flags := r.Attributes(), r.AttrFlags()
		if flags.Size {
			file, err := p.root.OpenFile(name, os.O_WRONLY, 0)
			if err != nil {
				return err
			}
			defer file.Close()
			if err = file.Truncate(int64(attrs.Size)); err != nil {
				return err
			}
		}
		if flags.Acmodtime {
			return p.root.Chtimes(name, time.Unix(int64(attrs.Atime), 0), time.Unix(int64(attrs.Mtime), 0))
		}
		return nil
	default:
		return sftp.ErrSSHFxOpUnsupported
	}
}
func (p project) PosixRename(r *sftp.Request) error { return p.Filecmd(r) }

type entries []os.FileInfo

func (e entries) ListAt(dst []os.FileInfo, offset int64) (int, error) {
	if offset >= int64(len(e)) {
		return 0, io.EOF
	}
	n := copy(dst, e[offset:])
	if n < len(dst) {
		return n, io.EOF
	}
	return n, nil
}
func (p project) Filelist(r *sftp.Request) (sftp.ListerAt, error) {
	name, err := relative(r.Filepath)
	if err != nil {
		return nil, err
	}
	if r.Method == "Stat" || r.Method == "Lstat" {
		info, err := p.root.Stat(name)
		if err != nil {
			return nil, err
		}
		return entries{info}, nil
	}
	if r.Method != "List" {
		return nil, sftp.ErrSSHFxOpUnsupported
	}
	dir, err := p.root.Open(name)
	if err != nil {
		return nil, err
	}
	defer dir.Close()
	info, err := dir.Readdir(-1)
	return entries(info), err
}
func run() error {
	if len(os.Args) != 3 || (os.Args[2] != "ro" && os.Args[2] != "rw") {
		return errors.New("expected a project directory and ro/rw")
	}
	root, err := os.OpenRoot(os.Args[1])
	if err != nil {
		return err
	}
	defer root.Close()
	p := project{root, os.Args[2] == "rw"}
	server := sftp.NewRequestServer(stdio{os.Stdin, os.Stdout}, sftp.Handlers{
		FileGet: p, FilePut: p, FileCmd: p, FileList: p,
	})
	defer server.Close()
	if err := server.Serve(); !errors.Is(err, io.EOF) {
		return err
	}
	return nil
}
func main() {
	if err := run(); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
