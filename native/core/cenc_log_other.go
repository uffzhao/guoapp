//go:build !android

package core

// cencPlatformLog 在非 Android 平台为空操作；关键事件同时记录进诊断 JSONL。
func cencPlatformLog(message string) {}
