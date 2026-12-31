"""Open URL in real Chrome through zendriver. usage: chrome.py IP URL HOLD_S [TRACE]

Holds the page HOLD_S seconds after its title is final, then stops the browser.
With TRACE, Chrome runs under strace and its socket calls go to that file.
CHROME_ARGS adds switches: a capture of minutes wants --disable-component-update,
as an update can flush the socket pools.
"""
import asyncio, os, stat, sys, tempfile
import zendriver as zd

CHROME = "/opt/google/chrome/chrome"


async def main():
    ip, url, hold = sys.argv[1], sys.argv[2], float(sys.argv[3])
    trace = sys.argv[4] if len(sys.argv) > 4 else None
    exe = CHROME
    if trace:
        fd, exe = tempfile.mkstemp(suffix=".sh")
        os.write(fd, f"""#!/bin/sh
exec strace -f -qq -tt -yy -e trace=socket,connect,setsockopt,bind,shutdown -o {trace} {CHROME} "$@"
""".encode())
        os.close(fd)
        os.chmod(exe, stat.S_IRWXU)
    browser = await zd.start(
        headless=not os.environ.get("WAYLAND_DISPLAY"),
        browser_executable_path=exe,
        sandbox=not trace,  # the sandbox can't start under ptrace
        browser_connection_timeout=1,
        browser_connection_max_tries=30,
        browser_args=["--ozone-platform-hint=auto", f"--host-resolver-rules=MAP *.test {ip}", "--ignore-certificate-errors",
                      *os.environ.get("CHROME_ARGS", "").split()],
    )
    try:
        # A fresh profile's component updates flush every socket pool in the
        # first seconds; that's start-up, not the page.
        await asyncio.sleep(float(os.environ.get("SETTLE", 15)))
        tab = await browser.get(url)
        for _ in range(300):
            if await tab.evaluate("document.title") in ("done", "one"):
                break
            await asyncio.sleep(0.1)
        else:
            print("page never finished", file=sys.stderr)
        await asyncio.sleep(hold)
    finally:
        await browser.stop()


asyncio.run(main())
