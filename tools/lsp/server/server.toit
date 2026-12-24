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
import .summary show Class Method Module
import .toitdoc-markdown show ToitdocMarkdownVisitor

DEFAULT-SETTINGS /Map ::= {:}
DEFAULT-TIMEOUT-MS ::= 10_000
DEFAULT-MAX-CONCURRENT-COMPILERS ::= 4
DEFAULT-ANALYSIS-DEBOUNCE-MS ::= 250
DEFAULT-REPRO-DIR ::= "/tmp/lsp_repros"
CRASH-REPORT-RATE-LIMIT-MS ::= 30_000

/**
The settings for this server.

This class is a monitor so that the $replace function blocks other method accesses
  until the replacement is done.
*/
monitor Settings:
  map_ /Map := DEFAULT-SETTINGS

  get_ key [--if-absent]:
    return map_.get key --if-absent=if-absent

  // While the new values are fetched, all other requests to the settings are blocked.
  replace [b] -> none:
    replacement-map := b.call map_
    // The client is allowed to return `null` if it doesn't have
    // any configuration for the settings we requested.
    if replacement-map: map_ = replacement-map

  replace new-map/Map -> none: map_ = new-map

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
  client-supports-completion-range_ := false

  /// The settings from the client (or, if not supported, default settings).
  settings_ /Settings := Settings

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
        "textDocument/didOpen":    (:: did-open   (DidOpenTextDocumentParams   it)),
        "textDocument/didChange":  (:: did-change (DidChangeTextDocumentParams it)),
        "textDocument/didSave":    (:: did-save   (DidSaveTextDocumentParams   it)),
        "textDocument/didClose":   (:: did-close  (DidCloseTextDocumentParams  it)),
        "textDocument/completion": (:: completion (CompletionParams it )),
        "textDocument/definition": (:: goto-definition (TextDocumentPositionParams it)),
        "textDocument/rename":     (:: rename (RenameParams it)),
        "textDocument/prepareRename": (:: prepare-rename (TextDocumentPositionParams it)),
        "textDocument/hover":      (:: hover      (TextDocumentPositionParams  it)),
        "textDocument/documentSymbol": (:: document-symbol (DocumentSymbolParams it)),
        "textDocument/semanticTokens/full": (:: semantic-tokens (SemanticTokensParams it)),
        "textDocument/selectionRange": (:: selection-range it),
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
    client-supports-completion-range_ = capabilities.text-document and
        capabilities.text-document.completion and
        capabilities.text-document.completion.completion-list and
        capabilities.text-document.completion.completion-list.item-defaults and
        capabilities.text-document.completion.completion-list.item-defaults.contains "editRange"
    root-uri_ = params.root-uri
    // Process experimental features, some implemented by us.
    if params.capabilities.experimental:
      if params.capabilities.experimental.ubjson-rpc: connection_.enable-ubjson

    server-capabilities := ServerCapabilities
        --completion-provider=CompletionOptions
            --no-resolve-provider
            --trigger-characters=[".", "-", "\$"]
        --definition-provider
        --hover-provider
        --document-symbol-provider
        --text-document-sync= TextDocumentSyncOptions
            --open-close
            --change=TextDocumentSyncKind.full
            --save=SaveOptions --no-include-text
        --semantic-tokens-provider=SemanticTokensOptions
            --legend=SemanticTokensLegend
                --token-types=Compiler.SEMANTIC-TOKEN-TYPES
                --token-modifiers=Compiler.SEMANTIC-TOKEN-MODIFIERS
            --no-range
            --full  // Or should it be '{ "delta": false }' ?
        --experimental=Experimental --ubjson-rpc
        --rename-provider=RenameOptions true
        --selection-range-provider

    return InitializationResult server-capabilities

  initialized -> none:
    // Get the settings, in case the client supports configuration. (Otherwise they are already filled
    //   with default values).
    if client-supports-configuration_:
      settings_.replace: request-settings
      // Client configurations can only make the output verbose, but not disable it,
      //   if it was given by command-line.
      is-verbose = is-verbose or settings_.is-verbose
      scheduler_.max-concurrent = settings_.max-concurrent-compilers
      scheduler_.debounce-ms = settings_.analysis-debounce-ms
    // TODO(florian): register DidChangeConfigurationNotification.type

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
    has-unsaved-changes := has-unsaved-changes_ uri
    documents_.did-close --uri=uri
    if not settings_.should-report-package-diagnostics and is-inside-dot-packages --uri=uri:
      // Emit an empty diagnostics for this file, in case it had diagnostics before.
      send-diagnostics (PushDiagnosticsParams --uri=uri --diagnostics=[])
    if has-unsaved-changes:
      // The unsaved content is gone. Go back to the content on disk.
      scheduler_.run --id="analysis": analyze-discarded_ uri

  has-unsaved-changes_ uri/string -> bool:
    opened-document := documents_.get-opened --uri=uri
    if not opened-document: return false
    path := translator.to-path uri
    if not file.is-file path: return true
    return (file.read-contents path) != opened-document.content.to-byte-array

  /**
  Updates the diagnostics after the unsaved content of $uri was discarded.
  */
  analyze-discarded_ uri/string -> none:
    // The document might have been opened again in the meantime.
    if documents_.get-opened --uri=uri: return
    if file.is-file (translator.to-path uri):
      analyze [uri]
      return
    // The document was never saved.
    importing := {}
    documents_.all-project-uris.do: | project-uri/string |
      document := (documents_.analyzed-documents-for --project-uri=project-uri).get --uri=uri
      if document: importing.add-all document.reverse-deps
    importing.remove uri
    documents_.delete --uri=uri
    send-diagnostics (PushDiagnosticsParams --uri=uri --diagnostics=[])
    analyze (List.from importing)

  did-save params/DidSaveTextDocumentParams -> none:
    uri := translator.canonicalize params.text-document.uri
    // No need to validate, since we should have gotten a `did_change` before
    //   any save (if the document was dirty).
    documents_.did-save --uri=uri

  did-change params/DidChangeTextDocumentParams -> none:
    document := params.text-document
    changes  := params.content-changes
    uri := translator.canonicalize document.uri
    changes.do:
      assert: it.range == null  // We only support full-file updates for now.
      // We are calling `analyze` just after updating the document.
      // The next analysis-revision is thus the one where the new content has been
      //   taken into account.
      documents_.did-change --uri=uri it.text next-analysis-revision_
    // Editors send a change for every keystroke. Let the scheduler decide
    // when to analyze and batch the changed documents into one run.
    scheduler_.schedule --id="analysis" --arg=uri:: | uris/List |
      analyze uris

  completion params/CompletionParams -> any: // Either a List/*<CompletionItem>*/ or a $CompletionList.
    uri := translator.canonicalize params.text-document.uri
    project-uri := documents_.project-uri-for --uri=uri --recompute
    scheduler_.run --id="completion":
      compiler_.complete --project-uri=project-uri uri params.position.line params.position.character:
        | prefix/string edit-range/Range? completions/List |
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

  // TODO(florian): The specification supports a list of locations, or Locationlinks..
  // For now just returns one location.
  goto-definition params/TextDocumentPositionParams -> List/*<Location>*/:
    uri := translator.canonicalize params.text-document.uri
    project-uri := documents_.project-uri-for --uri=uri --recompute
    return scheduler_.run --id="goto-definition":
      compiler_.goto-definition --project-uri=project-uri uri params.position.line params.position.character

  rename params/RenameParams -> any:
    uri := translator.canonicalize params.text-document.uri
    project-uri := documents_.project-uri-for --uri=uri --recompute
    new-name := params.new-name

    // Find all compilation entry points that include this file in their
    // import graph. This is necessary for cross-file rename: when the
    // cursor is in a dependency file, we must compile from the importing
    // ("root") files to discover references in those files.
    entry-uris := compilation-entry-points-for_ --project-uri=project-uri --target-uri=uri

    // Collect references from all entry points, deduplicating locations
    // that appear in multiple compilations (e.g., the definition in
    // a shared dependency file).
    all-references := []
    seen := {}
    scheduler_.run --id="rename":
      entry-uris.do: | entry-uri |
        references := compiler_.find-references
            --project-uri=project-uri
            --entry-uri=entry-uri
            uri
            params.position.line
            params.position.character
        references.do: | location/Location |
          key := "$location.uri:$(location.range.start.line):$(location.range.start.character):$(location.range.end.line):$(location.range.end.character)"
          if not seen.contains key:
            seen.add key
            all-references.add location

    if all-references.is-empty: return null
    // Group TextEdits by URI.
    changes := {:}
    all-references.do: | location/Location |
      edits := changes.get location.uri --init=: []
      edits.add (TextEdit --range=location.range --new-text=new-name)
    return WorkspaceEdit --changes=changes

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
  */
  add-transitive-reverse-deps_ --analyzed/AnalyzedDocuments --start-uris/Collection --result/Set -> none:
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
        if not result.contains dep-uri:
          result.add dep-uri
          queue.add dep-uri

  /**
  Finds the minimal set of compilation entry points that together cover all
    files which transitively import $target-uri.

  When the cursor is in a dependency file, the compiler must be invoked from
    the importing ("root") files to discover call-site references in those
    files. This method uses $add-transitive-reverse-deps_ to walk the
    reverse-dependency graph upward from $target-uri to find those roots.

  If $target-uri has no reverse dependencies (i.e., it is itself a top-level
    entry point), the result is a list containing just $target-uri.
  */
  compilation-entry-points-for_ --project-uri/string --target-uri/string -> List:
    analyzed := documents_.analyzed-documents-for --project-uri=project-uri

    // Collect the transitive closure of files that import the target, walking
    // up through reverse dependencies.
    closure := {}
    add-transitive-reverse-deps_ --analyzed=analyzed --start-uris=[target-uri] --result=closure

    // Among the closure, find roots — files not imported by any other file
    // in the closure. These are the minimal compilation entry points.
    imported := {}
    closure.do: | closure-uri |
      document := analyzed.get --uri=closure-uri
      if document and document.summary:
        document.summary.dependencies.do: | dep-uri |
          if closure.contains dep-uri:
            imported.add dep-uri

    roots := []
    closure.do: | closure-uri |
      if not imported.contains closure-uri:
        roots.add closure-uri

    if roots.is-empty: return [ target-uri ]
    return roots

  hover params/TextDocumentPositionParams -> Hover?:
    uri := translator.canonicalize params.text-document.uri
    project-uri := documents_.project-uri-for --uri=uri --recompute

    definition := scheduler_.run --id="hover":
      compiler_.hover --project-uri=project-uri uri params.position.line params.position.character
    if not definition: return null

    if definition.text:
      return Hover --contents=definition.text

    analyzed-documents := documents_.analyzed-documents-for --project-uri=project-uri
    element-uri := translator.to-uri definition.path --from-compiler

    document := analyzed-documents.get --uri=element-uri
    if not document or not document.summary: return null

    element := ?
    if definition.start == 0 and definition.end == 0:
      element = document.summary
    else:
      element = document.summary.element-at --start=definition.start --end=definition.end
    if not element: return null

    toitdoc := element.toitdoc
    if not toitdoc and is-constructor_ element:
      // Undocumented constructors show the documentation of their class.
      klass := class-of_ element --module=document.summary
      if klass: toitdoc = klass.toitdoc
    if not toitdoc: return null

    visitor := ToitdocMarkdownVisitor
    visitor.visit-Contents toitdoc
    return Hover --contents=visitor.build

  static is-constructor_ element/any -> bool:
    if element is not Method: return false
    kind := (element as Method).kind
    return kind == Method.CONSTRUCTOR-KIND or kind == Method.FACTORY-KIND

  /**
  Returns the class of the $module that declares the given constructor or
    factory $element.

  Named constructors and factories are in the statics of the class.
  */
  static class-of_ element/Method --module/Module -> Class?:
    module.classes.do: | klass/Class |
      if klass.constructors.contains element
          or klass.factories.contains element
          or klass.statics.contains element:
        return klass
    return null

  document-symbol params/DocumentSymbolParams -> List/*<DocumentSymbol>*/:
    uri := translator.canonicalize params.text-document.uri
    project-uri := documents_.project-uri-for --uri=uri --recompute
    analyzed-documents := documents_.analyzed-documents-for --project-uri=project-uri
    document := analyzed-documents.get --uri=uri
    // The positions of the summary are only correct for the content that was analyzed.
    if not (document and document.summary) or
        document.analysis-revision < (documents_.content-revision --uri=uri):
      scheduler_.run --id="document-symbol": analyze [uri]
      document = analyzed-documents.get --uri=uri
      if not (document and document.summary): return []
    opened-document := documents_.get-opened --uri=uri
    content/string? := null
    if opened-document:
      content = opened-document.content
    else:
      path := translator.to-path uri
      if file.is-file path:
        content = (file.read-contents path).to-string
    if not content: return []
    return document.summary.to-lsp-document-symbol content

  semantic-tokens params/SemanticTokensParams -> SemanticTokens:
    uri := translator.canonicalize params.text-document.uri
    project-uri := documents_.project-uri-for --uri=uri --recompute
    tokens := scheduler_.run --id="semantic-tokens":
      compiler_.semantic-tokens --project-uri=project-uri uri
    return SemanticTokens --data=tokens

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
      remaining := []
      uris.do: |uri|
        // The compiler reports its own form of the path, which is different on Windows.
        entry-path := translator.to-path uri --to-compiler
        probably-entry-problem := diagnostics-per-uri.is-empty and
            diagnostics-without-position.any: it.contains entry-path
        if probably-entry-problem:
          if (documents_.content-revision --uri=uri) >= revision:
            // The document was opened after this analysis had started. There is
            // already another analysis for it, and its content must not be lost.
            continue.do
          document := documents_.get-opened --uri=uri
          if document:
            // This should not happen.
            // TODO(florian): report to client and log (potentially creating repro).
          if file.is-file (translator.to-path uri):
            // TODO(florian): report to client and log (potentially creating repro).
          // Either way: delete the entry.
          documents_.delete --uri=uri
        else:
          remaining.add uri
      if remaining.is-empty or remaining.size == uris.size: return {}
      // The compiler gives up if it can't read one of the files. Analyze the others.
      return analyze remaining --project-uri=project-uri revision

    has-new-document := uris.any: | uri/string |
      document := analyzed-documents.get --uri=uri
      summaries.contains uri and not (document and document.summary)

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
        // Ignore outdated results.
        if dep-document.analysis-revision == revision:
          diagnostics/List := diagnostics-per-uri.get summary-uri --if-absent=: []
          dep-document.has-errors = diagnostics.any: | diagnostic/Diagnostic |
            diagnostic.severity == DiagnosticSeverity.error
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

      // The new document might be the target of an import that couldn't be resolved.
      // These imports aren't in the dependencies.
      if has-new-document:
        report-diagnostics-documents.add-all analyzed-documents.uris-with-errors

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

  request-settings -> Map?:
    params := ConfigurationParams --items= [ConfigurationItem --section="toitLanguageServer"]
    configuration := connection_.request "workspace/configuration" params
    // If the client doesn't have the the requested section, the content of the
    // configuration might be `null`.
    return configuration[0]  // We only requested one configuration, but it still comes in a list.

  send-log-message msg/string -> none:
    connection_.send "window/logMessage" {"type": 4, "message": msg}

  send-show-message msg -> none:
    connection_.send "window/showMessage" {"type": 3, "message": msg}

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
