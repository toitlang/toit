// Copyright (C) 2026 Toit contributors.
//
// The format of an inter-process message (src/messaging.h, "The format"),
// shared by the encoder (../encoder, ../sender) and the decoder
// (../decoder): the header and the table of the out-of-line blocks, the
// blocks' ownership, and the grammar of the encoding.
//
// THE BLOCKS. A block is a malloced block p; its length l is entry j of the
// table of lengths, and its kind is the tag the encoding refers to it with:
// the j-th TAG_STRING or TAG_BYTE_ARRAY of the encoding, in order. A byte
// array's block has l bytes, all written; a string's has l + 1, all written
// (the last one is the terminator's: ObjectHeap::allocate_external_string
// reads memory[l] and may write it). A block may be larger than that.
//
// THE GRAMMAR. The encoding is a flat sequence of values, each a tag and
// what the tag announces (a cardinal, eight bytes, a cardinal and that many
// bytes; an array's or map's elements are the values that follow). So a
// small automaton (`mst`, one step per byte) tells for every byte whether
// it is a tag: `mrun` is its state after some bytes, `mkinds` the kinds of
// the blocks those bytes refer to (true: a string). The encoder keeps
// `mkinds` equal to the kinds of the blocks it entered in the table; the
// decoder reads the same grammar, so the tag it reads for block j is the
// tag the encoder wrote for it. Neither the bytes nor the table carry a
// kind the decoder could check: that a message comes from the encoder is
// the predicate msg_whole, which only the encoder's functions produce.
//
// The lemmas are proved in message_format.c (run.sh: `message-format`).

#ifndef TOIT_VF_MESSAGE_FORMAT_H
#define TOIT_VF_MESSAGE_FORMAT_H

#include <stdlib.h>
#include "objects.gen.h"
#include "radix.h"
//@ #include <listex.gh>

/*@

// ---------------------------------------------------------------------------
// The grammar.

// Before a byte: a tag; the k-th digit of a cardinal whose digits so far
// are acc (inl: a length, whose content follows); one of n > 0 raw bytes;
// or nothing the encoder writes.
inductive mst = m_tag | m_card(bool inl, int k, int acc) | m_raw(int n) | m_bad;

fixpoint mst m_after_card(bool inl, int v) { return inl && v != 0 ? m_raw(v) : m_tag; }

fixpoint mst m_after_tag(int b) {
  return b == TAG_NULL || b == TAG_TRUE || b == TAG_FALSE || b == TAG_STRING || b == TAG_BYTE_ARRAY ? m_tag :
         b == TAG_POSITIVE_SMI || b == TAG_NEGATIVE_SMI || b == TAG_ARRAY || b == TAG_MAP ? m_card(false, 0, 0) :
         b == TAG_STRING_INLINE || b == TAG_BYTE_ARRAY_INLINE ? m_card(true, 0, 0) :
         b == TAG_DOUBLE || b == TAG_LARGE_INTEGER ? m_raw(8) : m_bad;
}

fixpoint mst mstep(mst s, int b) {
  switch (s) {
    case m_tag: return m_after_tag(b);
    case m_card(inl, k, acc): return
      b >= 128 ? m_card(inl, k + 1, acc + (b - 128) * pow128(k)) : m_after_card(inl, acc + b * pow128(k));
    case m_raw(n): return n == 1 ? m_tag : m_raw(n - 1);
    case m_bad: return m_bad;
  }
}

// The kinds of the blocks the byte b refers to (one, or none).
fixpoint list<bool> mkind(mst s, int b) {
  switch (s) {
    case m_tag: return b == TAG_STRING ? cons(true, nil) : b == TAG_BYTE_ARRAY ? cons(false, nil) : nil;
    case m_card(inl, k, acc): return nil;
    case m_raw(n): return nil;
    case m_bad: return nil;
  }
}

fixpoint mst mrun(mst s, list<unsigned char> bs) {
  switch (bs) {
    case nil: return s;
    case cons(b, bs0): return mrun(mstep(s, b), bs0);
  }
}

fixpoint list<bool> mkinds(mst s, list<unsigned char> bs) {
  switch (bs) {
    case nil: return nil;
    case cons(b, bs0): return append(mkind(s, b), mkinds(mstep(s, b), bs0));
  }
}

// The state and the kinds after the first c bytes of an encoding.
fixpoint mst mat(list<unsigned char> bs, int c) { return mrun(m_tag, take(c, bs)); }
fixpoint list<bool> mtaken(list<unsigned char> bs, int c) { return mkinds(m_tag, take(c, bs)); }

lemma void mrun_append(mst s, list<unsigned char> xs, list<unsigned char> ys);
  requires true;
  ensures mrun(s, append(xs, ys)) == mrun(mrun(s, xs), ys) &*&
          mkinds(s, append(xs, ys)) == append(mkinds(s, xs), mkinds(mrun(s, xs), ys));

// The byte at c.
lemma void mat_step(list<unsigned char> bs, int c);
  requires 0 <= c &*& c < length(bs);
  ensures mat(bs, c + 1) == mstep(mat(bs, c), nth(c, bs)) &*&
          mtaken(bs, c + 1) == append(mtaken(bs, c), mkind(mat(bs, c), nth(c, bs)));

// The n raw bytes at c: the whole of what the state announces.
lemma void mat_raw(list<unsigned char> bs, int c, int n);
  requires 0 <= c &*& 0 < n &*& c + n <= length(bs) &*& mat(bs, c) == m_raw(n);
  ensures mat(bs, c + n) == m_tag &*& mtaken(bs, c + n) == mtaken(bs, c);

// The kinds of the first c bytes are the first ones of the whole.
lemma void mtaken_prefix(list<unsigned char> bs, int c, int i);
  requires 0 <= i &*& i < length(mtaken(bs, c));
  ensures nth(i, mtaken(bs, c)) == nth(i, mkinds(m_tag, bs)) &*& i < length(mkinds(m_tag, bs));

// ---------------------------------------------------------------------------
// The blocks.

// The bytes a block of content length l must have, all of them written.
fixpoint int block_bytes(int l, bool str) { return str ? l + 1 : l; }

// A block of a message: a malloced block (never at the null pointer: malloc's
// non-null branch, ../model/c_malloc.h) of at least those bytes, written.
predicate msg_block(void *p, int l, bool str;) =
  p != 0 &*& malloc_block(p, ?n) &*& 0 <= l &*& block_bytes(l, str) <= n &*& by_address(p) == true &*&
  uchars(p, block_bytes(l, str), _) &*& chars_((char *)p + block_bytes(l, str), n - block_bytes(l, str), _);

// The blocks ps, with their lengths and kinds.
predicate msg_blocks(list<void *> ps, list<unsigned int> ls, list<bool> ks;) =
  switch (ps) {
    case nil: return ls == nil &*& ks == nil;
    case cons(p, ps0): return
      ls != nil &*& ks != nil &*& msg_block(p, head(ls), head(ks)) &*& msg_blocks(ps0, tail(ls), tail(ks));
  };

// The block as the bytes free() takes.
lemma void msg_block_open(void *p);
  requires msg_block(p, ?l, ?str);
  ensures malloc_block(p, ?n) &*& chars_(p, n, _);

lemma void msg_blocks_length(list<void *> ps);
  requires [?f]msg_blocks(ps, ?ls, ?ks);
  ensures [f]msg_blocks(ps, ls, ks) &*& length(ls) == length(ps) &*& length(ks) == length(ps);

lemma void msg_blocks_join(list<void *> xs, list<void *> ys);
  requires msg_blocks(xs, ?ls1, ?ks1) &*& msg_blocks(ys, ?ls2, ?ks2);
  ensures msg_blocks(append(xs, ys), append(ls1, ls2), append(ks1, ks2));

// ---------------------------------------------------------------------------
// The buffer.

// The offset of the encoding in a message of n blocks
// (messaging_encoding_offset): the header, n pointers and n lengths.
fixpoint int msg_offset(int n) { return MESSAGING_HEADER_SIZE + n * (sizeof(void *) + sizeof(unsigned int)); }

// The header and the table of the message m: the encoding's length, the n
// blocks ps and their lengths ls; the addresses the decoder computes from
// them lie in the buffer.
predicate msg_head(uint8 *m; int size, int n, list<void *> ps, list<unsigned int> ls) =
  uints((unsigned int *)m, 2, ?h) &*& size == nth(0, h) &*& n == nth(1, h) &*& 0 <= size &*& size <= UINT_MAX &*& 0 <= n &*& n <= UINT_MAX &*&
  pointers((void **)(m + MESSAGING_HEADER_SIZE), n, ps) &*&
  uints((unsigned int *)(m + MESSAGING_HEADER_SIZE + n * sizeof(void *)), n, ls) &*&
  pointer_within_limits(m + MESSAGING_HEADER_SIZE) == true &*&
  pointer_within_limits(m + MESSAGING_HEADER_SIZE + n * sizeof(void *)) == true &*&
  pointer_within_limits(m + msg_offset(n)) == true;

// The buffer of the message m: the malloced block, its header and table,
// the encoding bs and the rest of the block; ps are the blocks of the
// table, ls their lengths.
predicate msg_buf(uint8 *m; list<void *> ps, list<unsigned int> ls, list<unsigned char> bs) =
  malloc_block(m, ?cap) &*& msg_head(m, ?size, ?n, ps, ls) &*& msg_offset(n) + size <= cap &*&
  uchars(m + msg_offset(n), size, bs) &*& chars_((char *)m + msg_offset(n) + size, cap - msg_offset(n) - size, _);

// A whole message, as the encoder makes it: the buffer and every block of
// its table, each of the length the table and the kind the encoding give.
predicate msg_whole(uint8 *m) = msg_buf(m, ?ps, ?ls, ?bs) &*& msg_blocks(ps, ls, mkinds(m_tag, bs));

// ---------------------------------------------------------------------------
// The encoder's side: the bytes and the blocks written so far.

// The bytes bs refer to blocks of the kinds ks and end in the state s.
fixpoint bool fmt_at(list<unsigned char> bs, list<bool> ks, mst s) { return mrun(m_tag, bs) == s && mkinds(m_tag, bs) == ks; }

// The bytes cs of a cardinal: the first k digits, which make acc; or the
// whole of the value v.
fixpoint bool card_part(bool inl, list<unsigned char> cs, int k, int acc) {
  return mrun(m_card(inl, 0, 0), cs) == m_card(inl, k, acc) && mkinds(m_card(inl, 0, 0), cs) == nil;
}
fixpoint bool card_whole(bool inl, list<unsigned char> cs, int v) {
  return mrun(m_card(inl, 0, 0), cs) == m_after_card(inl, v) && mkinds(m_card(inl, 0, 0), cs) == nil;
}

lemma void card_part_step(bool inl, list<unsigned char> cs, int k, int acc, int d);
  requires card_part(inl, cs, k, acc) == true &*& 0 <= d &*& d < 128;
  ensures card_part(inl, append(cs, cons(d + 128, nil)), k + 1, acc + d * pow128(k)) == true &*&
          card_whole(inl, append(cs, cons(d, nil)), acc + d * pow128(k)) == true;

// One byte more: a tag that refers to no block, or a block's.
lemma void fmt_tag(list<unsigned char> bs, list<bool> ks, int b);
  requires fmt_at(bs, ks, m_tag) == true &*& b != TAG_STRING &*& b != TAG_BYTE_ARRAY;
  ensures fmt_at(append(bs, cons(b, nil)), ks, m_after_tag(b)) == true;
lemma void fmt_block(list<unsigned char> bs, list<bool> ks, int b);
  requires fmt_at(bs, ks, m_tag) == true &*& (b == TAG_STRING || b == TAG_BYTE_ARRAY);
  ensures fmt_at(append(bs, cons(b, nil)), append(ks, cons(b == TAG_STRING, nil)), m_tag) == true;
// A whole cardinal more; n raw bytes more.
lemma void fmt_card(list<unsigned char> bs, list<bool> ks, bool inl, list<unsigned char> cs, int v);
  requires fmt_at(bs, ks, m_card(inl, 0, 0)) == true &*& card_whole(inl, cs, v) == true;
  ensures fmt_at(append(bs, cs), ks, m_after_card(inl, v)) == true;
lemma void fmt_raw(list<unsigned char> bs, list<bool> ks, list<unsigned char> rs);
  requires fmt_at(bs, ks, length(rs) == 0 ? m_tag : m_raw(length(rs))) == true;
  ensures fmt_at(append(bs, rs), ks, m_tag) == true;

// The bytes a call added: bs1 is bs and then those.
fixpoint list<unsigned char> added(list<unsigned char> bs, list<unsigned char> bs1) { return drop(length(bs), bs1); }
fixpoint bool grown(list<unsigned char> bs, list<unsigned char> bs1) { return bs1 == append(bs, added(bs, bs1)); }
lemma void added_append(list<unsigned char> bs, list<unsigned char> cs);
  requires true;
  ensures added(bs, append(bs, cs)) == cs;

// A block entered in the table: its address, length and kind (true: a
// string), and the byte array whose external bytes it is, unless the
// encoder made (or was given) it (own).
inductive eblock = eblock(void *p, unsigned int l, bool str, bool own, void *from);
fixpoint void *eptr(eblock x) { switch (x) { case eblock(p, l, str, own, from): return p; } }
fixpoint unsigned int elen(eblock x) { switch (x) { case eblock(p, l, str, own, from): return l; } }
fixpoint bool ekind(eblock x) { switch (x) { case eblock(p, l, str, own, from): return str; } }
fixpoint bool eown(eblock x) { switch (x) { case eblock(p, l, str, own, from): return own; } }
fixpoint void *efrom(eblock x) { switch (x) { case eblock(p, l, str, own, from): return from; } }

// The blocks of xs that are the encoder's (own), or the others.
predicate eblocks(list<eblock> xs, bool own;) =
  switch (xs) {
    case nil: return true;
    case cons(x, xs0): return
      (eown(x) == own ? msg_block(eptr(x), elen(x), ekind(x)) : true) &*& eblocks(xs0, own);
  };
lemma void eblocks_snoc(list<eblock> xs, eblock x, bool own);
  requires eblocks(xs, own) &*& (eown(x) == own ? msg_block(eptr(x), elen(x), ekind(x)) : true);
  ensures eblocks(append(xs, cons(x, nil)), own);

// The table's two parts as the encoder writes them (memcpy): bytes.
fixpoint list<char> uint_chars(unsigned int v) { return chars_of_integers(sizeof(unsigned int), false, cons(v, nil)); }
predicate ptr_bytes(char *p, void *v;) =
  chars(p, sizeof(void *), chars_of_pointer(v)) &*& pointer_of_chars(chars_of_pointer(v)) == v;
predicate uint_bytes(char *p, unsigned int v;) =
  chars(p, sizeof(unsigned int), uint_chars(v)) &*& integers_of_chars(sizeof(unsigned int), false, uint_chars(v)) == cons(v, nil) &*& 0 <= v &*& v <= UINT_MAX;
predicate eptrs(char *p, list<eblock> xs;) =
  switch (xs) {
    case nil: return pointer_within_limits(p) == true;
    case cons(x, xs0): return ptr_bytes(p, eptr(x)) &*& eptrs(p + sizeof(void *), xs0);
  };
predicate elens(char *p, list<eblock> xs;) =
  switch (xs) {
    case nil: return pointer_within_limits(p) == true;
    case cons(x, xs0): return uint_bytes(p, elen(x)) &*& elens(p + sizeof(unsigned int), xs0);
  };
lemma void eptrs_snoc(char *p, list<eblock> xs, eblock x);
  requires eptrs(p, xs) &*& ptr_bytes(p + length(xs) * sizeof(void *), eptr(x));
  ensures eptrs(p, append(xs, cons(x, nil)));
lemma void elens_snoc(char *p, list<eblock> xs, eblock x);
  requires elens(p, xs) &*& uint_bytes(p + length(xs) * sizeof(unsigned int), elen(x));
  ensures elens(p, append(xs, cons(x, nil)));
lemma void eptrs_chars(char *p, list<eblock> xs);
  requires eptrs(p, xs);
  ensures chars(p, length(xs) * sizeof(void *), _);
lemma void elens_chars(char *p, list<eblock> xs);
  requires elens(p, xs);
  ensures chars(p, length(xs) * sizeof(unsigned int), _);
// A local unsigned int as the bytes memcpy reads, and back.
lemma void uint_to_chars(unsigned int *p);
  requires u_integer(p, ?v);
  ensures uint_bytes((void *)p, v) &*& has_type(p, &typeid(unsigned int)) == true;

// The table of t entries (n = length(xs) entered): both parts with room
// for the rest; when more were entered than it holds, bytes.
predicate etable(uint8 *m, int t, list<eblock> xs;) =
  length(xs) <= t ?
    eptrs((char *)m + MESSAGING_HEADER_SIZE, xs) &*&
    chars_((char *)m + MESSAGING_HEADER_SIZE + length(xs) * sizeof(void *), (t - length(xs)) * sizeof(void *), _) &*&
    elens((char *)m + MESSAGING_HEADER_SIZE + t * sizeof(void *), xs) &*&
    chars_((char *)m + MESSAGING_HEADER_SIZE + t * sizeof(void *) + length(xs) * sizeof(unsigned int), (t - length(xs)) * sizeof(unsigned int), _)
  :
    chars_((char *)m + MESSAGING_HEADER_SIZE, t * (sizeof(void *) + sizeof(unsigned int)), _);

// The first bytes of the room (cap bytes at b) hold the encoding bs so far;
// once it is longer than the room, what the room holds is not said.
predicate enc_bytes(uint8 *b, int cap, list<unsigned char> bs;) =
  length(bs) <= cap ? uchars(b, length(bs), bs) &*& uchars_(b + length(bs), cap - length(bs), _) : uchars_(b, cap, _);

// The blocks are counted up to one more than the table holds.
fixpoint int entered(int n, int t) { return n <= t ? n : t + 1; }

// The message the encoder finished: the header, the full table, the
// encoding and the rest of the buffer.
predicate ebuf(uint8 *m, int cap, list<unsigned char> bs, list<eblock> xs;) =
  uint_bytes((char *)m, length(bs)) &*&
  uint_bytes((char *)m + sizeof(unsigned int), length(xs)) &*&
  etable(m, length(xs), xs) &*& pointer_within_limits(m) == true &*& pointer_within_limits((char *)m + MESSAGING_HEADER_SIZE) == true &*&
  length(bs) <= cap &*& length(bs) <= MESSAGING_ENCODING_MAX_SIZE + 32 &*& length(xs) <= MESSAGING_ENCODING_MAX_EXTERNALS &*&
  uchars(m + msg_offset(length(xs)), length(bs), bs) &*&
  chars_((char *)m + msg_offset(length(xs)) + length(bs), cap - length(bs), _);

// The words of the header and the table have the types the decoder reads
// them with. C gives them these types: memcpy copied them from a uint32
// and from pointers (C11 6.5p6, the effective type of malloced memory);
// VeriFast has no rule for it, so it is a premise of msg_made.
fixpoint bool ptrs_typed(char *p, list<eblock> xs) {
  switch (xs) { case nil: return true; case cons(x, xs0): return has_type(p, &typeid(void *)) && ptrs_typed(p + sizeof(void *), xs0); }
}
fixpoint bool lens_typed(char *p, list<eblock> xs) {
  switch (xs) { case nil: return true; case cons(x, xs0): return has_type(p, &typeid(unsigned int)) && lens_typed(p + sizeof(unsigned int), xs0); }
}
fixpoint bool words_typed(uint8 *m, list<eblock> xs) {
  return has_type(m, &typeid(unsigned int)) && has_type((char *)m + sizeof(unsigned int), &typeid(unsigned int)) &&
         ptrs_typed((char *)m + MESSAGING_HEADER_SIZE, xs) &&
         lens_typed((char *)m + MESSAGING_HEADER_SIZE + length(xs) * sizeof(void *), xs);
}

// THE LINK between the two sides: the finished message, with its blocks
// (the encoder's, and those the byte arrays gave up: MessageEncoder::
// take_buffer), is the whole message the decoder is proved for.
lemma void msg_made(uint8 *m);
  requires ebuf(m, ?cap, ?bs, ?xs) &*& malloc_block(m, msg_offset(length(xs)) + cap) &*& eblocks(xs, true) &*& eblocks(xs, false) &*&
           fmt_at(bs, map(ekind, xs), m_tag) == true &*& words_typed(m, xs) == true;
  ensures msg_whole(m);

// The table has n entries.
lemma void msg_head_length(uint8 *m);
  requires [?f]msg_head(m, ?size, ?n, ?ps, ?ls);
  ensures [f]msg_head(m, size, n, ps, ls) &*& length(ps) == n &*& length(ls) == n;

// The buffer of a message as the bytes of its malloced block (to free it).
lemma void msg_buf_chars(uint8 *m);
  requires msg_buf(m, ?ps, ?ls, ?bs);
  ensures malloc_block(m, ?cap) &*& chars_((char *)m, cap, _);
@*/

#endif
