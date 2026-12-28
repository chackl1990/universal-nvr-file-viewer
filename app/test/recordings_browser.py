"""Optional offline UI regression test. Run python3 app/test/recordings_browser.py
with Playwright and either system Chromium or Playwright's Chromium installed.
"""

import mimetypes
import shutil
from pathlib import Path
from urllib.parse import urlsplit

from playwright.sync_api import sync_playwright

PUBLIC = Path(__file__).resolve().parents[1] / "public"

# Only the two transports are simulated. Exercise the archive's actual DOM,
# IntersectionObservers, binary WebSocket message handler and update timers.
CHANNEL = """
(() => {
  const mode = location.search.slice(1), camera = 'a'.repeat(24);
  // 00:01 in Vienna, following a 23-hour day. The browser runs in another zone.
  if (mode==='dates') Date.now = () => Date.UTC(2026,2,29,22,1);
  const id = n => n.toString(16).padStart(64,'0');
  const clip = n => ({id:id(n),camera,name:n+'.mp4',size:8192,ext:'mp4',
    timestamp:mode==='dates' ? Date.now()/1000 - 3600*(n-1) : Date.UTC(2026,9,5,6)/1000 - 3600*n});
  const items = Array.from({length:mode==='scroll' ? 72 : 24}, (_,i)=>clip(i+1));
  if (mode==='player') Object.assign(items[0],{name:'clip.mkv',ext:'mkv'});
  const jpeg = document.createElement('canvas').toDataURL('image/jpeg').split(',')[1];
  const test = window.fixture = {
    pages:[], batches:[], transfers:[], errors:[], pending:mode==='mixed',
    insert() { items.pop(); items.unshift(clip(0)); },
    images() { return [...document.querySelectorAll('#gallery img')]; },
    remember() { this.original=this.images(); },
    retained() { return this.images().filter(n=>this.original.includes(n)).length; }
  };
  window.WebSocket = class {
    constructor(url) {
      test.socket = String(url);
      test.tick = type => this.onmessage({data:new TextEncoder().encode(
        JSON.stringify({v:1,type,active:true,connection:'test'})).buffer});
      queueMicrotask(()=>test.tick('hello'));
    }
    close() {}
  };
  window.channel = async (action, data) => {
    if (action==='list' || action==='refresh') {
      const page = Number(data.page), snapshot = items[0].id;
      if (page>1 && data.snapshot!==snapshot) test.errors.push('Missing archive snapshot');
      test.pages.push(page);
      return {page,snapshot,pages:items.length/24,total:items.length,items:items.slice(24*(page-1),24*page),
        cameras:[{id:camera,name:'Test camera',count:items.length,updated:1791182166}],
        user:{name:'Viewer',role:'viewer',download:mode==='player',timezone:mode==='dates'?'Europe/Vienna':'UTC'}};
    }
    if (action==='stream_link') {
      test.transfers.push(data.mode);
      return {url:'/stream/' + (data.mode==='download'?'d':'a').repeat(48)};
    }
    const ids = Object.keys(data);
    if (action!=='previews' || !ids.length || ids.length>24 ||
        ids.some(key=>data[key]!==camera || !items.some(f=>f.id===key))) {
      test.errors.push('Invalid preview request');
      throw Error(action);
    }
    test.batches.push(ids.map(key=>parseInt(key,16)));
    const chunk = mode==='split' ? ids.slice(0,5) : ids;
    const images = {};
    for (const key of chunk) {
      const failed = mode==='mixed' && key===id(11);
      images[key] = {failed,jpeg:failed || (test.pending && key===id(7)) ? null : jpeg};
    }
    return {images,more:chunk.length<ids.length};
  };
})();
"""


def serve(route):
    url = urlsplit(route.request.url)
    if url.netloc == "viewer.test" and url.path == "/stream/" + "a" * 48:
        # Force a codec failure. Only an explicit user choice should start FFmpeg.
        return route.fulfill(body=b"unsupported", content_type="video/x-matroska")
    name = url.path.removeprefix("/") or "viewer.html"
    if url.netloc != "viewer.test" or name not in {f.name for f in PUBLIC.iterdir() if f.is_file()}:
        return route.abort()
    body = CHANNEL if name == "channel.js" else (PUBLIC / name).read_bytes()
    route.fulfill(body=body, content_type=mimetypes.guess_type(name)[0] + "; charset=utf-8")


def decoded(page, count):
    page.wait_for_function("n => fixture.images().filter(img=>img.naturalWidth).length===n", arg=count)


def check(page, mode):
    # Test plain HTTP on a non-localhost origin and HTTPS from an external proxy.
    scheme, ws = ("https", "wss") if mode == "dates" else ("http", "ws")
    page.goto(f"{scheme}://viewer.test/?{mode}#archive")
    assert page.evaluate("fixture.socket") == f"{ws}://viewer.test/live"
    if mode == "player":
        page.locator(".clip").first.click()
        page.get_by_text("Playback failed.", exact=False).wait_for()
        assert page.evaluate("fixture.transfers") == ["play"]
        page.get_by_role("button", name="Compatibility mode").click()
        page.wait_for_function("fixture.transfers.length===2")
        # Chromium can send download requests outside Playwright's page routes.
        # Inspect the handoff to the native browser before it leaves this offline test.
        page.evaluate("""HTMLAnchorElement.prototype.click = function() {
            fixture.exported = [this.download, this.pathname];
        }""")
        page.get_by_role("button", name="Download original").click()
        page.wait_for_function("!!fixture.exported")
        assert page.evaluate("fixture.exported") == ["clip.mkv", "/stream/" + "d" * 48]
        assert page.evaluate("fixture.transfers") == ["play", "convert", "download"]
        page.get_by_role("button", name="Play original").click()
        page.wait_for_function("fixture.transfers.length===4")
        assert page.evaluate("fixture.transfers[3]") == "play"
    elif mode == "dates":
        page.wait_for_selector("#gallery h2")
        headings = page.locator("#gallery h2")
        assert headings.all_text_contents() == [
            "Monday, 30 March 2026 (Today)", "Sunday, 29 March 2026 (Yesterday)"
        ]
        toggle = headings.first.get_by_role("button")
        toggle.press("Space")
        assert page.locator(".day-clips").first.is_hidden()
        page.evaluate("Date.now=()=>Date.UTC(2026,2,30,22,1); updateDates()")
        assert headings.all_text_contents() == [
            "Monday, 30 March 2026 (Yesterday)", "Sunday, 29 March 2026"
        ]
        assert toggle.get_attribute("aria-expanded") == "false"
        assert page.evaluate("document.activeElement.matches('.day-toggle')")
        page.keyboard.press("Enter")
        assert page.locator(".day-clips").first.is_visible()
        assert page.evaluate("fixture.pages") == [1]
    elif mode == "collapse":
        decoded(page, 24)
        page.evaluate("fixture.remember()")
        toggle = page.get_by_role("button", name="Monday, 5 October 2026")
        clips = page.locator("#" + toggle.get_attribute("aria-controls"))
        assert toggle.get_attribute("aria-expanded") == "true"
        toggle.click()
        assert clips.is_hidden() and page.locator(".day-clips").nth(1).is_visible()
        page.evaluate("fixture.insert(); fixture.tick('change')")
        page.wait_for_function("document.querySelector('.day-clips').children.length===7")
        assert clips.is_hidden() and toggle.get_attribute("aria-expanded") == "false"
        assert page.evaluate("fixture.batches.length") == 1
        toggle.click()
        decoded(page, 24)
        assert clips.is_visible() and page.evaluate("fixture.retained()") == 23
        assert page.evaluate("fixture.batches.slice(1)") == [[0]]
        assert not page.evaluate("fixture.transfers")
    elif mode == "scroll":
        page.wait_for_selector("#gallery img")
        assert 0 < page.locator("#gallery img").count() < 24
        second = page.locator(".recording-day").nth(1)
        second.locator("h2 button").click()
        # Closing the day can bring the next page into view before we scroll.
        for count in (48, 72):
            page.evaluate("window.scrollTo(0,document.documentElement.scrollHeight)")
            page.wait_for_function("n => document.querySelectorAll('#gallery .clip').length>=n", arg=count)
        assert page.evaluate("fixture.pages") == [1, 2, 3]
        # Each of the two page boundaries falls in the middle of a day.
        headings = page.locator("#gallery h2").all_text_contents()
        assert len(headings) == len(set(headings)) == 4, headings
        assert second.locator(".clip").count() == 24
        assert second.locator(".day-clips").is_hidden()
        assert not page.evaluate("fixture.batches.flat().some(id=>id>=25 && id<=30)")
        second.locator("h2 button").click()
        assert second.locator(".clip:visible").count() == 24
    elif mode == "mixed":
        decoded(page, 22)
        page.evaluate("fixture.remember(); fixture.pending=false; fixture.tick('previews')")
        decoded(page, 23)
        assert page.evaluate("fixture.retained()") == 22
        assert page.get_by_text("No preview", exact=True).is_visible()
    elif mode == "split":
        decoded(page, 24)
        assert page.evaluate("fixture.batches.length") == 5
    else:
        decoded(page, 24)
        page.evaluate("fixture.remember()")
        for _ in range(5):
            page.evaluate("fixture.tick('previews')")
            page.wait_for_timeout(1150)  # Keep notifications outside the debounce window.
        assert page.evaluate("fixture.pages") == [1]
        assert page.evaluate("fixture.batches.length") == 1
        assert page.evaluate("fixture.retained()") == 24
        page.evaluate("fixture.insert(); fixture.tick('change')")
        page.wait_for_function("fixture.batches.length>1")
        decoded(page, 24)
        assert page.evaluate("fixture.batches.slice(1)") == [[0]]
        assert page.evaluate("fixture.retained()") == 23
    assert not page.evaluate("fixture.errors")
    assert not page.locator("#notice").inner_text()


if __name__ == "__main__":
    with sync_playwright() as pw:
        browser = pw.chromium.launch(executable_path=shutil.which("chromium"))
        for scenario in ("ready", "mixed", "split", "scroll", "dates", "collapse", "player"):
            viewport = {"scroll": (1360, 850), "dates": (360, 800)}.get(scenario, (1600, 2200))
            tab = browser.new_page(viewport=dict(zip(("width", "height"), viewport)), service_workers="block", timezone_id="America/New_York")
            errors = []
            tab.on("pageerror", lambda error: errors.append(str(error)))
            tab.route("**/*", serve)
            check(tab, scenario)
            assert not errors, errors
            tab.close()
            print(f"{scenario} passed")
        browser.close()
