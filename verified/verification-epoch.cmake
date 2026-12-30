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

# The verification epoch: a 32-bit number that identifies the install-time
# checks of untrusted programs and the interpreter contract they establish.
#
# The install-time verdict of an untrusted image (src/flash_allocation.h,
# FLAGS_PROGRAM_VERIFIED_MASK) is recorded with the epoch of the VM that
# computed it, and a VM takes a verdict only if its own epoch is the same
# (FlashAllocation::program_verified). After a firmware update to a build
# with another epoch, an installed untrusted image is treated as one without
# a verdict of this firmware. If it was installed with its certificate by a
# firmware that keeps the certificate in flash (FLAGS_PROGRAM_HAS_CERTIFICATE_MASK),
# the new firmware verifies it again, with its own checks, when it is next
# started (PRIMITIVE(spawn), src/primitive_programs_registry.cc), and records
# that verdict with its epoch in the certificate block's verdict log
# (FlashAllocation::record_reverification); otherwise it is refused
# (VERIFICATION_FAILED) until it is reinstalled.
#
# The epoch is computed from the sources, so it cannot be forgotten: it is
# the first 32 bits of SHA-256 over the manual component below and the
# SHA-256 of the raw bytes of every input file (by path). Any change of an
# input file, even of a comment or of whitespace, gives a new epoch: the
# hash does not try to tell which edits change the meaning (a comment and
# whitespace stripper that is not a full lexer of C++, Rust and TOML misses
# changes of meaning; see the pairs in
# verified/tools/verification-epoch-self-test.cmake). The inputs are the
# sources that define:
#   - what the verifier accepts and what acceptance means: the spec crate
#     (the format-2 opcodes, `accepts`, `loaded_ok`, the certificate format
#     and its check, the image reader v2/image.rs) and the verifier glue
#     that derives the image and runs it (verified/vmverify);
#   - what the verified core assumes of an accepted program (loader.rs:
#     the verdict record's meaning, the tables read from the image and the
#     load record; the loader theorem and the FFI entries that take the
#     verdict, toit_v2_prepare and toit_v2_run; the relation of the
#     machine to the abstract program, prog_rel in abs.rs, refines and inv
#     in exec.rs, the views and layouts of view.rs and layout.rs; and the
#     C++ that fills the core's context, src/interpreter_v2.cc);
#   - the primitive table of each policy the verdict is computed with
#     (src/primitive_policy.*: PrimitivePolicy::verifier_arities);
#   - the C++ install-time validation (src/verifier_v2.cc: image_layout,
#     builtin_classes_error, install_verdict; the method-table decoder) and
#     the layouts and tables it reads (Program, objects and tags, the
#     primitive arities, the opcode table), and the binding of the verdict
#     to the image (TOIT_VERIFICATION_EPOCH_BINDING below: the checksum, the
#     certificate block and its verdict log, src/flash_allocation.*; which
#     bytes are verified and when the header is written, the commit paths
#     src/resources/image.cc and src/primitive_flash_registry.cc; when a
#     verdict or a record is taken or a program verified again,
#     src/primitive_programs_registry.cc; the region's end that bounds the
#     certificate block and the log, src/flash_registry.h).
# What it does not cover: a bug in checks that did not change (the epoch says
# which checks ran, not that they are right); a relevant change in a file
# that is not an input (bump TOIT_VERIFICATION_EPOCH_MANUAL then, or add the
# file); build configurations (compiler flags, Kconfig options) and the Rust
# and C++ toolchains.
#
# The gate (verified/check.sh section `epoch`, `cmake -DMODE=check -P
# verified/verification-epoch.cmake`) fails when the epoch computed from the
# sources differs from TOIT_VERIFICATION_EPOCH_RECORDED: a change of the
# epoch (after the firmware update, every installed untrusted container is
# verified again if its certificate was kept, else it needs a reinstall) is
# then visible in the change that causes it.
# `-DMODE=update` writes the new value; `-DMODE=print` prints the epoch and
# the inputs.
#
# Used by src/CMakeLists.txt (include, toit_verification_epoch), which
# compiles the epoch into the VM (TOIT_VERIFICATION_EPOCH, flash_allocation.cc)
# and reconfigures when an input changes.

# Bump when something that is not an input changes what the install-time
# checks establish or what the interpreter assumes of a verified program.
set(TOIT_VERIFICATION_EPOCH_MANUAL 1)

# The digest of the inputs at the last review (MODE=update writes it); its
# first 8 digits are the epoch.
set(TOIT_VERIFICATION_EPOCH_RECORDED "fc3cbeb0fed460f61550f64806f189e227bad2adf7f1445c45547599704b8e34")

# Paths relative to the repository root; a pattern with a '*' is a recursive
# glob and must match a file, any other path must exist.
set(TOIT_VERIFICATION_EPOCH_INPUTS
  verified/spec/Cargo.toml
  verified/spec/src/*.rs
  verified/vmverify/Cargo.toml
  verified/vmverify/src/*.rs
  verified/core/src/theorem.rs
  verified/core/src/loader.rs
  verified/core/src/ffi.rs
  verified/core/src/abs.rs
  verified/core/src/exec.rs
  verified/core/src/view.rs
  verified/core/src/layout.rs
  src/verifier_v2.cc
  src/verifier_v2.h
  src/v2_method_table.cc
  src/v2_compute_method_table.h
  src/v2_validate_records.h
  src/interpreter_v2.h
  src/interpreter_v2.cc
  src/primitive_policy.h
  src/primitive_policy.cc
  src/program.h
  src/objects.h
  src/objects_inline.h
  src/tags.h
  src/top.h
  src/entry_points.h
  src/primitive.h
  src/bytecodes.h
  src/flash_allocation.h
  src/flash_allocation.cc
  src/resources/image.cc
  src/primitive_flash_registry.cc
  src/primitive_programs_registry.cc
  src/flash_registry.h
)

# The files that bind a verdict to an image: what the install-time check
# verifies (the program's bytes and size, the certificate), how the verdict
# is recorded (the header's bit, epoch and checksum, the kept certificate
# block and its verdict log) and when a firmware takes a verdict or a
# record instead of verifying (the start of a program), and the end of the
# registry's region that bounds the certificate block and the scan of its
# verdict log (FlashRegistry::region_limit, flash_registry.h). Each must be
# an input: the epoch self-test checks it.
set(TOIT_VERIFICATION_EPOCH_BINDING
  src/verifier_v2.cc
  src/flash_allocation.h
  src/flash_allocation.cc
  src/resources/image.cc
  src/primitive_flash_registry.cc
  src/primitive_programs_registry.cc
  src/flash_registry.h
)

# Inputs left out again (regular expressions on the relative path): the
# crates' command-line tools, which never run on a device.
set(TOIT_VERIFICATION_EPOCH_EXCLUDES
  "^verified/spec/src/bin/"
  "^verified/vmverify/src/bin/"
)

# The coverage audit (roadmap item 6a, 2026-11-28). What carries the
# install-time contract, and why each part is or is not an input:
#   - inputs: the verifier (spec crate, vmverify), the core's statement of
#     what it assumes (theorem.rs `loaded`, exec.rs `inv`/`refines`/
#     `policy_rel`, abs.rs `prog_rel`, view.rs and layout.rs, ffi.rs's entry
#     that takes the verdict), the C++ install checks and decoder
#     (verifier_v2.*, v2_*), the context the core gets (interpreter_v2.*),
#     the policy tables (primitive_policy.*, primitive.h), the image layout
#     and the layout facts (program.h, objects.h, objects_inline.h: the
#     accessors the decoder and the context code read, tags.h, bytecodes.h,
#     top.h: the word size, page size and integer types every layout fact is
#     stated in, entry_points.h: the entry-point table tables_ok checks),
#     and the verdict's binding to the image (TOIT_VERIFICATION_EPOCH_BINDING:
#     flash_allocation.*, the commit paths resources/image.cc and
#     primitive_flash_registry.cc, the start, primitive_programs_registry.cc,
#     and the region's end, flash_registry.h).
#   - the core's other modules (step.rs with run_post, the handlers,
#     primitive ports, process.rs, readonly.rs): proved against the inputs; they are the
#     implementation, not what a verdict means, so a change that keeps the
#     proofs keeps every verdict valid (and a change that breaks them fails
#     the gate). Likewise the crates' Cargo.toml features and opt-levels
#     (verified/core/Cargo.toml, vmverify/staticlib, .cargo/config.toml):
#     configurations of proved code.
#   - the compiler's certificate emitter (src/compiler): the certificate is
#     attacker-supplied input to the check; how it was made does not matter.
#   - verified/LAYOUT.toml and layout_check.cc: checks of layout.rs against
#     the C++ (run by every build), not sources of the contract.
#   - every other C++ header the inputs include (the list below, checked by
#     verified/tools/verification-epoch-self-test.cmake against the include
#     closure of the C++ inputs, so a new one cannot stay unreviewed).
# Each entry: a header in the include closure of the C++ inputs that is
# deliberately not an input.
set(TOIT_VERIFICATION_EPOCH_REVIEWED
  # The VM's runtime around the checks: process and group state, the
  # scheduler, heaps, resources, OS, flags, printing, profiling. The values
  # the context gets from them (program-heap range, allocation window) are
  # the loader's and the derivation points' assumptions (TRUSTED.md),
  # checked by the core (ro_ok) and the layout check; how they are computed
  # does not change which programs are accepted or what one may do.
  src/process.h
  src/process_group.h
  src/scheduler.h
  src/heap.h
  src/heap_report.h
  # The diagnostic breakdown of non-VM memory the heap report prints when
  # TOIT_HEAP_REPORT_IDF_DETAIL is set (default off): declarations only.
  src/idf_detail_esp32.h
  # The page map diagnostic (TOIT_HEAP_PAGE_MAP, default off): declarations
  # and a macro only.
  src/page_map_esp32.h
  # The WiFi driver's start at boot (TOIT_WIFI_INIT_AT_BOOT, default never):
  # where its memory is placed in the system heap, which no verdict depends
  # on. Declarations and a macro only.
  src/wifi_boot_esp32.h
  src/heap_roots.h
  src/resource.h
  src/vm.h
  src/mutex.h
  src/os.h
  src/flags.h
  src/printing.h
  src/profiler.h
  src/hw_perf.h
  src/out_of_memory.h
  src/entropy_mixer.h
  src/embedded_data.h
  src/uuid.h
  src/linked.h
  src/utils.h
  # Messages between processes: outside the theorem (docs/sandbox-guarantee.md 1.3).
  src/encoder.h
  src/messaging.h
  # The collector: trusted GC-class code under the GC assumptions
  # (CONTRACTS.toml), whatever the verdict; the card-table bias the context
  # gets is a derivation-point assumption.
  src/third_party/dartino/gc_metadata.h
  src/third_party/dartino/object_memory.h
  src/third_party/dartino/two_space_heap.h
  # Format 1 (no build runs an untrusted format-1 program): the C++
  # interpreter (its Result values are layout facts, compared with the core
  # by the layout check on every build), its entry table and verifier.
  src/interpreter.h
  src/method_entries.h
  src/verifier.h
  # Image storage: the VM's program memory and the host-side snapshot reader
  # (installed images are not snapshots; their program heap is checked by
  # image_layout_error and x_loaded_ok). The registry's header, which bounds
  # the certificate block, is an input (TOIT_VERIFICATION_EPOCH_BINDING).
  src/program_heap.h
  src/program_memory.h
  src/snapshot.h
  src/snapshot_bundle.h
)

# The coverage check: [closure] is a list of repository-relative paths (the
# include closure of the C++ inputs); sets [out_problems] to a list of
# problems: a header that is neither an input nor reviewed, a reviewed one
# that is no longer in the closure (stale), a reviewed one that is an input.
# The binding check: sets [out_problems] to the files of
# TOIT_VERIFICATION_EPOCH_BINDING that are not among [inputs] (the input
# files, relative paths).
function(toit_verification_epoch_binding inputs out_problems)
  set(problems)
  foreach(path ${TOIT_VERIFICATION_EPOCH_BINDING})
    list(FIND inputs "${path}" found)
    if (found EQUAL -1)
      list(APPEND problems "not an input: ${path}")
    endif()
  endforeach()
  set(${out_problems} "${problems}" PARENT_SCOPE)
endfunction()

function(toit_verification_epoch_coverage closure inputs out_problems)
  set(problems)
  foreach(path ${closure})
    list(FIND inputs "${path}" in_inputs)
    list(FIND TOIT_VERIFICATION_EPOCH_REVIEWED "${path}" in_reviewed)
    if (in_inputs EQUAL -1 AND in_reviewed EQUAL -1)
      list(APPEND problems "unreviewed: ${path} (included by the C++ inputs; add it to the inputs or to TOIT_VERIFICATION_EPOCH_REVIEWED with a reason)")
    endif()
  endforeach()
  foreach(path ${TOIT_VERIFICATION_EPOCH_REVIEWED})
    list(FIND closure "${path}" in_closure)
    list(FIND inputs "${path}" in_inputs)
    if (in_closure EQUAL -1)
      list(APPEND problems "stale: ${path} is reviewed but not included by the C++ inputs")
    endif()
    if (NOT in_inputs EQUAL -1)
      list(APPEND problems "both: ${path} is an input and reviewed")
    endif()
  endforeach()
  set(${out_problems} "${problems}" PARENT_SCOPE)
endfunction()

# Computes the epoch of the sources under [root]: sets [out_epoch] to the
# epoch as 8 hex digits, [out_digest] to the full digest and [out_files] to
# the input files (relative paths). With CONFIGURE_DEPENDS, the globs are
# re-checked by the build (new files reconfigure).
function(toit_verification_epoch root out_epoch out_digest out_files)
  cmake_parse_arguments(PARSE_ARGV 4 ARG "CONFIGURE_DEPENDS" "" "")
  set(depends)
  if (ARG_CONFIGURE_DEPENDS)
    set(depends CONFIGURE_DEPENDS)
  endif()
  set(files)
  foreach(pattern ${TOIT_VERIFICATION_EPOCH_INPUTS})
    if (pattern MATCHES "\\*")
      file(GLOB_RECURSE matched ${depends} LIST_DIRECTORIES false RELATIVE "${root}" "${root}/${pattern}")
      if (NOT matched)
        message(FATAL_ERROR "verification epoch: no file matches '${pattern}' (verified/verification-epoch.cmake)")
      endif()
      list(APPEND files ${matched})
    elseif (EXISTS "${root}/${pattern}" AND NOT IS_DIRECTORY "${root}/${pattern}")
      list(APPEND files "${pattern}")
    else()
      message(FATAL_ERROR "verification epoch: missing input '${pattern}' (verified/verification-epoch.cmake)")
    endif()
  endforeach()
  foreach(exclude ${TOIT_VERIFICATION_EPOCH_EXCLUDES})
    list(FILTER files EXCLUDE REGEX "${exclude}")
  endforeach()
  list(REMOVE_DUPLICATES files)
  list(SORT files)
  set(text "toit verification epoch\nmanual ${TOIT_VERIFICATION_EPOCH_MANUAL}\n")
  foreach(file ${files})
    file(SHA256 "${root}/${file}" hash)
    string(APPEND text "${hash}  ${file}\n")
  endforeach()
  string(SHA256 digest "${text}")
  string(SUBSTRING "${digest}" 0 8 epoch)
  set(${out_epoch} "${epoch}" PARENT_SCOPE)
  set(${out_digest} "${digest}" PARENT_SCOPE)
  set(${out_files} "${files}" PARENT_SCOPE)
endfunction()

# Script mode: cmake [-DTOIT_SOURCE_DIR=ROOT] -DMODE=check|update|print -P verified/verification-epoch.cmake
if (CMAKE_SCRIPT_MODE_FILE STREQUAL CMAKE_CURRENT_LIST_FILE)
  if (NOT TOIT_SOURCE_DIR)
    get_filename_component(TOIT_SOURCE_DIR "${CMAKE_CURRENT_LIST_DIR}/.." ABSOLUTE)
  endif()
  if (NOT MODE)
    set(MODE check)
  endif()
  toit_verification_epoch("${TOIT_SOURCE_DIR}" epoch digest files)
  if (MODE STREQUAL "print")
    foreach(file ${files})
      message("  ${file}")
    endforeach()
    list(LENGTH files count)
    message("verification epoch ${epoch} (${count} inputs, manual ${TOIT_VERIFICATION_EPOCH_MANUAL})")
  elseif (MODE STREQUAL "check")
    if (NOT digest STREQUAL TOIT_VERIFICATION_EPOCH_RECORDED)
      string(SUBSTRING "${TOIT_VERIFICATION_EPOCH_RECORDED}" 0 8 recorded)
      message("verification epoch: ${recorded} recorded, ${epoch} computed: an input of the "
              "install-time checks changed (verified/verification-epoch.cmake lists them). Untrusted "
              "containers installed by a firmware with the old epoch are verified again after an update "
              "to this one (if their certificate was kept) or refused until they are reinstalled. If that "
              "is intended, record the new epoch with "
              "'cmake -DMODE=update -P verified/verification-epoch.cmake', and bump "
              "TOIT_VERIFICATION_EPOCH_MANUAL if a change outside the inputs needs it.")
      message(FATAL_ERROR "verification epoch changed")
    endif()
    message("verification epoch ${epoch}: recorded")
  elseif (MODE STREQUAL "update")
    file(READ "${CMAKE_CURRENT_LIST_FILE}" content)
    string(REGEX REPLACE "set\\(TOIT_VERIFICATION_EPOCH_RECORDED \"[0-9a-f]*\"\\)"
           "set(TOIT_VERIFICATION_EPOCH_RECORDED \"${digest}\")" content "${content}")
    file(WRITE "${CMAKE_CURRENT_LIST_FILE}" "${content}")
    message("verification epoch ${epoch}: recorded in ${CMAKE_CURRENT_LIST_FILE}")
  else()
    message(FATAL_ERROR "MODE must be check, update or print, not '${MODE}'")
  endif()
endif()
