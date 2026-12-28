// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by the LGPL-2.1 license in LICENSE.

import host.directory
import host.file
import host.os
import host.pipe
import net
import net.tcp
import system

/** Quotes an absolute file name as one OpenOCD Tcl argument. */
tcl-path path/string -> string:
  if system.platform == system.PLATFORM-WINDOWS:
    path = path.replace --all "\\" "/"
  if path.contains "{" or path.contains "}" or path.contains "\\" or
      path.contains "\n" or path.contains "\r":
    throw "Path contains unsupported Tcl characters: $path"
  return "{$path}"

/** Abstracts one request/response channel for deployment and fixture tests. */
interface Debugger:
  call command/string -> string
  healthy -> bool

/** Exchanges complete Tcl commands with a local OpenOCD process. */
class TclDebugger implements Debugger:
  socket_/tcp.Socket
  healthy_/bool := true
  reply_/ByteArray := #[]

  constructor .socket_:

  constructor.connect port/int:
    socket_ = with-timeout --ms=2000:
      (net.open).tcp-connect "127.0.0.1" port

  healthy -> bool: return healthy_

  close -> none:
    if not healthy_: return
    healthy_ = false
    socket_.close

  call command/string -> string:
    if not healthy_: throw "OpenOCD connection is unusable after a transport failure"
    result := ""
    succeeded := false
    try:
      with-timeout --ms=60_000:
        prefix := "if {[catch {$command} result]} {format \"ERROR %s\" \$result} else {set result}"
        socket_.out.write "$prefix\x1a"
        while true:
          at := reply_.index-of 0x1a
          if at >= 0:
            result = reply_[..at].to-string.trim
            reply_ = reply_[at + 1..]
            break
          if reply_.size > 1 << 20: throw "OpenOCD response is too large"
          bytes := socket_.in.read
          if not bytes: throw "OpenOCD disconnected"
          reply_ += bytes
      succeeded = true
    finally:
      if not succeeded: close
    if result.starts-with "ERROR ": throw result
    return result

  shutdown -> none:
    if not healthy_: return
    with-timeout --ms=1000: socket_.out.write "shutdown\x1a"

/** Locates the OpenOCD installation and starts debugger processes. */
class OpenOcd:
  executable_/string
  config_/string
  scripts_/string?

  constructor --executable/string?=null --config/string?=null --scripts/string?=null:
    sdk-share := sdk-path_ "share/openocd"
    exe := system.platform == system.PLATFORM-WINDOWS ? "openocd.exe" : "openocd"
    bundled := sdk-path_ "bin/$exe"
    development := ".cache/nrf5340/openocd/src/$exe"
    executable_ = executable or (os.env.get "OPENOCD_PATH") or
        (bundled and (file.is-file bundled) ? bundled : null) or
        ((file.is-file development) ? (directory.realpath development) : null) or exe
    bundled-config := sdk-share and "$sdk-share/nrf5340.cfg"
    bundled-scripts := sdk-share and "$sdk-share/scripts"
    config_ = config or (os.env.get "OPENOCD_CONFIG") or
        (bundled-config and (file.is-file bundled-config) ? bundled-config : null) or
        "toolchains/nrf5340/openocd.cfg"
    scripts_ = scripts or (os.env.get "OPENOCD_SCRIPTS") or
        (bundled-scripts and (file.is-directory bundled-scripts) ? bundled-scripts : null) or
        ((file.is-directory ".cache/nrf5340/openocd/tcl") ? ".cache/nrf5340/openocd/tcl" : null)

  batch-command commands/List --variables/List=[] -> List:
    return (arguments_ (variables + ["set TOIT_TCL_PORT disabled"])) + ["-c", commands.join "; "]

  run-batch commands/List log-path/string --variables/List=[] --timeout-ms/int=120_000 -> none:
    command := batch-command commands --variables=variables
    with-process_ command log-path: |process/pipe.Process|
      with-timeout --ms=timeout-ms: process.wait
      if process.exit-code != 0: throw "OpenOCD failed; see $log-path"

  with-debugger log-path/string --variables/List=[] [block]:
    // Let OpenOCD choose the port. A port that was free when this program chose it
    // could be in use by the time OpenOCD has started.
    command := arguments_ (variables + ["set TOIT_TCL_PORT 0"])
    return with-process_ command log-path: |process/pipe.Process|
      debug/TclDebugger? := null
      try:
        failure := catch:
          with-timeout --ms=10_000:
            debug = TclDebugger.connect (wait-for-tcl-port_ process log-path)
        if failure: throw "OpenOCD Tcl connection failed; see $log-path ($failure)"
        return block.call debug
      finally:
        if debug:
          critical-do --no-respect-deadline:
            catch: debug.shutdown
            catch: debug.close

  /** Waits until OpenOCD has written the port of its Tcl server to the log. */
  static wait-for-tcl-port_ process/pipe.Process log-path/string -> int:
    while true:
      log := (file.read-contents log-path).to-string-non-throwing
      if port := parse-tcl-port_ log: return port
      stopped := not catch --unwind=(: it != DEADLINE-EXCEEDED-ERROR):
        with-timeout --ms=10: process.wait
      if stopped:
        if code := process.exit-code:
          throw "OpenOCD stopped with exit code $code"
        signal := process.exit-signal
        throw "OpenOCD stopped with signal $(pipe.signal-to-string signal)"
      // Also stops the loop when the deadline of the caller has expired. The
      // 'catch' above ignores that exception.
      sleep --ms=50

  /** Parses the Tcl server port from an OpenOCD log, or returns null if absent. */
  static parse-tcl-port_ log/string -> int?:
    prefix := "Listening on port "
    suffix := " for tcl connections"
    log.split "\n": | line/string |
      trimmed := line.trim
      end := trimmed.index-of suffix
      if end < 0: continue.split
      start := trimmed.index-of --last prefix 0 end
      if start < 0: continue.split
      port := int.parse trimmed[start + prefix.size..end] --if-error=: null
      if port and 1 <= port <= 65535: return port
    return null

  with-process_ command/List log-path/string [block]:
    log := file.Stream.for-write log-path
    try:
      process := pipe.fork executable_ command --create-stdout --create-stderr
      stdout-done := false
      stderr-done := false
      stdout-task := task::
        try:
          catch:
            while bytes := process.stdout.in.read: log.out.write bytes
        finally:
          stdout-done = true
      stderr-task := task::
        try:
          catch:
            while bytes := process.stderr.in.read: log.out.write bytes
        finally:
          stderr-done = true
      try:
        return block.call process
      finally:
        critical-do --no-respect-deadline:
          try:
            stop-process_ process
            catch:
              with-timeout --ms=1000:
                while not (stdout-done and stderr-done): sleep --ms=10
          finally:
            stdout-task.cancel
            stderr-task.cancel
            process.stdout.close
            process.stderr.close
    finally:
      log.close

  arguments_ variables/List -> List:
    if not file.is-file config_:
      throw "Cannot find the OpenOCD board configuration '$config_'; use --openocd-config"
    result := [executable_]
    if scripts := scripts_: result.add-all ["-s", scripts]
    variables.do: result.add-all ["-c", it]
    result.add-all ["-f", config_]
    return result

  static sdk-path_ suffix/string -> string?:
    program := system.program-path
    if not program or program.ends-with ".toit": return null
    parts := (program.replace --all "\\" "/").split "/"
    if parts.size < 2: return null
    return "$(parts[..parts.size - 1].join "/")/../lib/toit/$suffix"

  static stop-process_ process/pipe.Process -> none:
    error := catch:
      with-timeout --ms=3000: process.wait
    if not error: return
    catch: process.kill
    error = catch:
      with-timeout --ms=3000: process.wait
    if not error: return
    catch: process.kill --hard
    process.wait
