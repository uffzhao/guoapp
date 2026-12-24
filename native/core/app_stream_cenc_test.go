package core

import (
	"bytes"
	"context"
	"crypto/aes"
	"crypto/cipher"
	"encoding/binary"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

// TestNativeCENCProxyDecryptsMP4 端到端验证：CENC 加密 MP4 经本地代理后输出明文。
func TestNativeCENCProxyDecryptsMP4(t *testing.T) {
	key := []byte("0123456789abcdef")
	samples := [][]byte{
		bytes.Repeat([]byte{0xAA}, 64),
		bytes.Repeat([]byte{0xBB}, 128),
		bytes.Repeat([]byte{0xCC}, 32),
	}
	mp4, plainMDAT := makeMinimalMP4(t, samples, key)

	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "video/mp4")
		http.ServeContent(w, r, "video.mp4", time.Time{}, bytes.NewReader(mp4))
	}))
	defer upstream.Close()

	engine, err := newNativeEngine(t.TempDir(), "")
	if err != nil {
		t.Fatal(err)
	}
	stream, err := newNativeStreamServer(engine.downloader)
	if err != nil {
		t.Fatal(err)
	}
	defer stream.server.Close()

	address, token, cencProxied := stream.nativeOpen(providerMedia{URL: upstream.URL + "/video.mp4", CENCKey: key})
	defer stream.nativeRelease(token)
	if !cencProxied {
		t.Fatal("expected CENC proxy decryption to be active")
	}

	// 全量请求：输出应为 ftyp + 剥离后 moov + 明文 mdat
	resp, err := http.Get(address)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200, got %d", resp.StatusCode)
	}
	body, err := io.ReadAll(resp.Body)
	if err != nil {
		t.Fatal(err)
	}

	// 验证 mdat 部分为明文
	mdatStart := findBoxStart(body, "mdat")
	if mdatStart < 0 {
		t.Fatal("mdat not found in proxy output")
	}
	mdatBox, _ := parseBoxAt(body, mdatStart)
	outputMDAT := boxPayload(body, mdatBox)
	if !bytes.Equal(outputMDAT, plainMDAT) {
		t.Fatalf("decrypted mdat mismatch: got %d bytes, want %d bytes", len(outputMDAT), len(plainMDAT))
	}

	// 验证 moov 已剥离加密 box
	moovStart := findBoxStart(body, "moov")
	if moovStart < 0 {
		t.Fatal("moov not found in proxy output")
	}
	moovBox, _ := parseBoxAt(body, moovStart)
	moovBytes := body[moovBox.offset : moovBox.offset+moovBox.size]
	for _, typ := range []string{"senc", "saio", "saiz", "sgpd", "sbgp"} {
		if containsBox(moovBytes, typ) {
			t.Fatalf("output moov still contains %s box", typ)
		}
	}

	// Range 请求：返回字节应与全量输出对应区间一致
	rangeReq, _ := http.NewRequest(http.MethodGet, address, nil)
	rangeReq.Header.Set("Range", "bytes=10-70")
	rangeResp, err := http.DefaultClient.Do(rangeReq)
	if err != nil {
		t.Fatal(err)
	}
	defer rangeResp.Body.Close()
	if rangeResp.StatusCode != http.StatusPartialContent {
		t.Fatalf("expected 206, got %d", rangeResp.StatusCode)
	}
	rangeBody, err := io.ReadAll(rangeResp.Body)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(rangeBody, body[10:71]) {
		t.Fatalf("range output mismatch: got %d bytes, want %d bytes", len(rangeBody), 61)
	}

	// 解密计数：全量请求解密 3 个 sample 共 224 字节
	session := stream.sessions[token]
	if got := session.cencSamples.Load(); got != 3 {
		t.Fatalf("decrypted sample count=%d, want 3", got)
	}
	if got := session.cencBytes.Load(); got != 224 {
		t.Fatalf("decrypted bytes=%d, want 224", got)
	}
	if session.cencServes.Load() < 1 {
		t.Fatal("expected at least one mdat decrypt request")
	}
	// 诊断事件：moov 解析就绪、无回退
	_, text := streamDiagnosticEvents(t, stream)
	if !strings.Contains(text, "stream.cenc_decrypt_ready") || !strings.Contains(text, "samples=3") {
		t.Fatalf("missing cenc_decrypt_ready diagnostic: %s", text)
	}
	if strings.Contains(text, "stream.cenc_fallback") {
		t.Fatalf("unexpected fallback diagnostic: %s", text)
	}
}

// TestNativeCENCFallbackOnUnsupported 验证不支持的 CENC 变体回退到 libmpv 路径。
func TestNativeCENCFallbackOnUnsupported(t *testing.T) {
	// 构造一个没有 senc 的 MP4（非 CENC），但传入 CENCKey，应回退
	key := []byte("0123456789abcdef")
	// 用明文 sample 构造（makeMinimalMP4 会加密，但我们构造一个无 senc 的 MP4）
	plainMP4 := makePlainMP4NoSenc(t, [][]byte{bytes.Repeat([]byte{0xAA}, 64)})

	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "video/mp4")
		http.ServeContent(w, r, "video.mp4", time.Time{}, bytes.NewReader(plainMP4))
	}))
	defer upstream.Close()

	engine, err := newNativeEngine(t.TempDir(), "")
	if err != nil {
		t.Fatal(err)
	}
	stream, err := newNativeStreamServer(engine.downloader)
	if err != nil {
		t.Fatal(err)
	}
	defer stream.server.Close()

	_, token, cencProxied := stream.nativeOpen(providerMedia{URL: upstream.URL + "/video.mp4", CENCKey: key})
	defer stream.nativeRelease(token)
	if cencProxied {
		t.Fatal("expected CENC proxy to fallback (no senc box)")
	}
	_, text := streamDiagnosticEvents(t, stream)
	if !strings.Contains(text, "stream.cenc_fallback") {
		t.Fatalf("missing cenc_fallback diagnostic: %s", text)
	}
}

// TestNativeCENCProxyDecryptsRealAudioVideo 用真实 FFmpeg H264+AAC 内容验证：
// Go 侧对明文 MP4 施加 full-sample CENC-AES-CTR（还原红果真实布局 stsd→enca/encv→sinf、
// AAC 多 sample/chunk），代理输出的明文 MP4 在“无密钥”条件下必须被 ffmpeg 完整解码（音视频均无错误）。
func TestNativeCENCProxyDecryptsRealAudioVideo(t *testing.T) {
	ffmpeg, err := exec.LookPath("ffmpeg")
	if err != nil {
		t.Skip("FFmpeg is required for the real CENC audio/video check")
	}
	key := []byte("0123456789abcdef")
	kid := bytes.Repeat([]byte{0xCD}, 16)

	directory := t.TempDir()
	plainPath := filepath.Join(directory, "plain.mp4")
	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	defer cancel()
	generate := exec.CommandContext(ctx, ffmpeg, "-v", "error", "-y",
		"-f", "lavfi", "-i", "color=c=black:s=160x90:r=10",
		"-f", "lavfi", "-i", "sine=frequency=440:sample_rate=44100",
		"-t", "3", "-c:v", "libx264", "-threads", "1", "-g", "10", "-pix_fmt", "yuv420p",
		"-c:a", "aac", "-movflags", "+faststart", plainPath)
	if output, err := generate.CombinedOutput(); err != nil {
		t.Fatalf("generate plain media: %v\n%s", err, output)
	}
	plain, err := os.ReadFile(plainPath)
	if err != nil {
		t.Fatal(err)
	}
	encrypted, plainMDAT := encryptFullSampleCENC(t, plain, key, kid)

	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "video/mp4")
		http.ServeContent(w, r, "cenc.mp4", time.Time{}, bytes.NewReader(encrypted))
	}))
	defer upstream.Close()

	engine, err := newNativeEngine(t.TempDir(), "")
	if err != nil {
		t.Fatal(err)
	}
	stream, err := newNativeStreamServer(engine.downloader)
	if err != nil {
		t.Fatal(err)
	}
	defer stream.server.Close()

	address, token, cencProxied := stream.nativeOpen(providerMedia{URL: upstream.URL + "/cenc.mp4", CENCKey: key})
	defer stream.nativeRelease(token)
	if !cencProxied {
		t.Fatal("expected CENC proxy decryption to be active for full-sample encrypted MP4")
	}

	resp, err := http.Get(address)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200, got %d", resp.StatusCode)
	}
	body, err := io.ReadAll(resp.Body)
	if err != nil {
		t.Fatal(err)
	}
	// moov 必须是明文形态：无 sinf/enca/encv
	for _, marker := range []string{"sinf", "enca", "encv", "senc", "tenc"} {
		if bytes.Contains(body, []byte(marker)) {
			t.Fatalf("proxy output still contains %q box", marker)
		}
	}
	// mdat 必须与明文逐字节一致
	mdatStart := findBoxStart(body, "mdat")
	if mdatStart < 0 {
		t.Fatal("mdat not found in proxy output")
	}
	mdatBox, _ := parseBoxAt(body, mdatStart)
	if got := boxPayload(body, mdatBox); !bytes.Equal(got, plainMDAT) {
		t.Fatalf("decrypted mdat mismatch: got %d bytes want %d bytes", len(got), len(plainMDAT))
	}

	// 无密钥 ffmpeg 解码：-xerror 把任意解码错误升级为失败；-map 强制音视频都解码
	decode := exec.CommandContext(ctx, ffmpeg, "-v", "error", "-xerror", "-i", address,
		"-map", "0:v", "-map", "0:a", "-f", "null", "-")
	if output, err := decode.CombinedOutput(); err != nil {
		t.Fatalf("decode proxied CENC MP4 without key: %v\n%s", err, output)
	}
}

// TestNativeCENCProxyRangeSemantics 验证 RFC 7233 Range 语义：
// 后缀范围 bytes=-N、开区间 bytes=N-、畸形头（按全量 200）、不可满足范围（416）。
func TestNativeCENCProxyRangeSemantics(t *testing.T) {
	key := []byte("0123456789abcdef")
	samples := [][]byte{
		bytes.Repeat([]byte{0xAA}, 64),
		bytes.Repeat([]byte{0xBB}, 128),
		bytes.Repeat([]byte{0xCC}, 32),
	}
	mp4, _ := makeMinimalMP4(t, samples, key)

	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		// 宽容上游：忽略含非法字符的畸形 Range，按全量 200 返回（模拟不严格校验 Range 的 CDN）
		if rh := r.Header.Get("Range"); strings.HasPrefix(rh, "bytes=") {
			leftover := strings.TrimFunc(strings.TrimPrefix(rh, "bytes="), func(c rune) bool {
				return (c >= '0' && c <= '9') || c == '-' || c == ',' || c == ' '
			})
			if leftover != "" {
				r.Header.Del("Range")
			}
		}
		w.Header().Set("Content-Type", "video/mp4")
		http.ServeContent(w, r, "video.mp4", time.Time{}, bytes.NewReader(mp4))
	}))
	defer upstream.Close()

	engine, err := newNativeEngine(t.TempDir(), "")
	if err != nil {
		t.Fatal(err)
	}
	stream, err := newNativeStreamServer(engine.downloader)
	if err != nil {
		t.Fatal(err)
	}
	defer stream.server.Close()

	address, token, cencProxied := stream.nativeOpen(providerMedia{URL: upstream.URL + "/video.mp4", CENCKey: key})
	defer stream.nativeRelease(token)
	if !cencProxied {
		t.Fatal("expected CENC proxy decryption to be active")
	}

	fullResp, err := http.Get(address)
	if err != nil {
		t.Fatal(err)
	}
	full, _ := io.ReadAll(fullResp.Body)
	fullResp.Body.Close()
	if fullResp.StatusCode != http.StatusOK {
		t.Fatalf("full GET: expected 200, got %d", fullResp.StatusCode)
	}
	total := len(full)

	doRange := func(t *testing.T, rangeHeader string) (*http.Response, []byte) {
		t.Helper()
		req, _ := http.NewRequest(http.MethodGet, address, nil)
		req.Header.Set("Range", rangeHeader)
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		body, _ := io.ReadAll(resp.Body)
		resp.Body.Close()
		return resp, body
	}

	// bytes=-N：末尾 N 字节
	resp, body := doRange(t, "bytes=-50")
	if resp.StatusCode != http.StatusPartialContent {
		t.Fatalf("suffix range: expected 206, got %d", resp.StatusCode)
	}
	if got := resp.Header.Get("Content-Range"); got != fmt.Sprintf("bytes %d-%d/%d", total-50, total-1, total) {
		t.Fatalf("suffix range Content-Range=%q", got)
	}
	if !bytes.Equal(body, full[total-50:]) {
		t.Fatalf("suffix range body mismatch: got %d bytes", len(body))
	}

	// bytes=N-：从 N 到末尾
	resp, body = doRange(t, "bytes=10-")
	if resp.StatusCode != http.StatusPartialContent {
		t.Fatalf("open-ended range: expected 206, got %d", resp.StatusCode)
	}
	if got := resp.Header.Get("Content-Range"); got != fmt.Sprintf("bytes 10-%d/%d", total-1, total) {
		t.Fatalf("open-ended Content-Range=%q", got)
	}
	if !bytes.Equal(body, full[10:]) {
		t.Fatalf("open-ended range body mismatch: got %d bytes want %d", len(body), total-10)
	}

	// 多区间取首个：bytes=10-19,... 等价 bytes=10-19
	resp, body = doRange(t, "bytes=10-19,100-109")
	if resp.StatusCode != http.StatusPartialContent {
		t.Fatalf("multi range: expected 206, got %d", resp.StatusCode)
	}
	if !bytes.Equal(body, full[10:20]) {
		t.Fatalf("multi range body mismatch: got %d bytes", len(body))
	}

	// 畸形 Range：两端都不可解析，按全量 200 处理
	resp, body = doRange(t, "bytes=abc-def")
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("malformed range: expected 200, got %d", resp.StatusCode)
	}
	if !bytes.Equal(body, full) {
		t.Fatalf("malformed range should return full body: got %d want %d", len(body), total)
	}

	// 区间末点落在 sample 中部：解密整个 sample 后只回请求区间（验证 ovEnd 钳制与拼接）
	mdatPayload := 64 + 128 + 32
	headerLen := total - mdatPayload
	resp, body = doRange(t, fmt.Sprintf("bytes=%d-%d", headerLen, headerLen+100))
	if resp.StatusCode != http.StatusPartialContent {
		t.Fatalf("mid-sample range: expected 206, got %d", resp.StatusCode)
	}
	if !bytes.Equal(body, full[headerLen:headerLen+101]) {
		t.Fatalf("mid-sample range body mismatch: got %d bytes want 101", len(body))
	}

	// 越界 Range：416
	resp, _ = doRange(t, fmt.Sprintf("bytes=%d-", total))
	if resp.StatusCode != http.StatusRequestedRangeNotSatisfiable {
		t.Fatalf("unsatisfiable range: expected 416, got %d", resp.StatusCode)
	}

	// HEAD：只回响应头不拉取 mdat
	headReq, _ := http.NewRequest(http.MethodHead, address, nil)
	headResp, err := http.DefaultClient.Do(headReq)
	if err != nil {
		t.Fatal(err)
	}
	headBody, _ := io.ReadAll(headResp.Body)
	headResp.Body.Close()
	if headResp.StatusCode != http.StatusOK || len(headBody) != 0 {
		t.Fatalf("HEAD: status=%d body=%d bytes", headResp.StatusCode, len(headBody))
	}
	if cl := headResp.ContentLength; cl != int64(total) {
		t.Fatalf("HEAD Content-Length=%d want %d", cl, total)
	}
}

// TestNativeCENCProxyMdatUpstreamFailure 验证 mdat 按需拉取失败时不得输出零填充 206：
// 上游 403、短响应体、连接失败都必须返回 502 并产生 cenc_decrypt_failed 诊断。
func TestNativeCENCProxyMdatUpstreamFailure(t *testing.T) {
	// mdat 子请求的 Range 起点在 mdat 偏移（>0）；prepare 探测为 bytes=0-33554431，
	// 客户端无 Range 探测请求没有 Range 头。仅对 mdat 子请求注入失败。
	isMdatFetch := func(r *http.Request) bool {
		rh := r.Header.Get("Range")
		return rh != "" && !strings.HasPrefix(rh, "bytes=0-")
	}
	cases := []struct {
		name   string
		serve  func(t *testing.T, w http.ResponseWriter, r *http.Request)
		reason string
	}{
		{
			name: "upstream_403",
			serve: func(t *testing.T, w http.ResponseWriter, r *http.Request) {
				if isMdatFetch(r) {
					http.Error(w, "forbidden", http.StatusForbidden)
					return
				}
				w.Header().Set("Content-Type", "video/mp4")
				http.ServeContent(w, r, "video.mp4", time.Time{}, bytes.NewReader(cencMdatFailureFixture(t)))
			},
			reason: "mdat_upstream_status",
		},
		{
			name: "short_body",
			serve: func(t *testing.T, w http.ResponseWriter, r *http.Request) {
				if isMdatFetch(r) {
					w.Header().Set("Content-Type", "video/mp4")
					w.Header().Set("Content-Range", "bytes 0-9/9999")
					w.WriteHeader(http.StatusPartialContent)
					_, _ = w.Write(bytes.Repeat([]byte{0x01}, 10))
					return
				}
				w.Header().Set("Content-Type", "video/mp4")
				http.ServeContent(w, r, "video.mp4", time.Time{}, bytes.NewReader(cencMdatFailureFixture(t)))
			},
			reason: "mdat_short_body",
		},
		{
			name: "request_error",
			serve: func(t *testing.T, w http.ResponseWriter, r *http.Request) {
				if isMdatFetch(r) {
					// 劫持连接后直接关闭，制造请求失败
					hj, ok := w.(http.Hijacker)
					if !ok {
						t.Fatalf("ResponseWriter does not support hijacking")
					}
					conn, _, _ := hj.Hijack()
					_ = conn.Close()
					return
				}
				w.Header().Set("Content-Type", "video/mp4")
				http.ServeContent(w, r, "video.mp4", time.Time{}, bytes.NewReader(cencMdatFailureFixture(t)))
			},
			reason: "mdat_fetch",
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				tc.serve(t, w, r)
			}))
			defer upstream.Close()

			engine, err := newNativeEngine(t.TempDir(), "")
			if err != nil {
				t.Fatal(err)
			}
			stream, err := newNativeStreamServer(engine.downloader)
			if err != nil {
				t.Fatal(err)
			}
			defer stream.server.Close()

			key := []byte("0123456789abcdef")
			address, token, cencProxied := stream.nativeOpen(providerMedia{URL: upstream.URL + "/video.mp4", CENCKey: key})
			defer stream.nativeRelease(token)
			if !cencProxied {
				t.Fatal("expected CENC proxy decryption to be active")
			}

			resp, err := http.Get(address)
			if err != nil {
				t.Fatal(err)
			}
			body, _ := io.ReadAll(resp.Body)
			resp.Body.Close()
			if resp.StatusCode != http.StatusBadGateway {
				t.Fatalf("expected 502 on mdat failure, got %d (body=%d bytes)", resp.StatusCode, len(body))
			}
			_, text := streamDiagnosticEvents(t, stream)
			if !strings.Contains(text, "stream.cenc_decrypt_failed") || !strings.Contains(text, tc.reason) {
				t.Fatalf("missing cenc_decrypt_failed/%s diagnostic: %q", tc.reason, text)
			}
		})
	}
}

// TestNativeCENCProxyMdatFetchBranches 覆盖 mdat 拉取的剩余分支：
// 无重叠 sample、请求构造失败、响应体读取中断、解密失败、上游忽略 Range 返回 200（含短体）。
func TestNativeCENCProxyMdatFetchBranches(t *testing.T) {
	key := []byte("0123456789abcdef")
	normalMP4, plainMDAT := makeMinimalMP4(t, [][]byte{
		bytes.Repeat([]byte{0xAA}, 64),
		bytes.Repeat([]byte{0xBB}, 128),
	}, key)

	// paddedMP4：mdat 末尾追加 16 字节非 sample 空隙（真实文件可能有尾部填充）
	paddedMP4 := func() []byte {
		b := append([]byte(nil), normalMP4...)
		mb, ok := findBox(b, "mdat")
		if !ok {
			t.Fatal("mdat missing")
		}
		binary.BigEndian.PutUint32(b[mb.offset:mb.offset+4], uint32(mb.size+16))
		return append(b, make([]byte, 16)...)
	}()

	// mdat 子请求的 Range 起点在 mdat 偏移（>0），prepare 探测为 bytes=0- 前缀
	isMdatFetch := func(r *http.Request) bool {
		rh := r.Header.Get("Range")
		return rh != "" && !strings.HasPrefix(rh, "bytes=0-")
	}
	serveFixture := func(w http.ResponseWriter, r *http.Request, mp4 []byte) {
		w.Header().Set("Content-Type", "video/mp4")
		http.ServeContent(w, r, "video.mp4", time.Time{}, bytes.NewReader(mp4))
	}

	cases := []struct {
		name       string
		cencKey    []byte
		fixture    []byte
		mdatHandle func(t *testing.T, w http.ResponseWriter, r *http.Request)
		request    func(address string) (*http.Response, []byte)
		wantStatus int
		wantReason string
		verify     func(t *testing.T, body []byte)
	}{
		{
			name:    "no_sample_in_tail_padding",
			cencKey: key,
			fixture: paddedMP4,
			mdatHandle: func(t *testing.T, w http.ResponseWriter, r *http.Request) {
				serveFixture(w, r, paddedMP4)
			},
			request: func(address string) (*http.Response, []byte) {
				req, _ := http.NewRequest(http.MethodGet, address, nil)
				req.Header.Set("Range", "bytes=-8") // 末尾 8 字节全部落在 sample 表之外的填充区
				resp, err := http.DefaultClient.Do(req)
				if err != nil {
					t.Fatal(err)
				}
				body, _ := io.ReadAll(resp.Body)
				resp.Body.Close()
				return resp, body
			},
			wantStatus: http.StatusBadGateway,
			wantReason: "mdat_no_sample",
		},
		{
			name:    "invalid_asset_address_rejected",
			cencKey: key,
			fixture: normalMP4,
			mdatHandle: func(t *testing.T, w http.ResponseWriter, r *http.Request) {
				serveFixture(w, r, normalMP4)
			},
			request:    nil, // 该用例白盒改写 session asset，见下方特殊处理
			wantStatus: http.StatusBadGateway,
			wantReason: "", // 地址守卫在透传探测阶段拦截，不产生 CENC 诊断
		},
		{
			name:    "upstream_body_read_error",
			cencKey: key,
			fixture: normalMP4,
			mdatHandle: func(t *testing.T, w http.ResponseWriter, r *http.Request) {
				hj, ok := w.(http.Hijacker)
				if !ok {
					t.Fatalf("ResponseWriter does not support hijacking")
				}
				conn, _, _ := hj.Hijack()
				defer conn.Close()
				// 声明 9999 字节只写 10 字节即断连：ReadAll 必须报错而不是当短体静默
				_, _ = conn.Write([]byte("HTTP/1.1 206 Partial Content\r\n" +
					"Content-Type: video/mp4\r\nContent-Length: 9999\r\n" +
					"Content-Range: bytes 0-9998/9999\r\n\r\n0123456789"))
			},
			request: func(address string) (*http.Response, []byte) {
				resp, err := http.Get(address)
				if err != nil {
					t.Fatal(err)
				}
				body, _ := io.ReadAll(resp.Body)
				resp.Body.Close()
				return resp, body
			},
			wantStatus: http.StatusBadGateway,
			wantReason: "mdat_read",
		},
		{
			name:    "decrypt_with_bad_key",
			cencKey: []byte("short"),
			fixture: normalMP4,
			mdatHandle: func(t *testing.T, w http.ResponseWriter, r *http.Request) {
				serveFixture(w, r, normalMP4)
			},
			request: func(address string) (*http.Response, []byte) {
				resp, err := http.Get(address)
				if err != nil {
					t.Fatal(err)
				}
				body, _ := io.ReadAll(resp.Body)
				resp.Body.Close()
				return resp, body
			},
			wantStatus: http.StatusBadGateway,
			wantReason: "mdat_decrypt",
		},
		{
			name:    "upstream_200_full_body_sliced",
			cencKey: key,
			fixture: normalMP4,
			mdatHandle: func(t *testing.T, w http.ResponseWriter, r *http.Request) {
				// 忽略 Range，按 200 全量返回：代理须自行裁出请求区间
				w.Header().Set("Content-Type", "video/mp4")
				w.WriteHeader(http.StatusOK)
				_, _ = w.Write(normalMP4)
			},
			request: func(address string) (*http.Response, []byte) {
				resp, err := http.Get(address)
				if err != nil {
					t.Fatal(err)
				}
				body, _ := io.ReadAll(resp.Body)
				resp.Body.Close()
				return resp, body
			},
			wantStatus: http.StatusOK,
			verify: func(t *testing.T, body []byte) {
				if !bytes.HasSuffix(body, plainMDAT) {
					t.Fatalf("200 upstream: decrypted mdat suffix mismatch (body=%d plain=%d)", len(body), len(plainMDAT))
				}
			},
		},
		{
			name:    "upstream_200_short_body",
			cencKey: key,
			fixture: normalMP4,
			mdatHandle: func(t *testing.T, w http.ResponseWriter, r *http.Request) {
				w.Header().Set("Content-Type", "video/mp4")
				w.WriteHeader(http.StatusOK)
				_, _ = w.Write(normalMP4[:50]) // 短于 mdat 请求区间终点
			},
			request: func(address string) (*http.Response, []byte) {
				resp, err := http.Get(address)
				if err != nil {
					t.Fatal(err)
				}
				body, _ := io.ReadAll(resp.Body)
				resp.Body.Close()
				return resp, body
			},
			wantStatus: http.StatusBadGateway,
			wantReason: "mdat_short_body",
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if isMdatFetch(r) {
					tc.mdatHandle(t, w, r)
					return
				}
				serveFixture(w, r, tc.fixture)
			}))
			defer upstream.Close()

			engine, err := newNativeEngine(t.TempDir(), "")
			if err != nil {
				t.Fatal(err)
			}
			stream, err := newNativeStreamServer(engine.downloader)
			if err != nil {
				t.Fatal(err)
			}
			defer stream.server.Close()

			address, token, cencProxied := stream.nativeOpen(providerMedia{URL: upstream.URL + "/video.mp4", CENCKey: tc.cencKey})
			defer stream.nativeRelease(token)
			if !cencProxied {
				t.Fatal("expected CENC proxy decryption to be active")
			}

			if tc.name == "invalid_asset_address_rejected" {
				// 白盒注入：会话内 asset 地址被篡改为非法 URL，透传探测的请求构造
				// 必须返回 502（而非 panic），且不进入 CENC 解密分支。
				u, perr := url.Parse(address)
				if perr != nil {
					t.Fatal(perr)
				}
				parts := strings.Split(strings.Trim(u.Path, "/"), "/")
				stream.mu.Lock()
				sess := stream.sessions[parts[0]]
				stream.mu.Unlock()
				sess.mu.Lock()
				asset := sess.assets[parts[1]]
				asset.address = "://missing-scheme"
				sess.assets[parts[1]] = asset
				sess.mu.Unlock()
			}

			var resp *http.Response
			var body []byte
			if tc.request != nil {
				resp, body = tc.request(address)
			} else {
				resp2, gerr := http.Get(address)
				if gerr != nil {
					t.Fatal(gerr)
				}
				body, _ = io.ReadAll(resp2.Body)
				resp2.Body.Close()
				resp = resp2
			}
			if resp.StatusCode != tc.wantStatus {
				t.Fatalf("status=%d want %d (body=%d bytes)", resp.StatusCode, tc.wantStatus, len(body))
			}
			if tc.wantReason != "" {
				_, text := streamDiagnosticEvents(t, stream)
				if !strings.Contains(text, "stream.cenc_decrypt_failed") || !strings.Contains(text, tc.wantReason) {
					t.Fatalf("missing cenc_decrypt_failed/%s diagnostic: %q", tc.wantReason, text)
				}
			}
			if tc.verify != nil {
				tc.verify(t, body)
			}
		})
	}
}

// TestParseContentRangeSpan 覆盖 Content-Range 区间解析的全部分支。
func TestParseContentRangeSpan(t *testing.T) {
	cases := []struct {
		name   string
		cr     string
		start  int64
		end    int64
		wantOK bool
	}{
		{name: "normal", cr: "bytes 0-4161613/4161614", start: 0, end: 4161613, wantOK: true},
		{name: "offset", cr: "bytes 100-199/1000", start: 100, end: 199, wantOK: true},
		{name: "empty", cr: "", wantOK: false},
		{name: "wrong_unit", cr: "items 0-9/10", wantOK: false},
		{name: "no_dash", cr: "bytes abc/10", wantOK: false},
		{name: "bad_start", cr: "bytes x-9/10", wantOK: false},
		{name: "bad_end", cr: "bytes 0-x/10", wantOK: false},
		{name: "end_before_start", cr: "bytes 9-3/10", wantOK: false},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			s, e, ok := parseContentRangeSpan(tc.cr)
			if ok != tc.wantOK {
				t.Fatalf("ok=%v want %v (cr=%q)", ok, tc.wantOK, tc.cr)
			}
			if ok && (s != tc.start || e != tc.end) {
				t.Fatalf("span=%d-%d want %d-%d (cr=%q)", s, e, tc.start, tc.end, tc.cr)
			}
		})
	}
}

// TestNativeCENCHeadFetchRobustness 验证 prepare 头部拉取的完整性校验、有限重试与明确归因：
// 传输中途断连/短体重试后成功；持续失败/非 2xx 必须回退且诊断 reason 可区分。
func TestNativeCENCHeadFetchRobustness(t *testing.T) {
	key := []byte("0123456789abcdef")
	mp4, _ := makeMinimalMP4(t, [][]byte{
		bytes.Repeat([]byte{0xAA}, 64),
		bytes.Repeat([]byte{0xBB}, 128),
	}, key)
	full := len(mp4)

	// writeRaw 劫持连接写裸 HTTP 响应，可精确控制 Content-Length/Content-Range/body 截断。
	writeRaw := func(t *testing.T, w http.ResponseWriter, statusLine, headers, body []byte) {
		t.Helper()
		hj, ok := w.(http.Hijacker)
		if !ok {
			t.Fatal("ResponseWriter does not support hijacking")
		}
		conn, _, err := hj.Hijack()
		if err != nil {
			t.Fatal(err)
		}
		defer conn.Close()
		_, _ = conn.Write(statusLine)
		_, _ = conn.Write(headers)
		_, _ = conn.Write([]byte("\r\n"))
		_, _ = conn.Write(body)
	}
	serveFull := func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "video/mp4")
		http.ServeContent(w, r, "video.mp4", time.Time{}, bytes.NewReader(mp4))
	}

	cases := []struct {
		name        string
		handle      func(t *testing.T, w http.ResponseWriter, r *http.Request, attempt int)
		urlOverride string // 非空时用该地址替代上游 URL（如构造非法地址）
		wantProxy   bool
		wantReason  string
	}{
		{
			name: "truncated_body_retried_until_complete",
			handle: func(t *testing.T, w http.ResponseWriter, r *http.Request, attempt int) {
				if attempt < 2 {
					writeRaw(t, w,
						[]byte("HTTP/1.1 206 Partial Content\r\n"),
						[]byte(fmt.Sprintf("Content-Type: video/mp4\r\nContent-Length: %d\r\nContent-Range: bytes 0-%d/%d\r\n", full, full-1, full)),
						mp4[:full/2])
					return
				}
				serveFull(w, r)
			},
			wantProxy: true,
		},
		{
			name: "transport_error_retried_until_complete",
			handle: func(t *testing.T, w http.ResponseWriter, r *http.Request, attempt int) {
				if attempt == 0 {
					hj, ok := w.(http.Hijacker)
					if !ok {
						t.Fatal("hijack unsupported")
					}
					conn, _, _ := hj.Hijack()
					_ = conn.Close()
					return
				}
				serveFull(w, r)
			},
			wantProxy: true,
		},
		{
			name: "content_range_span_accepted_without_content_length",
			handle: func(t *testing.T, w http.ResponseWriter, r *http.Request, attempt int) {
				// 无 Content-Length、以连接关闭定界，长度由 Content-Range 跨度校验
				writeRaw(t, w,
					[]byte("HTTP/1.1 206 Partial Content\r\n"),
					[]byte(fmt.Sprintf("Content-Type: video/mp4\r\nContent-Range: bytes 0-%d/%d\r\n", full-1, full)),
					mp4)
			},
			wantProxy: true,
		},
		{
			name: "always_truncated_read_error_falls_back",
			handle: func(t *testing.T, w http.ResponseWriter, r *http.Request, attempt int) {
				writeRaw(t, w,
					[]byte("HTTP/1.1 206 Partial Content\r\n"),
					[]byte(fmt.Sprintf("Content-Type: video/mp4\r\nContent-Length: %d\r\nContent-Range: bytes 0-%d/%d\r\n", full, full-1, full)),
					mp4[:full/2])
			},
			wantProxy:  false,
			wantReason: "head_read",
		},
		{
			name: "short_body_with_close_delimiting_falls_back",
			handle: func(t *testing.T, w http.ResponseWriter, r *http.Request, attempt int) {
				// 无 Content-Length：客户端读到 EOF 无读错误，但 Content-Range 声明更短 → head_short_body
				writeRaw(t, w,
					[]byte("HTTP/1.1 206 Partial Content\r\n"),
					[]byte(fmt.Sprintf("Content-Type: video/mp4\r\nContent-Range: bytes 0-%d/%d\r\n", full-1, full)),
					mp4[:full/2])
			},
			wantProxy:  false,
			wantReason: "head_short_body",
		},
		{
			name: "upstream_403_falls_back_with_status_reason",
			handle: func(t *testing.T, w http.ResponseWriter, r *http.Request, attempt int) {
				http.Error(w, "forbidden", http.StatusForbidden)
			},
			wantProxy:  false,
			wantReason: "head_status=403",
		},
		{
			name: "status_200_without_content_range_uses_content_length",
			handle: func(t *testing.T, w http.ResponseWriter, r *http.Request, attempt int) {
				// 上游忽略 Range：200 全量、无 Content-Range，总大小须回退用 Content-Length
				writeRaw(t, w,
					[]byte("HTTP/1.1 200 OK\r\n"),
					[]byte(fmt.Sprintf("Content-Type: video/mp4\r\nContent-Length: %d\r\n", full)),
					mp4)
			},
			wantProxy: true,
		},
		{
			name: "mdat_beyond_head_falls_back",
			handle: func(t *testing.T, w http.ResponseWriter, r *http.Request, attempt int) {
				// 完整读到的头部只含 ftyp+moov，mdat 在声明体之后：不可支持的变体
				mb, ok := findBox(mp4, "mdat")
				if !ok {
					t.Fatal("mdat missing in fixture")
				}
				head := mp4[:mb.offset]
				writeRaw(t, w,
					[]byte("HTTP/1.1 200 OK\r\n"),
					[]byte(fmt.Sprintf("Content-Type: video/mp4\r\nContent-Length: %d\r\n", len(head))),
					head)
			},
			wantProxy:  false,
			wantReason: "moov_or_mdat_out_of_head",
		},
		{
			name:        "invalid_media_url_falls_back_new_request",
			handle:      func(t *testing.T, w http.ResponseWriter, r *http.Request, attempt int) {},
			urlOverride: "://missing-scheme",
			wantProxy:   false,
			wantReason:  "new_request",
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			var attempts atomic.Int64
			upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				tc.handle(t, w, r, int(attempts.Add(1)-1))
			}))
			defer upstream.Close()

			engine, err := newNativeEngine(t.TempDir(), "")
			if err != nil {
				t.Fatal(err)
			}
			stream, err := newNativeStreamServer(engine.downloader)
			if err != nil {
				t.Fatal(err)
			}
			defer stream.server.Close()

			mediaURL := upstream.URL + "/video.mp4"
			if tc.urlOverride != "" {
				mediaURL = tc.urlOverride
			}
			_, token, cencProxied := stream.nativeOpen(providerMedia{URL: mediaURL, CENCKey: key})
			defer stream.nativeRelease(token)
			if cencProxied != tc.wantProxy {
				t.Fatalf("cencProxied=%v want %v (attempts=%d)", cencProxied, tc.wantProxy, attempts.Load())
			}
			if !tc.wantProxy {
				_, text := streamDiagnosticEvents(t, stream)
				if !strings.Contains(text, "stream.cenc_fallback") || !strings.Contains(text, tc.wantReason) {
					t.Fatalf("missing cenc_fallback/%s diagnostic: %q", tc.wantReason, text)
				}
			}
		})
	}
}

// cencMdatFailureFixture 构造 prepare 阶段可成功解析的 CENC MP4。
func cencMdatFailureFixture(t *testing.T) []byte {
	t.Helper()
	key := []byte("0123456789abcdef")
	samples := [][]byte{
		bytes.Repeat([]byte{0xAA}, 64),
		bytes.Repeat([]byte{0xBB}, 128),
	}
	mp4, _ := makeMinimalMP4(t, samples, key)
	return mp4
}

// cencFixtureNode 仅供测试使用的可变 MP4 box 树节点。
type cencFixtureNode struct {
	typ  string
	hdr  int
	pre  []byte // header 之后、子 box 之前的固定字节（leaf 时为整个 payload）
	kids []*cencFixtureNode
}

func (n *cencFixtureNode) serialize() []byte {
	var payload []byte
	payload = append(payload, n.pre...)
	for _, kid := range n.kids {
		payload = append(payload, kid.serialize()...)
	}
	return rebuildBox(n.hdr, n.typ, payload)
}

// cencPureContainers 无子 box 前导固定字段的容器 box。
var cencPureContainers = map[string]bool{
	"moov": true, "trak": true, "mdia": true, "minf": true, "stbl": true,
	"edts": true, "mvex": true, "udta": true, "dinf": true, "sinf": true, "schi": true,
}

// cencAudioEntries 与 cencVideoEntries 记录 sample entry 的固定字段长度（box header 之后）。
var cencAudioEntries = map[string]bool{"mp4a": true, "enca": true, "samr": true, "sawb": true, "ac-3": true, "ec-3": true}
var cencVideoEntries = map[string]bool{"avc1": true, "avc3": true, "encv": true, "hvc1": true, "hev1": true, "mp4v": true}

func parseCencFixtureTree(buf []byte, start int64) (*cencFixtureNode, error) {
	box, err := parseBoxAt(buf, start)
	if err != nil {
		return nil, err
	}
	payload := boxPayload(buf, box)
	node := &cencFixtureNode{typ: box.typ, hdr: box.hdr, pre: payload}
	childBase := 0
	switch {
	case cencPureContainers[box.typ]:
		childBase = 0
	case box.typ == "stsd":
		childBase = 8
	case cencAudioEntries[box.typ]:
		childBase = 28
	case cencVideoEntries[box.typ]:
		childBase = 78
	default:
		return node, nil // leaf
	}
	node.pre = payload[:childBase]
	for pos := int64(childBase); pos+8 <= int64(len(payload)); {
		kid, err := parseCencFixtureTree(payload, pos)
		if err != nil {
			return nil, fmt.Errorf("parse child of %s: %w", box.typ, err)
		}
		node.kids = append(node.kids, kid)
		pos += int64(len(kid.serialize()))
	}
	return node, nil
}

// findFixtureNodes 深度优先收集指定类型的节点。
func findFixtureNodes(n *cencFixtureNode, typ string) []*cencFixtureNode {
	var out []*cencFixtureNode
	if n.typ == typ {
		out = append(out, n)
	}
	for _, kid := range n.kids {
		out = append(out, findFixtureNodes(kid, typ)...)
	}
	return out
}

// encryptFullSampleCENC 把 FFmpeg 产出的明文 MP4 转成 full-sample CENC-AES-CTR 文件：
// stsd 中的 avc1/mp4a 包装为 encv/enca 并注入 sinf；每个 stbl 追加 senc（8 字节 IV）；
// mdat 中每个 sample 整体 CTR 加密。返回加密文件与明文 mdat payload。
func encryptFullSampleCENC(t *testing.T, plain []byte, key, kid []byte) (encrypted, plainMDAT []byte) {
	t.Helper()
	// 顶层切分（ftyp/moov/free/mdat）
	var ftyp, oldMoov, between, mdatBoxBytes []byte
	mdatOff := int64(-1)
	for pos := int64(0); pos+8 <= int64(len(plain)); {
		box, err := parseBoxAt(plain, pos)
		if err != nil {
			t.Fatalf("top-level box parse at %d: %v", pos, err)
		}
		body := plain[pos : pos+box.size]
		switch box.typ {
		case "ftyp":
			ftyp = body
		case "moov":
			oldMoov = body
		case "mdat":
			mdatOff = pos
			mdatBoxBytes = body
			between = plain[len(ftyp)+len(oldMoov) : pos]
		}
		pos += box.size
	}
	if mdatOff < 0 || len(oldMoov) == 0 {
		t.Fatal("plain MP4 must contain ftyp+moov+mdat")
	}
	plainMDAT = mdatBoxBytes[8:]

	root, err := parseCencFixtureTree(oldMoov, 0)
	if err != nil {
		t.Fatal(err)
	}
	moovNode := root
	if moovNode.typ != "moov" {
		t.Fatalf("expected moov root, got %q", moovNode.typ)
	}

	// 收集每个 trak 的 sample 明文区间（相对 mdat payload），并加密到 mdat 副本
	encMDAT := append([]byte(nil), plainMDAT...)
	for ti, trak := range findFixtureNodes(moovNode, "trak") {
		stbls := findFixtureNodes(trak, "stbl")
		if len(stbls) != 1 {
			t.Fatalf("trak %d has %d stbl boxes", ti, len(stbls))
		}
		stbl := stbls[0]
		// 原始 stbl 字节用于读 stco/stsz/stsc
		var stblBox mp4Box
		if boxes := findAllBoxes(oldMoov, "stbl"); len(boxes) > ti {
			stblBox = boxes[ti]
		} else {
			t.Fatalf("orig stbl %d not found", ti)
		}
		chunkOffsets := readChunkOffsets(t, oldMoov, stblBox)
		sizes := readSampleSizes(t, oldMoov, stblBox)
		sampleAbs, err := expandSampleOffsets(oldMoov, stblBox, chunkOffsets, sizes)
		if err != nil {
			t.Fatal(err)
		}
		if len(sampleAbs) != len(sizes) {
			t.Fatalf("trak %d expanded %d offsets for %d sizes", ti, len(sampleAbs), len(sizes))
		}
		ivs := make([][]byte, len(sizes))
		for si, abs := range sampleAbs {
			rel := abs - mdatOff - 8
			if rel < 0 || rel+sizes[si] > int64(len(encMDAT)) {
				t.Fatalf("trak %d sample %d out of mdat: rel=%d size=%d mdat=%d", ti, si, rel, sizes[si], len(encMDAT))
			}
			iv := make([]byte, 8)
			binary.BigEndian.PutUint32(iv[0:4], uint32(ti+1))
			binary.BigEndian.PutUint32(iv[4:8], uint32(si+1))
			ivs[si] = iv
			iv16 := make([]byte, 16)
			copy(iv16[:8], iv) // CENC：8 字节 IV 位于 128 位计数器高 64 位
			block, _ := aes.NewCipher(key)
			cipher.NewCTR(block, iv16).XORKeyStream(encMDAT[rel:rel+sizes[si]], encMDAT[rel:rel+sizes[si]])
		}

		// 包装 sample entry：avc1→encv / mp4a→enca，并在 btrt 前插入 sinf
		stsd := findFixtureNodes(stbl, "stsd")
		if len(stsd) != 1 {
			t.Fatalf("trak %d has %d stsd", ti, len(stsd))
		}
		for _, entry := range stsd[0].kids {
			original := entry.typ
			var wrapped string
			switch {
			case cencVideoEntries[original]:
				wrapped = "encv"
			case cencAudioEntries[original]:
				wrapped = "enca"
			default:
				t.Fatalf("unsupported sample entry %q in fixture", original)
			}
			entry.typ = wrapped
			sinf := buildSinfFixtureNode(original, kid)
			insertAt := len(entry.kids)
			for i, kidNode := range entry.kids {
				if kidNode.typ == "btrt" {
					insertAt = i
					break
				}
			}
			entry.kids = append(entry.kids, nil)
			copy(entry.kids[insertAt+1:], entry.kids[insertAt:])
			entry.kids[insertAt] = sinf
		}

		// 追加 senc（version=0, flags=0，每 sample 8 字节 IV）
		payload := make([]byte, 8+len(ivs)*8)
		binary.BigEndian.PutUint32(payload[4:8], uint32(len(ivs)))
		for i, iv := range ivs {
			copy(payload[8+i*8:16+i*8], iv)
		}
		stbl.kids = append(stbl.kids, &cencFixtureNode{typ: "senc", hdr: 8, pre: payload})
	}

	newMoov := moovNode.serialize()
	delta := int64(len(newMoov) - len(oldMoov))
	// moov 大小变化后，修正所有 stco/co64 的绝对偏移
	newMoov, err = adjustStcoOffsets(newMoov, delta)
	if err != nil {
		t.Fatal(err)
	}
	newMdatBox := make([]byte, 8)
	binary.BigEndian.PutUint32(newMdatBox[0:4], uint32(8+len(encMDAT)))
	copy(newMdatBox[4:8], []byte("mdat"))
	encrypted = append(append(append(append([]byte(nil), ftyp...), newMoov...), between...), newMdatBox...)
	encrypted = append(encrypted, encMDAT...)
	return encrypted, plainMDAT
}

func buildSinfFixtureNode(original string, kid []byte) *cencFixtureNode {
	frma := &cencFixtureNode{typ: "frma", hdr: 8, pre: []byte(original)}
	schmPayload := make([]byte, 12)
	copy(schmPayload[4:8], []byte("cenc"))
	binary.BigEndian.PutUint32(schmPayload[8:12], 0x00010000)
	schm := &cencFixtureNode{typ: "schm", hdr: 8, pre: schmPayload}
	tencPayload := make([]byte, 24)
	tencPayload[5] = 1
	tencPayload[6] = 8
	copy(tencPayload[8:24], kid)
	tenc := &cencFixtureNode{typ: "tenc", hdr: 8, pre: tencPayload}
	schi := &cencFixtureNode{typ: "schi", hdr: 8, kids: []*cencFixtureNode{tenc}}
	return &cencFixtureNode{typ: "sinf", hdr: 8, kids: []*cencFixtureNode{frma, schm, schi}}
}

func readChunkOffsets(t *testing.T, buf []byte, stbl mp4Box) []int64 {
	t.Helper()
	var offsets []int64
	if stco, ok := findChild(buf, stbl, "stco"); ok {
		p := boxPayload(buf, stco)
		count := binary.BigEndian.Uint32(p[4:8])
		for i := 0; i < int(count); i++ {
			offsets = append(offsets, int64(binary.BigEndian.Uint32(p[8+i*4:12+i*4])))
		}
	} else if co64, ok := findChild(buf, stbl, "co64"); ok {
		p := boxPayload(buf, co64)
		count := binary.BigEndian.Uint32(p[4:8])
		for i := 0; i < int(count); i++ {
			offsets = append(offsets, int64(binary.BigEndian.Uint64(p[8+i*8:16+i*8])))
		}
	} else {
		t.Fatal("stco/co64 not found")
	}
	return offsets
}

func readSampleSizes(t *testing.T, buf []byte, stbl mp4Box) []int64 {
	t.Helper()
	stsz, ok := findChild(buf, stbl, "stsz")
	if !ok {
		t.Fatal("stsz not found")
	}
	p := boxPayload(buf, stsz)
	sampleSize := binary.BigEndian.Uint32(p[4:8])
	count := binary.BigEndian.Uint32(p[8:12])
	sizes := make([]int64, count)
	if sampleSize != 0 {
		for i := range sizes {
			sizes[i] = int64(sampleSize)
		}
	} else {
		for i := range sizes {
			sizes[i] = int64(binary.BigEndian.Uint32(p[12+i*4 : 16+i*4]))
		}
	}
	return sizes
}

// findAllBoxes 递归收集指定类型的全部 box（保持出现顺序）。
func findAllBoxes(buf []byte, typ string) []mp4Box {
	var out []mp4Box
	var walk func(b mp4Box, container bool)
	walk = func(b mp4Box, container bool) {
		if !container {
			if b.typ == typ {
				out = append(out, b)
			}
			return
		}
		children, err := childBoxes(buf, b)
		if err != nil {
			return
		}
		for _, c := range children {
			if c.typ == typ {
				out = append(out, c)
			}
			if c.typ == "moov" || c.typ == "trak" || c.typ == "mdia" || c.typ == "minf" || c.typ == "stbl" {
				walk(c, true)
			}
		}
	}
	top, err := parseBoxAt(buf, 0)
	if err != nil {
		return nil
	}
	walk(top, true)
	return out
}

// makePlainMP4NoSenc 构造一个不含 senc 的最小 MP4（stbl 只有 stco+stsz）
func makePlainMP4NoSenc(t *testing.T, samples [][]byte) []byte {
	t.Helper()
	var mdat bytes.Buffer
	for _, s := range samples {
		mdat.Write(s)
	}
	mdatBytes := mdat.Bytes()

	stcoPayload := make([]byte, 8+len(samples)*4)
	stcoBox := makeBox("stco", stcoPayload)
	stszPayload := make([]byte, 12+len(samples)*4)
	binary.BigEndian.PutUint32(stszPayload[8:12], uint32(len(samples)))
	for i, s := range samples {
		binary.BigEndian.PutUint32(stszPayload[12+i*4:16+i*4], uint32(len(s)))
	}
	stszBox := makeBox("stsz", stszPayload)
	stblBox := makeBox("stbl", append(stcoBox, stszBox...))

	vmhd := makeBox("vmhd", []byte{0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0})
	dinf := makeBox("dinf", makeBox("dref", []byte{0, 0, 0, 0, 0, 0, 0, 1}))
	minfBox := makeBox("minf", append(append(vmhd, dinf...), stblBox...))
	mdhd := makeBox("mdhd", make([]byte, 24))
	hdlr := makeBox("hdlr", append([]byte{0, 0, 0, 0}, append([]byte("vide"), make([]byte, 12)...)...))
	mdiaBox := makeBox("mdia", append(append(mdhd, hdlr...), minfBox...))
	tkhd := makeBox("tkhd", make([]byte, 84))
	trakBox := makeBox("trak", append(tkhd, mdiaBox...))
	mvhd := makeBox("mvhd", make([]byte, 108))
	moovBox := makeBox("moov", append(mvhd, trakBox...))
	ftyp := makeBox("ftyp", []byte("isom\x00\x00\x02\x00isom"))
	mdatBox := makeBox("mdat", mdatBytes)

	full := append(append(ftyp, moovBox...), mdatBox...)
	mdatOffset := int64(len(ftyp) + len(moovBox))
	stcoAbs := findBoxOffset(full, "stco")
	running := mdatOffset + 8
	for i := range samples {
		base := stcoAbs + int64(8+i*4)
		binary.BigEndian.PutUint32(full[base:base+4], uint32(running))
		running += int64(len(samples[i]))
	}
	return full
}

// newCENCFixtureServer 起一个返回最小 CENC MP4 的上游测试服务器。
func newCENCFixtureServer(t *testing.T, key []byte, samples [][]byte) *httptest.Server {
	t.Helper()
	mp4, _ := makeMinimalMP4(t, samples, key)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "video/mp4")
		http.ServeContent(w, r, "video.mp4", time.Time{}, bytes.NewReader(mp4))
	}))
	t.Cleanup(server.Close)
	return server
}

// openCENCProxyTestSession 打开一个走代理解密的播放会话。
func openCENCProxyTestSession(t *testing.T, upstream *httptest.Server, key []byte) (*nativeStreamServer, string, string) {
	t.Helper()
	engine, err := newNativeEngine(t.TempDir(), "")
	if err != nil {
		t.Fatal(err)
	}
	stream, err := newNativeStreamServer(engine.downloader)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = stream.server.Close() })
	address, token, cencProxied := stream.nativeOpen(providerMedia{URL: upstream.URL + "/video.mp4", CENCKey: key})
	if !cencProxied {
		t.Fatal("expected CENC proxy decryption to be active")
	}
	return stream, address, token
}

// TestCENCSessionSummaryWaitsForInFlightServe 回归 Issue 1：session_end 汇总必须等待
// 在途请求把解密计数落账后再读取，不能在最后一笔 decrypt 之前打印。
func TestCENCSessionSummaryWaitsForInFlightServe(t *testing.T) {
	key := []byte("0123456789abcdef")
	upstream := newCENCFixtureServer(t, key, [][]byte{bytes.Repeat([]byte{0xAA}, 64)})
	stream, _, token := openCENCProxyTestSession(t, upstream, key)
	session := stream.sessions[token]

	// 模拟在途请求：解密已完成但计数尚未提交。
	session.serveWG.Add(1)
	go func() {
		time.Sleep(120 * time.Millisecond)
		session.cencServes.Add(1)
		session.cencSamples.Add(3)
		session.cencBytes.Add(224)
		session.serveWG.Done()
	}()

	start := time.Now()
	serves, samples, decrypted, complete := session.cencSummary(2 * time.Second)
	elapsed := time.Since(start)
	if !complete {
		t.Fatal("summary should complete once the in-flight serve settles")
	}
	if elapsed < 60*time.Millisecond {
		t.Fatalf("summary returned before in-flight counters were committed after %s", elapsed)
	}
	if serves != 1 || samples != 3 || decrypted != 224 {
		t.Fatalf("summary=(%d,%d,%d), want (1,3,224)", serves, samples, decrypted)
	}
	stream.nativeRelease(token)
}

// TestCENCSessionSummarySnapshotWhenInFlightStalls 超过等待窗口仍有在途请求时，
// 汇总返回 teardown 时刻快照并显式标注，不无限等待平台释放。
func TestCENCSessionSummarySnapshotWhenInFlightStalls(t *testing.T) {
	key := []byte("0123456789abcdef")
	upstream := newCENCFixtureServer(t, key, [][]byte{bytes.Repeat([]byte{0xAA}, 64)})
	stream, _, token := openCENCProxyTestSession(t, upstream, key)
	session := stream.sessions[token]

	session.serveWG.Add(1) // 在途请求在等待窗口内不落账
	serves, samples, decrypted, complete := session.cencSummary(30 * time.Millisecond)
	if complete {
		t.Fatal("summary should report incomplete snapshot while a serve is in flight")
	}
	if serves != 0 || samples != 0 || decrypted != 0 {
		t.Fatalf("snapshot=(%d,%d,%d), want zeros", serves, samples, decrypted)
	}
	// emitCENCSessionEnd 在快照分支也应正常返回（host 上日志为空操作）。
	session.emitCENCSessionEnd(30 * time.Millisecond)
	session.serveWG.Done()
	stream.nativeRelease(token)
}

// TestNativeReleaseDoesNotBlockOnInFlightServe 释放会话不能同步等待在途 HTTP 请求
// （平台线程不可阻塞）；汇总在锁外异步等待请求落账。
func TestNativeReleaseDoesNotBlockOnInFlightServe(t *testing.T) {
	key := []byte("0123456789abcdef")
	sampleBytes := [][]byte{bytes.Repeat([]byte{0xAA}, 64), bytes.Repeat([]byte{0xBB}, 128)}
	mp4, _ := makeMinimalMP4(t, sampleBytes, key)

	var requests atomic.Int32
	blockingStarted := make(chan struct{})
	var blockOnce sync.Once
	proceed := make(chan struct{})
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		// 第一次请求为 prepare 头部拉取，正常返回；第二次起为 mdat 拉取，阻塞到放行。
		if requests.Add(1) >= 2 {
			blockOnce.Do(func() { close(blockingStarted) })
			<-proceed
			return // 空 200：代理判定 mdat_short_body 返回 502
		}
		w.Header().Set("Content-Type", "video/mp4")
		http.ServeContent(w, r, "video.mp4", time.Time{}, bytes.NewReader(mp4))
	}))
	defer upstream.Close()

	stream, address, token := openCENCProxyTestSession(t, upstream, key)

	clientDone := make(chan struct{})
	go func() {
		defer close(clientDone)
		resp, err := http.Get(address)
		if err == nil {
			_, _ = io.Copy(io.Discard, resp.Body)
			resp.Body.Close()
		}
	}()
	select {
	case <-blockingStarted:
	case <-time.After(2 * time.Second):
		t.Fatal("mdat request never reached upstream")
	}

	start := time.Now()
	stream.nativeRelease(token)
	if elapsed := time.Since(start); elapsed > time.Second {
		t.Fatalf("nativeRelease blocked %s on in-flight serve", elapsed)
	}
	if stream.sessions[token] != nil {
		t.Fatal("session not removed after release")
	}

	close(proceed)
	select {
	case <-clientDone:
	case <-time.After(2 * time.Second):
		t.Fatal("in-flight client request did not finish after release")
	}
	// clientDone 后 serveWG.Done 已执行，异步 session_end 汇总随即落账。
	time.Sleep(100 * time.Millisecond)
}
