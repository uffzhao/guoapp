//go:build !android

package core

import (
	"io"
	"os"
	"strings"
	"testing"
)

// TestCENCPlatformLogWritesToStderr 规定非 Android 平台（iOS/主机）的取证出口：
// 每条事件落到 stderr 并带 CENCDecrypt 前缀，供 flutter logs / Console.app 采集。
func TestCENCPlatformLogWritesToStderr(t *testing.T) {
	original := os.Stderr
	read, write, err := os.Pipe()
	if err != nil {
		t.Fatalf("create pipe: %v", err)
	}
	os.Stderr = write
	cencPlatformLog("ready session=s1 tracks=2")
	if err := write.Close(); err != nil {
		t.Fatalf("close writer: %v", err)
	}
	os.Stderr = original

	captured, err := io.ReadAll(read)
	if err != nil {
		t.Fatalf("read pipe: %v", err)
	}
	got := string(captured)
	if !strings.Contains(got, "CENCDecrypt: ready session=s1 tracks=2\n") {
		t.Fatalf("stderr = %q, want a CENCDecrypt-prefixed ready line", got)
	}
}
