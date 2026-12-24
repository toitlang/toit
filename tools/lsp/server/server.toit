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

import core as core
import cli
import encoding.json as json
import encoding.base64 as base64
import host.file
import host.directory
import host.pipe
import io
import monitor

import .protocol.change
import .protocol.completion
import .protocol.configuration
import .protocol.experimental
import .protocol.diagnostic
import .protocol.document
import .protocol.document-symbol
import .protocol.initialization
import .protocol.message
import .protocol.server-capabilities
import .protocol.semantic-tokens
import .protocol.hover
import .protocol.inlay-hint
import .protocol.reference
import .protocol.signature-help
import .protocol-toit

import .compiler
import .compiler-scheduler
import .documents
import .file-server
import .repro
import .rpc
import .uri-path-translator as translator
import .utils
import .verbose
import .workspace-symbols show WorkspaceSymbolFinder
import .signature show SignatureRenderer
import .summary show Class Field Lines Method Module Parameter ToplevelRef Type
import .implementations show Implementation ImplementationFinder
import .code-actions show CodeActionProvider
import .protocol.code-action show CodeActionKind
import .toitdoc-markdown show ToitdocMarkdownVisitor
import .toitdoc-node show Contents

DEFAULT-SETTINGS /Map ::= {:}
/// The section of the client's configuration that contains the settings of this server.
SETTINGS-SECTION ::= "toitLanguageServer"
DEFAULT-TIMEOUT-MS ::= 10_000
DEFAULT-MAX-CONCURRENT-COMPILERS ::= 4
DEFAULT-ANALYSIS-DEBOUNCE-MS ::= 250
DEFAULT-REPRO-DIR ::= "/tmp/lsp_repros"
CRASH-REPORT-RATE-LIMIT-MS ::= 30_000

/**
The types of the settings this server knows.

Used to reject values of the wrong type, before they reach the typed getters
  of the $Settings.
*/
SETTINGS-TYPES ::= {
  "verbose": "bool",
  "reproDir": "string",
  "toitPath": "string",
  "sdkPath": "string",
  "timeoutMs": "int",
  "analysisDebounceMs": "int",
  "maxConcurrentCompilers": "int",
  "shouldWriteReproOnCrash": "bool",
  "reportPackageDiagnostics": "bool",
}

/// The settings that name an executable or a path the server works with.
PATH-SETTINGS ::= ["toitPath", "sdkPath", "reproDir"]

/**
Returns a copy of the given $settings without the values the server can't use.

A `null` value is the same as an absent one. A value of the wrong type is
  dropped, so that the server falls back to the default. In that case the
  $on-invalid block is called with the key, the value and the expected type.
Settings the server doesn't know are kept as they are.
*/
sanitize-settings settings/Map [on-invalid] -> Map:
  result := {:}
  settings.do: | key value |
    if value == null: continue.do
    type := SETTINGS-TYPES.get key
    if type == "int" and value is float and value.abs < 1e15 and value == value.to-int:
      // Some clients send all numbers as floating-point numbers.
      value = value.to-int
    is-valid := true
    if type == "bool": is-valid = value is bool
    else if type == "string": is-valid = value is string
    else if type == "int": is-valid = value is int
    if is-valid:
      result[key] = value
    else:
      on-invalid.call key value type
  return result

/**
The settings for this server.

This class is a monitor so that the $replace function blocks other method accesses
  until the replacement is done.
*/
monitor Settings:
  map_ /Map := DEFAULT-SETTINGS
  /// Whether the settings can be read.
  is-ready_ /bool := true

  get_ key [--if-absent]:
    // Requests that arrive before the first settings of the client must not
    // use the default values.
    await: is-ready_
    return map_.get key --if-absent=if-absent

  /**
  Blocks all reads of the settings until they are replaced or $mark-ready
    is called.
  */
  mark-pending -> none: is-ready_ = false

  mark-ready -> none: is-ready_ = true

  /** Whether the settings can be read without waiting for the client. */
  is-ready -> bool: return is-ready_

  /**
  Replaces the settings with the result of calling the given block $b.

  All other accesses to the settings are blocked while the block runs. It
    must thus not wait for the client.
  */
  replace [b] -> none:
    map_ = b.call map_

  replace new-map/Map -> none:
    map_ = new-map
    is-ready_ = true

  is-verbose -> bool:
    return (get_ "verbose" --if-absent=: false) == true

  repro-dir -> string:
    return get_ "reproDir" --if-absent=: DEFAULT-REPRO-DIR

  toit-compiler-path -> string:
    return get_ "toitPath" --if-absent=: "toit"

  sdk-path compiler-path/string -> string:
    return get_ "sdkPath" --if-absent=: sdk-path-from-compiler compiler-path

  timeout-ms -> int:
    return get_ "timeoutMs" --if-absent=: DEFAULT-TIMEOUT-MS

  analysis-debounce-ms -> int:
    return get_ "analysisDebounceMs" --if-absent=: DEFAULT-ANALYSIS-DEBOUNCE-MS

  /// A value <= 0 means that the number of compilers is not limited.
  max-concurrent-compilers -> int:
    return get_ "maxConcurrentCompilers" --if-absent=: DEFAULT-MAX-CONCURRENT-COMPILERS

  should-write-repro -> bool:
    return (get_ "shouldWriteReproOnCrash" --if-absent=: false) == true

  should-report-package-diagnostics -> bool:
    return (get_ "reportPackageDiagnostics" --if-absent=: false) == true

class LspServer:
  documents_     /Documents         ::= Documents
  connection_    /RpcConnection     ::= ?
  toit-path-override_  /string?     ::= ?
  /// The root uri of the workspace.
  /// Rarely needed, as the server generally works with absolute paths.
  root-uri_ /string? := null

  active-requests_ := 0
  on-idle-callbacks_ := []
  /// Signaled whenever the server may have become idle.
  idle-signal_ /monitor.Signal ::= monitor.Signal

  next-analysis-revision_ := 0

  client-supports-configuration_ := false
  /// Whether the client allows to register for configuration changes.
  client-supports-configuration-registration_ := false
  /// Whether verbose output was requested when the server was started.
  verbose-by-command-line_ /bool ::= is-verbose
  client-supports-completion-range_ := false
  // Whether the client accepts null as active parameter of a signature.
  client-supports-no-active-parameter_ := false

  /**
  The tables of the most recent completion responses, by response id.

  The data of a completion item refers to its table. See $CompletionItemData.
  */
  completion-tables_ /Map ::= {:}
  next-completion-response-id_ := 0

  /// The settings from the client (or, if not supported, default settings).
  settings_ /Settings := Settings
  /// The number of settings updates that were started.
  settings-generation_ := 0
  /// The generation of the update that provided the current settings.
  applied-settings-generation_ := 0
  /// The invalid settings the user was already told about. From key to value.
  reported-invalid-settings_ /Map ::= {:}

  /// Decides when compiler actions run. All compiler work goes through it.
  scheduler_ /CompilerScheduler

  last-crash-report-time_ := null

  /**
  A map from open request-ids to the task that handles the request.

  When a request is canceled, the corresponding task is canceled and the entry
    is removed from the map, so that we don't respond multiple times.
  */
  open-requests_ /Map := {:}

  constructor .connection_ .toit-path-override_:
    scheduler_ = CompilerScheduler
        --max-concurrent=DEFAULT-MAX-CONCURRENT-COMPILERS
        --debounce-ms=DEFAULT-ANALYSIS-DEBOUNCE-MS
    // We can't pass on-idle to CompilerScheduler constructor due to needing
    // "this" to be fully constructed before we can create a lambda.
    scheduler_.on-idle = :: idle-signal_.raise
    task --background:: catch --trace: run-idle-checker_

  run -> none:
    while true:
      request := connection_.read
      if not request: return
      id := request.get "id"
      handler-task := task:: catch --trace:
        handle-request-in-task_ request
      // Register the task for cancelation.
      if id: open-requests_[id] = handler-task

  handle-request-in-task_ request/Map -> none:
    work-started_
    id := request.get "id"
    try:
      method := request["method"]
      params := request.get "params"
      verbose: "Request for $method $id"
      response := handle_ method params
      verbose: "Request $method $id handled"
      if id and (open-requests_.contains id):
        // Only reply if we hadn't already replied with "Cancelled".
        open-requests_.remove id
        connection_.reply id response
    finally:
      // The handler task may be unwinding because the request was
      // canceled. Clean up under cancelation guard.
      critical-do:
        if id: open-requests_.remove id
        work-finished_

  work-started_ -> none:
    active-requests_++

  work-finished_ -> none:
    active-requests_--
    idle-signal_.raise

  is-idle_ -> bool:
    return active-requests_ == 0 and scheduler_.is-idle

  run-idle-checker_ -> none:
    while true:
      idle-signal_.wait: is-idle_ and not on-idle-callbacks_.is-empty
      callbacks := on-idle-callbacks_
      on-idle-callbacks_ = []
      callbacks.do: | callback |
        catch --trace: callback.call

  handle_ method/string params/Map? -> any:
    // TODO(florian): this should be a switch or something.
    handlers ::= {
        "initialize":              (:: initialize (InitializeParams it)),
        "initialized":             (:: initialized),
        "\$/cancelRequest":        (:: cancel     (CancelParams it)),
        "workspace/didChangeConfiguration": (:: did-change-configuration it),
        "textDocument/didOpen":    (:: did-open   (DidOpenTextDocumentParams   it)),
        "textDocument/didChange":  (:: did-change (DidChangeTextDocumentParams it)),
        "textDocument/didSave":    (:: did-save   (DidSaveTextDocumentParams   it)),
        "textDocument/didClose":   (:: did-close  (DidCloseTextDocumentParams  it)),
        "textDocument/completion": (:: completion (CompletionParams it )),
        "textDocument/definition": (:: goto-definition (TextDocumentPositionParams it)),
        "textDocument/typeDefinition": (:: type-definition (TextDocumentPositionParams it)),
        "textDocument/implementation": (:: implementation (TextDocumentPositionParams it)),
        "textDocument/rename":     (:: rename (RenameParams it)),
        "textDocument/prepareRename": (:: prepare-rename (TextDocumentPositionParams it)),
        "textDocument/references": (:: references (ReferenceParams it)),
        "textDocument/documentHighlight": (:: document-highlight (TextDocumentPositionParams it)),
        "textDocument/hover":      (:: hover      (TextDocumentPositionParams  it)),
        "completionItem/resolve":  (:: completion-resolve it),
        "textDocument/codeAction": (:: code-action it),
        "textDocument/signatureHelp": (:: signature-help (TextDocumentPositionParams it)),
        "textDocument/documentSymbol": (:: document-symbol (DocumentSymbolParams it)),
        "workspace/symbol":        (:: workspace-symbol (WorkspaceSymbolParams it)),
        "textDocument/semanticTokens/full": (:: semantic-tokens (SemanticTokensParams it)),
        "textDocument/selectionRange": (:: selection-range it),
        "textDocument/inlayHint":  (:: inlay-hint (InlayHintParams it)),
        "shutdown":                (:: shutdown),
        "exit":                    (:: exit),
        "toit/reportIdle":         (:: report-idle),
        "toit/resetCrashRateLimit": (:: reset-crash-rate-limit),
        "toit/settings":           (:: settings_.map_),
        "toit/analyzeMany":        (:: analyze-many it),
        "toit/archive":            (:: archive (ArchiveParams it)),
        "toit/snapshotBundle":     (:: snapshot-bundle (SnapshotBundleParams it))
    }
    handlers.get method --if-present=: return it.call params

    verbose: "Unknown/unimplemented method $method"
    return ResponseError
        --code=ErrorCodes.method-not-found
        --message="Unknown or unimplemented method $method"

  set-sdk-path sdk-path/string -> none:
    settings_.replace: | old/Map |
      new := old.copy
      new["sdkPath"] = sdk-path
      new

  set-toit toit-path/string -> none:
    settings_.replace: | old/Map |
      new := old.copy
      new["toitPath"] = toit-path
      new

  set-timeout-ms timeout-ms/int -> none:
    settings_.replace: | old/Map |
      new := old.copy
      new["timeoutMs"] = timeout-ms
      new

  /**
  Initializes the server with the client-information and responds with
    the server capabilities.
  */
  initialize params/InitializeParams -> InitializationResult:
    capabilities := params.capabilities
    client-supports-configuration_ = capabilities.workspace != null and capabilities.workspace.configuration
    // The settings are fetched when the client is initialized. Requests that
    // arrive before that must wait for them.
    if client-supports-configuration_: settings_.mark-pending
    client-supports-configuration-registration_ = capabilities.workspace != null
        and capabilities.workspace.did-change-configuration != null
        and capabilities.workspace.did-change-configuration.dynamic-registration == true
    client-supports-completion-range_ = capabilities.text-document and
        capabilities.text-document.completion and
        capabilities.text-document.completion.completion-list and
        capabilities.text-document.completion.completion-list.item-defaults and
        capabilities.text-document.completion.completion-list.item-defaults.contains "editRange"
    root-uri_ = params.root-uri
    client-supports-no-active-parameter_ = capabilities.text-document != null
        and capabilities.text-document.signature-help != null
        and capabilities.text-document.signature-help.signature-information != null
        and capabilities.text-document.signature-help.signature-information.no-active-parameter-support == true
    // Process experimental features, some implemented by us.
    if params.capabilities.experimental:
      if params.capabilities.experimental.ubjson-rpc: connection_.enable-ubjson

    server-capabilities := ServerCapabilities
        --completion-provider=CompletionOptions
            --resolve-provider
            --trigger-characters=[".", "-", "\$"]
        --definition-provider
        --code-action-provider=CodeActionOptions [CodeActionKind.quick-fix]
        --type-definition-provider
        --implementation-provider
        --hover-provider
        // Toit calls don't have parentheses: the arguments start after a
        // space. Once the signatures are shown, they must follow edits that
        // change the active argument or call without a space: the value of
        // a named argument, the parentheses of nested calls, the start of a
        // block, and continuation lines. These characters are too common
        // (assignments, declarations, ...) to open the signature help on
        // their own, as every request runs the compiler.
        --signature-help-provider=SignatureHelpOptions [" "]
            --retrigger-characters=["=", "(", ")", ":", "\n"]
        --references-provider
        --document-highlight-provider
        --document-symbol-provider
        --workspace-symbol-provider
        --text-document-sync= TextDocumentSyncOptions
            --open-close
            --change=TextDocumentSyncKind.incremental
            --save=SaveOptions --include-text
        --semantic-tokens-provider=SemanticTokensOptions
            --legend=SemanticTokensLegend
                --token-types=Compiler.SEMANTIC-TOKEN-TYPES
                --token-modifiers=Compiler.SEMANTIC-TOKEN-MODIFIERS
            --no-range
            --full  // Or should it be '{ "delta": false }' ?
        --experimental=Experimental --ubjson-rpc
        --rename-provider=RenameOptions true
        --selection-range-provider
        --inlay-hint-provider

    return InitializationResult server-capabilities

  initialized -> none:
    // Register before fetching the settings. This way no change is lost, and
    // the client can still tell us about a fixed configuration if the first
    // one can't be used.
    if client-supports-configuration-registration_:
      // Ask the client to notify us when the settings change.
      connection_.request "client/registerCapability" {
        "registrations": [{
          "id": "toit-did-change-configuration",
          "method": "workspace/didChangeConfiguration",
          "registerOptions": {"section": SETTINGS-SECTION},
        }],
      }
    // Get the settings, in case the client supports configuration. (Otherwise they are already filled
    //   with default values).
    if client-supports-configuration_:
      try:
        update-settings_ --pushed=null
      finally:
        // Use the default values if the client didn't provide any settings.
        settings_.mark-ready

  /**
  Handles a change of the client's configuration.

  Clients that support the 'workspace/configuration' request are asked for
    the new settings. For other clients the settings must be part of the
    $params.
  */
  did-change-configuration params/Map? -> none:
    update-settings_ --pushed=(params and (params.get "settings"))

  /**
  Updates the settings.

  The $pushed value is the 'settings' entry of a configuration-change
    notification, if there was one.

  A configuration without a section for this server resets the settings to
    their defaults. If the configuration can't be determined (the client
    replied with an error, or the values are malformed), then the current
    settings are kept.
  */
  update-settings_ --pushed/any -> none:
    generation := ++settings-generation_
    pushed-section := pushed is Map ? (pushed.get SETTINGS-SECTION) : null
    new-settings/Map? := null
    if client-supports-configuration_:
      // The settings are not locked while we wait for the client. Otherwise a
      // slow client would block every request that needs a setting.
      new-settings = request-settings
      // Some clients announce the 'workspace/configuration' request, but then
      // don't answer it properly. Use the settings they sent, if there are any.
      if not new-settings and pushed-section is Map: new-settings = pushed-section
    else if pushed-section is Map:
      new-settings = pushed-section
    else if pushed is Map and pushed-section == null:
      // The client doesn't have any settings for this server (anymore).
      new-settings = {:}
    if not new-settings: return

    // The client might have answered a later request before this one.
    if generation < applied-settings-generation_: return
    applied-settings-generation_ = generation

    invalid := {:}
    new-settings = sanitize-settings new-settings: | key value type |
      invalid[key] = "$value"
      if (reported-invalid-settings_.get key) != "$value":
        send-show-message --type=2
            "Ignoring the setting '$SETTINGS-SECTION.$key': expected a value of type '$type', but got '$value'"
    // Only remember the settings that are still invalid, so that the user is
    // told again when they break a setting they had fixed.
    reported-invalid-settings_.clear
    invalid.do: | key value | reported-invalid-settings_[key] = value

    // Nothing can have used the old settings if these are the first ones.
    is-first := not settings_.is-ready
    old-settings/Map := settings_.map_
    settings_.replace new-settings
    // These settings decide which executable is run and where the server
    // reads and writes files. Make it visible when they change, as the
    // configuration can come from a workspace.
    PATH-SETTINGS.do: | key/string |
      old-value := old-settings.get key
      new-value := new-settings.get key
      if old-value != new-value:
        description := new-value ? "changed to '$new-value'" : "reset to its default"
        connection_.send "window/logMessage" {
          "type": 3,
          "message": "The setting '$SETTINGS-SECTION.$key' was $description",
        }
    apply-settings_
    if not is-first: refresh-diagnostics_ --old-settings=old-settings --new-settings=new-settings

  /**
  Updates the diagnostics if one of the settings they depend on has changed.
  */
  refresh-diagnostics_ --old-settings/Map --new-settings/Map -> none:
    has-changed := : | key/string | (old-settings.get key) != (new-settings.get key)
    opened-uris := []
    documents_.do-opened: | opened/OpenedDocument | opened-uris.add opened.uri
    if opened-uris.is-empty: return

    uris := {}
    if has-changed.call "toitPath" or has-changed.call "sdkPath": uris.add-all opened-uris

    if has-changed.call "reportPackageDiagnostics":
      should-report := settings_.should-report-package-diagnostics
      documents_.all-project-uris.do: | project-uri/string |
        analyzed := documents_.analyzed-documents-for --project-uri=project-uri
        analyzed.do: | uri/string _ |
          // Opened documents always have diagnostics.
          if is-inside-dot-packages --uri=uri and not documents_.get-opened --uri=uri:
            if should-report:
              uris.add uri
            else:
              send-diagnostics (PushDiagnosticsParams --uri=uri --diagnostics=[])

    if not uris.is-empty: scheduler_.run --id="analysis": analyze (List.from uris)

  /**
  Applies the settings that aren't read on demand.

  Most settings are read from the $settings_ whenever they are needed. The
    ones here are cached in other objects.
  */
  apply-settings_ -> none:
    // Client configurations can only make the output verbose, but not disable it,
    //   if it was given by command-line.
    is-verbose = verbose-by-command-line_ or settings_.is-verbose
    scheduler_.max-concurrent = settings_.max-concurrent-compilers
    scheduler_.debounce-ms = settings_.analysis-debounce-ms

  cancel params/CancelParams -> none:
    id := params.id
    handler-task/Task? := open-requests_.get id
    if handler-task:
      open-requests_.remove id
      // Actually abort the work that is done for this request. The handler
      // task unwinds at its next blocking operation, which lets $Compiler.run
      // kill and reap the compiler process it may have started.
      handler-task.cancel
      connection_.reply id
          ResponseError
            --code=ErrorCodes.request-cancelled
            --message="Cancelled on request"

  did-open params/DidOpenTextDocumentParams -> none:
    document := params.text-document
    uri := translator.canonicalize document.uri
    project-uri := documents_.project-uri-for --uri=uri
    // We are calling `analyze` just after updating the document.
    // The next analysis-revision is thus the one where the new content has been
    //   taken into account.
    content-revision := next-analysis-revision_
    documents_.did-open --uri=uri document.text content-revision
    scheduler_.run --id="analysis": analyze [uri]

  analyze-many params -> none:
    uris := params["uris"]
    uris = uris.map: translator.canonicalize it
    scheduler_.run --id="analysis": analyze uris

  archive params/ArchiveParams -> string:
    non-canonicalized-uris := params.uris or [params.uri]
    // If the request doesn't specify whether it wants the sdk we include it.
    include-sdk := params.include-sdk == null ? true : params.include-sdk
    uris := non-canonicalized-uris.map: translator.canonicalize it
    // We assume the project-uri is from the first uri.
    project-uri := documents_.project-uri-for --uri=uris[0]
    paths := uris.map: translator.to-path it
    compiler := compiler_
    scheduler_.run --id="archive":
      compiler.parse --paths=paths --project-uri=project-uri
    buffer := io.Buffer
    write-repro
        --writer=buffer
        --compiler-flags=compiler.build-run-flags --project-uri=project-uri
        --compiler-input=json.stringify paths
        --protocol=compiler.protocol
        --info="toit/archive"
        --cwd-path=null
        --include-sdk=include-sdk
    byte-array := buffer.bytes
    return base64.encode byte-array

  snapshot-bundle params/SnapshotBundleParams -> Map?:
    uri := translator.canonicalize params.uri
    project-uri := documents_.project-uri-for --uri=uri
    bundle := scheduler_.run --id="snapshot-bundle":
      compiler_.snapshot-bundle --project-uri=project-uri uri
    // Encode the byte-array as base64.
    if not bundle: return null
    return {
      "snapshot_bundle": base64.encode bundle
    }

  did-close params/DidCloseTextDocumentParams -> none:
    uri := translator.canonicalize params.text-document.uri
    documents_.did-close --uri=uri
    if not settings_.should-report-package-diagnostics and is-inside-dot-packages --uri=uri:
      // Emit an empty diagnostics for this file, in case it had diagnostics before.
      send-diagnostics (PushDiagnosticsParams --uri=uri --diagnostics=[])

  did-save params/DidSaveTextDocumentParams -> none:
    uri := translator.canonicalize params.text-document.uri
    // No need to validate, since we should have gotten a `did_change` before
    //   any save (if the document was dirty).
    // We ask the editor to include the text. It is the only reliable source:
    // the file on disk can differ from the text the editor has (encoding,
    // byte-order marks, line-ending conversions, ...), and the changes the
    // editor sends are relative to its own text.
    saved-content := params.text
    opened := documents_.get-opened --uri=uri
    if not saved-content or not opened or opened.content == saved-content: return
    // We missed a change. Resynchronize.
    // As for changes, the next analysis is the first one that sees the
    // saved content.
    documents_.did-save --uri=uri --saved-content=saved-content next-analysis-revision_
    scheduler_.schedule --id="analysis" --arg=uri:: | uris/List |
      analyze uris

  did-change params/DidChangeTextDocumentParams -> none:
    document := params.text-document
    changes  := params.content-changes
    uri := translator.canonicalize document.uri
    // We are calling `analyze` just after updating the document.
    // The next analysis-revision is thus the one where the new content has been
    //   taken into account.
    revision := next-analysis-revision_
    // The changes build on each other and must be applied in order. The
    // document is only updated once all of them are applied, so that
    // concurrent requests never see a state the editor never had.
    opened := documents_.get-opened --uri=uri
    content/string? := opened ? opened.content : null
    // Editors can send thousands of ranged changes in one notification.
    // They are applied to a buffer, which is much cheaper than building a
    // new string for each of them. The handler must not yield while it
    // applies them: the handler of the next notification could otherwise
    // run in between, and its changes would get lost.
    buffer/TextChangeBuffer? := null
    failure := catch:
      changes.do: | change/TextDocumentContentChangeEvent |
        range := change.range
        if not range:
          // Without range, the text is the full content of the document.
          content = change.text
          buffer = null
        else if content:
          if not buffer: buffer = TextChangeBuffer content
          buffer.replace
              --start-line=range.start.line
              --start-character=range.start.character
              --end-line=range.end.line
              --end-character=range.end.character
              --new-text=change.text
      if buffer: content = buffer.to-string
    if failure:
      // A malformed change. None of the changes of the notification are
      // applied, and our copy of the document is now out of sync with the
      // editor. There is no way to ask the editor for its text, so later
      // ranged changes are applied to the stale text. The document
      // resynchronizes at the next change that has the full text, or when it
      // is saved (see $did-save).
      message := "Couldn't apply change to $uri: $failure"
      documents_.report-error message
      send-log-message message
      return
    if not content:
      // An incremental change to a document that isn't open. There is no
      // text it could be applied to.
      if not changes.is-empty: documents_.report-error "Document $uri doesn't exist yet"
      return
    documents_.did-change --uri=uri content revision
    // Editors send a change for every keystroke. Let the scheduler decide
    // when to analyze and batch the changed documents into one run.
    scheduler_.schedule --id="analysis" --arg=uri:: | uris/List |
      analyze uris

  completion params/CompletionParams -> any: // Either a List/*<CompletionItem>*/ or a $CompletionList.
    uri := translator.canonicalize params.text-document.uri
    project-uri := documents_.project-uri-for --uri=uri --recompute
    response-id := next-completion-response-id_++
    scheduler_.run --id="completion":
      compiler_.complete
          --project-uri=project-uri
          --response-id=response-id
          uri
          params.position.line
          params.position.character:
        | prefix/string edit-range/Range? completions/List paths/List |
        if project-uri and not paths.is-empty:
          completion-tables_[response-id] = CompletionTable_ --project-uri=project-uri --paths=paths
          // Clients only resolve items of the lists they currently show. The
          // ids are consecutive, so this drops the oldest table.
          completion-tables_.remove (response-id - MAX-COMPLETION-TABLES_)
        if completions.is-empty: return completions
        if not prefix.ends-with "-": return completions
        // The prefix ends with a '-'. VS Code doesn't like that and assumes that any completion we
        // give is a new word. We therefore either adda default-range, or run through all
        // completions and add a textEdit.
        // TODO(florian): completion-range feature is disabled until we can test it on a
        // real editor. When changing, make sure to update the test and the Go version.
        if false and client-supports-completion-range_:
          return CompletionList
              --items=completions
              --item-defaults=(CompletionItemDefaults --edit-range=edit-range)
        completions.do: | item/CompletionItem |
          text-edit := TextEdit --range=edit-range --new-text=item.label
          item.set-text-edit text-edit
        return completions
    unreachable

  /**
  The number of completion responses for which the server remembers where
    the declarations of the items are.

  Editors resolve the items of the list they show, which is the one of the
    most recent response. A few more are kept for requests that overlap.
  */
  static MAX-COMPLETION-TABLES_ ::= 4

  /**
  Adds the signature and the documentation to the completion item in the
    given $params.

  Completion lists can be big, and only a few entries are ever looked at.
    Clients therefore ask for the details of an item when they need them.

  Returns the item unchanged if the details can't be provided.
  */
  completion-resolve params/any -> any:
    // The item comes back from the client. Don't trust it.
    if params is not Map or (params.get "label") is not string: return params
    item := CompletionItem.from-map params
    // The client waits for the response. The details are optional and the
    // unchanged item is always a valid response. Never fail to send it.
    catch --unwind=(: it == CANCELED-ERROR):
      add-completion-details_ item
    return item

  /**
  Adds the signature (as detail) and the documentation to the given
    completion $item.

  Does nothing if the declaration of the $item can't be found.
  */
  add-completion-details_ item/CompletionItem -> none:
    data := item.data
    if not data: return
    table/CompletionTable_? := completion-tables_.get data.response-id
    // A table that was replaced by the ones of newer responses is gone.
    if not table or data.path-index >= table.paths.size: return
    path/string := table.paths[data.path-index]
    if path == "": return
    project-uri := table.project-uri
    // Don't create an entry for a project that doesn't exist anymore.
    if not documents_.all-project-uris.contains project-uri: return
    analyzed-documents := documents_.analyzed-documents-for --project-uri=project-uri

    element-uri := translator.to-uri path --from-compiler
    // The compiler computed the position of the declaration with the
    // content the document had at the time of the completion. The positions
    // in the summary are only valid for the content that was analyzed.
    ensure-analyzed_ --uri=element-uri --analyzed-documents=analyzed-documents
    document := analyzed-documents.get --uri=element-uri
    if not document or not document.summary: return
    module/Module := document.summary

    // The document may have changed since the completion, in which case the
    // position can be the one of a different declaration by now. The name
    // of the declaration must be the label of the item. If it isn't, look
    // for the closest declaration with that name.
    label := item.label
    element := module.element-at --start=data.start --end=data.end
    if not element or not (completion-name-matches_ element --label=label --allow-setter):
      element = closest-element-named_ label --module=module --start=data.start
    if not element: return

    holder/Class? := element is Class ? null : module.holder-of element
    renderer := signature-renderer_ analyzed-documents
    // The detail is shown on a single line. Don't show the holder there.
    detail/string := ?
    if element is Class:
      detail = renderer.render-class element
    else if element is Field:
      detail = renderer.render-field element
    else:
      detail = renderer.render-method element --holder=holder
      // Only one of the functions with the same name is shown. Tell the
      // user that there are more. Setters have a different name (with a
      // trailing '=') and thus don't count.
      overloads := overloads-of_ element --holder=holder --module=module
      others := (overloads.filter: it != element).size
      if others == 1: detail = "$detail (+1 overload)"
      else if others > 1: detail = "$detail (+$others overloads)"
    item.detail = detail

    toitdoc := element.toitdoc
    if not toitdoc and holder and is-constructor_ element:
      // Undocumented constructors show the documentation of their class.
      toitdoc = holder.toitdoc
    documentation := toitdoc-markdown_ toitdoc
    if documentation: item.set-documentation --markdown=documentation

  /**
  Whether the given $element (a $Class, $Method or $Field) is proposed with
    the given $label in completions.

  If $allow-setter is true, then setters match the name of their property.
  */
  static completion-name-matches_ element/any --label/string --allow-setter/bool -> bool:
    name/string := element.name
    if name == label or name == "operator $label": return true
    return allow-setter and name == "$label="

  /**
  Finds the element of the given $module that has the given $name and
    starts closest to the given $start offset.

  Setters are only considered if no other element has the $name.

  Returns null if there is no such element.
  */
  static closest-element-named_ name/string --module/Module --start/int -> any:
    [false, true].do: | allow-setter/bool |
      best := null
      best-distance := -1
      check := : | element |
        if completion-name-matches_ element --label=name --allow-setter=allow-setter:
          distance := (element.range.start - start).abs
          if not best or distance < best-distance:
            best = element
            best-distance = distance
      module.functions.do check
      module.globals.do check
      module.classes.do: | klass/Class |
        check.call klass
        klass.statics.do check
        klass.constructors.do check
        klass.factories.do check
        klass.fields.do check
        klass.methods.do check
      if best: return best
    return null

  // TODO(florian): The specification supports a list of locations, or Locationlinks..
  // For now just returns one location.
  goto-definition params/TextDocumentPositionParams -> List/*<Location>*/:
    uri := translator.canonicalize params.text-document.uri
    project-uri := documents_.project-uri-for --uri=uri --recompute
    return scheduler_.run --id="goto-definition":
      compiler_.goto-definition --project-uri=project-uri uri params.position.line params.position.character

  /**
  Finds the declaration of the type of the element at the position of the
    given $params.

  For a variable, parameter or field this is the class of its type. For a
    function it is the class of its return type.

  Only locals use their inferred type. Globals, fields and functions without
    a type annotation don't have a type definition.
  */
  type-definition params/TextDocumentPositionParams -> List/*<Location>*/:
    uri := translator.canonicalize params.text-document.uri
    project-uri := documents_.project-uri-for --uri=uri --recompute

    definition := scheduler_.run --id="type-definition":
      compiler_.hover --project-uri=project-uri uri params.position.line params.position.character
    if not definition or definition.path == "": return []

    analyzed-documents := documents_.analyzed-documents-for --project-uri=project-uri
    // The class of the type can be in a different document than the element.
    ensure-opened-analyzed_ --analyzed-documents=analyzed-documents
    resolve-definition_ definition --analyzed-documents=analyzed-documents: | element module/Module |
      if definition.text:
        // A local. The compiler already resolved the class of its type.
        return element is Class ? (locations-of_ element --uri=module.uri) : []

      if element is Class: return locations-of_ element --uri=module.uri
      type/Type? := null
      if element is Field:
        type = (element as Field).type
      else if element is Method:
        if is-constructor_ element:
          holder := module.holder-of element
          return holder ? (locations-of_ holder --uri=module.uri) : []
        type = (element as Method).return-type
      if not type or not type.class-ref: return []
      ref := type.class-ref
      ref-document := analyzed-documents.get --uri=ref.module-uri
      if not ref-document or not ref-document.summary: return []
      // The summaries of different documents can be from different analyses.
      klass := ref-document.summary.toplevel-element-with-id ref.id --if-absent=: null
      return klass is Class ? (locations-of_ klass --uri=ref.module-uri) : []
    return []

  /**
  Finds the implementations of the element at the position of the given $params.

  For a class, interface or mixin these are all classes that extend,
    implement or mix it in (directly or indirectly). For a method these are
    the members with the same name in these classes, or the ones these
    classes inherit from elsewhere. An element that isn't abstract is its own
    implementation, and comes first.

  Only finds implementations in documents that have been analyzed. Returns
    at most $MAX-IMPLEMENTATIONS_ locations.
  */
  implementation params/TextDocumentPositionParams -> List/*<Location>*/:
    uri := translator.canonicalize params.text-document.uri
    project-uri := documents_.project-uri-for --uri=uri --recompute

    definition := scheduler_.run --id="implementation":
      compiler_.hover --project-uri=project-uri uri params.position.line params.position.character
    if not definition or definition.text or definition.path == "": return []

    analyzed-documents := documents_.analyzed-documents-for --project-uri=project-uri
    // The implementations can be in any document of the project.
    ensure-opened-analyzed_ --analyzed-documents=analyzed-documents
    resolve-definition_ definition --analyzed-documents=analyzed-documents: | element module/Module |
      if element is not Class and element is not Method and element is not Field: return []
      finder := ImplementationFinder analyzed-documents.summaries
      implementations/List := finder.implementations-of element --module=module
      result := []
      // Classes often have many implementations in the same file.
      lines-cache := {:}
      last-uri/string? := null
      implementations.do: | implementation/Implementation |
        // A class like 'Object' has every class as implementation. Editors
        // can't do anything useful with that many locations.
        if result.size >= MAX-IMPLEMENTATIONS_: return result
        if implementation.uri != last-uri:
          // Reading a file and splitting it into lines takes time. Give
          // other requests a chance to run.
          if last-uri: yield
          last-uri = implementation.uri
        result.add-all
            locations-of_ implementation.element --uri=implementation.uri --lines-cache=lines-cache
      return result
    return []

  /** The maximum number of locations that $implementation returns. */
  static MAX-IMPLEMENTATIONS_ ::= 1000

  /**
  Returns a list with the location of the given summary $element.

  The list is empty if the content of the document isn't available.
  */
  locations-of_ element/any --uri/string --lines-cache/Map={:} -> List/*<Location>*/:
    lines/Lines? := lines-cache.get uri --init=:
      content := content-for_ --uri=uri
      content ? Lines content : null
    if not lines: return []
    // The summary might be older than the content, in which case the
    // offsets can be outside of the document.
    catch:
      range/Range := element.range.to-lsp-range lines
      return [Location --uri=uri --range=range]
    return []

  /**
  Computes the quick fixes for the diagnostics of the given $params.

  See $CodeActionProvider for the supported fixes.
  */
  code-action params/Map -> List:
    context := params.get "context"
    diagnostics := context is Map ? (context.get "diagnostics") : null
    if diagnostics is not List or diagnostics.is-empty: return []
    only := context.get "only"
    // A requested kind also covers its sub-kinds: 'quickfix' is requested
    // with '' and 'quickfix', but not with 'quick' or 'quickfix.foo'.
    quick-fix := CodeActionKind.quick-fix
    // An empty list doesn't restrict the kinds.
    if only is List and not only.is-empty and not (only.any: it is string and (it == "" or it == quick-fix)):
      return []

    text-document := params.get "textDocument"
    document-uri := text-document is Map ? (text-document.get "uri") : null
    if document-uri is not string: return []
    uri := translator.canonicalize document-uri
    content := content-for_ --uri=uri
    if not content: return []
    project-uri := documents_.project-uri-for --uri=uri
    analyzed-documents := documents_.analyzed-documents-for --project-uri=project-uri
    provider := CodeActionProvider
        --uri=uri
        --content=content
        --summaries=analyzed-documents.summaries
        --import-paths-for=:: | target-uris/List |
          // The compiler knows the packages of the project and can thus tell
          // how a library must be imported.
          scheduler_.run --id="import-paths":
            compiler_.import-paths --project-uri=project-uri uri target-uris
    return provider.compute diagnostics

  rename params/RenameParams -> any:
    uri := translator.canonicalize params.text-document.uri
    project-uri := documents_.project-uri-for --uri=uri --recompute
    new-name := params.new-name

    ensure-projects-analyzed_
    all-references := scheduler_.run --id="rename":
      find-references_
          --project-uri=project-uri
          --only-editable
          uri
          params.position
          --on-incomplete=: | message/string |
            // Applying only some of the edits would break the user's code.
            return ResponseError
                --code=ErrorCodes.request-failed
                --message="Can't rename: $message"

    if all-references.is-empty: return null
    // Group TextEdits by URI.
    changes := {:}
    all-references.do: | location/Location |
      edits := changes.get location.uri --init=: []
      edits.add (TextEdit --range=location.range --new-text=new-name)
    return WorkspaceEdit --changes=changes

  /**
  The maximal number of programs that are analyzed when looking for
    references, in addition to the document the request is for.

  Every program is a full run of the compiler. The declaration of an
    identifier of the SDK is imported by every program of the project.
  */
  static MAX-REFERENCE-ENTRY-POINTS_ ::= 20

  /**
  Finds all references to the identifier at the given $position of the
    document with the given $uri.

  If $include-declarations is true, the returned locations include the
    declaration of the identifier, and the declarations that override it.

  If $only-editable is true, only returns locations the user can edit. See
    $Compiler.find-references. In this mode all programs that import one of
    the declarations are analyzed, as a rename must not miss a location. If
    that isn't possible, calls $on-incomplete with a message.
    Otherwise, at most $MAX-REFERENCE-ENTRY-POINTS_ of them are analyzed.

  If $only-in-document is true, only looks for references in the document
    itself. This is significantly faster, as it doesn't need to analyze the
    programs that import the document.

  Must be called from within the compiler scheduler.
  */
  find-references_ -> List/*<Location>*/
      --project-uri/string?
      --only-editable/bool
      --only-in-document/bool=false
      --include-declarations/bool=true
      uri/string
      position/Position
      [--on-incomplete]:
    // The coordinates are sent to the compiler, which reads its input line
    // by line.
    if position.line is not int or position.character is not int: return []

    // Collect references from all entry points, deduplicating locations
    // that appear in multiple compilations (e.g., the definition in
    // a shared dependency file).
    all-references := []
    seen := {}
    // The declarations of the identifier, in the order they were found.
    // The declarations of a method include the ones that override it. They can
    // be in files that don't import each other.
    declarations := []
    declaration-keys := {}
    // For each program ("$project-uri $entry-uri") the declarations it covers.
    covered := {:}
    search := : | search-project-uri/string? entry-uri/string cursor-uri/string cursor/Position |
      covered-declarations/Set := covered.get "$search-project-uri $entry-uri" --init=: {}
      compiler_.find-references cursor-uri cursor.line cursor.character
          --project-uri=search-project-uri
          --entry-uri=entry-uri
          --only-editable=only-editable:
        | location/Location is-declaration/bool |
        range := location.range
        key := "$location.uri:$range.start.line:$range.start.character:$range.end.line:$range.end.character"
        if is-declaration:
          covered-declarations.add key
          if not declaration-keys.contains key:
            declaration-keys.add key
            declarations.add [key, location]
        is-wanted := (include-declarations or not is-declaration)
            and (not only-in-document or location.uri == uri)
        if is-wanted and not seen.contains key:
          seen.add key
          all-references.add location

    // The program that starts at the document contains the declaration of
    // the identifier, but not necessarily all of its references.
    status := search.call project-uri uri uri position
    if only-editable:
      if status == Compiler.REFERENCES-REFUSED: return []
      if status == Compiler.REFERENCES-INCOMPLETE: on-incomplete.call "the compiler didn't finish"
    if only-in-document: return all-references

    // The references can be in any file that (transitively) imports a
    // declaration, and not just in the files that import the document of the
    // request: a call in one file must also find the calls in unrelated
    // files. Analyze the programs ("roots") that cover all these files.
    // A program can link the identifier to additional declarations. For
    // example, if a class implements two interfaces. These are appended to
    // the list, so that their programs are analyzed as well.
    count := 0
    for i := 0; i < declarations.size; i++:
      key/string := declarations[i][0]
      declaration/Location := declarations[i][1]
      project-uris := documents_.project-uris-containing --uri=declaration.uri
      // Start with the project of the request.
      project-uris.sort --in-place: | a b |
        a == b ? 0 : (a == project-uri ? -1 : (b == project-uri ? 1 : a.compare-to b))
      project-uris.do: | search-project-uri/string |
        entry-uris := compilation-entry-points-for_
            --project-uri=search-project-uri
            --target-uri=declaration.uri
        entry-uris.do: | entry-uri/string |
          covered-declarations := covered.get "$search-project-uri $entry-uri"
          if covered-declarations and covered-declarations.contains key: continue.do
          // Renames must be complete.
          if not only-editable and count >= MAX-REFERENCE-ENTRY-POINTS_: return all-references
          count++
          status = search.call search-project-uri entry-uri declaration.uri declaration.range.start
          if only-editable and status != Compiler.REFERENCES-DONE:
            entry-path := translator.to-path entry-uri
            on-incomplete.call
                status == Compiler.REFERENCES-REFUSED
                    ? "it is linked to a declaration that can't be changed in $entry-path"
                    : "the compiler didn't finish for $entry-path"
    return all-references

  references params/ReferenceParams -> List?/*<Location>*/:
    uri := translator.canonicalize params.text-document.uri
    project-uri := documents_.project-uri-for --uri=uri --recompute
    position := params.position
    context := params.context
    include-declaration := context != null and context.include-declaration

    ensure-projects-analyzed_
    result := scheduler_.run --id="references":
      find-references_
          --project-uri=project-uri
          --no-only-editable
          --include-declarations=include-declaration
          uri
          position
          --on-incomplete=: unreachable
    return result.is-empty ? null : result

  document-highlight params/TextDocumentPositionParams -> List?/*<DocumentHighlight>*/:
    uri := translator.canonicalize params.text-document.uri
    project-uri := documents_.project-uri-for --uri=uri --recompute
    locations := scheduler_.run --id="document-highlight":
      find-references_
          --project-uri=project-uri
          --no-only-editable
          --only-in-document
          uri
          params.position
          --on-incomplete=: unreachable
    if locations.is-empty: return null
    return locations.map: | location/Location |
      DocumentHighlight --range=location.range --kind=DocumentHighlightKind.text

  prepare-rename params/TextDocumentPositionParams -> any:
    uri := translator.canonicalize params.text-document.uri
    project-uri := documents_.project-uri-for --uri=uri --recompute
    return scheduler_.run --id="prepare-rename":
      compiler_.prepare-rename --project-uri=project-uri uri params.position.line params.position.character

  selection-range params/Map -> List:
    uri := translator.canonicalize params["textDocument"]["uri"]
    project-uri := documents_.project-uri-for --uri=uri --recompute
    positions := params["positions"]
    range-lists := scheduler_.run --id="selection-range":
      compiler_.selection-range
          --project-uri=project-uri
          uri
          positions
    return range-lists.map: | ranges/List? |
      if not ranges or ranges.is-empty:
        null
      else:
        build-selection-range_ ranges

  /**
  Adds to $result the transitive closure of URIs that depend on the given
    $start-uris (via reverse-deps), including the $start-uris themselves.

  URIs already present in $result are treated as visited and their
    reverse-deps are not re-traversed. This means callers can seed $result
    with previously-visited URIs to avoid redundant work across multiple
    invocations.

  If $skip-missing is true, ignores the dependents that can't be compiled,
    because they aren't open and their file doesn't exist (anymore). The
    server isn't told when files are deleted or renamed.
  */
  add-transitive-reverse-deps_ -> none
      --analyzed/AnalyzedDocuments
      --start-uris/Collection
      --result/Set
      --skip-missing/bool=false:
    queue := []
    start-uris.do: | uri |
      if not result.contains uri:
        result.add uri
        queue.add uri
    while not queue.is-empty:
      current := queue.remove-last
      document := analyzed.get --uri=current
      if not document: continue
      document.reverse-deps.do: | dep-uri |
        if result.contains dep-uri: continue.do
        if skip-missing and not document-exists_ dep-uri: continue.do
        result.add dep-uri
        queue.add dep-uri

  /** Whether the document is open or exists on disk. */
  document-exists_ uri/string -> bool:
    return (documents_.get-opened --uri=uri) != null or file.is-file (translator.to-path uri)

  /**
  Finds a minimal set of compilation entry points that together cover all
    files which transitively import the $target-uri.

  When a declaration is in a dependency file, the compiler must be invoked
    from the importing ("root") files to discover call-site references in
    those files. This method uses $add-transitive-reverse-deps_ to walk the
    reverse-dependency graph upward from the $target-uri to find those
    roots.

  A target that has no reverse dependencies (i.e., it is itself a top-level
    entry point) is its own root.
  */
  compilation-entry-points-for_ --project-uri/string --target-uri/string -> List:
    analyzed := documents_.analyzed-documents-for --project-uri=project-uri

    // Collect the transitive closure of files that import the target, walking
    // up through reverse dependencies.
    closure := {}
    add-transitive-reverse-deps_ --analyzed=analyzed --start-uris=[target-uri] --result=closure --skip-missing

    // The dependencies inside the closure.
    dependencies := {:}
    closure.do: | closure-uri/string |
      document := analyzed.get --uri=closure-uri
      dependencies[closure-uri] = (document and document.summary)
          ? document.summary.dependencies.filter: closure.contains it
          : []

    // Among the closure, find roots — files not imported by any other file
    // in the closure.
    imported := {}
    dependencies.do --values: imported.add-all it

    roots := []
    reached := {}
    add-root := : | root-uri/string |
      roots.add root-uri
      reached.add root-uri
      queue := [root-uri]
      while not queue.is-empty:
        dependencies[queue.remove-last].do: | dep-uri/string |
          if not reached.contains dep-uri:
            reached.add dep-uri
            queue.add dep-uri

    closure.do: if not imported.contains it: add-root.call it
    // Files that import each other don't have a root. Take any of them.
    closure.do: if not reached.contains it: add-root.call it
    return roots

  /**
  Analyzes the document with the given $uri, if it has been edited since
    its last analysis.

  Editors send requests right after a change, when the analysis of the new
    content is still pending. The positions in the summary are only valid
    for the content that was analyzed.

  Must not be called from within a $CompilerScheduler.run action.
  */
  ensure-analyzed_ --uri/string --analyzed-documents/AnalyzedDocuments -> none:
    opened := documents_.get-opened --uri=uri
    // The content of documents that aren't open is the one on disk.
    if not opened or is-up-to-date_ opened analyzed-documents: return
    scheduler_.run --id="ensure-analyzed":
      // The analysis that was scheduled by the change might have run while
      // we were waiting for the compiler.
      if not is-up-to-date_ opened analyzed-documents:
        analyze-projects_ { analyzed-documents.project-uri: [uri] } next-analysis-revision_++

  /** Whether the summary of the $opened document is the one of its current content. */
  is-up-to-date_ opened/OpenedDocument analyzed-documents/AnalyzedDocuments -> bool:
    document := analyzed-documents.get --uri=opened.uri
    return document != null
        and document.summary != null
        and document.analysis-revision >= opened.revision

  hover params/TextDocumentPositionParams -> Hover?:
    uri := translator.canonicalize params.text-document.uri
    project-uri := documents_.project-uri-for --uri=uri --recompute

    definition := scheduler_.run --id="hover":
      compiler_.hover --project-uri=project-uri uri params.position.line params.position.character
    if not definition: return null

    if definition.text:
      // The declaration of a local variable or parameter.
      return Hover --contents="```toit\n$definition.text\n```"

    analyzed-documents := documents_.analyzed-documents-for --project-uri=project-uri
    resolve-definition_ definition --analyzed-documents=analyzed-documents: | element module/Module |
      if element is Module:
        // Modules (reached through imports) only show their documentation.
        return hover-for_ --signature=null --toitdoc=element.toitdoc

      holder/Class? := element is Class ? null : module.holder-of element
      renderer := signature-renderer_ analyzed-documents
      signature := renderer.render element --holder=holder

      toitdoc := element.toitdoc
      if not toitdoc and holder and is-constructor_ element:
        // Undocumented constructors show the documentation of their class.
        toitdoc = holder.toitdoc
      return hover-for_ --signature=signature --toitdoc=toitdoc
    return null

  /**
  Analyzes the opened documents of the given $analyzed-documents that have
    been edited since their last analysis.

  This is the variant of $ensure-analyzed_ for requests that combine the
    summaries of several documents. All stale documents are analyzed
    together, in one run of the compiler.

  Must not be called from within a $CompilerScheduler.run action.
  */
  ensure-opened-analyzed_ --analyzed-documents/AnalyzedDocuments -> none:
    ensure-opened-analyzed_ [analyzed-documents]: | opened/OpenedDocument _ |
      // Opened documents that aren't known to the project don't have a
      // summary that could be out of date.
      (analyzed-documents.get --uri=opened.uri) != null

  /**
  Variant of $(ensure-opened-analyzed_ --analyzed-documents) that covers all projects.
  */
  ensure-projects-analyzed_ -> none:
    all-documents := documents_.all-project-uris.map: documents_.analyzed-documents-for --project-uri=it
    ensure-opened-analyzed_ all-documents: | opened/OpenedDocument analyzed-documents/AnalyzedDocuments |
      (analyzed-documents.get --uri=opened.uri) != null

  /**
  Analyzes the opened documents that are out of date in one of the given
    $all-documents (a list of $AnalyzedDocuments).

  The $is-relevant block is called with an $OpenedDocument and an
    $AnalyzedDocuments, and must return whether the document is needed.
  */
  ensure-opened-analyzed_ all-documents/List [is-relevant] -> none:
    find-stale := :
      stale := {:}
      all-documents.do: | analyzed-documents/AnalyzedDocuments |
        documents_.do-opened: | opened/OpenedDocument |
          if (is-relevant.call opened analyzed-documents) and not is-up-to-date_ opened analyzed-documents:
            (stale.get analyzed-documents.project-uri --init=: []).add opened.uri
      stale
    if find-stale.call.is-empty: return
    scheduler_.run --id="ensure-analyzed":
      // The analysis that was scheduled by the change might have run while
      // we were waiting for the compiler.
      stale/Map := find-stale.call
      if not stale.is-empty: analyze-projects_ stale next-analysis-revision_++

  /**
  Finds the summary element that the given $definition refers to.

  Calls the $block with the element, and the $Module that contains it. The
    element is a $Module, $Class, $Method, or $Field.

  Does nothing if the element can't be found.
  */
  resolve-definition_ definition/HoverDefinition --analyzed-documents/AnalyzedDocuments [block] -> none:
    // Not every hover refers to a declaration.
    if definition.path == "": return
    element-uri := translator.to-uri definition.path --from-compiler
    // The compiler computed the definition with the current content. The
    // summary must be of the same content, as its positions are otherwise
    // the ones of a different element.
    ensure-analyzed_ --uri=element-uri --analyzed-documents=analyzed-documents
    document := analyzed-documents.get --uri=element-uri
    if not document or not document.summary: return

    element := ?
    if definition.start == 0 and definition.end == 0:
      element = document.summary
    else:
      element = document.summary.element-at --start=definition.start --end=definition.end
    if not element: return
    block.call element document.summary

  /**
  Returns a renderer that resolves references to other elements with the
    given $analyzed-documents.
  */
  static signature-renderer_ analyzed-documents/AnalyzedDocuments -> SignatureRenderer:
    return SignatureRenderer:: | ref/ToplevelRef |
      ref-document := analyzed-documents.get --uri=ref.module-uri
      (ref-document and ref-document.summary)
          ? ref-document.summary.toplevel-element-with-id ref.id --if-absent=: null
          : null

  /**
  Shows the signatures of the function that is called at the position of the
    given $params.

  If the function is overloaded, all overloads are returned. The one that
    fits the arguments that are already written best is the active one.
  */
  signature-help params/TextDocumentPositionParams -> SignatureHelp?:
    uri := translator.canonicalize params.text-document.uri
    project-uri := documents_.project-uri-for --uri=uri --recompute

    call/EnclosingCall? := null
    definition := scheduler_.run --id="signature-help":
      // The first compiler run is cheap, as it only needs to parse the document.
      call = compiler_.enclosing-call --project-uri=project-uri uri params.position.line params.position.character
      call
          ? compiler_.hover --project-uri=project-uri --is-call-target uri call.target-line call.target-column
          : null
    if not definition: return null
    // Locals and parameters aren't called with arguments. Their definition
    // would lead to the class of their type.
    if definition.text: return null

    analyzed-documents := documents_.analyzed-documents-for --project-uri=project-uri
    resolve-definition_ definition --analyzed-documents=analyzed-documents: | element module/Module |
      overloads/List/*<Overload_>*/ := ?
      if element is Class:
        // A class without explicit constructor.
        klass := element as Class
        overloads = (klass.constructors + klass.factories).map: Overload_ it klass
      else if element is Method and element.kind != Method.GLOBAL-KIND:
        overloads = call-overloads_ element
            --holder=(module.holder-of element)
            --module=module
            --analyzed-documents=analyzed-documents
      else:
        // Fields and globals can't be called with arguments.
        return null
      if overloads.is-empty: return null

      renderer := signature-renderer_ analyzed-documents
      active-overload := active-overload_ overloads call --resolved=(element is Method ? element : null)
      active-signature := 0
      active-parameter/int? := null
      // LSP 3.18 clients accept null for "no parameter is active". Without
      // that capability, signatures without active parameter don't get the
      // field at all, and use the one of the response.
      no-parameter := client-supports-no-active-parameter_ ? JSON-NULL : null
      max-parameter-count := 0
      signatures := []
      overloads.size.repeat: | i/int |
        overload/Overload_ := overloads[i]
        method := overload.method
        parameter-ranges := []
        label := renderer.render-method method --holder=overload.holder --parameter-ranges=parameter-ranges
        parameters := parameter-ranges.map: | range/List |
          ParameterInformation
              --from=(utf-16-size label 0 range[0])
              --to=(utf-16-size label 0 range[1])
        max-parameter-count = max max-parameter-count parameters.size
        parameter-index := active-parameter-index_ method call
        if overload == active-overload:
          active-signature = i
          active-parameter = parameter-index
        toitdoc := method.toitdoc
        if not toitdoc and overload.holder and is-constructor_ method: toitdoc = overload.holder.toitdoc
        signatures.add
            SignatureInformation
                --label=label
                --documentation=toitdoc-markdown_ toitdoc
                --parameters=parameters
                --active-parameter=(parameter-index or no-parameter)
      // The active parameter of the response is the one of the active
      // signature. If that signature doesn't have one (for example, because
      // all its parameters already have an argument), and the client doesn't
      // accept null, there is no value that every client treats as "none":
      // the specification (3.17) lets clients fall back to the first
      // parameter if the index is out of range. In practice, clients (like
      // VS Code) don't highlight any parameter then, whereas an omitted
      // value or a valid index always highlights a wrong parameter. Use an
      // index that is out of range for all signatures, so that the ones
      // without their own active parameter are treated the same way.
      // The limitation that remains: if the active signature has an active
      // parameter, the other signatures that don't have one fall back to its
      // index.
      return SignatureHelp
          --signatures=signatures
          --active-signature=active-signature
          --active-parameter=(active-parameter or no-parameter or max-parameter-count)
    return null

  /**
  Returns all methods that can be called the same way as the given $method.

  These are the methods with the same name that are declared next to it.
  */
  static overloads-of_ method/Method --holder/Class? --module/Module -> List:
    candidates/List := ?
    if not holder:
      candidates = module.functions
    else if holder.constructors.contains method or holder.factories.contains method:
      // Unnamed constructors and factories.
      candidates = holder.constructors + holder.factories
    else if holder.statics.contains method:
      candidates = holder.statics
    else:
      candidates = holder.methods
    return candidates.filter: | candidate/Method |
      candidate == method or (candidate.name == method.name and not candidate.is-synthetic)

  /**
  Returns the overloads that a call of the given $method could refer to.

  These are the $overloads-of_ the $method. For instance methods, the
    methods that are inherited from superclasses and mixins are included,
    unless they are overridden.
  */
  static call-overloads_ method/Method -> List/*<Overload_>*/
      --holder/Class?
      --module/Module
      --analyzed-documents/AnalyzedDocuments:
    if holder and holder.methods.contains method:
      result := []
      add-instance-overloads_ method holder
          --analyzed-documents=analyzed-documents
          --shapes={}
          --visited={holder}
          --result=result
      return result
    return (overloads-of_ method --holder=holder --module=module).map: Overload_ it holder

  /**
  Adds the instance methods of the $klass that have the same name as the
    $method to the $result. Continues with the mixins and the superclass of
    the $klass.

  Methods with a shape that is in $shapes are overridden and are skipped.
    Classes in $visited are skipped.
  */
  static add-instance-overloads_ method/Method klass/Class -> none
      --analyzed-documents/AnalyzedDocuments
      --shapes/Set
      --visited/Set
      --result/List:
    klass.methods.do: | candidate/Method |
      if candidate == method or (candidate.name == method.name and not candidate.is-synthetic):
        shape := parameter-shape_ candidate
        if not shapes.contains shape:
          shapes.add shape
          result.add (Overload_ candidate klass)
    // Mixins are applied on top of the superclass, and each mixin on top of
    // the ones before it.
    refs := []
    klass.mixins.do --reversed: refs.add it
    if klass.superclass: refs.add klass.superclass
    // Interfaces inherit from all their interfaces.
    if klass.is-interface: refs.add-all klass.interfaces
    refs.do: | ref/ToplevelRef |
      document := analyzed-documents.get --uri=ref.module-uri
      // The summaries of different modules can be from different analyses.
      // Only use references that still refer to a class.
      ancestor := (document and document.summary)
          ? document.summary.toplevel-element-with-id ref.id --if-absent=: null
          : null
      // Broken code can have cyclic hierarchies.
      if ancestor is Class and not visited.contains ancestor:
        visited.add ancestor
        add-instance-overloads_ method ancestor
            --analyzed-documents=analyzed-documents
            --shapes=shapes
            --visited=visited
            --result=result

  /**
  Returns a string that is the same for all methods that take the same
    parameters as the given $method.

  A method overrides the methods of its superclasses that have the same
    shape. Optional parameters aren't taken into account: a method that
    overrides several shapes at once only hides the one with all its
    parameters.
  */
  static parameter-shape_ method/Method -> string:
    positional-count := 0
    block-count := 0
    names := []
    method.parameters.do: | parameter/Parameter |
      if parameter.is-named:
        names.add (parameter.is-block ? "[$parameter.name]" : parameter.name)
      else if parameter.is-block:
        block-count++
      else:
        positional-count++
    names.sort --in-place
    return "$positional-count $block-count $(names.join " ")"

  /**
  Returns the overload that fits the given $call best.

  The most important criterion is that the overload can take the arguments
    that are already written. Among those, the ones that have a parameter
    for the active argument are preferred, then the ones for which the call
    is complete, and finally the $resolved one, which is the method the
    compiler reported for the call.
  */
  static active-overload_ overloads/List call/EnclosingCall --resolved/Method? -> Overload_:
    best/Overload_ := overloads.first
    best-score := -1
    overloads.do: | overload/Overload_ |
      method := overload.method
      score := 0
      if accepts-written-arguments_ method call:
        score += 8
        if is-complete-call_ method call: score += 2
      if active-parameter-index_ method call: score += 4
      if method == resolved: score += 1
      if score > best-score:
        best = overload
        best-score = score
    return best

  /**
  Whether the given $method has parameters for all arguments of the $call.
  */
  static accepts-written-arguments_ method/Method call/EnclosingCall -> bool:
    positional-count := 0
    block-count := 0
    names := {}
    method.parameters.do: | parameter/Parameter |
      if parameter.is-named:
        names.add parameter.name
      else if parameter.is-block:
        block-count++
      else:
        positional-count++
    return call.positional-count <= positional-count
        and call.block-count <= block-count
        and (call.written-names.every: names.contains it)

  /**
  Whether the arguments of the $call are sufficient to call the $method.
  */
  static is-complete-call_ method/Method call/EnclosingCall -> bool:
    positional-count := 0
    block-count := 0
    method.parameters.do: | parameter/Parameter |
      if parameter.is-required:
        if parameter.is-named:
          is-active := call.argument-kind == EnclosingCall.ARGUMENT-NAMED
              and call.argument-name == parameter.name
          if not is-active and not call.written-names.contains parameter.name: return false
        else if parameter.is-block:
          block-count++
        else:
          positional-count++
    return positional-count <= call.positional-count and block-count <= call.block-count

  /**
  Returns the index of the parameter that receives the active argument of
    the given $call.

  The index is for the parameters in the order they were declared. See
    $SignatureRenderer.source-ordered-parameters.

  Returns null if the $method doesn't have a parameter for the argument.
  */
  static active-parameter-index_ method/Method call/EnclosingCall -> int?:
    candidates/List := ?
    index := 0
    if call.argument-kind == EnclosingCall.ARGUMENT-NAMED:
      named := method.parameters.filter: | parameter/Parameter | parameter.is-named
      candidates = named.filter: | parameter/Parameter | parameter.name == call.argument-name
      if candidates.is-empty:
        // The user might still be typing the name. Take the parameter that
        // starts with what is already there, if there is only one that
        // doesn't have an argument yet.
        candidates = named.filter: | parameter/Parameter |
          (parameter.name.starts-with call.argument-name)
              and not call.written-names.contains parameter.name
        if candidates.size != 1: return null
    else:
      is-block := call.argument-kind == EnclosingCall.ARGUMENT-BLOCK
      candidates = method.parameters.filter: | parameter/Parameter |
        not parameter.is-named and (is-block ? parameter.is-block : not parameter.is-block)
      index = call.argument-index
    if index >= candidates.size: return null
    return (SignatureRenderer.source-ordered-parameters method).index-of candidates[index]

  /**
  Builds the hover response for an element with the given $signature and
    $toitdoc.

  Returns null if there is nothing to show.
  */
  static hover-for_ --signature/string? --toitdoc/Contents? -> Hover?:
    chunks := []
    if signature: chunks.add "```toit\n$signature\n```"
    documentation := toitdoc-markdown_ toitdoc
    if documentation: chunks.add documentation
    if chunks.is-empty: return null
    return Hover --contents=(chunks.join "\n\n")

  /**
  Converts the given $toitdoc to markdown.

  Returns null if there is no documentation.
  */
  static toitdoc-markdown_ toitdoc/Contents? -> string?:
    if not toitdoc: return null
    visitor := ToitdocMarkdownVisitor
    visitor.visit-Contents toitdoc
    documentation := visitor.build
    return documentation == "" ? null : documentation

  static is-constructor_ element/any -> bool:
    if element is not Method: return false
    kind := (element as Method).kind
    return kind == Method.CONSTRUCTOR-KIND or kind == Method.FACTORY-KIND

  document-symbol params/DocumentSymbolParams -> List/*<DocumentSymbol>*/:
    uri := translator.canonicalize params.text-document.uri
    project-uri := documents_.project-uri-for --uri=uri --recompute
    analyzed-documents := documents_.analyzed-documents-for --project-uri=project-uri
    document := analyzed-documents.get --uri=uri
    if not (document and document.summary):
      scheduler_.run --id="document-symbol":
        analyze --project-uri=project-uri [uri] next-analysis-revision_++
      document = analyzed-documents.get-existing --uri=uri
      if not document.summary: return []
    content := content-for_ --uri=uri
    if not content: return []
    return document.summary.to-lsp-document-symbol content

  /**
  Returns the current content of the document with the given $uri.

  Uses the content of the editor if the document is open, and reads the file
    otherwise. Returns null, if the document doesn't exist.
  */
  content-for_ --uri/string -> string?:
    opened-document := documents_.get-opened --uri=uri
    if opened-document: return opened-document.content
    path := translator.to-path uri
    // The file might have been removed, be unreadable, or contain invalid
    // UTF-8 since it was analyzed.
    catch:
      if not file.is-file path: return null
      return (file.read-contents path).to-string
    return null

  /**
  Finds the symbols that match the query of the given $params.

  Only finds symbols in documents that have been analyzed. See
    $WorkspaceSymbolFinder.
  */
  workspace-symbol params/WorkspaceSymbolParams -> List/*<SymbolInformation>*/:
    // Editors send the request while the user is typing. The positions of a
    // summary are only valid for the content that was analyzed, so documents
    // with a pending analysis must be analyzed first.
    all-documents := {:}
    documents_.do-opened: | opened/OpenedDocument |
      project-uri := documents_.project-uri-for --uri=opened.uri
      all-documents[project-uri] = documents_.analyzed-documents-for --project-uri=project-uri
    ensure-opened-analyzed_ all-documents.values: | opened/OpenedDocument analyzed-documents/AnalyzedDocuments |
      analyzed-documents.project-uri == (documents_.project-uri-for --uri=opened.uri)
    // A document can be in multiple projects. Each document is only searched
    // once. Take the most recent summary, as the others can be out of date.
    summaries := {:}
    revisions := {:}
    documents_.all-project-uris.do: | project-uri/string |
      analyzed := documents_.analyzed-documents-for --project-uri=project-uri
      analyzed.do: | uri/string document/AnalyzedDocument |
        if document.summary and document.analysis-revision > (revisions.get uri --if-absent=: -1):
          summaries[uri] = document.summary
          revisions[uri] = document.analysis-revision
    sdk-uri/string? := null
    catch: sdk-uri = translator.to-uri sdk-path_
    return WorkspaceSymbolFinder.find params.query --summaries=summaries --sdk-uri=sdk-uri: | uri/string |
      content-for_ --uri=uri

  semantic-tokens params/SemanticTokensParams -> SemanticTokens:
    uri := translator.canonicalize params.text-document.uri
    project-uri := documents_.project-uri-for --uri=uri --recompute
    tokens := scheduler_.run --id="semantic-tokens":
      compiler_.semantic-tokens --project-uri=project-uri uri
    return SemanticTokens --data=tokens

  /**
  Computes the inlay hints for the requested range of a document.

  There are two kinds of hints:
  - the inferred types of local variables that were declared without a type, and
  - the names of the parameters that receive positional arguments.
  */
  inlay-hint params/InlayHintParams -> List:
    uri := translator.canonicalize params.text-document.uri
    project-uri := documents_.project-uri-for --uri=uri --recompute
    hints/List := scheduler_.run --id="inlay-hint":
      compiler_.inlay-hints --project-uri=project-uri uri
    range := params.range
    if not range: return hints
    return hints.filter: | hint/InlayHint |
      position := hint.position
      not is-before_ position range.start and not is-before_ range.end position

  /** Whether position $a is strictly before position $b. */
  static is-before_ a/Position b/Position -> bool:
    return a.line < b.line or (a.line == b.line and a.character < b.character)

  shutdown:
    // Do nothing yet.
    return null

  exit:
    on-idle-callbacks_.add (:: core.exit 0)
    task:: catch --trace:
      // Force an exit in case some request is not terminating.
      sleep --ms=1000
      core.exit 1

  report-idle:
    on-idle-callbacks_.add (:: connection_.send "toit/idle" null)

  /**
  Analyzes the given $uris and sends diagnostics to the client.

  Transitively analyzes all newly discovered files.

  Must be called from within a $CompilerScheduler.run action.
  */
  analyze uris/List revision/int?=null -> none:
    if uris.is-empty: return

    revision = revision or next-analysis-revision_++

    project-uris := {:}
    uris.do: |uri|
      project-uri := documents_.project-uri-for --uri=uri --recompute
      list := project-uris.get project-uri --init=:[]
      list.add uri
    analyze-projects_ project-uris revision

  /**
  Analyzes the documents in the given $project-uris.

  The $project-uris map goes from a project URI to the list of URIs that
    should be analyzed in that project. It is modified by this function.

  If the summary of a document changes, then the document is also analyzed
    in the other projects that contain it.
  */
  analyze-projects_ project-uris/Map revision/int -> none:
    changed-summary-documents := {}
    while true:
      old-changed-size := changed-summary-documents.size
      project-uris.do: |project-uri uris|
        changed-in-project := analyze uris --project-uri=project-uri revision
        changed-summary-documents.add-all changed-in-project
      if changed-summary-documents.size == old-changed-size: break
      // Do another run for changed summaries in other projects.
      project-uris.clear
      changed-summary-documents.do: | uri |
        project-uris-for-uri := documents_.project-uris-containing --uri=uri
        project-uris-for-uri.do: |document-project-uri|
          // No need to analyze, if that already happened.
          analyzed-documents := documents_.analyzed-documents-for --project-uri=document-project-uri
          document := analyzed-documents.get-existing --uri=uri
          if document.analysis-revision < revision:
            list := project-uris.get document-project-uri --init=:[]
            list.add uri

  analyze uris/List --project-uri/string? revision/int -> Set:
    analyzed-documents := documents_.analyzed-documents-for --project-uri=project-uri

    assert:
      uris.every: | uri |
        doc := analyzed-documents.get --uri=uri
        not doc or doc.analysis-revision < revision

    verbose: "Analyzing: $uris  ($revision) in $project-uri"

    analysis-result := compiler_.analyze --project-uri=project-uri uris
    if not analysis-result:
      verbose: "Analysis failed (no analysis result). ($revision)"
      return {} // Analysis didn't succeed. Don't bother with the result.

    summaries := analysis-result.summaries
    diagnostics-per-uri := analysis-result.diagnostics
    // We can't send diagnostics without position to the client, but we can use it
    // to guess why a compilation failed.
    diagnostics-without-position := analysis-result.diagnostics-without-position

    if summaries == null:
      // If the diagnostics without position isn't empty, and contains something for a uri, we
      // assume that there was a problem reading the file.
      uris.do: |uri|
        entry-path := translator.to-path uri
        probably-entry-problem := diagnostics-per-uri.is-empty and
            diagnostics-without-position.any: it.contains entry-path
        if probably-entry-problem:
          document := documents_.get-opened --uri=uri
          if document:
            // This should not happen.
            // TODO(florian): report to client and log (potentially creating repro).
          if file.is-file entry-path:
            // TODO(florian): report to client and log (potentially creating repro).
          // Either way: delete the entry.
          documents_.delete --uri=uri
      // Don't use the analysis result.
      return {}

    // Documents for which the summary changed.
    changed-summary-documents := {}
    // Documents that need to be analyzed as a result of the changes.
    documents-needing-analysis/Set? := null
    // Applying the result and reporting diagnostics must not be interrupted
    // by a cancelation of the request, or the bookkeeping ends up
    // half-applied.
    critical-do:
      // Documents for which we want to report diagnostics.
      report-diagnostics-documents := {}

      // Always report diagnostics for the given uris, unless there is a more recent
      // analysis already, or if the document has been updated in the meantime.
      uris.do: | uri |
        doc := analyzed-documents.get-or-create --uri=uri
        opened-doc := documents_.get-opened --uri=uri
        content-revision := opened-doc ? opened-doc.revision : -1
        if not doc.analysis-revision >= revision and not content-revision > revision:
          report-diagnostics-documents.add uri

      summaries.do: |summary-uri summary|
        assert: summary != null
        opened := documents_.get-opened --uri=summary-uri
        content-revision := opened ? opened.revision : -1
        update-result := analyzed-documents.update-document-after-analysis
            --uri=summary-uri
            --analysis-revision=revision
            --content-revision=content-revision
            --summary=summary
        has-changed-summary := (update-result & AnalyzedDocuments.SUMMARY-CHANGED-EXTERNALLY-BIT) != 0
        first-analysis-after-content-change :=
            (update-result & AnalyzedDocuments.FIRST-ANALYSIS-AFTER-CONTENT-CHANGE-BIT) != 0

        // If the summary has changed, it either means that:
        //  - this was one of the $uris that was analyzed
        //  - the $summary_uri depends on one of the $uris (but was also reachable from them)
        //  - the $summary_uri (or one of its dependencies) was changed. This could be because
        //    of a change on disk, or because of a `did_change` call. In the latter case,
        //    there would still be another analysis running, but this one completed earlier.
        if has-changed-summary:
          changed-summary-documents.add summary-uri
        if has-changed-summary or first-analysis-after-content-change:
          report-diagnostics-documents.add summary-uri
        dep-document := analyzed-documents.get-existing --uri=summary-uri
        request-revision := dep-document.analysis-requested-by-revision
        if request-revision != -1 and request-revision < revision:
          report-diagnostics-documents.add summary-uri

      // All reverse dependencies of changed documents need to have their diagnostics printed.
      // We add all transitive dependencies, as it's hard to track implicit exports.
      // For example, the return type of a method, requires all users of the method
      //   to check whether a member call of the result is now allowed or not.
      //   Say class 'A' in lib1 has a method 'foo' that is changed to take an additional parameter.
      //   Say lib2 imports lib1 and return an 'A' from its 'bar' method.
      //   Say lib3 imports lib2 and calls `bar.foo`. This call needs a diagnostic change, since
      //     the 'foo' method now requires an additional parameter.
      //
      // This can happen multiple layers down.
      // Note that we do this only if the summary of the initial file changes. As such, we
      //   usually don't analyze everything.
      //
      // We will also remove files that are in a different project-root. During the
      //   reverse dependency creation we add them (so we don't end up in an infinite
      //   recursion), but they will be removed just afterwards.
      changed-summary-documents.do:
        document := analyzed-documents.get-existing --uri=it
        add-transitive-reverse-deps_
            --analyzed=analyzed-documents
            --start-uris=document.reverse-deps
            --result=report-diagnostics-documents

      // Remove the documents that are not in the same project-root, or are in
      // .packages (assuming we don't want them).
      should-report-package-diagnostics := settings_.should-report-package-diagnostics
      report-diagnostics-documents.filter --in-place: | uri/string |
        document-project-uri := documents_.project-uri-for --uri=uri
        if document-project-uri != project-uri: continue.filter false
        if not should-report-package-diagnostics and is-inside-dot-packages --uri=uri:
          // Only report diagnostics for package files if they are open.
          if not documents_.get-opened --uri=uri:
            continue.filter false
        true

      // Send the diagnostics we have to the client.
      report-diagnostics-documents.do: |uri|
        document := analyzed-documents.get-existing --uri=uri
        request-revision := document.analysis-requested-by-revision
        was-analyzed := summaries.contains uri
        if was-analyzed:
          diagnostics := diagnostics-per-uri.get uri --if-absent=: []
          send-diagnostics (PushDiagnosticsParams --uri=uri --diagnostics=diagnostics)
          if request-revision != -1 and request-revision < revision:
            // Mark the request as done.
            document.analysis-requested-by-revision = -1
        else if request-revision < revision:
          document.analysis-requested-by-revision = revision

      // Local lambda that returns whether a document needs analysis.
      needs-analysis := : |uri|
        document := analyzed-documents.get-existing --uri=uri
        up-to-date := document.analysis-revision >= revision
        opened := documents_.get-opened --uri=uri
        content-revision := opened ? opened.revision : -1
        will-be-analyzed := content-revision > revision
        not up-to-date and not will-be-analyzed

      // See which documents need to be analyzed as a result of changes.
      documents-needing-analysis = report-diagnostics-documents.filter --in-place: // Reuse the set.
        needs-analysis.call it

    if not documents-needing-analysis.is-empty:
      // It's highly unlikely that a reverse dependency changes its summary as a result
      // of a change in a dependency. However, this can easily change with language
      // extensions. As such, we just add the result of the recursive call to our result.
      rev-dep-result := analyze (List.from documents-needing-analysis) revision --project-uri=project-uri
      changed-summary-documents.add-all rev-dep-result

    return changed-summary-documents

  /**
  Builds a SelectionRange linked-list from a flat list of ranges.

  The ranges must be ordered innermost-first.
  Returns a nested map structure where each entry has a "range" and
    optionally a "parent" pointing to the next larger range.
  */
  static build-selection-range_ ranges/List -> Map:
    result/Map? := null
    // Fold from outermost to innermost to build the parent chain.
    for i := ranges.size - 1; i >= 0; i--:
      entry := {:}
      entry["range"] = ranges[i].map_
      if result: entry["parent"] = result
      result = entry
    return result

  send-diagnostics params/PushDiagnosticsParams -> none:
    connection_.send "textDocument/publishDiagnostics" params

  /**
  Asks the client for the settings of this server.

  Returns an empty map if the client doesn't have any settings for this
    server.
  Returns null if the client didn't answer with a configuration.
  */
  request-settings -> Map?:
    params := ConfigurationParams --items= [ConfigurationItem --section=SETTINGS-SECTION]
    configuration := connection_.request "workspace/configuration" params
    // We only requested one configuration, but it still comes in a list.
    // An error response is a map.
    if configuration is not List or configuration.is-empty: return null
    settings := configuration[0]
    // If the client doesn't have the requested section, the content of the
    // configuration is `null`.
    if settings == null: return {:}
    return settings is Map ? settings : null

  send-log-message msg/string -> none:
    connection_.send "window/logMessage" {"type": 4, "message": msg}

  send-show-message msg --type/int=3 -> none:
    connection_.send "window/showMessage" {"type": type, "message": msg}

  static repro-counter_ := 0
  compute-repro-path_ -> string:
    repro-dir := settings_.repro-dir
    repro-prefix := "$repro-dir/repro"
    if not file.is-directory repro-dir:
      if file.is-file repro-dir:
        send-show-message "Repro-dir exists and is not a directory: $repro-dir"
        // Don't overwrite the existing file.
        // We have a loop just below to find the name of the next non-existing path.
        repro-prefix = "/tmp/lsp_repro"
      else:
        directory.mkdir repro-dir
    repro-path := ""
    while true:
      repro-path = "$(repro-prefix)_$(Time.monotonic-us)-$(repro-counter_++).tar"
      if not (file.is-file repro-path or file.is-directory repro-path): break
    return repro-path

  reset-crash-rate-limit: last-crash-report-time_ = null

  compiler-path_ -> string:
    return toit-path-override_ or settings_.toit-compiler-path

  sdk-path_ -> string:
    // We can't access a setting while reading settings (the Setting class is a
    // monitor). Read the compiler_path first.
    compiler-path := compiler-path_
    return settings_.sdk-path compiler-path

  compiler_ -> Compiler:
    compiler-path := compiler-path_
    sdk-path := sdk-path_
    timeout-ms := settings_.timeout-ms

    // Rate limit crash reporting.
    is-rate-limited := false
    if last-crash-report-time_:
      current-us := Time.monotonic-us
      CRASH-LIMIT-US ::= CRASH-REPORT-RATE-LIMIT-MS * 1_000
      is-rate-limited = (Time.monotonic-us - last-crash-report-time_) <= CRASH-LIMIT-US

    should-write-repro := settings_.should-write-repro

    protocol := FileServerProtocol.local compiler-path sdk-path documents_

    compiler := null  // Let the 'compiler' local be visible in the lambda expression below.
    compiler = Compiler compiler-path timeout-ms
        --protocol=protocol
        --on-error=:: |message|
          if is-rate-limited:
            // Do nothing
          else if should-write-repro:
            // We are using the same flag to send a more visible message.
            send-show-message message
          else:
            send-log-message message
        --on-crash=:: |compiler-flags compiler-input signal protocol|
          if is-rate-limited:
            // Do nothing.
          else if should-write-repro:
            repro-path := compute-repro-path_
            write-repro
                --repro-path=repro-path
                --compiler-flags=compiler-flags
                --compiler-input=compiler-input
                --info=signal
                --protocol=protocol
                --cwd-path=root-uri_ and (translator.to-path root-uri_)
                --include-sdk
            send-show-message "Compiler crashed. Repro created: $repro-path"
          else:
            send-log-message "Compiler crashed with signal $signal"
          last-crash-report-time_ = Time.monotonic-us
    return compiler

main args -> none:
  parser := cli.Command "server"
      --rest=[
          cli.Option "toit-path-override",
      ]
      --options=[
          cli.Flag "verbose" --default=false,
      ]
      --run=:: | invocation/cli.Invocation |
        toit-path-override := invocation["toit-path-override"]
        is-verbose = invocation["verbose"]
        main --toit-path-override=toit-path-override
  parser.run args

main --toit-path-override/string?:
  in-pipe  := pipe.stdin
  out-pipe := pipe.stdout

  // Generally, this flag is not used, as the extension has a way to log
  // output anyway.
  should-log := false
  reader/io.Reader := ?
  writer/io.Writer := ?
  if should-log:
    time := Time.now.stringify
    log-in-file := file.Stream "/tmp/lsp_in-$(time).log" file.CREAT | file.WRONLY 0x1ff
    log-out-file := file.Stream "/tmp/lsp_out-$(time).log" file.CREAT | file.WRONLY 0x1ff
    //log_in_file  := file.Stream "/tmp/lsp.log" file.CREAT | file.WRONLY 0x1ff
    //log_out_file := log_in_file
    reader = (LoggingIO log-in-file in-pipe).in
    writer = (LoggingIO log-out-file out-pipe).out
  else:
    reader = io.Reader.adapt in-pipe
    writer = io.Writer.adapt out-pipe

  rpc-connection := RpcConnection reader writer

  server := LspServer rpc-connection toit-path-override
  server.run

/**
A method that is shown as one of the signatures of a call.
*/
class Overload_:
  method / Method
  /** The class that contains the $method, or null if it is a toplevel function. */
  holder / Class?

  constructor .method .holder:

/**
The files of the declarations that the items of a completion response
  refer to.
*/
class CompletionTable_:
  project-uri / string
  /** The paths of the files, in the format of the compiler. */
  paths / List

  constructor --.project-uri --.paths:

compute-summaries --uris/List --toit/string --sdk-path -> Documents:
  sdk-uri := translator.to-uri sdk-path

  in-pipe := FakePipe
  out-pipe := FakePipe
  drain-task := task --background::
    // We are not interested in whatever the server tries to send.
    out-pipe.in.drain
  rpc-connection := RpcConnection in-pipe.in out-pipe.out

  server := LspServer rpc-connection toit

  root-uri/string? := translator.to-uri directory.cwd
  initialize-params := InitializeParams --root-uri=root-uri --capabilities=(ClientCapabilities)
  server.initialize initialize-params
  server.initialized
  server.set-sdk-path sdk-path
  server.set-toit toit
  server.set-timeout-ms 0  // No timeout.

  server.analyze-many { "uris": uris }

  server.shutdown
  drain-task.cancel

  return server.documents_
