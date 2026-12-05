package core

import (
	"context"
	"io"
	"net/http"
	"net/http/httptest"
	"sync/atomic"
	"testing"
	"time"
)

func TestSourceProxyRouting(t *testing.T) {
	directory := t.TempDir()
	engine, err := newNativeEngine(directory)
	if err != nil {
		t.Fatal(err)
	}
	var proxyHits, directHits atomic.Int32
	proxyServer := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		proxyHits.Add(1)
		w.WriteHeader(http.StatusNoContent)
	}))
	defer proxyServer.Close()
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		directHits.Add(1)
		w.WriteHeader(http.StatusNoContent)
	}))
	defer upstream.Close()

	settings := defaultResourceSettings()
	settings.ProxyMode = "direct"
	settings.ProxyURL = proxyServer.URL
	settings.SourceProxyModes = map[string]string{
		sourceHongguo:  "proxy",
		sourceFanqie:   "direct",
		sourceTheporny: "proxy",
	}
	if _, err = engine.saveResourceSettings(settings); err != nil {
		t.Fatal(err)
	}
	reloaded, err := newNativeEngine(directory)
	if err != nil {
		t.Fatal(err)
	}
	if reloaded.settings.SourceProxyModes[sourceHongguo] != "proxy" || reloaded.settings.ProxyMode != "direct" {
		t.Fatalf("代理设置未保留：%+v", reloaded.settings)
	}
	engine = reloaded

	router := engine.downloader.proxyRouter
	hongguo, _ := http.NewRequest(http.MethodGet, "https://catalog.example/list", nil)
	hongguo = hongguo.WithContext(withProxySource(hongguo.Context(), sourceHongguo))
	got, err := router.proxy(hongguo)
	if err != nil || got == nil || got.String() != proxyServer.URL {
		t.Fatalf("红果应走代理，实际 %v %v", got, err)
	}
	fanqie, _ := http.NewRequest(http.MethodGet, "https://catalog.example/list", nil)
	fanqie = fanqie.WithContext(withProxySource(fanqie.Context(), sourceFanqie))
	if got, err = router.proxy(fanqie); err != nil || got != nil {
		t.Fatalf("番茄应直连，实际 %v %v", got, err)
	}
	loopback, _ := http.NewRequest(http.MethodGet, "http://127.0.0.1:18921/api", nil)
	loopback = loopback.WithContext(withProxySource(loopback.Context(), sourceHongguo))
	if got, err = router.proxy(loopback); err != nil || got != nil {
		t.Fatalf("本机地址应直连，实际 %v %v", got, err)
	}
	missing := settings
	missing.ProxyURL = ""
	if _, err = engine.saveResourceSettings(missing); err == nil {
		t.Fatal("未填写代理地址时，不应允许站源走代理")
	}

	client := *engine.downloader.client
	client.Timeout = 3 * time.Second
	proxied, _ := http.NewRequest(http.MethodGet, "http://example.test/cover", nil)
	proxied = proxied.WithContext(context.WithValue(withProxySource(proxied.Context(), sourceHongguo), nativeCoverNetworkKey{}, true))
	response, err := client.Do(proxied)
	if err != nil {
		t.Fatal(err)
	}
	response.Body.Close()
	straight, _ := http.NewRequest(http.MethodGet, upstream.URL+"/media", nil)
	straight = straight.WithContext(withProxySource(straight.Context(), sourceFanqie))
	response, err = client.Do(straight)
	if err != nil {
		t.Fatal(err)
	}
	io.Copy(io.Discard, response.Body)
	response.Body.Close()
	if proxyHits.Load() != 1 || directHits.Load() != 1 {
		t.Fatalf("分流次数不符，代理 %d，直连 %d", proxyHits.Load(), directHits.Load())
	}

	stream, err := newNativeStreamServer(engine.downloader)
	if err != nil {
		t.Fatal(err)
	}
	_, token := stream.nativeOpenFor(providerMedia{URL: upstream.URL + "/stream"}, false, sourceHongguo)
	stream.mu.Lock()
	session := stream.sessions[token]
	stream.mu.Unlock()
	if session == nil || proxySourceFromContext(session.ctx) != sourceHongguo {
		t.Fatal("播放流转发没有带上站源")
	}

	if _, err = engine.downloader.theporny().browserFor(engine.downloader, "https://theporny.com", withProxySource(context.Background(), sourceTheporny)); err != nil {
		t.Fatal(err)
	}
	saved, err := engine.setSourceProxyMode(sourceHongguo, "follow")
	if err != nil || saved.SourceProxyModes[sourceHongguo] != "" {
		t.Fatalf("恢复跟随全局失败：%v %+v", err, saved.SourceProxyModes)
	}
	if _, err = engine.testProxy(context.Background(), "://bad"); err == nil {
		t.Fatal("无效代理地址应被拒绝")
	}
}
