package main

// OneLake answers for one file under two addresses:
//
//	abfss://<workspace id>@onelake.dfs.fabric.microsoft.com/<lakehouse id>/Tables/...
//	abfss://<workspace name>@onelake.dfs.fabric.microsoft.com/<lakehouse name>.Lakehouse/Tables/...
//
// The tables are in the first form, but two hourly loads (2026-11-28, 2026-11-29) wrote a data
// file and a manifest of fct_interconnector, fct_curtailment_region and fct_region in the
// second. iceberg-go's Azure FileIO only opens the authority it was configured with (the
// first), so compaction and expiry failed on those tables (`URI authority "power@..." does not
// match`). Here the abfss scheme is registered again, as the same FileIO behind a wrapper that
// reads a path in the name form as the id form: WS_NAME and LH_NAME, set by the notebook.
// Without them nothing is registered and a name-form path fails as before.

import (
	"context"
	"fmt"
	iofs "io/fs"
	"net/url"
	"os"
	"strings"

	icebergio "github.com/apache/iceberg-go/io"
)

const onelakeHost = "@onelake.dfs.fabric.microsoft.com/"

type alias struct{ from, to string } // lowercase name-form prefix, id-form prefix

func (a alias) path(p string) string {
	if len(p) >= len(a.from) && strings.EqualFold(p[:len(a.from)], a.from) {
		return a.to + p[len(a.from):]
	}
	return p
}

// registerAlias replaces the abfss FileIO with one that reads name-form paths as id-form ones.
func registerAlias() {
	ws, lh, wsName, lhName := os.Getenv("WS_ID"), os.Getenv("LH_ID"), os.Getenv("WS_NAME"), os.Getenv("LH_NAME")
	if ws == "" || lh == "" || wsName == "" || lhName == "" {
		return
	}
	a := alias{
		from: "abfss://" + wsName + onelakeHost + lhName + ".Lakehouse/",
		to:   "abfss://" + ws + onelakeHost + lh + "/",
	}
	base := icebergio.NewRegistry() // a copy holding the Azure factory as imported
	icebergio.Unregister("abfss")
	icebergio.Register("abfss", func(ctx context.Context, parsed *url.URL, props map[string]string) (icebergio.IO, error) {
		inner, err := base.LoadFS(ctx, props, a.path(parsed.String()))
		if err != nil {
			return nil, err
		}
		full, ok := inner.(fullIO)
		if !ok {
			return nil, fmt.Errorf("abfss FileIO %T lacks a method the alias forwards", inner)
		}
		return aliasIO{full, a}, nil
	})
	fmt.Printf("paths %s... are read as %s...\n", a.from, a.to)
}

// fullIO: every interface iceberg-go's blob FileIO implements, so the wrapper hides none of them
// (a missing WriteFileIO would stop compaction writing, a missing ListableIO the orphan pass).
type fullIO interface {
	icebergio.IO
	icebergio.ReadFileIO
	icebergio.WriteFileIO
	icebergio.ListableIO
	icebergio.BulkRemovableIO
	icebergio.StatIO
	icebergio.RenameIO
	icebergio.RenameNoReplaceIO
	icebergio.RemoveAllIO
	icebergio.MkdirAllIO
}

type aliasIO struct {
	in fullIO
	a  alias
}

func (f aliasIO) Open(ctx context.Context, name string) (icebergio.File, error) {
	return f.in.Open(ctx, f.a.path(name))
}

func (f aliasIO) Remove(ctx context.Context, name string) error {
	return f.in.Remove(ctx, f.a.path(name))
}

func (f aliasIO) ReadFile(ctx context.Context, name string) ([]byte, error) {
	return f.in.ReadFile(ctx, f.a.path(name))
}

func (f aliasIO) Create(ctx context.Context, name string) (icebergio.FileWriter, error) {
	return f.in.Create(ctx, f.a.path(name))
}

func (f aliasIO) WriteFile(ctx context.Context, name string, p []byte) error {
	return f.in.WriteFile(ctx, f.a.path(name), p)
}

func (f aliasIO) WalkDir(ctx context.Context, root string, fn iofs.WalkDirFunc) error {
	return f.in.WalkDir(ctx, f.a.path(root), fn)
}

// DeleteFiles answers with the paths as the caller gave them, which compares them to its own.
func (f aliasIO) DeleteFiles(ctx context.Context, paths []string) ([]string, error) {
	given := make(map[string]string, len(paths))
	mapped := make([]string, len(paths))
	for i, p := range paths {
		mapped[i] = f.a.path(p)
		given[mapped[i]] = p
	}
	deleted, err := f.in.DeleteFiles(ctx, mapped)
	for i, d := range deleted {
		if p, ok := given[d]; ok {
			deleted[i] = p
		}
	}
	return deleted, err
}

func (f aliasIO) Stat(ctx context.Context, path string) (iofs.FileInfo, error) {
	return f.in.Stat(ctx, f.a.path(path))
}

func (f aliasIO) Rename(ctx context.Context, oldpath, newpath string) error {
	return f.in.Rename(ctx, f.a.path(oldpath), f.a.path(newpath))
}

func (f aliasIO) RenameNoReplace(ctx context.Context, oldpath, newpath string) error {
	return f.in.RenameNoReplace(ctx, f.a.path(oldpath), f.a.path(newpath))
}

func (f aliasIO) RemoveAll(ctx context.Context, name string) error {
	return f.in.RemoveAll(ctx, f.a.path(name))
}

func (f aliasIO) MkdirAll(ctx context.Context, path string) error {
	return f.in.MkdirAll(ctx, f.a.path(path))
}
