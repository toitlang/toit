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
#include "../decoder/radix.h"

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

predicate msg_block(void *p, int l, bool str;) =
  malloc_block(p, ?n) &*& 0 <= l &*& block_bytes(l, str) <= n &*&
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
