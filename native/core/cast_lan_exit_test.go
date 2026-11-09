package core

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"
)

// newTestCastLanExit 启动一个绑 loopback 的局域网出口（测试用绑定地址，生产绑 0.0.0.0）。
func newTestCastLanExit(t *testing.T) *castLanExit {
	t.Helper()
	exit := newCastLanExit("127.0.0.1:0")
	if err := exit.start(); err != nil {
		t.Fatalf("start cast lan exit: %v", err)
	}
	t.Cleanup(func() { _ = exit.stop() })
	return exit
}

func TestCastLanExitRejectsRequestsWithoutValidToken(t *testing.T) {
	exit := newTestCastLanExit(t)
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		t.Error("upstream must not be reached without a valid grant")
	}))
	defer upstream.Close()
	if _, _, err := exit.openGrant(upstream.URL + "/video.mp4"); err != nil {
		t.Fatal(err)
	}
	base := exit.baseURL()
	for _, path := range []string{"/", "/cast", "/cast/", "/cast/unknown-token/media.mp4", "/other/path"} {
		resp, err := http.Get(base + path)
		if err != nil {
			t.Fatalf("GET %s: %v", path, err)
		}
		body, _ := io.ReadAll(resp.Body)
		resp.Body.Close()
		if resp.StatusCode != http.StatusForbidden {
			t.Fatalf("GET %s: status=%d want 403, body=%q", path, resp.StatusCode, body)
		}
	}
}

func TestCastLanExitProxiesAuthorizedGrantAndRange(t *testing.T) {
	const payload = "hongguo-cast-lan-plaintext-payload"
	var gotRange string
	var mu sync.Mutex
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		gotRange = r.Header.Get("Range")
		mu.Unlock()
		w.Header().Set("Content-Type", "video/mp4")
		http.ServeContent(w, r, "video.mp4", time.Time{}, strings.NewReader(payload))
	}))
	defer upstream.Close()

	exit := newTestCastLanExit(t)
	lanURL, token, err := exit.openGrant(upstream.URL + "/video.mp4")
	if err != nil {
		t.Fatal(err)
	}
	if token == "" || !strings.Contains(lanURL, "/cast/"+token+"/") {
		t.Fatalf("unexpected lan url %q token %q", lanURL, token)
	}

	// 全量 GET：代理到授权目标，正文一致。
	resp, err := http.Get(lanURL)
	if err != nil {
		t.Fatal(err)
	}
	body, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("status=%d want 200", resp.StatusCode)
	}
	if string(body) != payload {
		t.Fatalf("body=%q want %q", body, payload)
	}

	// Range GET：206 与 Range 头透传到 loopback 目标。
	rangeReq, _ := http.NewRequest(http.MethodGet, lanURL, nil)
	rangeReq.Header.Set("Range", "bytes=4-12")
	rangeResp, err := http.DefaultClient.Do(rangeReq)
	if err != nil {
		t.Fatal(err)
	}
	rangeBody, _ := io.ReadAll(rangeResp.Body)
	rangeResp.Body.Close()
	if rangeResp.StatusCode != http.StatusPartialContent {
		t.Fatalf("range status=%d want 206", rangeResp.StatusCode)
	}
	if string(rangeBody) != payload[4:13] {
		t.Fatalf("range body=%q want %q", rangeBody, payload[4:13])
	}
	mu.Lock()
	if gotRange != "bytes=4-12" {
		t.Fatalf("upstream Range=%q want bytes=4-12", gotRange)
	}
	mu.Unlock()

	// HEAD：无正文但状态正常。
	headReq, _ := http.NewRequest(http.MethodHead, lanURL, nil)
	headResp, err := http.DefaultClient.Do(headReq)
	if err != nil {
		t.Fatal(err)
	}
	headBody, _ := io.ReadAll(headResp.Body)
	headResp.Body.Close()
	if headResp.StatusCode != http.StatusOK || len(headBody) != 0 {
		t.Fatalf("head status=%d body=%d bytes", headResp.StatusCode, len(headBody))
	}
}

func TestCastLanExitGrantsAreIsolatedAndRevocable(t *testing.T) {
	upstreamA := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = io.WriteString(w, "stream-A")
	}))
	defer upstreamA.Close()
	upstreamB := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = io.WriteString(w, "stream-B")
	}))
	defer upstreamB.Close()

	exit := newTestCastLanExit(t)
	urlA, tokenA, err := exit.openGrant(upstreamA.URL + "/a.mp4")
	if err != nil {
		t.Fatal(err)
	}
	_, tokenB, err := exit.openGrant(upstreamB.URL + "/b.mp4")
	if err != nil {
		t.Fatal(err)
	}
	if tokenA == tokenB {
		t.Fatal("cast tokens must be unique per grant")
	}

	// 授权 A 的 token 无论路径如何改写，都只能到达 A 的目标，无法越权访问 B。
	tampered := strings.Replace(urlA, "/media.mp4", "/cast/"+tokenB+"/media.mp4", 1)
	for _, candidate := range []string{urlA, tampered, exit.baseURL() + "/cast/" + tokenA + "/anything/else.mp4"} {
		resp, err := http.Get(candidate)
		if err != nil {
			t.Fatal(err)
		}
		body, _ := io.ReadAll(resp.Body)
		resp.Body.Close()
		if resp.StatusCode != http.StatusOK || string(body) != "stream-A" {
			t.Fatalf("grant isolation broken for %q: status=%d body=%q", candidate, resp.StatusCode, body)
		}
	}

	// 释放后令牌立即失效。
	exit.releaseGrant(tokenA)
	resp, err := http.Get(urlA)
	if err != nil {
		t.Fatal(err)
	}
	io.Copy(io.Discard, resp.Body)
	resp.Body.Close()
	if resp.StatusCode != http.StatusForbidden {
		t.Fatalf("released grant status=%d want 403", resp.StatusCode)
	}
	// 释放不存在的令牌是幂等 no-op。
	exit.releaseGrant("does-not-exist")
}

func TestCastLanExitRejectsNonReadMethods(t *testing.T) {
	exit := newTestCastLanExit(t)
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		t.Error("upstream must not be reached by POST")
	}))
	defer upstream.Close()
	lanURL, _, err := exit.openGrant(upstream.URL + "/video.mp4")
	if err != nil {
		t.Fatal(err)
	}
	resp, err := http.Post(lanURL, "text/plain", strings.NewReader("x"))
	if err != nil {
		t.Fatal(err)
	}
	io.Copy(io.Discard, resp.Body)
	resp.Body.Close()
	if resp.StatusCode != http.StatusMethodNotAllowed {
		t.Fatalf("POST status=%d want 405", resp.StatusCode)
	}
}

func TestCastLanExitStartStopLifecycle(t *testing.T) {
	exit := newCastLanExit("127.0.0.1:0")
	if exit.running() {
		t.Fatal("fresh exit must not be running")
	}
	if err := exit.start(); err != nil {
		t.Fatal(err)
	}
	addr := exit.listener.Addr().String()
	if !exit.running() {
		t.Fatal("exit should be running after start")
	}
	// 重复 start 幂等，不产生第二个监听。
	if err := exit.start(); err != nil {
		t.Fatalf("idempotent start: %v", err)
	}
	if exit.listener.Addr().String() != addr {
		t.Fatal("second start must not replace the listener")
	}
	if err := exit.stop(); err != nil {
		t.Fatal(err)
	}
	if exit.running() {
		t.Fatal("exit should be stopped")
	}
	if conn, err := net.DialTimeout("tcp", addr, 200*time.Millisecond); err == nil {
		conn.Close()
		t.Fatal("listener still accepting after stop")
	}
	// 重复 stop 幂等；stop 后可重新 start。
	if err := exit.stop(); err != nil {
		t.Fatalf("idempotent stop: %v", err)
	}
	if err := exit.start(); err != nil {
		t.Fatalf("restart: %v", err)
	}
	if !exit.running() {
		t.Fatal("exit should run again after restart")
	}
	if err := exit.stop(); err != nil {
		t.Fatal(err)
	}
}

func TestCastLanExitOpenGrantValidation(t *testing.T) {
	exit := newTestCastLanExit(t)
	for _, target := range []string{
		"",
		"://bad-url",
		"ftp://127.0.0.1/video.mp4",
		"http://192.0.2.10/playlist.m3u8",
		"https://192.0.2.10/master.M3U8",
	} {
		if _, _, err := exit.openGrant(target); err == nil {
			t.Fatalf("target %q should be rejected", target)
		}
	}
	// 未启动的出口不能发放授权。
	idle := newCastLanExit("127.0.0.1:0")
	if _, _, err := idle.openGrant("http://127.0.0.1/video.mp4"); err == nil {
		t.Fatal("open grant on idle exit must fail")
	}
	// 连续发放的令牌随机且唯一。
	seen := map[string]bool{}
	for i := 0; i < 16; i++ {
		_, token, err := exit.openGrant(fmt.Sprintf("http://127.0.0.1/%d.mp4", i))
		if err != nil {
			t.Fatal(err)
		}
		if len(token) != 48 || seen[token] { // 24 随机字节 hex
			t.Fatalf("bad or duplicated token %q", token)
		}
		seen[token] = true
	}
}

func TestCastLanExitUpstreamFailureReturnsBadGateway(t *testing.T) {
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {}))
	upstream.Close() // 提前关闭：代理目标不可达。
	exit := newTestCastLanExit(t)
	lanURL, _, err := exit.openGrant(upstream.URL + "/video.mp4")
	if err != nil {
		t.Fatal(err)
	}
	resp, err := http.Get(lanURL)
	if err != nil {
		t.Fatal(err)
	}
	io.Copy(io.Discard, resp.Body)
	resp.Body.Close()
	if resp.StatusCode != http.StatusBadGateway {
		t.Fatalf("status=%d want 502", resp.StatusCode)
	}
}

func TestCastLanExitConcurrentGrantsAndRequests(t *testing.T) {
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "video/mp4")
		_, _ = io.WriteString(w, "concurrent-cast-bytes")
	}))
	defer upstream.Close()
	exit := newTestCastLanExit(t)

	var wg sync.WaitGroup
	for i := 0; i < 8; i++ {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			lanURL, token, err := exit.openGrant(fmt.Sprintf("%s/v%d.mp4", upstream.URL, i))
			if err != nil {
				t.Errorf("open grant: %v", err)
				return
			}
			for j := 0; j < 5; j++ {
				resp, err := http.Get(lanURL)
				if err != nil {
					t.Errorf("get: %v", err)
					return
				}
				body, _ := io.ReadAll(resp.Body)
				resp.Body.Close()
				if resp.StatusCode != http.StatusOK || string(body) != "concurrent-cast-bytes" {
					t.Errorf("unexpected status=%d body=%q", resp.StatusCode, body)
					return
				}
				if resp, err := http.Get(exit.baseURL() + "/cast/forged/media.mp4"); err == nil {
					io.Copy(io.Discard, resp.Body)
					resp.Body.Close()
				}
			}
			exit.releaseGrant(token)
		}(i)
	}
	wg.Wait()
}

func TestCastLanExitIdleGuardsAndListenFailure(t *testing.T) {
	idle := newCastLanExit("127.0.0.1:0")
	if idle.port() != 0 || idle.baseURL() != "" {
		t.Fatal("idle exit must report zero port and empty base url")
	}
	broken := newCastLanExit("127.0.0.1:99999") // 端口越界，监听必失败
	if err := broken.start(); err == nil {
		_ = broken.stop()
		t.Fatal("invalid bind must fail")
	}
	if broken.running() {
		t.Fatal("failed start must not leave a running exit")
	}
}

func TestCastLanExitOpenGrantRandFailure(t *testing.T) {
	exit := newTestCastLanExit(t)
	original := castLanRandRead
	defer func() { castLanRandRead = original }()
	castLanRandRead = func([]byte) (int, error) { return 0, errors.New("rng unavailable") }
	if _, _, err := exit.openGrant("http://127.0.0.1/v.mp4"); err == nil {
		t.Fatal("rand failure must reject grant creation")
	}
}

func TestNativeCastLanStartFailureLeavesNoExit(t *testing.T) {
	engine, err := newNativeEngine(t.TempDir(), "")
	if err != nil {
		t.Fatal(err)
	}
	original := castLanDefaultBind
	defer func() { castLanDefaultBind = original }()
	castLanDefaultBind = "127.0.0.1:99999"
	if _, err := engine.castLanStart(); err == nil {
		t.Fatal("listen failure must surface to caller")
	}
	engine.mu.Lock()
	leaked := engine.castLan != nil
	engine.mu.Unlock()
	if leaked {
		t.Fatal("failed start must not register an exit")
	}
	if err := engine.castLanStop(); err != nil {
		t.Fatalf("stop after failed start must be a no-op: %v", err)
	}
}

func mustMarshalNativeInput(t *testing.T, input nativeInput) string {
	t.Helper()
	raw, err := json.Marshal(input)
	if err != nil {
		t.Fatal(err)
	}
	return string(raw)
}

func TestCastLanAdvertiseHostSelection(t *testing.T) {
	// 存在非 loopback IPv4 时取首个。
	original := castLanInterfaceAddrs
	defer func() { castLanInterfaceAddrs = original }()
	castLanInterfaceAddrs = func() ([]net.Addr, error) {
		return []net.Addr{
			&net.IPNet{IP: net.ParseIP("127.0.0.1")},
			&net.IPNet{IP: net.ParseIP("::1")},
			&net.IPNet{IP: net.ParseIP("192.168.7.21")},
			&net.IPNet{IP: net.ParseIP("fe80::1")},
		}, nil
	}
	if host := castLanAdvertiseHost(); host != "192.168.7.21" {
		t.Fatalf("advertise host=%q want 192.168.7.21", host)
	}
	// 只有 loopback 时回退 127.0.0.1，保证出口 URL 始终可构造。
	castLanInterfaceAddrs = func() ([]net.Addr, error) {
		return []net.Addr{&net.IPNet{IP: net.ParseIP("127.0.0.1")}}, nil
	}
	if host := castLanAdvertiseHost(); host != "127.0.0.1" {
		t.Fatalf("fallback host=%q want 127.0.0.1", host)
	}
}

func TestNativeCastLanExitDispatchAndTokenGate(t *testing.T) {
	// 宿主沙箱禁止自连局域网 IP（实测 EOF）；主机侧用 loopback 通告地址验证
	// 令牌门禁与 FFI 信封，0.0.0.0 监听的真实电视回连留待真机（TR-10.2）。
	originalAddrs := castLanInterfaceAddrs
	defer func() { castLanInterfaceAddrs = originalAddrs }()
	castLanInterfaceAddrs = func() ([]net.Addr, error) {
		return []net.Addr{&net.IPNet{IP: net.ParseIP("127.0.0.1")}}, nil
	}
	// NativeRequest 走全局 engine，先经 initialize 建立（幂等）。
	initRaw := NativeRequest(mustMarshalNativeInput(t, nativeInput{Action: "initialize", Directory: t.TempDir()}))
	var initEnvelope struct {
		OK bool `json:"ok"`
	}
	if err := json.Unmarshal([]byte(initRaw), &initEnvelope); err != nil || !initEnvelope.OK {
		t.Fatalf("initialize failed: %s", initRaw)
	}
	// 出口未启动：open 返回中文错误信封，release/stop 为幂等 no-op。
	var failEnvelope map[string]any
	if err := json.Unmarshal([]byte(NativeRequest(mustMarshalNativeInput(t, nativeInput{Action: "castLanOpen", TargetURL: "http://127.0.0.1/v.mp4"}))), &failEnvelope); err != nil {
		t.Fatal(err)
	}
	if failEnvelope["ok"] != false {
		t.Fatalf("expected ok=false, got %v", failEnvelope)
	}
	if raw := NativeRequest(mustMarshalNativeInput(t, nativeInput{Action: "castLanRelease", CastToken: "ghost"})); !strings.Contains(raw, `"ok":true`) {
		t.Fatalf("idle castLanRelease: %s", raw)
	}
	if raw := NativeRequest(mustMarshalNativeInput(t, nativeInput{Action: "castLanStop"})); !strings.Contains(raw, `"ok":true`) {
		t.Fatalf("idle castLanStop: %s", raw)
	}

	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "video/mp4")
		_, _ = io.WriteString(w, "dispatch-cast-bytes")
	}))
	defer upstream.Close()

	startRaw := NativeRequest(mustMarshalNativeInput(t, nativeInput{Action: "castLanStart"}))
	var startEnvelope struct {
		OK   bool `json:"ok"`
		Data struct {
			Port      int      `json:"port"`
			Addresses []string `json:"addresses"`
			URL       string   `json:"url"`
		} `json:"data"`
	}
	if err := json.Unmarshal([]byte(startRaw), &startEnvelope); err != nil || !startEnvelope.OK {
		t.Fatalf("castLanStart failed: %s", startRaw)
	}
	if startEnvelope.Data.Port <= 0 || startEnvelope.Data.URL == "" {
		t.Fatalf("bad start payload: %+v", startEnvelope.Data)
	}
	// 重复 start 幂等，端口不变。
	againRaw := NativeRequest(mustMarshalNativeInput(t, nativeInput{Action: "castLanStart"}))
	var againEnvelope struct {
		OK   bool `json:"ok"`
		Data struct {
			Port int `json:"port"`
		} `json:"data"`
	}
	if err := json.Unmarshal([]byte(againRaw), &againEnvelope); err != nil || !againEnvelope.OK || againEnvelope.Data.Port != startEnvelope.Data.Port {
		t.Fatalf("idempotent start broken: %s", againRaw)
	}

	openRaw := NativeRequest(mustMarshalNativeInput(t, nativeInput{Action: "castLanOpen", TargetURL: upstream.URL + "/video.mp4"}))
	var openEnvelope struct {
		OK   bool `json:"ok"`
		Data struct {
			URL   string `json:"url"`
			Token string `json:"token"`
		} `json:"data"`
	}
	if err := json.Unmarshal([]byte(openRaw), &openEnvelope); err != nil || !openEnvelope.OK {
		t.Fatalf("castLanOpen failed: %s", openRaw)
	}
	if openEnvelope.Data.Token == "" || !strings.Contains(openEnvelope.Data.URL, "/cast/"+openEnvelope.Data.Token+"/") {
		t.Fatalf("bad open payload: %+v", openEnvelope.Data)
	}
	// 非法目标（HLS 播放列表）经 FFI 同样被拒。
	if bad := NativeRequest(mustMarshalNativeInput(t, nativeInput{Action: "castLanOpen", TargetURL: "http://127.0.0.1/master.m3u8"})); strings.Contains(bad, `"ok":true`) {
		t.Fatalf("m3u8 target should be rejected: %s", bad)
	}

	// 有效令牌：200 且正文来自 loopback 目标。
	resp, err := http.Get(openEnvelope.Data.URL)
	if err != nil {
		t.Fatal(err)
	}
	body, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	if resp.StatusCode != http.StatusOK || string(body) != "dispatch-cast-bytes" {
		t.Fatalf("authorized GET status=%d body=%q", resp.StatusCode, body)
	}
	// 无令牌：403。
	base := openEnvelope.Data.URL[:strings.Index(openEnvelope.Data.URL, "/cast/")]
	forbidden, err := http.Get(base + "/")
	if err != nil {
		t.Fatal(err)
	}
	io.Copy(io.Discard, forbidden.Body)
	forbidden.Body.Close()
	if forbidden.StatusCode != http.StatusForbidden {
		t.Fatalf("unauthorized GET status=%d want 403", forbidden.StatusCode)
	}

	// 释放后 403；再 stop，端口关闭。
	if raw := NativeRequest(mustMarshalNativeInput(t, nativeInput{Action: "castLanRelease", CastToken: openEnvelope.Data.Token})); !strings.Contains(raw, `"ok":true`) {
		t.Fatalf("castLanRelease failed: %s", raw)
	}
	released, err := http.Get(openEnvelope.Data.URL)
	if err != nil {
		t.Fatal(err)
	}
	io.Copy(io.Discard, released.Body)
	released.Body.Close()
	if released.StatusCode != http.StatusForbidden {
		t.Fatalf("after release status=%d want 403", released.StatusCode)
	}
	if raw := NativeRequest(mustMarshalNativeInput(t, nativeInput{Action: "castLanStop"})); !strings.Contains(raw, `"ok":true`) {
		t.Fatalf("castLanStop failed: %s", raw)
	}
	if conn, err := net.DialTimeout("tcp", fmt.Sprintf("127.0.0.1:%d", startEnvelope.Data.Port), 200*time.Millisecond); err == nil {
		conn.Close()
		t.Fatal("lan exit still accepting after castLanStop")
	}
	// 再次 stop 幂等成功。
	if raw := NativeRequest(mustMarshalNativeInput(t, nativeInput{Action: "castLanStop"})); !strings.Contains(raw, `"ok":true`) {
		t.Fatalf("idempotent castLanStop: %s", raw)
	}
}
