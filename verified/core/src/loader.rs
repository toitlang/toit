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

//! The loader (format note 24): the core's program from the program image
//! the verifier accepted, read in place.
//!
//! `toit_v2_run` derives the image's bytes as one slice (the core's
//! derivation point of the image memory) and hands them with the verdict
//! record's meaning (`Recorded`: `image_ok` of these bytes, TRUSTED: the
//! verdict bit, its epoch and the checksum bind the verdict to the bytes)
//! to `load_accepted`, which reads the layout with the verifier's own reader
//! (`toit_spec::v2::image::x_layout`), makes the core's tables views of the
//! same bytes (`Table::from_slice` of `image::cast_*`), and takes the
//! abstract program, the certificate and the mode from `image_ok` (a
//! `choose` of its witness). So the tables the core runs are the bytes the
//! verifier read (`from_image`), and `prog_rel`, which the run loop needs,
//! is proved (`lemma_prog_rel`) instead of assumed; `theorem_loaded`
//! derives `theorem::loaded` from `from_image` and `started`, the C++
//! contract of the initial state (the process' heap model starts with the
//! program heap at the image's addresses, then the stack and task
//! `prepare_process_v2` made).

use vstd::prelude::*;
use crate::layout::*;
use crate::view::*;
use crate::exec::*;
use crate::abs::*;
use crate::ffi::Accepted;
#[cfg(verus_keep_ghost)]
use crate::theorem::loaded;
use toit_spec::types::{Value, HeapObj};
use toit_spec::v2::types::Program2;
use toit_spec::v2::image as im;
use toit_spec::v2::image::{Witness, Layout};
use toit_spec::v2::verifier::Cert;
use toit_spec::xvec::{ix, subslice};
#[cfg(verus_keep_ghost)]
use toit_spec::v2::image::{image_ok, witness_ok, image_rel, tables_rel, layout_of, layout_bounds,
    lemma_layout_bounds, val_of, vals_at, obj_at, lemma_obj_header, builtin_rel, roots_ok, oddball_root,
    root_obj, le16s, le32s, lei32s, lews, lew, fo, smi_of};
#[cfg(verus_keep_ghost)]
use toit_spec::v2::verifier::{accepts, prim_entry};
#[cfg(verus_keep_ghost)]
use toit_spec::v2::vprog::{vdecode, minfo, table_ok};
#[cfg(verus_keep_ghost)]
use toit_spec::v2::sound::loaded_ok;
#[cfg(verus_keep_ghost)]
use toit_spec::v2::prim::initial_state;

verus! {

/// The primitive table the policy tables of the context describe: module
/// `m` has `counts[m]` entries from `starts[m]` on.
pub open spec fn policy_view(policy: Seq<u8>, counts: Seq<u32>, starts: Seq<u32>) -> Seq<Seq<int>> {
    Seq::new(counts.len(), |m: int| Seq::new(counts[m] as nat, |i: int| prim_entry(policy[starts[m] as int + i])))
}

/// The policy tables have a start for every count, and every module's
/// entries lie in the table.
pub open spec fn policy_shape(policy: Seq<u8>, counts: Seq<u32>, starts: Seq<u32>) -> bool {
    &&& starts.len() == counts.len()
    &&& forall|m: int| 0 <= m < counts.len() ==> #[trigger] starts[m] as int + counts[m] as int <= policy.len()
}

/// An image with what its verdict record says about it.
pub struct Recorded<'a> {
    img: &'a [u8],
    start: usize,
    trusted: bool,
    policy: Table<u8>,
    counts: Table<u32>,
    starts: Table<u32>,
}

impl<'a> Recorded<'a> {
    #[verifier::type_invariant]
    spec fn inv(&self) -> bool {
        image_ok(self.start, self.img@, self.trusted, policy_view(self.policy@, self.counts@, self.starts@))
    }

    /// The image's address, its bytes and the verifier's mode.
    pub closed spec fn rstart(&self) -> usize { self.start }
    pub closed spec fn rimg(&self) -> Seq<u8> { self.img@ }
    pub closed spec fn rtrusted(&self) -> bool { self.trusted }

    /// TRUSTED (the verdict record, format note 24): the bytes `img` of the
    /// image at `start` (after its allocation header) are the bytes the
    /// install-time verification (`image::verify_image`, proven: it
    /// accepts only if `image_ok`) accepted under the untrusted rules, with
    /// the primitive table the context's policy tables describe. What it
    /// rests on: `Interpreter::run_v2` passes `TOIT_V2_ACCEPTED` only for a
    /// method table `V2Verifier`'s accept path or `accept_recorded`
    /// marked, `accept_recorded` only for an allocation whose verdict bit
    /// carries this VM's verification epoch (`program_verified`), the
    /// allocation's checksum covers its bytes, flash is written only by the
    /// install path (which verifies before it commits), the install size is
    /// the size the header records, and the verdict was computed with the
    /// untrusted policy's verifier table, which the context passes
    /// (`V2MethodTable::runs_verified` takes a verdict only for the policy
    /// it was computed for). On hosts the launch verifies the same bytes
    /// in memory before the process starts. (The record's fields are the
    /// arguments.)
    #[verifier::external_body]
    pub fn untrusted(img: &'a [u8], start: usize, policy: Table<u8>, counts: Table<u32>, starts: Table<u32>) -> (r: Recorded<'a>)
        ensures r.rstart() == start, r.rimg() == img@, !r.rtrusted(),
    {
        Recorded { img, start, trusted: false, policy, counts, starts }
    }

    /// TRUSTED (verified/core/EXPERIMENT-trusted.md, TRUSTED.md section 6,
    /// Loader): a trusted program (the system process, first-party code)
    /// that the launch did not verify: its image would be accepted under
    /// the trusted rules (we trust the compiler for first-party code; debug
    /// builds and -Xverify check it). `Interpreter::run_v2` passes
    /// `TOIT_V2_TRUSTED` only for a process whose policy is not untrusted;
    /// untrusted processes never get here. (Replaces
    /// `Accepted::trusted_program` and the loader's `assume_new`s. The
    /// record's fields are the arguments.)
    #[verifier::external_body]
    pub fn trusted_program(img: &'a [u8], start: usize, policy: Table<u8>, counts: Table<u32>, starts: Table<u32>) -> (r: Recorded<'a>)
        ensures r.rstart() == start, r.rimg() == img@, r.rtrusted(),
    {
        Recorded { img, start, trusted: true, policy, counts, starts }
    }
}

/// The core's tables are views of the image's bytes `p.img@` at the offsets
/// of its layout, and the cached words are table entries.
pub open spec fn tables_of_image(p: &Program) -> bool {
    let s = p.img@;
    let start = p.ro_start;
    &&& layout_of(start, s) is Some
    &&& ({
        let l = layout_of(start, s)->0;
        &&& p.ro_size == s.len()
        &&& p.code@ == s.subrange(l.bytecodes.off as int, l.bytecodes.off + l.bytecodes.n)
        &&& p.code.even()
        &&& p.methods@ == le32s(s, l.records.off as int, l.records.n as int)
        &&& p.dispatch@ == lei32s(s, l.dispatch.off as int, l.dispatch.n as int)
        &&& p.class_bits@ == le16s(s, l.class_bits.off as int, l.class_bits.n as int)
        &&& p.class_check_ids@ == le16s(s, l.class_check_ids.off as int, l.class_check_ids.n as int)
        &&& p.interface_check_offsets@ == le16s(s, l.interface_check_offsets.off as int, l.interface_check_offsets.n as int)
        &&& p.invoke_offsets@ == lei32s(s, fo(im::P_INVOKE), im::INVOKE_N as int)
        &&& p.entry_points@ == lei32s(s, fo(im::P_ENTRY), im::ENTRY_N as int)
        &&& p.builtin@ == lews(s, fo(im::P_BUILTIN), im::BUILTIN_N as int)
        &&& p.roots@ == lews(s, fo(im::P_ROOTS), im::ROOTS_N as int)
        &&& p.literals@ == lews(s, l.literals.off as int, l.literals.n as int)
        &&& p.max_height == l.max_height
    })
    &&& p.null == p.roots@[ROOT_NULL as int]
    &&& p.true_ == p.roots@[ROOT_TRUE as int]
    &&& p.false_ == p.roots@[ROOT_FALSE as int]
    &&& p.smi_class_id == p.builtin@[BUILTIN_SMI as int] >> 1usize
    &&& p.list_class_id == p.builtin@[BUILTIN_LIST as int] >> 1usize
    &&& p.byte_array_slice_class_id == p.builtin@[BUILTIN_BYTE_ARRAY_SLICE as int] >> 1usize
    &&& p.byte_array_cow_class_id == p.builtin@[BUILTIN_BYTE_ARRAY_COW as int] >> 1usize
    &&& p.large_array_class_id == p.builtin@[BUILTIN_LARGE_ARRAY as int] >> 1usize
    &&& p.lazy_initializer_class_id == p.builtin@[BUILTIN_LAZY_INITIALIZER as int] >> 1usize
    &&& policy_shape(p.policy@, p.policy_counts@, p.policy_starts@)
}

/// The program was loaded from an image the verifier accepted: its tables
/// are the image's, and its abstract program, certificate and mode are a
/// meaning of the image that `image_ok` gives (`p.wit@`).
pub open spec fn from_image(p: &Program) -> bool {
    &&& tables_of_image(p)
    &&& witness_ok(p.ro_start, p.img@, p.trusted@, policy_view(p.policy@, p.policy_counts@, p.policy_starts@), p.wit@)
    &&& p.ap@ == p.wit@.ap
    &&& p.cert@ == p.wit@.c
    &&& p.unchecked == p.trusted@
}

/// The policy tables have the shape `policy_view` reads.
fn x_policy_shape(policy: &Table<u8>, counts: &Table<u32>, starts: &Table<u32>) -> (r: bool)
    ensures r == policy_shape(policy@, counts@, starts@),
{
    if starts.len() != counts.len() {
        return false;
    }
    let mut m = 0;
    while m < counts.len()
        invariant
            m <= counts@.len(), starts@.len() == counts@.len(),
            forall|j: int| 0 <= j < m ==> #[trigger] starts@[j] as int + counts@[j] as int <= policy@.len(),
        decreases counts@.len() - m,
    {
        if starts.at(m) as u64 + counts.at(m) as u64 > policy.len() as u64 {
            return false;
        }
        m += 1;
    }
    true
}

/// The core's program from the image `img` at `start` (after its
/// allocation header), with the ghost abstract program `ap`, certificate
/// `cert`, verifier mode `trusted` and witness `wit`; `None` if the image
/// has no layout (then nothing runs), the policy tables have no shape or a
/// table is too large for the core.
fn build(img: &[u8], start: usize, unchecked: bool, policy: Table<u8>, counts: Table<u32>, starts: Table<u32>,
         preempt_a_lot: bool, Ghost(ap): Ghost<Program2>, Ghost(cert): Ghost<Cert>, Ghost(trusted): Ghost<bool>,
         Ghost(wit): Ghost<Witness>) -> (r: Option<Program>)
    ensures
        r matches Some(p) ==> tables_of_image(&p) && p.img@ == img@ && p.ro_start == start
            && p.ap@ == ap && p.cert@ == cert && p.trusted@ == trusted && p.wit@ == wit
            && p.unchecked == unchecked && p.policy@ == policy@ && p.policy_counts@ == counts@
            && p.policy_starts@ == starts@ && p.preempt_a_lot == preempt_a_lot
            && p.methods@.len() >= 1 && p.methods@.len() < MAX_TABLE && p.code@.len() < MAX_TABLE
            && p.literals@.len() >= FAILURE_LITERALS,
{
    if !x_policy_shape(&policy, &counts, &starts) {
        return None;
    }
    let l = match im::x_layout(start, img) { Some(l) => l, None => return None };
    proof { lemma_layout_bounds(start, img@); }
    if l.literals.n < FAILURE_LITERALS || l.records.n >= MAX_TABLE {
        return None;
    }
    let code = match Table::<u8>::from_slice_even(subslice(img, l.bytecodes.off, l.bytecodes.off + l.bytecodes.n)) {
        Some(t) => t,
        None => return None,
    };
    let methods = match im::cast_u32(img, l.records.off, l.records.n) { Some(t) => Table::from_slice(t), None => return None };
    let dispatch = match im::cast_i32(img, l.dispatch.off, l.dispatch.n) { Some(t) => Table::from_slice(t), None => return None };
    let class_bits = match im::cast_u16(img, l.class_bits.off, l.class_bits.n) { Some(t) => Table::from_slice(t), None => return None };
    let class_check_ids = match im::cast_u16(img, l.class_check_ids.off, l.class_check_ids.n) { Some(t) => Table::from_slice(t), None => return None };
    let interface_check_offsets = match im::cast_u16(img, l.interface_check_offsets.off, l.interface_check_offsets.n) {
        Some(t) => Table::from_slice(t),
        None => return None,
    };
    let invoke = match im::cast_i32(img, im::P_INVOKE - im::IMAGE_HEADER, im::INVOKE_N) { Some(t) => Table::from_slice(t), None => return None };
    let entry = match im::cast_i32(img, im::P_ENTRY - im::IMAGE_HEADER, im::ENTRY_N) { Some(t) => Table::from_slice(t), None => return None };
    let builtin_s = match im::cast_usize(img, im::P_BUILTIN - im::IMAGE_HEADER, im::BUILTIN_N) { Some(t) => t, None => return None };
    let roots_s = match im::cast_usize(img, im::P_ROOTS - im::IMAGE_HEADER, im::ROOTS_N) { Some(t) => t, None => return None };
    let literals = match im::cast_usize(img, l.literals.off, l.literals.n) { Some(t) => Table::from_slice(t), None => return None };
    let builtin_id = |k: usize| -> (r: usize)
        requires k < im::BUILTIN_N, builtin_s@.len() == im::BUILTIN_N,
        ensures r == builtin_s@[k as int] >> 1usize,
    {
        ix(builtin_s, k) >> 1usize
    };
    let null = ix(roots_s, ROOT_NULL);
    let true_ = ix(roots_s, ROOT_TRUE);
    let false_ = ix(roots_s, ROOT_FALSE);
    let p = Program {
        code,
        methods,
        dispatch,
        class_bits,
        class_check_ids,
        interface_check_offsets,
        invoke_offsets: invoke,
        entry_points: entry,
        builtin: Table::from_slice(builtin_s),
        roots: Table::from_slice(roots_s),
        literals,
        policy,
        policy_counts: counts,
        policy_starts: starts,
        ro_start: start,
        ro_size: img.len(),
        max_height: l.max_height,
        preempt_a_lot,
        unchecked,
        null,
        true_,
        false_,
        smi_class_id: builtin_id(BUILTIN_SMI),
        list_class_id: builtin_id(BUILTIN_LIST),
        byte_array_slice_class_id: builtin_id(BUILTIN_BYTE_ARRAY_SLICE),
        byte_array_cow_class_id: builtin_id(BUILTIN_BYTE_ARRAY_COW),
        large_array_class_id: builtin_id(BUILTIN_LARGE_ARRAY),
        lazy_initializer_class_id: builtin_id(BUILTIN_LAZY_INITIALIZER),
        ap: Ghost(ap),
        cert: Ghost(cert),
        trusted: Ghost(trusted),
        img: Ghost(img@),
        wit: Ghost(wit),
    };
    Some(p)
}

/// The program of an image whose verdict record accepts it, and the token
/// of the verified run loop: its tables are the bytes the verifier read,
/// its abstract program and certificate the verifier's (`from_image`).
/// `None` if the image's layout or the policy tables do not have the shape
/// the core needs (the process is terminated without running).
pub fn load_accepted(r: Recorded, preempt_a_lot: bool) -> (res: Option<(Program, Accepted)>)
    ensures
        res matches Some(x) ==> from_image(&x.0) && x.0.ro_start == r.rstart() && x.0.img@ == r.rimg()
            && x.0.trusted@ == r.rtrusted() && x.0.preempt_a_lot == preempt_a_lot,
{
    proof { use_type_invariant(&r); }
    let ghost pa = policy_view(r.policy@, r.counts@, r.starts@);
    let ghost w = choose|w: Witness| #[trigger] witness_ok(r.start, r.img@, r.trusted, pa, w);
    let trusted = r.trusted;
    let Recorded { img, start, policy, counts, starts, .. } = r;
    match build(img, start, trusted, policy, counts, starts, preempt_a_lot, Ghost(w.ap), Ghost(w.c), Ghost(trusted), Ghost(w)) {
        Some(p) => {
            proof {
                assert(w.ap.unchecked == trusted);
            }
            Some((p, Accepted::new()))
        }
        None => None,
    }
}

/// The program of an image the launch did not verify (the checked loop,
/// hosts): no abstract program (`arbitrary` ghosts; the checked loop
/// checks every stuck state at run time).
pub fn load_unverified(img: &[u8], start: usize, unchecked: bool, policy: Table<u8>, counts: Table<u32>,
                       starts: Table<u32>, preempt_a_lot: bool) -> (r: Option<Program>)
    ensures
        r matches Some(p) ==> p.ro_start == start && p.ro_size == img@.len() && p.unchecked == unchecked
            && p.preempt_a_lot == preempt_a_lot,
{
    build(img, start, unchecked, policy, counts, starts, preempt_a_lot, Ghost(arbitrary()), Ghost(arbitrary()),
          Ghost(arbitrary()), Ghost(arbitrary()))
}

// ---------------------------------------------------------------------------
// The load record: the program loaded once, when the process group is
// created (format note 24, "The load record").

/// `LoadRecord::stored` of a record that holds a program.
pub const LOAD_STORED: usize = 0x4c4f4144;  // "LOAD"

/// What a program is loaded from: the context's program allocation, the
/// verdict (`V2_ACCEPTED`, `V2_TRUSTED` or neither), the unchecked mode and
/// the policy tables, as `toit_v2_context` has them (addresses as words).
#[derive(Clone, Copy)]
#[repr(C)]
pub struct LoadKey {
    pub program: usize,
    pub program_size: usize,
    pub accepted: usize,
    pub unchecked: usize,
    pub policy_arities: usize,
    pub policy_arities_length: usize,
    pub policy_counts: usize,
    pub policy_starts: usize,
    pub policy_modules: usize,
}

impl LoadKey {
    /// The two keys are the same.
    #[inline(always)]
    pub fn same(&self, o: &LoadKey) -> (r: bool)
        ensures r ==> *self == *o,
    {
        self.program == o.program && self.program_size == o.program_size && self.accepted == o.accepted
            && self.unchecked == o.unchecked && self.policy_arities == o.policy_arities
            && self.policy_arities_length == o.policy_arities_length && self.policy_counts == o.policy_counts
            && self.policy_starts == o.policy_starts && self.policy_modules == o.policy_modules
    }
}

/// What the loader established for a program loaded from `key`: the
/// program's image is the key's allocation after its header, and for an
/// accepted (trusted) verdict the program was loaded from that image as the
/// verifier accepted it under the untrusted (trusted) rules (`from_image`);
/// what `load_accepted` and `load_unverified` give `toit_v2_run` before
/// the load record.
pub open spec fn load_ok(key: LoadKey, p: &Program) -> bool {
    &&& p.ro_start as int == key.program as int + im::IMAGE_HEADER as int
    &&& p.ro_size as int + im::IMAGE_HEADER as int == key.program_size as int
    &&& key.accepted == V2_ACCEPTED ==> from_image(p) && !p.trusted@
    &&& key.accepted == V2_TRUSTED ==> from_image(p) && p.trusted@
}

/// The load record of a process group (`V2MethodTable::load_record`, C++):
/// the program `prepare` loaded when the group was created, with the key it
/// was loaded from. Its meaning is its type invariant, which the
/// constructions here establish (`prepare`) and `recall` uses: a stored
/// record holds a program with `load_ok` for its key.
#[repr(C)]
pub struct LoadRecord {
    stored: usize,
    key: LoadKey,
    program: Option<Program>,
}

impl LoadRecord {
    #[verifier::type_invariant]
    spec fn inv(&self) -> bool {
        self.stored == LOAD_STORED ==> (self.program matches Some(p) && load_ok(self.key, &p))
    }

    /// Whether the record holds a program.
    pub fn is_stored(&self) -> (r: bool) {
        self.stored == LOAD_STORED
    }

    /// The record of a program that could not be loaded.
    pub fn none(key: LoadKey) -> (r: LoadRecord) {
        LoadRecord { stored: 0, key, program: None }
    }
}

/// Loads the program of `key` (its image `img`, the allocation's bytes
/// after its header, as `toit_v2_prepare` derives them; `None` if they
/// cannot be derived) once, for the record of its process group: with the
/// verdict record's meaning (`Recorded`) for an accepted or trusted
/// program, as `toit_v2_run` did at every entry before the record.
pub fn prepare(key: LoadKey, img: Option<&[u8]>, policy: Table<u8>, counts: Table<u32>, starts: Table<u32>)
    -> (r: LoadRecord)
{
    let img = match img { Some(s) => s, None => return LoadRecord::none(key) };
    let start = match key.program.checked_add(im::IMAGE_HEADER) { Some(s) => s, None => return LoadRecord::none(key) };
    if key.program_size < im::IMAGE_HEADER || img.len() != key.program_size - im::IMAGE_HEADER {
        return LoadRecord::none(key);
    }
    let loaded = if key.accepted == V2_ACCEPTED {
        let r = Recorded::untrusted(img, start, policy, counts, starts);
        match load_accepted(r, false) { Some((p, _)) => Some(p), None => None }
    } else if key.accepted == V2_TRUSTED {
        let r = Recorded::trusted_program(img, start, policy, counts, starts);
        match load_accepted(r, false) { Some((p, _)) => Some(p), None => None }
    } else {
        load_unverified(img, start, key.unchecked != 0, policy, counts, starts, false)
    };
    match loaded {
        Some(p) => LoadRecord { stored: LOAD_STORED, key, program: Some(p) },
        None => LoadRecord::none(key),
    }
}

/// `load_ok` does not read the program's `preempt_a_lot` flag (`recall`
/// sets it). A lemma of its own, with the definitions below the tables
/// hidden (only the fields matter): proved inside `recall`, it used half
/// of that function's resource limit.
#[verifier::spinoff_prover]
proof fn lemma_load_ok_preempt(key: LoadKey, p0: Program, p: Program)
    requires load_ok(key, &p0), p == (Program { preempt_a_lot: p.preempt_a_lot, ..p0 }),
    ensures load_ok(key, &p),
{
    hide(layout_of);
    hide(witness_ok);
    hide(policy_view);
    hide(policy_shape);
    hide(le32s);
    hide(lei32s);
    hide(le16s);
    hide(lews);
}

/// The program of a load record, for a run of a process of the record's
/// group whose context has the key `key`, with the run's `preempt_a_lot`
/// flag; `None` if the record holds no program or was loaded from another
/// key (then nothing runs). The program is the one `prepare` loaded, with
/// `load_ok` for `key`; the token of the verified run loop for an accepted
/// or trusted program.
pub fn recall(r: LoadRecord, key: &LoadKey, preempt_a_lot: bool) -> (res: Option<(Program, Option<Accepted>)>)
    ensures
        res matches Some(x) ==> load_ok(*key, &x.0) && x.0.preempt_a_lot == preempt_a_lot
            && (x.1 is Some <==> (key.accepted == V2_ACCEPTED || key.accepted == V2_TRUSTED)),
{
    proof { use_type_invariant(&r); }
    if r.stored != LOAD_STORED || !r.key.same(key) {
        return None;
    }
    let LoadRecord { program, .. } = r;
    match program {
        Some(p) => {
            let mut p = p;
            let ghost p0 = p;
            p.preempt_a_lot = preempt_a_lot;
            proof { lemma_load_ok_preempt(*key, p0, p); }
            let token = if key.accepted == V2_ACCEPTED || key.accepted == V2_TRUSTED { Some(Accepted::new()) } else { None };
            Some((p, token))
        }
        None => None,
    }
}

// ---------------------------------------------------------------------------
// The loader's contract, proved.

/// A builtin class id's word: its smi is the id, which is also the word
/// shifted right by one.
proof fn lemma_builtin_word(w: usize, v: u16)
    requires w & 1 == 0, smi_of(w) == v as i64,
    ensures w >> 1usize == v as usize, w == smi_word(v as i64),
{
    lemma_word_smi(w);
    assert(word_smi(w) == smi_of(w));
    assert(smi_word(v as i64) == w);
    lemma_smi_word_nat(v as i64);
    let vu = v as usize;
    assert(w == vu + vu);
    assert(w >> 1usize == vu) by (bit_vector)
        requires w == vu + vu, vu <= 0xffff;
}

/// A value of the image under the heap model's addresses (whose prefix is
/// the image's object addresses) is the word, and a constant of the
/// program heap.
proof fn lemma_val_enc(objs: Seq<HeapObj>, addr: Seq<usize>, wit: Witness, w: usize, v: Value,
                       start: usize, s: Seq<u8>, cb: Seq<u16>)
    requires
        val_of(wit.addrs, w, v),
        wit.addrs.len() == wit.heap0.len(),
        wit.heap0.len() <= objs.len(), wit.heap0.len() <= addr.len(),
        objs.subrange(0, wit.heap0.len() as int) == wit.heap0,
        addr.subrange(0, wit.heap0.len() as int) == wit.addrs,
        forall|i: int| 0 <= i < wit.heap0.len() ==> #[trigger] obj_at(start, s, cb, wit.addrs, wit.addrs[i], wit.heap0[i]),
    ensures w == enc(addr, v), const_ok(objs, v),
{
    match v {
        Value::Smi(i) => {
            lemma_word_smi(w);
            assert(word_smi(w) == smi_of(w));
        }
        Value::Obj(j) => {
            let n = wit.heap0.len() as int;
            assert(addr.subrange(0, n)[j as int] == addr[j as int]);
            assert(objs.subrange(0, n)[j as int] == objs[j as int]);
            lemma_obj_header(start, s, cb, wit.addrs, wit.addrs[j as int], wit.heap0[j as int]);
        }
        _ => {}
    }
}

/// The facts of `from_image` the proof of `prog_rel` uses (without
/// `accepts` and `loaded_ok`, which it does not need).
pub open spec fn image_facts(p: &Program) -> bool {
    &&& tables_of_image(p)
    &&& image_rel(p.ro_start, p.img@, p.trusted@, p.wit@)
    &&& table_ok(p.wit@.ap.bytecodes, le32s(p.img@, p.wit@.l.records.off as int, p.wit@.l.records.n as int))
    &&& roots_ok(p.wit@.ap, p.wit@.heap0)
    &&& p.ap@ == p.wit@.ap
    &&& p.unchecked == p.trusted@
}

/// The tables' part of `prog_rel`.
proof fn lemma_prog_tables(p: &Program)
    requires image_facts(p),
    ensures
        p.ap@.word_bits == WORD_BITS,
        p.code@ == p.ap@.bytecodes,
        p.unchecked == p.ap@.unchecked,
        p.methods@.len() == p.ap@.methods.len(),
        forall|i: int| 0 <= i < p.ap@.methods.len() ==>
            #[trigger] p.ap@.methods[i] == method_info(p.minfo(i), p.max_height),
        table_ok(p.code@, p.methods@),
        p.code.even(),
        p.max_height < 0x1_0000,
        p.dispatch@ == p.ap@.dispatch,
        p.class_bits@ == p.ap@.class_bits,
        p.class_check_ids@ == p.ap@.class_check_ids,
        p.interface_check_offsets@ == p.ap@.interface_check_offsets,
        p.invoke_offsets@ == p.ap@.invoke_offsets,
        p.entry_points@ == p.ap@.entry_points,
        p.builtin@.len() == p.ap@.builtin.len(),
        forall|k: int| 0 <= k < p.ap@.builtin.len() ==> #[trigger] p.builtin@[k] == smi_word(p.ap@.builtin[k] as i64),
        p.code@.len() < 0x1000_0000,
        p.smi_class_id == p.ap@.builtin[BUILTIN_SMI as int] as usize,
        p.list_class_id == p.ap@.builtin[BUILTIN_LIST as int] as usize,
        p.byte_array_slice_class_id == p.ap@.builtin[BUILTIN_BYTE_ARRAY_SLICE as int] as usize,
        p.byte_array_cow_class_id == p.ap@.builtin[BUILTIN_BYTE_ARRAY_COW as int] as usize,
        p.large_array_class_id == p.ap@.builtin[BUILTIN_LARGE_ARRAY as int] as usize,
        p.lazy_initializer_class_id == p.ap@.builtin[BUILTIN_LAZY_INITIALIZER as int] as usize,
{
    let w = p.wit@;
    let s = p.img@;
    let start = p.ro_start;
    let ap = p.ap@;
    let l = layout_of(start, s)->0;
    assert(w.l == l);
    lemma_layout_bounds(start, s);
    let code = s.subrange(l.bytecodes.off as int, l.bytecodes.off + l.bytecodes.n);
    let recs = le32s(s, l.records.off as int, l.records.n as int);
    assert(tables_rel(s, l, ap));
    assert(p.code@ == code && p.methods@ == recs);
    assert forall|i: int| 0 <= i < ap.methods.len() implies #[trigger] ap.methods[i] == method_info(p.minfo(i), p.max_height) by {
        assert(ap.methods[i] == minfo(vdecode(code, recs, i), l.max_height as u16));
    }
    assert(builtin_rel(s, ap.builtin));
    assert forall|k: int| 0 <= k < ap.builtin.len() implies #[trigger] p.builtin@[k] == smi_word(ap.builtin[k] as i64) by {
        let bw = lew(s, fo(im::P_BUILTIN) + im::WS * k);
        assert(p.builtin@[k] == bw);
        lemma_builtin_word(bw, ap.builtin[k]);
    }
    assert forall|k: int| 0 <= k < im::BUILTIN_N implies #[trigger] (p.builtin@[k] >> 1usize) == ap.builtin[k] as usize by {
        let bw = lew(s, fo(im::P_BUILTIN) + im::WS * k);
        assert(p.builtin@[k] == bw);
        lemma_builtin_word(bw, ap.builtin[k]);
    }
    assert(p.smi_class_id == ap.builtin[BUILTIN_SMI as int] as usize);
    assert(p.list_class_id == ap.builtin[BUILTIN_LIST as int] as usize);
    assert(p.byte_array_slice_class_id == ap.builtin[BUILTIN_BYTE_ARRAY_SLICE as int] as usize);
    assert(p.byte_array_cow_class_id == ap.builtin[BUILTIN_BYTE_ARRAY_COW as int] as usize);
    assert(p.large_array_class_id == ap.builtin[BUILTIN_LARGE_ARRAY as int] as usize);
    assert(p.lazy_initializer_class_id == ap.builtin[BUILTIN_LAZY_INITIALIZER as int] as usize);
}

/// The roots' and literals' part of `prog_rel`.
#[verifier::spinoff_prover]
proof fn lemma_prog_consts(p: &Program, objs: Seq<HeapObj>, addr: Seq<usize>)
    requires
        image_facts(p),
        p.wit@.heap0.len() <= objs.len(), p.wit@.heap0.len() <= addr.len(),
        objs.subrange(0, p.wit@.heap0.len() as int) == p.wit@.heap0,
        addr.subrange(0, p.wit@.heap0.len() as int) == p.wit@.addrs,
    ensures
        p.roots@.len() == p.ap@.roots.len(),
        forall|i: int| 0 <= i < p.ap@.roots.len() ==>
            #[trigger] p.roots@[i] == enc(addr, p.ap@.roots[i]) && const_ok(objs, p.ap@.roots[i]),
        p.literals@.len() == p.ap@.literals.len(),
        forall|i: int| 0 <= i < p.ap@.literals.len() ==>
            #[trigger] p.literals@[i] == enc(addr, p.ap@.literals[i]) && const_ok(objs, p.ap@.literals[i]),
        p.ap@.roots.len() > 2,
        p.ap@.roots[0] is Obj && p.ap@.roots[1] is Obj && p.ap@.roots[2] is Obj,
        p.null == p.roots@[0],
        p.true_ == p.roots@[1],
        p.false_ == p.roots@[2],
{
    let w = p.wit@;
    let s = p.img@;
    let start = p.ro_start;
    let ap = p.ap@;
    let l = layout_of(start, s)->0;
    assert(w.l == l);
    assert forall|i: int| 0 <= i < ap.roots.len() implies
        #[trigger] p.roots@[i] == enc(addr, ap.roots[i]) && const_ok(objs, ap.roots[i]) by {
        assert(val_of(w.addrs, lew(s, fo(im::P_ROOTS) + im::WS * i), ap.roots[i]));
        lemma_val_enc(objs, addr, w, lew(s, fo(im::P_ROOTS) + im::WS * i), ap.roots[i], start, s, ap.class_bits);
    }
    assert forall|i: int| 0 <= i < ap.literals.len() implies
        #[trigger] p.literals@[i] == enc(addr, ap.literals[i]) && const_ok(objs, ap.literals[i]) by {
        assert(val_of(w.addrs, lew(s, l.literals.off + im::WS * i), ap.literals[i]));
        lemma_val_enc(objs, addr, w, lew(s, l.literals.off + im::WS * i), ap.literals[i], start, s, ap.class_bits);
    }
    assert(oddball_root(ap, w.heap0, 0, im::BUILTIN_NULL_I + 0));
    assert(oddball_root(ap, w.heap0, 1, im::BUILTIN_NULL_I + 1));
    assert(oddball_root(ap, w.heap0, 2, im::BUILTIN_NULL_I + 2));
}

/// `prog_rel` of a program loaded from an image, for a heap model whose
/// objects and addresses start with the image's (`started`).
pub proof fn lemma_prog_rel(p: &Program, objs: Seq<HeapObj>, addr: Seq<usize>)
    requires
        from_image(p),
        p.wit@.heap0.len() <= objs.len(), p.wit@.heap0.len() <= addr.len(),
        objs.subrange(0, p.wit@.heap0.len() as int) == p.wit@.heap0,
        addr.subrange(0, p.wit@.heap0.len() as int) == p.wit@.addrs,
    ensures prog_rel(p, objs, addr),
{
    assert(image_facts(p));
    lemma_prog_tables(p);
    lemma_prog_consts(p, objs, addr);
}


/// The C++ contract of the initial state (TRUSTED: `prepare_process_v2`,
/// process creation and `Heap::new`, TRUSTED.md "Loader"): the machine
/// represents the spec's initial state of the image's program, heap and
/// globals (`refines` but for `prog_rel`, which `lemma_prog_rel` proves),
/// and the heap model's first objects are the program heap at the image's
/// object addresses.
pub open spec fn started(p: &Program, m: &Machine) -> bool {
    let w = p.wit@;
    let g = m.g@;
    let addr = m.heap.addrs();
    &&& g == initial_state(w.ap, w.heap0, w.globals0)
    &&& w.heap0.len() <= addr.len()
    &&& addr.subrange(0, w.heap0.len() as int) == w.addrs
    // `Machine::refines` without `prog_rel`.
    &&& m.stack_ok()
    &&& heap_model_ok(m.heap.objs(), addr, m.heap.class_bits())
    &&& m.heap.class_bits() == p.class_bits@
    &&& forall|i: int| 0 <= i < g.heap.len() ==> #[trigger] g.heap[i].ro == in_ro(p, addr[i])
    &&& g.heap == m.heap.objs()
    &&& m.words() == enc_seq(addr, g.stack)
    &&& forall|i: int| 0 <= i < g.stack.len() ==> #[trigger] encodable(addr, g.stack[i])
    &&& g.frames.len() > 0
    &&& m.ftop == FRAME_WORDS * g.frames.len()
    &&& frames_rel(m.mem@, g.frames)
    &&& m.bci == g.bci
    &&& m.globals@ == enc_seq(addr, g.globals)
    &&& forall|i: int| 0 <= i < g.globals.len() ==> #[trigger] encodable(addr, g.globals[i])
    &&& m.base == g.frames.last().base
    &&& m.method == g.frames.last().method
    &&& m.method < p.methods@.len()
    // The new process' heap accounting (quota.rs): the counters satisfy the
    // invariant (the base case, ESBMC heap-quota-run: the Process, ObjectHeap
    // and TwoSpaceHeap constructors on the initial page).
    &&& crate::quota::acct_ok(m.heap.acct())
}

/// The loader's contract (`theorem::loaded`) holds for a program loaded
/// from an accepted image whose process the C++ started (`started`): the
/// abstract program is accepted, the policy table the core reads is the
/// certificate's, the program heap and globals satisfy `loaded_ok`, the
/// machine refines the initial state (with `prog_rel` proved), and the
/// state is the spec's initial state.
pub proof fn theorem_loaded(p: &Program, m: &Machine)
    requires from_image(p), started(p, m),
    ensures loaded(p, m, p.wit@.heap0, p.wit@.globals0),
{
    let w = p.wit@;
    let g = m.g@;
    let objs = m.heap.objs();
    let addr = m.heap.addrs();
    let n = w.heap0.len() as int;
    // The initial state's heap starts with the program heap.
    assert(g.heap.subrange(0, n) =~= w.heap0);
    lemma_prog_rel(p, objs, addr);
    // The policy table is the certificate's.
    let pa = policy_view(p.policy@, p.policy_counts@, p.policy_starts@);
    assert(p.cert@.prim_arity == pa);
    assert(policy_rel(p));
    assert(m.refines(p));
}

} // verus!
