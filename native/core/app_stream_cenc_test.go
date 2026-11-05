package core

import (
	"bytes"
	"encoding/binary"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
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
