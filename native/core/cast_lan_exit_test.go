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

func TestPickCastLanIPv4Ranking(t *testing.T) {
	// 真机布局（TR-20.5）：虚拟接口的 192.168.50.21 枚举在 en0 之前，
	// 排名仍必须选中真实 Wi-Fi 地址 10.3.71.144。
	deviceLayout := []castLanIface{
		{Name: "utun4", IPs: []net.IP{net.ParseIP("192.168.50.21")}},
		{Name: "en0", IPs: []net.IP{net.ParseIP("10.3.71.144")}},
		{Name: "pdp_ip0", IPs: []net.IP{net.ParseIP("100.64.10.2")}},
	}
	if got := pickCastLanIPv4(deviceLayout); got == nil || got.String() != "10.3.71.144" {
		t.Fatalf("device layout picked %v, want 10.3.71.144", got)
	}

	// 物理接口上的 loopback / link-local 地址被跳过。
	if got := pickCastLanIPv4([]castLanIface{{
		Name: "en0",
		IPs: []net.IP{
			net.ParseIP("127.0.0.1"),
			net.ParseIP("169.254.17.9"),
			net.ParseIP("192.168.8.31"),
		},
	}}); got == nil || got.String() != "192.168.8.31" {
		t.Fatalf("usable filter picked %v, want 192.168.8.31", got)
	}

	// Android：wlan0/eth0 优先于蜂窝与隧道接口。
	androidLayout := []castLanIface{
		{Name: "rmnet_data0", IPs: []net.IP{net.ParseIP("10.0.0.9")}},
		{Name: "wlan0", IPs: []net.IP{net.ParseIP("192.168.1.7")}},
		{Name: "tun0", IPs: []net.IP{net.ParseIP("172.16.4.4")}},
	}
	if got := pickCastLanIPv4(androidLayout); got == nil || got.String() != "192.168.1.7" {
		t.Fatalf("android layout picked %v, want 192.168.1.7", got)
	}
	if got := pickCastLanIPv4([]castLanIface{
		{Name: "eth0", IPs: []net.IP{net.ParseIP("192.168.2.18")}},
		{Name: "pdp_ip0", IPs: []net.IP{net.ParseIP("10.1.1.1")}},
	}); got == nil || got.String() != "192.168.2.18" {
		t.Fatalf("ethernet layout picked %v, want 192.168.2.18", got)
	}

	// 同一物理接口上公网地址与私网地址并存：RFC1918 优先。
	if got := pickCastLanIPv4([]castLanIface{{
		Name: "en0",
		IPs:  []net.IP{net.ParseIP("203.0.113.7"), net.ParseIP("192.168.1.2")},
	}}); got == nil || got.String() != "192.168.1.2" {
		t.Fatalf("private preference picked %v, want 192.168.1.2", got)
	}

	// 没有物理档接口时，未知但可用的接口仍是第二档候选。
	if got := pickCastLanIPv4([]castLanIface{
		{Name: "custom0", IPs: []net.IP{net.ParseIP("10.44.2.9")}},
	}); got == nil || got.String() != "10.44.2.9" {
		t.Fatalf("tier-two fallback picked %v, want 10.44.2.9", got)
	}

	// 全部为虚拟/环回接口或地址列表为空时返回 nil。
	if got := pickCastLanIPv4([]castLanIface{
		{Name: "utun0", IPs: []net.IP{net.ParseIP("192.168.50.21")}},
		{Name: "awdl0", IPs: []net.IP{net.ParseIP("169.254.5.5")}},
		{Name: "lo0", IPs: []net.IP{net.ParseIP("127.0.0.1")}},
		{Name: "en0", IPs: nil},
	}); got != nil {
		t.Fatalf("denied-only layout picked %v, want nil", got)
	}
	if got := pickCastLanIPv4(nil); got != nil {
		t.Fatalf("empty layout picked %v, want nil", got)
	}

	// 同档同类候选保持 OS 枚举顺序。
	ordered := []castLanIface{
		{Name: "en0", IPs: []net.IP{net.ParseIP("192.168.1.10")}},
		{Name: "en1", IPs: []net.IP{net.ParseIP("192.168.1.11")}},
	}
	if got := pickCastLanIPv4(ordered); got == nil || got.String() != "192.168.1.10" {
		t.Fatalf("order tie picked %v, want 192.168.1.10", got)
	}

	// 第二档公网地址（非物理接口上的公网 IPv4）走 tier2Public 兜底。
	if got := pickCastLanIPv4([]castLanIface{
		{Name: "custom0", IPs: []net.IP{net.ParseIP("203.0.113.9")}},
	}); got == nil || got.String() != "203.0.113.9" {
		t.Fatalf("tier2 public fallback picked %v, want 203.0.113.9", got)
	}
}

func TestCastLanPrivateIPv4Classification(t *testing.T) {
	// RFC1918 三个私网段均判 true。
	for _, ip := range []string{"10.0.0.1", "172.16.0.1", "172.31.255.254", "192.168.1.1"} {
		if !castLanPrivateIPv4(net.ParseIP(ip)) {
			t.Fatalf("%s should be private", ip)
		}
	}
	// 公网地址判 false。
	for _, ip := range []string{"8.8.8.8", "203.0.113.1", "172.32.0.1"} {
		if castLanPrivateIPv4(net.ParseIP(ip)) {
			t.Fatalf("%s should not be private", ip)
		}
	}
	// IPv6 地址 To4() 为 nil，判 false。
	if castLanPrivateIPv4(net.ParseIP("fe80::1")) {
		t.Fatal("ipv6 link-local should not be classified as private ipv4")
	}
}

func TestCastLanAdvertiseHostSelection(t *testing.T) {
	originalRoute := castLanRouteIPv4
	originalList := castLanListIfaces
	defer func() {
		castLanRouteIPv4 = originalRoute
		castLanListIfaces = originalList
	}()

	deviceLayout := []castLanIface{
		{Name: "utun4", IPs: []net.IP{net.ParseIP("192.168.50.21")}},
		{Name: "en0", IPs: []net.IP{net.ParseIP("10.3.71.144")}},
	}

	// 路由源存在时优先于一切枚举结果（系统路由表的真实选路，免疫枚举顺序）。
	castLanRouteIPv4 = func() (net.IP, bool) { return net.ParseIP("10.3.71.144"), true }
	castLanListIfaces = func() ([]castLanIface, error) { return deviceLayout, nil }
	if host := castLanAdvertiseHost(); host != "10.3.71.144" {
		t.Fatalf("route source host=%q want 10.3.71.144", host)
	}

	// 路由探测不可用 → 接口排名兜底，虚拟接口排在前面也选中 en0。
	castLanRouteIPv4 = func() (net.IP, bool) { return nil, false }
	if host := castLanAdvertiseHost(); host != "10.3.71.144" {
		t.Fatalf("ranked host=%q want 10.3.71.144", host)
	}

	// 枚举报错且无路由源 → 127.0.0.1 兜底，保证出口 URL 始终可构造。
	castLanListIfaces = func() ([]castLanIface, error) {
		return nil, errors.New("iface enumeration denied")
	}
	if host := castLanAdvertiseHost(); host != "127.0.0.1" {
		t.Fatalf("error fallback host=%q want 127.0.0.1", host)
	}

	// 只有 loopback 接口 → 127.0.0.1 兜底。
	castLanListIfaces = func() ([]castLanIface, error) {
		return []castLanIface{{Name: "lo0", IPs: []net.IP{net.ParseIP("127.0.0.1")}}}, nil
	}
	if host := castLanAdvertiseHost(); host != "127.0.0.1" {
		t.Fatalf("loopback-only host=%q want 127.0.0.1", host)
	}

	// 路由源返回 loopback 等不可用地址时视为无效，继续走排名兜底。
	castLanRouteIPv4 = func() (net.IP, bool) { return net.ParseIP("127.0.0.1"), true }
	castLanListIfaces = func() ([]castLanIface, error) { return deviceLayout, nil }
	if host := castLanAdvertiseHost(); host != "10.3.71.144" {
		t.Fatalf("invalid route source host=%q want 10.3.71.144", host)
	}
}

func TestCastLanDefaultSeamsSmoke(t *testing.T) {
	// 宿主环境冒烟：默认接缝不 panic；路由源要么给出可用 IPv4，要么明确 false。
	if ip, ok := defaultCastLanRouteIPv4(); ok {
		if ip.To4() == nil || ip.IsLoopback() || ip.IsLinkLocalUnicast() || ip.IsUnspecified() {
			t.Fatalf("default route source returned unusable ip=%v", ip)
		}
	}
	ifaces, err := defaultCastLanListIfaces()
	if err != nil {
		t.Fatalf("default interface lister error: %v", err)
	}
	for _, iface := range ifaces {
		if iface.Name == "" || len(iface.IPs) == 0 {
			t.Fatalf("default lister returned empty entry: %+v", iface)
		}
		for _, ip := range iface.IPs {
			if ip.To4() == nil {
				t.Fatalf("default lister returned non-IPv4 address %v on %s", ip, iface.Name)
			}
		}
	}
}

func TestNativeCastLanExitDispatchAndTokenGate(t *testing.T) {
	// 宿主沙箱禁止自连局域网 IP（实测 EOF）；主机侧固定 loopback 通告地址验证
	// 令牌门禁与 FFI 信封，0.0.0.0 监听的真实电视回连留待真机（TR-10.2）。
	originalRoute := castLanRouteIPv4
	originalList := castLanListIfaces
	defer func() {
		castLanRouteIPv4 = originalRoute
		castLanListIfaces = originalList
	}()
	castLanRouteIPv4 = func() (net.IP, bool) { return nil, false }
	castLanListIfaces = func() ([]castLanIface, error) {
		return []castLanIface{{Name: "lo0", IPs: []net.IP{net.ParseIP("127.0.0.1")}}}, nil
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
