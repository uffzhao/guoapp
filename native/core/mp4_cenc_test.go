package core

import (
	"bytes"
	"crypto/aes"
	"crypto/cipher"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"testing"
)

// makeMinimalMP4 构造一个最小的 CENC MP4：ftyp + moov(trak→mdia→minf→stbl{stco,stsz,senc}) + mdat
// samples 为明文 sample 列表，key 为 16 字节密钥，返回加密后的完整 MP4 与明文 mdat
func makeMinimalMP4(t *testing.T, samples [][]byte, key []byte) (mp4, plainMDAT []byte) {
	t.Helper()
	// 加密每个 sample，记录 iv
	ivs := make([][]byte, len(samples))
	encSamples := make([][]byte, len(samples))
	for i, s := range samples {
		iv := make([]byte, 8)
		iv[0] = byte(i + 1)
		ivs[i] = iv
		iv16 := make([]byte, 16)
		copy(iv16[:8], iv) // CENC：8 字节 IV 位于 128 位计数器高 64 位
		block, _ := aes.NewCipher(key)
		enc := make([]byte, len(s))
		cipher.NewCTR(block, iv16).XORKeyStream(enc, s)
		encSamples[i] = enc
	}

	// 构建 mdat
	var mdat bytes.Buffer
	for _, s := range encSamples {
		mdat.Write(s)
	}
	mdatBytes := mdat.Bytes()

	// 计算 sample 偏移（mdat 在文件中的绝对偏移，待 moov 大小确定后回填）
	// 先构建 stbl 各 box
	// stco
	stcoPayload := make([]byte, 8+len(samples)*4)
	binary.BigEndian.PutUint32(stcoPayload[0:4], 0) // version+flags
	binary.BigEndian.PutUint32(stcoPayload[4:8], uint32(len(samples)))
	// 偏移先占位，后面填
	stcoBox := makeBox("stco", stcoPayload)

	// stsz
	stszPayload := make([]byte, 12+len(samples)*4)
	binary.BigEndian.PutUint32(stszPayload[0:4], 0) // version+flags
	binary.BigEndian.PutUint32(stszPayload[4:8], 0) // sample_size=0 (variable)
	binary.BigEndian.PutUint32(stszPayload[8:12], uint32(len(samples)))
	for i, s := range samples {
		binary.BigEndian.PutUint32(stszPayload[12+i*4:16+i*4], uint32(len(s)))
	}
	stszBox := makeBox("stsz", stszPayload)

	// senc
	sencPayload := make([]byte, 8+len(samples)*8)
	binary.BigEndian.PutUint32(sencPayload[0:4], 0) // version=0, flags=0
	binary.BigEndian.PutUint32(sencPayload[4:8], uint32(len(samples)))
	for i, iv := range ivs {
		copy(sencPayload[8+i*8:16+i*8], iv)
	}
	sencBox := makeBox("senc", sencPayload)

	// stbl = stco + stsz + senc
	stblPayload := append(append(stcoBox, stszBox...), sencBox...)
	stblBox := makeBox("stbl", stblPayload)

	// minf = vmhd + dinf + stbl
	vmhd := makeBox("vmhd", []byte{0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0})
	dinf := makeBox("dinf", makeBox("dref", []byte{0, 0, 0, 0, 0, 0, 0, 1}))
	minfPayload := append(append(vmhd, dinf...), stblBox...)
	minfBox := makeBox("minf", minfPayload)

	// mdia = mdhd + hdlr + minf
	mdhd := makeBox("mdhd", make([]byte, 24))
	hdlrData := []byte{0, 0, 0, 0}
	hdlrData = append(hdlrData, []byte("vide")...)
	hdlrData = append(hdlrData, make([]byte, 12)...)
	hdlr := makeBox("hdlr", hdlrData)
	mdiaPayload := append(append(mdhd, hdlr...), minfBox...)
	mdiaBox := makeBox("mdia", mdiaPayload)

	// trak = tkhd + mdia
	tkhd := makeBox("tkhd", make([]byte, 84))
	trakPayload := append(tkhd, mdiaBox...)
	trakBox := makeBox("trak", trakPayload)

	// mvhd
	mvhd := makeBox("mvhd", make([]byte, 108))

	// moov = mvhd + trak
	moovPayload := append(mvhd, trakBox...)
	moovBox := makeBox("moov", moovPayload)

	// ftyp
	ftyp := makeBox("ftyp", []byte("isom\x00\x00\x02\x00isom"))

	// mdat
	mdatBox := makeBox("mdat", mdatBytes)

	// 组装
	fullMP4 := append(append(ftyp, moovBox...), mdatBox...)
	// mdat 绝对偏移 = len(ftyp) + len(moovBox)
	mdatOffset := int64(len(ftyp) + len(moovBox))

	// 回填 stco 偏移（sample 数据从 mdat box header 之后开始，故 +8）
	stcoAbs := findBoxOffset(fullMP4, "stco")
	running := mdatOffset + 8
	for i := range samples {
		base := stcoAbs + int64(8+i*4)
		binary.BigEndian.PutUint32(fullMP4[base:base+4], uint32(running))
		running += int64(len(samples[i]))
	}

	// 明文 mdat
	var plain bytes.Buffer
	for _, s := range samples {
		plain.Write(s)
	}
	return fullMP4, plain.Bytes()
}

func makeBox(typ string, payload []byte) []byte {
	size := 8 + len(payload)
	buf := make([]byte, size)
	binary.BigEndian.PutUint32(buf[0:4], uint32(size))
	copy(buf[4:8], []byte(typ))
	copy(buf[8:], payload)
	return buf
}

// findBoxOffset 在 buf 中找第一个指定类型 box 的 payload 起始偏移（不含 header）
func findBoxOffset(buf []byte, typ string) int64 {
	for pos := int64(0); pos+8 <= int64(len(buf)); {
		b, err := parseBoxAt(buf, pos)
		if err != nil {
			return -1
		}
		if b.typ == typ {
			return b.offset + int64(b.hdr)
		}
		// 递归容器
		switch b.typ {
		case "moov", "trak", "mdia", "minf", "stbl":
			if off := findBoxOffset(boxPayload(buf, b), typ); off >= 0 {
				return b.offset + int64(b.hdr) + off
			}
		}
		pos += b.size
	}
	return -1
}

func TestCENCParseAndDecrypt(t *testing.T) {
	key := []byte("0123456789abcdef")
	samples := [][]byte{
		bytes.Repeat([]byte{0xAA}, 64),
		bytes.Repeat([]byte{0xBB}, 128),
		bytes.Repeat([]byte{0xCC}, 32),
	}
	mp4, plainMDAT := makeMinimalMP4(t, samples, key)

	// 找到 moov 起始
	moovStart := findBoxStart(mp4, "moov")
	if moovStart < 0 {
		t.Fatal("moov not found")
	}
	// parseCENCIndex 期望 buf 是 ftyp+moov（到 mdat 前）
	moovBox, _ := parseBoxAt(mp4, moovStart)
	header := mp4[:moovBox.offset+moovBox.size]

	idx, err := parseCENCIndex(header)
	if err != nil {
		t.Fatalf("parseCENCIndex: %v", err)
	}
	idx.key = key

	// 验证 sample 数量
	total := 0
	for _, tr := range idx.tracks {
		total += len(tr.samples)
	}
	if total != len(samples) {
		t.Fatalf("sample count: got %d want %d", total, len(samples))
	}

	// mdat 内容
	mdatStart := findBoxStart(mp4, "mdat")
	mdatBox, _ := parseBoxAt(mp4, mdatStart)
	mdat := boxPayload(mp4, mdatBox)

	// 全量解密
	dec, err := decryptRange(mdat, 0, int64(len(mdat)), idx)
	if err != nil {
		t.Fatalf("decryptRange: %v", err)
	}
	if !bytes.Equal(dec, plainMDAT) {
		t.Fatalf("decrypted mdat mismatch: got %d bytes, want %d bytes", len(dec), len(plainMDAT))
	}

	// 部分区间解密
	decPart, err := decryptRange(mdat, 10, 70, idx)
	if err != nil {
		t.Fatalf("decryptRange partial: %v", err)
	}
	if !bytes.Equal(decPart, plainMDAT[10:70]) {
		t.Fatalf("partial decrypt mismatch")
	}
}

// TestCENCSamplesPerChunk 验证 stsc 多 sample/chunk（AAC 音频典型布局）：
// 4 个 32 字节 sample 打包进 2 个 chunk（每 chunk 2 sample），偏移与 IV 必须按 sample 展开。
func TestCENCSamplesPerChunk(t *testing.T) {
	key := []byte("0123456789abcdef")
	plainSamples := [][]byte{
		bytes.Repeat([]byte{0xA1}, 32),
		bytes.Repeat([]byte{0xA2}, 32),
		bytes.Repeat([]byte{0xA3}, 32),
		bytes.Repeat([]byte{0xA4}, 32),
	}
	ivs := make([][]byte, len(plainSamples))
	var plainMDAT, encMDAT []byte
	for i, s := range plainSamples {
		iv := make([]byte, 8)
		iv[0] = byte(i + 1)
		ivs[i] = iv
		iv16 := make([]byte, 16)
		copy(iv16[:8], iv) // CENC：8 字节 IV 位于 128 位计数器高 64 位
		block, _ := aes.NewCipher(key)
		enc := make([]byte, len(s))
		cipher.NewCTR(block, iv16).XORKeyStream(enc, s)
		plainMDAT = append(plainMDAT, s...)
		encMDAT = append(encMDAT, enc...)
	}

	u32 := func(v uint32) []byte {
		b := make([]byte, 4)
		binary.BigEndian.PutUint32(b, v)
		return b
	}
	stcoPayload := append([]byte{0, 0, 0, 0}, u32(2)...) // 2 chunks, offsets 占位
	stcoPayload = append(stcoPayload, append(u32(0), u32(0)...)...)
	stcoBox := makeBox("stco", stcoPayload)

	stszPayload := append([]byte{0, 0, 0, 0}, append(u32(0), u32(4)...)...)
	for _, s := range plainSamples {
		stszPayload = append(stszPayload, u32(uint32(len(s)))...)
	}
	stszBox := makeBox("stsz", stszPayload)

	// stsc: 1 entry → first_chunk=1（ISO 规定 1-based，即首个 chunk），每 chunk 2 sample
	stscPayload := []byte{0, 0, 0, 0}
	stscPayload = append(stscPayload, u32(1)...)
	stscPayload = append(stscPayload, bytes.Join([][]byte{u32(1), u32(2), u32(1)}, nil)...)
	stscBox := makeBox("stsc", stscPayload)

	sencPayload := append([]byte{0, 0, 0, 0}, u32(4)...)
	for _, iv := range ivs {
		sencPayload = append(sencPayload, iv...)
	}
	sencBox := makeBox("senc", sencPayload)

	stblBox := makeBox("stbl", bytes.Join([][]byte{stcoBox, stszBox, stscBox, sencBox}, nil))
	vmhd := makeBox("vmhd", []byte{0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0})
	dinf := makeBox("dinf", makeBox("dref", []byte{0, 0, 0, 0, 0, 0, 0, 1}))
	minfBox := makeBox("minf", bytes.Join([][]byte{vmhd, dinf, stblBox}, nil))
	mdhd := makeBox("mdhd", make([]byte, 24))
	hdlr := makeBox("hdlr", append([]byte{0, 0, 0, 0}, append([]byte("soun"), make([]byte, 12)...)...))
	mdiaBox := makeBox("mdia", bytes.Join([][]byte{mdhd, hdlr, minfBox}, nil))
	tkhd := makeBox("tkhd", make([]byte, 84))
	trakBox := makeBox("trak", append(tkhd, mdiaBox...))
	moovBox := makeBox("moov", append(makeBox("mvhd", make([]byte, 108)), trakBox...))
	ftyp := makeBox("ftyp", []byte("isom\x00\x00\x02\x00isom"))
	mdatBox := makeBox("mdat", encMDAT)

	full := bytes.Join([][]byte{ftyp, moovBox, mdatBox}, nil)
	mdatOffset := int64(len(ftyp) + len(moovBox))
	// 回填两个 chunk 的绝对偏移
	stcoAbs := findBoxOffset(full, "stco")
	binary.BigEndian.PutUint32(full[stcoAbs+8:], uint32(mdatOffset+8))     // chunk0
	binary.BigEndian.PutUint32(full[stcoAbs+12:], uint32(mdatOffset+8+64)) // chunk1（2×32）

	moovStart := findBoxStart(full, "moov")
	parsedMoov, _ := parseBoxAt(full, moovStart)
	header := full[:parsedMoov.offset+parsedMoov.size]

	idx, err := parseCENCIndex(header)
	if err != nil {
		t.Fatalf("parseCENCIndex: %v", err)
	}
	idx.key = key
	if len(idx.tracks) != 1 || len(idx.tracks[0].samples) != 4 {
		t.Fatalf("want 4 samples in 1 track, got %+v", idx.tracks)
	}
	wantOffsets := []int64{0, 32, 64, 96}
	for i, want := range wantOffsets {
		if got := idx.tracks[0].samples[i].offset; got != want {
			t.Fatalf("sample %d offset=%d want %d", i, got, want)
		}
	}

	dec, err := decryptRange(encMDAT, 0, int64(len(encMDAT)), idx)
	if err != nil {
		t.Fatalf("decryptRange: %v", err)
	}
	if !bytes.Equal(dec, plainMDAT) {
		t.Fatalf("multi-sample-per-chunk decrypt mismatch")
	}
}

func TestCENCStripBoxes(t *testing.T) {
	key := []byte("0123456789abcdef")
	samples := [][]byte{bytes.Repeat([]byte{0xAA}, 64)}
	mp4, _ := makeMinimalMP4(t, samples, key)

	moovStart := findBoxStart(mp4, "moov")
	moovBox, _ := parseBoxAt(mp4, moovStart)
	origMoov := mp4[moovBox.offset : moovBox.offset+moovBox.size]

	stripped, delta, err := stripCENCBoxes(origMoov)
	if err != nil {
		t.Fatalf("stripCENCBoxes: %v", err)
	}
	// 剥离后应不含 senc/saio/saiz/sgpd/sbgp
	for _, typ := range []string{"senc", "saio", "saiz", "sgpd", "sbgp"} {
		if containsBox(stripped, typ) {
			t.Fatalf("stripped moov still contains %s", typ)
		}
	}
	// delta 应为负（moov 变小）
	if delta >= 0 {
		t.Fatalf("delta should be negative, got %d", delta)
	}
	// stco 偏移应被调整
	// 原始 stco 偏移指向 mdat（= ftyp+moov 大小），调整后应指向新位置
}

// makeSinfBox 构造加密 sample entry 内的 sinf box（frma+schm+schi/tenc）。
func makeSinfBox(originalFormat string, kid []byte) []byte {
	frma := makeBox("frma", []byte(originalFormat))
	schmPayload := make([]byte, 12)
	binary.BigEndian.PutUint32(schmPayload[0:4], 0) // version+flags
	copy(schmPayload[4:8], []byte("cenc"))
	binary.BigEndian.PutUint32(schmPayload[8:12], 0x00010000)
	schm := makeBox("schm", schmPayload)
	tencPayload := make([]byte, 24)
	tencPayload[4] = 0           // reserved
	tencPayload[5] = 1           // is_protected
	tencPayload[6] = 8           // per_sample_iv_size
	copy(tencPayload[8:24], kid) // KID
	tenc := makeBox("tenc", tencPayload)
	schi := makeBox("schi", tenc)
	return makeBox("sinf", bytes.Join([][]byte{frma, schm, schi}, nil))
}

// TestCENCStripEncryptedSampleEntries 验证真实 CENC 布局 stsd→enca/encv→sinf：
// 剥离后 sample entry 必须按 frma 改回 mp4a/avc1，sinf 消失，esds/avcC/btrt 等子 box 保留。
func TestCENCStripEncryptedSampleEntries(t *testing.T) {
	kid := bytes.Repeat([]byte{0xAB}, 16)

	// 音频：enca(28 字节固定字段 + esds + sinf + btrt)
	audioEntry := make([]byte, 8)
	copy(audioEntry[4:8], "enca")
	audioEntry = append(audioEntry, make([]byte, 28)...)
	audioEntry = append(audioEntry, makeBox("esds", bytes.Repeat([]byte{0xE5}, 40))...)
	audioEntry = append(audioEntry, makeSinfBox("mp4a", kid)...)
	audioEntry = append(audioEntry, makeBox("btrt", make([]byte, 12))...)
	binary.BigEndian.PutUint32(audioEntry[0:4], uint32(len(audioEntry)))
	stsdAudio := makeBox("stsd", append([]byte{0, 0, 0, 0, 0, 0, 0, 1}, audioEntry...))
	audioStbl := makeBox("stbl", bytes.Join([][]byte{
		stsdAudio,
		makeBox("senc", append([]byte{0, 0, 0, 0, 0, 0, 0, 0}, make([]byte, 16)...)),
		makeBox("saio", make([]byte, 12)),
		makeBox("saiz", make([]byte, 9)),
	}, nil))
	smhd := makeBox("smhd", make([]byte, 8))
	audioMinf := makeBox("minf", append(smhd, audioStbl...))
	audioMdia := makeBox("mdia", append(makeBox("mdhd", make([]byte, 24)), audioMinf...))
	audioTrak := makeBox("trak", append(makeBox("tkhd", make([]byte, 84)), audioMdia...))

	// 视频：encv(78 字节固定字段 + avcC + sinf + btrt)
	videoEntry := make([]byte, 8)
	copy(videoEntry[4:8], "encv")
	videoEntry = append(videoEntry, make([]byte, 78)...)
	videoEntry = append(videoEntry, makeBox("avcC", bytes.Repeat([]byte{0x65}, 30))...)
	videoEntry = append(videoEntry, makeSinfBox("avc1", kid)...)
	videoEntry = append(videoEntry, makeBox("btrt", make([]byte, 12))...)
	binary.BigEndian.PutUint32(videoEntry[0:4], uint32(len(videoEntry)))
	stsdVideo := makeBox("stsd", append([]byte{0, 0, 0, 0, 0, 0, 0, 1}, videoEntry...))
	videoStbl := makeBox("stbl", bytes.Join([][]byte{
		stsdVideo,
		makeBox("senc", append([]byte{0, 0, 0, 0, 0, 0, 0, 0}, make([]byte, 16)...)),
	}, nil))
	vmhd := makeBox("vmhd", []byte{0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0})
	videoMinf := makeBox("minf", append(vmhd, videoStbl...))
	videoMdia := makeBox("mdia", append(makeBox("mdhd", make([]byte, 24)), videoMinf...))
	videoTrak := makeBox("trak", append(makeBox("tkhd", make([]byte, 84)), videoMdia...))

	origMoov := makeBox("moov", append(makeBox("mvhd", make([]byte, 108)), append(videoTrak, audioTrak...)...))

	stripped, delta, err := stripCENCBoxes(origMoov)
	if err != nil {
		t.Fatalf("stripCENCBoxes: %v", err)
	}

	// sinf/enca/encv 与辅助加密 box 必须全部消失
	for _, typ := range []string{"sinf", "enca", "encv", "senc", "saio", "saiz", "sgpd", "sbgp", "tenc", "frma", "schm", "schi"} {
		if bytes.Contains(stripped, []byte(typ)) {
			t.Fatalf("stripped moov still contains %q box", typ)
		}
	}
	// 原始格式 box 与解码配置必须保留
	for _, typ := range []string{"mp4a", "avc1", "esds", "avcC", "btrt", "stsd"} {
		if !bytes.Contains(stripped, []byte(typ)) {
			t.Fatalf("stripped moov lost %q box", typ)
		}
	}
	// 剥离后体积变小
	if delta >= 0 {
		t.Fatalf("delta should be negative, got %d", delta)
	}
	// 结构必须可重新解析（所有 size 合法）
	top, err := parseBoxAt(stripped, 0)
	if err != nil {
		t.Fatalf("stripped moov unparseable: %v", err)
	}
	if int64(len(stripped)) != top.size {
		t.Fatalf("stripped moov size mismatch: buf=%d box=%d", len(stripped), top.size)
	}
	// 每个 stsd 仍只有 1 个 entry，且 entry 头部类型已按 frma 改写
	moovBox, _ := parseBoxAt(stripped, 0)
	var stsdBoxes []mp4Box
	var findIn func(buf []byte, b mp4Box)
	findIn = func(buf []byte, b mp4Box) {
		children, _ := childBoxes(buf, b)
		for _, c := range children {
			if c.typ == "stsd" {
				stsdBoxes = append(stsdBoxes, c)
			}
			if c.typ == "trak" || c.typ == "mdia" || c.typ == "minf" || c.typ == "stbl" {
				findIn(buf, c)
			}
		}
	}
	findIn(stripped, moovBox)
	if len(stsdBoxes) != 2 {
		t.Fatalf("expected 2 stsd boxes, got %d", len(stsdBoxes))
	}
	wantTypes := map[string]bool{"avc1": false, "mp4a": false}
	for _, stsdBox := range stsdBoxes {
		payload := boxPayload(stripped, stsdBox)
		if len(payload) < 16 {
			t.Fatal("stsd payload too short")
		}
		if got := binary.BigEndian.Uint32(payload[4:8]); got != 1 {
			t.Fatalf("expected 1 entry per stsd, got %d", got)
		}
		entryType := string(payload[12:16])
		if _, ok := wantTypes[entryType]; !ok {
			t.Fatalf("unexpected decrypted entry type %q", entryType)
		}
		wantTypes[entryType] = true
		entrySize := binary.BigEndian.Uint32(payload[8:12])
		if int64(entrySize) > int64(len(payload))-8 {
			t.Fatalf("entry size %d exceeds stsd entry area %d", entrySize, len(payload)-8)
		}
	}
	for typ, found := range wantTypes {
		if !found {
			t.Fatalf("decrypted entry type %q not found", typ)
		}
	}
}

func findBoxStart(buf []byte, typ string) int64 {
	for pos := int64(0); pos+8 <= int64(len(buf)); {
		b, err := parseBoxAt(buf, pos)
		if err != nil {
			return -1
		}
		if b.typ == typ {
			return b.offset
		}
		switch b.typ {
		case "moov", "trak", "mdia", "minf", "stbl":
			if off := findBoxStart(boxPayload(buf, b), typ); off >= 0 {
				return b.offset + int64(b.hdr) + off
			}
		}
		pos += b.size
	}
	return -1
}

// TestCENCKnownAnswerHongguoRealFile 用真实红果剧集（《持械入宋》第 1 集）抓包的
// sample 密文锁定 CENC-AES-CTR 计数器布局：8 字节 IV 必须放在 128 位计数器的高 64 位
// （ISO 23001-7），低 64 位为从 0 开始的块计数。早期实现误用 0||IV，自造 fixture
// 同样镜像了错误约定，导致真实红果视频解出的 HEVC/AAC 全是乱码（设备上表现为
// "Error decoding audio" 刷屏）。
func TestCENCKnownAnswerHongguoRealFile(t *testing.T) {
	key, err := hex.DecodeString("faac3d09e7276375d1f1ceb746346e91")
	if err != nil {
		t.Fatal(err)
	}
	cases := []struct {
		name     string
		iv       string
		cipherCT string
		plainHex string
	}{
		{
			name:     "hevc video first sample",
			iv:       "b6e21b279d49e3e4",
			cipherCT: "ac0effe3f24d6b842032ea5be6b075115db40b5a329942719f69eb0150e79e8f",
			plainHex: "0000001d40010c02ffff016000000300000300000300000300ba000088244160",
		},
		{
			name:     "aac audio first sample",
			iv:       "7522bea9fa2d3460",
			cipherCT: "6489628661d0b862056c4f0f94e75f41bfc310d78537f72aaa0261ec35f9454d",
			plainHex: "2121450014500146fa110a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a",
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			iv, err := hex.DecodeString(tc.iv)
			if err != nil {
				t.Fatal(err)
			}
			ciphertext, err := hex.DecodeString(tc.cipherCT)
			if err != nil {
				t.Fatal(err)
			}
			want, err := hex.DecodeString(tc.plainHex)
			if err != nil {
				t.Fatal(err)
			}
			got, err := decryptSample(ciphertext, iv, key)
			if err != nil {
				t.Fatal(err)
			}
			if !bytes.Equal(got[:len(want)], want) {
				t.Fatalf("plaintext mismatch:\n got=%x\nwant=%x", got[:len(want)], want)
			}
		})
	}
}

// --- Round 4 边界硬化：解析器/解密器防御分支全覆盖 ---

func concatBoxes(boxes ...[]byte) []byte {
	var out []byte
	for _, b := range boxes {
		out = append(out, b...)
	}
	return out
}

func cencStco(offsets ...uint32) []byte {
	p := make([]byte, 8+4*len(offsets))
	binary.BigEndian.PutUint32(p[4:8], uint32(len(offsets)))
	for i, o := range offsets {
		binary.BigEndian.PutUint32(p[8+i*4:12+i*4], o)
	}
	return makeBox("stco", p)
}

func cencCo64(offsets ...uint64) []byte {
	p := make([]byte, 8+8*len(offsets))
	binary.BigEndian.PutUint32(p[4:8], uint32(len(offsets)))
	for i, o := range offsets {
		binary.BigEndian.PutUint64(p[8+i*8:16+i*8], o)
	}
	return makeBox("co64", p)
}

func cencStszVar(sizes ...uint32) []byte {
	p := make([]byte, 12+4*len(sizes))
	binary.BigEndian.PutUint32(p[8:12], uint32(len(sizes)))
	for i, s := range sizes {
		binary.BigEndian.PutUint32(p[12+i*4:16+i*4], s)
	}
	return makeBox("stsz", p)
}

func cencStszConst(count, fixed uint32) []byte {
	p := make([]byte, 12)
	binary.BigEndian.PutUint32(p[4:8], fixed)
	binary.BigEndian.PutUint32(p[8:12], count)
	return makeBox("stsz", p)
}

// cencStz2 构造 stz2：fieldSize 在 p[7]，count 在 p[8:12]，packed 为压缩尺寸数据。
func cencStz2(fieldSize byte, count uint32, packed []byte) []byte {
	p := make([]byte, 12+len(packed))
	p[7] = fieldSize
	binary.BigEndian.PutUint32(p[8:12], count)
	copy(p[12:], packed)
	return makeBox("stz2", p)
}

func cencSenc(version byte, ivs ...[]byte) []byte {
	p := []byte{version, 0, 0, 0}
	c := make([]byte, 4)
	binary.BigEndian.PutUint32(c, uint32(len(ivs)))
	p = append(p, c...)
	for _, iv := range ivs {
		p = append(p, iv...)
	}
	return makeBox("senc", p)
}

func cencStsc(entries ...[2]uint32) []byte {
	p := make([]byte, 8+12*len(entries))
	binary.BigEndian.PutUint32(p[4:8], uint32(len(entries)))
	for i, e := range entries {
		binary.BigEndian.PutUint32(p[8+i*12:12+i*12], e[0])
		binary.BigEndian.PutUint32(p[12+i*12:16+i*12], e[1])
	}
	return makeBox("stsc", p)
}

// parseStbl 直接构造 stbl 并调用 parseTrackSamples。
func parseStbl(children ...[]byte) (cencTrack, error) {
	stblBytes := makeBox("stbl", concatBoxes(children...))
	b, err := parseBoxAt(stblBytes, 0)
	if err != nil {
		return cencTrack{}, err
	}
	return parseTrackSamples(stblBytes, b)
}

func iv8(v byte) []byte {
	b := make([]byte, 8)
	b[7] = v
	return b
}

func TestCENCParseBoxAtEdgeCases(t *testing.T) {
	if _, err := parseBoxAt([]byte{0, 0, 0}, 0); err == nil {
		t.Fatal("truncated header must error")
	}
	// size=1（64 位 largesize）
	extended := make([]byte, 24)
	binary.BigEndian.PutUint32(extended[0:4], 1)
	copy(extended[4:8], []byte("mdat"))
	binary.BigEndian.PutUint64(extended[8:16], 24)
	b, err := parseBoxAt(extended, 0)
	if err != nil || b.hdr != 16 || b.size != 24 {
		t.Fatalf("largesize box: b=%+v err=%v", b, err)
	}
	// size=1 但 64 位尺寸被截断
	if _, err := parseBoxAt(extended[:12], 0); err == nil {
		t.Fatal("truncated largesize must error")
	}
	// size=0：box 延伸到 buffer 末尾
	zeroSize := make([]byte, 20)
	copy(zeroSize[4:8], []byte("free"))
	b, err = parseBoxAt(zeroSize, 0)
	if err != nil || b.size != 20 {
		t.Fatalf("size=0 box: b=%+v err=%v", b, err)
	}
	// size 小于 header
	bad := make([]byte, 16)
	binary.BigEndian.PutUint32(bad[0:4], 3)
	if _, err := parseBoxAt(bad, 0); err == nil {
		t.Fatal("size<hdr must error")
	}
	// size 越界
	binary.BigEndian.PutUint32(bad[0:4], 999)
	if _, err := parseBoxAt(bad, 0); err == nil {
		t.Fatal("size beyond buffer must error")
	}
}

func TestCENCBoxHelpersErrors(t *testing.T) {
	// childBoxes：子 box 声明越界尺寸
	parent := makeBox("moov", concatBoxes([]byte{0, 0, 3, 200, 'x', 'x', 'x', 'x'}))
	pb, _ := parseBoxAt(parent, 0)
	if _, err := childBoxes(parent, pb); err == nil {
		t.Fatal("malformed child must error")
	}
	if _, ok := findChild(parent, pb, "xx"); ok {
		t.Fatal("findChild must return false on malformed children")
	}
	// boxPayload 越界时截断（防御分支）
	clamp := make([]byte, 10)
	if got := boxPayload(clamp, mp4Box{offset: 0, size: 999, hdr: 8}); len(got) != 2 {
		t.Fatalf("boxPayload clamp len=%d", len(got))
	}
	// findBox：顶层 box 损坏返回 false；递归命中嵌套 box
	if _, ok := findBox(bad8(999, "ftyp"), "moov"); ok {
		t.Fatal("findBox malformed must be false")
	}
	inner := makeBox("stbl", cencStco(0))
	chain := makeBox("moov", makeBox("trak", makeBox("mdia", makeBox("minf", inner))))
	if _, ok := findBox(chain, "stco"); !ok {
		t.Fatal("findBox must locate nested stco")
	}
}

func bad8(size uint32, typ string) []byte {
	b := make([]byte, 8)
	binary.BigEndian.PutUint32(b[0:4], size)
	copy(b[4:8], []byte(typ))
	return b
}

func TestCENCParseIndexErrors(t *testing.T) {
	// 空/极短输入：无 moov
	if _, err := parseCENCIndex([]byte{1, 2, 3}); !errors.Is(err, errCENCInvalid) {
		t.Fatalf("short buf: err=%v", err)
	}
	// ftyp 但无 moov
	if _, err := parseCENCIndex(makeBox("ftyp", []byte("isom"))); !errors.Is(err, errCENCInvalid) {
		t.Fatalf("no moov: err=%v", err)
	}
	// 顶层 box 损坏
	if _, err := parseCENCIndex(bad8(999, "ftyp")); err == nil {
		t.Fatal("broken top-level box must error")
	}
	// moov 内 trak 声明越界
	if _, err := parseCENCIndex(makeBox("moov", bad8(999, "trak"))); err == nil {
		t.Fatal("malformed trak must error")
	}
	// trak 缺少 mdia/minf/stbl：无有效 track → errCENCNoSenc
	noMdia := makeBox("moov", makeBox("trak", makeBox("tkhd", make([]byte, 8))))
	if _, err := parseCENCIndex(noMdia); !errors.Is(err, errCENCNoSenc) {
		t.Fatalf("trak without mdia: err=%v", err)
	}
	noMinf := makeBox("moov", makeBox("trak", makeBox("mdia", makeBox("mdhd", nil))))
	if _, err := parseCENCIndex(noMinf); !errors.Is(err, errCENCNoSenc) {
		t.Fatalf("mdia without minf: err=%v", err)
	}
	noStbl := makeBox("moov", makeBox("trak", makeBox("mdia",
		concatBoxes(makeBox("mdhd", nil), makeBox("minf", makeBox("vmhd", nil))))))
	if _, err := parseCENCIndex(noStbl); !errors.Is(err, errCENCNoSenc) {
		t.Fatalf("minf without stbl: err=%v", err)
	}
	// stbl 内 stco 截断：parseTrackSamples 失败
	badStbl := makeBox("moov", makeBox("trak", makeBox("mdia", makeBox("minf",
		makeBox("stbl", makeBox("stco", []byte{0, 0, 0, 1}))))))
	if _, err := parseCENCIndex(badStbl); err == nil {
		t.Fatal("truncated stco must error")
	}
}

func TestCENCTrackTablesEdgeCases(t *testing.T) {
	// stco 过短 / 条目截断
	if _, err := parseStbl(makeBox("stco", []byte{0, 0, 0, 1})); !errors.Is(err, errCENCInvalid) {
		t.Fatalf("stco short: %v", err)
	}
	truncStco := makeBox("stco", func() []byte {
		p := make([]byte, 12)
		binary.BigEndian.PutUint32(p[4:8], 2)
		return p
	}())
	if _, err := parseStbl(truncStco, cencStszVar(10), cencSenc(0, iv8(1))); !errors.Is(err, errCENCInvalid) {
		t.Fatalf("stco truncated entries: %v", err)
	}

	// co64 正常路径
	track, err := parseStbl(cencCo64(100, 200), cencStszVar(10, 20), cencSenc(0, iv8(1), iv8(2)))
	if err != nil {
		t.Fatalf("co64: %v", err)
	}
	if len(track.samples) != 2 || track.samples[1].offset != 200 || track.samples[0].size != 10 {
		t.Fatalf("co64 samples wrong: %+v", track.samples)
	}
	// co64 过短 / 截断
	if _, err := parseStbl(makeBox("co64", []byte{0, 0, 0, 1})); !errors.Is(err, errCENCInvalid) {
		t.Fatalf("co64 short: %v", err)
	}
	truncCo64 := makeBox("co64", func() []byte {
		p := make([]byte, 12)
		binary.BigEndian.PutUint32(p[4:8], 2)
		return p
	}())
	if _, err := parseStbl(truncCo64, cencStszVar(10), cencSenc(0, iv8(1))); !errors.Is(err, errCENCInvalid) {
		t.Fatalf("co64 truncated: %v", err)
	}

	// stsz 过短 / 变长条目截断 / 固定 sample_size
	if _, err := parseStbl(cencStco(0), makeBox("stsz", make([]byte, 8))); !errors.Is(err, errCENCInvalid) {
		t.Fatalf("stsz short: %v", err)
	}
	truncStsz := makeBox("stsz", func() []byte {
		p := make([]byte, 16)
		binary.BigEndian.PutUint32(p[8:12], 2)
		return p
	}())
	if _, err := parseStbl(cencStco(0, 0), truncStsz, cencSenc(0, iv8(1), iv8(2))); !errors.Is(err, errCENCInvalid) {
		t.Fatalf("stsz truncated: %v", err)
	}
	if track, err = parseStbl(cencStco(0, 16), cencStszConst(2, 16), cencSenc(0, iv8(1), iv8(2))); err != nil {
		t.Fatalf("constant stsz: %v", err)
	} else if track.samples[1].size != 16 {
		t.Fatalf("constant stsz size=%d", track.samples[1].size)
	}

	// stz2：4/8/16 位三种 field_size + 非法 field_size + 过短 + 数据截断
	tt, err := parseStbl(cencStco(0, 3, 18), cencStz2(4, 3, []byte{0x3f, 0x20}), cencSenc(0, iv8(1), iv8(2), iv8(3)))
	if err != nil || len(tt.samples) != 3 || tt.samples[2].size != 2 {
		t.Fatalf("stz2 nibble: %+v err=%v", tt.samples, err)
	}
	if tt, err = parseStbl(cencStco(0, 16), cencStz2(8, 2, []byte{16, 32}), cencSenc(0, iv8(1), iv8(2))); err != nil ||
		tt.samples[1].size != 32 {
		t.Fatalf("stz2 byte: %+v err=%v", tt.samples, err)
	}
	packed16 := make([]byte, 4)
	binary.BigEndian.PutUint16(packed16[0:2], 16)
	binary.BigEndian.PutUint16(packed16[2:4], 32)
	if tt, err = parseStbl(cencStco(0, 16), cencStz2(16, 2, packed16), cencSenc(0, iv8(1), iv8(2))); err != nil ||
		tt.samples[1].size != 32 {
		t.Fatalf("stz2 16-bit: %+v err=%v", tt.samples, err)
	}
	if _, err = parseStbl(cencStco(0), cencStz2(3, 1, nil), cencSenc(0, iv8(1))); !errors.Is(err, errCENCInvalid) {
		t.Fatalf("stz2 invalid field size: %v", err)
	}
	if _, err = parseStbl(cencStco(0), makeBox("stz2", make([]byte, 8)), cencSenc(0, iv8(1))); !errors.Is(err, errCENCInvalid) {
		t.Fatalf("stz2 short: %v", err)
	}
	for _, fs := range []byte{4, 8, 16} {
		if _, err = parseStbl(cencStco(0), cencStz2(fs, 2, nil), cencSenc(0, iv8(1), iv8(2))); !errors.Is(err, errCENCInvalid) {
			t.Fatalf("stz2 field=%d truncated data must error", fs)
		}
	}

	// senc：过短、subsample 标志、version=1（16 字节 IV）、IV 截断
	if _, err = parseStbl(cencStco(0), cencStszVar(10), makeBox("senc", []byte{0, 0, 0, 1})); !errors.Is(err, errCENCInvalid) {
		t.Fatalf("senc short: %v", err)
	}
	subsample := makeBox("senc", concatBoxes([]byte{0, 0, 2, 0, 0, 0, 0, 1}, iv8(1)))
	if _, err = parseStbl(cencStco(0), cencStszVar(10), subsample); !errors.Is(err, errCENCSubsampleNotSupported) {
		t.Fatalf("subsample must be rejected: %v", err)
	}
	iv16 := []byte("0123456789abcdef")
	v1, err := parseStbl(cencStco(0), cencStszConst(1, 32), cencSenc(1, iv16))
	if err != nil || len(v1.samples) != 1 || len(v1.samples[0].iv) != 16 {
		t.Fatalf("senc v1: %+v err=%v", v1.samples, err)
	}
	key := []byte("0123456789abcdef")
	plain := bytes.Repeat([]byte{7}, 32)
	block, _ := aes.NewCipher(key)
	ct := make([]byte, 32)
	cipher.NewCTR(block, iv16).XORKeyStream(ct, plain)
	got, err := decryptSample(ct, v1.samples[0].iv, key)
	if err != nil || !bytes.Equal(got, plain) {
		t.Fatalf("v1 16-byte IV decrypt: equal=%v err=%v", bytes.Equal(got, plain), err)
	}
	// senc 声明 3 个 IV 但只放 2 个：截断报错
	if _, err = parseStbl(cencStco(0, 0), cencStszVar(10, 10),
		makeBox("senc", concatBoxes([]byte{0, 0, 0, 0, 0, 0, 0, 3}, iv8(1), iv8(2)))); !errors.Is(err, errCENCInvalid) {
		t.Fatalf("senc truncated IVs: %v", err)
	}

	// 数量不齐：以最少者为准（senc 1 < stco/stsz 2）
	if track, err = parseStbl(cencStco(0, 10), cencStszVar(10, 10), cencSenc(0, iv8(1))); err != nil || len(track.samples) != 1 {
		t.Fatalf("count clamp: n=%d err=%v", len(track.samples), err)
	}
	// chunk 偏移少于 IV 数：n 被 sampleOffsets 钳齐
	if track, err = parseStbl(cencStco(0), cencStszVar(10, 10), cencSenc(0, iv8(1), iv8(2))); err != nil || len(track.samples) != 1 {
		t.Fatalf("offset clamp: n=%d err=%v", len(track.samples), err)
	}
	// stsc 损坏：expandSampleOffsets 的错误必须向上透传
	if _, err = parseStbl(cencStco(0), cencStszVar(10), cencSenc(0, iv8(1)),
		makeBox("stsc", []byte{0, 0, 0, 1})); !errors.Is(err, errCENCInvalid) {
		t.Fatalf("malformed stsc must propagate: %v", err)
	}

	// 缺少 stsc 时默认每 chunk 1 sample
	if _, err := expandSampleOffsets(nil, mp4Box{}, nil, nil); err != nil {
		t.Fatalf("missing stsc should default per-chunk=1: %v", err)
	}
}

func TestCENCExpandSampleOffsetsEdgeCases(t *testing.T) {
	stblBad := makeBox("stbl", concatBoxes(cencStco(0), makeBox("stsc", []byte{0, 0, 0, 1})))
	b, _ := parseBoxAt(stblBad, 0)
	if _, err := expandSampleOffsets(stblBad, b, []int64{0}, []int64{10}); !errors.Is(err, errCENCInvalid) {
		t.Fatalf("stsc short: %v", err)
	}
	entryTrunc := makeBox("stsc", func() []byte {
		p := make([]byte, 16)
		binary.BigEndian.PutUint32(p[4:8], 1)
		return p
	}())
	stblTrunc := makeBox("stbl", concatBoxes(cencStco(0), entryTrunc))
	b, _ = parseBoxAt(stblTrunc, 0)
	if _, err := expandSampleOffsets(stblTrunc, b, []int64{0}, []int64{10}); !errors.Is(err, errCENCInvalid) {
		t.Fatalf("stsc entry truncated: %v", err)
	}
	// 末 chunk 样本不足 samples_per_chunk：提前返回不报错（AAC 布局）
	stbl := makeBox("stbl", concatBoxes(cencStco(100, 200), cencStsc([2]uint32{1, 4})))
	b, _ = parseBoxAt(stbl, 0)
	offsets, err := expandSampleOffsets(stbl, b, []int64{100, 200}, []int64{10, 20, 30, 40, 50})
	if err != nil || len(offsets) != 5 {
		t.Fatalf("last chunk partial: offsets=%v err=%v", offsets, err)
	}
	if offsets[4] != 200 {
		t.Fatalf("5th sample should start at chunk2 offset 200, got %d", offsets[4])
	}
}

func TestCENCDecryptSampleAndRangeErrors(t *testing.T) {
	key := []byte("0123456789abcdef")
	if _, err := decryptSample([]byte{0}, iv8(1), []byte("short")); err == nil {
		t.Fatal("bad key length must error")
	}
	if _, err := decryptSample([]byte{0}, []byte{1, 2, 3, 4}, key); err == nil {
		t.Fatal("unsupported IV length must error")
	}
	mdat := make([]byte, 64)
	idx := &cencIndex{key: key, tracks: []cencTrack{{samples: []cencSample{
		{offset: 0, size: 16, iv: iv8(1)},
	}}}}
	if _, err := decryptRange(mdat, -1, 16, idx); err == nil {
		t.Fatal("negative start must error")
	}
	if _, err := decryptRange(mdat, 0, 1000, idx); err == nil {
		t.Fatal("end beyond mdat must error")
	}
	if _, err := decryptRange(mdat, 10, 10, idx); err == nil {
		t.Fatal("start>=end must error")
	}
	// sample 与请求区间重叠但越出 mdat
	badIdx := &cencIndex{key: key, tracks: []cencTrack{{samples: []cencSample{
		{offset: 60, size: 16, iv: iv8(1)},
	}}}}
	if _, err := decryptRange(mdat, 0, 64, badIdx); err == nil {
		t.Fatal("sample out of mdat must error")
	}
	// 解密器报错（坏 key）透传
	badKeyIdx := &cencIndex{key: []byte("short"), tracks: []cencTrack{{samples: []cencSample{
		{offset: 0, size: 16, iv: iv8(1)},
	}}}}
	if _, err := decryptRange(mdat, 0, 16, badKeyIdx); err == nil {
		t.Fatal("decrypt error must propagate")
	}
}

func TestCENCStripAndAdjustEdgeCases(t *testing.T) {
	// stripCENCBoxes：入参过短 / moov 损坏 / stsd 内 payload 过短
	if _, _, err := stripCENCBoxes([]byte{1, 2, 3}); err == nil {
		t.Fatal("short moov must error")
	}
	if _, _, err := stripCENCBoxes(bad8(999, "moov")); err == nil {
		t.Fatal("broken moov must error")
	}
	badStsd := makeBox("stsd", []byte{0, 0, 0, 0})
	stblBad := makeBox("stbl", badStsd)
	moovBadStsd := makeBox("moov", makeBox("trak", makeBox("mdia", makeBox("minf", stblBad))))
	if _, _, err := stripCENCBoxes(moovBadStsd); err == nil {
		t.Fatal("stsd short payload must error")
	}

	// adjustStcoOffsets：入参损坏 / 子 box 损坏
	if _, err := adjustStcoOffsets([]byte{1, 2, 3}, 0); err == nil {
		t.Fatal("adjust with broken moov must error")
	}
	moovBadChild := makeBox("moov", bad8(999, "trak"))
	if _, err := adjustStcoOffsets(moovBadChild, 0); err == nil {
		t.Fatal("adjust with malformed child must error")
	}
	// 递归进入 trak 后子 box 损坏：深层 walk 错误透传
	moovBadNested := makeBox("moov", makeBox("trak", bad8(999, "elst")))
	if _, err := adjustStcoOffsets(moovBadNested, 0); err == nil {
		t.Fatal("adjust with malformed nested trak child must error")
	}
	// stco 条目截断只 break 不报错；payload 过短跳过
	stcoTrunc := func() []byte {
		p := make([]byte, 12)
		binary.BigEndian.PutUint32(p[4:8], 5)
		return makeBox("stco", p)
	}()
	stcoShort := makeBox("stco", []byte{0, 0, 0, 0})
	chain := makeBox("moov", makeBox("trak", makeBox("mdia", makeBox("minf",
		makeBox("stbl", concatBoxes(stcoTrunc, stcoShort))))))
	if _, err := adjustStcoOffsets(chain, -10); err != nil {
		t.Fatalf("truncated/short stco must not error: %v", err)
	}
	// co64 正常调整 + 截断 break
	co64 := cencCo64(1000)
	co64Trunc := func() []byte {
		p := make([]byte, 12)
		binary.BigEndian.PutUint32(p[4:8], 3)
		return makeBox("co64", p)
	}()
	chain = makeBox("moov", makeBox("trak", makeBox("mdia", makeBox("minf",
		makeBox("stbl", concatBoxes(co64, co64Trunc))))))
	out, err := adjustStcoOffsets(chain, -10)
	if err != nil {
		t.Fatalf("co64 adjust: %v", err)
	}
	if b := findBoxStart(out, "co64"); b < 0 {
		t.Fatal("co64 missing after adjust")
	} else {
		box, _ := parseBoxAt(out, b)
		p := boxPayload(out, box)
		if got := binary.BigEndian.Uint64(p[8:16]); got != 990 {
			t.Fatalf("co64 offset=%d want 990", got)
		}
	}

	// stripBoxesRecursive：直接子 box 损坏 / 嵌套容器（edts）内子 box 损坏
	if _, err := stripBoxesRecursive(nil, mustBox(t, makeBox("moov", bad8(999, "trak"))), map[string]bool{}); err == nil {
		t.Fatal("malformed direct child must error")
	}
	badEdts := makeBox("moov", makeBox("edts", bad8(999, "elst")))
	if _, err := stripBoxesRecursive(nil, mustBox(t, badEdts), map[string]bool{}); err == nil {
		t.Fatal("malformed nested child must error")
	}

	// rebuildBox 16 字节 header
	big := rebuildBox(16, "mdat", []byte("payload"))
	if len(big) != 23 || binary.BigEndian.Uint32(big[0:4]) != 1 ||
		binary.BigEndian.Uint64(big[8:16]) != 23 {
		t.Fatalf("rebuildBox largesize wrong: len=%d hdr=%x", len(big), big[:16])
	}
}

func mustBox(t *testing.T, buf []byte) mp4Box {
	t.Helper()
	b, err := parseBoxAt(buf, 0)
	if err != nil {
		t.Fatal(err)
	}
	return b
}

func TestCENCStripStsdEdgeCases(t *testing.T) {
	// entry 解析失败：8 字节头后残留一个声明越界尺寸的 entry 头
	stsdBytes := makeBox("stsd", concatBoxes(
		[]byte{0, 0, 0, 0, 0, 0, 0, 1},
		[]byte{0, 0, 3, 200, 'x', 'x', 'x', 'x'},
	))
	if _, err := stripStsd(stsdBytes, mustBox(t, stsdBytes)); err == nil {
		t.Fatal("truncated entry must error")
	}
	// enca 但无 sinf
	encaNoSinf := makeBox("enca", make([]byte, 8+28))
	stsdBytes = makeBox("stsd", concatBoxes([]byte{0, 0, 0, 0, 0, 0, 0, 1}, encaNoSinf))
	if _, err := stripStsd(stsdBytes, mustBox(t, stsdBytes)); err == nil {
		t.Fatal("enca without sinf must error")
	}
}

func TestCENCDecryptSampleEntry(t *testing.T) {
	entry := func(typ string, fixed int, children ...[]byte) []byte {
		return makeBox(typ, concatBoxes(append([][]byte{make([]byte, fixed)}, children...)...))
	}
	call := func(raw []byte) ([]byte, error) {
		return decryptSampleEntry(raw, mustBox(t, raw))
	}
	// 非加密 entry 原样返回
	avc1 := entry("avc1", 78, makeBox("avcC", []byte{1}))
	if out, err := call(avc1); err != nil || !bytes.Equal(out, avc1) {
		t.Fatalf("plain entry passthrough: equal=%v err=%v", bytes.Equal(out, avc1), err)
	}
	// enca → mp4a：类型还原、sinf 移除、size 修正
	frma := makeBox("frma", []byte("mp4a"))
	sinf := makeBox("sinf", concatBoxes(frma, makeBox("schm", make([]byte, 12))))
	enca := entry("enca", 28, sinf)
	out, err := call(enca)
	if err != nil {
		t.Fatalf("enca decrypt: %v", err)
	}
	if string(out[4:8]) != "mp4a" || bytes.Contains(out, []byte("sinf")) {
		t.Fatalf("enca output wrong: type=%q containsSinf=%v", string(out[4:8]), bytes.Contains(out, []byte("sinf")))
	}
	if int(binary.BigEndian.Uint32(out[0:4])) != len(out) {
		t.Fatalf("enca size header=%d actual=%d", binary.BigEndian.Uint32(out[0:4]), len(out))
	}
	// encv → hvc1
	encv := entry("encv", 78, makeBox("sinf", makeBox("frma", []byte("hvc1"))))
	if out, err = call(encv); err != nil || string(out[4:8]) != "hvc1" || bytes.Contains(out, []byte("sinf")) {
		t.Fatalf("encv decrypt: type=%q err=%v", string(out[4:8]), err)
	}
	// 固定字段后子 box 损坏（残留须满 8 字节才会进入子 box 解析）
	if _, err := call(entry("enca", 28, []byte{0, 0, 3, 200, 'x', 'x', 'x', 'x'})); err == nil {
		t.Fatal("garbage child must error")
	}
	// sinf 缺 frma
	if _, err := call(entry("enca", 28, makeBox("sinf", makeBox("schm", nil)))); err == nil {
		t.Fatal("sinf without frma must error")
	}
	// frma 过短
	if _, err := call(entry("enca", 28, makeBox("sinf", makeBox("frma", []byte("mp"))))); err == nil {
		t.Fatal("short frma must error")
	}
}

func TestCENCParseRangeTable(t *testing.T) {
	// parseCENCRange 单元行为表驱动
	const total int64 = 100
	cases := []struct {
		header                string
		start, end            int64
		hasRange, satisfiable bool
	}{
		{"", 0, 100, false, true},
		{"bytes=10-20", 10, 21, true, true},
		{"bytes=10-", 10, 100, true, true},
		{"bytes=-30", 70, 100, true, true},
		{"bytes=-1000", 0, 100, true, true},
		{"bytes=100-", 0, 0, true, false},
		{"bytes=abc-def", 0, 100, false, true},
		{"bytes=abc", 0, 100, false, true},  // 无连字符：畸形
		{"bytes=-abc", 0, 100, false, true}, // 后缀长度不可解析：畸形
		{"bytes=-0", 0, 100, false, true},   // 后缀长度非正：畸形
		{"bytes=-", 0, 100, false, true},
		{"bytes=50-10", 50, 100, true, true}, // 反转区间按开区间处理
		{"items=0-10", 0, 100, false, true},
		{"bytes=10-20,40-50", 10, 21, true, true},
		{"bytes=10-999", 10, 100, true, true}, // 显式末点越界：钳到 total
	}
	for _, c := range cases {
		s, e, hr, ok := parseCENCRange(c.header, total)
		if s != c.start || e != c.end || hr != c.hasRange || ok != c.satisfiable {
			t.Errorf("parseCENCRange(%q) = (%d,%d,%v,%v), want (%d,%d,%v,%v)",
				c.header, s, e, hr, ok, c.start, c.end, c.hasRange, c.satisfiable)
		}
	}
}
