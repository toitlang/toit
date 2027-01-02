// Copyright (C) 2019 Toitware ApS.
//
// This library is free software; you can redistribute it and/or
// modify it under the terms of the GNU Lesser General Public
// License as published by the Free Software Foundation; version
// 2.1 only.
//
// This library is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
// Lesser General Public License for more details.
//
// The license can be found in the file `LICENSE` in the top level
// directory of this repository.

import host.pipe
import host.file
import io
import monitor

import .protocol.completion
import .protocol.document
import .protocol.diagnostic
import .protocol.inlay-hint
import .file-server
import .summary show SummaryReader
import .uri-path-translator as translator
import .utils
import .verbose
import .multiplex

class HoverDefinition:
  path /string
  start /int
  end /int
  text /string?
  constructor --.path --.start --.end --.text=null:

/**
A call that surrounds a position in a document.
*/
class EnclosingCall:
  static ARGUMENT-POSITIONAL ::= "positional"
  static ARGUMENT-BLOCK ::= "block"
  static ARGUMENT-NAMED ::= "named"

  /** The line (0-based) of the name of the function that is called. */
  target-line / int
  /** The column (0-based) of the name of the function that is called. */
  target-column / int
  /**
  The kind of the argument at the position.
  One of $ARGUMENT-POSITIONAL, $ARGUMENT-BLOCK, or $ARGUMENT-NAMED.
  */
  argument-kind / string
  /**
  The index of the argument among the arguments of the same kind.
  Not used for named arguments.
  */
  argument-index / int
  /**
  The name of the argument, if it is a named argument.
  The name might be incomplete, as the user could still be typing it.
  */
  argument-name / string
  /**
  The number of positional arguments of the call, including the ones after
    the position.
  */
  positional-count / int
  /**
  The number of block arguments of the call, including the ones after
    the position.
  */
  block-count / int
  /**
  The names of the named arguments of the call. If the active argument is a
    named one, then it is not included.
  */
  written-names / List

  constructor
      --.target-line
      --.target-column
      --.argument-kind
      --.argument-index
      --.argument-name
      --.positional-count=0
      --.block-count=0
      --.written-names=[]:

class AnalysisResult:
  diagnostics / Map/*<uri/string, Diagnostics>*/ ::= ?
  diagnostics-without-position / List/*<string>*/ ::= ?
  summaries / Map?/*<uri/string, Module>*/ ::= ?

  constructor .diagnostics .diagnostics-without-position .summaries:

class Compiler:
  compiler-path_       /string             ::= ?
  on-crash_            /Lambda?     ::= ?
  on-error_            /Lambda?     ::= ?
  timeout-ms_          /int         ::= ?
  protocol             /FileServerProtocol ::= ?

  constructor
      .compiler-path_
      .timeout-ms_
      --.protocol
      --on-error/Lambda?=null
      --on-crash/Lambda?=null:
    on-crash_ = on-crash
    on-error_ = on-error

  /**
  Builds the flags that are passed to the compiler.
  */
  build-run-flags --project-uri/string? -> List:
    project-path-compiler := translator.to-path project-uri --to-compiler
    args := [
      "--lsp",
      "--project-root", project-path-compiler,
    ]
    verbose: "run-flags: $args"
    return args

  /**
  Starts the compiler and calls the given [write_callback]/[read_callback] with the opened pipes.

  Returns whether the call was successful.
  If there was a crash, invokes the stored `on_crash` handler, and returns false.
  */
  run --project-uri/string? --ignore-crashes/bool=false --compiler-input/string [read-callback] -> bool:
    flags := build-run-flags --project-uri=project-uri

    process := pipe.fork
        --use-path
        --create-stdin
        --create-stdout
        compiler-path_
        [compiler-path_] + flags
    cpp-to   := process.stdin
    cpp-from := process.stdout

    has-terminated := false
    was-killed-because-of-timeout := false

    multiplex := MultiplexConnection cpp-from
    multiplex.start-dispatch
    to-parser := multiplex.compiler-to-parser
    file-server := PipeFileServer protocol cpp-to.out multiplex.compiler-to-fs
    file-server-line := file-server.run

    timeout-task := null
    if timeout-ms_ > 0:
      timeout-task = task:: catch --trace:
        try:
          sleep --ms=timeout-ms_
          if not has-terminated:
            // Don't log the broken-pipe errors the file server sees when the
            // compiler goes away.
            file-server.mark-shutting-down
            // On Windows, terminating a process that has already exited on its
            // own fails. Nothing to do in that case.
            if (catch: process.kill --hard) == null:
              was-killed-because-of-timeout = true
        finally:
          timeout-task = null

    did-crash := false
    try:
      writer := io.Writer.adapt cpp-to
      writer.write "$file-server-line\n"
      writer.write compiler-input

      reader := io.Reader.adapt to-parser
      read-callback.call reader
    finally:
      is-canceled := Task.current.is-canceled
      if timeout-task: timeout-task.cancel
      // The cleanup below blocks (most notably in 'process.wait'). If we are
      // unwinding because of a cancelation, those blocking operations would
      // throw immediately, leaving the compiler process running and unreaped.
      critical-do:
        if is-canceled:
          // The request was canceled. Kill the compiler instead of letting it
          // run to completion: closing its pipes while it is still talking to
          // us would just make it complain on stderr.
          // Nothing has reaped the process yet ('process.wait' below is the
          // only place that does), so the pid is still valid. On Windows,
          // terminating a process that has already exited on its own fails,
          // which is fine.
          file-server.mark-shutting-down
          catch: process.kill --hard

        file-server.close
        to-parser.close
        multiplex.close

        exit-value := process.wait
        verbose: "Compiler terminated with exit_signal: $(pipe.exit-signal exit-value)"
        has-terminated = true
        // A canceled run killed the compiler on purpose. Don't report that as a crash.
        if not ignore-crashes and not is-canceled:
          exit-signal := pipe.exit-signal exit-value
          if exit-signal:
            // Assume that any exit-signal was because of a crash of the compiler.
            if on-crash_:
              reason := (pipe.signal-to-string exit-signal)
              if was-killed-because-of-timeout: reason += "\nKilled after timeout"
              on-crash_.call flags compiler-input reason file-server.protocol
            did-crash = true
    return not did-crash

  analyze --project-uri/string? uris/List -> AnalysisResult?:
    // Work around small stack size.
    // TODO(1268): remove work-around
    latch := monitor.Latch
    run-analysis := :: catch --trace:
      paths := uris.map: | uri |
        path := translator.to-path uri --to-compiler
        // There are multiple ways to encode URIs. Check that the uri is already
        // canonicalized.
        assert: uri == (translator.to-uri path --from-compiler)
        path
      result := null

      verbose: "Calling compiler analysis with $paths"
      compiler-input := "ANALYZE\n$(paths.size)\n$(paths.join "\n")\n"
      completed-successfully := run --project-uri=project-uri --compiler-input=compiler-input:
        |reader /io.Reader|

        summary := null

        diagnostics-per-uri := Map
        diagnostics-without-position := []

        in-group := false
        group-uri := null
        group-diagnostic := null
        related-information := null
        while true:
          line := reader.read-line
          if line == null: break
          if line == "": continue  // Empty lines are allowed.
          if line == "SUMMARY":
            assert: summary == null
            summary = read-summary reader
          else if line == "START GROUP":
            assert: not in-group
            assert: group-diagnostic == null
            assert: related-information == null
            in-group = true
          else if line == "END GROUP":
            group-diagnostic.related-information = related-information
            (diagnostics-per-uri.get group-uri --init=(: [])).add group-diagnostic
            in-group = false
            group-uri = null
            group-diagnostic = null
            related-information = null
          else if line == "WITH POSITION" or line == "NO POSITION":
            with-position := line == "WITH POSITION"
            severity := reader.read-line
            error-path := null
            error-uri := null
            range := null
            if with-position:
              error-path = reader.read-line
              error-uri = translator.to-uri error-path --from-compiler
              range = read-range reader
            msg-lines := []
            while true:
              line = reader.read-line
              if line == "*******************": break
              msg-lines.add line
            msg := msg-lines.join "\n"

            diagnostic-severity := ?
            if severity == "error":
              diagnostic-severity = DiagnosticSeverity.error
            else if severity == "warning":
              diagnostic-severity = DiagnosticSeverity.warning
            else:
              assert: severity == "information"
              diagnostic-severity = DiagnosticSeverity.information
            if not with-position:
              verbose: "Diagnostic without position: $msg"
              diagnostics-without-position.add msg
            else if not in-group:
              verbose: "Diagnostic for $error-uri: $msg"
              (diagnostics-per-uri.get error-uri --init=(: [])).add
                  Diagnostic
                    --range=    range
                    --message=  msg
                    --severity= diagnostic-severity
            else:
              if group-uri == null:
                verbose: "Starting group diagnostic for $error-uri: $msg"
                group-uri = error-uri
                group-diagnostic = Diagnostic
                    --range=    range
                    --message=  msg
                    --severity= diagnostic-severity
                related-information = []
              else:
                related-information.add
                    DiagnosticRelatedInformation
                        --location= Location
                            --uri=   error-uri
                            --range= range
                        --message=msg
          else:
            // Just ignore the message for now.
            if on-error_: on-error_.call "LSP Server: unexpected line from compiler: $line"
          result = AnalysisResult diagnostics-per-uri diagnostics-without-position summary
      latch.set (completed-successfully ? result : null)
    analysis-task := task::
      try:
        run-analysis.call
      finally:
        // If the compiler can't be started, or its output is incomplete, then the
        // analysis throws. Without a value the caller would wait forever.
        if not latch.has-value: critical-do: latch.set null
    try:
      return latch.get
    finally:
      // If we are unwinding (typically because the request was canceled), the
      // task that actually runs the compiler must be stopped as well.
      if not latch.has-value: analysis-task.cancel

  /**
  Gets all the completion from the compiler and calls the given $block
    with a prefix, a prefix-range, a list of completions, and a list of
    paths.
  If not completions are found, the block is called with the empty string and
    and empty list.

  Completions that refer to a declaration have a $CompletionItemData with
    the given $response-id. The path-index of the data is an index into the
    list of paths (in the format of the compiler).
  */
  complete -> none
      --project-uri/string?
      --response-id/int
      uri/string
      line-number/int
      column-number/int
      [block]:
    path := translator.to-path uri --to-compiler
    // We don't care if the compiler crashed.
    // Just send whatever completions we get.
    run --project-uri=project-uri
        --compiler-input="COMPLETE\n$path\n$line-number\n$column-number\n":
      |reader /io.Reader|
      prefix := reader.read-line
      if not prefix:
        block.call "" null [] []
        return
      edit-range := read-range reader

      suggestions := []
      // The files of the declarations. Many completions refer to the same file.
      paths := []
      path-indexes := {:}
      while true:
        line := reader.read-line
        if line == null: break
        kind-line := reader.read-line
        definition-path := reader.read-line
        definition-start-line := reader.read-line
        definition-end-line := reader.read-line
        // The compiler might have crashed in the middle of a completion.
        if not definition-end-line: break
        // The output can also be cut in the middle of a line. Keep the
        // completions that are complete.
        kind := int.parse kind-line --if-error=: break
        definition-start := int.parse definition-start-line --if-error=: break
        definition-end := int.parse definition-end-line --if-error=: break
        item := CompletionItem --label=line --kind=kind
        if definition-path != "" and definition-start >= 0 and definition-end >= 0:
          // Remember where the declaration is, so that the signature and the
          // documentation can be provided when the client asks for them.
          path-index := path-indexes.get definition-path --init=:
            paths.add definition-path
            paths.size - 1
          item.data = CompletionItemData
              --response-id=response-id
              --path-index=path-index
              --start=definition-start
              --end=definition-end
        suggestions.add item

      block.call prefix edit-range suggestions paths
      return
    unreachable

  goto-definition --project-uri/string? uri/string line-number/int column-number/int -> List/*<Location>*/:
    path := translator.to-path uri --to-compiler
    // We don't care if the compiler crashed.
    // Just send the definitions we got.
    run --project-uri=project-uri
        --compiler-input="GOTO DEFINITION\n$path\n$line-number\n$column-number\n":
      |reader /io.Reader|
      definitions := []

      while true:
        line := reader.read-line
        if line == null: break
        location := Location
          --uri= translator.to-uri line --from-compiler
          --range= read-range reader
        definitions.add location

      return definitions
    unreachable

  /** All references of the program were found. */
  static REFERENCES-DONE ::= 0
  /**
  The identifier can't be renamed in the program. For example, because it is
    declared in the SDK, or because it overrides a method of the SDK.
  */
  static REFERENCES-REFUSED ::= 1
  /** The compiler crashed or was killed. There might be more references. */
  static REFERENCES-INCOMPLETE ::= 2

  /**
  Finds all references for the identifier at the given cursor position.

  The $uri, $line-number, and $column-number specify the cursor position
  (where the LspSelection marker is injected).

  The optional $entry-uri specifies the compilation entry point. When the
  cursor file is a dependency imported by another file, the entry point
  must be set to the importing file so that the compilation includes both
  files and can find cross-file references. When null, the cursor file
  itself is used as the entry point.

  If $only-editable is true, then only references that the user can edit
    are returned. That is, there are no results if the identifier is declared
    in the SDK or in a (non-local) package, and references from such sources
    are skipped. This is the mode that must be used for renaming.

  Calls the $block with each reference (a $Location) and a boolean that is
    true if the reference is the name of a declaration: the one of the
    identifier itself, or of a declaration that overrides it.

  Returns $REFERENCES-DONE, $REFERENCES-REFUSED, or $REFERENCES-INCOMPLETE.
  */
  find-references -> int
      --project-uri/string?
      --entry-uri/string?=null
      --only-editable/bool
      uri/string
      line-number/int
      column-number/int
      [block]:
    path := translator.to-path uri --to-compiler
    entry-path := entry-uri != null
        ? (translator.to-path entry-uri --to-compiler)
        : path
    command := only-editable ? "REFERENCES" : "ALL REFERENCES"
    run --project-uri=project-uri
        --compiler-input="$command\n$path\n$line-number\n$column-number\n$entry-path\n":
      |reader /io.Reader|
      while true:
        kind := reader.read-line
        if kind == "done": return REFERENCES-DONE
        if kind == "refused": return REFERENCES-REFUSED
        if kind != "reference": return REFERENCES-INCOMPLETE
        // A reference consists of the path, the four coordinates of the
        // range, and the declaration marker.
        lines := []
        while lines.size < 6:
          line := reader.read-line
          if not line: return REFERENCES-INCOMPLETE
          lines.add line
        location := Location
          --uri= translator.to-uri lines[0] --from-compiler
          --range= Range
              Position (int.parse lines[1]) (int.parse lines[2])
              Position (int.parse lines[3]) (int.parse lines[4])
        block.call location (lines[5] == "1")
    unreachable

  prepare-rename --project-uri/string? uri/string line-number/int column-number/int -> Map?:
    path := translator.to-path uri --to-compiler
    // We don't care if the compiler crashed.
    // Just send the result we got.
    run --project-uri=project-uri
        --compiler-input="PREPARE RENAME\n$path\n$line-number\n$column-number\n$path\n":
      |reader /io.Reader|
      line := reader.read-line
      if not line: return null
      // The compiler emits the file path first, but prepareRename only
      // needs the range and placeholder. We still consume the path line
      // to advance the reader.
      range := read-range reader
      placeholder := reader.read-line
      if not placeholder: return null
      return {
        "range": range.map_,
        "placeholder": placeholder,
      }
    unreachable

  /**
  Requests selection ranges from the compiler for the given $positions.

  Each position is a map with "line" and "character" keys (0-based).

  Returns a list of results, one per position. Each result is a list of
    ranges sorted innermost-first, or null if no ranges were found.
  */
  selection-range --project-uri/string? uri/string positions/List -> List:
    path := translator.to-path uri --to-compiler
    position-lines := positions.map: | pos/Map |
      "$pos["line"]\n$pos["character"]"
    input := "SELECTION RANGE\n$path\n$positions.size\n$(position-lines.join "\n")\n"
    run --project-uri=project-uri --compiler-input=input: | reader/io.Reader |
      results := []
      positions.size.repeat:
        count-line := reader.read-line
        if not count-line:
          results.add null
          return results
        count := int.parse count-line
        ranges := []
        count.repeat:
          ranges.add (read-range reader)
        results.add (ranges.is-empty ? null : ranges)
      return results
    unreachable

  /**
  Finds the call that surrounds the given position.

  Returns null if the position isn't in the arguments of a call.

  The compiler finds the call by just parsing the document. The returned
    information contains the position of the function that is called, which
    can then be resolved with $hover.
  */
  enclosing-call --project-uri/string? uri/string line-number/int column-number/int -> EnclosingCall?:
    path := translator.to-path uri --to-compiler
    run --project-uri=project-uri
        --compiler-input="SIGNATURE HELP\n$path\n$line-number\n$column-number\n":
      | reader/io.Reader |
      target-line := reader.read-line
      if not target-line: return null
      target-column := reader.read-line
      argument-kind := reader.read-line
      argument-index := reader.read-line
      argument-name := reader.read-line
      if not target-column or not argument-kind or not argument-index or argument-name == null:
        return null
      // The arguments that are already written follow. A call without that
      // information is treated like one without arguments, which fits every
      // overload.
      positional-count := 0
      block-count := 0
      written-names := []
      positional-line := reader.read-line
      block-line := reader.read-line
      names-line := reader.read-line
      if positional-line and block-line and names-line:
        positional-count = int.parse positional-line
        block-count = int.parse block-line
        (int.parse names-line).repeat:
          name := reader.read-line
          if name: written-names.add name
      return EnclosingCall
          --target-line=int.parse target-line
          --target-column=int.parse target-column
          --argument-kind=argument-kind
          --argument-index=int.parse argument-index
          --argument-name=argument-name
          --positional-count=positional-count
          --block-count=block-count
          --written-names=written-names
    return null

  /**
  Finds the definition of the element at the given position.

  If $is-call-target is true, then the position is the one of a function
    for which signature help is requested (see $enclosing-call). Such a call
    is typically incomplete. If it is a call of an instance method, then the
    compiler doesn't try to resolve it and returns the first method with
    that name instead: the one of the class of the receiver, or of its
    closest superclass that has one.
  */
  hover -> HoverDefinition?
      --project-uri/string?
      --is-call-target/bool=false
      uri/string
      line-number/int
      column-number/int:
    path := translator.to-path uri --to-compiler

    input := """
      $(is-call-target ? "HOVER CALL TARGET" : "HOVER")
      $path
      $line-number
      $column-number
      """
    result/HoverDefinition? := null

    run --project-uri=project-uri --compiler-input=input: | reader/io.Reader |
      line := reader.read-line
      if not line: continue.run

      kind := int.parse line
      // The hover protocol encodes the response kind as:
      //   -1: toitdoc reference (path, start, end follow as separate lines)
      //   >0: string content (kind = byte length of the payload)
      if kind == -1:
        ref-path := reader.read-line
        start := int.parse reader.read-line
        end := int.parse reader.read-line
        result = HoverDefinition --path=ref-path --start=start --end=end
      else if kind > 0:
        payload := reader.read-string kind
        lines := payload.split "\n"
        if lines.size < 3: continue.run

        start := int.parse lines[1]
        end   := int.parse lines[2]

        // Extract text only if it exists and isn't just an empty string.
        text := null
        if lines.size > 3 and lines[3] != "":
          text = (lines[3..].join "\n").trim

        result = HoverDefinition
            --path=lines[0]
            --start=start
            --end=end
            --text=text
    return result

  parse --project-uri/string? --paths/List/*<string>*/ -> bool:
    // Parse all files and fill the fileserver.
    return run
        --project-uri=project-uri
        --compiler-input="PARSE\n$paths.size\n$(paths.join "\n")\n":
      |reader /io.Reader|
      while true:
        // Just drain the reader.
        data := reader.read
        if not data: break

  snapshot-bundle --project-uri/string? uri/string -> ByteArray?:
    path := translator.to-path uri --to-compiler
    run --project-uri=project-uri
        --compiler-input="SNAPSHOT BUNDLE\n$path\n":
      |reader /io.Reader|
      status := reader.read-line
      if status != "OK": return null
      bundle-size := int.parse reader.read-line
      buffer := io.Buffer
      buffer.reserve bundle-size
      while data := reader.read:
        buffer.write data
      if buffer.size != bundle-size: return null
      return buffer.bytes
    unreachable

  static SEMANTIC-TOKEN-TYPES ::= [
    "namespace",
    "class",
    "interface",
    "parameter",
    "variable",
    "property",
    "method",
    "function",
  ]
  static SEMANTIC-TOKEN-MODIFIERS ::= [
    "definition",
    "readonly",
    "static",
    "abstract",
    "defaultLibrary",
  ]

  semantic-tokens --project-uri/string? uri/string -> List:
    path := translator.to-path uri --to-compiler
    run --project-uri=project-uri
        --compiler-input="SEMANTIC TOKENS\n$path\n":
      |reader /io.Reader|
      element-count := int.parse reader.read-line
      result := List element-count: int.parse reader.read-line
      return result
    unreachable

  /**
  Computes how the libraries with the given $target-uris can be imported
    from the library with the given $uri.

  Returns a list with one entry for each target. The entry is the import path
    (like `encoding.json`, `..foo.bar`, or `pkg-prefix.foo`), or null if the
    library can't be imported.
  */
  import-paths --project-uri/string? uri/string target-uris/List -> List:
    if target-uris.is-empty: return []
    path := translator.to-path uri --to-compiler
    target-paths := target-uris.map: translator.to-path it --to-compiler
    run --project-uri=project-uri
        --compiler-input="IMPORT PATHS\n$path\n$target-paths.size\n$(target-paths.join "\n")\n":
      |reader /io.Reader|
      result := List target-uris.size:
        line := reader.read-line
        (line and line != "") ? line : null
      return result
    return List target-uris.size: null

  /**
  Computes the inlay hints of the given $uri.

  Returns a list of $InlayHint objects, sorted by position.
  */
  inlay-hints --project-uri/string? uri/string -> List:
    path := translator.to-path uri --to-compiler
    run --project-uri=project-uri
        --compiler-input="INLAY HINTS\n$path\n":
      |reader /io.Reader|
      count-line := reader.read-line
      // The compiler doesn't emit anything if it couldn't find the document.
      if not count-line: return []
      result := List (int.parse count-line):
        line := int.parse reader.read-line
        column := int.parse reader.read-line
        kind := int.parse reader.read-line
        label := reader.read-line
        // A parameter name is followed by its argument. A type directly
        // follows the name of the variable ('x/int').
        position := Position line column
        // Accepting a type hint inserts the type into the source.
        text-edits := kind == InlayHintKind.type
            ? [TextEdit --range=(Range position position) --new-text=label]
            : null
        InlayHint
            --position=position
            --label=label
            --kind=kind
            --padding-right=(kind == InlayHintKind.parameter)
            --text-edits=text-edits
      return result
    return []

  static read-range reader/io.Reader -> Range:
    from-line-number := int.parse reader.read-line
    from-column-number := int.parse reader.read-line
    to-line-number := int.parse reader.read-line
    to-column-number := int.parse reader.read-line
    return Range
        Position from-line-number from-column-number
        Position to-line-number   to-column-number

  read-dependencies reader/io.Reader -> Map/*<string, Set<string>>*/:
    entry-count := int.parse reader.read-line
    result := {:}
    entry-count.repeat:
      source-uri := translator.to-uri reader.read-line --from-compiler
      direct-deps-count := int.parse reader.read-line
      direct-deps := {}
      direct-deps-count.repeat:
        direct-deps.add (translator.to-uri reader.read-line --from-compiler)
      result[source-uri] = direct-deps

    return result

  read-summary reader/io.Reader -> Map/*<path, Module>*/:
    return (SummaryReader reader).read-summary
