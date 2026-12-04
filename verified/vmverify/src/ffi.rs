// Copyright (C) 2026 Toit contributors.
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

//! TRUSTED: the C ABI (src/verifier_v2.h). The structs must match
//! `toit_vmverify_input` and `toit_vmverify_result` (checked by
//! verified/layout_check.cc).
//!
//! The verifier gets the program image itself (format note 24): the
//! address of the `Program` object and the size of its allocation. The
//! derivation point of the verifier's side is `image`: the bytes after the
//! allocation header, `[program + IMAGE_HEADER, program + size)`, as one
//! byte slice that stays mapped and unchanged during the call. Everything
//! the verifier reads, it reads through that slice
//! (`toit_spec::v2::image`).

#[cfg(feature = "std")]
use core::ffi::c_char;
use core::ffi::c_void;
use alloc::vec::Vec;
use toit_spec::v2::image::{self, IMAGE_HEADER};
use toit_spec::xvec::{try_copy, try_push, try_with_capacity};
use crate::verify;

/// `toit_vmverify_input`.
#[repr(C)]
pub struct VerifyInput {
    /// The `Program` object (the start of the program's allocation) and
    /// the size of the allocation without assets (`size_no_assets`, the
    /// size the allocation header records).
    pub program: *const u8,
    pub program_size: usize,
    /// The VM's primitive table: per module the number of primitives, and
    /// all arities concatenated.
    pub prim_counts: *const u32,
    pub prim_module_count: usize,
    pub prim_arities: *const u8,
    pub prim_arities_length: usize,
    /// Non-zero: the trusted rules (HALT 2 and 3 allowed).
    pub trusted: usize,
    /// The shipped certificate (format/18-shipped-certificate.md), or null:
    /// then the inference computes one (hosts, the `infer` feature) or
    /// the program is rejected.
    pub certificate: *const u8,
    pub certificate_length: usize,
    /// Called with `progress_context` and the method index before each
    /// method of a shipped certificate is checked (in order, once per
    /// method), or null. The VM tells its scheduler that the verification,
    /// which runs inside one primitive, is making progress (README.md,
    /// "Install time"). It must not touch the program, its tables or the
    /// certificate.
    pub progress: Option<unsafe extern "C" fn(context: *mut c_void, method: usize)>,
    pub progress_context: *mut c_void,
}

/// The VM's progress callback (`VerifyInput::progress`) as the checker's
/// `Progress` (toit_spec::progress).
#[derive(Clone, Copy)]
pub struct VmProgress {
    callback: Option<unsafe extern "C" fn(context: *mut c_void, method: usize)>,
    context: *mut c_void,
}

impl toit_spec::progress::Progress for VmProgress {
    fn method(&mut self, m: usize) {
        // SAFETY: the VM's callback with the context it passed (VerifyInput).
        if let Some(f) = self.callback { unsafe { f(self.context, m) } }
    }
}

pub const MESSAGE_SIZE: usize = 200;

/// `toit_vmverify_result`.
#[repr(C)]
pub struct VerifyResult {
    pub code: usize,
    /// The rejected method (index into the method table) and the offset of
    /// the rejected instruction from its entry, or -1.
    pub method: isize,
    pub offset: isize,
    /// Program-heap objects reachable from the roots, globals and literals.
    pub objects: usize,
    pub convert_ns: u64,
    pub heap_ns: u64,
    pub infer_ns: u64,
    pub check_ns: u64,
    /// High-water mark of the Rust heap during the call, above its level at
    /// entry (approximate when other threads allocate meanwhile).
    pub peak_bytes: usize,
    /// NUL-terminated reason.
    pub message: [u8; MESSAGE_SIZE],
}

fn set_message(r: &mut VerifyResult, text: &str) {
    // Truncated to the buffer, NUL-terminated (no slicing: no panic path).
    let mut n = 0;
    for (d, s) in r.message.iter_mut().take(MESSAGE_SIZE - 1).zip(text.bytes()) {
        *d = s;
        n += 1;
    }
    if let Some(d) = r.message.get_mut(n) { *d = 0; }
}

/// The image of the program at `program` with an allocation of `size`
/// bytes: its address after the allocation header and its bytes. DERIVATION
/// POINT (format note 24): the bytes are mapped and unchanged while the
/// slice lives. `None` if the allocation is smaller than its header or
/// wraps around.
///
/// # Safety
/// `program[0..size)` must be readable and unchanged while the slice lives.
pub unsafe fn image<'a>(program: *const u8, size: usize) -> Option<(usize, &'a [u8])> {
    let start = (program as usize).checked_add(IMAGE_HEADER)?;
    let len = size.checked_sub(IMAGE_HEADER)?;
    start.checked_add(len)?;
    Some((start, core::slice::from_raw_parts(start as *const u8, len)))
}

/// The VM's primitive table as the checker's: the arities of module `m`
/// are the `counts[m]` entries after those of the modules before it.
/// `None` if the arities are fewer than the counts say or an allocation
/// failed (`Some(Err)`: out of memory).
fn prim_table(counts: &[u32], arities: &[u8]) -> Option<Result<Vec<Vec<u8>>, ()>> {
    let mut table = match try_with_capacity(counts.len()) { Ok(t) => t, Err(_) => return Some(Err(())) };
    let mut at = 0usize;
    for &n in counts {
        let n = n as usize;
        let module = at.checked_add(n).and_then(|e| arities.get(at..e))?;
        match try_copy(module) {
            Ok(m) => if try_push(&mut table, m).is_err() { return Some(Err(())) },
            Err(_) => return Some(Err(())),
        }
        at += n;
    }
    Some(Ok(table))
}

unsafe fn input_prim_table(i: &VerifyInput) -> Option<Result<Vec<Vec<u8>>, ()>> {
    let counts = if i.prim_module_count == 0 { &[][..] } else { core::slice::from_raw_parts(i.prim_counts, i.prim_module_count) };
    let arities = if i.prim_arities_length == 0 { &[][..] } else { core::slice::from_raw_parts(i.prim_arities, i.prim_arities_length) };
    prim_table(counts, arities)
}

/// Verifies the program described by `input`. Returns the result code
/// (also in `result`). On hosts (`std`) a panic of the verifier rejects
/// the program (`INTERNAL`); without `std` there is no unwinding and a
/// panic aborts (the inference is total: PHASE4-REQUESTS.md R6).
///
/// # Safety
/// `input` and `result` must be valid; the program's allocation must be
/// readable and unchanged during the call (`image`).
#[no_mangle]
pub unsafe extern "C" fn toit_vmverify_verify(input: *const VerifyInput, result: *mut VerifyResult) -> usize {
    let input = &*input;
    let r = &mut *result;
    r.code = verify::INTERNAL;
    r.method = -1;
    r.offset = -1;
    r.objects = 0;
    r.convert_ns = 0;
    r.heap_ns = 0;
    r.infer_ns = 0;
    r.check_ns = 0;
    r.peak_bytes = 0;
    set_message(r, "verifier failed");
    #[cfg(feature = "std")]
    let base = crate::counting::start_peak();
    #[cfg(feature = "std")]
    let outcome = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| run(input))).ok();
    #[cfg(not(feature = "std"))]
    let outcome = Some(run(input));
    #[cfg(feature = "std")]
    { r.peak_bytes = crate::counting::peak_since(base); }
    if let Some(v) = outcome {
        r.code = v.code;
        r.method = v.method;
        r.offset = v.offset;
        r.objects = v.objects;
        r.heap_ns = v.heap_ns;
        r.infer_ns = v.infer_ns;
        r.check_ns = v.check_ns;
        set_message(r, &v.message);
    }
    r.code
}

/// The verdict.
unsafe fn run(input: &VerifyInput) -> verify::Verdict {
    let Some((start, s)) = image(input.program, input.program_size) else {
        return verify::Verdict::new(verify::MALFORMED, "malformed program memory: program size".into());
    };
    let prim_arity = match input_prim_table(input) {
        None => return verify::Verdict::new(verify::MALFORMED, "primitive table shorter than its counts".into()),
        Some(Err(())) => return verify::Verdict::out_of_memory(),
        Some(Ok(t)) => t,
    };
    let cert = if input.certificate.is_null() { None } else {
        Some(core::slice::from_raw_parts(input.certificate, input.certificate_length))
    };
    let progress = VmProgress { callback: input.progress, context: input.progress_context };
    verify::verify(start, s, input.trusted != 0, prim_arity, cert, progress)
}

/// Whether the tables of the program at `program` (allocation of `size`
/// bytes) lie inside its image, aligned (the proven `image::x_layout`),
/// so that the C++ may read them: 0 if they do; 2 if they do not, but the
/// bytecodes do (`image::x_bytecodes_in`: the VM may read the format tag
/// to tell another format from a malformed image); else 1. Replaces the
/// C++ check `V2Verifier::image_layout_error` (format note 24) on the
/// install and launch paths.
///
/// # Safety
/// The program's allocation must be readable during the call.
#[no_mangle]
pub unsafe extern "C" fn toit_vmverify_layout(program: *const u8, size: usize) -> usize {
    match image(program, size) {
        Some((start, s)) if image::x_layout(start, s).is_some() => 0,
        Some((start, s)) if image::x_bytecodes_in(start, s) => 2,
        _ => 1,
    }
}

/// Writes the canonical form (canonical.rs) of the program described by
/// `input` to the file `path`. Returns 0 on success, 1 if the image could
/// not be read, 2 if the file could not be written. Test support for
/// verified/tools/vmverify_differential.toit. A path ending in `.tables`
/// gets the raw input instead (tables.rs, for the fuzz driver).
///
/// # Safety
/// As `toit_vmverify_verify`; `path` must be a NUL-terminated string.
#[cfg(feature = "std")]
#[no_mangle]
pub unsafe extern "C" fn toit_vmverify_canonical(input: *const VerifyInput, path: *const c_char) -> usize {
    let input = &*input;
    let path = match core::ffi::CStr::from_ptr(path).to_str() {
        Ok(p) => p.to_string(),
        Err(_) => return 2,
    };
    if path.ends_with(".tables") {
        // The raw input, for the in-process fuzz driver (tables.rs).
        return if crate::tables::save(input, &path).is_ok() { 0 } else { 2 };
    }
    let Some((start, s)) = image(input.program, input.program_size) else { return 1 };
    let Some(Ok(prim_arity)) = input_prim_table(input) else { return 1 };
    let (t, mut c) = match image::x_read(start, s) {
        Ok(x) => x,
        Err(b) => {
            eprintln!("cannot read the program: {} ({})", verify::reason_text(b.reason), b.detail);
            return 1;
        }
    };
    let mut heap = Vec::new();
    let mut i = 0;
    while i < c.queue.len() {
        match image::x_next(start, s, &t, &mut c, i) {
            Ok(o) => heap.push(o),
            Err(b) => {
                eprintln!("cannot read the program: {} ({})", verify::reason_text(b.reason), b.detail);
                return 1;
            }
        }
        i += 1;
    }
    // The verifier keeps the literals and globals as ghost; the canonical
    // form prints their values, looked up in the queue.
    let values = |off: usize, n: usize| match image::x_values(s, &c, off, n) {
        Ok(v) => Some(v),
        Err(b) => {
            eprintln!("cannot read the program: {} ({})", verify::reason_text(b.reason), b.detail);
            None
        }
    };
    let Some(literals) = values(t.l.literals.off, t.l.literals.n) else { return 1 };
    let Some(globals) = values(t.l.globals.off, t.l.globals.n) else { return 1 };
    let text = crate::canonical::canonical(&t.program(false), &literals, &heap, &globals, &prim_arity);
    if std::fs::write(&path, text).is_ok() { 0 } else { 2 }
}

// The layout check's tables (verified/layout_check.cc) exist on hosts only
// (`std`): the check does not run for devices, and as exports of the static
// library their names would stay in the firmware's merged string section,
// which the linker cannot garbage-collect.
macro_rules! layout_entries {
    ($($name:expr => $value:expr),* $(,)?) => {
        #[cfg(feature = "std")]
        const LAYOUT: &[(&[u8], usize)] = &[$(($name, $value),)*];
    };
}

layout_entries!(
    b"VMVERIFY_INPUT_SIZE\0" => core::mem::size_of::<VerifyInput>(),
    b"VMVERIFY_INPUT_program\0" => core::mem::offset_of!(VerifyInput, program),
    b"VMVERIFY_INPUT_program_size\0" => core::mem::offset_of!(VerifyInput, program_size),
    b"VMVERIFY_INPUT_prim_counts\0" => core::mem::offset_of!(VerifyInput, prim_counts),
    b"VMVERIFY_INPUT_prim_module_count\0" => core::mem::offset_of!(VerifyInput, prim_module_count),
    b"VMVERIFY_INPUT_prim_arities\0" => core::mem::offset_of!(VerifyInput, prim_arities),
    b"VMVERIFY_INPUT_prim_arities_length\0" => core::mem::offset_of!(VerifyInput, prim_arities_length),
    b"VMVERIFY_INPUT_trusted\0" => core::mem::offset_of!(VerifyInput, trusted),
    b"VMVERIFY_INPUT_certificate\0" => core::mem::offset_of!(VerifyInput, certificate),
    b"VMVERIFY_INPUT_certificate_length\0" => core::mem::offset_of!(VerifyInput, certificate_length),
    b"VMVERIFY_INPUT_progress\0" => core::mem::offset_of!(VerifyInput, progress),
    b"VMVERIFY_INPUT_progress_context\0" => core::mem::offset_of!(VerifyInput, progress_context),
    b"VMVERIFY_RESULT_SIZE\0" => core::mem::size_of::<VerifyResult>(),
    b"VMVERIFY_RESULT_code\0" => core::mem::offset_of!(VerifyResult, code),
    b"VMVERIFY_RESULT_method\0" => core::mem::offset_of!(VerifyResult, method),
    b"VMVERIFY_RESULT_offset\0" => core::mem::offset_of!(VerifyResult, offset),
    b"VMVERIFY_RESULT_objects\0" => core::mem::offset_of!(VerifyResult, objects),
    b"VMVERIFY_RESULT_convert_ns\0" => core::mem::offset_of!(VerifyResult, convert_ns),
    b"VMVERIFY_RESULT_heap_ns\0" => core::mem::offset_of!(VerifyResult, heap_ns),
    b"VMVERIFY_RESULT_infer_ns\0" => core::mem::offset_of!(VerifyResult, infer_ns),
    b"VMVERIFY_RESULT_check_ns\0" => core::mem::offset_of!(VerifyResult, check_ns),
    b"VMVERIFY_RESULT_peak_bytes\0" => core::mem::offset_of!(VerifyResult, peak_bytes),
    b"VMVERIFY_RESULT_message\0" => core::mem::offset_of!(VerifyResult, message),
    b"VMVERIFY_MESSAGE_SIZE\0" => MESSAGE_SIZE,
    b"VMVERIFY_ACCEPTED\0" => verify::ACCEPTED,
    b"VMVERIFY_MALFORMED\0" => verify::MALFORMED,
    b"VMVERIFY_HEAP\0" => verify::HEAP,
    b"VMVERIFY_TABLES\0" => verify::TABLES,
    b"VMVERIFY_METHOD\0" => verify::METHOD,
    b"VMVERIFY_INTERNAL\0" => verify::INTERNAL,
    b"VMVERIFY_CERTIFICATE\0" => verify::CERTIFICATE,
    b"VMVERIFY_NO_CERTIFICATE\0" => verify::NO_CERTIFICATE,
    b"VMVERIFY_OUT_OF_MEMORY\0" => verify::OUT_OF_MEMORY,
    b"IMAGE_HEADER\0" => IMAGE_HEADER,
    b"IMAGE_PROGRAM_SIZE\0" => image::PROGRAM_SIZE,
    b"IMAGE_GLOBALS_ARRAY\0" => image::P_GLOBALS_ARRAY,
    b"IMAGE_GLOBALS_LENGTH\0" => image::P_GLOBALS_LENGTH,
    b"IMAGE_LITERALS_ARRAY\0" => image::P_LITERALS_ARRAY,
    b"IMAGE_LITERALS_LENGTH\0" => image::P_LITERALS_LENGTH,
    b"IMAGE_DISPATCH\0" => image::P_DISPATCH,
    b"IMAGE_CLASS_CHECK_IDS\0" => image::P_CLASS_CHECK_IDS,
    b"IMAGE_INTERFACE_CHECK_OFFSETS\0" => image::P_INTERFACE_CHECK_OFFSETS,
    b"IMAGE_CLASS_BITS\0" => image::P_CLASS_BITS,
    b"IMAGE_BYTECODES\0" => image::P_BYTECODES,
    b"IMAGE_MAX_HEIGHT\0" => image::P_MAX_HEIGHT,
    b"IMAGE_INVOKE\0" => image::P_INVOKE,
    b"IMAGE_ROOTS\0" => image::P_ROOTS,
    b"IMAGE_BUILTIN\0" => image::P_BUILTIN,
    b"IMAGE_ENTRY\0" => image::P_ENTRY,
    b"IMAGE_TABLE_MARKER\0" => image::TABLE_MARKER as usize,
    b"IMAGE_TABLE_HEADER\0" => image::TABLE_HEADER,
);

/// The number of layout entries (for verified/layout_check.cc).
#[cfg(feature = "std")]
#[no_mangle]
pub extern "C" fn toit_vmverify_layout_count() -> usize {
    LAYOUT.len()
}

/// Layout entry `i`: its name and value. False if `i` is out of range.
///
/// # Safety
/// `name` and `value` must be valid for writes.
#[cfg(feature = "std")]
#[no_mangle]
pub unsafe extern "C" fn toit_vmverify_layout_entry(i: usize, name: *mut *const c_char, value: *mut usize) -> bool {
    match LAYOUT.get(i) {
        Some((n, v)) => {
            *name = n.as_ptr() as *const c_char;
            *value = *v;
            true
        }
        None => false,
    }
}

/// The arity of primitive `index` of `module` in the verifier's generated
/// table (v2::prim_arity::PRIM_TABLE), or -1: compared against the VM's
/// table by the layout check.
#[cfg(feature = "std")]
#[no_mangle]
pub extern "C" fn toit_vmverify_generated_arity(module: usize, index: usize) -> isize {
    let table = toit_spec::v2::prim_arity::PRIM_TABLE;
    match table.get(module).and_then(|(_, prims)| prims.get(index)) {
        Some((_, a)) => *a as isize,
        None => -1,
    }
}

/// Computes the certificate of the program described by `input` (the
/// inference, `v2::encode`) and checks it with the proven checker of
/// shipped certificates (`v2::cert::verify_shipped`). On success returns 0
/// and sets `*bytes`/`*length` to the certificate, which the caller frees
/// with `toit_vmverify_free_certificate`; returns 1 if the image could not
/// be read, 2 if no accepted certificate was found. Host only (the `infer`
/// feature): the toolchain's producer of shipped certificates
/// (format/18-shipped-certificate.md).
///
/// # Safety
/// As `toit_vmverify_verify`; `bytes` and `length` must be writable.
#[cfg(feature = "infer")]
#[no_mangle]
pub unsafe extern "C" fn toit_vmverify_certify(input: *const VerifyInput, bytes: *mut *mut u8, length: *mut usize) -> usize {
    let input = &*input;
    *bytes = core::ptr::null_mut();
    *length = 0;
    let Some((start, s)) = image(input.program, input.program_size) else { return 1 };
    let Some(Ok(prim_arity)) = input_prim_table(input) else { return 1 };
    let (t, _) = match image::x_read(start, s) {
        Err(_) => return 1,
        Ok(x) => x,
    };
    let global_count = t.globals.len() as u64;
    let trusted = input.trusted != 0;
    let p = t.program(trusted);
    match toit_spec::v2::encode::certify(&p, global_count, prim_arity.clone(), trusted) {
        Err(_) => 2,
        Ok((cert, _)) => {
            let ok = matches!(toit_spec::v2::cert::verify_shipped(&p, &cert, global_count, &prim_arity, trusted), Ok((true, _, _)));
            if !ok { return 2; }
            let boxed = cert.into_boxed_slice();
            *length = boxed.len();
            *bytes = alloc::boxed::Box::into_raw(boxed) as *mut u8;
            0
        }
    }
}

/// Frees a certificate returned by `toit_vmverify_certify`.
///
/// # Safety
/// `bytes`/`length` must come from `toit_vmverify_certify`.
#[cfg(feature = "infer")]
#[no_mangle]
pub unsafe extern "C" fn toit_vmverify_free_certificate(bytes: *mut u8, length: usize) {
    if bytes.is_null() { return; }
    drop(alloc::boxed::Box::from_raw(core::ptr::slice_from_raw_parts_mut(bytes, length)));
}
