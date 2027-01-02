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

import .rpc show RpcConnection
import .uri-path-translator as translator

import .utils show FakePipe
import .server show LspServer
import .file-server show sdk-path-from-compiler

import fs
import host.file
import host.pipe
import io
import monitor

with-lsp-client [block]
    --toit/string
    --lsp-server/string?  // Can be null if not spawning.
    --compiler-exe/string = toit
    --toitlsp-exe/string?=null
    --supports-config=true
    --needs-server-args=(not supports-config)
    --spawn-process=false:
  with-lsp-client block
      --toit=toit
      --lsp-server=lsp-server
      --compiler-exe=compiler-exe
      --supports-config=supports-config
      --needs-server-args=needs-server-args
      --spawn-process=spawn-process
      --pre-initialize=(:null)

with-lsp-client [block]
    --toit/string
    --lsp-server/string?  // Can be null if not spawning.
    --compiler-exe/string = toit
    --supports-config=true
    --needs-server-args=(not supports-config)
    --spawn-process=true
    [--pre-initialize]:
  // Clean the given paths, so we use native path separators.
  // This increases test-coverage on Windows.
  toit = fs.clean toit
  compiler-exe = fs.clean compiler-exe
  if lsp-server: lsp-server = fs.clean lsp-server
  server-args := [lsp-server]
  if needs-server-args: server-args.add compiler-exe

  client := LspClient.start
      toit
      server-args
      --supports-config=supports-config
      --compiler-exe=compiler-exe
      --spawn-process=spawn-process
  client.initialize pre-initialize

  try:
    block.call client
  finally:
    client.send-shutdown
    if spawn-process: client.send-exit

class LspClient:
  connection_      /RpcConnection ::= ?
  toitc            /string        ::= ?
  supports-config_ /bool          ::= false

  handlers_ /Map ::= {:}

  version-map_ /Map ::= {:}

  diagnostics_ /Map ::= {:}

  idle-semaphore_ /monitor.Semaphore? := null

  // By default always wait for idle after sending something to the server.
  always-wait-for-idle /bool := true

  configuration := ?

  // Will be set as result of calling initialize.
  initialize-result /Map? := null

  /**
  The language server.
  Only set, when the client was configured with `--no-spawn-process`.
  */
  server/LspServer? ::= ?

  /**
  The language server process.
  Only set, when the client was configured without `--spawn-process`.
  */
  server-process/pipe.Process? ::= ?

  constructor.internal_ .connection_ .toitc .supports-config_ --.server --.server-process=null:
    configuration =  {
      "toitPath": toitc,
      "shouldWriteReproOnCrash": true,
      "timeoutMs": 10_000,  // Increase the timeout to avoid flaky tests.
    }

  static start-server_ cmd args compiler-exe --spawn-process/bool -> List:
    print "starting the server $cmd with $args"
    if spawn-process:
      process := pipe.fork
          --use-path
          --create-stdin
          --create-stdout
          cmd
          [cmd] + args
      server-to   := process.stdin.out
      server-from := process.stdout.in
      return [server-to, server-from, null, process]
    else:
      server-from := FakePipe
      server-to   := FakePipe
      server-rpc-connection := RpcConnection server-to.in server-from.out
      server := LspServer server-rpc-connection compiler-exe
      task::
        server.run
      return [server-to.out, server-from.in, server, null]


  static start -> LspClient
      toit/string
      server-args/List
      --supports-config/bool
      --compiler-exe=toit
      --spawn-process:
    start-result := start-server_ toit server-args compiler-exe
        --spawn-process=spawn-process
    server-to   := start-result[0]
    server-from := start-result[1]
    server := start-result[2]
    reader := io.Reader.adapt server-from
    writer := io.Writer.adapt server-to
    rpc-connection := RpcConnection reader writer
    client := LspClient.internal_ rpc-connection compiler-exe supports-config --server=server --server-process=start-result[3]
    client.run_
    return client

  to-uri path/string -> string: return translator.to-uri path
  to-path uri/string -> string: return translator.to-path uri

  run_:
    task::
      while true:
        parsed := connection_.read
        if parsed == null: break
        task::
          method := parsed["method"]
          params := parsed.get "params"
          response := handle_ method params
          is-request := parsed.contains "id"
          if is-request:
            id := parsed["id"]
            connection_.reply id response
      if server-process:
        exit-value := server-process.wait
        exit-signal := pipe.exit-signal exit-value
        exit-code := pipe.exit-code exit-value
        if exit-signal:
          throw "LSP server exited with signal $exit-signal"
        if exit-code != 0:
          throw "LSP server exited with exit code $exit-code"

  fetch-configuration_ params:
    items := params["items"]
    assert: items.size == 1
    if items[0]["section"] != "toitLanguageServer":
      return [null]
    return [configuration]

  initialize:
    initialize: null

  initialize [pre-initialize]:
    print "initializing the server"
    initialize-params :=  {
      "capabilities": {
        "workspace": {
          "configuration": supports-config_
        },
        "experimental": {
          "ubjsonRpc": true
        }
      }
    }
    pre-initialize.call this initialize-params
    initialize-result = connection_.request "initialize" initialize-params
    print "initialized"
    connection_.send "initialized" {:}

  /**
  Installs [callback] as handler for the given [method].

  If [callback] is `null` removes the existing handler.
  */
  install-handler method/string callback/Lambda? -> none:
    if callback:
      handlers_[method] = callback
    else:
      handlers_.remove method

  handle_ method/string params/Map? -> any:
    handlers_.get method --if-present=: return it.call params
    default-handlers := {
      "textDocument/publishDiagnostics": (:: handle-diagnostics_ params),
      "toit/idle": (:: handle-idle_ params),
      "workspace/configuration": (:: fetch-configuration_ params),
      "window/showMessage": (:: handle-show-message_ params),
    }
    default-handlers.get method --if-present=: return it.call params
    return null // Currently just return null.

  wait-for-idle -> none:
    // Currently we only support one waiter on idle.
    assert: idle-semaphore_ == null
    idle-semaphore_ = monitor.Semaphore
    connection_.send "toit/reportIdle" null
    idle-semaphore_.down

  handle-idle_ msg -> none:
    semaphore := idle-semaphore_
    idle-semaphore_ = null
    semaphore.up

  handle-show-message_ msg -> none:
    // Don't just ignore crash messages. Any user of the client that doesn't
    //   install a show-message handler that deals with crashes will get
    //   aborted. This makes tests less prone to accidentally succeed.
    message := msg["message"]
    print "received message: $message"
    if message.contains "crashed":
      exit 1

  diagnostics-for --path/string -> List?: return diagnostics-for --uri=(translator.to-uri path)
  diagnostics-for --uri/string -> List?:
    return diagnostics_.get uri

  clear-diagnostics:
    diagnostics_.clear

  handle-diagnostics_ params/Map? -> none:
    uri := params["uri"]
    diagnostics_[uri] = params["diagnostics"]

  send-cancel id/any -> none:
    connection_.send "\$/cancelRequest" { "id": id }

  send-did-open --path/string --text=null -> none:
    send-did-open_ --path=path --uri=(to-uri path) --text=text

  send-did-open --uri/string --text=null -> none:
    send-did-open_ --path=null --uri=uri --text=text

  send-did-open_ --path/string? --uri/string? --text=null -> none:
    version := version-map_.update uri --if-absent=(: 1): it + 1
    if text == null:
      assert: path != null
      text = (file.read-contents path).to-string
    connection_.send "textDocument/didOpen" {
      "textDocument": {
        "uri": uri,
        "languageId": "toit",
        "version": version,
        "text": text,
      }
    }
    if always-wait-for-idle: wait-for-idle

  send-analyze-many --paths/List -> none:
    uris := paths.map: to-uri it
    send-analyze-many --uris=uris

  send-analyze-many --uris/List -> none:
    connection_.send "toit/analyzeMany" { "uris": uris }
    if always-wait-for-idle: wait-for-idle

  send-did-close --path -> none:
    uri := to-uri path
    connection_.send "textDocument/didClose" {
      "textDocument": {
        "uri": uri,
      }
    }
    if always-wait-for-idle: wait-for-idle

  /**
  Notifies the server that the document at $path was saved.

  The $text is the saved content. Editors include it, if the server asks
    for it.
  */
  send-did-save --path --text/string?=null -> none:
    uri := to-uri path
    params := {
      "textDocument": {
        "uri": uri,
      }
    }
    if text: params["text"] = text
    connection_.send "textDocument/didSave" params
    if always-wait-for-idle: wait-for-idle

  send-did-change --path/string content -> none:
    send-did-change --uri=(to-uri path) content

  send-did-change --uri/string content -> none:
    version := version-map_.update uri --if-absent=(: 0): it + 1
    connection_.send "textDocument/didChange" {
      "textDocument": {
        "uri": uri,
        "version": version,
      },
      "contentChanges": [
        { "text": content },
      ]
    }
    if always-wait-for-idle: wait-for-idle

  /**
  Sends incremental changes for the document at the given $path.

  Each entry of $changes is a list with 5 entries: the start line, start
    character, end line, end character, and the new text for that range.
  */
  send-did-change-incremental --path/string changes/List -> none:
    send-did-change-raw --path=path
        changes.map: | change/List |
          {
            "range": {
              "start": { "line": change[0], "character": change[1] },
              "end": { "line": change[2], "character": change[3] },
            },
            "text": change[4],
          }

  /**
  Sends the given $content-changes for the document at the given $path.

  The $content-changes are sent as is. This makes it possible to mix full
    and ranged changes, and to send malformed changes.
  */
  send-did-change-raw --path/string content-changes/List -> none:
    uri := to-uri path
    version := version-map_.update uri --if-absent=(: 0): it + 1
    connection_.send "textDocument/didChange" {
      "textDocument": {
        "uri": uri,
        "version": version,
      },
      "contentChanges": content-changes,
    }
    if always-wait-for-idle: wait-for-idle

  send-completion-request --path/string line column -> any:
    return send-completion-request --uri=(to-uri path) line column

  send-completion-request --uri/string line column -> any:
    return send-completion-request --uri=uri line column --id-callback=: null

  send-completion-request --uri/string line column [--id-callback] -> any:
    result := connection_.request
        --id-callback=id-callback
        "textDocument/completion"
        {
          "context": {
            "trigger_kind": 1
          },
          "textDocument": {
            "uri": uri
          },
          "position": {
            "line": line,
            "character": column,
          }
        }
    if always-wait-for-idle: wait-for-idle
    return result


  send-goto-definition-request --path/string line column -> any:
    return send-goto-definition-request --uri=(to-uri path) line column

  send-goto-definition-request --uri/string line column -> any:
    result := connection_.request "textDocument/definition" {
      "textDocument": {
        "uri": uri
      },
      "position": {
        "line": line,
        "character": column,
      }
    }
    if always-wait-for-idle: wait-for-idle
    return result

  /**
  Requests the code actions for the given $diagnostics (as received from
    the server) of the document at the given $path.

  If $only is given, it is the list of action kinds the client is
    interested in.
  */
  send-code-action-request --path/string diagnostics/List --only/List?=null -> any:
    range := diagnostics.is-empty
        ? { "start": { "line": 0, "character": 0 }, "end": { "line": 0, "character": 0 } }
        : diagnostics.first["range"]
    context := { "diagnostics": diagnostics }
    // An empty list is sent as such.
    if only != null: context["only"] = only
    result := connection_.request "textDocument/codeAction" {
      "textDocument": {
        "uri": to-uri path
      },
      "range": range,
      "context": context,
    }
    if always-wait-for-idle: wait-for-idle
    return result

  send-type-definition-request --path/string line column -> any:
    return send-position-request_ "textDocument/typeDefinition" --uri=(to-uri path) line column

  send-implementation-request --path/string line column -> any:
    return send-position-request_ "textDocument/implementation" --uri=(to-uri path) line column

  send-position-request_ method/string --uri/string line column -> any:
    result := connection_.request method {
      "textDocument": {
        "uri": uri
      },
      "position": {
        "line": line,
        "character": column,
      }
    }
    if always-wait-for-idle: wait-for-idle
    return result

  send-rename-request --path/string line column new-name/string -> any:
    return send-rename-request --uri=(to-uri path) line column new-name

  send-rename-request --uri/string line column new-name/string -> any:
    result := connection_.request "textDocument/rename" {
      "textDocument": {
        "uri": uri,
      },
      "position": {
        "line": line,
        "character": column,
      },
      "newName": new-name,
    }
    if always-wait-for-idle: wait-for-idle
    return result

  send-references-request --path/string line column --include-declaration/bool -> any:
    return send-references-request --uri=(to-uri path) line column --include-declaration=include-declaration

  send-references-request --uri/string line column --include-declaration/bool -> any:
    result := connection_.request "textDocument/references" {
      "textDocument": {
        "uri": uri,
      },
      "position": {
        "line": line,
        "character": column,
      },
      "context": {
        "includeDeclaration": include-declaration,
      },
    }
    if always-wait-for-idle: wait-for-idle
    return result

  send-document-highlight-request --path/string line column -> any:
    return send-document-highlight-request --uri=(to-uri path) line column

  send-document-highlight-request --uri/string line column -> any:
    result := connection_.request "textDocument/documentHighlight" {
      "textDocument": {
        "uri": uri,
      },
      "position": {
        "line": line,
        "character": column,
      },
    }
    if always-wait-for-idle: wait-for-idle
    return result

  send-prepare-rename-request --path/string line column -> any:
    return send-prepare-rename-request --uri=(to-uri path) line column

  send-prepare-rename-request --uri/string line column -> any:
    result := connection_.request "textDocument/prepareRename" {
      "textDocument": {
        "uri": uri,
      },
      "position": {
        "line": line,
        "character": column,
      },
    }
    if always-wait-for-idle: wait-for-idle
    return result

  /** Resolves the given completion $item, as returned by a completion request. */
  send-completion-resolve-request item/Map -> any:
    result := connection_.request "completionItem/resolve" item
    if always-wait-for-idle: wait-for-idle
    return result

  send-signature-help-request --path/string line column -> any:
    return send-signature-help-request --uri=(to-uri path) line column

  send-signature-help-request --uri/string line column -> any:
    result := connection_.request "textDocument/signatureHelp" {
      "textDocument": {
        "uri": uri,
      },
      "position": {
        "line": line,
        "character": column,
      },
    }
    if always-wait-for-idle: wait-for-idle
    return result

  send-hover-request --path/string line column -> any:
    return send-hover-request --uri=(to-uri path) line column

  send-hover-request --uri/string line column -> any:
    result := connection_.request "textDocument/hover" {
      "textDocument": {
        "uri": uri
      },
      "position": {
        "line": line,
        "character": column,
      }
    }
    if always-wait-for-idle: wait-for-idle
    return result

  send-outline-request --path/string -> any: return send-outline-request --uri=(to-uri path)

  send-outline-request --uri/string -> any:
    result := connection_.request "textDocument/documentSymbol" {
      "textDocument": {
        "uri": uri
      }
    }
    if always-wait-for-idle: wait-for-idle
    return result

  /**
  Notifies the server that the configuration changed.

  The $settings are sent with the notification. Servers that fetch their
    configuration with a 'workspace/configuration' request ignore them.
  */
  send-did-change-configuration settings/Map? -> none:
    connection_.send "workspace/didChangeConfiguration" {
      "settings": settings,
    }
    if always-wait-for-idle: wait-for-idle

  send-workspace-symbol-request query/string -> any:
    result := connection_.request "workspace/symbol" {
      "query": query,
    }
    if always-wait-for-idle: wait-for-idle
    return result

  send-semantic-tokens-request --path/string -> any:
    return send-semantic-tokens-request --uri=(to-uri path)

  send-semantic-tokens-request --uri/string -> any:
    result := connection_.request "textDocument/semanticTokens/full" {
      "textDocument": {
        "uri": uri
      }
    }
    if always-wait-for-idle: wait-for-idle
    return result

  send-inlay-hint-request --path/string --range/Map?=null -> any:
    return send-inlay-hint-request --uri=(to-uri path) --range=range

  send-inlay-hint-request --uri/string --range/Map?=null -> any:
    params := {
      "textDocument": {
        "uri": uri
      },
    }
    if range: params["range"] = range
    result := connection_.request "textDocument/inlayHint" params
    if always-wait-for-idle: wait-for-idle
    return result

  send-selection-range-request --path/string positions/List -> any:
    return send-selection-range-request --uri=(to-uri path) positions

  send-selection-range-request --uri/string positions/List -> any:
    result := connection_.request "textDocument/selectionRange" {
      "textDocument": {
        "uri": uri,
      },
      "positions": positions,
    }
    if always-wait-for-idle: wait-for-idle
    return result

  send-reset-crash-rate-limit -> none:
    connection_.send "toit/resetCrashRateLimit" null

  send-request method/string arg/any -> any:
    return connection_.request method arg

  send-shutdown:
    connection_.request "shutdown" null

  send-exit:
    connection_.send "exit" null
