//go:build !android

package core

import (
	"fmt"
	"os"
)

// cencPlatformLog 在非 Android 平台（含 iOS）输出到 stderr，带 CENCDecrypt 前缀，
// 供 flutter logs / Console.app 采集 ready/decrypt/session_end/fallback 全量事件；
// 关键事件同时记录进诊断 JSONL。不引入 cgo，Android 分支行为零变化。
func cencPlatformLog(message string) {
	fmt.Fprintf(os.Stderr, "CENCDecrypt: %s\n", message)
}
