# Copyright (C) 2026 Toit contributors.
#
# This library is free software; you can redistribute it and/or
# modify it under the terms of the GNU Lesser General Public
# License as published by the Free Software Foundation; version
# 2.1 only.
#
# This library is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
# Lesser General Public License for more details.
#
# The license can be found in the file `LICENSE` in the top level
# directory of this repository.

# Self-test of the verification-epoch gate (verified/verification-epoch.cmake,
# verified/check.sh sections `epoch` and `epoch-self-test`).
#
# On a copy of the epoch's inputs in WORK: the gate passes on the copy as it
# is; it fails after an input changes (an edit, even of a comment or of
# whitespace only, a new file under a glob, a removed file) or the manual
# component is bumped, until the new epoch is recorded (MODE=update), which
# gives another epoch; a file in an excluded directory does not change the
# epoch; pairs of edits that mean different things give different epochs.
# With EXPECTED_EPOCH (the epoch a build was configured with), also checks
# that the build's epoch is the one of the sources.
#
# Usage: cmake -DWORK=DIR [-DEXPECTED_EPOCH=HEX] -P verified/tools/verification-epoch-self-test.cmake

cmake_minimum_required(VERSION 3.16)

get_filename_component(REPO "${CMAKE_CURRENT_LIST_DIR}/../.." ABSOLUTE)
if (NOT WORK)
  message(FATAL_ERROR "WORK is not set")
endif()

include("${REPO}/verified/verification-epoch.cmake")
toit_verification_epoch("${REPO}" source_epoch source_digest files)

if (EXPECTED_EPOCH)
  if (NOT EXPECTED_EPOCH STREQUAL source_epoch)
    message(FATAL_ERROR "the build's verification epoch ${EXPECTED_EPOCH} is not the sources' ${source_epoch}: reconfigure")
  endif()
  message("the build's verification epoch is the sources' (${source_epoch})")
endif()

file(REMOVE_RECURSE "${WORK}")
file(MAKE_DIRECTORY "${WORK}/verified")
foreach(file ${files})
  get_filename_component(directory "${WORK}/${file}" DIRECTORY)
  file(COPY "${REPO}/${file}" DESTINATION "${directory}")
endforeach()
set(manifest "${WORK}/verified/verification-epoch.cmake")
file(COPY "${REPO}/verified/verification-epoch.cmake" DESTINATION "${WORK}/verified")

set(failures 0)

# Runs the gate in MODE on the copy; [expect] is "pass" or "fail"; [what]
# describes the case. A failure must come with [message] in the output.
function(gate mode expect what)
  cmake_parse_arguments(PARSE_ARGV 3 ARG "" "MESSAGE" "")
  execute_process(
    COMMAND "${CMAKE_COMMAND}" -DMODE=${mode} -P "${manifest}"
    RESULT_VARIABLE result OUTPUT_VARIABLE out ERROR_VARIABLE out)
  if (expect STREQUAL "pass" AND NOT result EQUAL 0)
    message("FAIL: ${what}: the gate failed:\n${out}")
    math(EXPR count "${failures} + 1")
    set(failures ${count} PARENT_SCOPE)
  elseif (expect STREQUAL "fail" AND result EQUAL 0)
    message("FAIL: ${what}: the gate passed:\n${out}")
    math(EXPR count "${failures} + 1")
    set(failures ${count} PARENT_SCOPE)
  elseif (expect STREQUAL "fail" AND ARG_MESSAGE AND NOT out MATCHES "${ARG_MESSAGE}")
    message("FAIL: ${what}: the gate failed without '${ARG_MESSAGE}':\n${out}")
    math(EXPR count "${failures} + 1")
    set(failures ${count} PARENT_SCOPE)
  else()
    message("ok: ${what}")
  endif()
endfunction()

# The epoch the copy's manifest records.
function(recorded out)
  file(STRINGS "${manifest}" line REGEX "^set\\(TOIT_VERIFICATION_EPOCH_RECORDED ")
  string(REGEX REPLACE ".*\"([0-9a-f]*)\".*" "\\1" digest "${line}")
  string(SUBSTRING "${digest}" 0 8 epoch)
  set(${out} "${epoch}" PARENT_SCOPE)
endfunction()

# The copy as it is. (The gate passes on the repository too, if its recorded
# digest is current: that is section `epoch`, not this test.)
gate(update pass "record the copy's epoch")
gate(check pass "unchanged inputs")
recorded(start)
if (NOT start STREQUAL source_epoch)
  message("FAIL: the copy's epoch ${start} is not the sources' ${source_epoch}")
  math(EXPR failures "${failures} + 1")
endif()

# The epoch hashes the raw bytes: an edit of a C++ input changes it, even an
# edit of a comment or of whitespace only (a stripper that is not a full
# lexer misses changes of meaning: the pairs below).
file(APPEND "${WORK}/src/verifier_v2.cc" "// A comment-only edit.\n")
gate(check fail "comment-only edit of src/verifier_v2.cc" MESSAGE "verification epoch changed")
gate(update pass "record the comment edit")
file(APPEND "${WORK}/src/verifier_v2.cc" "   \n")
gate(check fail "whitespace-only edit of src/verifier_v2.cc" MESSAGE "verification epoch changed")
gate(update pass "record the whitespace edit")
file(APPEND "${WORK}/src/verifier_v2.cc" "\nint epoch_self_test_symbol = 1;\n")
gate(check fail "edit of the code of src/verifier_v2.cc" MESSAGE "verification epoch changed")
gate(update pass "record after the edit")
gate(check pass "recorded after the edit")
recorded(after_edit)
if (after_edit STREQUAL start)
  message("FAIL: the epoch did not change with an input")
  math(EXPR failures "${failures} + 1")
endif()

# A new file under a glob (a new module of the verifier).
file(WRITE "${WORK}/verified/vmverify/src/new_check.rs" "pub const NEW_CHECK: u32 = 1;\n")
gate(check fail "new verified/vmverify/src/new_check.rs" MESSAGE "verification epoch changed")
gate(update pass "record the new file")

# A file in an excluded directory (a command-line tool of the spec crate).
file(WRITE "${WORK}/verified/spec/src/bin/new_tool.rs" "fn main() {}\n")
gate(check pass "new file in verified/spec/src/bin (excluded)")

# A Rust spec input edited (a comment, then code).
file(APPEND "${WORK}/verified/spec/src/v2/check.rs" "// A comment-only spec edit.\n")
gate(check fail "comment-only edit of verified/spec/src/v2/check.rs" MESSAGE "verification epoch changed")
gate(update pass "record the spec comment edit")
file(APPEND "${WORK}/verified/spec/src/v2/check.rs" "\npub const EPOCH_SELF_TEST_SPEC: u32 = 7;\n")
gate(check fail "edit of the code of verified/spec/src/v2/check.rs" MESSAGE "verification epoch changed")
gate(update pass "record the spec edit")

# The manual component bumped.
file(READ "${manifest}" content)
string(REPLACE "set(TOIT_VERIFICATION_EPOCH_MANUAL 1)" "set(TOIT_VERIFICATION_EPOCH_MANUAL 2)" content "${content}")
file(WRITE "${manifest}" "${content}")
gate(check fail "manual component bumped" MESSAGE "verification epoch changed")
gate(update pass "record the bump")
gate(check pass "recorded after the bump")

# Pairs of edits that mean different things must give different epochs.
# From the review of 2026-12-29 (review-2026-12-26-commits/ota, finding 4):
# the 13 pairs that a comment and whitespace stripper (d5a355134) mapped to
# the same epoch, and its three controls. Each pair appends A, then B, to a
# copy of a real input and computes the epoch of the copy with the real
# toit_verification_epoch().
function(distinct name target a b)
  file(READ "${WORK}/${target}" original)
  file(WRITE "${WORK}/${target}" "${original}${a}")
  toit_verification_epoch("${WORK}" epoch_a digest_a ignored)
  file(WRITE "${WORK}/${target}" "${original}${b}")
  toit_verification_epoch("${WORK}" epoch_b digest_b ignored)
  file(WRITE "${WORK}/${target}" "${original}")
  if (digest_a STREQUAL digest_b)
    message("FAIL: ${name}: the same epoch ${epoch_a} for both")
    math(EXPR count "${failures} + 1")
    set(failures ${count} PARENT_SCOPE)
  else()
    message("ok: distinct epochs: ${name}")
  endif()
endfunction()
set(cc src/verifier_v2.cc)
set(rs verified/spec/src/v2/cert.rs)
set(toml verified/spec/Cargo.toml)
# Code after a string literal that contains "//", on the same line.
distinct("C++ code after a \"//\" string literal" ${cc}
  "\nstatic const char* epoch_url = \"http://x\"; static bool epoch_check_enabled = true;\n"
  "\nstatic const char* epoch_url = \"http://x\"; static bool epoch_check_enabled = false;\n")
distinct("Rust code after a \"//\" string literal" ${rs}
  "\npub const EPOCH_URL: &str = \"a//b\"; pub const EPOCH_LIMIT: u32 = 1;\n"
  "\npub const EPOCH_URL: &str = \"a//b\"; pub const EPOCH_LIMIT: u32 = 4294967295;\n")
# Code between string literals that contain "/*" and "*/".
distinct("C++ code between \"/*\" and \"*/\" string literals" ${cc}
  "\nstatic const char* epoch_a = \"/*\";\nstatic int epoch_max = 16;\nstatic const char* epoch_b = \"*/\";\n"
  "\nstatic const char* epoch_a = \"/*\";\nstatic int epoch_max = 1 << 30;\nstatic const char* epoch_b = \"*/\";\n")
distinct("Rust code between \"/*\" and \"*/\" string literals" ${rs}
  "\npub const EPOCH_GLOB: &str = \"src/*\";\npub fn epoch_ok(x: u32) -> bool { x < 16 }\npub const EPOCH_END: &str = \"*/\";\n"
  "\npub const EPOCH_GLOB: &str = \"src/*\";\npub fn epoch_ok(x: u32) -> bool { true }\npub const EPOCH_END: &str = \"*/\";\n")
# A C++ line comment that ends in a backslash continues on the next line.
distinct("C++ \"//\" comment ending in a backslash" ${cc}
  "\n// check disabled \\\nstatic bool epoch_bounds_checked = true;\nstatic bool epoch_bounds_checked = false;\n"
  "\n// check disabled\nstatic bool epoch_bounds_checked = true;\nstatic bool epoch_bounds_checked = false;\n")
# Newlines end preprocessor directives.
distinct("C++ newline that ends a #define" ${cc}
  "\n#define EPOCH_LIMIT 16\nstatic int epoch_limit = EPOCH_LIMIT;\n"
  "\n#define EPOCH_LIMIT 16 static int epoch_limit = EPOCH_LIMIT;\n")
distinct("C++ newline that ends an #endif" ${cc}
  "\n#if 0\n#endif\nstatic int epoch_x = 1;\n"
  "\n#if 0\n#endif static int epoch_x = 1;\n")
# Whitespace inside character and string literals.
distinct("C++ tab or space in a character literal" ${cc}
  "\nstatic bool epoch_is_sep(char c) { return c == '\t'; }\n"
  "\nstatic bool epoch_is_sep(char c) { return c == ' '; }\n")
distinct("C++ whitespace inside a string literal" ${cc}
  "\nstatic const int epoch_n = sizeof(\"a b\");\n"
  "\nstatic const int epoch_n = sizeof(\"a    b\");\n")
distinct("Rust whitespace inside a byte string" ${rs}
  "\npub const EPOCH_MAGIC: &[u8] = b\"TC B1\";\n"
  "\npub const EPOCH_MAGIC: &[u8] = b\"TC\n\n\tB1\";\n")
# A Rust raw string that contains "//".
distinct("Rust code after a raw string r\"//\"" ${rs}
  "\npub const EPOCH_R: &str = r\"//\"; pub const EPOCH_ACCEPT_ALL: bool = false;\n"
  "\npub const EPOCH_R: &str = r\"//\"; pub const EPOCH_ACCEPT_ALL: bool = true;\n")
# "#" inside TOML strings.
distinct("TOML \"#\" inside a string" ${toml}
  "\n[package.metadata.epoch]\nrev = \"abc#1\"\n"
  "\n[package.metadata.epoch]\nrev = \"abc#2\"\n")
distinct("TOML \"#\" inside a dependency URL" ${toml}
  "\n[dependencies.epochdep]\ngit = \"https://example.invalid/a#x\"\nrev = \"1\"\n"
  "\n[dependencies.epochdep]\ngit = \"https://example.invalid/a#y\"\nrev = \"1\"\n")
# The review's controls (the stripper told these apart too).
distinct("control: a + +b and a ++b" ${cc}
  "\nstatic int epoch_t(int a, int b) { return a + +b; }\n"
  "\nstatic int epoch_t(int a, int b) { return a ++b; }\n")
distinct("control: Rust #[cfg] attributes" ${rs}
  "\n#[cfg(feature = \"x\")]\npub const EPOCH_C: u32 = 1;\n"
  "\n#[cfg(not(feature = \"x\"))]\npub const EPOCH_C: u32 = 1;\n")
distinct("control: C++ #if 1 and #if 0" ${cc}
  "\n#if 1\nstatic int epoch_y = 1;\n#endif\n"
  "\n#if 0\nstatic int epoch_y = 1;\n#endif\n")
gate(check pass "the pairs leave the copy's inputs as they were")

# A listed input removed (renamed): the gate cannot compute the epoch.
file(RENAME "${WORK}/src/verifier_v2.h" "${WORK}/src/verifier_v2_renamed.h")
gate(check fail "removed src/verifier_v2.h" MESSAGE "missing input 'src/verifier_v2.h'")

# The binding: every file that binds a verdict to an image is an input
# (TOIT_VERIFICATION_EPOCH_BINDING), and one that is not is found.
toit_verification_epoch_binding("${files}" problems)
if (problems)
  foreach(problem ${problems})
    message("FAIL: binding: ${problem}")
  endforeach()
  math(EXPR failures "${failures} + 1")
else()
  list(LENGTH TOIT_VERIFICATION_EPOCH_BINDING binding_count)
  message("ok: binding: the ${binding_count} files that bind a verdict to an image are inputs")
endif()
set(without_start ${files})
list(REMOVE_ITEM without_start src/primitive_programs_registry.cc)
toit_verification_epoch_binding("${without_start}" problems)
if (problems MATCHES "not an input: src/primitive_programs_registry.cc")
  message("ok: binding: a binding file that is not an input is found")
else()
  message("FAIL: binding: a binding file that is not an input is not found")
  math(EXPR failures "${failures} + 1")
endif()

# The coverage audit: every header the C++ inputs include (INCLUDE_CLOSURE,
# a file with one repository-relative path per line, from the compiler's
# dependency output; verified/check.sh section epoch-self-test makes it)
# is an input or reviewed (TOIT_VERIFICATION_EPOCH_REVIEWED, with a reason),
# and no reviewed entry is stale. Then the rule's own test: a new header in
# the closure and a reviewed entry that is not included must each be found.
if (INCLUDE_CLOSURE)
  file(STRINGS "${INCLUDE_CLOSURE}" closure)
  list(LENGTH closure closure_count)
  toit_verification_epoch_coverage("${closure}" "${files}" problems)
  if (problems)
    foreach(problem ${problems})
      message("FAIL: coverage: ${problem}")
    endforeach()
    math(EXPR failures "${failures} + 1")
  else()
    list(LENGTH TOIT_VERIFICATION_EPOCH_REVIEWED reviewed_count)
    message("ok: coverage: the ${closure_count} source files of the C++ inputs' include closure are inputs or reviewed (${reviewed_count} reviewed)")
  endif()
  set(planted ${closure} src/a_new_contract_header.h)
  toit_verification_epoch_coverage("${planted}" "${files}" problems)
  if (problems MATCHES "unreviewed: src/a_new_contract_header.h")
    message("ok: coverage: a new header in the closure is found")
  else()
    message("FAIL: coverage: a new header in the closure is not found")
    math(EXPR failures "${failures} + 1")
  endif()
  set(saved_reviewed ${TOIT_VERIFICATION_EPOCH_REVIEWED})
  list(APPEND TOIT_VERIFICATION_EPOCH_REVIEWED src/not_included_anywhere.h)
  toit_verification_epoch_coverage("${closure}" "${files}" problems)
  set(TOIT_VERIFICATION_EPOCH_REVIEWED ${saved_reviewed})
  if (problems MATCHES "stale: src/not_included_anywhere.h")
    message("ok: coverage: a stale reviewed entry is found")
  else()
    message("FAIL: coverage: a stale reviewed entry is not found")
    math(EXPR failures "${failures} + 1")
  endif()
else()
  message("SKIP: coverage: no INCLUDE_CLOSURE (the include closure of the C++ inputs) given")
endif()

file(REMOVE_RECURSE "${WORK}")
if (NOT failures EQUAL 0)
  message(FATAL_ERROR "verification-epoch self-test: ${failures} failures")
endif()
message("verification-epoch self-test passed")
