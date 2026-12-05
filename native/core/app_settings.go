package core

import (
	"context"
	"crypto/tls"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"
)

const resourceSettingsMaxBytes = 131072

type proxySourceKey struct{}

func withProxySource(ctx context.Context, source string) context.Context {
	source = canonicalProviderSource(strings.TrimSpace(source))
	if ctx == nil || source == "" {
		return ctx
	}
	if current, _ := ctx.Value(proxySourceKey{}).(string); current == source {
		return ctx
	}
	return context.WithValue(ctx, proxySourceKey{}, source)
}

func proxySourceFromContext(ctx context.Context) string {
	if ctx == nil {
		return ""
	}
	source, _ := ctx.Value(proxySourceKey{}).(string)
	return source
}

type nativeResourceSettings struct {
	ProxyMode           string            `json:"proxyMode"`
	ProxyURL            string            `json:"proxyUrl"`
	SourceProxyModes    map[string]string `json:"sourceProxyModes,omitempty"`
	CatalogConcurrency  int               `json:"catalogConcurrency"`
	CatalogIntervalMS   int               `json:"catalogIntervalMs"`
	DownloadConcurrency int               `json:"downloadConcurrency"`
	DownloadBySource    bool              `json:"downloadBySource"`
	Warning             string            `json:"warning,omitempty"`
	SystemProxyStatus   string            `json:"systemProxyStatus,omitempty"`
}

func defaultResourceSettings() nativeResourceSettings {
	return nativeResourceSettings{ProxyMode: "auto", CatalogConcurrency: 3, CatalogIntervalMS: 250, DownloadConcurrency: 2}
}

func (settings nativeResourceSettings) validate() error {
	if settings.CatalogConcurrency < 1 || settings.CatalogConcurrency > 6 ||
		settings.CatalogIntervalMS < 0 || settings.CatalogIntervalMS > 5000 ||
		settings.DownloadConcurrency < 1 || settings.DownloadConcurrency > 6 {
		return errors.New("并发应为 1 至 6，请求间隔应为 0 至 5000 毫秒")
	}
	if settings.ProxyMode != "auto" && settings.ProxyMode != "direct" && settings.ProxyMode != "manual" {
		return errors.New("代理模式无效")
	}
	if len(settings.SourceProxyModes) > 512 {
		return errors.New("站源代理设置过多")
	}
	wantsProxy := false
	for source, mode := range settings.SourceProxyModes {
		if mode != "proxy" && mode != "direct" {
			return errors.New("站源代理模式无效")
		}
		if !validProxySourceID(canonicalProviderSource(source)) {
			return errors.New("站源代理设置包含无效站源")
		}
		if mode == "proxy" {
			wantsProxy = true
		}
	}
	if wantsProxy && settings.ProxyURL == "" {
		return errors.New("已有站源设为走代理，请先填写代理地址")
	}
	if settings.ProxyMode == "manual" || settings.ProxyURL != "" {
		if len(settings.ProxyURL) > 2048 {
			return errors.New("代理地址过长")
		}
		parsed, err := url.Parse(settings.ProxyURL)
		if err != nil || parsed.Hostname() == "" || parsed.Fragment != "" || parsed.RawQuery != "" ||
			(parsed.Path != "" && parsed.Path != "/") ||
			(parsed.Scheme != "http" && parsed.Scheme != "https" && parsed.Scheme != "socks5" && parsed.Scheme != "socks5h") {
			return errors.New("请输入有效的 HTTP、HTTPS 或 SOCKS5 代理地址")
		}
		if port := parsed.Port(); port != "" {
			number, err := strconv.Atoi(port)
			if err != nil || number < 1 || number > 65535 {
				return errors.New("代理端口无效")
			}
		}
	}
	return nil
}

func validProxySourceID(source string) bool {
	source = canonicalProviderSource(source)
	if strings.HasPrefix(source, customSourcePrefix) {
		id := strings.TrimPrefix(source, customSourcePrefix)
		if len(id) < 8 || len(id) > 64 {
			return false
		}
		for _, r := range id {
			if (r < '0' || r > '9') && (r < 'a' || r > 'f') {
				return false
			}
		}
		return true
	}
	return isHuangguoProviderSource(source)
}

func compactSourceProxyModes(modes map[string]string) map[string]string {
	if len(modes) == 0 {
		return nil
	}
	clean := make(map[string]string, len(modes))
	for source, mode := range modes {
		source = canonicalProviderSource(source)
		if (mode != "proxy" && mode != "direct") || !validProxySourceID(source) {
			continue
		}
		clean[source] = mode
	}
	if len(clean) == 0 {
		return nil
	}
	return clean
}

type proxyRouter struct {
	mu             sync.RWMutex
	mode           string
	manual         *url.URL
	sources        map[string]string
	system         nativeSystemProxy
	systemRead     time.Time
	systemOverride bool
}

func (router *proxyRouter) proxy(request *http.Request) (*url.URL, error) {
	if request == nil || request.URL == nil {
		return nil, nil
	}
	host := request.URL.Hostname()
	if host == "127.0.0.1" || host == "localhost" || host == "::1" {
		return nil, nil
	}
	router.mu.RLock()
	mode, manual, sources := router.mode, router.manual, router.sources
	router.mu.RUnlock()
	source := proxySourceFromContext(request.Context())
	if source == "" {
		source = providerSourceForURL(request.URL.String())
	}
	switch sources[source] {
	case "direct":
		return nil, nil
	case "proxy":
		if manual == nil || manual.Host == "" {
			return nil, errors.New("该站源已设为走代理，请先在网络代理中填写代理地址")
		}
		return manual, nil
	}
	switch mode {
	case "direct":
		return nil, nil
	case "manual":
		return manual, nil
	}
	return router.systemSettings().resolve(request)
}

func (router *proxyRouter) sourceUsesProxy(source string) bool {
	request, err := http.NewRequest(http.MethodGet, "https://example.com/", nil)
	if err != nil {
		return false
	}
	request = request.WithContext(withProxySource(request.Context(), source))
	proxy, err := router.proxy(request)
	return err != nil || proxy != nil
}

func (engine *nativeEngine) loadResourceSettings() {
	settings := defaultResourceSettings()
	file := filepath.Join(engine.directory, "resource-settings.json")
	info, err := os.Stat(file)
	if err == nil {
		var stored nativeResourceSettings
		if info.Mode().IsRegular() && info.Size() <= resourceSettingsMaxBytes {
			if data, readErr := os.ReadFile(file); readErr == nil && json.Unmarshal(data, &stored) == nil {
				stored.SourceProxyModes = compactSourceProxyModes(stored.SourceProxyModes)
				if stored.validate() == nil {
					settings = stored
				} else {
					settings.Warning = "网络与下载设置无法读取，已使用默认值，请重新保存设置"
				}
			} else {
				settings.Warning = "网络与下载设置无法读取，已使用默认值，请重新保存设置"
			}
		} else {
			settings.Warning = "网络与下载设置无效，已使用默认值，请重新保存设置"
		}
	} else if !os.IsNotExist(err) {
		settings.Warning = "网络与下载设置无法读取，已使用默认值，请重新保存设置"
	}
	engine.settings = settings
	engine.applyResourceSettings(settings)
}

func (engine *nativeEngine) resourceSettings() nativeResourceSettings {
	engine.settingsMu.Lock()
	defer engine.settingsMu.Unlock()
	return engine.resourceSettingsLocked()
}

func (engine *nativeEngine) applyResourceSettings(settings nativeResourceSettings) {
	router := engine.downloader.proxyRouter
	manual, _ := url.Parse(settings.ProxyURL)
	modes := map[string]string{}
	for source, mode := range settings.SourceProxyModes {
		modes[source] = mode
	}
	router.mu.Lock()
	router.mode, router.manual, router.sources = settings.ProxyMode, manual, modes
	router.mu.Unlock()
	limiter := engine.downloader.limiter
	limiter.mu.Lock()
	limiter.concurrency = settings.CatalogConcurrency
	limiter.interval = time.Duration(settings.CatalogIntervalMS) * time.Millisecond
	limiter.notifyLocked()
	limiter.mu.Unlock()
	if engine.downloads != nil {
		engine.downloads.mu.Lock()
		engine.downloads.concurrency = settings.DownloadConcurrency
		engine.downloads.bySource = settings.DownloadBySource
		engine.downloads.scheduleLocked()
		engine.downloads.mu.Unlock()
	}
}

func (engine *nativeEngine) saveResourceSettings(settings nativeResourceSettings) (nativeResourceSettings, error) {
	settings.ProxyURL = strings.TrimSpace(settings.ProxyURL)
	settings.Warning = ""
	settings.SystemProxyStatus = ""
	if settings.SourceProxyModes == nil {
		engine.settingsMu.Lock()
		settings.SourceProxyModes = engine.settings.SourceProxyModes
		engine.settingsMu.Unlock()
	}
	settings.SourceProxyModes = compactSourceProxyModes(settings.SourceProxyModes)
	if err := settings.validate(); err != nil {
		return nativeResourceSettings{}, err
	}
	engine.settingsMu.Lock()
	defer engine.settingsMu.Unlock()
	if err := engine.persistResourceSettingsLocked(settings); err != nil {
		return nativeResourceSettings{}, err
	}
	return settings, nil
}

func (engine *nativeEngine) persistResourceSettingsLocked(settings nativeResourceSettings) error {
	data, err := json.Marshal(settings)
	if err == nil {
		err = nativeDownloadWrite(filepath.Join(engine.directory, "resource-settings.json"), data)
	}
	if err != nil {
		return errors.New("未能保存网络与下载设置，原设置保持不变")
	}
	engine.settings = settings
	engine.applyResourceSettings(settings)
	engine.closeProxyClients()
	return nil
}

func (engine *nativeEngine) closeProxyClients() {
	downloader := engine.downloader
	if downloader == nil {
		return
	}
	if downloader.client != nil {
		downloader.client.CloseIdleConnections()
	}
	if downloader.yeguo != nil && downloader.yeguo.httpClient != nil {
		downloader.yeguo.httpClient.CloseIdleConnections()
	}
	if downloader.thepornyCore != nil {
		downloader.thepornyCore.closeIdleConnections()
	}
}

func (engine *nativeEngine) setSourceProxyMode(source, mode string) (nativeResourceSettings, error) {
	source = canonicalProviderSource(strings.TrimSpace(source))
	mode = strings.TrimSpace(mode)
	if mode == "" {
		mode = "follow"
	}
	if mode != "follow" && mode != "proxy" && mode != "direct" {
		return nativeResourceSettings{}, errors.New("站源代理模式无效")
	}
	if !validProxySourceID(source) || !nativeSourceAvailable(source) {
		return nativeResourceSettings{}, errors.New("站源无效")
	}
	engine.settingsMu.Lock()
	defer engine.settingsMu.Unlock()
	settings := engine.settings
	if settings.ProxyMode == "" {
		settings = defaultResourceSettings()
	}
	settings.SourceProxyModes = compactSourceProxyModes(settings.SourceProxyModes)
	if settings.SourceProxyModes == nil {
		settings.SourceProxyModes = map[string]string{}
	}
	if mode == "follow" {
		delete(settings.SourceProxyModes, source)
	} else {
		settings.SourceProxyModes[source] = mode
	}
	settings.SourceProxyModes = compactSourceProxyModes(settings.SourceProxyModes)
	settings.Warning, settings.SystemProxyStatus = "", ""
	if err := settings.validate(); err != nil {
		return nativeResourceSettings{}, err
	}
	if err := engine.persistResourceSettingsLocked(settings); err != nil {
		return nativeResourceSettings{}, err
	}
	return engine.resourceSettingsLocked(), nil
}

func (engine *nativeEngine) forgetSourceProxyModes(match func(string) bool) {
	engine.settingsMu.Lock()
	defer engine.settingsMu.Unlock()
	if len(engine.settings.SourceProxyModes) == 0 {
		return
	}
	next := map[string]string{}
	changed := false
	for source, mode := range engine.settings.SourceProxyModes {
		if match(source) {
			changed = true
			continue
		}
		next[source] = mode
	}
	if !changed {
		return
	}
	settings := engine.settings
	settings.SourceProxyModes = compactSourceProxyModes(next)
	settings.Warning, settings.SystemProxyStatus = "", ""
	_ = engine.persistResourceSettingsLocked(settings)
}

func (engine *nativeEngine) resourceSettingsLocked() nativeResourceSettings {
	if engine.settings.ProxyMode == "" {
		return defaultResourceSettings()
	}
	settings := engine.settings
	system := engine.downloader.proxyRouter.systemSettings()
	settings.SystemProxyStatus = "自动读取系统静态代理及环境变量"
	if system.PAC && system.HTTP == "" && system.HTTPS == "" {
		settings.SystemProxyStatus = "检测到系统自动代理脚本；请配置手动代理或选择直连"
	} else if system.HTTP != "" || system.HTTPS != "" {
		settings.SystemProxyStatus = "已读取系统静态代理"
	}
	return settings
}

func (engine *nativeEngine) testProxy(ctx context.Context, proxyURL string) (map[string]any, error) {
	proxyURL = strings.TrimSpace(proxyURL)
	probe := defaultResourceSettings()
	probe.ProxyMode, probe.ProxyURL = "manual", proxyURL
	if err := probe.validate(); err != nil {
		return nil, err
	}
	parsed, err := url.Parse(proxyURL)
	if err != nil {
		return nil, errors.New("请输入有效的 HTTP、HTTPS 或 SOCKS5 代理地址")
	}
	transport := http.DefaultTransport.(*http.Transport).Clone()
	transport.Proxy = (&proxyRouter{mode: "manual", manual: parsed}).proxy
	transport.TLSClientConfig = &tls.Config{MinVersion: tls.VersionTLS12, RootCAs: systemCertPoolWithBundle()}
	client := &http.Client{Transport: transport, Timeout: 8 * time.Second}
	defer client.CloseIdleConnections()
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, "https://www.gstatic.com/generate_204", nil)
	if err != nil {
		return nil, err
	}
	started := time.Now()
	response, err := client.Do(request)
	elapsed := time.Since(started).Milliseconds()
	if err != nil {
		return nil, errors.New("无法通过该代理连接：" + publicError(err).Error())
	}
	defer response.Body.Close()
	_, _ = io.Copy(io.Discard, io.LimitReader(response.Body, 4096))
	if response.StatusCode >= 400 {
		return nil, errors.New("代理已连通，但探测请求返回 HTTP " + strconv.Itoa(response.StatusCode))
	}
	return map[string]any{"ok": true, "elapsedMs": elapsed, "status": response.StatusCode}, nil
}
