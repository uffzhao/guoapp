package core

import (
	"bytes"
	"crypto/aes"
	"crypto/cipher"
	"encoding/binary"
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
		copy(iv16[8:], iv)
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
