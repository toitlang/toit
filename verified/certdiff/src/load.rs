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

//! Loads a program from a tables file (`toit.run --verify
//! --emit-canonical=X.tables`) into the verifier's `VProgram`, as the VM's
//! verifier entry point does (`toit_vmverify_verify`): the image is read
//! in place by the proven reader `toit_spec::v2::image::x_read` (format
//! note 24).

use toit_spec::v2::image;
use toit_spec::v2::vprog::VProgram;
use toit_vmverify::ffi;
use toit_vmverify::tables::Tables;

pub struct Loaded {
    // The image's tables, read in place from the (leaked) loaded image.
    tables: image::Tables<'static>,
    pub global_count: u64,
    pub prim_arity: Vec<Vec<u8>>,
    pub trusted: bool,
}

impl Loaded {
    pub fn load(path: &str) -> Loaded {
        // Leaked: the image's tables point into it for the whole run.
        let t: &'static mut Tables = Box::leak(Box::new(Tables::load(path).unwrap_or_else(|e| panic!("{}", e))));
        let input = t.input();
        let (start, s) = unsafe { ffi::image(input.program, input.program_size) }
            .unwrap_or_else(|| panic!("{}: malformed program memory: program size", path));
        let counts: &[u32] = if input.prim_module_count == 0 { &[] } else {
            unsafe { std::slice::from_raw_parts(input.prim_counts, input.prim_module_count) }
        };
        let arities: &[u8] = if input.prim_arities_length == 0 { &[] } else {
            unsafe { std::slice::from_raw_parts(input.prim_arities, input.prim_arities_length) }
        };
        let mut prim_arity = Vec::new();
        let mut at = 0usize;
        for &n in counts {
            let e = at + n as usize;
            let module = arities.get(at..e).unwrap_or_else(|| panic!("{}: primitive table shorter than its counts", path));
            prim_arity.push(module.to_vec());
            at = e;
        }
        let tables = match image::x_read(start, s) {
            Ok((tables, _)) => tables,
            Err(b) => panic!("{}: malformed program memory: {} ({})", path,
                             toit_vmverify::verify::reason_text(b.reason), b.detail),
        };
        let global_count = tables.globals.len() as u64;
        let trusted = input.trusted != 0 || std::env::var("F3STUDY_TRUSTED").is_ok();
        Loaded { tables, global_count, prim_arity, trusted }
    }

    pub fn program(&self) -> VProgram<'_> {
        self.tables.program(self.trusted)
    }
}
