// 鸿蒙视界磁力边下边播引擎（自写 C ABI 外壳）。
//
// 传输层用开源库 github.com/anacrolix/torrent（MPL-2.0，随包
// LICENSE/NOTICE 见同目录）；本文件只做：单任务串行、磁力解析
// 出种子文件列表、选中文件本机 HTTP Range 流（边下边播、可拖
// 已下载区间）、进度/速率/节点回报、停止删媒体留 .torrent。
// 行为口径参照 DsPlayer 磁力插件的公开说明（详情展开文件列表、
// 点集边下边播、状态行进度），代码自写，不搬其源码。
package main

/*
#include <stdlib.h>
#include <string.h>
*/
import "C"

import (
	"encoding/json"
	"fmt"
	"io"
	"mime"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
	"unsafe"

	"github.com/anacrolix/torrent"
	"github.com/anacrolix/torrent/metainfo"
	"github.com/anacrolix/torrent/storage"
)

const abiVersion = 1
const engineVersion = "hmagnet-1.0.0 anacrolix/torrent v1.53.3"

type fileInfo struct {
	Index int    `json:"index"`
	Name  string `json:"name"`
	Size  int64  `json:"size"`
}

type task struct {
	handle int64
	magnet string
	hash   string
	t      *torrent.Torrent
	file   *torrent.File
	server *http.Server
	url    string
	start  time.Time
	lastBytes int64
	lastAt    time.Time
	rate      int64
}

var (
	mu       sync.Mutex
	client   *torrent.Client
	cacheDir string
	nextHandle int64 = 1
	current  *task
	// 解析期临时种子（详情展开文件列表用，与播放任务分开，
	// 同 hash 复用，避免重复拉元数据）。
	parsedHash string
	parsedT    *torrent.Torrent
)

func jsonReply(v any) *C.char {
	b, err := json.Marshal(v)
	if err != nil {
		return C.CString(`{"state":"error","error":"json marshal failed"}`)
	}
	return C.CString(string(b))
}

func errReply(format string, args ...any) *C.char {
	return jsonReply(map[string]any{"state": "error", "error": fmt.Sprintf(format, args...)})
}

func ensureClient() error {
	if client != nil {
		return nil
	}
	if cacheDir == "" {
		return fmt.Errorf("magnet engine not initialized")
	}
	if err := os.MkdirAll(cacheDir, 0o755); err != nil {
		return err
	}
	cfg := torrent.NewDefaultClientConfig()
	cfg.DataDir = cacheDir
	cfg.DefaultStorage = storage.NewFile(cacheDir)
	cfg.NoUpload = false
	cfg.Seed = false
	cfg.DisablePEX = false
	cfg.NoDHT = false
	cfg.ListenPort = 0 // 随机端口，不与其它 BT 客户端撞 42069
	c, err := torrent.NewClient(cfg)
	if err != nil {
		return err
	}
	client = c
	return nil
}

func addMagnet(magnet string) (*torrent.Torrent, string, error) {
	if err := ensureClient(); err != nil {
		return nil, "", err
	}
	magnet = strings.TrimSpace(magnet)
	if !strings.HasPrefix(strings.ToLower(magnet), "magnet:") {
		// 裸 infohash 也认：补成磁力。
		if len(magnet) == 40 || len(magnet) == 32 {
			magnet = "magnet:?xt=urn:btih:" + magnet
		} else {
			return nil, "", fmt.Errorf("not a magnet link")
		}
	}
	m, err := metainfo.ParseMagnetUri(magnet)
	if err != nil {
		return nil, "", err
	}
	hash := m.InfoHash.HexString()
	if t, ok := client.Torrent(m.InfoHash); ok {
		return t, hash, nil
	}
	t, err := client.AddMagnet(magnet)
	if err != nil {
		return nil, "", err
	}
	return t, hash, nil
}

func waitInfo(t *torrent.Torrent, timeout time.Duration) error {
	select {
	case <-t.GotInfo():
		return nil
	case <-time.After(timeout):
		return fmt.Errorf("metadata timeout")
	}
}

func filesOf(t *torrent.Torrent) []fileInfo {
	files := t.Files()
	out := make([]fileInfo, 0, len(files))
	for i, f := range files {
		out = append(out, fileInfo{Index: i, Name: f.DisplayPath(), Size: f.Length()})
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Size > out[j].Size })
	return out
}

var videoExts = map[string]bool{
	".mp4": true, ".mkv": true, ".avi": true, ".mov": true, ".wmv": true,
	".flv": true, ".webm": true, ".m4v": true, ".ts": true, ".rmvb": true,
	".mpg": true, ".mpeg": true, ".3gp": true,
}

func isVideo(name string) bool {
	return videoExts[strings.ToLower(filepath.Ext(name))]
}

//export hm_abi_version
func hm_abi_version() C.int { return abiVersion }

//export hm_version
func hm_version() *C.char { return C.CString(engineVersion) }

//export hm_free
func hm_free(p *C.char) { C.free(unsafe.Pointer(p)) }

//export hm_init
func hm_init(dir *C.char) *C.char {
	mu.Lock()
	defer mu.Unlock()
	cacheDir = C.GoString(dir)
	if err := ensureClient(); err != nil {
		return errReply("%v", err)
	}
	return jsonReply(map[string]any{"state": "ok", "version": engineVersion, "abi": abiVersion})
}

// hm_parse 解析磁力出种子文件列表（视频文件在前、按大小倒序
// 由 Dart 侧再排；这里按大小倒序全量回）。
//
//export hm_parse
func hm_parse(magnet *C.char, timeoutMs C.int) *C.char {
	mu.Lock()
	defer mu.Unlock()
	t, hash, err := addMagnet(C.GoString(magnet))
	if err != nil {
		return errReply("%v", err)
	}
	timeout := time.Duration(timeoutMs) * time.Millisecond
	if timeout <= 0 {
		timeout = 30 * time.Second
	}
	if err := waitInfo(t, timeout); err != nil {
		return jsonReply(map[string]any{"state": "timeout", "hash": hash, "error": "metadata timeout"})
	}
	parsedHash, parsedT = hash, t
	return jsonReply(map[string]any{
		"state": "ok", "hash": hash, "name": t.Name(), "files": filesOf(t),
	})
}

// hm_start 开始边下边播：fileIndex <0 时自动挑最大视频文件。
// 回本机 HTTP 流地址（Range/206）。
//
//export hm_start
func hm_start(magnet *C.char, fileIndex C.int, timeoutMs C.int) *C.char {
	mu.Lock()
	defer mu.Unlock()
	stopCurrentLocked(false)
	t, hash, err := addMagnet(C.GoString(magnet))
	if err != nil {
		return errReply("%v", err)
	}
	timeout := time.Duration(timeoutMs) * time.Millisecond
	if timeout <= 0 {
		timeout = 60 * time.Second
	}
	if err := waitInfo(t, timeout); err != nil {
		return jsonReply(map[string]any{"state": "timeout", "hash": hash, "error": "metadata timeout"})
	}
	files := t.Files()
	if len(files) == 0 {
		return errReply("torrent has no files")
	}
	idx := int(fileIndex)
	if idx < 0 || idx >= len(files) {
		idx = -1
		var best int64 = -1
		for i, f := range files {
			if isVideo(f.DisplayPath()) && f.Length() > best {
				best, idx = f.Length(), i
			}
		}
		if idx < 0 {
			idx = 0
			for i, f := range files {
				if f.Length() > files[idx].Length() {
					idx = i
				}
			}
		}
	}
	file := files[idx]
	file.Download()
	// 顺序下载优先头部，边下边播起播快。
	t.DownloadAll()

	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return errReply("%v", err)
	}
	tk := &task{
		handle: nextHandle, magnet: C.GoString(magnet), hash: hash,
		t: t, file: file, start: time.Now(), lastAt: time.Now(),
	}
	nextHandle++
	port := ln.Addr().(*net.TCPAddr).Port
	tk.url = fmt.Sprintf("http://127.0.0.1:%d/stream/%s", port, hash)
	mux := http.NewServeMux()
	mux.HandleFunc("/stream/", func(w http.ResponseWriter, r *http.Request) {
		serveFile(w, r, tk)
	})
	tk.server = &http.Server{Handler: mux}
	go func() { _ = tk.server.Serve(ln) }()
	current = tk
	return jsonReply(map[string]any{
		"state": "ok", "handle": tk.handle, "hash": hash, "url": tk.url,
		"index": idx, "name": file.DisplayPath(), "size": file.Length(),
		"files": filesOf(t),
	})
}

func serveFile(w http.ResponseWriter, r *http.Request, tk *task) {
	f := tk.file
	size := f.Length()
	start, end := int64(0), size-1
	status := http.StatusOK
	if rng := r.Header.Get("Range"); strings.HasPrefix(rng, "bytes=") {
		spec := strings.TrimPrefix(rng, "bytes=")
		parts := strings.SplitN(spec, "-", 2)
		if len(parts) == 2 {
			if parts[0] != "" {
				if v, err := strconv.ParseInt(parts[0], 10, 64); err == nil {
					start = v
				}
			}
			if parts[1] != "" {
				if v, err := strconv.ParseInt(parts[1], 10, 64); err == nil {
					end = v
				}
			} else if parts[0] == "" {
				// suffix range
				if v, err := strconv.ParseInt(parts[1], 10, 64); err == nil && v > 0 {
					start = size - v
					if start < 0 {
						start = 0
					}
					end = size - 1
				}
			}
			if start < 0 {
				start = 0
			}
			if end >= size {
				end = size - 1
			}
			if start > end {
				w.Header().Set("Content-Range", fmt.Sprintf("bytes */%d", size))
				w.WriteHeader(http.StatusRequestedRangeNotSatisfiable)
				return
			}
			status = http.StatusPartialContent
		}
	}
	ctype := mime.TypeByExtension(strings.ToLower(filepath.Ext(f.DisplayPath())))
	if ctype == "" {
		ctype = "video/mp4"
	}
	w.Header().Set("Content-Type", ctype)
	w.Header().Set("Accept-Ranges", "bytes")
	w.Header().Set("Content-Length", strconv.FormatInt(end-start+1, 10))
	if status == http.StatusPartialContent {
		w.Header().Set("Content-Range", fmt.Sprintf("bytes %d-%d/%d", start, end, size))
	}
	w.WriteHeader(status)
	if r.Method == http.MethodHead {
		return
	}
	reader := f.NewReader()
	defer reader.Close()
	// 边下边播：响应式读，缺块时等下载，不预读整文件。
	reader.SetResponsive()
	if _, err := reader.Seek(start, io.SeekStart); err != nil {
		return
	}
	_, _ = io.CopyN(w, reader, end-start+1)
}

func statsOf(tk *task) map[string]any {
	stats := tk.t.Stats()
	completed := tk.file.BytesCompleted()
	size := tk.file.Length()
	now := time.Now()
	if elapsed := now.Sub(tk.lastAt).Seconds(); elapsed >= 0.5 {
		delta := completed - tk.lastBytes
		if delta < 0 {
			delta = 0
		}
		tk.rate = int64(float64(delta) / elapsed)
		tk.lastBytes, tk.lastAt = completed, now
	}
	progress := 0.0
	if size > 0 {
		progress = float64(completed) / float64(size)
	}
	return map[string]any{
		"state": "ok", "handle": tk.handle, "hash": tk.hash, "url": tk.url,
		"name": tk.file.DisplayPath(), "size": size,
		"completed": completed, "progress": progress,
		"downRate": tk.rate, "peers": stats.ActivePeers,
		"totalPeers": stats.TotalPeers,
	}
}

//export hm_stats
func hm_stats(handle C.longlong) *C.char {
	mu.Lock()
	defer mu.Unlock()
	if current == nil || current.handle != int64(handle) {
		return errReply("no such task")
	}
	return jsonReply(statsOf(current))
}

//export hm_poll
func hm_poll(handle C.longlong) *C.char { return hm_stats(handle) }

func stopCurrentLocked(deleteMedia bool) {
	if current == nil {
		return
	}
	tk := current
	current = nil
	if tk.server != nil {
		_ = tk.server.Close()
	}
	// 停止删媒体留 .torrent：种子元数据落盘供下次秒开，
	// 媒体数据按 deleteMedia 决定（默认删，防缓存无限涨；
	// Dart 侧缓存上限清理另行负责）。
	if tk.t != nil {
		if mi := tk.t.Metainfo(); cacheDir != "" {
			_ = os.MkdirAll(filepath.Join(cacheDir, ".torrents"), 0o755)
			if f, err := os.Create(filepath.Join(cacheDir, ".torrents", tk.hash+".torrent")); err == nil {
				_ = mi.Write(f)
				_ = f.Close()
			}
		}
		tk.t.Drop()
		if deleteMedia && cacheDir != "" {
			// 只删本种子名下目录/文件，不动其它缓存。
			name := tk.t.Name()
			if name != "" && !strings.Contains(name, "/") {
				_ = os.RemoveAll(filepath.Join(cacheDir, name))
			}
		}
	}
}

//export hm_stop
func hm_stop(handle C.longlong, deleteMedia C.int) *C.char {
	mu.Lock()
	defer mu.Unlock()
	if current == nil || current.handle != int64(handle) {
		return errReply("no such task")
	}
	stopCurrentLocked(deleteMedia != 0)
	return jsonReply(map[string]any{"state": "ok"})
}

//export hm_dispose
func hm_dispose() {
	mu.Lock()
	defer mu.Unlock()
	stopCurrentLocked(false)
	if parsedT != nil {
		parsedT.Drop()
		parsedT, parsedHash = nil, ""
	}
	if client != nil {
		client.Close()
		client = nil
	}
}

func main() {}
