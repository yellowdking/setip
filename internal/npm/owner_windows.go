//go:build windows

package npm

import "os"

func preserveOwner(path string, fi os.FileInfo) {}
