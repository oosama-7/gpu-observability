#!/usr/bin/env python3
"""Screenshot a page with the locally installed Chrome. Usage: shoot.py URL OUT [wait_ms]"""
import sys
from playwright.sync_api import sync_playwright

url, out = sys.argv[1], sys.argv[2]
wait_ms = int(sys.argv[3]) if len(sys.argv) > 3 else 6000

with sync_playwright() as p:
    b = p.chromium.launch(executable_path="/usr/bin/google-chrome",
                          args=["--no-sandbox", "--disable-dev-shm-usage"])
    pg = b.new_page(viewport={"width": 1600, "height": 1000})
    pg.goto(url, wait_until="domcontentloaded", timeout=45000)
    pg.wait_for_timeout(wait_ms)
    pg.screenshot(path=out, full_page=False)
    print("shot", out, pg.title())
    b.close()
