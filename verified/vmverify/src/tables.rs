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

//! Test support (not on the verification path): the verifier's FFI input
//! (`toit_vmverify_input`: the program image and the primitive table)
//! saved to a file and loaded back into an owned buffer, so that a fuzz
//! driver (src/bin/toit_vmverify_fuzz.rs) can call `toit_vmverify_verify`
//! in-process on mutated copies of the exact memory the VM hands the
//! verifier.
//!
//! `toit.run --emit-canonical=FILE.tables PROGRAM` writes the file (any
//! other name writes the canonical form). The image's words that are
//! addresses inside it (tagged references, table pointers, external
//! contents) are relocated to the loaded copy.

use crate::ffi::VerifyInput;
use toit_verified_core::layout::*;

const MAGIC: &[u8; 8] = b"TVMIMG01";

unsafe fn bytes<'a, T>(ptr: *const T, len: usize) -> &'a [u8] {
    if len == 0 { &[] } else { std::slice::from_raw_parts(ptr as *const u8, len * std::mem::size_of::<T>()) }
}

/// Writes `input` (image, primitive table) to `path`.
///
/// # Safety
/// As `toit_vmverify_verify`.
pub unsafe fn save(input: &VerifyInput, path: &str) -> std::io::Result<()> {
    let mut out: Vec<u8> = Vec::new();
    out.extend_from_slice(MAGIC);
    let header = [
        WORD_SIZE, input.program as usize, input.program_size, input.prim_module_count,
        input.prim_arities_length, input.trusted,
    ];
    for h in header {
        out.extend_from_slice(&(h as u64).to_le_bytes());
    }
    out.extend_from_slice(bytes(input.program, input.program_size));
    out.extend_from_slice(bytes(input.prim_counts, input.prim_module_count));
    out.extend_from_slice(bytes(input.prim_arities, input.prim_arities_length));
    std::fs::write(path, out)
}

/// Owned copies of the verifier's input; `input()` points into them.
pub struct Tables {
    /// The program image, in words (so it is word aligned), from the
    /// `Program` object on.
    pub image: Vec<usize>,
    pub image_bytes: usize,
    pub prim_counts: Vec<u32>,
    pub prim_arities: Vec<u8>,
    pub trusted: bool,
}

struct Reader<'a> {
    data: &'a [u8],
    at: usize,
}

impl<'a> Reader<'a> {
    fn take(&mut self, n: usize) -> Result<&'a [u8], String> {
        let end = self.at.checked_add(n).filter(|e| *e <= self.data.len()).ok_or("truncated tables file")?;
        let r = &self.data[self.at..end];
        self.at = end;
        Ok(r)
    }

    fn u64(&mut self) -> Result<usize, String> {
        Ok(u64::from_le_bytes(self.take(8)?.try_into().unwrap()) as usize)
    }

    fn vec<T: Copy>(&mut self, n: usize) -> Result<Vec<T>, String> {
        let size = std::mem::size_of::<T>();
        let raw = self.take(n.checked_mul(size).ok_or("bad length")?)?;
        let mut v: Vec<T> = Vec::with_capacity(n);
        // SAFETY: T is plain old data (integers) of `size` bytes.
        unsafe {
            std::ptr::copy_nonoverlapping(raw.as_ptr(), v.as_mut_ptr() as *mut u8, raw.len());
            v.set_len(n);
        }
        Ok(v)
    }
}

impl Tables {
    pub fn load(path: &str) -> Result<Tables, String> {
        let data = std::fs::read(path).map_err(|e| format!("{}: {}", path, e))?;
        let mut r = Reader { data: &data, at: 0 };
        if r.take(8)? != MAGIC {
            return Err(format!("{}: not a tables file", path));
        }
        let mut h = [0usize; 6];
        for x in h.iter_mut() {
            *x = r.u64()?;
        }
        let [word, start, size, npm, npa, trusted] = h;
        if word != WORD_SIZE {
            return Err("word size differs".into());
        }
        let raw = r.take(size)?;
        let mut t = Tables {
            image: vec![0usize; size.div_ceil(WORD_SIZE)],
            image_bytes: size,
            prim_counts: r.vec(npm)?,
            prim_arities: r.vec(npa)?,
            trusted: trusted != 0,
        };
        // SAFETY: the image buffer has at least `size` bytes.
        unsafe { std::ptr::copy_nonoverlapping(raw.as_ptr(), t.image.as_mut_ptr() as *mut u8, size) };
        t.relocate(start);
        Ok(t)
    }

    /// A copy, with the references moved to the copy's image.
    pub fn duplicate(&self) -> Tables {
        let mut t = Tables {
            image: self.image.clone(),
            image_bytes: self.image_bytes,
            prim_counts: self.prim_counts.clone(),
            prim_arities: self.prim_arities.clone(),
            trusted: self.trusted,
        };
        t.relocate(self.start());
        t
    }

    pub fn start(&self) -> usize {
        self.image.as_ptr() as usize
    }

    /// Moves addresses into the image from `old` (the VM's address) to the
    /// loaded copy: tagged references, and untagged word-aligned addresses
    /// (table pointers, external contents).
    fn relocate(&mut self, old: usize) {
        let new = self.start();
        let end = old + self.image_bytes;
        let fix = |w: &mut usize| {
            if *w & NON_SMI_TAG_MASK == HEAP_TAG {
                let a = *w - HEAP_TAG;
                if old <= a && a < end { *w = a - old + new + HEAP_TAG; }
            } else if *w & (WORD_SIZE - 1) == 0 && old <= *w && *w < end {
                *w = *w - old + new;
            }
        };
        self.image.iter_mut().for_each(fix);
    }

    /// The verifier's input over these buffers.
    pub fn input(&mut self) -> VerifyInput {
        VerifyInput {
            program: self.image.as_ptr() as *const u8,
            program_size: self.image_bytes,
            prim_counts: self.prim_counts.as_ptr(),
            prim_module_count: self.prim_counts.len(),
            prim_arities: self.prim_arities.as_ptr(),
            prim_arities_length: self.prim_arities.len(),
            trusted: self.trusted as usize,
            certificate: core::ptr::null(),
            certificate_length: 0,
            progress: None,
            progress_context: core::ptr::null_mut(),
        }
    }
}
