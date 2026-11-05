package core

import (
	"bytes"
	"crypto/aes"
	"crypto/cipher"
	"encoding/binary"
	"encoding/hex"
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
