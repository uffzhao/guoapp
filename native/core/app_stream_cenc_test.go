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
	"os"
	"os/exec"
	"path/filepath"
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
