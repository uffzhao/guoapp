//go:build android

package core

/*
#include <android/log.h>
#include <stdlib.h>

static void duanju_cenc_log(const char *message) {
	__android_log_print(ANDROID_LOG_INFO, "CENCDecrypt", "%s", message);
}
*/
import "C"

import "unsafe"

// cencPlatformLog 在 Android 上输出 logcat（tag=CENCDecrypt），便于真机/模拟器排障。
func cencPlatformLog(message string) {
	ptr := C.CString(message)
	defer C.free(unsafe.Pointer(ptr))
	C.duanju_cenc_log(ptr)
}
