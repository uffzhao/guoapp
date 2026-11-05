package core

import (
	"crypto/aes"
	"crypto/cipher"
	"encoding/binary"
	"errors"
	"fmt"
)

// CENC 解密相关错误
var (
	errCENCSubsampleNotSupported = errors.New("CENC subsample encryption is not supported")
	errCENCMoovAtEnd             = errors.New("CENC moov box is located after mdat")
	errCENCNoSenc                = errors.New("CENC senc box not found")
	errCENCInvalid               = errors.New("CENC mp4 structure invalid")
)

// cencSample 描述一个加密 sample 的位置与 IV
type cencSample struct {
	offset int64 // 在 mdat 内的偏移
	size   int64
	iv     []byte // version=0 为 8 字节
}

// cencTrack 一条 track 的 sample 索引
type cencTrack struct {
	samples []cencSample
}

// cencIndex CENC 解密所需的全部索引
type cencIndex struct {
	tracks     []cencTrack
	mdatOffset int64 // mdat 在文件中的绝对偏移
	moovSize   int64 // moov box 大小（含 header），用于剥离后计算
	key        []byte
}

// mp4Box 表示一个 box 的基本信息
type mp4Box struct {
	offset int64 // 在 buffer 中的起始偏移
	size   int64 // box 总大小（含 header）
	hdr    int   // header 大小（8 或 16）
	typ    string
}

// parseBoxAt 解析 buf 中 offset 处的 box
func parseBoxAt(buf []byte, offset int64) (mp4Box, error) {
	if offset+8 > int64(len(buf)) {
		return mp4Box{}, errCENCInvalid
	}
	size := int64(binary.BigEndian.Uint32(buf[offset : offset+4]))
	typ := string(buf[offset+4 : offset+8])
	hdr := 8
	if size == 1 {
		if offset+16 > int64(len(buf)) {
			return mp4Box{}, errCENCInvalid
		}
		size = int64(binary.BigEndian.Uint64(buf[offset+8 : offset+16]))
		hdr = 16
	} else if size == 0 {
		size = int64(len(buf)) - offset
	}
	if size < int64(hdr) || offset+size > int64(len(buf)) {
		return mp4Box{}, fmt.Errorf("box %q size %d out of range", typ, size)
	}
	return mp4Box{offset: offset, size: size, hdr: hdr, typ: typ}, nil
}

// childBoxes 返回 box 内所有直接子 box
func childBoxes(buf []byte, b mp4Box) ([]mp4Box, error) {
	payloadStart := b.offset + int64(b.hdr)
	payloadEnd := b.offset + b.size
	var children []mp4Box
	for pos := payloadStart; pos+8 <= payloadEnd; {
		child, err := parseBoxAt(buf, pos)
		if err != nil {
			return nil, err
		}
		children = append(children, child)
		pos += child.size
	}
	return children, nil
}

// findChild 在 box 的直接子 box 中查找指定类型
func findChild(buf []byte, b mp4Box, typ string) (mp4Box, bool) {
	children, err := childBoxes(buf, b)
	if err != nil {
		return mp4Box{}, false
	}
	for _, c := range children {
		if c.typ == typ {
			return c, true
		}
	}
	return mp4Box{}, false
}

// payload 返回 box 的 payload 字节
func boxPayload(buf []byte, b mp4Box) []byte {
	start := b.offset + int64(b.hdr)
	end := b.offset + b.size
	if end > int64(len(buf)) {
		end = int64(len(buf))
	}
	return buf[start:end]
}

// parseCENCIndex 解析 moov（及 ftyp）构建 CENC 解密索引。
// buf 应为文件开头到 mdat 之前的字节（ftyp + moov）。
// 返回 mdat 在文件中的绝对偏移（即 len(buf)）。
func parseCENCIndex(buf []byte) (*cencIndex, error) {
	idx := &cencIndex{}
	// 定位 moov
	var moov mp4Box
	found := false
	for pos := int64(0); pos+8 <= int64(len(buf)); {
		b, err := parseBoxAt(buf, pos)
		if err != nil {
			return nil, err
		}
		if b.typ == "moov" {
			moov = b
			found = true
			break
		}
		pos += b.size
	}
	if !found {
		return nil, errCENCInvalid
	}

	// 遍历所有 trak
	traks, err := childBoxes(buf, moov)
	if err != nil {
		return nil, err
	}
	for _, tk := range traks {
		if tk.typ != "trak" {
			continue
		}
		mdia, ok := findChild(buf, tk, "mdia")
		if !ok {
			continue
		}
		minf, ok := findChild(buf, mdia, "minf")
		if !ok {
			continue
		}
		stbl, ok := findChild(buf, minf, "stbl")
		if !ok {
			continue
		}
		track, err := parseTrackSamples(buf, stbl)
		if err != nil {
			return nil, err
		}
		if len(track.samples) > 0 {
			idx.tracks = append(idx.tracks, track)
		}
	}
	if len(idx.tracks) == 0 {
		return nil, errCENCNoSenc
	}
	idx.mdatOffset = int64(len(buf))
	idx.moovSize = moov.size
	// 将 sample 偏移从绝对文件偏移归一化为相对 mdat payload 起始的偏移
	// mdat box 有 8 字节 header（size+type），sample 数据从 header 之后开始
	for ti := range idx.tracks {
		for si := range idx.tracks[ti].samples {
			idx.tracks[ti].samples[si].offset -= idx.mdatOffset + 8
		}
	}
	return idx, nil
}

// parseTrackSamples 从 stbl 解析 sample 偏移、大小与 IV
func parseTrackSamples(buf []byte, stbl mp4Box) (cencTrack, error) {
	track := cencTrack{}

	// stco / co64
	stco, hasStco := findChild(buf, stbl, "stco")
	co64, hasCo64 := findChild(buf, stbl, "co64")
	var offsets []int64
	if hasStco {
		p := boxPayload(buf, stco)
		if len(p) < 8 {
			return track, errCENCInvalid
		}
		count := binary.BigEndian.Uint32(p[4:8])
		for i := 0; i < int(count); i++ {
			base := 8 + i*4
			if base+4 > len(p) {
				return track, errCENCInvalid
			}
			offsets = append(offsets, int64(binary.BigEndian.Uint32(p[base:base+4])))
		}
	} else if hasCo64 {
		p := boxPayload(buf, co64)
		if len(p) < 8 {
			return track, errCENCInvalid
		}
		count := binary.BigEndian.Uint32(p[4:8])
		for i := 0; i < int(count); i++ {
			base := 8 + i*8
			if base+8 > len(p) {
				return track, errCENCInvalid
			}
			offsets = append(offsets, int64(binary.BigEndian.Uint64(p[base:base+8])))
		}
	}

	// stsz / stz2
	stsz, hasStsz := findChild(buf, stbl, "stsz")
	stz2, hasStz2 := findChild(buf, stbl, "stz2")
	var sizes []int64
	if hasStsz {
		p := boxPayload(buf, stsz)
		if len(p) < 12 {
			return track, errCENCInvalid
		}
		sampleSize := binary.BigEndian.Uint32(p[4:8])
		count := binary.BigEndian.Uint32(p[8:12])
		if sampleSize != 0 {
			for i := 0; i < int(count); i++ {
				sizes = append(sizes, int64(sampleSize))
			}
		} else {
			for i := 0; i < int(count); i++ {
				base := 12 + i*4
				if base+4 > len(p) {
					return track, errCENCInvalid
				}
				sizes = append(sizes, int64(binary.BigEndian.Uint32(p[base:base+4])))
			}
		}
	} else if hasStz2 {
		p := boxPayload(buf, stz2)
		if len(p) < 12 {
			return track, errCENCInvalid
		}
		fieldSize := p[11] & 0x0f
		count := binary.BigEndian.Uint32(p[8:12])
		switch fieldSize {
		case 4:
			for i := 0; i < int(count); i++ {
				byteIdx := 12 + i/2
				if byteIdx >= len(p) {
					return track, errCENCInvalid
				}
				if i%2 == 0 {
					sizes = append(sizes, int64(p[byteIdx]>>4))
				} else {
					sizes = append(sizes, int64(p[byteIdx]&0x0f))
				}
			}
		case 8:
			for i := 0; i < int(count); i++ {
				if 12+i >= len(p) {
					return track, errCENCInvalid
				}
				sizes = append(sizes, int64(p[12+i]))
			}
		case 16:
			for i := 0; i < int(count); i++ {
				base := 12 + i*2
				if base+2 > len(p) {
					return track, errCENCInvalid
				}
				sizes = append(sizes, int64(binary.BigEndian.Uint16(p[base:base+2])))
			}
		default:
			return track, errCENCInvalid
		}
	}

	// senc
	senc, hasSenc := findChild(buf, stbl, "senc")
	if !hasSenc {
		// 没有 senc 说明该 track 未加密，跳过
		return track, nil
	}
	p := boxPayload(buf, senc)
	if len(p) < 8 {
		return track, errCENCInvalid
	}
	version := p[0]
	flags := uint32(p[0])<<16 | uint32(p[1])<<8 | uint32(p[2])
	useSubsample := (flags & 0x02) != 0
	if useSubsample {
		return track, errCENCSubsampleNotSupported
	}
	ivSize := 8
	if version == 1 {
		ivSize = 16
	}
	sampleCount := binary.BigEndian.Uint32(p[4:8])
	off := 8
	ivs := make([][]byte, 0, sampleCount)
	for i := 0; i < int(sampleCount); i++ {
		if off+ivSize > len(p) {
			return track, errCENCInvalid
		}
		iv := make([]byte, ivSize)
		copy(iv, p[off:off+ivSize])
		ivs = append(ivs, iv)
		off += ivSize
	}

	// 组装 samples（offsets 与 sizes 应对齐；以数量少的为准）
	n := len(ivs)
	if len(offsets) < n {
		n = len(offsets)
	}
	if len(sizes) < n {
		n = len(sizes)
	}
	track.samples = make([]cencSample, n)
	for i := 0; i < n; i++ {
		track.samples[i] = cencSample{
			offset: offsets[i],
			size:   sizes[i],
			iv:     ivs[i],
		}
	}
	return track, nil
}

// decryptSample 用 AES-CTR 解密单个 sample
func decryptSample(data []byte, iv []byte, key []byte) ([]byte, error) {
	if len(key) != aes.BlockSize {
		return nil, errors.New("CENC key must be 16 bytes")
	}
	block, err := aes.NewCipher(key)
	if err != nil {
		return nil, err
	}
	iv16 := make([]byte, aes.BlockSize)
	if len(iv) == 8 {
		copy(iv16[8:], iv) // 左补 0
	} else if len(iv) == 16 {
		copy(iv16, iv)
	} else {
		return nil, fmt.Errorf("unsupported IV length %d", len(iv))
	}
	out := make([]byte, len(data))
	cipher.NewCTR(block, iv16).XORKeyStream(out, data)
	return out, nil
}

// decryptRange 解密 mdat 中 [start, end) 区间的字节。
// start/end 是相对于 mdat 开头的偏移。
func decryptRange(mdat []byte, start, end int64, idx *cencIndex) ([]byte, error) {
	if start < 0 || end > int64(len(mdat)) || start >= end {
		return nil, errors.New("invalid range")
	}
	out := make([]byte, end-start)
	// 遍历所有 track 的 samples，找到与 [start,end) 重叠的
	for _, track := range idx.tracks {
		for _, s := range track.samples {
			sEnd := s.offset + s.size
			if sEnd <= start || s.offset >= end {
				continue
			}
			// 重叠区间 [max(s.offset,start), min(sEnd,end))
			ovStart := s.offset
			if ovStart < start {
				ovStart = start
			}
			ovEnd := sEnd
			if ovEnd > end {
				ovEnd = end
			}
			// 取整个 sample 解密（CTR 块对齐），再截取
			if s.offset < 0 || sEnd > int64(len(mdat)) {
				return nil, fmt.Errorf("sample out of mdat range: off=%d size=%d mdat=%d", s.offset, s.size, len(mdat))
			}
			plain, err := decryptSample(mdat[s.offset:sEnd], s.iv, idx.key)
			if err != nil {
				return nil, err
			}
			// 拷贝重叠部分到 out
			copy(out[ovStart-start:ovEnd-start], plain[ovStart-s.offset:ovEnd-s.offset])
		}
	}
	return out, nil
}

// stripCENCBoxes 从 moov 中移除 CENC 相关 box（senc/saio/saiz/sgpd/sbgp/stsd.sinf），
// 并按 moov 大小变化调整所有 stco/co64 的 sample 偏移，使 stco 仍正确指向 mdat。
// 返回剥离后的 moov 字节与偏移增量 delta（strippedMoovSize - originalMoovSize，通常为负）。
func stripCENCBoxes(moov []byte) ([]byte, int64, error) {
	if len(moov) < 8 {
		return nil, 0, errCENCInvalid
	}
	origMoov, err := parseBoxAt(moov, 0)
	if err != nil {
		return nil, 0, err
	}
	stripped, err := stripBoxesRecursive(moov, origMoov, map[string]bool{
		"senc": true, "saio": true, "saiz": true, "sgpd": true, "sbgp": true,
	})
	if err != nil {
		return nil, 0, err
	}
	origSize := origMoov.size
	newSize := int64(len(stripped))
	delta := newSize - origSize

	// 在 stripped moov 中调整所有 stco/co64 偏移
	adjusted, err := adjustStcoOffsets(stripped, delta)
	if err != nil {
		return nil, 0, err
	}
	return adjusted, delta, nil
}

// adjustStcoOffsets 在 moov 字节中找到所有 stco/co64 box，将其 sample 偏移 += delta
func adjustStcoOffsets(moov []byte, delta int64) ([]byte, error) {
	out := make([]byte, len(moov))
	copy(out, moov)
	// 遍历找 stbl
	var walk func(buf []byte, b mp4Box) error
	walk = func(buf []byte, b mp4Box) error {
		children, err := childBoxes(buf, b)
		if err != nil {
			return err
		}
		for _, c := range children {
			switch c.typ {
			case "stco":
				p := boxPayload(buf, c)
				if len(p) >= 8 {
					count := binary.BigEndian.Uint32(p[4:8])
					for i := 0; i < int(count); i++ {
						base := 8 + i*4
						if base+4 > len(p) {
							break
						}
						old := int64(binary.BigEndian.Uint32(p[base : base+4]))
						new := old + delta
						absBase := c.offset + int64(c.hdr) + int64(base)
						binary.BigEndian.PutUint32(out[absBase:absBase+4], uint32(new))
					}
				}
			case "co64":
				p := boxPayload(buf, c)
				if len(p) >= 8 {
					count := binary.BigEndian.Uint32(p[4:8])
					for i := 0; i < int(count); i++ {
						base := 8 + i*8
						if base+8 > len(p) {
							break
						}
						old := int64(binary.BigEndian.Uint64(p[base : base+8]))
						new := old + delta
						absBase := c.offset + int64(c.hdr) + int64(base)
						binary.BigEndian.PutUint64(out[absBase:absBase+8], uint64(new))
					}
				}
			case "trak", "mdia", "minf", "stbl":
				if err := walk(buf, c); err != nil {
					return err
				}
			}
		}
		return nil
	}
	moovBox, err := parseBoxAt(out, 0)
	if err != nil {
		return nil, err
	}
	if err := walk(out, moovBox); err != nil {
		return nil, err
	}
	return out, nil
}

// stripBoxesRecursive 递归移除指定类型的 box，返回处理后的 box 字节（含 header，size 已更新）。
// 对 stsd 额外移除其子 box sinf。
func stripBoxesRecursive(buf []byte, b mp4Box, remove map[string]bool) ([]byte, error) {
	children, err := childBoxes(buf, b)
	if err != nil {
		return nil, err
	}
	var payload []byte
	for _, c := range children {
		if remove[c.typ] {
			continue
		}
		// stsd 内的 sinf 也要移除
		if b.typ == "stsd" && c.typ == "sinf" {
			continue
		}
		// 递归处理可能嵌套加密 box 的容器
		var childBytes []byte
		switch c.typ {
		case "trak", "mdia", "minf", "stbl", "stsd", "edts", "mvex", "udta":
			childBytes, err = stripBoxesRecursive(buf, c, remove)
			if err != nil {
				return nil, err
			}
		default:
			childBytes = buf[c.offset : c.offset+c.size]
		}
		payload = append(payload, childBytes...)
	}
	// 重新组装 box
	out := make([]byte, int64(b.hdr)+int64(len(payload)))
	if b.hdr == 8 {
		binary.BigEndian.PutUint32(out[0:4], uint32(8+len(payload)))
		copy(out[4:8], []byte(b.typ))
		copy(out[8:], payload)
	} else {
		binary.BigEndian.PutUint32(out[0:4], 1)
		copy(out[4:8], []byte(b.typ))
		binary.BigEndian.PutUint64(out[8:16], uint64(16+len(payload)))
		copy(out[16:], payload)
	}
	return out, nil
}

// isCENCSSupported 判断 moov 是否为支持的 CENC 结构（full-sample, moov 在前）。
// 返回 (true, nil) 支持；(false, err) 不支持及原因。
func isCENCSSupported(moovBuf []byte) (bool, error) {
	// 检查是否有 senc
	if !containsBox(moovBuf, "senc") {
		return false, nil // 非 CENC
	}
	// 尝试解析
	if _, err := parseCENCIndex(moovBuf); err != nil {
		return false, err
	}
	return true, nil
}

// containsBox 检查 buf（box 序列）中是否存在指定类型的 box（递归搜索）
func containsBox(buf []byte, typ string) bool {
	_, ok := findBox(buf, typ)
	return ok
}

// findBox 在 buf 中递归查找指定类型的 box，返回找到的第一个（offset 为 buf 内绝对偏移）
func findBox(buf []byte, typ string) (mp4Box, bool) {
	for pos := int64(0); pos+8 <= int64(len(buf)); {
		b, err := parseBoxAt(buf, pos)
		if err != nil {
			return mp4Box{}, false
		}
		if b.typ == typ {
			return b, true
		}
		switch b.typ {
		case "moov", "trak", "mdia", "minf", "stbl", "edts", "mvex", "udta":
			if child, ok := findBox(boxPayload(buf, b), typ); ok {
				child.offset += b.offset + int64(b.hdr)
				return child, true
			}
		}
		pos += b.size
	}
	return mp4Box{}, false
}
