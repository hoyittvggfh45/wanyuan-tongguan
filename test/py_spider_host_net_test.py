"""py 桥宿主注入对象单测（2026-12-15）。

新 API 蜘蛛靠宿主注入 self.net/local/dialog/js 取页，桥此前没注入，
imported_py 新站一进 catalog 就 AttributeError: 'Spider' object has
no attribute 'net'。这里用假 HTTP 层验 net 全形态 + 截图同款蜘蛛
（__init__ 里 self.net=None 等注入、catalog 里 self.net.req）。
"""

import importlib.util
import json
import os
import sys
import tempfile
import unittest

HOST_PATH = os.path.join(
    os.path.dirname(__file__),
    "..",
    "android",
    "app",
    "src",
    "main",
    "python",
    "py_spider_host.py",
)


def load_host():
    spec = importlib.util.spec_from_file_location("py_spider_host", HOST_PATH)
    module = importlib.util.module_from_spec(spec)
    sys.modules["py_spider_host"] = module
    spec.loader.exec_module(module)
    return module


host = load_host()


class FakeHttp:
    def __init__(self):
        self.calls = []

    def __call__(self, method, url, headers=None, cookies=None, data=None,
                 payload=None, timeout=None, redirect=True, proxies=None):
        self.calls.append(
            {
                "method": method,
                "url": url,
                "headers": dict(headers or {}),
                "data": data,
                "timeout": timeout,
                "redirect": redirect,
                "cookies": cookies,
                "proxies": proxies,
            }
        )
        if "fail" in url:
            raise ConnectionError("boom")
        if url.endswith("/json"):
            body = json.dumps({"ok": True, "n": 3})
            return host._FetchResult(
                body, 200, {"Content-Type": "application/json"}, url,
                body.encode(),
            )
        if url.endswith("/bin"):
            raw = b"\x00\x7f\x80\xff"
            return host._FetchResult(
                raw.decode("utf-8", "ignore"), 200,
                {"Content-Type": "application/octet-stream"}, url, raw,
            )
        if url.endswith("/redir"):
            return host._FetchResult(
                "", 302, {"Location": "https://x.test/land"}, url, b""
            )
        if url.endswith("/cookie"):
            return host._FetchResult(
                "ok", 200, {"Set-Cookie": "sid=abc; Path=/"}, url, b"ok"
            )
        return host._FetchResult("hello", 200, {"Content-Type": "text/html"},
                                  url, b"hello")


class NetBridgeTest(unittest.TestCase):
    def setUp(self):
        self.fake = FakeHttp()
        self.orig = host._do_http
        host._do_http = self.fake
        self.net = host._NetBridge()

    def tearDown(self):
        host._do_http = self.orig

    def test_req_dict_shape_and_params(self):
        r = self.net.req(
            "https://x.test/list",
            {"params": {"pg": 1, "tag": ["a", "b"], "skip": None},
             "headers": {"X-A": "1"}, "timeout": 5000},
        )
        self.assertEqual(r["code"], 200)
        self.assertEqual(r["content"], "hello")
        self.assertEqual(r["contentType"], "text/html")
        self.assertNotIn("error", r)
        call = self.fake.calls[-1]
        self.assertIn("pg=1", call["url"])
        self.assertIn("tag=a", call["url"])
        self.assertIn("tag=b", call["url"])
        self.assertNotIn("skip", call["url"])
        self.assertEqual(call["timeout"], 5.0)

    def test_req_error_field(self):
        r = self.net.req("https://x.test/fail")
        self.assertIn("boom", r["error"])
        self.assertEqual(r["code"], 0)

    def test_json_raises_and_parses(self):
        self.assertEqual(self.net.json("https://x.test/json"), {"ok": True, "n": 3})
        with self.assertRaises(RuntimeError):
            self.net.json("https://x.test/fail")

    def test_post_forms(self):
        self.net.req("https://x.test/p",
                     {"method": "POST", "postType": "form",
                      "data": {"a": " 1 ", "b": 2}})
        call = self.fake.calls[-1]
        self.assertEqual(call["data"], b"a=1&b=2")
        self.assertIn("application/x-www-form-urlencoded",
                      call["headers"]["Content-Type"])
        self.net.req("https://x.test/p", {"method": "POST", "data": {"a": 1}})
        call = self.fake.calls[-1]
        self.assertEqual(json.loads(call["data"]), {"a": 1})
        self.assertEqual(call["headers"]["Content-Type"], "application/json")
        self.net.req("https://x.test/p",
                     {"method": "POST", "body": [0, 127, 255], "buffer": 3})
        self.assertEqual(self.fake.calls[-1]["data"], b"\x00\x7f\xff")

    def test_buffer_modes_keep_raw_bytes(self):
        self.assertEqual(
            self.net.req("https://x.test/bin", {"buffer": 3})["content"],
            b"\x00\x7f\x80\xff",
        )
        self.assertEqual(
            self.net.req("https://x.test/bin", {"buffer": 1})["content"],
            [0, 127, 128, 255],
        )
        import base64
        self.assertEqual(
            base64.b64decode(
                self.net.req("https://x.test/bin", {"buffer": 2})["content"]
            ),
            b"\x00\x7f\x80\xff",
        )

    def test_redirect_off(self):
        r = self.net.req("https://x.test/redir", {"redirect": 0})
        self.assertEqual(r["code"], 302)
        self.assertFalse(self.fake.calls[-1]["redirect"])

    def test_cookie_session_isolation(self):
        self.net.req("https://x.test/cookie", {"cookie": True})
        self.assertEqual(self.net.getCookie("https://x.test/"), "sid=abc")
        self.net.req("https://x.test/list", {"cookie": True})
        self.assertEqual(self.fake.calls[-1]["headers"].get("Cookie"), "sid=abc")
        with self.net.session() as session:
            self.assertEqual(session.getCookie("https://x.test/"), "")
            session.setCookie("https://x.test/", "sid=zzz")
            self.assertEqual(session.getCookie("https://x.test/"), "sid=zzz")
        self.assertEqual(self.net.getCookie("https://x.test/"), "sid=abc")
        self.net.setCookie("https://x.test/", "sid=; Max-Age=0")
        self.assertEqual(self.net.getCookie("https://x.test/"), "")

    def test_batch_map_sleep(self):
        rows = self.net.batch(
            [{"url": "https://x.test/a"}, {"url": "https://x.test/json"}], 2
        )
        self.assertEqual([r["code"] for r in rows], [200, 200])
        self.assertEqual(
            self.net.map([1, 2, 3], lambda item, index: item + index, 2),
            [1, 3, 5],
        )
        self.net.sleep(1)

    def test_cached_peek_clear(self):
        calls = []
        loader = lambda: calls.append(1) or {"v": len(calls)}
        self.assertEqual(
            self.net.cached("k", {"ttl": 60000, "stale": False}, loader),
            {"v": 1},
        )
        self.assertEqual(
            self.net.cached("k", {"ttl": 60000, "stale": False}, loader),
            {"v": 1},
        )
        self.assertEqual(self.net.peek("k"), {"v": 1})
        self.assertEqual(
            json.loads(self.net.cachedText("k", {"ttl": 60000}, loader)),
            {"v": 1},
        )
        self.net.clearCache("k")
        self.assertIsNone(self.net.peek("k"))

    def test_stream_and_download(self):
        with self.net.openStream("https://x.test/bin") as reader:
            self.assertEqual(reader.read(2), b"\x00\x7f")
            self.assertEqual(reader.read(99), b"\x80\xff")
            self.assertIsNone(reader.read(1))
        joined = self.net.stream(iter([b"ab", bytearray(b"cd")]))
        self.assertEqual(joined, b"abcd")
        forwarded = self.net.stream("https://x.test/bin")
        self.assertEqual(forwarded["code"], 200)
        self.assertEqual(forwarded["stream"], b"\x00\x7f\x80\xff")
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "sub", "f.bin")
            self.assertTrue(self.net.download("https://x.test/bin", path))
            with open(path, "rb") as handle:
                self.assertEqual(handle.read(), b"\x00\x7f\x80\xff")


SPIDER_SRC = '''
try:
    from base.spider import BaseSpider
except Exception:
    class BaseSpider:
        pass


class Spider(BaseSpider):
    def __init__(self):
        self.net = None

    def getName(self):
        return "nettest"

    def init(self, extend=""):
        self.local.set("seen", {"ext": extend})

    def homeContent(self, filter=False):
        return {"class": [{"type_id": "1", "type_name": "全部"}], "list": []}

    def homeVideoContent(self):
        return {"list": []}

    def categoryContent(self, tid, pg, filter=False, extend=None):
        data = self.net.json("https://x.test/json")
        text = self.net.req("https://x.test/list")["content"]
        return {"list": [{"vod_id": "1", "vod_name": text,
                          "vod_pic": self.proxyUrl({"id": "a+b"}),
                          "vod_remarks": str(data["n"])}],
                "page": pg, "pagecount": 1}

    def detailContent(self, ids):
        return {"list": [{"vod_id": ids[0], "vod_name": "t",
                          "vod_play_from": "s", "vod_play_url": "1$1"}]}

    def searchContent(self, key, quick=False, pg="1"):
        return {"list": []}

    def playerContent(self, flag, id, vipFlags=None):
        return {"parse": 0, "url": "https://x.test/v.m3u8", "header": {}}

    def proxy(self, params):
        return [200, "text/plain", "proxied:" + params.get("id", ""), {}]
'''


class SpiderInjectionTest(unittest.TestCase):
    def setUp(self):
        self.fake = FakeHttp()
        self.orig = host._do_http
        host._do_http = self.fake
        self.tmp = tempfile.TemporaryDirectory()
        self.path = os.path.join(self.tmp.name, "one.py")
        with open(self.path, "w", encoding="utf-8") as handle:
            handle.write(SPIDER_SRC)

    def tearDown(self):
        host.dispose_all()
        host._do_http = self.orig
        self.tmp.cleanup()

    def call(self, request):
        raw = host.handle(self.path, json.dumps(request))
        return json.loads(raw)

    def test_catalog_with_injected_net(self):
        result = self.call(
            {"action": "catalog", "category": "1", "page": 1,
             "siteKey": "seed_one"}
        )
        self.assertTrue(result["ok"], result)
        item = result["data"]["list"][0]
        self.assertEqual(item["vod_name"], "hello")
        self.assertEqual(item["vod_remarks"], "3")
        self.assertTrue(item["vod_pic"].startswith("proxy://"))
        self.assertIn("siteKey=seed_one", item["vod_pic"])
        self.assertIn("id=a%2Bb", item["vod_pic"])

    def test_proxy_new_name_dispatch(self):
        self.call({"action": "categories", "siteKey": "seed_one"})
        result = self.call(
            {"action": "proxy", "param": {"id": "9", "siteKey": "seed_one"}}
        )
        self.assertTrue(result["ok"], result)
        import base64
        body = base64.b64decode(result["data"]["bodyBase64"]).decode()
        self.assertEqual(body, "proxied:9")


class CfDisguiseTest(unittest.TestCase):
    """MissAV 定根（2026-12-16）：CF 站对 urllib 指纹 403，蜘蛛带
    iPhone UA 与 cloudscraper 档案对不上、8 秒时限解不完挑战，
    分类页零条。验 403 换伪装通道、UA 对齐、时限地板 25 秒。"""

    def test_403_triggers_disguise_and_ua_aligned(self):
        seen = {}

        def fake_urllib(method, url, hdrs, data, timeout, redirect=True):
            return host._FetchResult(
                "Attention Required", 403,
                {"cf-ray": "abc", "server": "cloudflare"}, url, b"",
            )

        def fake_disguised(method, url, hdrs, data, timeout, proxies=None):
            seen["hdrs"] = hdrs
            seen["timeout"] = timeout
            return host._FetchResult("cards", 200, {}, url, b"cards")

        orig_u, orig_d = host._do_http_urllib, host._do_http_disguised
        host._do_http_urllib, host._do_http_disguised = fake_urllib, fake_disguised
        try:
            result = host._do_http(
                "GET", "https://missav.ws/dm278/cn/chinese-subtitle",
                headers={
                    "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 "
                                  "like Mac OS X) AppleWebKit/605.1.15 "
                                  "(KHTML, like Gecko) Version/17.0 "
                                  "Mobile/15E148 Safari/604.1",
                },
                timeout=8,
            )
        finally:
            host._do_http_urllib, host._do_http_disguised = orig_u, orig_d
        self.assertEqual(result.status_code, 200)
        self.assertEqual(str(result), "cards")

    def test_disguise_headers_align_ua(self):
        iphone = host._disguise_headers(
            {"User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0) "
                           "Mobile/15E148 Safari/604.1"}
        )
        self.assertIn("Chrome", iphone["User-Agent"])
        self.assertIn("Android", iphone["User-Agent"])
        chrome = host._disguise_headers(
            {"User-Agent": "Mozilla/5.0 Chrome/120.0 Safari/537.36"}
        )
        self.assertIn("Chrome/120", chrome["User-Agent"])
        firefox = host._disguise_headers(
            {"User-Agent": "Mozilla/5.0 (Windows NT 10.0) Firefox/121.0"}
        )
        self.assertIn("Chrome", firefox["User-Agent"])
        self.assertIn("Windows", firefox["User-Agent"])

    def test_cloudscraper_timeout_floor_and_clearance_retry(self):
        calls = []

        class FakeResp:
            def __init__(self, code, text, headers):
                self.status_code = code
                self.text = text
                self.headers = headers
                self.url = "https://missav.ws/"
                self.content = text.encode()

        class FakeSession:
            def request(self, method, url, headers=None, data=None,
                        timeout=None, allow_redirects=True, proxies=None):
                calls.append({"headers": headers, "timeout": timeout,
                              "proxies": proxies})
                if len(calls) == 1:
                    return FakeResp(
                        403, "Just a moment",
                        {"cf-ray": "x", "server": "cloudflare"},
                    )
                return FakeResp(200, "cards", {})

        orig = host._cs_session
        host._cs_session = lambda ua: FakeSession()
        try:
            result = host._do_http_cloudscraper(
                "GET", "https://missav.ws/dm278/cn/chinese-subtitle",
                {"User-Agent": "Mozilla/5.0 (iPhone) Mobile Safari/604.1"},
                None, 8,
            )
        finally:
            host._cs_session = orig
        self.assertEqual(result.status_code, 200)
        self.assertEqual(len(calls), 2)
        self.assertGreaterEqual(calls[0]["timeout"], 25.0)
        self.assertIn("Chrome", calls[0]["headers"]["User-Agent"])


class ProxyCookieTest(unittest.TestCase):
    """UA/Cookie/自定义代理（2026-12-19 用户令）：proxies 与
    cookies 在 requests/fetch/net 三口都不丢，壳代理兜底。"""

    def setUp(self):
        self.fake = FakeHttp()
        self.orig = host._do_http
        host._do_http = self.fake
        host.set_shell_proxy("")

    def tearDown(self):
        host._do_http = self.orig
        host.set_shell_proxy("")

    def test_normalize_proxies(self):
        self.assertEqual(
            host._normalize_proxies({"https": "127.0.0.1:7890"}),
            {"https": "http://127.0.0.1:7890"},
        )
        self.assertEqual(
            host._normalize_proxies("socks5://127.0.0.1:1080"),
            {"http": "socks5://127.0.0.1:1080",
             "https": "socks5://127.0.0.1:1080"},
        )
        self.assertEqual(host._normalize_proxies({}), {})
        host.set_shell_proxy("http://127.0.0.1:7890")
        self.assertEqual(
            host._normalize_proxies(None),
            {"http": "http://127.0.0.1:7890",
             "https": "http://127.0.0.1:7890"},
        )
        # 显式空 dict 是直连，不被壳代理覆盖。
        self.assertEqual(host._normalize_proxies({}), {})

    def test_merge_cookie_header(self):
        hdrs = {"Cookie": "a=1; b=old", "User-Agent": "UA-X"}
        merged = host._merge_cookie_header(hdrs, {"b": "new", "c": "3"})
        self.assertEqual(merged["Cookie"], "a=1; b=new; c=3")
        self.assertEqual(merged["User-Agent"], "UA-X")

    def test_net_req_cookies_and_proxies(self):
        net = host._NetBridge()
        net.req(
            "https://x.test/a",
            {"headers": {"Cookie": "a=1", "User-Agent": "UA-X"},
             "cookies": {"b": "2"},
             "proxies": {"https": "http://127.0.0.1:7890"}},
        )
        call = self.fake.calls[-1]
        self.assertEqual(call["headers"]["Cookie"], "a=1; b=2")
        self.assertEqual(call["headers"]["User-Agent"], "UA-X")
        self.assertEqual(call["proxies"], {"https": "http://127.0.0.1:7890"})

    def test_requests_stub_cookies_proxies_params(self):
        module = host._make_requests_module()
        module.get(
            "https://x.test/list",
            params={"pg": 2},
            headers={"User-Agent": "UA-Y"},
            cookies={"sid": "s1"},
            proxies={"http": "http://127.0.0.1:7890"},
        )
        call = self.fake.calls[-1]
        self.assertIn("pg=2", call["url"])
        self.assertEqual(call["cookies"], {"sid": "s1"})
        self.assertEqual(call["proxies"], {"http": "http://127.0.0.1:7890"})
        session = module.Session()
        session.cookies = {"sid": "s2"}
        session.proxies = {"https": "socks5://127.0.0.1:1080"}
        session.get("https://x.test/b")
        call = self.fake.calls[-1]
        self.assertEqual(call["cookies"], {"sid": "s2"})
        self.assertEqual(call["proxies"], {"https": "socks5://127.0.0.1:1080"})


    def test_disguise_keeps_spider_ua_with_cf_clearance(self):
        # 蜘蛛自带 cf_clearance 时不替换其 UA（过盾成果绑 UA）。
        hdrs = {
            "User-Agent": "Mozilla/5.0 (iPhone) Mobile Safari/604.1",
            "Cookie": "cf_clearance=abc; sid=1",
        }
        out = host._disguise_headers(hdrs)
        self.assertEqual(out["User-Agent"], hdrs["User-Agent"])
        # 无 clearance 时仍对齐 Chrome 档案。
        out2 = host._disguise_headers(
            {"User-Agent": "Mozilla/5.0 (iPhone) Mobile Safari/604.1"}
        )
        self.assertIn("Chrome", out2["User-Agent"])

    def test_should_disguise_429_503(self):
        for status in (403, 429, 503):
            result = host._FetchResult("x", status, {}, "https://x.test/", b"x")
            self.assertTrue(host._should_disguise(result))
        ok = host._FetchResult("x", 200, {}, "https://x.test/", b"x")
        self.assertFalse(host._should_disguise(ok))


if __name__ == "__main__":
    unittest.main()
