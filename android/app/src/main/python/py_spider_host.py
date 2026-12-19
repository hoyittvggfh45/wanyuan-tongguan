import ast
import base64
import hashlib
import importlib.util
import inspect
import json
import os
import ssl
import sys
import threading
import time
import traceback
import types

try:
    _ssl_paths = ssl.get_default_verify_paths()
    _ssl_unverified = not (
        (_ssl_paths.cafile and os.path.exists(_ssl_paths.cafile))
        or (_ssl_paths.capath and os.path.exists(_ssl_paths.capath))
        or os.environ.get("SSL_CERT_FILE")
        or os.environ.get("SSL_CERT_DIR")
    )
except Exception:
    _ssl_unverified = False
if _ssl_unverified:
    ssl._create_default_https_context = ssl._create_unverified_context

CORE_METHODS = (
    "getName",
    "init",
    "homeContent",
    "homeVideoContent",
    "categoryContent",
    "detailContent",
    "searchContent",
    "playerContent",
)

DEFAULTED_METHODS = (
    "getDependence",
    "destroy",
    "localProxy",
    "isVideoFormat",
    "manualVideoCheck",
    "action",
)

REQUIRED_METHODS = CORE_METHODS + DEFAULTED_METHODS

_instances = {}

# 壳出口代理（系统/自定义代理，2026-12-19 用户令「有的还要
# ua，cookie，甚至是走自定义代理」）：Dart 侧 SystemProxyService
# 经 PyBridge.setProxy 注入，py 取页默认走它；蜘蛛自己传
# proxies 时以蜘蛛的为准，显式 proxies={} 表示直连不走壳代理。
_shell_proxy_url = ""


def set_shell_proxy(url):
    global _shell_proxy_url
    _shell_proxy_url = str(url or "").strip()
    return _shell_proxy_url


def _normalize_proxies(proxies, url=""):
    """proxies 归一成 {scheme: proxy_url}（requests 口径）。

    认 dict（http/https/all 键、值可带 scheme）、单串（全 scheme
    共用）、None（用壳代理）；空 dict/空串是显式直连。值没写
    scheme 时按 http 代理补（蜘蛛常写裸 host:port）。
    """
    if proxies is None:
        if not _shell_proxy_url:
            return {}
        proxies = _shell_proxy_url
    if isinstance(proxies, str):
        proxies = {"all": proxies} if proxies.strip() else {}
    if not isinstance(proxies, dict):
        return {}
    out = {}
    for key, value in proxies.items():
        text = str(value or "").strip()
        if not text:
            continue
        if "://" not in text:
            text = "http://" + text
        scheme = str(key or "").strip().lower()
        if scheme in ("http", "https"):
            out[scheme] = text
        elif scheme in ("all", "socks", "socks5", "socks5h", ""):
            out.setdefault("http", text)
            out.setdefault("https", text)
    return out


def _proxy_for_url(proxies, url):
    normalized = _normalize_proxies(proxies, url)
    if not normalized:
        return ""
    scheme = "https" if str(url or "").lower().startswith("https:") else "http"
    return normalized.get(scheme) or normalized.get("http") or ""


def _merge_cookie_header(hdrs, cookies):
    """cookies 参数与已有 Cookie 头合并（cookies 参数同名优先），
    不再 setdefault 把一方整批丢掉。"""
    if not cookies:
        return hdrs
    pairs = {}
    order = []
    existing_key = None
    for key in list(hdrs.keys()):
        if str(key).lower() == "cookie":
            existing_key = key
            for part in str(hdrs[key]).split(";"):
                name, sep, value = part.strip().partition("=")
                if sep and name.strip():
                    pairs[name.strip()] = value.strip()
                    order.append(name.strip())
            break
    if isinstance(cookies, dict):
        items = [(str(k), str(v)) for k, v in cookies.items()]
    else:
        items = []
        for part in str(cookies).split(";"):
            name, sep, value = part.strip().partition("=")
            if sep and name.strip():
                items.append((name.strip(), value.strip()))
    for name, value in items:
        if name not in pairs:
            order.append(name)
        pairs[name] = value
    if pairs:
        hdrs[existing_key or "Cookie"] = "; ".join(
            "%s=%s" % (name, pairs[name]) for name in order
        )
    return hdrs


def validate_source(text):
    if text.startswith("\ufeff"):
        text = text[1:]
    try:
        tree = ast.parse(text)
    except SyntaxError as error:
        return {
            "ok": False,
            "error": "语法错误：第 %s 行 %s" % (error.lineno or 0, error.msg),
            "missing": list(CORE_METHODS),
            "filled": [],
            "hasSpider": False,
            "mode": "full",
        }
    spider = None
    for node in tree.body:
        if isinstance(node, ast.ClassDef) and node.name == "Spider":
            spider = node
            break
    if spider is None:
        return {
            "ok": False,
            "error": "未找到 class Spider",
            "missing": list(CORE_METHODS),
            "filled": [],
            "hasSpider": False,
            "mode": "full",
        }
    found = []
    for node in spider.body:
        if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)):
            found.append(node.name)
        elif isinstance(node, ast.Assign):
            for target in node.targets:
                if isinstance(target, ast.Name):
                    found.append(target.id)
        elif isinstance(node, ast.AnnAssign):
            if isinstance(node.target, ast.Name):
                found.append(node.target.id)
    missing = [name for name in CORE_METHODS if name not in found]
    filled = [name for name in DEFAULTED_METHODS if name not in found]
    if missing and "playerContent" in found:
        return {
            "ok": True,
            "error": "",
            "missing": [],
            "filled": missing + filled,
            "hasSpider": True,
            "methods": found,
            "mode": "playOnly",
        }
    return {
        "ok": not missing,
        "error": "" if not missing else "缺少核心方法：%s" % "、".join(missing),
        "missing": missing,
        "filled": filled,
        "hasSpider": True,
        "methods": found,
        "mode": "full",
    }


def validate_source_json(text):
    return json.dumps(validate_source(text), ensure_ascii=False)


def _jsonable(value):
    if value is None or isinstance(value, (bool, int, float, str)):
        return value
    if isinstance(value, bytes):
        return {"$bytes": base64.b64encode(value).decode("ascii")}
    if isinstance(value, dict):
        return {str(key): _jsonable(item) for key, item in value.items()}
    if isinstance(value, (list, tuple, set)):
        return [_jsonable(item) for item in value]
    return str(value)


def cf_fetch(url, headers_json="{}", method="GET", body=""):
    """规则取页的 Cloudflare 兜底通道（2026-12-06）。

    原生层（OkHttp）的 TLS 指纹不是浏览器，碰到 Cloudflare 托管挑战
    一律被挡回来，外观就是「规则明明对、列表却零条」。这里复用 py 蜘蛛
    已有的晋升链（urllib → curl_cffi 伪装浏览器指纹）重取一次。

    返回 JSON：{ok, status, body, blocked, url}。blocked 为真表示换了
    伪装指纹仍然是挑战页 —— 那就不是壳能解的了，得靠中转。
    """
    headers = {}
    try:
        decoded = json.loads(headers_json or "{}")
        if isinstance(decoded, dict):
            headers = {str(key): str(value) for key, value in decoded.items()}
    except Exception:
        headers = {}
    data = body if body else None
    try:
        result = _do_http(
            (method or "GET").upper(),
            url,
            headers,
            data=data,
            timeout=15,
        )
    except Exception as error:
        return json.dumps(
            {"ok": False, "status": 0, "body": "", "blocked": False, "error": str(error)},
            ensure_ascii=False,
        )
    if result is None:
        return json.dumps(
            {"ok": False, "status": 0, "body": "", "blocked": False, "error": "fetch failed"},
            ensure_ascii=False,
        )
    return json.dumps(
        {
            "ok": True,
            "status": int(getattr(result, "status_code", 0) or 0),
            "body": str(result),
            "blocked": bool(_is_cf_challenge(result)),
            "url": str(getattr(result, "url", "") or ""),
        },
        ensure_ascii=False,
    )


_STREAM_FETCH_LIMIT = 32 * 1024 * 1024
_cs_fetch_lock = None


def cf_fetch_bytes(url, headers_json="{}"):
    """取流字节通道（2026-12-07）。

    播放器取 m3u8/分片时，原生 HTTP 客户端（Dart http / OkHttp）拿到的是
    Cloudflare 的 403「Attention Required」——那个 CDN 按客户端指纹挡，
    带不带 Referer、UA 是什么都一样（实测：同一地址 requests 一律 403，
    cloudscraper 会话 200）。请求头这条路走不通，只能换客户端。

    这里复用 cf_fetch 那条 cloudscraper 会话（挑战只解一次，cf_clearance
    留在会话里，后续分片就只剩一次普通 HTTP 往返），取**原始字节**并用
    base64 回传——cf_fetch 走的是 str(body)，二进制分片过一遍文本解码就
    废了，播放器拿到的是花屏/解析失败。

    返回 JSON：{ok, status, ct, b64, len, url} / {ok: False, error}。
    """
    headers = {}
    try:
        decoded = json.loads(headers_json or "{}")
        if isinstance(decoded, dict):
            headers = {str(key): str(value) for key, value in decoded.items()}
    except Exception:
        headers = {}
    ua = ""
    for key, value in headers.items():
        if str(key).lower() == "user-agent":
            ua = str(value)
            break
    session = _cs_session(ua)
    if session is None:
        return json.dumps(
            {"ok": False, "error": "cloudscraper unavailable"}, ensure_ascii=False
        )
    # requests.Session 的 cookie jar 不是线程安全的：播放器一边播一边
    # 预取分片时会有多路并发进来，这里串行化（单次往返 20~40ms，
    # 串起来仍远快于 4 秒一个分片的播放节奏）。
    global _cs_fetch_lock
    if _cs_fetch_lock is None:
        import threading
        _cs_fetch_lock = threading.Lock()
    try:
        with _cs_fetch_lock:
            resp = session.get(
                url,
                headers=headers,
                timeout=_norm_timeout(25),
                allow_redirects=True,
            )
    except Exception as error:
        return json.dumps(
            {"ok": False, "error": str(error) or "fetch failed"}, ensure_ascii=False
        )
    body = resp.content or b""
    if len(body) > _STREAM_FETCH_LIMIT:
        return json.dumps(
            {"ok": False, "error": "too large", "status": int(resp.status_code or 0)},
            ensure_ascii=False,
        )
    ct = ""
    try:
        ct = str(resp.headers.get("content-type", "") or "")
    except Exception:
        ct = ""
    return json.dumps(
        {
            "ok": True,
            "status": int(resp.status_code or 0),
            "ct": ct,
            "len": len(body),
            "b64": base64.b64encode(body).decode("ascii"),
            "url": str(getattr(resp, "url", "") or url),
        },
        ensure_ascii=False,
    )


class _FetchResult(str):
    def __new__(cls, body, status=200, headers=None, url="", raw=None):
        obj = super().__new__(cls, body)
        obj.text = body
        # 原始字节单独留一份：正文先 decode 再 encode 回去，二进制
        # （图片/加密正文）会被 utf-8 ignore 吃掉字节，net 的
        # buffer=3 / openStream / download 必须拿真字节。
        obj.content = raw if raw is not None else body.encode("utf-8", "ignore")
        obj.status_code = status
        obj.headers = dict(headers or {})
        obj.url = url
        return obj

    def json(self):
        return json.loads(str(self))


def _norm_timeout(timeout):
    if timeout is None:
        return 30.0
    try:
        value = float(timeout)
    except Exception:
        return 30.0
    if value > 1000:
        value = value / 1000.0
    return min(max(value, 1.0), 60.0)


_cf_disguise_enabled = True


def _pick_impersonate(hdrs):
    ua = ""
    for key, value in (hdrs or {}).items():
        if str(key).lower() == "user-agent":
            ua = str(value)
            break
    if "Firefox" in ua:
        return "firefox"
    if "Edg/" in ua or "Edge/" in ua:
        return "edge"
    if "Chrome" in ua or "Chromium" in ua:
        return "chrome"
    if "Safari" in ua:
        return "safari"
    return "chrome"


def _is_cf_challenge(result):
    if result is None:
        return False
    body = str(result)
    headers = {str(k).lower(): str(v) for k, v in result.headers.items()}
    if "cf-ray" in headers or headers.get("server", "").lower() == "cloudflare":
        if result.status_code in (403, 429, 451, 503):
            return True
        if any(
            marker in body
            for marker in (
                "Just a moment",
                "Attention Required",
                "Checking your browser",
                "Enable JavaScript and cookies",
                "challenge-platform",
                "cf-challenge",
                "Verify you are human",
            )
        ):
            return True
    return result.status_code in (403, 451, 503) and (
        "challenge" in body.lower() or "cloudflare" in body.lower()
    )


def _should_disguise(result):
    """要不要换伪装通道重取（2026-12-16 MissAV 定根）。

    MissAV 这类 Cloudflare 站对 python/urllib 的 TLS 指纹直接 403，
    蜘蛛还带 iPhone Safari UA，指纹与 UA 对不上，盾更认死。OK 影视
    的 net 走 OkHttp 能过，咱们 urllib 过不了，只能靠 cloudscraper
    解挑战。旧口径只在认出 CF 挑战时才换通道，403 响应头被剥/
    形态不典型时就把挑战页原样还给蜘蛛，分类页零条。现口径：
    CF 挑战、或任何 GET 403（指纹拦截的典型形态）都换伪装通道
    重取一次；真 403（要登录）伪装后仍是 403，不误报成功。
    """
    if result is None:
        return False
    if _is_cf_challenge(result):
        return True
    # 403 指纹拦截、429 限流盾、503 挑战页都先过盾复测再判
    # （2026-12-19 用户令「要过盾测」），不直接把挑战页还蜘蛛。
    return result.status_code in (403, 429, 503)


_CHROME_ANDROID_UA = (
    "Mozilla/5.0 (Linux; Android 13; Pixel 7) AppleWebKit/537.36 "
    "(KHTML, like Gecko) Chrome/124.0.0.0 Mobile Safari/537.36"
)
_CHROME_WINDOWS_UA = (
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
    "(KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36"
)


def _disguise_headers(hdrs):
    """伪装通道的请求头：UA 必须与 cloudscraper 的浏览器档案对齐。

    cloudscraper 按 chrome 档案算挑战，蜘蛛给的 iPhone Safari /
    Firefox UA 与档案对不上，cf_clearance 绑的 UA 和实际请求 UA
    不一致，挑战解了也白解。移动 UA 换 Chrome Android、桌面
    Safari/Firefox 换 Chrome Windows；本来就是 Chrome 的不动。
    """
    out = dict(hdrs or {})
    ua_key = None
    ua = ""
    for key, value in out.items():
        if str(key).lower() == "user-agent":
            ua_key = key
            ua = str(value)
            break
    if ua_key is None or "Chrome" in ua or "Chromium" in ua:
        return out
    # 蜘蛛自带 cf_clearance 时 UA 与 clearance 绑死，换 UA
    # 等于把蜘蛛自己的过盾成果作废（2026-12-19 用户令看 py
    # 有过盾就过盾、不替换）：原样保留蜘蛛 UA/Cookie。
    for key, value in out.items():
        if str(key).lower() == "cookie" and "cf_clearance" in str(value):
            return out
    mobile = any(mark in ua for mark in ("Mobile", "Android", "iPhone", "iPad"))
    out[ua_key] = _CHROME_ANDROID_UA if mobile else _CHROME_WINDOWS_UA
    return out


def _do_http_urllib(method, url, hdrs, data, timeout, redirect=True, proxies=None):
    import urllib.error
    import urllib.request

    req = urllib.request.Request(url, data=data, headers=hdrs, method=method.upper())
    handlers = []
    proxy = _proxy_for_url(proxies, url)
    if proxy:
        if proxy.lower().startswith(("socks5://", "socks5h://", "socks4://")):
            # urllib 不认 socks：交给伪装通道（requests 系）或明示失败，
            # 不许静默直连把代理参数吞掉。
            raise RuntimeError("socks 代理需走 requests 通道: %s" % proxy)
        handlers.append(
            urllib.request.ProxyHandler({"http": proxy, "https": proxy})
        )
    if not redirect:
        class _NoRedirect(urllib.request.HTTPRedirectHandler):
            def redirect_request(self, *args, **kwargs):
                return None

        handlers.append(_NoRedirect)
    opener = urllib.request.build_opener(*handlers) if handlers else None
    open_fn = opener.open if opener is not None else urllib.request.urlopen
    try:
        with open_fn(req, timeout=_norm_timeout(timeout)) as resp:
            raw = resp.read()
            body = raw.decode("utf-8", "ignore")
            return _FetchResult(body, resp.status, dict(resp.headers), resp.url, raw)
    except urllib.error.HTTPError as err:
        raw = err.read()
        body = raw.decode("utf-8", "ignore")
        return _FetchResult(body, err.code, dict(err.headers), url, raw)


# Cloudflare 托管挑战（managed challenge）在手机上只有一条真能过的路：
# cloudscraper 自己跑挑战脚本、拿 cf_clearance。原来这里只有 curl_cffi，
# 而 Android 上 chaquopy 装不了 curl_cffi（PyPI 没有 android_aarch64 轮子），
# 于是「伪装指纹」这条降级通道在真机上一直是空的 —— 表现就是鉴黄师这类
# 站首页零条、播放页 403、最后落到「加载失败，请稍后重试」。
# 2026-12-06：cloudscraper 本来就随包（chaquopy pip install），接上来。
_cs_sessions = {}
_cs_lock = None


def _cs_session(ua):
    """按 UA 复用 cloudscraper 会话：挑战解一次，cf_clearance cookie 留在
    会话里，后续请求就不再重跑挑战（否则每页多等 2-6 秒）。"""
    global _cs_lock
    if _cs_lock is None:
        import threading
        _cs_lock = threading.Lock()
    key = (ua or "")[:160]
    with _cs_lock:
        session = _cs_sessions.get(key)
        if session is not None:
            return session
        try:
            import cloudscraper
        except Exception:
            return None
        session = None
        # 桌面 UA 走 chrome/windows 档；移动 UA 走 android 档，挑战脚本
        # 才会按对应浏览器算。
        mobile = "Mobile" in (ua or "") or "Android" in (ua or "") or "iPhone" in (ua or "")
        try:
            session = cloudscraper.create_scraper(
                browser={
                    "browser": "chrome",
                    "platform": "android" if mobile else "windows",
                    "mobile": mobile,
                },
                delay=0,
            )
        except Exception:
            try:
                session = cloudscraper.create_scraper()
            except Exception:
                return None
        if session is not None:
            _cs_sessions[key] = session
        return session


def _do_http_cloudscraper(method, url, hdrs, data, timeout, proxies=None):
    if not _cf_disguise_enabled:
        return None
    # UA 与 cloudscraper 档案对齐（见 _disguise_headers）；会话也按
    # 对齐后的 UA 复用，cf_clearance 与请求 UA 必须一致才有效。
    aligned = _disguise_headers(hdrs)
    ua = ""
    for key, value in aligned.items():
        if str(key).lower() == "user-agent":
            ua = str(value)
            break
    session = _cs_session(ua)
    if session is None:
        return None
    # 解托管挑战要跑 JS + 等待，蜘蛛给的 8 秒（MissAV TIMEOUT_MS）
    # 经常不够，挑战没解完就超时回空。伪装通道时限地板 25 秒，
    # 桥接总时限 70 秒内仍有余量。
    effective = min(max(_norm_timeout(timeout), 25.0), 60.0)
    result = None
    for _attempt in range(2):
        try:
            resp = session.request(
                (method or "GET").upper(),
                url,
                headers=aligned,
                data=data,
                timeout=effective,
                allow_redirects=True,
                proxies=_normalize_proxies(proxies, url) or None,
            )
        except Exception:
            return result
        headers = dict(resp.headers) if resp.headers is not None else {}
        result = _FetchResult(
            resp.text, resp.status_code, headers, resp.url, resp.content
        )
        # 第一趟可能只拿到挑战页并种下 cf_clearance，第二趟带
        # cookie 重取才出正文；已过盾就不再多打一趟。
        if not _is_cf_challenge(result):
            break
    return result


def _do_http_curl(method, url, hdrs, data, timeout, proxies=None):
    if not _cf_disguise_enabled:
        return None
    try:
        from curl_cffi.requests import Session
    except Exception:
        return None
    try:
        session = Session(impersonate=_pick_impersonate(hdrs))
        try:
            resp = session.request(
                method.upper(),
                url,
                headers=hdrs,
                data=data,
                timeout=_norm_timeout(timeout),
                proxies=_normalize_proxies(proxies, url) or None,
            )
            body = resp.text
            headers = dict(resp.headers) if resp.headers is not None else {}
            return _FetchResult(
                body, resp.status_code, headers, resp.url, resp.content
            )
        finally:
            try:
                session.close()
            except Exception:
                pass
    except Exception:
        return None


def _do_http_disguised(method, url, hdrs, data, timeout, proxies=None):
    """被盾后的降级取页：cloudscraper（能解托管挑战）→ curl_cffi（有则用）。

    顺序不能反：curl_cffi 只改 TLS 指纹、不跑挑战脚本，对 managed
    challenge 一定拿回挑战页；cloudscraper 才真过。curl_cffi 留在后面
    是给纯 TLS 指纹站（不跑 JS）当第二选择，Android 上它通常不存在。
    """
    disguised = _do_http_cloudscraper(method, url, hdrs, data, timeout, proxies)
    if disguised is not None and not _is_cf_challenge(disguised):
        return disguised
    fallback = _do_http_curl(method, url, hdrs, data, timeout, proxies)
    if fallback is not None:
        return fallback
    return disguised


_DEFAULT_UA = (
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
    "(KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36"
)


def _fill_default_headers(hdrs, url):
    """补 UA/Referer 口径：不少站对无 UA 或 python-urllib UA 直接断连
    （Remote end closed connection without response），蜘蛛没给头时
    壳侧补浏览器头；蜘蛛给了的一字不动。"""
    keys = {str(k).lower() for k in hdrs}
    if "user-agent" not in keys:
        hdrs["User-Agent"] = _DEFAULT_UA
    if "referer" not in keys:
        try:
            from urllib.parse import urlsplit
            parts = urlsplit(url)
            if parts.scheme and parts.netloc:
                hdrs["Referer"] = "%s://%s/" % (parts.scheme, parts.netloc)
        except Exception:
            pass
    if "accept" not in keys:
        hdrs["Accept"] = "text/html,application/xhtml+xml,*/*"
    return hdrs


def _do_http(
    method,
    url,
    headers=None,
    cookies=None,
    data=None,
    payload=None,
    timeout=None,
    redirect=True,
    proxies=None,
):
    hdrs = dict(headers or {})
    if payload is not None:
        data = json.dumps(payload).encode("utf-8")
        hdrs.setdefault("Content-Type", "application/json")
    if isinstance(data, str):
        data = data.encode("utf-8")
    hdrs = _merge_cookie_header(hdrs, cookies)
    hdrs = _fill_default_headers(hdrs, url)
    # 连接被远端断开（Remote end closed / Connection reset）多是
    # 指纹或瞬时抖动：换新连接重试一轮，再走伪装通道，最后才抛。
    last_error = None
    for attempt in range(2):
        try:
            result = _do_http_urllib(method, url, hdrs, data, timeout, redirect, proxies)
            break
        except Exception as error:
            last_error = error
            result = None
            if attempt == 0:
                import time
                time.sleep(0.6)
    if result is None:
        # 不跟随重定向时伪装通道（requests 系默认跟随）不能顶上，
        # 否则蜘蛛要的 302 本体被换成落地页。
        disguised = (
            _do_http_disguised(method, url, hdrs, data, timeout, proxies) if redirect else None
        )
        if disguised is not None:
            return disguised
        raise last_error
    if redirect and _should_disguise(result):
        disguised = _do_http_disguised(method, url, hdrs, data, timeout, proxies)
        if disguised is not None:
            return disguised
    return result


# Pure-python AES (ECB/CBC/CTR) + ARC4 + pad/unpad, used only when Crypto is missing.
# S-boxes are generated from GF(2^8) arithmetic, no tables copied in.
def _gf_mul(a, b):
    r = 0
    while b:
        if b & 1: r ^= a
        a = ((a << 1) ^ 0x1b) & 0xff if a & 0x80 else (a << 1)
        b >>= 1
    return r
def _gf_inv(a):
    if a == 0: return 0
    r = 1
    for _ in range(254): r = _gf_mul(r, a) if False else r
    # use exponentiation: a^254
    result = 1
    base = a
    exp = 254
    while exp:
        if exp & 1: result = _gf_mul(result, base)
        base = _gf_mul(base, base)
        exp >>= 1
    return result
def _make_sbox():
    sbox = []
    for i in range(256):
        inv = _gf_inv(i)
        s = inv
        for shift in (1, 2, 3, 4):
            s ^= ((inv << shift) | (inv >> (8 - shift))) & 0xff
        s ^= 0x63
        sbox.append(s & 0xff)
    inv_sbox = [0] * 256
    for i, v in enumerate(sbox): inv_sbox[v] = i
    return sbox, inv_sbox
SBOX, INV_SBOX = _make_sbox()
RCON = [0x01, 0x02, 0x04, 0x08, 0x10, 0x20, 0x40, 0x80, 0x1b, 0x36]
def _expand_key(key):
    Nk = len(key) // 4
    Nr = Nk + 6
    w = [list(key[4*i:4*i+4]) for i in range(Nk)]
    for i in range(Nk, 4 * (Nr + 1)):
        temp = list(w[i-1])
        if i % Nk == 0:
            temp = [SBOX[temp[1]] ^ RCON[i//Nk - 1], SBOX[temp[2]], SBOX[temp[3]], SBOX[temp[0]]]
        elif Nk > 6 and i % Nk == 4:
            temp = [SBOX[b] for b in temp]
        w.append([w[i-Nk][j] ^ temp[j] for j in range(4)])
    return w, Nr
def _add_rk(state, w, rnd):
    for c in range(4):
        for r in range(4):
            state[r][c] ^= w[rnd*4 + c][r]
def _sub(state, box):
    for r in range(4):
        for c in range(4): state[r][c] = box[state[r][c]]
def _shift(state, inv=False):
    for r in range(1, 4):
        row = [state[r][c] for c in range(4)]
        shift = r if not inv else 4 - r
        for c in range(4): state[r][c] = row[(c + shift) % 4]
def _mix(state, inv=False):
    for c in range(4):
        col = [state[r][c] for r in range(4)]
        if not inv:
            state[0][c] = _gf_mul(col[0],2) ^ _gf_mul(col[1],3) ^ col[2] ^ col[3]
            state[1][c] = col[0] ^ _gf_mul(col[1],2) ^ _gf_mul(col[2],3) ^ col[3]
            state[2][c] = col[0] ^ col[1] ^ _gf_mul(col[2],2) ^ _gf_mul(col[3],3)
            state[3][c] = _gf_mul(col[0],3) ^ col[1] ^ col[2] ^ _gf_mul(col[3],2)
        else:
            state[0][c] = _gf_mul(col[0],14) ^ _gf_mul(col[1],11) ^ _gf_mul(col[2],13) ^ _gf_mul(col[3],9)
            state[1][c] = _gf_mul(col[0],9) ^ _gf_mul(col[1],14) ^ _gf_mul(col[2],11) ^ _gf_mul(col[3],13)
            state[2][c] = _gf_mul(col[0],13) ^ _gf_mul(col[1],9) ^ _gf_mul(col[2],14) ^ _gf_mul(col[3],11)
            state[3][c] = _gf_mul(col[0],11) ^ _gf_mul(col[1],13) ^ _gf_mul(col[2],9) ^ _gf_mul(col[3],14)
def _block_to_state(block):
    return [[block[r + 4*c] for c in range(4)] for r in range(4)]
def _state_to_block(state):
    return bytes(state[r][c] for c in range(4) for r in range(4))
def _encrypt_block(block, w, Nr):
    state = _block_to_state(block)
    _add_rk(state, w, 0)
    for rnd in range(1, Nr):
        _sub(state, SBOX); _shift(state); _mix(state); _add_rk(state, w, rnd)
    _sub(state, SBOX); _shift(state); _add_rk(state, w, Nr)
    return _state_to_block(state)
def _decrypt_block(block, w, Nr):
    state = _block_to_state(block)
    _add_rk(state, w, Nr)
    for rnd in range(Nr-1, 0, -1):
        _shift(state, True); _sub(state, INV_SBOX); _add_rk(state, w, rnd); _mix(state, True)
    _shift(state, True); _sub(state, INV_SBOX); _add_rk(state, w, 0)
    return _state_to_block(state)

class _AESCipher:
    block_size = 16
    MODE_ECB = 1
    MODE_CBC = 2
    MODE_CFB = 3
    MODE_OFB = 5
    MODE_CTR = 6
    MODE_GCM = 11
    def __init__(self, key, mode, iv=None, nonce=None):
        self._w, self._nr = _expand_key(key)
        self._mode = mode
        self._iv = iv or bytes(16)
        self._counter = int.from_bytes((nonce or bytes(8)) + bytes(8), "big") if mode == 6 else 0
        self._prev = self._iv
    @staticmethod
    def new(key, mode, iv=None, nonce=None, **kw):
        if "initial_value" in kw:
            nonce = kw["initial_value"]
        return _AESCipher(key, mode, iv=iv, nonce=nonce)
    def encrypt(self, data):
        if self._mode == 1:
            return b"".join(_encrypt_block(data[i:i+16], self._w, self._nr) for i in range(0, len(data), 16))
        if self._mode == 2:
            out = b""; prev = self._prev
            for i in range(0, len(data), 16):
                blk = bytes(a ^ b for a, b in zip(data[i:i+16], prev))
                enc = _encrypt_block(blk, self._w, self._nr); out += enc; prev = enc
            self._prev = prev
            return out
        if self._mode == 6:
            out = b""
            for i in range(0, len(data), 16):
                ks = _encrypt_block(self._counter.to_bytes(16, "big"), self._w, self._nr)
                chunk = data[i:i+16]
                out += bytes(a ^ b for a, b in zip(chunk, ks))
                self._counter += 1
            return out
        raise ValueError("AES mode not supported by pure-python shim")
    def decrypt(self, data):
        if self._mode == 1:
            return b"".join(_decrypt_block(data[i:i+16], self._w, self._nr) for i in range(0, len(data), 16))
        if self._mode == 2:
            out = b""; prev = self._prev
            for i in range(0, len(data), 16):
                blk = data[i:i+16]
                dec = _decrypt_block(blk, self._w, self._nr)
                out += bytes(a ^ b for a, b in zip(dec, prev)); prev = blk
            self._prev = prev
            return out
        if self._mode == 6:
            return self.encrypt(data)
        raise ValueError("AES mode not supported by pure-python shim")

class _ARC4Cipher:
    def __init__(self, key):
        self._s = list(range(256)); j = 0
        for i in range(256):
            j = (j + self._s[i] + key[i % len(key)]) % 256
            self._s[i], self._s[j] = self._s[j], self._s[i]
        self._i = 0; self._j = 0
    @staticmethod
    def new(key, **kw):
        return _ARC4Cipher(key)
    def _stream(self, data):
        out = bytearray()
        for b in data:
            self._i = (self._i + 1) % 256
            self._j = (self._j + self._s[self._i]) % 256
            self._s[self._i], self._s[self._j] = self._s[self._j], self._s[self._i]
            out.append(b ^ self._s[(self._s[self._i] + self._s[self._j]) % 256])
        return bytes(out)
    def encrypt(self, data): return self._stream(data)
    def decrypt(self, data): return self._stream(data)

def _pad(data, block_size):
    n = block_size - len(data) % block_size
    return data + bytes([n]) * n

def _unpad(data, block_size=None):
    if not data: raise ValueError("empty data")
    n = data[-1]
    if n < 1 or n > len(data): raise ValueError("bad padding")
    return data[:-n]

class _RSAKey:
    """纯 Python RSA 钥（2026-12-19 py 包适配：3 个站 import
    Crypto.Cipher.PKCS1_v1_5 + Crypto.PublicKey.RSA，垫片此前
    没有，装载即 ImportError）。只做 PKCS#1 v1.5 加解密常用路：
    PEM/DER 公私钥解析（PKCS1/PKCS8/SPKI）+ pow 模幂。"""
    def __init__(self, n, e, d=None):
        self.n = n; self.e = e; self.d = d
    def size_in_bytes(self):
        return (self.n.bit_length() + 7) // 8
    def publickey(self):
        return _RSAKey(self.n, self.e)
    def has_private(self):
        return self.d is not None

def _der_read(data, pos):
    tag = data[pos]; pos += 1
    length = data[pos]; pos += 1
    if length & 0x80:
        count = length & 0x7F
        length = int.from_bytes(data[pos:pos+count], "big"); pos += count
    return tag, data[pos:pos+length], pos + length

def _der_ints(data):
    ints = []
    pos = 0
    while pos < len(data):
        tag, body, pos = _der_read(data, pos)
        if tag == 0x02:
            ints.append(int.from_bytes(body, "big"))
        elif tag in (0x30, 0x03):
            inner = body[1:] if tag == 0x03 and body[:1] == b"\x00" else body
            ints.extend(_der_ints(inner))
        elif tag == 0x04:
            ints.extend(_der_ints(body))
    return ints

def _rsa_import_key(key):
    if isinstance(key, _RSAKey):
        return key
    if isinstance(key, str):
        key = key.encode()
    if b"-----BEGIN" in key:
        body = b"".join(line.strip() for line in key.splitlines()
                        if line.strip() and not line.startswith(b"-----"))
        der = base64.b64decode(body)
    else:
        der = key
    ints = _der_ints(der)
    # SPKI: [n, e]；PKCS1 公钥 [n, e]；PKCS1 私钥 [ver, n, e, d, ...]；
    # PKCS8 私钥 [ver, alg..., ver, n, e, d] 取最大的 n 后两位。
    if len(ints) >= 4:
        n = max(ints)
        i = ints.index(n)
        return _RSAKey(n, ints[i+1], ints[i+2] if i + 2 < len(ints) else None)
    if len(ints) == 2:
        return _RSAKey(ints[0], ints[1])
    raise ValueError("无法解析 RSA 密钥")

class _PKCS1v15:
    def __init__(self, key):
        self.key = _rsa_import_key(key)
    @staticmethod
    def new(key):
        return _PKCS1v15(key)
    def encrypt(self, data):
        k = self.key.size_in_bytes()
        if len(data) > k - 11:
            raise ValueError("明文太长")
        ps_len = k - len(data) - 3
        ps = bytes(b if b else 1 for b in os.urandom(ps_len))
        em = b"\x00\x02" + ps + b"\x00" + data
        return pow(int.from_bytes(em, "big"), self.key.e, self.key.n).to_bytes(k, "big")
    def decrypt(self, data, sentinel=None):
        k = self.key.size_in_bytes()
        if self.key.d is None:
            raise ValueError("无私钥不能解密")
        em = pow(int.from_bytes(data, "big"), self.key.d, self.key.n).to_bytes(k, "big")
        if em[:2] != b"\x00\x02":
            if sentinel is not None:
                return sentinel
            raise ValueError("填充校验失败")
        sep = em.find(b"\x00", 2)
        return em[sep+1:]

def _ensure_crypto_shim():
    try:
        import Crypto  # noqa: F401
        return False
    except Exception:
        pass
    import hashlib as _hashlib
    crypto = types.ModuleType("Crypto")
    cipher_mod = types.ModuleType("Crypto.Cipher")
    cipher_mod.AES = _AESCipher
    cipher_mod.ARC4 = _ARC4Cipher
    cipher_mod.PKCS1_v1_5 = _PKCS1v15
    pubkey_mod = types.ModuleType("Crypto.PublicKey")
    rsa_mod = types.ModuleType("Crypto.PublicKey.RSA")
    rsa_mod.import_key = _rsa_import_key
    rsa_mod.RsaKey = _RSAKey
    pubkey_mod.RSA = rsa_mod
    cipher_mod.MODE_ECB = 1; cipher_mod.MODE_CBC = 2; cipher_mod.MODE_CTR = 6
    util_mod = types.ModuleType("Crypto.Util")
    pad_mod = types.ModuleType("Crypto.Util.Padding")
    pad_mod.pad = _pad; pad_mod.unpad = _unpad
    hash_mod = types.ModuleType("Crypto.Hash")
    hash_mod.MD5 = _hashlib.md5; hash_mod.SHA256 = _hashlib.sha256; hash_mod.SHA1 = _hashlib.sha1
    sys.modules["Crypto"] = crypto
    sys.modules["Crypto.Cipher"] = cipher_mod
    sys.modules["Crypto.Util"] = util_mod
    sys.modules["Crypto.Util.Padding"] = pad_mod
    sys.modules["Crypto.Hash"] = hash_mod
    sys.modules["Crypto.PublicKey"] = pubkey_mod
    sys.modules["Crypto.PublicKey.RSA"] = rsa_mod
    sys.modules["Cryptodome"] = crypto
    sys.modules["Cryptodome.Cipher"] = cipher_mod
    sys.modules["Cryptodome.Util"] = util_mod
    sys.modules["Cryptodome.Util.Padding"] = pad_mod
    sys.modules["Cryptodome.Hash"] = hash_mod
    sys.modules["Cryptodome.PublicKey"] = pubkey_mod
    sys.modules["Cryptodome.PublicKey.RSA"] = rsa_mod
    return True

_cache_file_lock = threading.Lock()


# ---------------------------------------------------------------------------
# 宿主注入对象（CatVod 新 API，2026-12-15 补齐）
#
# 新写法蜘蛛不再自己 import requests 取页，而是靠宿主在 init 前注入
# self.net / self.local / self.dialog / self.js / self.loadModule /
# self.loadSpider。咱们桥此前只给了旧的 fetch/post/getCache，imported_py
# 里的新站（禁果短剧 site_24.py、短剧one one.py）一进 catalog 就
# AttributeError: 'Spider' object has no attribute 'net' 整站打不开。
# 这里按新 API 口径把注入对象补齐，底层仍走既有 _do_http 链
# （重试补头 + cloudscraper 过盾），不另开一条网络路。
# ---------------------------------------------------------------------------


class _NetResponse(dict):
    """net.req 的回包：dict 形态（error/code/content/headers/
    contentType/url），另挂属性别名兼容顺手写 .text/.status_code 的站。"""

    @property
    def text(self):
        content = self.get("content")
        if isinstance(content, bytes):
            return content.decode("utf-8", "ignore")
        return "" if content is None else str(content)

    @property
    def content(self):
        return self.get("content")

    @property
    def status_code(self):
        return self.get("code") or 0

    @property
    def headers(self):
        return self.get("headers") or {}

    @property
    def url(self):
        return self.get("url") or ""

    def json(self):
        return json.loads(self.text)


class _StreamReader:
    """net.openStream 的 reader：read(size) 逐块回 bytes，结束回 None。"""

    def __init__(self, data, code=200, headers=None, url=""):
        self._data = data or b""
        self._pos = 0
        self.code = code
        self.headers = dict(headers or {})
        self.url = url
        self.contentType = self.headers.get("Content-Type", "") or self.headers.get(
            "content-type", ""
        )
        self._closed = False

    def read(self, size=65536):
        if self._closed or self._pos >= len(self._data):
            return None
        try:
            size = int(size)
        except Exception:
            size = 65536
        size = min(max(size, 1), 1048576)
        chunk = self._data[self._pos : self._pos + size]
        self._pos += len(chunk)
        return chunk

    def close(self):
        self._closed = True

    def __enter__(self):
        return self

    def __exit__(self, *args):
        self.close()
        return False


class _WsConnection:
    """net.connect 的连接句柄：send 回布尔，close/cancel 停。"""

    def __init__(self, ws):
        self._ws = ws
        self._closed = False

    def send(self, data):
        if self._closed:
            return False
        try:
            self._ws.send(data)
            return True
        except Exception:
            return False

    def close(self):
        self._closed = True
        try:
            self._ws.close()
        except Exception:
            pass

    def cancel(self):
        self.close()


class _NetBridge:
    """self.net：req/json/session/batch/map/cached/stream/download/ws。

    Cookie 罐按实例隔离：主 net 一份，session() 子会话各自一份，
    关子会话不影响父站点。options 口径与 CatVod 新 API 一致：
    params/headers/method/postType/data/body/buffer/timeout(毫秒)/
    callTimeout/redirect/cookie。
    """

    def __init__(self):
        self._cookies = {}  # host -> {name: value}
        self._cookie_lock = threading.Lock()
        self._cache = {}  # key -> (expire_at, value)
        self._cache_lock = threading.Lock()
        self._closed = False

    # -- 基础请求 ------------------------------------------------------
    def req(self, url, options=None):
        opts = dict(options or {})
        if opts.get("async") is not None or opts.get("complete") is not None:
            return _NetResponse(
                error="net.req 不支持 async/complete 选项",
                code=0,
                content="",
                headers={},
                contentType="",
                url=str(url or ""),
            )
        try:
            full_url = self._with_params(str(url or ""), opts.get("params"))
            headers = {
                str(k): str(v) for k, v in dict(opts.get("headers") or {}).items()
            }
            data = self._encode_body(opts, headers)
            method = str(opts.get("method") or "").upper()
            if not method:
                method = "POST" if data is not None else "GET"
            if method in ("GET", "HEAD"):
                data = None
            timeout_ms = opts.get("timeout", 10000)
            call_ms = opts.get("callTimeout")
            if call_ms:
                try:
                    timeout_ms = min(float(timeout_ms), float(call_ms))
                except Exception:
                    pass
            timeout = _norm_timeout(float(timeout_ms) / 1000.0)
            # cookies 选项（dict/串）与 headers 里的 Cookie 合并，
            # 不丢；cookie 布尔是 Cookie 罐开关，两者可同用。
            if opts.get("cookies"):
                headers = _merge_cookie_header(headers, opts.get("cookies"))
            use_cookie = bool(opts.get("cookie"))
            if use_cookie:
                cookie = self._cookie_header(full_url)
                if cookie and not any(
                    k.lower() == "cookie" for k in headers
                ):
                    headers["Cookie"] = cookie
            result = _do_http(
                method,
                full_url,
                headers=headers,
                data=data,
                timeout=timeout,
                redirect=opts.get("redirect") != 0,
                proxies=opts.get("proxies", opts.get("proxy")),
            )
        except Exception as error:
            return _NetResponse(
                error=str(error) or type(error).__name__,
                code=0,
                content="",
                headers={},
                contentType="",
                url=str(url or ""),
            )
        if use_cookie:
            self._store_cookies(full_url, result.headers)
        raw = result.content or b""
        buffer_mode = opts.get("buffer") or 0
        if buffer_mode == 1:
            content = list(raw)
        elif buffer_mode == 2:
            content = base64.b64encode(raw).decode("ascii")
        elif buffer_mode == 3:
            content = raw
        else:
            content = result.text
        resp_headers = dict(result.headers or {})
        content_type = ""
        for key, value in resp_headers.items():
            if str(key).lower() == "content-type":
                content_type = str(value)
                break
        return _NetResponse(
            code=int(result.status_code or 0),
            content=content,
            headers=resp_headers,
            contentType=content_type,
            url=result.url or full_url,
        )

    def json(self, url, options=None):
        result = self.req(url, options)
        if result.get("error"):
            raise RuntimeError(str(result["error"]))
        code = int(result.get("code") or 0)
        if not 200 <= code < 300:
            raise RuntimeError("HTTP %s" % code)
        return json.loads(result.text)

    # 顺手别名：个别站把 net 当 requests 用
    def get(self, url, options=None):
        return self.req(url, options)

    def post(self, url, options=None):
        opts = dict(options or {})
        opts.setdefault("method", "POST")
        return self.req(url, opts)

    def request(self, method, url, options=None):
        opts = dict(options or {})
        opts["method"] = method
        return self.req(url, opts)

    @staticmethod
    def _with_params(url, params):
        if not params:
            return url
        from urllib.parse import parse_qsl, urlencode, urlsplit, urlunsplit

        pairs = []
        if isinstance(params, dict):
            items = params.items()
        else:
            items = params
        for key, value in items:
            if value is None:
                continue
            if isinstance(value, (list, tuple)):
                for item in value:
                    if item is not None:
                        pairs.append((str(key), str(item)))
            else:
                pairs.append((str(key), str(value)))
        if not pairs:
            return url
        parts = urlsplit(url)
        existing = parse_qsl(parts.query, keep_blank_values=True)
        query = urlencode(existing + pairs)
        return urlunsplit(
            (parts.scheme, parts.netloc, parts.path, query, parts.fragment)
        )

    @staticmethod
    def _encode_body(opts, headers):
        if "data" in opts and "body" in opts:
            raise ValueError("data 与 body 互斥，只能传一个")
        if "body" in opts and opts["body"] is not None:
            body = opts["body"]
            if isinstance(body, (bytes, bytearray)):
                return bytes(body)
            if isinstance(body, (list, tuple)):
                return bytes(bytearray(int(b) & 0xFF for b in body))
            return str(body).encode("utf-8")
        if "data" not in opts or opts["data"] is None:
            return None
        data = opts["data"]
        post_type = str(opts.get("postType") or "json").lower()
        if post_type == "form":
            from urllib.parse import urlencode

            fields = {
                str(k): str(v).strip()
                for k, v in dict(data).items()
                if v is not None
            }
            headers.setdefault(
                "Content-Type", "application/x-www-form-urlencoded"
            )
            return urlencode(fields).encode("utf-8")
        if post_type == "form-data":
            boundary = "----huoyi%d" % int(time.time() * 1000)
            chunks = []
            for key, value in dict(data).items():
                if value is None:
                    continue
                chunks.append(
                    (
                        "--%s\r\nContent-Disposition: form-data; "
                        'name="%s"\r\n\r\n%s\r\n'
                        % (boundary, key, str(value).strip())
                    ).encode("utf-8")
                )
            chunks.append(("--%s--\r\n" % boundary).encode("utf-8"))
            headers.setdefault(
                "Content-Type", "multipart/form-data; boundary=%s" % boundary
            )
            return b"".join(chunks)
        headers.setdefault("Content-Type", "application/json")
        return json.dumps(data, ensure_ascii=False).encode("utf-8")

    # -- Cookie / UA ---------------------------------------------------
    @staticmethod
    def _host_of(url):
        try:
            from urllib.parse import urlsplit

            return urlsplit(str(url or "")).hostname or ""
        except Exception:
            return ""

    def _cookie_header(self, url):
        host = self._host_of(url)
        with self._cookie_lock:
            jar = dict(self._cookies.get(host) or {})
        return "; ".join("%s=%s" % item for item in jar.items())

    def _store_cookies(self, url, headers):
        host = self._host_of(url)
        if not host:
            return
        for key, value in dict(headers or {}).items():
            if str(key).lower() == "set-cookie":
                self.setCookie(url, str(value))

    def getCookie(self, url):
        return self._cookie_header(url)

    def setCookie(self, url, cookie):
        host = self._host_of(url)
        text = str(cookie or "").strip()
        if not host or "=" not in text:
            return False
        first = text.split(";", 1)[0].strip()
        name, _, value = first.partition("=")
        name = name.strip()
        if not name:
            return False
        expired = "max-age=0" in text.lower().replace(" ", "")
        with self._cookie_lock:
            jar = self._cookies.setdefault(host, {})
            if expired:
                jar.pop(name, None)
            else:
                jar[name] = value.strip()
        return True

    def getUserAgent(self):
        return _DEFAULT_UA

    # -- Session -------------------------------------------------------
    def session(self):
        return _NetSession(self)

    def close(self):
        # 共用 self.net 不许被子蜘蛛关掉：主 net 的 close 是空操作，
        # 子 session 用自己的 close。
        return None

    def __enter__(self):
        return self

    def __exit__(self, *args):
        return False

    # -- 并发 ----------------------------------------------------------
    def batch(self, requests, concurrency=4):
        items = list(requests or [])
        if not items:
            return []

        def run(item):
            if isinstance(item, dict):
                return self.req(item.get("url") or "", item.get("options"))
            if isinstance(item, (list, tuple)) and item:
                return self.req(item[0], item[1] if len(item) > 1 else None)
            return self.req(str(item))

        return self._parallel(items, lambda item, index: run(item), concurrency)

    def map(self, items, mapper, concurrency=4):
        return self._parallel(list(items or []), mapper, concurrency)

    @staticmethod
    def _parallel(items, fn, concurrency):
        if not items:
            return []
        try:
            workers = int(concurrency or 4)
        except Exception:
            workers = 4
        workers = min(max(workers, 1), 16, len(items))
        if workers == 1:
            return [fn(item, index) for index, item in enumerate(items)]
        from concurrent.futures import ThreadPoolExecutor

        results = [None] * len(items)
        first_error = []

        def task(index, item):
            try:
                results[index] = fn(item, index)
            except Exception as error:
                if not first_error:
                    first_error.append(error)

        with ThreadPoolExecutor(max_workers=workers) as pool:
            futures = [
                pool.submit(task, index, item) for index, item in enumerate(items)
            ]
            for future in futures:
                future.result()
        if first_error:
            raise first_error[0]
        return results

    def sleep(self, ms):
        try:
            time.sleep(max(float(ms), 0.0) / 1000.0)
        except Exception:
            pass

    # -- TTL 缓存 ------------------------------------------------------
    def cached(self, key, options, loader):
        opts = dict(options or {})
        ttl_ms = opts.get("ttl")
        if ttl_ms is None:
            raise ValueError("net.cached 必须给 ttl（毫秒）")
        ttl = float(ttl_ms) / 1000.0
        if ttl <= 0:
            return loader()
        now = time.time()
        with self._cache_lock:
            entry = self._cache.get(str(key))
        if entry is not None and entry[0] > now:
            return entry[1]
        if entry is not None and opts.get("stale", True):
            self.refresh(key, options, loader)
            return entry[1]
        value = loader()
        with self._cache_lock:
            self._cache[str(key)] = (time.time() + ttl, value)
        return value

    def cachedText(self, key, options, loader):
        value = self.cached(key, options, loader)
        if isinstance(value, str):
            return value
        return json.dumps(value, ensure_ascii=False)

    def peek(self, key):
        with self._cache_lock:
            entry = self._cache.get(str(key))
        return entry[1] if entry is not None else None

    def refresh(self, key, options, loader):
        opts = dict(options or {})
        ttl = float(opts.get("ttl") or 0) / 1000.0

        def run():
            try:
                value = loader()
            except Exception:
                return
            with self._cache_lock:
                self._cache[str(key)] = (time.time() + ttl, value)

        threading.Thread(target=run, daemon=True).start()
        return self.peek(key)

    def clearCache(self, key=None):
        with self._cache_lock:
            if key is None:
                self._cache.clear()
            else:
                self._cache.pop(str(key), None)

    # -- 流 / 下载 -----------------------------------------------------
    def openStream(self, url, options=None):
        opts = dict(options or {})
        opts["buffer"] = 3
        result = self.req(url, opts)
        if result.get("error"):
            raise RuntimeError(str(result["error"]))
        return _StreamReader(
            result.get("content") or b"",
            code=int(result.get("code") or 0),
            headers=result.get("headers") or {},
            url=result.get("url") or str(url or ""),
        )

    def stream(self, source, options=None):
        if isinstance(source, str):
            opts = dict(options or {})
            opts["buffer"] = 3
            result = self.req(source, opts)
            if result.get("error"):
                raise RuntimeError(str(result["error"]))
            return {
                "code": int(result.get("code") or 0),
                "contentType": result.get("contentType") or "",
                "stream": result.get("content") or b"",
                "headers": result.get("headers") or {},
            }
        iterable = source() if callable(source) else source
        chunks = []
        for chunk in iterable:
            if chunk is None:
                continue
            if isinstance(chunk, str):
                chunks.append(chunk.encode("utf-8"))
            else:
                chunks.append(bytes(chunk))
        return b"".join(chunks)

    def download(self, url, path, options=None):
        opts = dict(options or {})
        req_opts = {
            k: v
            for k, v in opts.items()
            if k not in ("maxBytes", "size", "threads")
        }
        req_opts["buffer"] = 3
        result = self.req(url, req_opts)
        if result.get("error"):
            raise RuntimeError(str(result["error"]))
        data = result.get("content") or b""
        max_bytes = opts.get("maxBytes")
        if max_bytes and len(data) > int(max_bytes):
            raise RuntimeError("下载超过 maxBytes 上限")
        expected = opts.get("size")
        if expected and len(data) != int(expected):
            raise RuntimeError("下载大小与预期不符")
        parent = os.path.dirname(os.path.abspath(str(path)))
        if parent:
            os.makedirs(parent, exist_ok=True)
        with open(str(path), "wb") as handle:
            handle.write(data)
        return True

    # -- WebSocket -----------------------------------------------------
    def ws(self, url, options=None):
        opts = dict(options or {})
        try:
            import websocket
        except Exception:
            return _NetResponse(
                error="websocket-client 不可用", code=0, content=""
            )
        headers = [
            "%s: %s" % item
            for item in dict(opts.get("headers") or {}).items()
        ]
        timeout = _norm_timeout(float(opts.get("timeout") or 10000) / 1000.0)
        try:
            conn = websocket.create_connection(
                str(url), header=headers, timeout=timeout
            )
            try:
                if opts.get("body") is not None:
                    conn.send(opts["body"])
                elif opts.get("data") is not None:
                    conn.send(json.dumps(opts["data"], ensure_ascii=False))
                content = conn.recv()
            finally:
                conn.close()
        except Exception as error:
            return _NetResponse(error=str(error), code=0, content="")
        return _NetResponse(code=101, content=content, headers={}, contentType="")

    def connect(self, url, options, callback):
        opts = dict(options or {})
        try:
            import websocket
        except Exception as error:
            raise RuntimeError("websocket-client 不可用") from error
        headers = [
            "%s: %s" % item
            for item in dict(opts.get("headers") or {}).items()
        ]
        timeout = _norm_timeout(float(opts.get("timeout") or 10000) / 1000.0)
        conn = websocket.create_connection(
            str(url), header=headers, timeout=timeout
        )
        handle = _WsConnection(conn)

        def emit(event):
            try:
                callback(handle, event)
            except Exception:
                pass

        def run():
            emit({"type": "open", "code": 101})
            try:
                while not handle._closed:
                    message = conn.recv()
                    if message is None or message == "":
                        break
                    emit(
                        {
                            "type": "message",
                            "binary": isinstance(message, bytes),
                            "content": message,
                        }
                    )
                emit({"type": "close"})
            except Exception as error:
                if not handle._closed:
                    emit({"type": "error", "error": str(error)})

        threading.Thread(target=run, daemon=True).start()
        return handle


class _NetSession(_NetBridge):
    """子 Session：独立 Cookie 罐，close 只释放自己。"""

    def __init__(self, parent):
        super().__init__()
        self._parent = parent

    def close(self):
        self._closed = True
        with self._cookie_lock:
            self._cookies.clear()


class _LocalStore:
    """self.local：小型持久化设置，按站点隔离（借蜘蛛缓存文件存，
    local: 前缀与旧 getCache 键分开，互不串）。"""

    def __init__(self, spider):
        self._spider = spider

    def get(self, key, default=None):
        value = self._spider.getCache("local:" + str(key), None)
        return default if value is None else value

    def set(self, key, value):
        self._spider.setCache("local:" + str(key), value)
        return None

    def delete(self, key):
        self._spider.delCache("local:" + str(key))
        return None


class _DialogBridge:
    """self.dialog：壳里没有蜘蛛弹窗 UI，如实回 None（取消），
    蜘蛛按取消分支走，不再 AttributeError 整站挂。"""

    def __call__(self, options=None, on_action=None):
        return None

    def show(self, options=None, on_action=None):
        return None


class _JsBridge:
    """self.js：py 桥里没有 JS 引擎，eval 明说不支持，不假装。"""

    def eval(self, source, options=None):
        raise RuntimeError("py 桥暂不支持 self.js.eval")



def _ensure_base_spider_stub():
    if "base.spider" in sys.modules:
        return
    try:
        import base.spider  # noqa: F401
        return
    except Exception:
        pass
    base_module = types.ModuleType("base")
    spider_module = types.ModuleType("base.spider")

    class BaseSpider:
        # 宿主注入对象：类属性兜底（蜘蛛 __init__ 没调 super 也能拿到
        # net），_load_spider 时再换成每站独立实例（Cookie 罐隔离）。
        net = _NetBridge()
        local = None
        dialog = _DialogBridge()
        js = _JsBridge()

        def __init__(self, *args, **kwargs):
            self.net = _NetBridge()
            self.local = _LocalStore(self)
            self.dialog = _DialogBridge()
            self.js = _JsBridge()

        def proxyUrl(self, params=None, local=True):
            """生成回打本机代理的地址：proxy://do=py&siteKey=<站>&业务参数，
            壳侧 resolveCoverUrl/local_proxy_route 按 siteKey 分发回
            本站 proxy/localProxy。"""
            from urllib.parse import urlencode

            query = {"do": "py"}
            site_key = getattr(self, "_huoyi_site_key", "") or ""
            if site_key:
                query["siteKey"] = site_key
            if isinstance(params, dict):
                for key, value in params.items():
                    if value is None or key in ("do", "siteKey"):
                        continue
                    query[str(key)] = str(value)
            return "proxy://" + urlencode(query)

        def getProxyUrl(self, local=True):
            if isinstance(local, dict):
                return self.proxyUrl(local)
            return self.proxyUrl({}, local=bool(local))

        def loadModule(self, name):
            """加载蜘蛛同目录下的本地模块（站点隔离，不进全局包）。"""
            base_dir = os.path.dirname(getattr(self, "_huoyi_path", "") or "")
            file_name = str(name or "")
            if not file_name.endswith(".py"):
                file_name += ".py"
            path = os.path.join(base_dir, file_name)
            if not os.path.isfile(path):
                raise ImportError("本地模块不存在：%s" % file_name)
            digest = hashlib.md5(path.encode("utf-8")).hexdigest()[:12]
            module_name = "py_spider_mod_%s" % digest
            spec = importlib.util.spec_from_file_location(module_name, path)
            module = importlib.util.module_from_spec(spec)
            sys.modules[module_name] = module
            spec.loader.exec_module(module)
            return module

        def loadSpider(self, name):
            """加载同目录子蜘蛛并注入同一套宿主对象。"""
            module = self.loadModule(name)
            spider_class = getattr(module, "Spider", None)
            if spider_class is None:
                raise ImportError("子蜘蛛缺少 class Spider：%s" % name)
            child = spider_class()
            _inject_host_objects(child, getattr(self, "_huoyi_path", ""))
            child._huoyi_site_key = getattr(self, "_huoyi_site_key", "")
            return child

        def _cache_state(self):
            state = getattr(self, "_huoyi_cache_state", None)
            if state is None:
                with _cache_file_lock:
                    state = getattr(self, "_huoyi_cache_state", None)
                    if state is None:
                        state = {
                            "entries": {},
                            "lock": threading.Lock(),
                            "loaded_path": None,
                        }
                        self._huoyi_cache_state = state
            path = getattr(self, "_huoyi_cache_path", None)
            if path and state["loaded_path"] != path:
                with state["lock"]:
                    if state["loaded_path"] != path:
                        try:
                            with open(path, "r", encoding="utf-8") as handle:
                                raw = json.load(handle)
                        except Exception:
                            raw = None
                        if isinstance(raw, dict):
                            now = time.time()
                            for key, item in raw.items():
                                if not isinstance(item, dict) or "v" not in item:
                                    continue
                                exp = item.get("exp")
                                if exp is not None:
                                    try:
                                        if float(exp) <= now:
                                            continue
                                    except Exception:
                                        continue
                                if str(key) not in state["entries"]:
                                    state["entries"][str(key)] = item
                        state["loaded_path"] = path
            return state

        def _cache_save(self, state):
            path = getattr(self, "_huoyi_cache_path", None)
            if not path:
                return
            with state["lock"]:
                snapshot = dict(state["entries"])
            serializable = {}
            for key, item in snapshot.items():
                try:
                    json.dumps(item, ensure_ascii=False)
                except Exception:
                    continue
                serializable[key] = item
            try:
                data = json.dumps(serializable, ensure_ascii=False)
            except Exception:
                return
            try:
                parent = os.path.dirname(path)
                if parent:
                    os.makedirs(parent, exist_ok=True)
                tmp = path + ".tmp"
                with open(tmp, "w", encoding="utf-8") as handle:
                    handle.write(data)
                os.replace(tmp, path)
            except Exception:
                return

        def getCache(self, key, default=None):
            state = self._cache_state()
            item = state["entries"].get(str(key))
            if item is None:
                return default
            exp = item.get("exp")
            if exp is not None:
                try:
                    expired = float(exp) <= time.time()
                except Exception:
                    expired = False
                if expired:
                    with state["lock"]:
                        state["entries"].pop(str(key), None)
                    return default
            return item.get("v")

        def setCache(self, key, value, ttl=None, **kw):
            if ttl is None:
                for name in ("expire", "expires", "expires_in"):
                    if name in kw and kw[name] is not None:
                        ttl = kw[name]
                        break
            exp = None
            if ttl is not None:
                try:
                    exp = time.time() + float(ttl)
                except Exception:
                    exp = None
            state = self._cache_state()
            with state["lock"]:
                state["entries"][str(key)] = {"v": value, "exp": exp}
            self._cache_save(state)
            return True

        def putCache(self, key, value, ttl=None, **kw):
            return self.setCache(key, value, ttl=ttl, **kw)

        def delCache(self, key):
            state = self._cache_state()
            with state["lock"]:
                existed = state["entries"].pop(str(key), None) is not None
            if existed:
                self._cache_save(state)
            return existed

        def fetch(self, url, headers=None, cookies=None, timeout=None, **kw):
            timeout = kw.get("timeout", timeout)
            url = _NetBridge._with_params(str(url or ""), kw.get("params"))
            return _do_http(
                "GET", url, headers, cookies or kw.get("cookies"),
                timeout=timeout, proxies=kw.get("proxies", kw.get("proxy")),
            )

        def get(self, url, headers=None, cookies=None, timeout=None, **kw):
            return self.fetch(url, headers, cookies, timeout, **kw)

        def post(self, url, headers=None, cookies=None, data=None, payload=None, timeout=None, **kw):
            if "json" in kw:
                payload = kw.pop("json")
            url = _NetBridge._with_params(str(url or ""), kw.get("params"))
            return _do_http(
                "POST", url, headers, cookies or kw.get("cookies"), data,
                payload, timeout=timeout,
                proxies=kw.get("proxies", kw.get("proxy")),
            )

        def request(self, method, url, headers=None, cookies=None, data=None, timeout=None, **kw):
            url = _NetBridge._with_params(str(url or ""), kw.get("params"))
            return _do_http(
                method, url, headers, cookies or kw.get("cookies"), data,
                timeout=timeout, proxies=kw.get("proxies", kw.get("proxy")),
            )

    for alias in (
        "BaseSpider",
        "Spider",
        "SpiderBase",
        "_BaseSpider",
        "_Base",
        "_Spider",
        "_B",
        "Base",
        "Spidaer",
        "BaseSpile",
    ):
        setattr(spider_module, alias, BaseSpider)

    def _base_getattr(name):
        if name.startswith("__") and name.endswith("__"):
            raise AttributeError(name)
        return BaseSpider

    spider_module.__getattr__ = _base_getattr
    base_module.spider = spider_module
    if "base" not in sys.modules:
        sys.modules["base"] = base_module
    sys.modules["base.spider"] = spider_module
    if "spider" not in sys.modules:
        try:
            import spider  # noqa: F401
        except Exception:
            plain_module = types.ModuleType("spider")
            plain_module.Spider = BaseSpider
            plain_module.BaseSpider = BaseSpider
            plain_module.__getattr__ = _base_getattr
            sys.modules["spider"] = plain_module


def _default_is_video_format(url=None):
    path = str(url or "").split("?")[0].lower()
    return path.endswith(
        (".m3u8", ".mp4", ".mp3", ".flv", ".mkv", ".mov", ".ts", ".aac")
    )


_DEFAULT_IMPLS = {
    "getName": lambda: "仅播放",
    "init": lambda extend="": None,
    "homeContent": lambda filter=None: {
        "class": [],
        "list": [
            {
                "vod_id": "play",
                "vod_name": "仅播放",
                "vod_pic": "",
                "vod_remarks": "仅播放模式",
            },
        ],
    },
    "homeVideoContent": lambda: {"list": []},
    "categoryContent": lambda tid=None, pg=1, filter=None, extend=None: {
        "list": [],
        "page": pg,
        "pagecount": 1,
    },
    "detailContent": lambda ids=None: {
        "list": [
            {
                "vod_id": "play",
                "vod_name": "仅播放",
                "vod_pic": "",
                "vod_content": "仅播放模式",
                "vod_play_from": "默认",
                "vod_play_url": "正片$play",
            },
        ],
    },
    "searchContent": lambda key=None, quick=False, pg="1": {"list": [], "page": 1},
    "getDependence": lambda: [],
    "destroy": lambda: None,
    "localProxy": lambda param=None: [
        404,
        "text/plain",
        "localProxy not implemented",
        {},
    ],
    "isVideoFormat": _default_is_video_format,
    "manualVideoCheck": lambda: False,
    "action": lambda action=None: "",
}


def _inject_host_objects(spider, path=""):
    """init 前注入宿主对象（net/local/dialog/js）。

    蜘蛛形态五花八门：继承咱们 BaseSpider 的、自己定义空基类的、
    __init__ 里把 self.net=None 等宿主注入的、压根没基类的——
    只要实例上没有可用的 net/local，就在这里补上每站独立实例。
    蜘蛛自己已经备好 net 的（自测替身等）不覆盖。"""
    if path:
        spider._huoyi_path = path
    if getattr(spider, "net", None) is None:
        spider.net = _NetBridge()
    if getattr(spider, "local", None) is None:
        # local 落盘借 getCache/setCache；没继承基类的蜘蛛没有这
        # 三方法，先给它补上同一套缓存实现再挂 local。
        if not callable(getattr(spider, "getCache", None)):
            _ensure_base_spider_stub()
            base = sys.modules["base.spider"].BaseSpider
            for name in (
                "_cache_state",
                "_cache_save",
                "getCache",
                "setCache",
                "putCache",
                "delCache",
            ):
                setattr(spider, name, getattr(base, name).__get__(spider))
        spider.local = _LocalStore(spider)
    if getattr(spider, "dialog", None) is None:
        spider.dialog = _DialogBridge()
    if getattr(spider, "js", None) is None:
        spider.js = _JsBridge()
    return spider


def _fill_defaults(spider):
    filled = []
    for name, impl in _DEFAULT_IMPLS.items():
        if name == "playerContent":
            continue
        if not callable(getattr(spider, name, None)):
            setattr(spider, name, impl)
            filled.append(name)
    spider._huoyi_filled = filled
    return filled


class _Dummy:
    def __call__(self, *args, **kwargs):
        return _Dummy()

    def __getattr__(self, name):
        return _Dummy()

    def __mro_entries__(self, bases):
        raise ImportError("stubbed module member used as a base class")

    def __iter__(self):
        return iter(())

    def __str__(self):
        return ""

    def __bool__(self):
        return False


def _make_dummy_module(name):
    module = types.ModuleType(name)
    module.__path__ = []
    module.__getattr__ = lambda attr: _Dummy()
    return module


class _RequestsResponse:
    def __init__(self, status, headers, body, url):
        self.status_code = status
        self.headers = headers
        self._body = body
        self.url = url

    @property
    def content(self):
        return self._body

    @property
    def text(self):
        return self._body.decode("utf-8", "ignore")

    def json(self):
        return json.loads(self.text)

    def raise_for_status(self):
        if self.status_code >= 400:
            raise RuntimeError("HTTP %s" % self.status_code)


def _make_requests_module():
    def _request(method, url, **kwargs):
        headers = dict(kwargs.get("headers") or {})
        body = kwargs.get("data")
        payload = kwargs.get("json")
        # cookies/proxies/params/auth 不丢（2026-12-19 用户令
        # UA/Cookie/自定义代理）：params 拼查询串，auth 转
        # Basic 头，cookies 与 headers 合并，proxies 进 _do_http。
        url = _NetBridge._with_params(str(url or ""), kwargs.get("params"))
        auth = kwargs.get("auth")
        if auth and not any(k.lower() == "authorization" for k in headers):
            try:
                user, password = auth
                token = base64.b64encode(
                    ("%s:%s" % (user, password)).encode("utf-8")
                ).decode("ascii")
                headers["Authorization"] = "Basic " + token
            except Exception:
                pass
        result = _do_http(
            method,
            url,
            headers=headers,
            cookies=kwargs.get("cookies"),
            data=body,
            payload=payload,
            timeout=kwargs.get("timeout"),
            redirect=kwargs.get("allow_redirects", True),
            proxies=kwargs.get("proxies", kwargs.get("proxy")),
        )
        return _RequestsResponse(
            result.status_code, result.headers, result.content, result.url
        )

    class _Session:
        def __init__(self):
            self.headers = {}
            self.cookies = {}
            self.proxies = {}

        def request(self, method, url, **kwargs):
            merged = dict(self.headers)
            merged.update(kwargs.get("headers") or {})
            kwargs["headers"] = merged
            if self.cookies and not kwargs.get("cookies"):
                kwargs["cookies"] = dict(self.cookies)
            if self.proxies and "proxies" not in kwargs:
                kwargs["proxies"] = dict(self.proxies)
            return _request(method, url, **kwargs)

        def get(self, url, **kwargs):
            return self.request("GET", url, **kwargs)

        def post(self, url, **kwargs):
            return self.request("POST", url, **kwargs)

        def close(self):
            return None

    module = types.ModuleType("requests")
    module.get = lambda url, **kwargs: _request("GET", url, **kwargs)
    module.post = lambda url, **kwargs: _request("POST", url, **kwargs)
    module.head = lambda url, **kwargs: _request("HEAD", url, **kwargs)
    module.put = lambda url, **kwargs: _request("PUT", url, **kwargs)
    module.delete = lambda url, **kwargs: _request("DELETE", url, **kwargs)
    module.request = _request
    module.Session = _Session
    exceptions = types.ModuleType("requests.exceptions")

    class _RequestException(Exception):
        pass

    exceptions.RequestException = _RequestException
    exceptions.HTTPError = _RequestException
    exceptions.ConnectionError = _RequestException
    exceptions.Timeout = _RequestException
    module.exceptions = exceptions
    return module


def _patch_real_requests(requests):
    """真 requests 库在包时蜘蛛直用它，绕过 _do_http 的重试/补头链，
    连接被远端断开就整页报错（941ct catalog 实报）。给 Session.request
    与 api 入口包一层：连接类失败换新连接重试、补默认 UA/Referer。
    幂等，只包一次；cloudscraper 内部会话同样受益。"""
    if getattr(requests, "_huoyi_retry_patched", False):
        return
    try:
        import time

        def _is_conn_error(error):
            text = "%s %s" % (type(error).__name__, error)
            return any(
                marker in text
                for marker in (
                    "ConnectionError",
                    "RemoteDisconnected",
                    "Remote end closed",
                    "Connection reset",
                    "Connection aborted",
                    "Broken pipe",
                    "EOF occurred",
                )
            )

        def _wrap(original):
            def wrapped(self_or_method, *args, **kwargs):
                # Session.request(self, method, url) 与 api.request(method, url)
                url = ""
                if args:
                    url = str(args[-1]) if len(args) > 1 else str(args[0])
                url = str(kwargs.get("url") or url)
                headers = dict(kwargs.get("headers") or {})
                kwargs["headers"] = _fill_default_headers(headers, url)
                # 壳出口代理注入真 requests：蜘蛛没给 proxies、
                # Session 也没设时才补，蜘蛛显式 proxies={} 直连不覆盖。
                if _shell_proxy_url and "proxies" not in kwargs:
                    session_proxies = getattr(self_or_method, "proxies", None)
                    if not session_proxies:
                        kwargs["proxies"] = {
                            "http": _shell_proxy_url,
                            "https": _shell_proxy_url,
                        }
                last = None
                for attempt in range(3):
                    try:
                        return original(self_or_method, *args, **kwargs)
                    except Exception as error:
                        last = error
                        if not _is_conn_error(error) or attempt == 2:
                            raise
                        time.sleep(0.6 * (attempt + 1))
                raise last

            return wrapped

        session_cls = requests.Session
        session_cls.request = _wrap(session_cls.request)
        requests._huoyi_retry_patched = True
    except Exception:
        pass


def _ensure_requests_stub():
    if "requests" in sys.modules:
        _patch_real_requests(sys.modules["requests"])
        return False
    try:
        import requests  # noqa: F401
        _patch_real_requests(requests)
        return False
    except ImportError:
        pass
    sys.modules["requests"] = _make_requests_module()
    return True


def _load_spider(path):
    import os

    mtime = os.path.getmtime(path)
    cached = _instances.get(path)
    if cached is not None and cached[0] == mtime:
        return cached[1]
    _ensure_base_spider_stub()
    _ensure_crypto_shim()
    stubbed = []
    if _ensure_requests_stub():
        stubbed.append("requests")
    digest = hashlib.md5(path.encode("utf-8")).hexdigest()[:12]
    module_name = "py_spider_%s" % digest
    spec = importlib.util.spec_from_file_location(module_name, path)
    if spec is None or spec.loader is None:
        raise ImportError("无法加载蜘蛛文件：%s" % path)
    module = importlib.util.module_from_spec(spec)
    sys.modules[module_name] = module
    # class Spider(Spider) 写法（基类名靠 except 回退定义、但
    # from base.spider import Spidaer 拼写别名导入成功时回退不
    # 触发，Spider 名未绑定）：预注入基类名，文件自带定义会覆盖。
    module.__dict__["Spider"] = sys.modules["base.spider"].BaseSpider
    last_error = None
    for _ in range(9):
        try:
            spec.loader.exec_module(module)
            last_error = None
            break
        except ModuleNotFoundError as error:
            last_error = error
            missing_name = error.name or ""
            if not missing_name or missing_name in stubbed:
                raise
            stubbed.append(missing_name)
            sys.modules[missing_name] = _make_dummy_module(missing_name)
    if last_error is not None:
        raise last_error
    spider_class = getattr(module, "Spider", None)
    if spider_class is None:
        raise ImportError("蜘蛛文件缺少 class Spider：%s" % path)
    spider = spider_class()
    spider._huoyi_cache_path = os.path.join(
        os.path.dirname(path), "py_spider_cache", digest + ".json"
    )
    _inject_host_objects(spider, path)
    _fill_defaults(spider)
    spider._huoyi_stubbed_imports = stubbed
    _instances[path] = (mtime, spider)
    return spider


def _call_arity(func, args):
    try:
        params = list(inspect.signature(func).parameters.values())
    except (TypeError, ValueError):
        return func(*args)
    kinds = {
        inspect.Parameter.POSITIONAL_ONLY,
        inspect.Parameter.POSITIONAL_OR_KEYWORD,
    }
    positional = [p for p in params if p.kind in kinds]
    has_var = any(p.kind == inspect.Parameter.VAR_POSITIONAL for p in params)
    if has_var or len(args) <= len(positional):
        return func(*args)
    return func(*args[: len(positional)])


def _norm_pg(value):
    try:
        page = int(value)
    except (TypeError, ValueError):
        return 1
    return page if page >= 1 else 1


def _call_home(spider, request):
    result = _call_arity(spider.homeContent, (False,))
    return result if isinstance(result, dict) else {"list": result}


def _dispatch(spider, request):
    action = request.get("action") or ""
    if action == "ping":
        methods = [
            name for name in REQUIRED_METHODS if callable(getattr(spider, name, None))
        ]
        return {
            "name": str(spider.getName() or ""),
            "methods": methods,
            "stubbedImports": list(getattr(spider, "_huoyi_stubbed_imports", [])),
            "filled": list(getattr(spider, "_huoyi_filled", [])),
            "sslUnverified": _ssl_unverified,
            "cfDisguise": _cf_disguise_enabled,
        }
    if action == "categories":
        return _call_home(spider, request)
    if action == "home":
        result = _call_arity(spider.homeContent, (True,))
        return result if isinstance(result, dict) else {"list": result}
    if action == "dependence":
        return spider.getDependence()
    if action == "format":
        return bool(spider.isVideoFormat(str(request.get("url") or "")))
    if action == "check":
        return bool(spider.manualVideoCheck())
    if action == "action":
        return spider.action(str(request.get("name") or ""))
    if action == "catalog":
        query = str(request.get("query") or "").strip()
        page = _norm_pg(request.get("page") or 1)
        category = str(request.get("category") or "")
        extend = request.get("extend") or {}
        if query:
            result = _call_arity(spider.searchContent, (query, False, page))
            return result if isinstance(result, dict) else {"list": result}
        if category:
            filter_flag = request.get("filter")
            if filter_flag is None:
                filter_flag = bool(extend)
            result = _call_arity(
                spider.categoryContent, (category, page, filter_flag, extend)
            )
            return result if isinstance(result, dict) else {"list": result}
        home = _call_home(spider, request)
        items = home.get("list") or []
        if not items:
            video = _call_arity(spider.homeVideoContent, ())
            if isinstance(video, dict):
                items = video.get("list") or []
                home = dict(home)
                home["list"] = items
        return home
    if action == "search":
        query = str(request.get("query") or "").strip()
        page = _norm_pg(request.get("page") or 1)
        result = _call_arity(spider.searchContent, (query, False, page))
        return result if isinstance(result, dict) else {"list": result}
    if action == "detail":
        vod_id = str(request.get("vodId") or "")
        try:
            result = _call_arity(spider.detailContent, ([vod_id],))
        except TypeError as first_error:
            try:
                result = spider.detailContent(vod_id)
            except TypeError:
                raise first_error
        return result if isinstance(result, dict) else {"list": []}
    if action == "resolve":
        flag = str(request.get("flag") or "")
        play_id = str(request.get("playId") or "")
        result = _call_arity(spider.playerContent, (flag, play_id, []))
        return result if isinstance(result, dict) else {}
    if action == "proxy":
        param = request.get("param") or {}
        # 新 API 入口叫 proxy(params)，旧叫 localProxy(param)；
        # _fill_defaults 给没实现的站填了 404 localProxy，认 filled
        # 名单区分真实现与填充，别把新站的 proxy 挡在门外。
        filled = list(getattr(spider, "_huoyi_filled", []) or [])
        proxy_fn = getattr(spider, "proxy", None)
        if callable(proxy_fn) and "localProxy" in filled:
            result = _call_arity(proxy_fn, (param,))
        else:
            result = _call_arity(spider.localProxy, (param,))
        if isinstance(result, (list, tuple)) and len(result) >= 3:
            body = result[2]
            if len(result) >= 5 and result[4] == 1:
                if not isinstance(body, str):
                    raise ValueError("localProxy base64 标志置位但 body 不是字符串")
                body_bytes = base64.b64decode(body)
            elif isinstance(body, str):
                body_bytes = body.encode("utf-8")
            elif isinstance(body, (bytes, bytearray)):
                body_bytes = bytes(body)
            elif isinstance(body, dict) and "stream" in body:
                # net.stream(url) 的回包直接塞进第三格的形态
                inner = body.get("stream")
                body_bytes = inner if isinstance(inner, bytes) else bytes(inner or b"")
            elif hasattr(body, "read"):
                chunks = []
                while True:
                    chunk = body.read(65536)
                    if not chunk:
                        break
                    chunks.append(chunk if isinstance(chunk, bytes) else bytes(chunk))
                body_bytes = b"".join(chunks)
            elif body is None:
                body_bytes = b""
            else:
                raise ValueError("localProxy body 类型不支持")
            headers = result[3] if len(result) > 3 and isinstance(result[3], dict) else {}
            return {
                "status": int(result[0]),
                "mime": str(result[1] or ""),
                "bodyBase64": base64.b64encode(body_bytes).decode("ascii"),
                "headers": {
                    str(k): ", ".join(str(x) for x in v)
                    if isinstance(v, (list, tuple))
                    else str(v)
                    for k, v in headers.items()
                },
            }
        raise ValueError("localProxy 返回格式不正确")
    raise ValueError("不支持的动作：%s" % action)


_ACTION_METHODS = {
    "ping": "getName",
    "categories": "homeContent",
    "home": "homeContent",
    "dependence": "getDependence",
    "format": "isVideoFormat",
    "check": "manualVideoCheck",
    "action": "action",
    "detail": "detailContent",
    "search": "searchContent",
    "resolve": "playerContent",
    "proxy": "localProxy",
}


def handle(path, request_json):
    global _cf_disguise_enabled
    action = ""
    try:
        request = json.loads(request_json) if request_json else {}
        if not isinstance(request, dict):
            raise ValueError("请求格式不正确")
        action = str(request.get("action") or "")
        if action == "setCfDisguise":
            if isinstance(request.get("enabled"), bool):
                _cf_disguise_enabled = request["enabled"]
            return json.dumps(
                {"ok": True, "data": {"cfDisguise": _cf_disguise_enabled}},
                ensure_ascii=False,
            )
        if isinstance(request.get("cfDisguise"), bool):
            _cf_disguise_enabled = request["cfDisguise"]
        spider = _load_spider(path)
        extend = request.get("extend") or ""
        if isinstance(extend, str):
            extend_text = extend
        else:
            extend_text = json.dumps(extend, ensure_ascii=False, sort_keys=True)
        if getattr(spider, "_huoyi_inited", False) and (
            getattr(spider, "_huoyi_extend", None) != extend_text
        ):
            dispose(path)
            spider = _load_spider(path)
        site_key = str(request.get("siteKey") or "")
        if site_key:
            spider._huoyi_site_key = site_key
        if not getattr(spider, "_huoyi_inited", False):
            # init 前再注入一轮：蜘蛛 __init__ 里 self.net=None 等
            # 宿主注入的形态，装载时补的那份可能已被它重置。
            _inject_host_objects(spider, path)
            # init 里联网探域名/登录的站（内置 hsckzy、麒麟影视，
            # 市场同款 hsckzy）网络不通时能堵几十秒，装载核查
            # 25 秒超时、真机首开也像打不开。init 放守护线程
            # 最多等 8 秒：超时先放行后续动作（探域名在后台
            # 继续，探到后全局基址照常生效），init 抛错不拦站。
            def _run_init():
                try:
                    spider.init(extend_text)
                except TypeError:
                    try:
                        spider.init()
                    except Exception:
                        pass
                except Exception:
                    pass

            _init_thread = threading.Thread(target=_run_init, daemon=True)
            _init_thread.start()
            _init_thread.join(8)
            spider._huoyi_inited = True
            spider._huoyi_extend = extend_text
        data = _dispatch(spider, request)
        return json.dumps({"ok": True, "data": _jsonable(data)}, ensure_ascii=False)
    except Exception as error:  # noqa: BLE001
        detail = "".join(traceback.format_exception_only(type(error), error)).strip()
        method = _ACTION_METHODS.get(action, action)
        label = ("%s/%s" % (action, method)) if method else "py"
        return json.dumps(
            {"ok": False, "error": "%s: %s" % (label, detail)},
            ensure_ascii=False,
        )


def dispose(path):
    cached = _instances.pop(path, None)
    if cached is not None:
        try:
            cached[1].destroy()
        except Exception:
            pass
    return json.dumps({"ok": True}, ensure_ascii=False)


def dispose_all():
    paths = list(_instances.keys())
    for path in paths:
        dispose(path)
    return json.dumps({"ok": True}, ensure_ascii=False)


_generic_lock = threading.Lock()


def run_generic_script_json(name, source, work_dir, args_json, extra_paths_json, log_file):
    """通用 Termux 脚本随包直跑（2026-12-18 用户令导入直接
    自动运行爬虫）：Chaquopy 内 exec，argv 给自动选的爬取
    动作，cwd=统一保存目录，stdout/stderr 实时 tee 到
    log_file 供 Dart 轮询进日志框。signal.signal 在非主
    线程会抛 ValueError，运行期打桩成无操作（reny 等脚本
    顶层注册 SIGINT 的兼容）。"""
    import io
    import signal as _signal

    args = json.loads(args_json or "[]")
    extra_paths = json.loads(extra_paths_json or "[]")
    out_buf = io.StringIO()
    log_handle = None
    if log_file:
        try:
            log_handle = open(log_file, "w", encoding="utf-8")
        except Exception:
            log_handle = None

    class _Tee(io.TextIOBase):
        def write(self, text):
            out_buf.write(text)
            if log_handle is not None:
                try:
                    log_handle.write(text)
                    log_handle.flush()
                except Exception:
                    pass
            return len(text)

        def flush(self):
            if log_handle is not None:
                try:
                    log_handle.flush()
                except Exception:
                    pass

    exit_code = 0
    with _generic_lock:
        old_cwd = os.getcwd()
        old_argv = sys.argv
        old_stdout, old_stderr = sys.stdout, sys.stderr
        old_signal = _signal.signal
        added_paths = []
        try:
            if work_dir:
                os.makedirs(work_dir, exist_ok=True)
                os.chdir(work_dir)
                if work_dir not in sys.path:
                    sys.path.insert(0, work_dir)
                    added_paths.append(work_dir)
            for path in extra_paths:
                if path and path not in sys.path:
                    sys.path.insert(0, path)
                    added_paths.append(path)
            sys.argv = [name] + [str(a) for a in args]
            tee = _Tee()
            sys.stdout = tee
            sys.stderr = tee
            _signal.signal = lambda *a, **k: None
            globals_dict = {
                "__name__": "__main__",
                "__file__": os.path.join(work_dir or old_cwd, name),
                "__builtins__": __builtins__,
            }
            try:
                code = compile(source, name, "exec")
                exec(code, globals_dict)
            except SystemExit as error:
                code_value = error.code
                if code_value is None:
                    exit_code = 0
                elif isinstance(code_value, int):
                    exit_code = code_value
                else:
                    print(code_value)
                    exit_code = 1
            except BaseException:
                traceback.print_exc()
                exit_code = 1
        finally:
            _signal.signal = old_signal
            sys.stdout, sys.stderr = old_stdout, old_stderr
            sys.argv = old_argv
            for path in added_paths:
                try:
                    sys.path.remove(path)
                except ValueError:
                    pass
            try:
                os.chdir(old_cwd)
            except Exception:
                pass
            if log_handle is not None:
                try:
                    log_handle.close()
                except Exception:
                    pass
    return json.dumps(
        {
            "ok": exit_code == 0,
            "exitCode": exit_code,
            "output": out_buf.getvalue()[-262144:],
        },
        ensure_ascii=False,
    )
