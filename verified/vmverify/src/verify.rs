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

//! The verdict and its diagnostics. The verdict itself is the proven
//! `toit_spec::v2::image::verify_image` (format note 24): it reads the program
//! image in place (no conversion), checks the program heap (`loaded_ok`),
//! the tables (`wf_program2`, `table_ok`), the builtin roots and the shipped
//! certificate (`cert::verify_shipped`, the single-pass checker), and
//! returns `V_ACCEPTED` only if `image_ok` holds: some certificate with the
//! policy's primitive table and the program's global count is accepted for
//! the abstract program the image bytes mean, whose heap satisfies the
//! loader's contract. Everything here maps its result to the VM's codes
//! and, after a rejection, explains it (hosts: the inference's view).
//!
//! Without a shipped certificate, hosts infer one (`infer` feature) and
//! encode it as the toolchain ships it; the encoded certificate is then
//! checked by `verify_image` like a shipped one. The certificate is untrusted
//! input either way.
//!
//! A failed allocation anywhere rejects the program (OUT_OF_MEMORY);
//! nothing here panics or allocates infallibly on devices (README.md, "No
//! panics on devices").

use alloc::borrow::Cow;
#[cfg(feature = "infer")]
use alloc::format;
#[cfg(feature = "infer")]
use alloc::string::{String, ToString};
use alloc::vec::Vec;
use toit_spec::v2::image;
use toit_spec::v2::vprog::VProgram;
use crate::clock::Clock;
use crate::ffi::VmProgress;
#[cfg(feature = "infer")]
use toit_spec::v2::infer;
use toit_spec::v2::cert;

pub const ACCEPTED: usize = 0;
/// The image is malformed (`image::verify_image`'s reader: layout, references,
/// object headers, builtin roots).
pub const MALFORMED: usize = 1;
/// The program heap violates the loader contract (`loaded_ok`).
pub const HEAP: usize = 2;
/// The program tables are rejected (`wf_program2`, `tables_ok`).
pub const TABLES: usize = 3;
/// A method is rejected (`method_ok`); method and offset are set.
pub const METHOD: usize = 4;
/// The verifier itself failed (a panic); the program is rejected.
pub const INTERNAL: usize = 5;
/// The shipped certificate is malformed or rejected.
pub const CERTIFICATE: usize = 6;
/// No certificate was shipped and this VM does not infer one.
pub const NO_CERTIFICATE: usize = 7;
/// An allocation of the verifier failed; the program is rejected.
pub const OUT_OF_MEMORY: usize = 8;

/// A diagnostic text: fixed (devices) or formatted (hosts, `text!`).
pub type Text = Cow<'static, str>;

pub struct Verdict {
    pub code: usize,
    pub method: isize,
    pub offset: isize,
    pub message: Text,
    /// Program-heap objects read.
    pub objects: usize,
    pub heap_ns: u64,
    /// The inference: the global phase and the per-method maps the checker
    /// asked for.
    pub infer_ns: u64,
    /// The proven verdict (reading, heap check, certificate check).
    pub check_ns: u64,
}

impl Verdict {
    pub fn new(code: usize, message: Text) -> Verdict {
        Verdict { code, method: -1, offset: -1, message, objects: 0, heap_ns: 0, infer_ns: 0, check_ns: 0 }
    }

    pub fn out_of_memory() -> Verdict {
        Verdict::new(OUT_OF_MEMORY, Cow::Borrowed("out of memory"))
    }
}

/// What a reason of the image reader (`image::Bad`) means.
pub fn reason_text(reason: u32) -> &'static str {
    match reason {
        image::R_LAYOUT => "the program's tables are not inside the image, or not aligned (layout)",
        image::R_TABLE => "a table of the image is not aligned for its elements",
        image::R_BUILTIN => "a builtin class id is not a class id",
        image::R_REFERENCE => "a word is neither a smi nor a reference to an object of the image",
        image::R_TOO_MANY => "too many objects",
        image::R_HEADER => "object header is not a smi",
        image::R_CLASS => "object class id outside the class table, or its tag differs from its class's",
        image::R_FINALIZER => "object with the finalizer flag in the program image",
        image::R_EXTENT => "object, or its external content, extends past the program image (or is an external byte array without an address)",
        image::R_BYTE_ARRAY => "external byte array with another tag than raw bytes, without an address, or outside the image",
        image::R_STRING => "string content or terminator outside the image",
        image::R_MACHINE => "object of a machine class in the program image",
        image::R_OVERLAP => "two tables or objects of the image overlap (or a reference points into one)",
        _ => "malformed program image",
    }
}

/// The verdict on the image at `start` with bytes `s` (after the
/// allocation header). With a shipped certificate `cert`
/// (format/18-shipped-certificate.md) the proven `image::verify_image` decides
/// with `progress` told before each method; without one the inference
/// computes the certificate (the `infer` feature, hosts); without both the
/// program is rejected.
pub fn verify(start: usize, s: &[u8], trusted: bool, prim_arity: Vec<Vec<u8>>, cert: Option<&[u8]>,
              progress: VmProgress) -> Verdict {
    let mut infer_ns = 0;
    let shipped = cert.is_some();
    #[cfg(feature = "infer")]
    let inferred: Vec<u8>;
    let cert: &[u8] = match cert {
        Some(c) => c,
        None => {
            #[cfg(feature = "infer")]
            {
                let t = Clock::start();
                inferred = match infer_certificate(start, s, &prim_arity, trusted) {
                    Ok(c) => c,
                    Err(v) => return v,
                };
                infer_ns = t.ns();
                &inferred
            }
            #[cfg(not(feature = "infer"))]
            {
                return Verdict::new(NO_CERTIFICATE, "no certificate (this VM does not infer one)".into());
            }
        }
    };
    let t = Clock::start();
    let r = image::verify_image(start, s, trusted, cert, &prim_arity, progress);
    mem_trace!("verdict");
    let check_ns = t.ns();
    let mut v = match r.code {
        image::V_ACCEPTED => Verdict::new(ACCEPTED, Cow::Borrowed("")),
        image::V_OOM => Verdict::out_of_memory(),
        image::V_MALFORMED => Verdict::new(MALFORMED, text!("malformed program memory", "malformed program memory: {} ({})",
                                                           reason_text(r.reason), r.detail)),
        image::V_ROOTS => Verdict::new(MALFORMED, Cow::Borrowed(
            "builtin root: null, true or false is not the oddball of its class, empty_array is not an empty array, \
             out_of_memory_error is not an exception or a string root is not a string")),
        image::V_HEAP if r.bad_string => Verdict::new(HEAP, text!("a string literal isn't valid UTF-8 (loaded_ok)",
            "a string literal isn't valid UTF-8 (loaded_ok); object {}", r.objects)),
        image::V_HEAP => Verdict::new(HEAP, text!("loader contract (loaded_ok)",
            "loader contract (loaded_ok); {} objects read", r.objects)),
        image::V_TABLES => tables_verdict(start, s, trusted),
        _ if shipped => diagnose_shipped(start, s, cert, r.method, r.offset, prim_arity, trusted),
        _ => diagnose_inferred(start, s, r.method, prim_arity, trusted),
    };
    v.objects = r.objects;
    v.infer_ns = infer_ns;
    v.check_ns = check_ns;
    v
}

/// The tables were rejected: which check (diagnostics only).
fn tables_verdict(start: usize, s: &[u8], trusted: bool) -> Verdict {
    if let Ok((t, _)) = image::x_read(start, s) {
        let p = t.program(trusted);
        if toit_spec::v2::check::x_wf_program2(&p) {
            return Verdict::new(TABLES, "method headers outside the bytecodes (table_ok)".into());
        }
    }
    Verdict::new(TABLES, "table sizes or method bounds (wf_program2)".into())
}

/// The certificate of the program (the inference, encoded as the
/// toolchain ships it).
#[cfg(feature = "infer")]
fn infer_certificate(start: usize, s: &[u8], prim_arity: &[Vec<u8>], trusted: bool) -> Result<Vec<u8>, Verdict> {
    // The inference allocates infallibly (hosts).
    crate::counting::stop_failing();
    let (t, _) = match image::x_read(start, s) {
        Ok(x) => x,
        Err(b) if b.reason == image::R_OOM => return Err(Verdict::out_of_memory()),
        Err(b) => return Err(Verdict::new(MALFORMED, text!("malformed program memory", "malformed program memory: {} ({})",
                                                          reason_text(b.reason), b.detail))),
    };
    let p = t.program(trusted);
    if !toit_spec::v2::check::x_wf_program2(&p) {
        return Err(Verdict::new(TABLES, "table sizes or method bounds (wf_program2)".into()));
    }
    let global = infer::infer_global(&p, t.globals.len() as u64, prim_arity.to_vec(), trusted);
    match toit_spec::v2::encode::encode(&p, &global, trusted) {
        Ok((cert, _)) => Ok(cert),
        Err(_) => {
            let m = match infer::check(&p, &global, trusted) {
                (false, Some((m, _))) => m,
                _ => p.methods.len(),
            };
            Err(diagnose(&p, &global, m, trusted))
        }
    }
}

/// Why the checker rejected the inferred certificate at method `at` (the
/// method count: the tables): the inference's view (diagnostics only).
#[cfg(feature = "infer")]
fn diagnose_inferred(start: usize, s: &[u8], at: usize, prim_arity: Vec<Vec<u8>>, trusted: bool) -> Verdict {
    crate::counting::stop_failing();
    let Ok((t, _)) = image::x_read(start, s) else {
        return Verdict::new(CERTIFICATE, Cow::Borrowed("the inferred certificate is rejected"));
    };
    let p = t.program(trusted);
    let global = infer::infer_global(&p, t.globals.len() as u64, prim_arity, trusted);
    diagnose(&p, &global, at, trusted)
}

#[cfg(not(feature = "infer"))]
fn diagnose_inferred(_start: usize, _s: &[u8], _at: usize, _prim_arity: Vec<Vec<u8>>, _trusted: bool) -> Verdict {
    Verdict::new(CERTIFICATE, Cow::Borrowed("the certificate is rejected"))
}

/// What `cert::x_header_error` reports, in words.
pub fn header_error_text(code: u32) -> &'static str {
    match code {
        cert::HEADER_OK => "certificate header accepted",
        cert::HEADER_MALFORMED => "malformed certificate (no certificate header)",
        cert::HEADER_VERSION => "certificate of another format version (this verifier reads version 2)",
        cert::HEADER_METHODS => "certificate of another program (method count)",
        cert::HEADER_POLICY => "certificate made for another primitive policy",
        _ => "malformed certificate (a section outside the certificate)",
    }
}

/// Why the shipped certificate was rejected (diagnostics only): the method
/// the checker stopped at, and on hosts what the inference says about it.
fn diagnose_shipped(start: usize, s: &[u8], cert: &[u8], at: usize, off: usize, prim_arity: Vec<Vec<u8>>, trusted: bool) -> Verdict {
    let Ok((t, _)) = image::x_read(start, s) else {
        return Verdict::new(CERTIFICATE, Cow::Borrowed("the shipped certificate is rejected"));
    };
    let p = t.program(trusted);
    let header = cert::x_header_error(cert, p.methods.len(), &prim_arity);
    if header != cert::HEADER_OK {
        return Verdict::new(CERTIFICATE, Cow::Borrowed(header_error_text(header)));
    }
    #[cfg(feature = "infer")]
    {
        crate::counting::stop_failing();
        let global = infer::infer_global(&p, t.globals.len() as u64, prim_arity, trusted);
        if let (false, at2) = infer::check(&p, &global, trusted) {
            let mut v = diagnose(&p, &global, at2.map(|x| x.0).unwrap_or(p.methods.len()), trusted);
            v.message = format!("{} (shipped certificate rejected at method {})", v.message, at).into();
            return v;
        }
    }
    #[cfg(not(feature = "infer"))]
    let _ = (trusted, prim_arity);
    let mut v = Verdict::new(CERTIFICATE, text!("the shipped certificate is rejected", "the shipped certificate is rejected (method {} +{})", at, off));
    if at < p.methods.len() {
        v.method = at as isize;
        v.offset = off as isize;
    }
    v
}

/// Why the checker rejected the inferred certificate (called only after it
/// did): `m` is the method it stopped at (the method count: the tables).
#[cfg(feature = "infer")]
fn diagnose(p: &VProgram, global: &infer::Global, m: usize, trusted: bool) -> Verdict {
    if m >= p.methods.len() {
        let mut v = Verdict::new(TABLES, "program tables (tables_ok)".into());
        if let Some((m, off, msg)) = global.errors.first() {
            v.message = format!("program tables (tables_ok); inference: method {} +{}: {}", m, off, msg).into();
        }
        return v;
    };
    let mut v = Verdict::new(METHOD, Cow::Borrowed(""));
    v.method = m as isize;
    let (off, why) = infer::diagnose(p, global, m, trusted);
    match off {
        Some(off) => {
            v.offset = off as isize;
            v.message = format!("{}: {}", instruction(p, m, off), why).into();
        }
        None => v.message = why.into(),
    }
    v
}

/// The instruction at `off` in method `m`: its name and operand bytes.
#[cfg(feature = "infer")]
fn instruction(p: &VProgram, m: usize, off: usize) -> String {
    use toit_spec::v2::bytecodes::{OPCODE_LENGTHS2, OPCODE_NAMES2};
    let Some(info) = p.methods.get(m) else { return "(no method)".into() };
    let end = info.end();
    let at = info.entry as usize + off;
    let Some(&op) = p.bytecodes.get(at).filter(|_| at < end) else { return "(no instruction)".into() };
    let Some(name) = OPCODE_NAMES2.get(op as usize) else { return format!("bad opcode {}", op) };
    let mut text = name.to_string();
    for i in 1..OPCODE_LENGTHS2[op as usize] as usize {
        match p.bytecodes.get(at + i).filter(|_| at + i < end) {
            Some(b) => text.push_str(&format!(" {}", b)),
            None => text.push_str(" (past the end)"),
        }
    }
    text
}
