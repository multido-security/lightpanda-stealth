# Pointer-event probe: Chrome vs Lightpanda on the same mouse path

`drive.mjs` sends one CDP mouse path (22 moves into a cross-site iframe, a
press and a release, then 8 moves back out when the tag contains `exit`) to
any CDP endpoint. `site/top.html` and `site/frame.html` record every mouse,
pointer and focus event's fields, in the parent page and in the iframe, and
post them to `server.py`.

```bash
R=$(mktemp -d)
python3 -I server.py site "$R" &                   # serves 127.0.0.1:8773
google-chrome --headless=new --window-size=1920,1167 --user-data-dir="$(mktemp -d)" \
  --remote-debugging-port=9556 about:blank &
node drive.mjs http://127.0.0.1:9556 exit-chrome
zig-out/debug/bin/lightpanda serve --host 127.0.0.1 --port 9557 &
node drive.mjs http://127.0.0.1:9557 exit-lp
python3 -I compare.py "$R" exit-chrome exit-lp
```

The iframe is `localhost` inside `127.0.0.1`, so cross-site. A tag starting
with `same` loads it same-site instead.

What Chrome 155 does here, and Lightpanda now matches:

- Boundary events (`*over`, `*out`, `*enter`, `*leave`) carry movementX/Y 0.
- Movement is per frame: a frame's first move moves by 0, and a move back into
  a frame moves from where the pointer left it.
- Every event one mouse message causes has the same timeStamp.
- Entering a cross-site iframe fires nothing in its parent, and leaving it
  fires nothing in it (site isolation: only the renderer under the pointer
  gets the move). A same-site iframe fires boundary events in both.

Differences left: Chrome also fires `pointerrawupdate` and enter events on
`#document`; with no `force` in the CDP message Chrome's pointerdown pressure
is 0 (a real mouse gives 0.5, as Lightpanda does).
