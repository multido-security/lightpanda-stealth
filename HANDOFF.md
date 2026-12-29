# Handoff: Chrome parity for Cloudflare's challenge

Branch: `experimental-chrome-parity`. State as of 2026-12-29.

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

### Capturing what Chrome's challenge encodes

- **`tools/chrome-parity/cdp_enc.mjs URL OUT.json [seconds]`:** opens a headed Chrome with DevTools. It hooks `TextEncoder.prototype.encode` in every frame and worker, and clicks the Turnstile checkbox the way a person would if one shows. Values come back through a `__lpenc` fetch that the Fetch domain answers locally.
  - Set `ENC_SEED` to a used profile so the variations seed is copied. `ENC_WINDOW` defaults to `1944,1192`, the geometry Lightpanda reports.
  - Compare the result with the trace's `API-ENC` lines.

### Pointer-event probe

- **`tools/chrome-parity/pointer/`:** one CDP mouse path, sent to Chrome and to Lightpanda over a cross-site iframe, with every event field recorded in both documents. See its README.

### Probe pages: Chrome vs Lightpanda on the same read

`tools/chrome-parity/run_probe.sh NAME [lp-binary]` serves `probe/NAME.html`. It opens the page in the local Chrome, then in Lightpanda, and diffs the JSON each posts back. Options are documented in the script header:

- `HEADLESS=1`
- `SKIP_CHROME=1`
- `LP_EXTRA="--load-resources worker"` (workers are off by default in `fetch`)

Two probes are included:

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
6. **Slow steps in the iframe** (see "Later on 2026-12-29"): the `di` preload comes about 800 ms later than Chrome's, after long Worker.onmessage tasks, and the iframe's performance list has three more LoAF entries than Chrome's. Next: find which calls those handlers spend their time in, with a plain debug build, since the trace's own printing inflates them.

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
- **HTTP/2 `priority`:** Chrome sends `priority` per load priority over h2/h3 only: XHR/fetch/beacon `u=1, i`, iframe `u=0, i`, stylesheet `u=0`, image `i`, async scripts none. Over HTTP/1.1 only the top-level page sends one.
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

`make test` passes 2319 of 2319 with everything up to 77cc56e08. Earlier, two tests failed now and then on timing (`WebApi: Frames`, and `server: HTTP command errors`, which deletes a session while page creation is still running); both pass when run alone. Run `zig fmt --check ./*.zig ./**/*.zig` before pushing; CI runs the same command.
