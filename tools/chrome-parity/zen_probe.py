"""Open a probe page in Chrome through zendriver, until its result is there.
usage: zen_probe.py URL RESULT_FILE SECONDS

Chrome runs as zendriver starts it: headed when there's a compositor
(tcp/headed.sh gives it a private one), and a fresh profile.
"""
import asyncio, os, sys
import zendriver as zd


async def main():
    url, result, limit = sys.argv[1], sys.argv[2], float(sys.argv[3])
    browser = await zd.start(
        headless=not os.environ.get("WAYLAND_DISPLAY"),
        browser_executable_path="/opt/google/chrome/chrome",
        browser_connection_timeout=1,
        browser_connection_max_tries=30,
        browser_args=["--ozone-platform-hint=auto", *os.environ.get("CHROME_FLAGS", "").split()],
    )
    try:
        await browser.get(url)
        for _ in range(int(limit * 10)):
            if os.path.exists(result):
                break
            await asyncio.sleep(0.1)
        else:
            print("no result from Chrome", file=sys.stderr)
        await asyncio.sleep(0.2)
    finally:
        await browser.stop()


asyncio.run(main())
