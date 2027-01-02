// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import .lsp-client show LspClient run-client-test
import ...tools.lsp.server.protocol.message show ResponseError ErrorCodes
import ...tools.lsp.server.file_server show sdk-path-from-compiler
import expect show *
import host.directory
import monitor

SETTINGS-KEY ::= "someConfig"
REGISTRATION-METHOD ::= "client/registerCapability"
CONFIGURATION-METHOD ::= "workspace/configuration"
SHOW-MESSAGE-METHOD ::= "window/showMessage"
LOG-MESSAGE-METHOD ::= "window/logMessage"
TIMEOUT-MS ::= 120_000

main args:
  // A client that lets the server fetch the configuration.
  registrations := []
  run-client-test args
      --pre-initialize=: | client/LspClient initialize-params/Map |
        client.configuration[SETTINGS-KEY] = "initial"
        client.configuration["reportPackageDiagnostics"] = true
        initialize-params["capabilities"]["workspace"]["didChangeConfiguration"] = {
          "dynamicRegistration": true,
        }
        client.install-handler REGISTRATION-METHOD:: | params/Map |
          registrations.add-all params["registrations"]
          null:
    test-pull it registrations
    test-invalid it
    test-missing-section it
    test-error-reply it
    test-slow-client it
    test-takes-effect it
    test-refreshes-diagnostics it
    test-path-change-is-logged it

  // A client that sends the configuration to the server.
  run-client-test args --no-supports-config --pre-initialize=(: null):
    test-push it

  // A client that starts with a broken configuration.
  registrations = []
  messages := []
  run-client-test args
      --pre-initialize=: | client/LspClient initialize-params/Map |
        client.configuration["maxConcurrentCompilers"] = "four"
        client.configuration["timeoutMs"] = "10000"
        initialize-params["capabilities"]["workspace"]["didChangeConfiguration"] = {
          "dynamicRegistration": true,
        }
        client.install-handler REGISTRATION-METHOD:: | params/Map |
          registrations.add-all params["registrations"]
          null
        client.install-handler SHOW-MESSAGE-METHOD:: | params/Map |
          messages.add params["message"]
          null:
    test-invalid-at-startup it registrations messages

/**
Checks that the server can still use the compiler.

Opens a document with an error and expects a diagnostic for it.
*/
expect-compiler-works client/LspClient -> none:
  path := "$directory.cwd/config-change-non-existing.toit"
  client.send-did-open --path=path --text="main:\n  unresolved-function\n"
  diagnostics := client.diagnostics-for --path=path
  expect-equals 1 diagnostics.size
  client.send-did-close --path=path

test-pull client/LspClient registrations/List:
  // Open a document first, so that the server has time to fetch the config from the client.
  // Otherwise we end up in some sort of race condition.
  client.send-did-open --uri="untitled:Untitled0" --text=""

  // The server asked to be notified of configuration changes.
  expect-equals 1 registrations.size
  expect-equals "workspace/didChangeConfiguration" registrations[0]["method"]
  expect-equals "toitLanguageServer" registrations[0]["registerOptions"]["section"]

  settings := client.send-request "toit/settings" null
  expect-equals "initial" settings[SETTINGS-KEY]

  // Without notification the server doesn't know that the configuration changed.
  client.configuration[SETTINGS-KEY] = "changed"
  settings = client.send-request "toit/settings" null
  expect-equals "initial" settings[SETTINGS-KEY]

  // The server fetches the new configuration when it is notified. It ignores
  // the settings that are sent with the notification.
  client.send-did-change-configuration {
    "toitLanguageServer": { SETTINGS-KEY: "ignored" },
  }
  settings = client.send-request "toit/settings" null
  expect-equals "changed" settings[SETTINGS-KEY]

  client.configuration.remove SETTINGS-KEY
  client.send-did-change-configuration null
  settings = client.send-request "toit/settings" null
  expect (not settings.contains SETTINGS-KEY)

/**
Tests that values of the wrong type are dropped, and that the server
  keeps working.
*/
test-invalid client/LspClient:
  messages := []
  client.install-handler SHOW-MESSAGE-METHOD:: | params/Map |
    messages.add params["message"]
    null

  valid := client.configuration.copy
  client.configuration["timeoutMs"] = "10000"
  client.configuration["maxConcurrentCompilers"] = "four"
  client.configuration["verbose"] = 1
  // Integral floating-point numbers are fine for integer settings.
  client.configuration["analysisDebounceMs"] = 0.0
  client.configuration[SETTINGS-KEY] = 499
  client.send-did-change-configuration null

  settings := client.send-request "toit/settings" null
  ["timeoutMs", "maxConcurrentCompilers", "verbose"].do: | key/string |
    expect (not settings.contains key)
    expect-equals 1 (messages.filter: it.contains "toitLanguageServer.$key").size
  expect-equals 3 messages.size
  expect (settings["analysisDebounceMs"] is int)
  expect-equals 0 settings["analysisDebounceMs"]
  // Settings the server doesn't know aren't checked.
  expect-equals 499 settings[SETTINGS-KEY]

  expect-compiler-works client

  // The user is only told once about a bad value.
  client.send-did-change-configuration null
  expect-equals 3 messages.size
  client.configuration["timeoutMs"] = 3.5
  client.send-did-change-configuration null
  expect-equals 4 messages.size
  expect (messages.last.contains "toitLanguageServer.timeoutMs")
  expect (messages.last.contains "int")

  client.configuration.clear
  valid.do: | key value | client.configuration[key] = value
  client.send-did-change-configuration null
  expect-equals 4 messages.size
  settings = client.send-request "toit/settings" null
  expect-equals valid["timeoutMs"] settings["timeoutMs"]
  expect (not settings.contains SETTINGS-KEY)

  client.install-handler SHOW-MESSAGE-METHOD null

/** Tests that the settings are reset when the client doesn't have any. */
test-missing-section client/LspClient:
  client.configuration[SETTINGS-KEY] = "to-be-removed"
  client.send-did-change-configuration null
  settings := client.send-request "toit/settings" null
  expect-equals "to-be-removed" settings[SETTINGS-KEY]

  client.install-handler CONFIGURATION-METHOD:: [null]
  client.send-did-change-configuration null
  settings = client.send-request "toit/settings" null
  expect settings.is-empty

  client.install-handler CONFIGURATION-METHOD null
  client.configuration.remove SETTINGS-KEY
  client.send-did-change-configuration null
  settings = client.send-request "toit/settings" null
  expect-equals client.configuration["toitPath"] settings["toitPath"]

/**
Tests that the settings survive a client that fails to provide its
  configuration.
*/
test-error-reply client/LspClient:
  client.install-handler CONFIGURATION-METHOD::
    ResponseError --code=ErrorCodes.internal-error --message="No configuration"

  // Without settings in the notification, the old ones are kept.
  client.send-did-change-configuration null
  settings := client.send-request "toit/settings" null
  expect-equals client.configuration["toitPath"] settings["toitPath"]
  client.send-did-change-configuration {:}
  settings = client.send-request "toit/settings" null
  expect-equals client.configuration["toitPath"] settings["toitPath"]

  // The settings of the notification are used when the server can't fetch them.
  pushed := client.configuration.copy
  pushed[SETTINGS-KEY] = "pushed"
  client.send-did-change-configuration { "toitLanguageServer": pushed }
  settings = client.send-request "toit/settings" null
  expect-equals "pushed" settings[SETTINGS-KEY]
  expect-compiler-works client

  // Malformed answers are treated like errors.
  client.install-handler CONFIGURATION-METHOD:: ["not a map"]
  client.send-did-change-configuration null
  settings = client.send-request "toit/settings" null
  expect-equals "pushed" settings[SETTINGS-KEY]

  client.install-handler CONFIGURATION-METHOD null
  client.send-did-change-configuration null
  settings = client.send-request "toit/settings" null
  expect (not settings.contains SETTINGS-KEY)

/**
Tests that a client that takes its time to answer doesn't block the
  server, and that a late answer doesn't replace newer settings.
*/
test-slow-client client/LspClient:
  latch := monitor.Latch
  calls := 0
  client.install-handler CONFIGURATION-METHOD::
    calls++
    configuration := client.configuration.copy
    if calls == 1:
      configuration[SETTINGS-KEY] = "first"
      latch.get
    else:
      configuration[SETTINGS-KEY] = "second"
    [configuration]

  // The server doesn't become idle before the first request is answered.
  client.always-wait-for-idle = false
  try:
    with-timeout --ms=TIMEOUT-MS:
      client.send-did-change-configuration null
      while calls < 1: sleep --ms=10
      client.send-did-change-configuration null
      while true:
        settings := client.send-request "toit/settings" null
        if (settings.get SETTINGS-KEY) == "second": break
        sleep --ms=10

      // The compiler can be used while the server waits for the client.
      path := "$directory.cwd/config-change-non-existing.toit"
      client.send-did-open --path=path --text="main:\n  print 499\n"
      hover := client.send-hover-request --path=path 1 3
      expect-not-null hover
      client.send-did-close --path=path
  finally:
    latch.set true
    client.always-wait-for-idle = true
  client.wait-for-idle

  // The answer to the first request arrived after the one for the second.
  settings := client.send-request "toit/settings" null
  expect-equals "second" settings[SETTINGS-KEY]

  client.install-handler CONFIGURATION-METHOD null
  client.send-did-change-configuration null
  settings = client.send-request "toit/settings" null
  expect (not settings.contains SETTINGS-KEY)

/** Tests that a changed setting is used by the server. */
test-takes-effect client/LspClient:
  foo-path := "$directory.cwd/package-warnings/foo.toit"
  pkg1-path := "$directory.cwd/package-warnings/.packages/pkg1/src/pkg1.toit"

  // The diagnostics of packages are reported.
  client.send-did-open --path=foo-path
  expect-equals 1 (client.diagnostics-for --path=pkg1-path).size
  client.send-did-open --path=pkg1-path
  client.send-did-close --path=pkg1-path
  expect-equals 1 (client.diagnostics-for --path=pkg1-path).size

  // Once the setting is changed, the diagnostics of a package are removed
  // when its file is closed.
  client.configuration["reportPackageDiagnostics"] = false
  client.send-did-change-configuration null
  client.send-did-open --path=pkg1-path
  expect-equals 1 (client.diagnostics-for --path=pkg1-path).size
  client.send-did-close --path=pkg1-path
  expect-equals 0 (client.diagnostics-for --path=pkg1-path).size

  client.send-did-close --path=foo-path

/**
Tests that the diagnostics are updated when a setting they depend on changes,
  without waiting for the next edit.
*/
test-refreshes-diagnostics client/LspClient:
  foo-path := "$directory.cwd/package-warnings/foo.toit"
  pkg1-path := "$directory.cwd/package-warnings/.packages/pkg1/src/pkg1.toit"

  client.configuration["reportPackageDiagnostics"] = true
  client.send-did-change-configuration null
  client.send-did-open --path=foo-path
  expect-equals 1 (client.diagnostics-for --path=pkg1-path).size

  client.configuration["reportPackageDiagnostics"] = false
  client.send-did-change-configuration null
  expect-equals 0 (client.diagnostics-for --path=pkg1-path).size

  client.configuration["reportPackageDiagnostics"] = true
  client.send-did-change-configuration null
  expect-equals 1 (client.diagnostics-for --path=pkg1-path).size
  client.send-did-close --path=foo-path

  // A change of the SDK leads to a new analysis of the opened documents.
  path := "$directory.cwd/config-change-non-existing.toit"
  client.send-did-open --path=path --text="main:\n  unresolved-function\n"
  expect-equals 1 (client.diagnostics-for --path=path).size
  client.clear-diagnostics
  client.configuration["sdkPath"] = sdk-path-from-compiler client.configuration["toitPath"]
  client.send-did-change-configuration null
  expect-equals 1 (client.diagnostics-for --path=path).size
  client.send-did-close --path=path
  client.configuration.remove "sdkPath"
  client.configuration["reportPackageDiagnostics"] = false
  client.send-did-change-configuration null

/** Tests that the server tells the client when a path setting changes. */
test-path-change-is-logged client/LspClient:
  messages := []
  client.install-handler LOG-MESSAGE-METHOD:: | params/Map |
    messages.add params["message"]
    null

  // No compiler is needed for the rest of the test.
  sdk-path := "$directory.cwd/config-change-sdk"
  client.configuration["sdkPath"] = sdk-path
  client.send-did-change-configuration null
  logged := messages.filter: it.contains "toitLanguageServer.sdkPath"
  expect-equals 1 logged.size
  expect (logged[0].contains sdk-path)

  // Nothing is logged if the paths stay the same.
  client.configuration[SETTINGS-KEY] = "unrelated"
  client.send-did-change-configuration null
  expect-equals 1 (messages.filter: it.contains "toitLanguageServer.sdkPath").size

  client.configuration.remove "sdkPath"
  client.send-did-change-configuration null
  logged = messages.filter: it.contains "toitLanguageServer.sdkPath"
  expect-equals 2 logged.size
  expect (logged[1].contains "default")

  client.install-handler LOG-MESSAGE-METHOD null

test-push client/LspClient:
  client.send-did-open --uri="untitled:Untitled0" --text=""

  settings := client.send-request "toit/settings" null
  expect (not settings.contains SETTINGS-KEY)

  // The settings of the server keep working when they are pushed, so
  // the compiler must still be reachable.
  pushed := client.configuration.copy
  pushed[SETTINGS-KEY] = "pushed"
  client.send-did-change-configuration { "toitLanguageServer": pushed }
  settings = client.send-request "toit/settings" null
  expect-equals "pushed" settings[SETTINGS-KEY]
  expect-compiler-works client

  // Notifications without any settings are ignored.
  client.send-did-change-configuration null
  settings = client.send-request "toit/settings" null
  expect-equals "pushed" settings[SETTINGS-KEY]

  // So are settings that aren't a map.
  client.send-did-change-configuration { "toitLanguageServer": "not a map" }
  settings = client.send-request "toit/settings" null
  expect-equals "pushed" settings[SETTINGS-KEY]

  // Values of the wrong type are dropped.
  pushed["timeoutMs"] = "10000"
  client.send-did-change-configuration { "toitLanguageServer": pushed }
  settings = client.send-request "toit/settings" null
  expect-equals "pushed" settings[SETTINGS-KEY]
  expect (not settings.contains "timeoutMs")
  expect-compiler-works client

  // Two notifications in a row end with the settings of the last one.
  client.always-wait-for-idle = false
  pushed[SETTINGS-KEY] = "first"
  client.send-did-change-configuration { "toitLanguageServer": pushed.copy }
  pushed[SETTINGS-KEY] = "second"
  client.send-did-change-configuration { "toitLanguageServer": pushed }
  client.always-wait-for-idle = true
  client.wait-for-idle
  settings = client.send-request "toit/settings" null
  expect-equals "second" settings[SETTINGS-KEY]

  // Settings without a section for the server reset the settings to
  // their defaults.
  client.send-did-change-configuration { "other": { SETTINGS-KEY: "other" } }
  settings = client.send-request "toit/settings" null
  expect settings.is-empty
  // The test server got the path to the compiler as argument.
  expect-compiler-works client

  client.send-did-change-configuration { "toitLanguageServer": pushed }
  settings = client.send-request "toit/settings" null
  expect-equals "second" settings[SETTINGS-KEY]
  client.send-did-change-configuration {:}
  settings = client.send-request "toit/settings" null
  expect settings.is-empty

/**
Tests that a server that is started with a broken configuration still
  works and still registers for configuration changes.
*/
test-invalid-at-startup client/LspClient registrations/List messages/List:
  client.send-did-open --uri="untitled:Untitled0" --text=""

  expect-equals 1 registrations.size
  expect-equals 1 (messages.filter: it.contains "toitLanguageServer.maxConcurrentCompilers").size
  expect-equals 1 (messages.filter: it.contains "toitLanguageServer.timeoutMs").size

  settings := client.send-request "toit/settings" null
  expect (not settings.contains "maxConcurrentCompilers")
  expect (not settings.contains "timeoutMs")
  expect-compiler-works client

  // The fixed configuration is applied.
  client.configuration["maxConcurrentCompilers"] = 2
  client.configuration["timeoutMs"] = 10_000
  client.send-did-change-configuration null
  settings = client.send-request "toit/settings" null
  expect-equals 2 settings["maxConcurrentCompilers"]
  expect-equals 2 messages.size
  expect-compiler-works client
