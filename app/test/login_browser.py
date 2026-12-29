"""Offline check for transient alerts during setup, sign-in and verification."""

import shutil
from pathlib import Path
from urllib.parse import urlsplit

from playwright.sync_api import sync_playwright

PUBLIC = Path(__file__).resolve().parents[1] / "public"


def serve(route):
    url = urlsplit(route.request.url)
    if url.netloc != "viewer.test":
        return route.abort()
    if url.path == "/channel.js":
        return route.fulfill(content_type="text/javascript", body="""
          window.WebSocket = undefined;
          window.channel = () => new Promise((resolve, reject) => {
            window.complete = resolve;
            window.fail = () => reject(new Error('Sign-in failed.'));
          });
        """)
    name = {"/": "login.html", "/setup": "setup.html"}.get(url.path, url.path.lstrip("/"))
    if name not in {f.name for f in PUBLIC.iterdir() if f.is_file()}:
        return route.abort()
    route.fulfill(path=PUBLIC / name)


def check_pending(page, progress):
    for field in page.locator("input:required").all():
        field.fill("test-account")
    panel = page.locator("main")
    button = page.get_by_role("button")
    before = panel.bounding_box() if page.locator("[role=alert]").is_hidden() else None
    button.click()
    assert button.is_disabled()
    assert page.locator("[role=alert]").is_hidden()
    page.get_by_role("button", name=progress, exact=True).wait_for()
    assert page.locator("[role=alert]").is_hidden()
    if before:
        assert panel.bounding_box() == before


if __name__ == "__main__":
    with sync_playwright() as pw:
        browser = pw.chromium.launch(executable_path=shutil.which("chromium"))
        page = browser.new_page()
        page.route("**/*", serve)
        # A redirect can remove an alert before a normal assertion sees it.
        alerts = []
        page.on("console", lambda msg: alerts.append(msg.text) if msg.text == "visible alert" else None)
        page.add_init_script("""
          new MutationObserver(() => {
            if (document.querySelector('[role=alert]')?.offsetHeight) console.debug('visible alert');
          }).observe(document, {subtree: true, attributes: true, childList: true, characterData: true});
        """)
        page.goto("https://viewer.test/setup")
        check_pending(page, "Creating account…")
        with page.expect_navigation():
            page.evaluate("complete({})")
        page.locator("[name=name]").fill("test-account")
        page.locator("[name=password]").fill("test-password")
        page.locator("[name=password]").press("Enter")
        with page.expect_navigation():
            page.evaluate("complete({})")
        assert not alerts
        check_pending(page, "Signing in…")
        page.evaluate("fail()")
        assert page.get_by_role("alert").inner_text() == "Sign-in failed."
        assert alerts
        alerts.clear()
        assert page.get_by_role("button", name="Sign in").is_enabled()
        assert page.locator("[name=password]").input_value() == ""
        check_pending(page, "Signing in…")
        page.evaluate("complete({challenge:'test'})")
        check_pending(page, "Verifying…")
        with page.expect_navigation():
            page.evaluate("complete({})")
        assert not alerts
        browser.close()
