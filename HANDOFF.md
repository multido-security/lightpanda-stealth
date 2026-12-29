# Handoff: Chrome parity for Cloudflare's challenge

Branch: `experimental-chrome-parity`. State as of 2026-12-28.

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

- **Network:** TLS / JA4, the HTTP/2 "Akamai" fingerprint (`build_tools/patch_http2.zig`), and the request headers.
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
- **`LP_SCRIPT_DUMP`:** writes every executed script to `NNN.js`.

The default `--wait-ms 5000` allows only one challenge round. Use 20000 to see all three.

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
| Orchestrate script, topps `flow` POST #0 | yes (953 / 961 B) | yes (945 B in round 1, 953 in rounds 2-3) |
| Turnstile iframe, `flow` #1 (~1.6 MB reply) | 2745 / 2737 B | 2737-2753 B |
| `pat` (401) and `brunhild` (IPv6-only, fails in both) | yes | yes |
| `/h/g/di/` image preload, then `<img>` | yes | yes (now via a real preload; see below) |
| WebSocket `wss://challenges.cloudflare.com/cdn-cgi/challenge-platform/h/g/w`, 11 pings | in round 1, 30-80 ms after `di` | **missing in round 1**; present in rounds 2-3 since the fixes below |
| `flow` #2 | ~70 KB, then **pass** | ~70 KB, then interactive checkbox |
| `flow` #3 after the click | none | ~72-73 KB, then "challenged again" |
| Final topps `flow` | 5361 / 5329 B | 4569 / 4553 B |

Open leads, in the order I'd chase them:

1. **No WebSocket in round 1.**
   - In round 2 the only new trace labels are `Location.host?` and the WebSocket members, so round 1's program never ran its WebSocket module.
   - That suggests the server sends a different program, chosen from what round 1's first POST reported.
   - That POST is 8 bytes shorter than Chrome's (945 vs 953), and the same POST is 953 in rounds 2-3. The link is unverified.
   - Next: diff the `API-ENC` lines before the first `XMLHttpRequest.send(obj:view[945])` against a later round's.
2. **Final topps `flow` is ~800 bytes smaller** than Chrome's (4.5 KB vs 5.3 KB). Not yet examined.
3. **Payload differences already known but not closed:**
   - **Glyph rasterization:** canvas text pixels. Chrome uses FreeType's v40 TrueType hinting. Exact output needs FreeType itself, a C dependency.
   - **`nextHopProtocol`:** Chrome uses h3 and Lightpanda h2.
   - **Version:** the claimed version is 155.0.8059.84, a real Linux stable build; this machine's Chrome is .79.
   - **Hardware values:** `hardwareConcurrency` / `deviceMemory` are 8 / 8, while this machine's Chrome reports 12 / 16. The challenge sorts numeric properties, so the order leaks values.
   - **WebGL renderer string:** Lightpanda claims UHD 630; this machine's Chrome reports RPL-P.
4. **WebSocket ping payloads** in Lightpanda look like `1758.7750000003725` and `2150.375`.
   - The timer step itself matches Chrome (0.1 ms, checked with `timeres.html` in a page and a worker).
   - `.775` fits an average of 0.1 ms values, so this may not be a difference.
   - Chrome's 11 ping payloads were 16-18 characters long. Not yet compared value by value.

Experiment on 2026-12-28: Chrome's clearance cookie doesn't carry over.

- I loaded Chrome's `cf_clearance` and `_cfuvid` into Lightpanda with `--cookie`, about 50 minutes after Chrome earned them.
- The first request was still answered with the challenge.
- The clearance is evidently bound to something about the client beyond the cookie. What that is was not checked; the `__cf_bm` cookie had also expired.

## Changes in the last session (all Chrome-verified, all from the trace)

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

`make test` passed 2310 of 2310 (9 skipped) with everything in the main commit; the canvas tests (103 of 103) also pass with the second commit. Run `zig fmt --check ./*.zig ./**/*.zig` before pushing; CI runs the same command.
