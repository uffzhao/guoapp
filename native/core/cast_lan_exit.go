package core

// 局域网投屏媒体出口（Task 10）：默认关闭，与仅绑 loopback 的 nativeStreamServer
// 完全隔离。开启后在 0.0.0.0 上监听，每个投屏授权发放独立的随机 cast token，
// 凭 token 反代到既有的 loopback 明文媒体 URL；无 token / 令牌无效 / 越权一律 403。
// 该文件为纯增量：不改动 mp4_cenc.go、app_stream.go 的会话与解密逻辑，
// 没有任何调用方显式启动时，运行时不暴露任何局域网端口。

import (
	"crypto/rand"
	"crypto/subtle"
	"encoding/hex"
	"errors"
	"net"
	"net/http"
	"net/http/httputil"
	"net/url"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"
)

const castLanBindAddr = "0.0.0.0:0"

// 以下包级变量是系统外部依赖的测试接缝（生产默认值不可变）。
var (
	castLanListIfaces  = defaultCastLanListIfaces
	castLanRouteIPv4   = defaultCastLanRouteIPv4
	castLanRandRead    = rand.Read
	castLanDefaultBind = castLanBindAddr
)

// castLanIface 是参与投屏源地址选择的网络接口快照（名称 + IPv4 列表）。
type castLanIface struct {
	Name string
	IPs  []net.IP
}

// castLanPhysicalIfaceName 匹配物理 Wi-Fi/有线接口：Apple 平台 en0..enN，
// Android wlan0.. / eth0..。
var castLanPhysicalIfaceName = regexp.MustCompile(`^(?:en|wlan|eth)\d+$`)

// castLanDeniedIfacePrefixes 是虚拟/隧道/蜂窝/热点接口的名称前缀，这些接口
// 上的地址对同 Wi-Fi 电视不可达，绝不能作为投屏源地址。
var castLanDeniedIfacePrefixes = []string{
	"lo", "utun", "tun", "tap", "ppp", "pdp_ip", "awdl", "llw",
	"bridge", "ap", "rmnet", "dummy", "vlan", "anpi", "stf", "gif",
	"p2p", "vmenet",
}

// defaultCastLanListIfaces 枚举当前 UP、非 loopback 且至少携带一个 IPv4 的
// 网络接口。单个接口取址失败时跳过，不影响其余接口。
func defaultCastLanListIfaces() ([]castLanIface, error) {
	nics, err := net.Interfaces()
	if err != nil {
		return nil, err
	}
	out := make([]castLanIface, 0, len(nics))
	for _, nic := range nics {
		if nic.Flags&net.FlagUp == 0 || nic.Flags&net.FlagLoopback != 0 {
			continue
		}
		addrs, err := nic.Addrs()
		if err != nil {
			continue
		}
		ips := make([]net.IP, 0, len(addrs))
		for _, addr := range addrs {
			if ipNet, ok := addr.(*net.IPNet); ok && ipNet.IP.To4() != nil {
				ips = append(ips, ipNet.IP.To4())
			}
		}
		if len(ips) > 0 {
			out = append(out, castLanIface{Name: nic.Name, IPs: ips})
		}
	}
	return out, nil
}

// defaultCastLanRouteIPv4 返回系统默认路由对外通信时实际选用的 IPv4 源地址。
// UDP "拨号"只做路由查表、不发送任何报文，因此不依赖网络可达性，也不触发
// 局域网隐私授权；无路由或沙箱拒绝时返回 ok=false。
func defaultCastLanRouteIPv4() (net.IP, bool) {
	conn, err := net.Dial("udp4", "198.41.0.4:53")
	if err != nil {
		return nil, false
	}
	defer conn.Close()
	udp, ok := conn.LocalAddr().(*net.UDPAddr)
	if !ok || !castLanUsableIPv4(udp.IP) {
		return nil, false
	}
	return udp.IP.To4(), true
}

func castLanUsableIPv4(ip net.IP) bool {
	v4 := ip.To4()
	return v4 != nil &&
		!v4.IsLoopback() &&
		!v4.IsLinkLocalUnicast() &&
		!v4.IsMulticast() &&
		!v4.IsUnspecified()
}

// castLanPrivateIPv4 判断是否为 RFC1918 私网地址（10/8、172.16/12、192.168/16）。
func castLanPrivateIPv4(ip net.IP) bool {
	v4 := ip.To4()
	if v4 == nil {
		return false
	}
	switch {
	case v4[0] == 10:
		return true
	case v4[0] == 172 && v4[1] >= 16 && v4[1] <= 31:
		return true
	case v4[0] == 192 && v4[1] == 168:
		return true
	default:
		return false
	}
}

func castLanDeniedIface(name string) bool {
	for _, prefix := range castLanDeniedIfacePrefixes {
		if strings.HasPrefix(name, prefix) {
			return true
		}
	}
	return false
}

// pickCastLanIPv4 与 Dart 侧 selectPreferredLanIPv4 保持同一策略：物理
// Wi-Fi/有线接口优先于未知接口，同档内 RFC1918 私网优先于公网，同档同类
// 保持 OS 枚举顺序；没有任何可用地址时返回 nil。
func pickCastLanIPv4(ifaces []castLanIface) net.IP {
	var tier1Private, tier1Public, tier2Private, tier2Public net.IP
	for _, iface := range ifaces {
		if castLanDeniedIface(iface.Name) {
			continue
		}
		physical := castLanPhysicalIfaceName.MatchString(iface.Name)
		for _, ip := range iface.IPs {
			if !castLanUsableIPv4(ip) {
				continue
			}
			private := castLanPrivateIPv4(ip)
			switch {
			case physical && private:
				if tier1Private == nil {
					tier1Private = ip
				}
			case physical:
				if tier1Public == nil {
					tier1Public = ip
				}
			case private:
				if tier2Private == nil {
					tier2Private = ip
				}
			default:
				if tier2Public == nil {
					tier2Public = ip
				}
			}
		}
	}
	for _, candidate := range []net.IP{tier1Private, tier1Public, tier2Private, tier2Public} {
		if candidate != nil {
			return candidate.To4()
		}
	}
	return nil
}

type castLanGrant struct {
	target  *url.URL
	proxy   *httputil.ReverseProxy
	created time.Time
}

// castLanExit 是一个带令牌门禁的局域网反向代理出口，全局至多一个实例。
type castLanExit struct {
	mu        sync.Mutex
	bind      string
	listener  net.Listener
	server    *http.Server
	grants    map[string]*castLanGrant
	transport http.RoundTripper
}

func newCastLanExit(bind string) *castLanExit {
	return &castLanExit{
		bind:      bind,
		grants:    map[string]*castLanGrant{},
		transport: http.DefaultTransport.(*http.Transport).Clone(),
	}
}

// start 幂等启动监听；重复调用不会产生第二个监听器。
func (exit *castLanExit) start() error {
	exit.mu.Lock()
	defer exit.mu.Unlock()
	if exit.server != nil {
		return nil
	}
	listener, err := net.Listen("tcp", exit.bind)
	if err != nil {
		return errors.New("无法启动局域网投屏出口")
	}
	exit.listener = listener
	server := &http.Server{
		Handler:           http.HandlerFunc(exit.serve),
		ReadHeaderTimeout: 5 * time.Second,
		IdleTimeout:       30 * time.Second,
		MaxHeaderBytes:    16384,
	}
	exit.server = server
	go func() { _ = server.Serve(listener) }()
	return nil
}

// stop 幂等关闭监听器并撤销全部授权；关闭后可再次 start。
func (exit *castLanExit) stop() error {
	exit.mu.Lock()
	server := exit.server
	exit.server = nil
	exit.listener = nil
	exit.grants = map[string]*castLanGrant{}
	exit.mu.Unlock()
	if server == nil {
		return nil
	}
	return server.Close()
}

func (exit *castLanExit) running() bool {
	exit.mu.Lock()
	defer exit.mu.Unlock()
	return exit.server != nil
}

func (exit *castLanExit) port() int {
	exit.mu.Lock()
	defer exit.mu.Unlock()
	if exit.listener == nil {
		return 0
	}
	return exit.listener.Addr().(*net.TCPAddr).Port
}

func (exit *castLanExit) baseURL() string {
	exit.mu.Lock()
	defer exit.mu.Unlock()
	if exit.listener == nil {
		return ""
	}
	return "http://" + exit.listener.Addr().String()
}

// openGrant 为指定 loopback 明文媒体 URL 发放独立随机令牌，返回可投给电视的局域网 URL。
// 授权与目标一一绑定：持有令牌也只能访问发放时登记的精确目标，无法越权其他会话。
func (exit *castLanExit) openGrant(target string) (string, string, error) {
	parsed, err := url.Parse(strings.TrimSpace(target))
	if err != nil || parsed.Host == "" || (parsed.Scheme != "http" && parsed.Scheme != "https") {
		return "", "", errors.New("投屏播放地址无效")
	}
	// HLS 播放列表内的分片地址被改写为 loopback，电视无法回源，本轮明确拒绝。
	if strings.HasSuffix(strings.ToLower(parsed.Path), ".m3u8") {
		return "", "", errors.New("局域网投屏暂不支持播放列表地址")
	}
	tokenBytes := make([]byte, 24)
	if _, err := castLanRandRead(tokenBytes); err != nil {
		return "", "", errors.New("无法生成投屏访问凭证")
	}
	token := hex.EncodeToString(tokenBytes)
	targetCopy := *parsed
	proxy := &httputil.ReverseProxy{
		Director: func(request *http.Request) {
			request.URL.Scheme = targetCopy.Scheme
			request.URL.Host = targetCopy.Host
			request.URL.Path = targetCopy.Path
			request.URL.RawQuery = targetCopy.RawQuery
			request.Host = targetCopy.Host
		},
		Transport: exit.transport,
		ErrorHandler: func(writer http.ResponseWriter, request *http.Request, err error) {
			http.Error(writer, "读取媒体失败，请重试", http.StatusBadGateway)
		},
	}
	exit.mu.Lock()
	defer exit.mu.Unlock()
	if exit.server == nil || exit.listener == nil {
		return "", "", errors.New("局域网投屏出口未开启")
	}
	exit.grants[token] = &castLanGrant{target: &targetCopy, proxy: proxy, created: time.Now()}
	return "http://" + exit.listener.Addr().String() + "/cast/" + token + "/media.mp4", token, nil
}

// releaseGrant 撤销令牌；撤销后该令牌立即 403。对未知令牌是幂等 no-op。
func (exit *castLanExit) releaseGrant(token string) {
	exit.mu.Lock()
	delete(exit.grants, token)
	exit.mu.Unlock()
}

// lookup 用恒定时间比较在全部授权中查找令牌，避免比较耗时差异泄漏凭证信息。
func (exit *castLanExit) lookup(token string) *castLanGrant {
	candidate := []byte(token)
	exit.mu.Lock()
	defer exit.mu.Unlock()
	var match *castLanGrant
	for key, grant := range exit.grants {
		if subtle.ConstantTimeCompare(candidate, []byte(key)) == 1 {
			match = grant
		}
	}
	return match
}

func (exit *castLanExit) serve(writer http.ResponseWriter, request *http.Request) {
	if request.Method != http.MethodGet && request.Method != http.MethodHead {
		writer.WriteHeader(http.StatusMethodNotAllowed)
		return
	}
	parts := strings.Split(strings.Trim(request.URL.Path, "/"), "/")
	if len(parts) < 2 || parts[0] != "cast" {
		http.Error(writer, "无权访问", http.StatusForbidden)
		return
	}
	grant := exit.lookup(parts[1])
	if grant == nil {
		http.Error(writer, "无权访问", http.StatusForbidden)
		return
	}
	grant.proxy.ServeHTTP(writer, request)
}

// castLanAdvertiseHost 返回电视回连所用的手机源地址。选择顺序：
// ① 系统路由表实际选路的源地址（UDP 探测不发报文，免疫接口枚举顺序，
// 真机上虚拟隧道地址可能排在 Wi-Fi 前面）；② 接口排名（物理 Wi-Fi/有线
// 优先、RFC1918 优先）；③ 127.0.0.1 兜底，保证 URL 始终可构造。
func castLanAdvertiseHost() string {
	if ip, ok := castLanRouteIPv4(); ok && castLanUsableIPv4(ip) {
		return ip.String()
	}
	if ifaces, err := castLanListIfaces(); err == nil {
		if ip := pickCastLanIPv4(ifaces); ip != nil {
			return ip.String()
		}
	}
	return "127.0.0.1"
}

func (engine *nativeEngine) castLanStart() (map[string]any, error) {
	engine.mu.Lock()
	defer engine.mu.Unlock()
	if engine.castLan != nil && engine.castLan.running() {
		host := castLanAdvertiseHost()
		port := engine.castLan.port()
		return map[string]any{
			"port":      port,
			"addresses": []string{host},
			"url":       "http://" + host + ":" + strconv.Itoa(port),
		}, nil
	}
	exit := newCastLanExit(castLanDefaultBind)
	if err := exit.start(); err != nil {
		return nil, err
	}
	engine.castLan = exit
	host := castLanAdvertiseHost()
	return map[string]any{
		"port":      exit.port(),
		"addresses": []string{host},
		"url":       "http://" + host + ":" + strconv.Itoa(exit.port()),
	}, nil
}

func (engine *nativeEngine) castLanStop() error {
	engine.mu.Lock()
	exit := engine.castLan
	engine.castLan = nil
	engine.mu.Unlock()
	if exit == nil {
		return nil
	}
	return exit.stop()
}

func (engine *nativeEngine) castLanOpen(target string) (map[string]any, error) {
	engine.mu.Lock()
	exit := engine.castLan
	engine.mu.Unlock()
	if exit == nil || !exit.running() {
		return nil, errors.New("局域网投屏出口未开启")
	}
	_, token, err := exit.openGrant(target)
	if err != nil {
		return nil, err
	}
	url := "http://" + castLanAdvertiseHost() + ":" + strconv.Itoa(exit.port()) + "/cast/" + token + "/media.mp4"
	return map[string]any{"url": url, "token": token}, nil
}

func (engine *nativeEngine) castLanRelease(token string) error {
	engine.mu.Lock()
	exit := engine.castLan
	engine.mu.Unlock()
	if exit != nil {
		exit.releaseGrant(token)
	}
	return nil
}
