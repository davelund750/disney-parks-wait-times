#!/usr/bin/env python3
"""Prints the user manual (docs/manual/manual.html) to a PDF with Chrome.

Usage: python3 tools/build_manual.py

Writes docs/manual/Disney-Parks-Wait-Times-Manual.pdf. Needs Google Chrome
or Chromium (set CHROME to its path if it isn't found) and the internet,
for the manual's fonts. The screenshots in docs/manual/images/ are the
kiosk's screen at 800x480 (taken at 2x for sharp printing).
"""

import os
import shutil
import subprocess
import sys
import tempfile
import time

PROJECT_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SOURCE = os.path.join(PROJECT_DIR, "docs", "manual", "manual.html")
OUTPUT = os.path.join(PROJECT_DIR, "docs", "manual", "Disney-Parks-Wait-Times-Manual.pdf")
CANDIDATES = [
    "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
    "/Applications/Chromium.app/Contents/MacOS/Chromium",
    r"C:\Program Files\Google\Chrome\Application\chrome.exe",
    r"C:\Program Files (x86)\Google\Chrome\Application\chrome.exe",
]


def find_chrome():
    if os.environ.get("CHROME"):
        return os.environ["CHROME"]
    for name in ["google-chrome", "google-chrome-stable", "chromium", "chromium-browser"]:
        if shutil.which(name):
            return shutil.which(name)
    return next((path for path in CANDIDATES if os.path.exists(path)), None)


def main():
    chrome = find_chrome()
    if not chrome:
        print("Not built: couldn't find Chrome or Chromium; set CHROME to its path.", file=sys.stderr)
        return 1
    if os.path.exists(OUTPUT):
        os.remove(OUTPUT)
    with tempfile.TemporaryDirectory() as profile:
        # Chrome writes the PDF within seconds but can linger afterward (e.g.
        # its updater), so wait for the file, not for Chrome to exit.
        chrome_process = subprocess.Popen([
            chrome, "--headless=new", f"--user-data-dir={profile}", "--no-pdf-header-footer",
            # Bookmarks from the headings, for the sidebar of a PDF reader.
            "--generate-pdf-document-outline",
            f"--print-to-pdf={OUTPUT}", "file://" + SOURCE.replace(os.sep, "/"),
        ], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            last_size, deadline = -1, time.time() + 120
            while time.time() < deadline:
                time.sleep(1)
                size = os.path.getsize(OUTPUT) if os.path.exists(OUTPUT) else -1
                if size > 0 and size == last_size:
                    break  # written, and done growing
                last_size = size
                if chrome_process.poll() is not None and size <= 0:
                    break
        finally:
            chrome_process.terminate()
            try:
                chrome_process.wait(timeout=10)
            except subprocess.TimeoutExpired:
                chrome_process.kill()
    if not os.path.exists(OUTPUT) or os.path.getsize(OUTPUT) == 0:
        print("Not built: Chrome didn't write the PDF.", file=sys.stderr)
        return 1
    print(f"Wrote {os.path.relpath(OUTPUT, PROJECT_DIR)} ({os.path.getsize(OUTPUT) // 1024} KB)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
