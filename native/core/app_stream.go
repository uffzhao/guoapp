package core

import (
	"bufio"
	"bytes"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"path"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

type nativeStreamAsset struct {
	kind        string
	address     string
	data        []byte
	contentType string
	total       int64
	etag        string
	modified    string
}

type nativeStreamSession struct {
	credentials   *providerMediaCredentials
	mu            sync.Mutex
	assets        map[string]nativeStreamAsset
	referer       string
	key           []byte
	cencKey       []byte
	cencIdx       *cencIndex
	cencHeader    []byte // ftyp + 剥离后的 moov
	cencMdatOut   int64  // 输出流中 mdat 的起始偏移
	cencMdatOrig  int64  // 原始文件中 mdat 的起始偏移
	cencTotalOrig int64  // 原始文件总大小
	cencReady     bool
	cencErr       error
	cencServes    atomic.Int64 // CENC mdat 请求计数
	cencSamples   atomic.Int64 // 累计解密 sample 数
	cencBytes     atomic.Int64 // 累计解密字节数
	ctx           context.Context
	cancel        context.CancelFunc
	lastUsed      time.Time
	diagnosticID  string
}

type nativeStreamServer struct {
	mu         sync.Mutex
	downloader *Downloader
	address    string
	sessions   map[string]*nativeStreamSession
	server     *http.Server
}

func (stream *nativeStreamServer) nativeRequest(request *http.Request) (*http.Response, error) {
	client := *stream.downloader.client
	client.Timeout = 0
	info, _ := request.Context().Value(nativeStreamDiagnosticKey{}).(nativeStreamDiagnostic)
	response, err := stream.downloader.doMediaRequestWithClient(request, &client)
	if err != nil {
		stream.nativeLogError(info, "upstream_error", request.URL.String(), err, "")
		return response, err
	}
	address := request.URL.String()
	if response.Request != nil && response.Request.URL != nil {
		address = response.Request.URL.String()
	}
	if response.StatusCode != http.StatusOK && response.StatusCode != http.StatusPartialContent {
		stream.nativeLog(info, "upstream_status", address, "", response.StatusCode, response.Header.Get("Content-Type"))
	}
	response.Body = &nativeDiagnosticBody{ReadCloser: response.Body, stream: stream, info: info, address: address}
	return response, nil
}

var nativePlaylistURI = regexp.MustCompile(`URI="([^"]+)"`)

func newNativeStreamServer(d *Downloader) (*nativeStreamServer, error) {
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		return nil, errors.New("无法初始化本机播放器")
	}
	stream := &nativeStreamServer{downloader: d, address: "http://" + listener.Addr().String(), sessions: map[string]*nativeStreamSession{}}
	server := &http.Server{Handler: http.HandlerFunc(stream.nativeServe), ReadHeaderTimeout: 5 * time.Second, IdleTimeout: 30 * time.Second, MaxHeaderBytes: 16384}
	stream.server = server
	go func() { _ = server.Serve(listener) }()
	return stream, nil
}

func (stream *nativeStreamServer) nativeOpen(media providerMedia) (string, string, bool) {
	tokenBytes := make([]byte, 24)
	if _, err := rand.Read(tokenBytes); err != nil {
		panic(err)
	}
	token := hex.EncodeToString(tokenBytes)
	ctx, cancel := context.WithCancel(providerMediaContext(context.Background(), media.credentials))
	session := &nativeStreamSession{assets: map[string]nativeStreamAsset{}, referer: media.Referer, key: media.HLSKey, cencKey: media.CENCKey, ctx: ctx, cancel: cancel, lastUsed: time.Now(), credentials: media.credentials, diagnosticID: nativeStreamID(token)}
	stream.mu.Lock()
	for id, old := range stream.sessions {
		if time.Since(old.lastUsed) > 10*time.Minute {
			stream.nativeCancel(old, "idle_expired")
			delete(stream.sessions, id)
		}
	}
	if len(stream.sessions) >= 8 {
		oldest := ""
		for id, old := range stream.sessions {
			if oldest == "" || old.lastUsed.Before(stream.sessions[oldest].lastUsed) {
				oldest = id
			}
		}
		stream.nativeCancel(stream.sessions[oldest], "capacity_eviction")
		delete(stream.sessions, oldest)
	}
	stream.sessions[token] = session
	stream.mu.Unlock()
	entry := nativeStreamAsset{kind: "media", address: media.URL, contentType: "video/mp4"}
	parsedURL, parseErr := url.Parse(media.URL)
	isHLS := media.Playlist != "" || (parseErr == nil && strings.HasSuffix(strings.ToLower(parsedURL.Path), ".m3u8"))
	if isHLS {
		entry.contentType = "application/vnd.apple.mpegurl"
	}
	if media.Playlist != "" {
		entry.data = []byte(media.Playlist)
		entry.contentType = "application/vnd.apple.mpegurl"
	}
	if isHLS || strings.Contains(entry.contentType, "mpegurl") {
		entry.kind = "entry_playlist"
	}
	// CENC 预判：MP4 且带 CENCKey 时尝试代理解密；失败则回退到 libmpv
	cencProxied := false
	if len(media.CENCKey) > 0 && !isHLS {
		cencProxied = stream.nativePrepareCENC(session, media)
	}
	return stream.nativeAsset(token, session, entry), token, cencProxied
}

// nativePrepareCENC 预判 CENC 媒体是否可由代理解密。
// 成功则填充 session.cencIdx/cencHeader/cencMdatOut/cencMdatOrig/cencTotalOrig 并返回 true；
// 失败（不支持的变体或网络错误）则清空 session.cencKey 并返回 false（回退到 libmpv 解密）。
func (stream *nativeStreamServer) nativePrepareCENC(session *nativeStreamSession, media providerMedia) bool {
	if len(session.cencKey) == 0 {
		return false
	}
	info := nativeStreamDiagnostic{session: session.diagnosticID}
	fallback := func(reason string) bool {
		session.cencKey = nil
		cencPlatformLog("fallback session=" + session.diagnosticID + " reason=" + reason)
		stream.nativeLog(info, "cenc_fallback", media.URL, "reason="+reason, 0, "video/mp4")
		return false
	}
	ctx, cancel := context.WithTimeout(providerMediaContext(context.Background(), media.credentials), 15*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, media.URL, nil)
	if err != nil {
		return fallback("new_request")
	}
	req.Header.Set("User-Agent", userAgent)
	req.Header.Set("Referer", session.referer)
	req.Header.Set("Range", "bytes=0-33554431") // 前 32MB 应覆盖 ftyp+moov
	resp, err := stream.nativeRequest(req)
	if err != nil {
		return fallback("upstream_" + nativeStreamError(err))
	}
	defer resp.Body.Close()
	headerBytes, _ := io.ReadAll(resp.Body)
	if cr := resp.Header.Get("Content-Range"); cr != "" {
		if i := strings.LastIndex(cr, "/"); i >= 0 {
			if t, perr := strconv.ParseInt(cr[i+1:], 10, 64); perr == nil {
				session.cencTotalOrig = t
			}
		}
	}
	if session.cencTotalOrig == 0 {
		session.cencTotalOrig = resp.ContentLength
	}
	mdatBox, ok := findBox(headerBytes, "mdat")
	if !ok {
		// 前 32MB 内无 mdat：moov 可能在文件末尾，超出当前支持范围
		return fallback("moov_or_mdat_out_of_head")
	}
	mdatOff := mdatBox.offset
	headerPart := headerBytes[:mdatOff]
	idx, err := parseCENCIndex(headerPart)
	if err != nil {
		return fallback("parse:" + err.Error())
	}
	idx.key = session.cencKey
	moovBox, ok := findBox(headerPart, "moov")
	if !ok {
		return fallback("moov_not_found")
	}
	origMoov := headerPart[moovBox.offset : moovBox.offset+moovBox.size]
	strippedMoov, _, err := stripCENCBoxes(origMoov)
	if err != nil {
		return fallback("strip:" + err.Error())
	}
	// moov 与 mdat 之间可能存在 free 等间隔 box（如 faststart 重排后）。
	// 输出头只保留 moov 前的字节 + strippedMoov + mdat header，间隔被丢弃，
	// 需再把 stco/co64 偏移减去这段 gap，否则播放器定位到的 sample 全部错位。
	gap := mdatOff - (moovBox.offset + moovBox.size)
	if gap != 0 {
		strippedMoov, err = adjustStcoOffsets(strippedMoov, -gap)
		if err != nil {
			return fallback("adjust_stco:" + err.Error())
		}
	}
	// 构造 mdat box header（CTR 解密不改变大小，payload 大小与原文件一致）
	mdatPayloadSize := session.cencTotalOrig - mdatOff - 8
	mdatHeader := make([]byte, 8)
	binary.BigEndian.PutUint32(mdatHeader[0:4], uint32(8+mdatPayloadSize))
	copy(mdatHeader[4:8], []byte("mdat"))
	cencHeader := make([]byte, int(moovBox.offset)+len(strippedMoov)+8)
	copy(cencHeader, headerPart[:moovBox.offset])
	copy(cencHeader[moovBox.offset:], strippedMoov)
	copy(cencHeader[int(moovBox.offset)+len(strippedMoov):], mdatHeader)
	session.cencIdx = idx
	session.cencHeader = cencHeader
	session.cencMdatOut = int64(len(cencHeader))
	session.cencMdatOrig = mdatOff + 8 // 指向 mdat payload 起始（跳过 8 字节 header）
	session.cencReady = true
	trackCount, sampleCount := 0, 0
	for _, track := range idx.tracks {
		trackCount++
		sampleCount += len(track.samples)
	}
	detail := fmt.Sprintf("tracks=%d samples=%d header_out=%d mdat_orig=%d total=%d",
		trackCount, sampleCount, len(cencHeader), session.cencMdatOrig, session.cencTotalOrig)
	cencPlatformLog("ready session=" + session.diagnosticID + " " + detail)
	stream.nativeLog(info, "cenc_decrypt_ready", media.URL, detail, 0, "video/mp4")
	return true
}

func (stream *nativeStreamServer) nativeCancel(session *nativeStreamSession, reason string) {
	if reason != "release" {
		stream.nativeLog(nativeStreamDiagnostic{session: session.diagnosticID}, "session_cancel", "", "reason="+reason, 0, "")
	}
	session.cancel()
}

func (stream *nativeStreamServer) nativeRelease(token string) {
	stream.mu.Lock()
	if session := stream.sessions[token]; session != nil {
		if session.cencReady {
			cencPlatformLog(fmt.Sprintf("session_end session=%s requests=%d samples=%d bytes=%d",
				session.diagnosticID, session.cencServes.Load(), session.cencSamples.Load(), session.cencBytes.Load()))
		}
		stream.nativeCancel(session, "release")
		delete(stream.sessions, token)
	}
	stream.mu.Unlock()
}

func (stream *nativeStreamServer) nativeAsset(token string, session *nativeStreamSession, asset nativeStreamAsset) string {
	digest := sha256.Sum256([]byte(asset.address + "\x00" + asset.contentType))
	extension := ".ts"
	if parsed, err := url.Parse(asset.address); err == nil {
		switch candidate := strings.ToLower(path.Ext(parsed.Path)); candidate {
		case ".m3u8", ".ts", ".m4s", ".mp4", ".aac", ".m4a", ".mp3", ".vtt", ".webvtt", ".key":
			extension = candidate
		}
	}
	switch asset.contentType {
	case "application/vnd.apple.mpegurl":
		extension = ".m3u8"
	case "application/octet-stream":
		extension = ".key"
	case "video/mp4":
		extension = ".mp4"
	}
	id := hex.EncodeToString(digest[:12]) + extension
	session.mu.Lock()
	if previous, found := session.assets[id]; !found || len(previous.data) == 0 || len(asset.data) > 0 {
		session.assets[id] = asset
	}
	session.mu.Unlock()
	return stream.address + "/" + token + "/" + id
}

func (stream *nativeStreamServer) nativeRewrite(token string, session *nativeStreamSession, body, base string) (string, error) {
	var output []string
	nextPlaylist := false
	for _, line := range strings.Split(strings.ReplaceAll(body, "\r\n", "\n"), "\n") {
		text := strings.TrimSpace(line)
		rewrite := func(reference string, key bool, contentType string) string {
			if strings.HasPrefix(reference, "data:") {
				return reference
			}
			parsed, err := url.Parse(base)
			if err != nil {
				return ""
			}
			relative, err := url.Parse(reference)
			if err != nil {
				return ""
			}
			address := parsed.ResolveReference(relative).String()
			if !isProviderHTTPMediaURL(address) {
				return ""
			}
			kind := "segment"
			switch contentType {
			case "application/vnd.apple.mpegurl":
				kind = "child_playlist"
			case "application/octet-stream":
				kind = "key"
			case "video/mp4":
				kind = "map"
			}
			asset := nativeStreamAsset{kind: kind, address: address, contentType: contentType}
			if key && len(session.key) == 16 {
				asset.data = append([]byte{}, session.key...)
				asset.contentType = "application/octet-stream"
			}
			return stream.nativeAsset(token, session, asset)
		}
		if text != "" && !strings.HasPrefix(text, "#") {
			contentType := ""
			if nextPlaylist {
				contentType = "application/vnd.apple.mpegurl"
			}
			line = rewrite(text, false, contentType)
			nextPlaylist = false
			if line == "" {
				return "", errors.New("播放列表中的媒体地址无效")
			}
		} else if strings.Contains(text, "URI=") {
			invalid := false
			line = nativePlaylistURI.ReplaceAllStringFunc(line, func(match string) string {
				reference := nativePlaylistURI.FindStringSubmatch(match)[1]
				key := strings.HasPrefix(text, "#EXT-X-KEY:") || strings.HasPrefix(text, "#EXT-X-SESSION-KEY:")
				contentType := ""
				switch {
				case key:
					contentType = "application/octet-stream"
				case strings.HasPrefix(text, "#EXT-X-MAP:"):
					contentType = "video/mp4"
				case strings.HasPrefix(text, "#EXT-X-MEDIA:"), strings.HasPrefix(text, "#EXT-X-I-FRAME-STREAM-INF:"), strings.HasPrefix(text, "#EXT-X-RENDITION-REPORT:"):
					contentType = "application/vnd.apple.mpegurl"
				}
				updated := rewrite(reference, key, contentType)
				if updated == "" {
					invalid = true
				}
				return "URI=\"" + updated + "\""
			})
			if invalid {
				return "", errors.New("播放列表中的附属地址无效")
			}
		}
		if strings.HasPrefix(text, "#EXT-X-STREAM-INF:") {
			nextPlaylist = true
		}
		output = append(output, line)
	}
	return strings.Join(output, "\n"), nil
}

func (stream *nativeStreamServer) nativeServe(writer http.ResponseWriter, request *http.Request) {
	if request.Method != http.MethodGet && request.Method != http.MethodHead {
		writer.WriteHeader(http.StatusMethodNotAllowed)
		return
	}
	parts := strings.Split(strings.Trim(request.URL.Path, "/"), "/")
	if len(parts) != 2 {
		http.NotFound(writer, request)
		return
	}
	stream.mu.Lock()
	session := stream.sessions[parts[0]]
	if session != nil {
		session.lastUsed = time.Now()
	}
	stream.mu.Unlock()
	if session == nil {
		http.Error(writer, "播放已结束", http.StatusGone)
		return
	}
	session.mu.Lock()
	asset, found := session.assets[parts[1]]
	session.mu.Unlock()
	info := nativeStreamDiagnostic{session: session.diagnosticID, asset: asset.kind}
	if !found {
		stream.nativeLog(info, "asset_missing", "", "", 0, "")
		http.NotFound(writer, request)
		return
	}
	ctx, cancel := context.WithCancel(providerMediaContext(request.Context(), session.credentials))
	defer cancel()
	ctx = context.WithValue(ctx, nativeStreamDiagnosticKey{}, info)
	stop := context.AfterFunc(session.ctx, cancel)
	defer stop()
	writer.Header().Set("Cache-Control", "no-store")
	if len(asset.data) > 0 && asset.total > int64(len(asset.data)) {
		if stream.nativeServePrefix(ctx, writer, request, session, asset) {
			return
		}
		asset.data = nil
	}
	if len(asset.data) > 0 {
		if strings.Contains(asset.contentType, "mpegurl") {
			body, err := stream.nativeRewrite(parts[0], session, string(asset.data), asset.address)
			if err != nil {
				stream.nativeLog(info, "playlist_rewrite", asset.address, "kind="+nativePlaylistKind(string(asset.data))+" error="+nativeStreamError(err), 0, "")
				http.Error(writer, err.Error(), http.StatusBadGateway)
				return
			}
			writer.Header().Set("Content-Type", "application/vnd.apple.mpegurl")
			if request.Method == http.MethodGet {
				_, _ = io.WriteString(writer, body)
			}
		} else {
			writer.Header().Set("Content-Type", asset.contentType)
			if asset.etag != "" {
				writer.Header().Set("ETag", asset.etag)
			}
			http.ServeContent(writer, request, parts[1], time.Time{}, bytes.NewReader(asset.data))
		}
		return
	}
	upstream, err := http.NewRequestWithContext(ctx, request.Method, asset.address, nil)
	if err != nil {
		http.Error(writer, "媒体地址无效", http.StatusBadGateway)
		return
	}
	upstream.Header.Set("User-Agent", userAgent)
	upstream.Header.Set("Referer", session.referer)
	for _, name := range []string{"Range", "If-Range"} {
		if value := request.Header.Get(name); value != "" {
			upstream.Header.Set(name, value)
		}
	}
	response, err := stream.nativeRequest(upstream)
	if err != nil {
		http.Error(writer, "读取媒体失败，请重试", http.StatusBadGateway)
		return
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK && response.StatusCode != http.StatusPartialContent {
		body, _ := io.ReadAll(io.LimitReader(response.Body, 64<<10))
		err := stream.downloader.catalogResponseError(upstream, response, body)
		http.Error(writer, err.Error(), response.StatusCode)
		return
	}
	contentType := strings.ToLower(response.Header.Get("Content-Type"))
	finalURL := upstream.URL
	if response.Request != nil && response.Request.URL != nil {
		finalURL = response.Request.URL
	}
	contentIsMP4 := strings.Contains(contentType, "video/mp4")
	playlist := strings.Contains(contentType, "mpegurl") ||
		(strings.HasSuffix(strings.ToLower(finalURL.Path), ".m3u8") && !contentIsMP4)
	reader := bufio.NewReader(response.Body)
	if request.Method == http.MethodGet {
		peek, _ := reader.Peek(512)
		bodyIsPlaylist := strings.HasPrefix(strings.TrimSpace(strings.TrimPrefix(string(peek), "\ufeff")), "#EXTM3U")
		if bodyIsPlaylist {
			playlist = true
		} else if contentIsMP4 {
			playlist = false
		}
	}
	if playlist && request.Method == http.MethodHead {
		writer.Header().Set("Content-Type", "application/vnd.apple.mpegurl")
		writer.WriteHeader(http.StatusOK)
		return
	}
	if playlist && request.Method == http.MethodGet {
		body, err := io.ReadAll(io.LimitReader(reader, 4<<20+1))
		if err != nil || len(body) > 4<<20 {
			stream.nativeLogError(info, "playlist_read_failed", finalURL.String(), err, contentType)
			http.Error(writer, "播放列表过大或读取失败", http.StatusBadGateway)
			return
		}
		text := strings.TrimSpace(strings.TrimPrefix(string(body), "\ufeff"))
		if !strings.HasPrefix(text, "#EXTM3U") {
			stream.nativeLog(info, "playlist_invalid", finalURL.String(), "", 0, contentType)
			http.Error(writer, "播放列表无效", http.StatusBadGateway)
			return
		}
		rewritten, err := stream.nativeRewrite(parts[0], session, text, finalURL.String())
		if err != nil {
			stream.nativeLog(info, "playlist_rewrite", finalURL.String(), "kind="+nativePlaylistKind(text)+" error="+nativeStreamError(err), 0, contentType)
			http.Error(writer, err.Error(), http.StatusBadGateway)
			return
		}
		writer.Header().Set("Content-Type", "application/vnd.apple.mpegurl")
		_, _ = io.WriteString(writer, rewritten)
		return
	}
	// CENC 代理解密分支：红果 CENC-AES-CTR 视频由 Go 侧解密，输出明文 MP4 给播放器
	if len(session.cencKey) > 0 && !playlist {
		session.mu.Lock()
		// nativePrepareCENC 在 nativeOpen 时已完成预判与缓存；此处直接读取
		if !session.cencReady {
			session.cencErr = errors.New("CENC session not prepared")
		}
		cencErr := session.cencErr
		idx := session.cencIdx
		cencHeader := session.cencHeader
		cencMdatOut := session.cencMdatOut
		cencMdatOrig := session.cencMdatOrig
		totalOrig := session.cencTotalOrig
		session.mu.Unlock()

		if cencErr != nil {
			cencPlatformLog("failed session=" + session.diagnosticID + " error=" + cencErr.Error())
			stream.nativeLogError(info, "cenc_decrypt_failed", asset.address, cencErr, contentType)
			http.Error(writer, "CENC 解密失败", http.StatusInternalServerError)
			return
		}

		mdatSize := totalOrig - cencMdatOrig
		totalOut := cencMdatOut + mdatSize

		// 解析客户端 Range
		rangeHeader := request.Header.Get("Range")
		var reqStart, reqEnd int64 = 0, totalOut
		hasRange := false
		if rangeHeader != "" && strings.HasPrefix(rangeHeader, "bytes=") {
			hasRange = true
			r := strings.TrimPrefix(rangeHeader, "bytes=")
			dash := strings.IndexByte(r, '-')
			if dash >= 0 {
				startStr := r[:dash]
				endStr := r[dash+1:]
				if startStr != "" {
					if v, err := strconv.ParseInt(startStr, 10, 64); err == nil {
						reqStart = v
					}
				}
				if endStr != "" {
					if v, err := strconv.ParseInt(endStr, 10, 64); err == nil {
						reqEnd = v + 1 // Range end 为闭区间
					}
				}
			}
		}
		if reqStart < 0 {
			reqStart = 0
		}
		if reqEnd > totalOut {
			reqEnd = totalOut
		}
		if reqStart >= reqEnd {
			writer.Header().Set("Content-Range", fmt.Sprintf("bytes */%d", totalOut))
			writer.WriteHeader(http.StatusRequestedRangeNotSatisfiable)
			return
		}

		writer.Header().Set("Content-Type", "video/mp4")
		writer.Header().Set("Accept-Ranges", "bytes")
		if hasRange {
			writer.Header().Set("Content-Range", fmt.Sprintf("bytes %d-%d/%d", reqStart, reqEnd-1, totalOut))
		}
		writer.Header().Set("Content-Length", strconv.FormatInt(reqEnd-reqStart, 10))
		if hasRange {
			writer.WriteHeader(http.StatusPartialContent)
		} else {
			writer.WriteHeader(http.StatusOK)
		}
		if request.Method == http.MethodHead {
			return
		}

		// 发送 header 区间（ftyp + 剥离后 moov）
		if reqStart < cencMdatOut {
			hEnd := reqEnd
			if hEnd > cencMdatOut {
				hEnd = cencMdatOut
			}
			_, _ = writer.Write(cencHeader[reqStart:hEnd])
		}

		// 发送 mdat 区间（按需拉取原始重叠 sample 并解密）
		if reqEnd > cencMdatOut {
			mStart := reqStart
			if mStart < cencMdatOut {
				mStart = cencMdatOut
			}
			relStart := mStart - cencMdatOut
			relEnd := reqEnd - cencMdatOut
			// 找到所有与 [relStart, relEnd) 重叠的 sample，确定需拉取的最小原始区间
			var fetchMin, fetchMax int64 = -1, 0
			for _, track := range idx.tracks {
				for _, s := range track.samples {
					sEnd := s.offset + s.size
					if sEnd <= relStart || s.offset >= relEnd {
						continue
					}
					if fetchMin < 0 || s.offset < fetchMin {
						fetchMin = s.offset
					}
					if sEnd > fetchMax {
						fetchMax = sEnd
					}
				}
			}
			if fetchMin >= 0 {
				origFetchStart := cencMdatOrig + fetchMin
				origFetchEnd := cencMdatOrig + fetchMax
				mdatReq, mErr := http.NewRequestWithContext(ctx, http.MethodGet, asset.address, nil)
				if mErr == nil {
					mdatReq.Header.Set("User-Agent", userAgent)
					mdatReq.Header.Set("Referer", session.referer)
					mdatReq.Header.Set("Range", fmt.Sprintf("bytes=%d-%d", origFetchStart, origFetchEnd-1))
					mdatResp, mErr := stream.nativeRequest(mdatReq)
					if mErr == nil {
						mdatBytes, _ := io.ReadAll(mdatResp.Body)
						mdatResp.Body.Close()
						out := make([]byte, relEnd-relStart)
						var decryptedSamples, decryptedBytes int64
						for _, track := range idx.tracks {
							for _, s := range track.samples {
								sEnd := s.offset + s.size
								if sEnd <= relStart || s.offset >= relEnd {
									continue
								}
								sampleOffInFetch := s.offset - fetchMin
								if sampleOffInFetch+s.size > int64(len(mdatBytes)) {
									continue
								}
								sampleData := mdatBytes[sampleOffInFetch : sampleOffInFetch+s.size]
								plain, dErr := decryptSample(sampleData, s.iv, idx.key)
								if dErr != nil {
									continue
								}
								decryptedSamples++
								decryptedBytes += s.size
								ovStart := s.offset
								if ovStart < relStart {
									ovStart = relStart
								}
								ovEnd := sEnd
								if ovEnd > relEnd {
									ovEnd = relEnd
								}
								copy(out[ovStart-relStart:ovEnd-relStart], plain[ovStart-s.offset:ovEnd-s.offset])
							}
						}
						_, _ = writer.Write(out)
						if decryptedSamples > 0 {
							serves := session.cencServes.Add(1)
							samplesTotal := session.cencSamples.Add(decryptedSamples)
							bytesTotal := session.cencBytes.Add(decryptedBytes)
							cencPlatformLog(fmt.Sprintf("decrypt session=%s req=%d range=%d-%d samples=%d cum_samples=%d cum_bytes=%d",
								session.diagnosticID, serves, relStart, relEnd, decryptedSamples, samplesTotal, bytesTotal))
						}
					}
				}
			}
		}
		return
	}
	for _, name := range []string{"Content-Type", "Content-Length", "Content-Range", "Accept-Ranges", "ETag", "Last-Modified"} {
		if value := response.Header.Get(name); value != "" {
			writer.Header().Set(name, value)
		}
	}
	writer.WriteHeader(response.StatusCode)
	if request.Method == http.MethodGet {
		_, _ = io.Copy(writer, reader)
	}
}
