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
	serveWG       sync.WaitGroup // 在途 HTTP 请求计数；session_end 汇总前等待解密计数落账
	cencServes    atomic.Int64   // CENC mdat 请求计数
	cencSamples   atomic.Int64   // 累计解密 sample 数
	cencBytes     atomic.Int64   // 累计解密字节数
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
	// 总体 30s 上限兜底；每次尝试独立 10s 超时——首次连接卡住时不能饿死后续重试。
	parentCtx, cancelParent := context.WithTimeout(providerMediaContext(context.Background(), media.credentials), 30*time.Second)
	defer cancelParent()
	// 红果 CDN 实测会偶发在传输中途断连：响应头声明完整长度、body 只到半截
	// （Content-Length=6492535 实得 3472108）。半截头会让 mdat box 越界，
	// 被误判成「不支持的变体」而整会话回退，因此对传输错误/截断做有限重试；
	// 非 200/206 状态（如签名过期 403）不可恢复，立即回退并单独归因。
	var headerBytes []byte
	var headResp *http.Response
	lastReason := "head_unavailable"
	for attempt := 0; attempt < 3; attempt++ {
		if attempt > 0 {
			time.Sleep(100 * time.Millisecond)
		}
		attemptCtx, cancelAttempt := context.WithTimeout(parentCtx, 10*time.Second)
		req, err := http.NewRequestWithContext(attemptCtx, http.MethodGet, media.URL, nil)
		if err != nil {
			cancelAttempt()
			return fallback("new_request")
		}
		req.Header.Set("User-Agent", userAgent)
		req.Header.Set("Referer", session.referer)
		req.Header.Set("Range", "bytes=0-33554431") // 前 32MB 应覆盖 ftyp+moov
		resp, err := stream.nativeRequest(req)
		if err != nil {
			cancelAttempt()
			lastReason = "upstream_" + nativeStreamError(err)
			continue
		}
		if resp.StatusCode != http.StatusOK && resp.StatusCode != http.StatusPartialContent {
			status := resp.StatusCode
			resp.Body.Close()
			cancelAttempt()
			return fallback(fmt.Sprintf("head_status=%d", status))
		}
		body, readErr := io.ReadAll(resp.Body)
		want := resp.ContentLength // 缺失 Content-Length（连接关闭定界）时回退用 Content-Range 跨度
		if s, e, ok := parseContentRangeSpan(resp.Header.Get("Content-Range")); ok && want < 0 {
			want = e - s + 1
		}
		complete := readErr == nil && (want < 0 || int64(len(body)) == want)
		resp.Body.Close()
		cancelAttempt()
		if complete {
			headerBytes = body
			headResp = resp
			break
		}
		if readErr != nil {
			lastReason = "head_read:" + nativeStreamError(readErr)
		} else {
			lastReason = fmt.Sprintf("head_short_body=%d/%d", len(body), want)
		}
	}
	if headResp == nil {
		return fallback(lastReason)
	}
	if cr := headResp.Header.Get("Content-Range"); cr != "" {
		if i := strings.LastIndex(cr, "/"); i >= 0 {
			if t, perr := strconv.ParseInt(cr[i+1:], 10, 64); perr == nil {
				session.cencTotalOrig = t
			}
		}
	}
	if session.cencTotalOrig == 0 {
		session.cencTotalOrig = headResp.ContentLength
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
	session := stream.sessions[token]
	ready := session != nil && session.cencReady
	if session != nil {
		stream.nativeCancel(session, "release")
		delete(stream.sessions, token)
	}
	stream.mu.Unlock()
	// 汇总放到锁外异步等待在途请求落账：不阻塞平台线程，并保证 session_end 不早于
	// 最后一笔 decrypt 计数（Add 与 Wait 分别在 nativeServe/nativeRelease 的 stream.mu 临界区内串行化）。
	if ready {
		go session.emitCENCSessionEnd(3 * time.Second)
	}
}

// cencSummary 等待所有在途 HTTP 请求落账后返回 CENC 解密累计计数。
// complete=false 表示超过 wait 仍有请求未结束，返回值为 teardown 时刻快照。
func (session *nativeStreamSession) cencSummary(wait time.Duration) (serves, samples, decrypted int64, complete bool) {
	done := make(chan struct{})
	go func() {
		session.serveWG.Wait()
		close(done)
	}()
	select {
	case <-done:
		complete = true
	case <-time.After(wait):
	}
	return session.cencServes.Load(), session.cencSamples.Load(), session.cencBytes.Load(), complete
}

// emitCENCSessionEnd 输出会话汇总；在途请求迟迟不落账时标注快照语义（Issue 1）。
func (session *nativeStreamSession) emitCENCSessionEnd(wait time.Duration) {
	serves, samples, decrypted, complete := session.cencSummary(wait)
	message := fmt.Sprintf("session_end session=%s requests=%d samples=%d bytes=%d",
		session.diagnosticID, serves, samples, decrypted)
	if !complete {
		message += " inflight=1 snapshot=1"
	}
	cencPlatformLog(message)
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
		session.serveWG.Add(1) // 与 nativeRelease 的 Wait 同受 stream.mu 串行化
	}
	stream.mu.Unlock()
	if session == nil {
		http.Error(writer, "播放已结束", http.StatusGone)
		return
	}
	defer session.serveWG.Done()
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
		// nativePrepareCENC 已在 nativeOpen 时完成预判：进入本分支即 cencReady=true
		// （prepare 失败会清空 cencKey 回退 libmpv），此处直接读取索引与头。
		idx := session.cencIdx
		cencHeader := session.cencHeader
		cencMdatOut := session.cencMdatOut
		cencMdatOrig := session.cencMdatOrig
		totalOrig := session.cencTotalOrig
		session.mu.Unlock()

		mdatSize := totalOrig - cencMdatOrig
		totalOut := cencMdatOut + mdatSize

		reqStart, reqEnd, hasRange, satisfiable := parseCENCRange(request.Header.Get("Range"), totalOut)
		if !satisfiable {
			writer.Header().Set("Content-Range", fmt.Sprintf("bytes */%d", totalOut))
			writer.WriteHeader(http.StatusRequestedRangeNotSatisfiable)
			return
		}

		failCENC := func(reason string) {
			cencPlatformLog("failed session=" + session.diagnosticID + " error=" + reason)
			stream.nativeLog(info, "cenc_decrypt_failed", asset.address, "reason="+reason, 0, "video/mp4")
			http.Error(writer, "CENC 解密失败", http.StatusBadGateway)
		}

		// mdat 区间必须在写响应头之前完成拉取与解密：上游失败/短响应时返回 502，
		// 绝不能在已 flush 206/Content-Length 后向播放器输出零填充字节。
		var mdatPlain []byte
		var decryptedSamples, decryptedBytes int64
		if reqEnd > cencMdatOut && request.Method == http.MethodGet {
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
			if fetchMin < 0 {
				failCENC("mdat_no_sample")
				return
			}
			origFetchStart := cencMdatOrig + fetchMin
			origFetchEnd := cencMdatOrig + fetchMax
			// asset.address 已在本请求上方的透传探测中成功构造请求，此处不会再失败。
			mdatReq, _ := http.NewRequestWithContext(ctx, http.MethodGet, asset.address, nil)
			mdatReq.Header.Set("User-Agent", userAgent)
			mdatReq.Header.Set("Referer", session.referer)
			mdatReq.Header.Set("Range", fmt.Sprintf("bytes=%d-%d", origFetchStart, origFetchEnd-1))
			mdatResp, err := stream.nativeRequest(mdatReq)
			if err != nil {
				failCENC("mdat_fetch:" + nativeStreamError(err))
				return
			}
			mdatBytes, readErr := io.ReadAll(mdatResp.Body)
			mdatResp.Body.Close()
			if readErr != nil {
				failCENC("mdat_read:" + nativeStreamError(readErr))
				return
			}
			if mdatResp.StatusCode != http.StatusOK && mdatResp.StatusCode != http.StatusPartialContent {
				failCENC(fmt.Sprintf("mdat_upstream_status=%d", mdatResp.StatusCode))
				return
			}
			// 200 表示上游忽略 Range 返回整文件，裁出请求区间；206 直接按区间体使用
			if mdatResp.StatusCode == http.StatusOK {
				if int64(len(mdatBytes)) < origFetchEnd {
					failCENC("mdat_short_body")
					return
				}
				mdatBytes = mdatBytes[origFetchStart:origFetchEnd]
			}
			if int64(len(mdatBytes)) < fetchMax-fetchMin {
				failCENC("mdat_short_body")
				return
			}
			out := make([]byte, relEnd-relStart)
			var decryptErr error
			for _, track := range idx.tracks {
				for _, s := range track.samples {
					sEnd := s.offset + s.size
					if sEnd <= relStart || s.offset >= relEnd {
						continue
					}
					// fetch 窗口由重叠 sample 的最小/最大偏移计算，且上方已校验响应体
					// 长度 >= fetchMax-fetchMin，sample 切片必在 mdatBytes 范围内。
					sampleOffInFetch := s.offset - fetchMin
					sampleData := mdatBytes[sampleOffInFetch : sampleOffInFetch+s.size]
					plain, dErr := decryptSample(sampleData, s.iv, idx.key)
					if dErr != nil {
						decryptErr = dErr
						break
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
				if decryptErr != nil {
					break
				}
			}
			if decryptErr != nil {
				failCENC("mdat_decrypt:" + decryptErr.Error())
				return
			}
			mdatPlain = out
		}

		// 上游数据已就绪，开始写响应头与响应体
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

		// header 区间（ftyp + 剥离后 moov）
		if reqStart < cencMdatOut {
			hEnd := reqEnd
			if hEnd > cencMdatOut {
				hEnd = cencMdatOut
			}
			_, _ = writer.Write(cencHeader[reqStart:hEnd])
		}
		// mdat 明文字节
		if mdatPlain != nil {
			_, _ = writer.Write(mdatPlain)
		}
		if decryptedSamples > 0 {
			serves := session.cencServes.Add(1)
			samplesTotal := session.cencSamples.Add(decryptedSamples)
			bytesTotal := session.cencBytes.Add(decryptedBytes)
			cencPlatformLog(fmt.Sprintf("decrypt session=%s req=%d range=%d-%d samples=%d cum_samples=%d cum_bytes=%d",
				session.diagnosticID, serves, reqStart, reqEnd, decryptedSamples, samplesTotal, bytesTotal))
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

// parseCENCRange 按 RFC 7233 解析单个 bytes 区间并映射到输出文件的半开区间 [start,end)。
// 返回值：
//   - hasRange=false：无 Range 头或头畸形（无法解析出任一合法边界），按全量 200 处理
//   - hasRange=true, satisfiable=true：合法区间（含 bytes=N- 开区间、bytes=-N 后缀区间）
//   - satisfiable=false：区间起点越过文件末尾，调用方应返回 416
//
// 多区间（逗号分隔）只取首个；不支持 multipart/byteranges。
func parseCENCRange(rangeHeader string, total int64) (start, end int64, hasRange, satisfiable bool) {
	const prefix = "bytes="
	if rangeHeader == "" || !strings.HasPrefix(rangeHeader, prefix) {
		return 0, total, false, true
	}
	spec := strings.TrimSpace(strings.TrimPrefix(rangeHeader, prefix))
	if comma := strings.IndexByte(spec, ','); comma >= 0 {
		spec = strings.TrimSpace(spec[:comma])
	}
	dash := strings.IndexByte(spec, '-')
	if dash < 0 {
		return 0, total, false, true
	}
	startStr := strings.TrimSpace(spec[:dash])
	endStr := strings.TrimSpace(spec[dash+1:])
	switch {
	case startStr == "" && endStr == "":
		return 0, total, false, true
	case startStr == "":
		// 后缀区间 bytes=-N：输出末尾 N 字节；N<=0 视为畸形
		n, err := strconv.ParseInt(endStr, 10, 64)
		if err != nil || n <= 0 {
			return 0, total, false, true
		}
		if n > total {
			n = total
		}
		return total - n, total, true, true
	default:
		first, err := strconv.ParseInt(startStr, 10, 64)
		if err != nil || first < 0 {
			return 0, total, false, true
		}
		if first >= total {
			return 0, 0, true, false
		}
		last := total - 1 // bytes=N- 开区间
		if endStr != "" {
			if v, err := strconv.ParseInt(endStr, 10, 64); err == nil && v >= first {
				last = v
			}
		}
		if last >= total {
			last = total - 1
		}
		return first, last + 1, true, true
	}
}

// parseContentRangeSpan 解析 Content-Range 响应头的 "bytes start-end/total" 区间。
// 仅用于在缺失 Content-Length 时校验 prepare 头部响应体的完整性；无法解析时 ok=false。
func parseContentRangeSpan(contentRange string) (start, end int64, ok bool) {
	const prefix = "bytes "
	if !strings.HasPrefix(contentRange, prefix) {
		return 0, 0, false
	}
	spec := strings.TrimPrefix(contentRange, prefix)
	if i := strings.IndexByte(spec, '/'); i >= 0 {
		spec = spec[:i]
	}
	dash := strings.IndexByte(spec, '-')
	if dash < 0 {
		return 0, 0, false
	}
	s, errS := strconv.ParseInt(strings.TrimSpace(spec[:dash]), 10, 64)
	e, errE := strconv.ParseInt(strings.TrimSpace(spec[dash+1:]), 10, 64)
	if errS != nil || errE != nil || e < s {
		return 0, 0, false
	}
	return s, e, true
}
