# Handoff: Chrome parity for Cloudflare's challenge

Branch: `experimental-chrome-parity`. State as of 2026-12-30. Latest work: "Canvas and WebGL output" below.

## Goal and status

The goal is a Lightpanda load of https://www.topps.com/ that gets past Cloudflare's managed challenge (Turnstile) and screenshots the real site (`--dump png`).

**Not reached yet.** Every Lightpanda load still ends on topps's "We want to make sure it is actually you" page.

- **Real Chrome 155**, on the same machine and network, passes without a click. Both traced Chrome runs cleared the challenge at the iframe's second `flow` POST.
- **Lightpanda** is escalated to the interactive checkbox instead:
  1. The solver (`src/browser/Turnstile.zig`) clicks the box.
  2. The challenge posts a third `flow` and the page reloads.
  3. The reload gets `403` with `cf-mitigated: challenge`.
  4. After `max_rounds = 3` it gives up and the page status is BotChallenge.

  The visible symptom is Turnstile's own `fail` / error `600010`.
- Cloudflare's verdict is server-side and comes back only as pass or fail. Each difference below was found by comparing what the challenge reads in Lightpanda with what the same read gives in Chrome.

Ruled out (they match Chrome exactly, so they are not the deciding signal):

- **Network:** TLS / JA4, the HTTP/2 "Akamai" fingerprint (`build_tools/patch_http2.zig`), and the request headers. Since 2026-12-29 that includes the Critical-CH retry, subresource header order and HTTP/2 `priority` (see the last section). HTTP/3 is ruled out too: Chrome with `--disable-quic` passes (see below).
- **Layout:** the new layout engine.
- **Eval:** Trusted Types / code-like eval.
- **Canvas:** fills, shadows and the grayscale filter.
- **Audio:** the audio fingerprint.
- **Turnstile widget:** its position.
- **WebGL:** shader readbacks.
- **Text widths:** measureText widths.
- **Timer step:** performance.now() steps by 0.1 ms in both a page and a worker.

## Ground rules that cost time to learn

- **Debug builds only.** A release build (`make build`) peaked near 10 GB and killed the desktop session. Build with:
  ```bash
  make build-dev ZIGFLAGS="-j2 --prefix $PWD/zig-out/debug"
  ```
- **Run heavy jobs one at a time** through `tools/chrome-parity/safe_run.sh LOG cmd...`. It kills the job's process group if available memory drops under 1.5 GB. Check `free -h` first.
- **Disk:** each debug link leaves a ~600 MB executable in `.zig-cache/o/*/`. When the disk fills, builds fail with `NoSpaceLeft` or a bare "attempt to use null value" panic. Fix: delete old `o/` directories that hold only a `lightpanda` or `test` file.
- **Test from a short path.** A server test makes a unix socket under the working directory, and in a worktree with a long path it aborts its test process ("unix socket path too long"). The tests that process had left are dropped, and the summary only shows a lower total. Run the built test binary from a short directory of symlinks to the tree instead.
- **Don't rebuild V8.** Run `make download-v8` once. Then run `make relink-v8`, which relinks the cached archive in about a second and needs clang++ and lld 19 or newer. That exports the two C++ symbols eval needs for Trusted Types (`ObjectTemplate::SetCodeLike` and `Isolate::SetModifyCodeGenerationFromStringsCallback`). Without them, `window.trustedTypes` stays hidden.
- **Keep topps loads minimal:** one at a time, each with a purpose. Cloudflare sees every one.
- **Only fix what a trace shows the challenge reading.** An earlier sweep that added APIs at random turned out to be low value.

## Diagnostics

### API trace build

```bash
make build-dev ZIGFLAGS="-j2 -Dapi_trace=true --prefix $PWD/zig-out/trace"
mkdir -p /some/dump/dir
LP_SCRIPT_DUMP=/some/dump/dir zig-out/trace/bin/lightpanda fetch --log-level info \
  --wait-ms 20000 --dump png https://www.topps.com/ > topps.png 2> topps.log
```

What lands on stderr:

- **`API Iface.member(args) @ms`:** printed the first time each distinct line is seen, so the counts are lower bounds. Args are cut at 80 characters.
- **Always printed:** send, open, fetch and postMessage, `MessageEvent.data`, and every WebSocket member.
- **Other line types:**
  - `API-THROW`: a binding threw.
  - `API-SOURCE`: shader and worker source in full.
  - `API-ATTRS`: 2D context options.
  - `API-ENC`: TextEncoder input, which is what the challenge hashes.
  - `API-BYTES`: FontFace binary sources.
  - `API-HDR`: selected response headers.
  - `API-PAINT dcl|content|painted`: a document's DOMContentLoaded (and whether it has content), the paint watch finding content, and the paint with its time.
  - `API-DOM <when> URL ... API-DOM-END`: the document without scripts and styles at those points, up to 12 kB.
  - `API-LOAF @ms start= dur= render= scripts= URL`: each long animation frame a window gets, then one `API-LOAF   type invoker ms src:pos` line per script.
  - `API-RES @ms start= end= initiator name`: each resource entry as its window gets it. `start`/`end` are on that document's clock, `@ms` on the process's.
- **`LP_SCRIPT_DUMP`:** writes every executed script to `NNN.js`.
- **Cost:** the trace prints every TextEncoder input, and the challenge's Worker.onmessage handlers encode hundreds of strings, so traced tasks run long. topps61 used the plain debug build (`zig-out/debug`) and failed the same way, so the overhead isn't what decides it.

The default `--wait-ms 5000` allows only one challenge round. Use 20000 to see all three.

### Where a task's time goes

- **`LP_API_TRACE_QUIET=1`** (trace build): no `API`, `API-ENC`, `API-SOURCE` or `API-CTX` lines, so the trace's own printing doesn't lengthen the tasks it measures. `API-LOAF`, `API-RES` and the rest still print.
- **`LP_API_TRACE_PROF=1`** (trace build): each task over 50 ms prints `API-PROF @ms task=Xms callbacks=Yms calls=N URL`, then up to 12 `API-PROF   Zms xCount label` lines, the Web API callbacks, interceptors and constructors that took the most of it.
- **`LP_ALLOC_STACK_FRAMES=0`** (any debug build): the SafeAllocator records no stack trace with each allocation. With the default of 10 every allocation does a DWARF unwind. Leak detection stays on. In microseconds per call, Chrome / Lightpanda with 10 frames / with 0:

  | call | Chrome | 10 frames | 0 frames |
  |---|---|---|---|
  | `atob` | 0.46 | 12.8 | 2.0 |
  | `btoa` | 0.28 | 17.5 | 1.4 |
  | `getComputedStyle().display` | 0.6 | 20.4 | 5.0 |
  | `createElement` | 0.45 | 5.05 | 2.45 |
  | `querySelector` | 0.15 | 2.6 | 1.4 |

  Pure JS runs at Chrome's speed in a debug build (a local benchmark of hashing, objects, strings, regexps, closures and JSON came within 0.6x-1.3x of Chrome's times).
- **V8's sampling profiler:** run lightpanda from an empty directory with `--v8_flags_unsafe --prof`; V8 writes `isolate-*-v8.log` there, and the page's is the large one. `tools/chrome-parity/v8_ticks.py LOG BINARY [TOP] [T0_MS T1_MS]` resolves the ticks against lightpanda's own symbols (node's `--prof-process` can't place them in the non-PIE executable). Its libc names are unreliable.

### Capturing what Chrome's challenge encodes

- **`tools/chrome-parity/cdp_enc.mjs URL OUT.json [seconds]`:** opens a headed Chrome with DevTools. It hooks `TextEncoder.prototype.encode` in every frame and worker, and clicks the Turnstile checkbox the way a person would if one shows. Values come back through a `__lpenc` fetch that the Fetch domain answers locally.
  - Set `ENC_SEED` to a used profile so the variations seed is copied. `ENC_WINDOW` defaults to `1944,1192`, the geometry Lightpanda reports.
  - Compare the result with the trace's `API-ENC` lines.

### Pointer-event probe

- **`tools/chrome-parity/pointer/`:** one CDP mouse path, sent to Chrome and to Lightpanda over a cross-site iframe, with every event field recorded in both documents. See its README.

### Probe pages: Chrome vs Lightpanda on the same read

`tools/chrome-parity/run_probe.sh NAME [lp-binary]` serves `probe/NAME.html`. It opens the page in Chrome (driven by zendriver, headed, in a private compositor, so no window appears) and in Lightpanda at the same time, and diffs the JSON each posts back. Options are environment variables, documented in the script header: `HEADLESS`, `SKIP_CHROME=1` (diff against the saved `work/results/NAME_chrome.json`), `SERIAL=1`, `CHROME_WAIT`, `LP_EXTRA`, `LP_WAIT`, `WIDTH`, `PROBES=dir`.

- **`probe/webgl.html`** and **`probe/canvas2d.html`:** what a page, an OffscreenCanvas and a worker read back from each. Run them with images and workers on:
  ```bash
  LP_EXTRA="--load-resources worker,image" LP_WAIT=60000 WIDTH=2500 tools/chrome-parity/run_probe.sh canvas2d
  ```
- **`probe/measure.html`:** the 90 font and text pairs the challenge passes to `measureText`, taken from a trace, with every TextMetrics field.
- **`probe/timeres.html`:** the challenge's own timer-resolution loop, in a page and in a worker.

Chrome reference tips:

- Headless Chrome at `--window-size=1920,1167` gives an exact 1920x1080 viewport, which is what layout numbers need.
- A fresh Chrome profile lacks Google's field-trial seed. It then exposes 13 Protected Audience members, `browsingTopics` and `setAttributionReporting`, which real users don't have. Copy `Local State` and the `Variations*` files from a used profile.
- Under `--virtual-time-budget`, busy-wait timing loops hang.

### Chrome network and timeline traces

- **`tools/chrome-parity/netlog3.py FILE [h]`:** lists requests from a NetLog (time, method, status, protocol, URL, and headers with `h`). Capture with `--log-net-log=FILE --net-log-capture-mode=Everything`.
- **`tools/chrome-parity/perfetto/*.py`:** query a Perfetto startup trace with the `perfetto` Python package. Capture with `--trace-startup=... --trace-startup-file=...`. The exact categories used weren't saved; devtools.timeline, blink and v8 cover what the scripts query.
  - `seq.py`: the main-thread sequence around `WebSocketCreate`.
  - `ws.py`: WebSocket frames.
  - `ctx.py`: script contexts.

## The challenge, as observed

| Step | Chrome 155 | Lightpanda |
|---|---|---|
| Critical-CH retry of the 403 (high-entropy hints, `__cf_bm`) | yes, 258 ms later | yes since 2026-12-29 (before: none) |
| Orchestrate script, topps `flow` POST #0 | yes (953 / 961 B) | yes (953 B in every round since the Critical-CH retry; 945 B in round 1 before) |
| Turnstile iframe, `flow` #1 (~1.6 MB reply) | 2745 / 2737 B | 2737-2753 B |
| `pat` (401) and `brunhild` (IPv6-only, fails in both) | yes | yes |
| `/h/g/di/` image preload, then `<img>` | yes | yes (now via a real preload; see below) |
| WebSocket `wss://challenges.cloudflare.com/cdn-cgi/challenge-platform/h/g/w`, 11 pings | in round 1, 30-80 ms after `di` | **missing in round 1**; present in rounds 2-3 since the fixes below |
| `flow` #2 | ~70 KB, then **pass** | ~70 KB, then interactive checkbox |
| `flow` #3 after the click | none | ~72-73 KB, then "challenged again" |
| Final topps `flow` | 5361 / 5329 B | 4569 / 4553 B |

Open leads, in the order I'd chase them:

1. **The post-click report.** A DevTools-driven Chrome (`cdp_enc.mjs`, which hooks TextEncoder) is also escalated to the checkbox, and its click passes. Lightpanda's fails. So the third `flow` POST, sent after the click, is where Lightpanda loses. It carries the pointer events the challenge listens for (`pointerover`, `pointermove`, `mousemove`, `mousedown`, `click`) with every MouseEvent/PointerEvent field. An earlier session found the click event's fields the same as Chrome's except position; the moves before it were not compared value by value.
   - The pointer stream itself now matches Chrome's, value by value, in the parent page and the iframe (see "Pointer events" below). topps49 still failed after the click, so the stream was not the whole difference.
   - Next: capture Chrome's TextEncoder inputs across a click with `tools/chrome-parity/cdp_enc.mjs` (headed, so it needs a window on the desktop) and diff the post-click ones against Lightpanda's `API-ENC` lines after `turnstile clicked`. Much of that input is plaintext: CSS rule text, user agent and platform strings, dates, and fingerprint keys grouped under sorted values (`"0"`, `length`, `innerWidth`, ..., `"1944"`, `outerWidth`, `"2560"`, `s.width`). So a diff shows which values differ, not just that the payload does.
2. ~~**No WebSocket in round 1.**~~ Ruled out on 2026-12-29: Chrome without QUIC passed with no WebSocket at all, and its first POST was 945 bytes.
   - In round 2 the only new trace labels are `Location.host?` and the WebSocket members, so round 1's program never ran its WebSocket module.
   - That suggests the server sends a different program, chosen from what round 1's first POST reported.
   - That POST is 8 bytes shorter than Chrome's (945 vs 953), and the same POST is 953 in rounds 2-3. The link is unverified.
   - Next: diff the `API-ENC` lines before the first `XMLHttpRequest.send(obj:view[945])` against a later round's.
   - Update, 2026-12-29: since the Critical-CH retry, round 1's POST is 953 bytes like Chrome's, and still no round-1 WebSocket. In topps48 no round decoded the WebSocket module at all (topps45 had it in rounds 2-3, topps47 in round 2). So the 945-byte theory is out; the module looks like a per-round server variant.
3. **Final topps `flow` is ~800 bytes smaller** than Chrome's (4.5 KB vs 5.3 KB). Not yet examined.
4. **Payload differences already known but not closed:**
   - **Glyph rasterization:** canvas text pixels. Chrome uses FreeType's v40 TrueType hinting. Exact output needs FreeType itself, a C dependency.
   - **Version:** the claimed version is 155.0.8059.84, a real Linux stable build; this machine's Chrome is .79.
   - **Hardware values:** `hardwareConcurrency` / `deviceMemory` are 8 / 8, while this machine's Chrome reports 12 / 16. The challenge sorts numeric properties, so the order leaks values.
   - **WebGL renderer string:** Lightpanda claims UHD 630; this machine's Chrome reports RPL-P.
5. **WebSocket ping payloads** in Lightpanda look like `1758.7750000003725` and `2150.375`.
   - The timer step itself matches Chrome (0.1 ms, checked with `timeres.html` in a page and a worker).
   - `.775` fits an average of 0.1 ms values, so this may not be a difference.
   - Chrome's 11 ping payloads were 16-18 characters long. Not yet compared value by value.
6. **Slow steps in the iframe** (see "Later on 2026-12-29"): the `di` preload comes about 800 ms later than Chrome's, after long Worker.onmessage tasks, and the iframe's performance list has three more LoAF entries than Chrome's. Profiled since (see "Workers and the proof of work"): no hotspot; a quarter of the time is the debug build's unoptimized Zig. A release build would show how much of the gap that is, but release builds ran this machine out of memory, so none was made.
7. **The post-click proof of work** (see "Workers and the proof of work"): running it in parallel didn't pass. Its hash counts are still higher than Chrome's.

Experiment on 2026-12-28: Chrome's clearance cookie doesn't carry over.

- I loaded Chrome's `cf_clearance` and `_cfuvid` into Lightpanda with `--cookie`, about 50 minutes after Chrome earned them.
- The first request was still answered with the challenge.
- The clearance is evidently bound to something about the client beyond the cookie. What that is was not checked; the `__cf_bm` cookie had also expired.

## Changes on 2026-12-29 (from Chrome's NetLog and local Chrome captures)

The challenge's verdict is server-side, so these come from what Chrome sends rather than from the trace. topps48 (all of them) was still challenged, in the same 3-round pattern.

- **Critical-CH retry** (`HttpClient.zig` `wantsCriticalHintsRestart`): topps's 403 sends `Critical-CH`/`Accept-CH` for high-entropy hints plus a `__cf_bm` cookie. Chrome re-requests 258 ms later with the hints and the cookie, and runs the challenge from that second response. Lightpanda now does the same, once, for a top-level GET over a trustworthy URL. The retry puts the hints after `accept`, as Chrome's NetLog shows. Test: `tests/net/critical_ch.html`.
- **Subresource header order** (`network/blink_header_order.zig`, `ChromeHeaderOrder.sortSubresource`): Chrome's XHR/fetch/script/image order is the iteration order of Blink's `HTTPHeaderMap`, a WTF::HashMap keyed by a case-folded rapidhash. The model:
  - The map takes, in order: the script's headers in the script's own map order (plus Content-Type), then the client hints (low-entropy first), then User-Agent.
  - Chrome's final order is `content-length`, the map in bucket order, then `accept`, `origin`, `sec-fetch-*`, `referer`, `accept-encoding`, `accept-language`, `cookie`, `priority`.
  - Validated against 42 Chrome 155 captures (XHR, fetch, script, css, img, beacon, string bodies, explicit Accept, 26 custom headers). It also predicts Chrome's real topps challenge POST exactly.
  - Lightpanda now sends `Content-Length` and the default `Accept: */*` itself. libcurl had put them last and right after Host.
- **Navigation POST order:** `content-type` and `origin` moved to Chrome's places (after `upgrade-insecure-requests` and `user-agent`), per the NetLog of topps's form POST.
- **HTTP/2 `priority`:** Chrome sends `priority` per load priority over h2/h3 only: XHR/fetch/beacon `u=1, i`, iframe `u=0, i`, stylesheet `u=0`, image `i`, async scripts none. Over HTTP/1.1 nothing sends one (corrected 2026-12-30 from a capture).
  - Lightpanda asks for it as `Lp-H2-Priority`. A new `lib/http.c` patch (`patch_http2.zig` `curl_http`) sends that as `priority` on HTTP/2 and drops it on HTTP/1.1.
  - The nghttp2 patch turns the urgency into the HEADERS weight, so the XHRs now carry Chrome's 220 instead of 147.
  - Checked with a local Node HTTP/2 server. `tests/net/header_order.html` checks the HTTP/1.1 side.
- **HTTP/3 ruled out** (2026-12-29): a fresh, unseeded Chrome 155 with `--disable-quic`, launched exactly like the passing baseline, went all-HTTP/2 and still passed without a click. It made 2 iframe `flow` POSTs (2801 and 69 425 B), a 5321 B topps POST, then the site loaded. It opened no WebSocket, and its first topps POST was 945 B. Lightpanda's round 1 on the same protocol: 945, 2785 and 70 433 B, then the checkbox. The challenge does read `nextHopProtocol` and the `cfL4` Server-Timing (proto, RTT), but h2 alone doesn't fail.
- Ruled out on the way: the `brunhild.challenges.cloudflare.com` fetch fails in Chrome too (no A record; Chrome skips AAAA without IPv6). The `pat` request is a 401 in both.

## Later on 2026-12-29: performance timeline, load timing, connections

topps57 to topps61, with everything below, were still challenged in the same 3-round pattern.

- **Long animation frames** (`browser/LongAnimationFrames.zig`, 3e20c62e0): the challenge serializes `performance.getEntries()`, and Chrome's list has two LoAF entries after `visibility-state`. Lightpanda had none. Chrome 155's monitor is modelled: frames over 50 ms, the render after a DOM-changing task, blockingDuration, and scripts with Chrome's invoker names and V8's script origin.
- **Paints presented during a long task** (827d387ed): Chrome's compositor presents while the main thread runs the next task, so first-paint keeps the time it was queued with. Before, first-paint followed the challenge's XHR in the list; now the order is Chrome's.
- **The tab's icon** (9a11c8431, `frame/resource_load.zig` `favicon`): Chrome's challenge serialized `https://www.topps.com/favicon.ico` among the top page's resource names. After the top document's load event Chrome fetches every icon candidate in turn: the head's `rel~=icon` links, last first, or `/favicon.ico` when there are none. Each is a resource entry with initiatorType `other`, a 404's too, and frames fetch none. Tests: `tests/performance_favicon*.html`.
- **The load event waits for a script a zero timer inserts** (f960d7722, `ScriptManager.zig` `checkLoadSoon`): Blink checks for the load event on a task after an async script runs, so a `setTimeout(0)` that script queued runs first. chl_page inserts api.js that way, and in Chrome the top page's load waits for it. Test: `tests/element/html/script/load_after_timer.html`.
- **Connections by network partition** (77cc56e08, `http.Partition`, `Transfer.partitionKey`): Chrome keeps connections, DNS and TLS sessions apart by top-level site, cross-site frame and credentials. In its NetLog, api.js (`crossorigin=anonymous`) goes out on a connection of its own, and the Turnstile iframe gets a new one with a full handshake, shared by its flow, pat and di requests. Lightpanda sent all of them on one. Test: `tests/net/partition.html`, with the test server's `/connection-id`.
- **`cdp_enc.mjs`** now hides its own `/__lpenc` fetches from the performance getters. Earlier Chrome captures (`enc_chrome50`) list them as resource entries, which are capture artifacts.

What the comparison shows now, Chrome's no-QUIC NetLog against topps60 (ms since the iframe's navigation started):

| step | Chrome | Lightpanda |
|---|---|---|
| iframe `flow` #1 | 334 | ~310 |
| `pat` | 785 | ~750 |
| `di` image preload | 964 | ~1750 |
| `flow` #2 | 2527 | ~2730 |

- Between `pat` and `di`, Lightpanda runs long tasks of 155, 118 and 379 ms, all Worker.onmessage or setTimeout handlers in the iframe. So the iframe's serialized list differs after the first XHR. Chrome: `xhr, LoAF, mark`. Lightpanda: `xhr, LoAF, LoAF, LoAF, link (di), LoAF, mark`. A local probe shows Chrome lists a `link` preload's entry like Lightpanda does; the difference is when the steps run.
- Ruled out on the way:
  - **Chrome's new www.topps.com connection for the XHR:** pool-wide "going away" flushes at 265 and 2181 ms, which look like component updates in a fresh profile.
  - **The second `https://www.topps.com/` name in Chrome's capture:** not in its NetLog.
  - **The CSS cascade test:** it reads only `title` and `contains`.
- **Not pursued:** the window and screen numbers. Chrome's capture had 1853x1048 in a 1920x1080 screen; Lightpanda reports 1944x1192 in 2560x1440. Both are plausible, and nothing shows the challenge scoring them.

## Workers and the proof of work after the click (2026-12-29, later)

topps62 to topps67. All were still challenged after the click.

- **What the challenge does with workers.** The iframe makes one blob worker that evals what it is sent (through a Trusted Types policy). In round 1 it is sent the navigator probe (`platform`, `languages`, `hardwareConcurrency`, `deviceMemory`, `userAgent`), the `pat` and `brunhild` fetches (both made from the worker), a timer-resolution loop and a `debugger` timing probe.
- **After the click** the iframe starts nine more such workers and sends each a 100 ms SHA-256 proof of work. Each hashes `prefix|counter|suffix` with `crypto.subtle.digest` until 100 ms have passed (a JS SHA-256 when there is no `crypto.subtle`), then posts back the best string, the hash count and the best number of leading zero bits. The best string is in the post-click `flow`.
- **Lightpanda ran the nine one after another.** A worker shares the page's thread and V8 isolate, and the loop is one long chain of microtasks, so the results came 100 ms apart (5967 to 6772 ms in topps60) and the page and iframe were frozen for about 900 ms. Chrome runs each worker on its own thread: in a local probe its nine finish within about 102 ms, and the page's 10 ms interval ticks 10 times meanwhile (Lightpanda's: once). Chrome's digest runs synchronously on the calling thread (`WebCryptoImpl::Digest` in `components/webcrypto/webcrypto_impl.cc`).
- **Two experiments, both still failed** (patches in `tools/chrome-parity/experiments/`):
  - topps66: a worker's digest settles on a 0 ms task, so the workers take turns with each other and the page. Timing became Chrome's, but each worker managed only about 900 hashes.
  - topps67: each proof-of-work message runs in a bare V8 isolate on a thread of its own. Locally this matches Chrome's timing (all nine within 108 ms against Chrome's 101, and 10 interval ticks in both). On topps the nine finished within 32 ms of each other, 360 ms after the click, and the challenge still answered "challenged again", twice.
  - So the workers running one after another is not the deciding signal on its own. The hash counts were not matched: Lightpanda's threads hash 14,000-19,000 times per 100 ms, and Chrome's workers 5,500-9,000 when nine run together (about 20,000 when one runs alone). Why Chrome's rate drops in parallel is unknown. The machine was also busy with other jobs then, and Chrome's counts ranged from 700 to 9,000.
- **Real threaded workers** would be a large refactor: an isolate per worker, messages through V8's ValueSerializer, and network through the page's HttpClient so that connections and cookies stay Chrome's. Not started, since topps67 says it would not be enough alone.
- **Idle waits** (cb863f063): the solver's loop slept a fixed 20 ms when only intervals were pending, past intervals already due (the challenge sets 900 ms and 1000 ms ones). It now wakes for the next task.
- **Round 1's slow steps** (lead 6): the V8 profile of the window between `pat` and `di` (topps65) has no hotspot. About three quarters is the challenge's own JS and V8 builtins, and a quarter is Lightpanda's Zig, which a debug build runs unoptimized.

## On the wire, byte for byte (2026-12-30)

`tools/chrome-parity/tcp` captures zendriver-driven Chrome 155 and Lightpanda against the same local server, in a container, and decodes both. `./all.sh lp|chrome [SCENARIO...]` captures; `show.py DIR...` prints segments, TLS records and HTTP/2 frames, `headers.py NAME...` diffs HPACK blocks, `h1.py NAME...` diffs HTTP/1.1 requests. Captures land in `work/NAME.lp` and `work/NAME.chrome`. Chrome drops its sockets when a network interface comes or goes, so don't start or stop bridge containers during its captures.

- **What now matches:** every HPACK block and HTTP/1.1 request in the scenarios, frames and TLS records, WebSocket bytes, WINDOW_UPDATE thresholds, keepalive, the second socket opened next to a page's first, idle PINGs, and when connections close (no close_notify, no GOAWAY).
- **Sockets:** an HTTP/2 session never expires, a used HTTP/1.1 one lasts 5 minutes, and an unused one a minute (Chrome's value is at most 75 s by capture; 60 s is from memory of its source). `HttpClient.sleep` keeps idle connections served while a wait has nothing in flight.
- **Order and priority:** the prescan also fetches stylesheets and images. Until `<body>` is in, `Owner.hasLoadSlot` holds back what Blink's ResourceLoadScheduler does; `loosenLoads` ends it. `cork`/`uncork` sort what one task asks for.
- **Cache modes:** `fetch()`'s `cache`, a script's conditional header, a range request, EventSource and a reload send Chrome's `Pragma`/`Cache-Control` (`Transfer.cacheMode`).
- **wss:** offers `http/1.1` by ALPN, no ALPS, and resumes the page's TLS session (`setWebSocketPartition`).
- **Known differences:**
  - `fetch()` resolves when the body is complete, Chrome's at the headers. So a request that waits for one, or an abort halfway through a body, goes out later.
  - Not loaded at all: `@import`, fonts, video, CSS backgrounds, prefetch, `as=font` and `as=fetch` preloads.
  - Chrome's PRIORITY frames for images once laid out, the moment a lazy image loads, and the place of a script at the end of `<body>` (`prio`: `body.js`, `lazy.svg`, `dynamic.css`).
  - Segment sizes under a full window, the second SYN (2 to 9 ms after the first in Chrome, under 1 ms here) and how a large compressed WebSocket message is cut depend on timing.
  - `Sec-Fetch-User: ?1` on Chrome's second navigations comes from zendriver evaluating with `user_gesture=True`.
  - Not measured: WebSockets over HTTP/2, redirects to another origin, cross-origin subresources.
- **Imperva's "Pardon Our Interruption":** `fetch` dumps at `load` by default, before that page's script has set its cookie and reloaded. `--wait-until done` waits for both (checked on a local copy with a stand-in script, not on a real site).

## Canvas and WebGL output (2026-12-30)

The aim is that every read of a WebGL or 2D canvas returns what headed Chrome 155 returns. Canvases drawn on the CPU (`willReadFrequently: true`) and WebGL are there almost everywhere. **Default 2D canvases, which headed Chrome draws on the GPU, are not.**

### Where the probes stand

Against the saved reference (headed Chrome on an Intel laptop's GPU):

| probe | same | different | before this work |
|---|---|---|---|
| `webgl` | 1095 | 12 | 550 / 557 |
| `canvas2d` | 296 | 299 | 99 / 496 |

- **`webgl`:** all 12 are the unmasked renderer string, left as it is on purpose.
- **`canvas2d`:** 231 of the 299 are GPU canvases. Of the other 68, most are text in fonts the reference machine has and the other doesn't, so judge those with a Chrome on the same machine. The rest: `foreignObject` in an SVG, scaled SVG shapes, high-quality smoothing, display-p3, two `createImageBitmap` resizes, `captureStream`'s random id.

Against a headless Chrome 155 on the same machine (CPU canvases, same fonts): shapes, strokes, clips, images, filters, shadows and text match byte for byte, except what "Known differences" lists.

### Left to do

1. **GPU canvases.** Antialiased edges there come from Skia's GPU backend and vary by machine. The saved reference holds only hashes and sums, so this needs pixel dumps from a headed Chrome on the machine to be matched.
2. SVG images: filters, masks, patterns, markers, `foreignObject`, `textPath`.
3. `color-mix()`, relative colors and `none` in canvas colors.

### Known differences

- SVG images, 8 of 115 probe cases: a union of two clip circles (45 px), a gradient under a shadow (off by 1) or a blur, and some opacity groups (1 to 32 px).
- Emoji under a rotated, skewed or uneven transform: a few units.
- `direction: rtl` over all left-to-right text with marks that don't compose (x̄, Hindi): Chrome reverses the words.
- `display-p3` and `float16`: last-digit rounding in half floats, a few gradient pixels off by 1 or 2; `float16` display-p3 drawn onto an 8-bit canvas differs more where alpha is tiny.
- Font-relative units (`ex`, `ch`, `lh`...) in `ctx.font` are constants measured with DejaVu Sans and Times New Roman (`default_font_units` in `canvas/text.zig`).
- SwiftShader (headless) rounds multisample resolves up and hardware down; Lightpanda follows the hardware.

### Chrome's encoders

- **PNG:** `Filter::Up`, deflate level 1, 4096-byte IDATs. No profile chunk for sRGB, `iCCP` for display-p3. A `float16` canvas gives a 16-bit PNG.
- **JPEG:** premultiplied RGBX on black, 4:2:0 (4:4:4 at quality 100), `optimize_coding`, default quality 92, ICC in APP2.
- **WebP:** lossy method 3, default quality 80. Quality 1 means lossless, method 0, quality 75. Then VP8X (flag 0x20 for the profile, 0x10 for alpha) and `ICCP`.
- A quality outside 0..1 uses the default. Types are case-insensitive. `image/jpg`, bmp, gif and avif fall back to PNG. `convertToBlob` defaults to quality 1.
- WebGL `alpha:false`: RGBA PNG from `toDataURL`, RGB from `toBlob` and `convertToBlob`. A 2D `alpha:false` canvas gives RGBA.
- WebGL `premultipliedAlpha:false`: `toDataURL` and `toBlob` encode the raw values, `convertToBlob` goes through a premultiply round trip (51 becomes 52).

### How Chrome's CPU canvas draws

- **Shapes:** rectangles stay rectangles. `clearRect` isn't antialiased. A clip within 1/8 px of whole pixels is hard, any other is antialiased; OffscreenCanvas clips never are. Operators that reach outside the shape go through a layer. `copy` clears under the clip first.
- **Blitters:** each Skia blitter call rounds in its own way, so coverage alone isn't enough (`paint.Legacy`). When a shape's bounds (control points included) pass the clip's left or right side, a clipping blitter splits two-pixel blits into runs, which changes opaque colors other than black by one (`RealBlitter.cut_x` in `canvas/aaa.zig`).
- **Stroke and fill:** a convex shape made of lines keeps only its stroke's outer edge.
- **Images:** low quality is the legacy sampler, medium is bilinear with mipmaps, high is Mitchell and only when scaling up both ways. Patterns are never bicubic. `globalAlpha` on an image is 8-bit.
- **Gradients:** any CSS Color 4 stop switches to Oklab, unpremultiplied. A focal gradient is scaled by |1 - focalX|.
- **Colors:** hex, named and `rgb()` round to bytes; `hsl()`, `hwb()`, `color()` and lab keep floats.
- **Filters:** matrices for grayscale, sepia, saturate and hue-rotate; byte tables for invert, opacity, brightness and contrast; blur is three boxes.
- **Members of `ImageData`:** data, width, height, colorSpace, pixelFormat, in that order.

### Text

- **Fallback order** is fontconfig's: the `<prefer>` families of sans-serif in `/etc/fonts/conf.d`, in file order. A fallback face is the regular one, with bold (600 and up) and italic synthesized. Before that, bold or italic text tries the first listed family's regular face.
- `serif`, `sans-serif` and `monospace` go to fontconfig. `cursive`, `fantasy`, `math`, `fangsong` and `ui-*` are the standard font.
- fontconfig turns hinting off for DejaVu below 7.5 px and for WenQuanYi Zen Hei, when named and not when fallen back to.
- Letter-spacing leaves the letters of cursive scripts alone (Arabic, Syriac, N'Ko, Mongolian...). Soft hyphens, controls and direction marks take no room.
- Spaces don't kern unless `fontKerning` is `normal` or `textRendering` asks for it. Small caps are synthesized at round(size x 0.7). `lang` resets `fontStretch`.
- Emoji: bilinear from the nearest mipmap; quarter-pixel positions as a fallback, whole ones when the family is named; `strokeText` fills them.
- `font = 'caption'` and the other system fonts give `16px Arial`. `em` is 10px.

### Images and SVG

- A cut-off file still loads if Chrome's decoder reaches the image: PNG up to the IDAT header with correct CRCs, GIF its first image descriptor, JPEG its first SOS, WebP the whole RIFF. `createImageBitmap(blob)` rejects such files, `<img>` draws the rows it has.
- `img.decode()` on nothing decodable rejects with EncodingError "The source image cannot be decoded.". `createImageBitmap` of an SVG blob rejects with InvalidStateError "The source image could not be decoded.".
- An SVG is drawn as vectors (`canvas/SvgImage.zig`): a hard clip to the destination rounded out, then an antialiased one at the viewport. Alpha, an operator or a filter takes a layer. One without a size takes the canvas'.
- WebGL `texImage2D` from an `<img>` takes the file's own unpremultiplied colors unless premultiplying is asked for. ImageBitmaps upload as stored.

### WebGL

- 4x multisampling, samples at (6,2), (14,6), (2,10), (10,14) of 16, shaded at the center, resolve averages bytes with ties down.
- `clear` rounds half to even (0.1 is 26, 0.3 is 76, 0.5 is 128).
- Queries and syncs report results in a later task only. Extension parameters read only once the extension is enabled. A draw with an unbound or small uniform buffer is INVALID_OPERATION, and so is a blit to the antialiased default framebuffer.

Not tested yet: whether Chrome clears an in-document WebGL canvas after compositing without `preserveDrawingBuffer`. A detached one keeps its pixels.

## Pointer events (2026-12-29, from the pointer probe)

The challenge registers `pointerover`, `pointermove`, `mousemove`, `wheel`, `keydown`, `touchstart` and `click` on the top page's `window`. It also listens inside the iframe and reads every MouseEvent/PointerEvent field. Chrome 155 and Lightpanda were given the same CDP mouse path, and these differences were fixed (`frame/user_input.zig`):

- **Boundary events** (`*over`, `*out`, `*enter`, `*leave`) now carry movementX/Y 0. Before, they had the move's delta.
- **Movement is per frame** (`Frame._mouse.last`). A frame's first move moves by 0, and coming back into a frame moves from where the pointer left it. Before, movement was page-wide.
- **One timeStamp per mouse message** (`Page.input_time_stamp`, `Event.stampInput`). Every mouse, pointer, wheel and drag event a message causes carries the message's arrival time. Before, events from one move spread over ~7 ms.
- **Site isolation** (`localRoot`, `Frame._mouse.hover`): only the renderer under the pointer gets a move. Entering a cross-site iframe fires nothing in its parent, leaving it fires nothing in it, and the parent's hover stays where it was. A same-site iframe still fires boundary events in both, as in Chrome.

Afterwards both documents' streams matched Chrome's on type, target, movement, coordinates, buttons and relatedTarget. Three things still differ: Chrome's `pointerrawupdate` and its enter events on `#document` (the challenge listens to neither), and pointerdown pressure, where Chrome-over-CDP gives 0 only because the message has no `force`. topps49, with all of this, still got "challenged again" after the click.

## Changes in the session before (all Chrome-verified, all from the trace)

- **FontFace binary sources** (`webapi/css/FontFace.zig`):
  - `new FontFace(name, ArrayBuffer | view)` now checks the bytes with the font parser (`canvas/hint.zig`) and settles at once.
  - Invalid data gives status `error` and rejects with `SyntaxError: Invalid font data in ArrayBuffer.`
  - The challenge passes a truncated 10-byte WOFF2 header, so both browsers report `error`.
  - Test: `tests/css/font_face.html` `binary_source`, with the OFL fixture `font_face_lycian.ttf`.
- **`<link rel=preload as=image>`** (`frame/resource_load.zig` `imagePreload`, `Frame._image_preloads`):
  - A real request, with resource timing `initiatorType: "link"`.
  - An `<img>` for the same URL reuses it: complete synchronously if the preload has settled, otherwise it waits for it.
  - Test: `tests/element/html/link_preload_image.html`.
  - The challenge's `/h/g/di/` load works this way.
- **WebGL lost context** (`WEBGL_lose_context`, `webgl/State.zig` `lose`, `webgl_impl.zig` `guardLost`):
  - The challenge calls `loseContext()` and then keeps reading.
  - Every context method is wrapped. Once lost, it returns Chrome's values: null, 0, -1, false, `FRAMEBUFFER_UNSUPPORTED`, or `CONTEXT_LOST_WEBGL` once from `getError`.
  - `create*` still returns objects.
  - `restoreContext` and a second `loseContext` give `INVALID_OPERATION`.
  - Test: `tests/canvas/webgl.html` `lose_context`.
  - `build_tools/gen_webgl.py` emits the wrapper. `webgl_generated.zig` was transformed to match rather than regenerated from the IDL, so regenerate it once to confirm they agree.
- **Trace tooling** (`js/Caller.zig`, trace builds only): constructor tracing, `@ms` timestamps, typed-array argument shapes, `API-BYTES`.

Second commit: `canvas/text.zig`, tiny-font metrics and colour-bitmap advances.

- `probe/measure.html` matched Chrome on 80 of the challenge's 90 measurements.
- The 10 that differed are all `OffscreenCanvas` emoji at `1px sans-serif`. There Chrome:
  - keeps Skia's unrounded ascent and descent for tiny fonts (Blink's `AscentDescentWithHacks`, when ascent < 3 or ascent + descent < 2);
  - truncates a bitmap glyph's advance to 1/65536 (😀 at 1px is 81769/65536).
- Unit tests with Chrome's values pass, as do all 103 canvas tests.
- Not yet done: re-running `probe/measure.html` with a rebuilt binary to confirm all 90 match.

## Everything else on this branch

This branch carries several sessions of uncommitted work, by area:

- **Turnstile solver:**
  - It waits for the post-challenge response instead of reporting "solved" when the reload starts.
  - It clicks afresh on each challenge page, waits 5 s before declaring failure, and stops after 3 rounds.
  - Tests use the `/challenge/cloudflare` test route.
- **Identity:**
  - It claims Chrome 155 (to match the embedded V8 15.5), with a host profile in `Fingerprint.zig`.
  - Headed-Chrome signals without a window: frame 24x112, a Wayland screen, permissions, 60 Hz rAF.
  - Client hints (`network/ClientHints.zig`).
- **JS surface:**
  - Every Chrome 155 global exists: 401 generated by `build_tools/gen_interfaces.py` from `chrome_globals.json` into `webapi/generated_interfaces.zig`.
  - Element and Document prototypes match Chrome member for member, in order, with function `length` and getter or setter kinds.
  - [SameObject] collections keep their identity.
  - Iterators follow Chrome's prototype chain.
  - Binding errors carry Chrome's messages.
- **CSSOM:**
  - `CSSStyleDeclaration` lists Chrome's camelCase names.
  - Computed styles (`css/computed*.zig`), shorthands and legacy aliases, Typed OM and `StylePropertyMap`.
  - `MediaList`, `StyleSheet`, font-family serialization.
- **Layout:** a Chrome-faithful engine in `src/browser/layout/`, which replaces the 5x5 placeholder boxes. Test expectations are Chrome 155's real numbers.
- **Canvas 2D:**
  - Ports of Skia's analytic AA (`aaa.zig`), stroker (`skstroke.zig`), hairlines, blur (shadows), legacy blitters and Blink's path math.
  - TrueType parsing and hinting (`truetype.zig`, `hint.zig`, Rust in `src/rust/hint`).
  - Colour emoji from CBDT bitmaps; text widths exact to Chrome.
- **WebGL / WebGL2:**
  - A software GLSL compiler and renderer (`webgl/`).
  - Per-platform limits and extensions; Mesa Intel strings.
- **WebAudio:** OfflineAudioContext oscillator and compressor, bit-exact using RustFFT 6.4.1 as Chrome 155 does (`src/rust/webaudio`).
- **Trusted Types:** eval compiles a TrustedScript, as in Chrome, when the relinked V8 is present.
- **Media and RTC shapes:** MediaSource, RTCRtp*, MediaStream, built-in AI, SpeechSynthesis, ViewTransition and others.
- **Frames:**
  - Permissions policy.
  - Cross-origin isolation tests (`*.headers` fixtures set response headers in the test server).

## Tests

`make test` passed 2326 of 2326 (9 skipped) with the network work of 2026-12-30, before the canvas groundwork was added. Earlier, two tests failed now and then on timing (`WebApi: Frames`, and `server: HTTP command errors`, which deletes a session while page creation is still running); both pass when run alone. Run `zig fmt --check ./*.zig ./**/*.zig` before pushing; CI runs the same command.
