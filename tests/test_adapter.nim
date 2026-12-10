## The TermAssert adapter on the conformance application's terminal build, in a
## real pty: fast and realistic runs, out of process over JSON lines, the cast
## it records, and what it refuses. Every check runs the real application
## through the built `dvs-termassert-notes`; no stand-ins.

import std/[json, os, osproc, strutils, unittest, streams, strtabs, algorithm, monotimes, times]
from std/unicode import validateUtf8
import nim_libvterm
import demo_video_script_termassert

let bin = getEnv("DVS_BIN_DIR", "build/bin")
let tool = bin / "dvs-termassert-notes"
let dvsRoot = getEnv("DVS_ROOT", "../DemoVideoScript")
let pack = dvsRoot / "conformance/pack/notes-app.pack.yaml"
let scenarios = dvsRoot / "conformance/scenarios"
let here = currentSourcePath().parentDir

proc runJson(scenario, backend: string; extra: seq[string] = @[]): JsonNode =
  let p = startProcess(tool, args = @["run", scenario, "--pack", pack, "--backend", backend,
                                      "--json", "--record", "off"] & extra,
                       options = {poStdErrToStdOut})
  let o = p.outputStream.readAll()
  discard p.waitForExit()
  p.close()
  for line in o.splitLines:
    if line.startsWith("{"): return parseJson(line)
  raise newException(ValueError, "no result: " & o)

proc statuses(r: JsonNode): seq[string] =
  for s in r["steps"]: result.add s["path"].getStr & ":" & s["status"].getStr

suite "the TermAssert adapter":
  test "in process and over JSON lines give identical step results":
    for name in ["archive-from-keyboard", "context-menu-pin"]:
      let f = scenarios / name & ".yaml"
      let a = runJson(f, "termassert")
      let b = runJson(f, "cmd:" & tool & " --serve")
      checkpoint name & ": " & $a["message"] & " / " & $b["message"]
      check a["outcome"].getStr == "passed"
      check b["outcome"].getStr == "passed"
      check statuses(a) == statuses(b)

  test "a drag reorders the list through TermAssert's press, motion and release":
    let r = runJson(scenarios / "drag-to-reorder.yaml", "termassert", @["--mode", "realistic"])
    checkpoint $r["message"]
    check r["outcome"].getStr == "passed"

  test "an application that enables only click tracking admits no drag":
    let r = runJson(scenarios / "drag-to-reorder.yaml", "termassert-click-only")
    check r["outcome"].getStr == "unsupported"
    check r["unsupported"][0]["capability"].getStr == "input.pointer.drag"

  test "what is not on screen is unsupported, not answered from elsewhere":
    let r = runJson(scenarios / "search-and-matchers.yaml", "termassert")
    check r["outcome"].getStr == "unsupported"
    var caps: seq[string]
    for u in r["unsupported"]: caps.add u["capability"].getStr
    check "binding.note.property.body" in caps
    check "binding.note.property.tags" in caps

  test "Shift with a named key reaches the application":
    let r = runJson(here / "scenarios/shift-arrow.yaml", "termassert")
    checkpoint $r["message"]
    check r["outcome"].getStr == "passed"

  test "a chord sequence is sent key by key, ChordKeyGapMs apart":
    var log: seq[string]
    sendChordSequence(["Esc", "Esc", "Esc"],
      proc (c: string) = log.add("send " & c),
      proc (ms: float) = log.add("wait " & $int(ms)))
    let gap = "wait " & $ChordKeyGapMs
    check log == @["send Esc", gap, "send Esc", gap, "send Esc"]
    # spaced like a person's taps, and three of them well inside a second
    check ChordKeyGapMs >= 100
    check 2 * ChordKeyGapMs < 500
    log.setLen 0
    sendChordSequence(["Shift+Down"], proc (c: string) = log.add("send " & c),
                      proc (ms: float) = log.add("wait"))
    check log == @["send Shift+Down"]

  test "a key no terminal can encode is refused, never sent without its modifier":
    let r = runJson(here / "scenarios/ctrl-enter.yaml", "termassert")
    check r["outcome"].getStr == "failed"
    check "no terminal encoding for ctrl+enter" in $r["steps"]

  proc runEcho(scenario: string): JsonNode =
    let p = startProcess(bin / "input-echo", args = @["run", here / "scenarios" / scenario,
        "--pack", here / "support/echo.pack.yaml", "--backend", "termassert", "--json",
        "--record", "off"], options = {poStdErrToStdOut})
    let o = p.outputStream.readAll()
    discard p.waitForExit()
    p.close()
    for line in o.splitLines:
      if line.startsWith("{"): return parseJson(line)
    raise newException(ValueError, "no result: " & o)

  test "the wheel turns four ways: SGR buttons 66 and 67 left and right":
    let r = runEcho("wheel-four-ways.yaml")
    checkpoint $r["steps"]
    check r["outcome"].getStr == "passed"

  test "the wheel turned while modifiers are held carries them: Ctrl+wheel up is SGR button 80":
    # A held modifier is spelled `press: Ctrl` ... `release: Ctrl`, and a wheel
    # step names no modifiers of its own, so the pair is the only way to write
    # Ctrl+wheel. Delivered without the modifier it would be a different input
    # reported as passed; each wait below needs the modifier bits on the wire.
    let r = runEcho("wheel-under-held-modifiers.yaml")
    for s in r["steps"]:
      if s["status"].getStr != "passed":
        checkpoint "step " & s["path"].getStr & " " & s["status"].getStr & ": " & s{"message"}.getStr
        break
    check r["outcome"].getStr == "passed"

  test "a triple Escape reaches the application as three Escapes":
    let r = runEcho("triple-escape.yaml")
    checkpoint $r["steps"]
    check r["outcome"].getStr == "passed"

  test "the window's focus changes reach an application that asked for them":
    let r = runEcho("window-focus.yaml")
    checkpoint $r["steps"]
    check r["outcome"].getStr == "passed"

  test "a focus change is refused for an application that did not ask for reports":
    let r = runEcho("window-focus-unasked.yaml")
    check r["outcome"].getStr == "failed"
    check "did not ask for focus reports" in $r["steps"]

  test "an act step is the binding's change outside the application, between two steps":
    let dir = getTempDir() / "dta-act-" & $getCurrentProcessId()
    createDir(dir)
    defer: removeDir(dir)
    putEnv("DTA_ACT_DIR", dir)
    let r = runEcho("act-writes-a-file.yaml")
    checkpoint $r["steps"]
    check r["outcome"].getStr == "passed"
    check readFile(dir / "outside.txt") == "written outside"

  test "the settle rule, on a scripted clock: the quiet span after the last output":
    # a read waits its idle time on the clock, and returns what the script
    # says the application wrote meanwhile
    var t = getMonoTime()
    var script = @[3, 0, 0, 5, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
    var reads = 0
    proc drain(idleMs: int): int =
      t = t + initDuration(milliseconds = idleMs)
      result = (if reads < script.len: script[reads] else: 0)
      inc reads
    check settleOver(drain, proc (): int = 0, proc (): MonoTime = t, 5000)
    # the output at the fourth read restarts the span: 300 ms at 60 ms a read
    # is five more quiet reads after it
    check reads == 4 + 5
    # a pause shorter than the span is not the end of a redraw
    t = getMonoTime()
    reads = 0
    script = @[3, 0, 0, 0, 0, 2, 0, 0, 0, 0, 0]
    check settleOver(drain, proc (): int = 0, proc (): MonoTime = t, 5000)
    check reads == 6 + 5
    # input the application has not read holds the span off, however quiet
    # the screen: it starts once the input is read
    t = getMonoTime()
    reads = 0
    script = newSeq[int](20)
    var unread = @[3, 3, 3, 3, 3, 3, 3, 3, 0]
    var asks = 0
    proc pending(): int =
      result = (if asks < unread.len: unread[asks] else: 0)
      inc asks
    check settleOver(drain, pending, proc (): MonoTime = t, 5000)
    # eight quiet reads with input unread, then the read input and five more
    check reads == 8 + 5
    # output that never stops never settles
    t = getMonoTime()
    reads = 0
    script = newSeq[int](200)
    for i in 0 ..< script.len: script[i] = 1
    check not settleOver(drain, proc (): int = 0, proc (): MonoTime = t, 1000)

  test "settled waits for the last of several redraw bursts":
    let slow = bin / "slow-redraw"
    for i in 1 .. 3:
      let p = startProcess(slow, args = ["run", here / "scenarios/slow-redraw.yaml", "--pack",
                                         here / "support/slow.pack.yaml", "--backend", "termassert",
                                         "--record", "off"], options = {poStdErrToStdOut})
      let o = p.outputStream.readAll()
      let code = p.waitForExit()
      p.close()
      checkpoint o
      check code == 0

  test "a repaint that outlasts the old 5 s settle bound is waited on, up to the cap":
    # `launch-drifting` repaints for 7 s after the key: the adapter reports the
    # application still answering, so the runner waits for it; a 5 s settle cap
    # still fails it, as the fixed bound did
    let slow = bin / "slow-redraw"
    proc runDrift(extra: seq[string]): (string, int) =
      let p = startProcess(slow, args = @["run", here / "scenarios/slow-drift.yaml", "--pack",
                                          here / "support/slow.pack.yaml", "--backend", "termassert",
                                          "--record", "off"] & extra, options = {poStdErrToStdOut})
      let o = p.outputStream.readAll()
      let code = p.waitForExit()
      p.close()
      (o, code)
    let (o, code) = runDrift(@[])
    checkpoint o
    check code == 0
    let (o2, code2) = runDrift(@["--settle-cap", "5000"])
    checkpoint o2
    check code2 == 1
    check "did not settle within 5000 ms after the input (the settle cap): it was still writing " &
          "to the terminal" in o2

  test "a cast event never ends inside a UTF-8 character":
    let s = "ab▕≡▏"                       # 2 ASCII bytes, then three 3-byte characters
    check completeUtf8End(s, 0) == s.len  # whole
    check completeUtf8End(s[0 ..< 3], 0) == 2   # the first byte of ▕ is held back
    check completeUtf8End(s[0 ..< 4], 0) == 2   # and its first two
    check completeUtf8End(s[0 ..< 5], 0) == 5
    check completeUtf8End(s[0 ..< 6], 2) == 5   # from an offset, the same
    check completeUtf8End("é", 0) == 2 and completeUtf8End("é"[0 ..< 1], 0) == 0
    check completeUtf8End("\xF0\x9F\x98", 0) == 0   # an emoji's first three of four
    check completeUtf8End("\xF0\x9F\x98\x80", 0) == 4
    check completeUtf8End("", 0) == 0

  test "a realistic run records a cast that replays to the final screen":
    let dir = getTempDir() / "dta-cast-" & $getCurrentProcessId()
    defer: removeDir(dir)
    let p = startProcess(tool, args = ["run", scenarios / "archive-from-keyboard.yaml", "--pack",
                                       pack, "--backend", "termassert", "--mode", "realistic",
                                       "--record", "always", "--out", dir],
                         options = {poStdErrToStdOut})
    discard p.outputStream.readAll()
    check p.waitForExit() == 0
    p.close()
    let castLines = readFile(dir / "session.cast").strip.splitLines
    let header = parseJson(castLines[0])
    check header["version"].getInt == 2
    var s = newScreen(header["height"].getInt, header["width"].getInt)
    var last = -1.0
    for line in castLines[1 .. ^1]:
      let e = parseJson(line)
      check e[0].getFloat >= last
      last = e[0].getFloat
      check e[1].getStr == "o"
      check validateUtf8(e[2].getStr) == -1   # each event decodes on its own
      s.feed(e[2].getStr)
    var still: seq[string]
    for l in readFile(dir / "steps/9-after-archive.txt").splitLines: still.add l.strip(leading = false)
    var replayed: seq[string]
    for r in 0 ..< header["height"].getInt:
      replayed.add s.region(r, 0, header["width"].getInt, 1).strip(leading = false)
    while still.len > 0 and still[^1] == "": discard still.pop
    while replayed.len > 0 and replayed[^1] == "": discard replayed.pop
    check replayed == still
    check fileExists(dir / "steps/9-after-archive.svg")

proc runIn(build: string; args: seq[string]): (string, int) =
  var e = newStringTable()
  for k, v in envPairs(): e[k] = v
  e["BUILD_DIR"] = build
  let p = startProcess(tool, args = args, env = e, options = {poStdErrToStdOut})
  let o = p.outputStream.readAll()
  let code = p.waitForExit()
  p.close()
  (o, code)

proc runsOf(build, scenario: string): seq[string] =
  let g = build / "scenario-runs" / scenario / "termassert"
  if dirExists(g):
    for kind, p in walkDir(g):
      if kind == pcDir: result.add p
  result.sort()

suite "recordings and documentation captures on the terminal":
  test "a failing run leaves its recording under the build directory":
    let build = getTempDir() / "dta-fail-" & $getCurrentProcessId()
    defer: removeDir(build)
    let (o, code) = runIn(build, @["run", here / "scenarios/broken-expectation.yaml", "--pack",
                                   pack, "--backend", "termassert"])
    checkpoint o
    check code == 1
    let runs = runsOf(build, "termassert-broken-expectation")
    check runs.len == 1
    check ("recording: " & runs[0]) in o
    let m = parseJson(readFile(runs[0] / "manifest.json"))
    check m["outcome"].getStr == "failed"
    for f in ["steps/1-state.json", "steps/1-key.txt", "steps/1-key.svg", "steps/2-state.json",
              "failure/observation.json", "failure/surface.txt", "failure/backend.log"]:
      checkpoint f
      check fileExists(runs[0] / f)
    check fileExists(runs[0] / "session.cast")

  test "an undeclared live clock fails a capture run; declared, two runs are byte-identical":
    let build = getTempDir() / "dta-det-" & $getCurrentProcessId()
    defer: removeDir(build)
    let f = here / "scenarios/clock-capture.yaml"
    let (o, code) = runIn(build, @["run", f, "--pack", pack, "--backend", "termassert",
                                   "--record", "always", "--deterministic"])
    checkpoint o
    check code == 1
    check "an undeclared volatile region" in o
    for i in 0 .. 1:
      let (o2, c2) = runIn(build, @["run", f, "--pack", pack, "--backend", "termassert",
                                    "--record", "always", "--deterministic", "--pin", "clock",
                                    "--env", "LANG=C.UTF-8"])
      checkpoint o2
      check c2 == 0
      sleep(1100)
    let runs = runsOf(build, "termassert-clock-capture")
    check runs.len == 3
    let a = runs[1]
    let b = runs[2]
    for name in ["session.cast", "steps/3-first-selected.txt", "steps/5-second-selected.txt"]:
      checkpoint name
      check readFile(a / name) == readFile(b / name)
    check "#" in readFile(a / "steps/3-first-selected.txt").splitLines[0]
    let (p, pc) = runIn(build, @["capture-path", "scenario=termassert/clock-capture",
                                 "capture=second-selected"])
    check pc == 0
    check p.strip == b / "steps/5-second-selected.txt"
