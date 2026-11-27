## A binding for a terminal application that answers each key in three bursts,
## 150 ms apart ("a", then "ab", then "abc" on its first row): `settled` must
## not be reported before the last burst. The adapter settles after
## `QuietSpanMs` (300 ms) of silence by the clock, twice the pause between the
## bursts. The rule itself is checked on a scripted clock in
## `test_adapter.nim`; this application checks it against a real pty.
##
## The application is a real `sh` script in a real pty; the binding reads its
## first row. Not a stand-in for anything: it is the smallest application with
## a multi-burst redraw.

import std/[json, options, os, strutils, tables, times, monotimes]
import term_assert
import demo_video_script/[backend, cli]
import demo_video_script_termassert

const script = """stty raw -echo; printf 'ready'
while :; do
  c=$(dd bs=1 count=1 2>/dev/null) || exit 0
  [ -z "$c" ] && exit 0
  printf '\r\033[2Ka'; sleep 0.15
  printf '\r\033[2Kab'; sleep 0.15
  printf '\r\033[2Kabc'
done"""

const
  DriftMs = 7000      ## `launch-drifting`: how long it repaints after a key
  DriftStepMs = 30    ## between its repaints: a tenth of the adapter's quiet span

proc drift() =
  ## `launch-drifting`: an application that repaints every `DriftStepMs` for
  ## 7 s after a key (longer than the runner's old fixed 5 s settle bound), as a
  ## heavy application's redraw does on a loaded machine, and then shows
  ## "done". A loop of its own, not a shell's: no process is started between
  ## two repaints, so a loaded machine cannot stretch one gap past the quiet
  ## span.
  stdout.write "ready"
  stdout.flushFile()
  var c: char
  while stdin.readBuffer(addr c, 1) == 1:
    let until = getMonoTime() + initDuration(milliseconds = DriftMs)
    var i = 0
    while getMonoTime() < until:
      stdout.write "\r\e[2Kframe " & $i
      stdout.flushFile()
      inc i
      sleep(DriftStepMs)
    stdout.write "\r\e[2Kdone"
    stdout.flushFile()

proc slowBinding(): TermBinding =
  TermBinding(
    name: "slow redraw", tracking: mtNone, roles: newJNull(),
    stage: proc (ctx: TermContext; use: string; args: JsonNode) =
      case use
      of "launch-slow": ctx.spawnApp("/bin/sh", @["-c", script], 20, 3)
      of "launch-drifting":
        ctx.spawnApp("/bin/sh", @["-c", "stty raw -echo; exec " & quoteShell(getAppFilename()) &
                                  " --drift"], 20, 3)
      else: raise newException(ValueError, "no stage '" & use & "'")
      ctx.sess.waitForText("ready", initDuration(seconds = 10)),
    surface: proc (ctx: TermContext): Tree =
      result.root = node("screen", 0, 0, 20, 3, %*{"text": ctx.lines[0].strip}),
    condition: proc (ctx: TermContext; name: string): Option[bool] = none(bool),
    resolveChord: proc (ctx: TermContext; op: string): Option[string] = none(string),
    anchor: nil)

when isMainModule:
  if paramCount() >= 1 and paramStr(1) == "--drift":
    drift()
    quit 0
  var builtins = initTable[string, BackendFactory]()
  builtins["termassert"] = proc (): Backend = newTermAssertBackend(slowBinding())
  dvsMain(builtins)
