// Copyright (C) 2026 Toit contributors.
//
// The proofs of message_format.h (run.sh: `message-format`, LP64 and
// ILP32).

#include <message_format.h>

/*@
lemma void mrun_append(mst s, list<unsigned char> xs, list<unsigned char> ys)
  requires true;
  ensures mrun(s, append(xs, ys)) == mrun(mrun(s, xs), ys) &*&
          mkinds(s, append(xs, ys)) == append(mkinds(s, xs), mkinds(mrun(s, xs), ys));
{
  switch (xs) {
    case nil:
    case cons(x, xs0):
      mrun_append(mstep(s, x), xs0, ys);
      append_assoc(mkind(s, x), mkinds(mstep(s, x), xs0), mkinds(mrun(mstep(s, x), xs0), ys));
  }
}

lemma void take_one_more(list<unsigned char> bs, int c)
  requires 0 <= c &*& c < length(bs);
  ensures take(c + 1, bs) == append(take(c, bs), cons(nth(c, bs), nil));
{
  switch (bs) {
    case nil:
    case cons(b, bs0): if (c > 0) take_one_more(bs0, c - 1);
  }
}

lemma void mat_step(list<unsigned char> bs, int c)
  requires 0 <= c &*& c < length(bs);
  ensures mat(bs, c + 1) == mstep(mat(bs, c), nth(c, bs)) &*&
          mtaken(bs, c + 1) == append(mtaken(bs, c), mkind(mat(bs, c), nth(c, bs)));
{
  take_one_more(bs, c);
  mrun_append(m_tag, take(c, bs), cons(nth(c, bs), nil));
  append_nil(mkind(mat(bs, c), nth(c, bs)));
}

lemma void raw_run(list<unsigned char> xs)
  requires length(xs) > 0;
  ensures mrun(m_raw(length(xs)), xs) == m_tag &*& mkinds(m_raw(length(xs)), xs) == nil;
{
  switch (xs) {
    case nil:
    case cons(x, xs0):
      switch (xs0) { case nil: case cons(y, ys): raw_run(xs0); }
  }
}

lemma void take_plus(list<unsigned char> bs, int c, int n)
  requires 0 <= c &*& 0 <= n &*& c + n <= length(bs);
  ensures take(c + n, bs) == append(take(c, bs), take(n, drop(c, bs))) &*& length(take(n, drop(c, bs))) == n;
{
  switch (bs) {
    case nil:
    case cons(b, bs0): if (c > 0) take_plus(bs0, c - 1, n); else length_take(n, bs);
  }
}

lemma void mat_raw(list<unsigned char> bs, int c, int n)
  requires 0 <= c &*& 0 < n &*& c + n <= length(bs) &*& mat(bs, c) == m_raw(n);
  ensures mat(bs, c + n) == m_tag &*& mtaken(bs, c + n) == mtaken(bs, c);
{
  take_plus(bs, c, n);
  mrun_append(m_tag, take(c, bs), take(n, drop(c, bs)));
  raw_run(take(n, drop(c, bs)));
  append_nil(mtaken(bs, c));
}

lemma void nth_append_left(list<bool> xs, list<bool> ys, int i)
  requires 0 <= i &*& i < length(xs);
  ensures nth(i, append(xs, ys)) == nth(i, xs);
{
  switch (xs) {
    case nil:
    case cons(x, xs0): if (i > 0) nth_append_left(xs0, ys, i - 1);
  }
}

lemma void take_drop_bytes(list<unsigned char> bs, int c)
  requires true;
  ensures append(take(c, bs), drop(c, bs)) == bs;
{
  switch (bs) {
    case nil:
    case cons(b, bs0): if (c != 0) take_drop_bytes(bs0, c - 1);
  }
}

lemma void mtaken_prefix(list<unsigned char> bs, int c, int i)
  requires 0 <= i &*& i < length(mtaken(bs, c));
  ensures nth(i, mtaken(bs, c)) == nth(i, mkinds(m_tag, bs)) &*& i < length(mkinds(m_tag, bs));
{
  take_drop_bytes(bs, c);
  mrun_append(m_tag, take(c, bs), drop(c, bs));
  nth_append_left(mtaken(bs, c), mkinds(mat(bs, c), drop(c, bs)), i);
  length_append(mtaken(bs, c), mkinds(mat(bs, c), drop(c, bs)));
  length_nonnegative(mkinds(mat(bs, c), drop(c, bs)));
}

lemma void msg_block_open(void *p)
  requires msg_block(p, ?l, ?str);
  ensures malloc_block(p, ?n) &*& chars_(p, n, _);
{
  open msg_block(p, l, str);
  uchars_to_chars(p);
  chars_to_chars_(p);
  chars__join(p);
}

lemma void msg_blocks_length(list<void *> ps)
  requires [?f]msg_blocks(ps, ?ls, ?ks);
  ensures [f]msg_blocks(ps, ls, ks) &*& length(ls) == length(ps) &*& length(ks) == length(ps);
{
  open [f]msg_blocks(ps, ls, ks);
  switch (ps) {
    case nil:
    case cons(p, ps0):
      msg_blocks_length(ps0);
      switch (ls) { case nil: case cons(l, ls0): }
      switch (ks) { case nil: case cons(k, ks0): }
  }
  close [f]msg_blocks(ps, ls, ks);
}

lemma void msg_blocks_join(list<void *> xs, list<void *> ys)
  requires msg_blocks(xs, ?ls1, ?ks1) &*& msg_blocks(ys, ?ls2, ?ks2);
  ensures msg_blocks(append(xs, ys), append(ls1, ls2), append(ks1, ks2));
{
  open msg_blocks(xs, ls1, ks1);
  switch (xs) {
    case nil:
    case cons(x, xs0):
      switch (ls1) { case nil: case cons(l, ls0): }
      switch (ks1) { case nil: case cons(k, ks0): }
      msg_blocks_join(xs0, ys);
      close msg_blocks(append(xs, ys), append(ls1, ls2), append(ks1, ks2));
  }
}

lemma void msg_head_length(uint8 *m)
  requires [?f]msg_head(m, ?size, ?n, ?ps, ?ls);
  ensures [f]msg_head(m, size, n, ps, ls) &*& length(ps) == n &*& length(ls) == n;
{
  open [f]msg_head(m, size, n, ps, ls);
  close [f]msg_head(m, size, n, ps, ls);
}

lemma void msg_buf_chars(uint8 *m)
  requires msg_buf(m, ?ps, ?ls, ?bs);
  ensures malloc_block(m, ?cap) &*& chars_((char *)m, cap, _);
{
  open msg_buf(m, ps, ls, bs);
  assert malloc_block(m, ?cap) &*& msg_head(m, ?size, ?n, ps, ls);
  open msg_head(m, size, n, ps, ls);
  uints_to_chars((unsigned int *)m);
  chars_to_chars_((char *)m);
  pointers_to_chars((void **)(m + MESSAGING_HEADER_SIZE));
  chars_to_chars_((char *)m + MESSAGING_HEADER_SIZE);
  uints_to_chars((unsigned int *)(m + MESSAGING_HEADER_SIZE + n * sizeof(void *)));
  chars_to_chars_((char *)m + MESSAGING_HEADER_SIZE + n * sizeof(void *));
  uchars_to_chars(m + msg_offset(n));
  chars_to_chars_((char *)m + msg_offset(n));
  chars__join((char *)m + msg_offset(n));
  chars__join((char *)m + MESSAGING_HEADER_SIZE + n * sizeof(void *));
  chars__join((char *)m + MESSAGING_HEADER_SIZE);
  chars__join((char *)m);
}
// ---------------------------------------------------------------------------
// The encoder's side.

lemma void card_part_step(bool inl, list<unsigned char> cs, int k, int acc, int d)
  requires card_part(inl, cs, k, acc) == true &*& 0 <= d &*& d < 128;
  ensures card_part(inl, append(cs, cons(d + 128, nil)), k + 1, acc + d * pow128(k)) == true &*&
          card_whole(inl, append(cs, cons(d, nil)), acc + d * pow128(k)) == true;
{
  mrun_append(m_card(inl, 0, 0), cs, cons(d + 128, nil));
  mrun_append(m_card(inl, 0, 0), cs, cons(d, nil));
  assert d + 128 - 128 == d;
}

lemma void fmt_tag(list<unsigned char> bs, list<bool> ks, int b)
  requires fmt_at(bs, ks, m_tag) == true &*& b != TAG_STRING &*& b != TAG_BYTE_ARRAY;
  ensures fmt_at(append(bs, cons(b, nil)), ks, m_after_tag(b)) == true;
{
  mrun_append(m_tag, bs, cons(b, nil));
  append_nil(ks);
}

lemma void fmt_block(list<unsigned char> bs, list<bool> ks, int b)
  requires fmt_at(bs, ks, m_tag) == true &*& (b == TAG_STRING || b == TAG_BYTE_ARRAY);
  ensures fmt_at(append(bs, cons(b, nil)), append(ks, cons(b == TAG_STRING, nil)), m_tag) == true;
{
  mrun_append(m_tag, bs, cons(b, nil));
}

lemma void fmt_card(list<unsigned char> bs, list<bool> ks, bool inl, list<unsigned char> cs, int v)
  requires fmt_at(bs, ks, m_card(inl, 0, 0)) == true &*& card_whole(inl, cs, v) == true;
  ensures fmt_at(append(bs, cs), ks, m_after_card(inl, v)) == true;
{
  mrun_append(m_tag, bs, cs);
  append_nil(ks);
}

lemma void fmt_raw(list<unsigned char> bs, list<bool> ks, list<unsigned char> rs)
  requires fmt_at(bs, ks, length(rs) == 0 ? m_tag : m_raw(length(rs))) == true;
  ensures fmt_at(append(bs, rs), ks, m_tag) == true;
{
  mrun_append(m_tag, bs, rs);
  append_nil(ks);
  switch (rs) {
    case nil:
    case cons(r, rs0): raw_run(rs);
  }
}

lemma void added_append(list<unsigned char> bs, list<unsigned char> cs)
  requires true;
  ensures added(bs, append(bs, cs)) == cs;
{
  drop_append(length(bs), bs, cs);
}

lemma void eblocks_snoc(list<eblock> xs, eblock x, bool own)
  requires eblocks(xs, own) &*& (eown(x) == own ? msg_block(eptr(x), elen(x), ekind(x)) : true);
  ensures eblocks(append(xs, cons(x, nil)), own);
{
  open eblocks(xs, own);
  switch (xs) {
    case nil: close eblocks(nil, own);
    case cons(y, ys): eblocks_snoc(ys, x, own);
  }
  close eblocks(append(xs, cons(x, nil)), own);
}

lemma void eptrs_snoc(char *p, list<eblock> xs, eblock x)
  requires eptrs(p, xs) &*& ptr_bytes(p + length(xs) * sizeof(void *), eptr(x));
  ensures eptrs(p, append(xs, cons(x, nil)));
{
  open eptrs(p, xs);
  switch (xs) {
    case nil:
      open ptr_bytes(p, eptr(x));
      chars_limits(p);
      close ptr_bytes(p, eptr(x));
      close eptrs(p + sizeof(void *), nil);
    case cons(y, ys): eptrs_snoc(p + sizeof(void *), ys, x);
  }
  close eptrs(p, append(xs, cons(x, nil)));
}

lemma void elens_snoc(char *p, list<eblock> xs, eblock x)
  requires elens(p, xs) &*& uint_bytes(p + length(xs) * sizeof(unsigned int), elen(x));
  ensures elens(p, append(xs, cons(x, nil)));
{
  open elens(p, xs);
  switch (xs) {
    case nil:
      open uint_bytes(p, elen(x));
      chars_limits(p);
      close uint_bytes(p, elen(x));
      close elens(p + sizeof(unsigned int), nil);
    case cons(y, ys): elens_snoc(p + sizeof(unsigned int), ys, x);
  }
  close elens(p, append(xs, cons(x, nil)));
}

lemma void eptrs_chars(char *p, list<eblock> xs)
  requires eptrs(p, xs);
  ensures chars(p, length(xs) * sizeof(void *), _);
{
  open eptrs(p, xs);
  switch (xs) {
    case nil: close chars(p, 0, nil);
    case cons(y, ys):
      eptrs_chars(p + sizeof(void *), ys);
      open ptr_bytes(p, eptr(y));
      chars_join(p);
  }
}

lemma void elens_chars(char *p, list<eblock> xs)
  requires elens(p, xs);
  ensures chars(p, length(xs) * sizeof(unsigned int), _);
{
  open elens(p, xs);
  switch (xs) {
    case nil: close chars(p, 0, nil);
    case cons(y, ys):
      elens_chars(p + sizeof(unsigned int), ys);
      open uint_bytes(p, elen(y));
      chars_join(p);
  }
}

lemma void uint_to_chars(unsigned int *p)
  requires u_integer(p, ?v);
  ensures uint_bytes((void *)p, v) &*& has_type(p, &typeid(unsigned int)) == true;
{
  u_integer_limits(p);
  open u_integer(p, v);
  open uint_(p, some(v));
  close integer_((void *)p, sizeof(unsigned int), false, v);
  close integers_((void *)p + sizeof(unsigned int), sizeof(unsigned int), false, 0, nil);
  close integers_((void *)p, sizeof(unsigned int), false, 1, cons(v, nil));
  integers__to_chars((void *)p);
  close uint_bytes((void *)p, v);
}

lemma void uint_of_chars(unsigned int *p, unsigned int v)
  requires uint_bytes((void *)p, v) &*& has_type(p, &typeid(unsigned int)) == true;
  ensures u_integer(p, v);
{
  open uint_bytes((void *)p, v);
  chars_to_integers_((void *)p, sizeof(unsigned int), false, 1);
  open integers_((void *)p, sizeof(unsigned int), false, 1, ?vs);
  open integers_((void *)p + sizeof(unsigned int), sizeof(unsigned int), false, 0, _);
  open integer_((void *)p, sizeof(unsigned int), false, _);
  close uint_(p, some(v));
  close u_integer(p, v);
}

lemma void eptrs_pointers(char *p, list<eblock> xs)
  requires eptrs(p, xs) &*& ptrs_typed(p, xs) == true;
  ensures pointers((void **)(void *)p, length(xs), map(eptr, xs)) &*& pointer_within_limits(p + length(xs) * sizeof(void *)) == true;
{
  open eptrs(p, xs);
  switch (xs) {
    case nil: close pointers((void **)(void *)p, 0, nil);
    case cons(y, ys):
      eptrs_pointers(p + sizeof(void *), ys);
      open ptr_bytes(p, eptr(y));
      chars_to_pointer(p);
      close pointers((void **)(void *)p, length(xs), map(eptr, xs));
  }
}

lemma void elens_uints(char *p, list<eblock> xs)
  requires elens(p, xs) &*& lens_typed(p, xs) == true;
  ensures uints((unsigned int *)(void *)p, length(xs), map(elen, xs)) &*& pointer_within_limits(p + length(xs) * sizeof(unsigned int)) == true;
{
  open elens(p, xs);
  switch (xs) {
    case nil: close uints((unsigned int *)(void *)p, 0, nil);
    case cons(y, ys):
      elens_uints(p + sizeof(unsigned int), ys);
      uint_of_chars((void *)p, elen(y));
      close uints((unsigned int *)(void *)p, length(xs), map(elen, xs));
  }
}

lemma void eblocks_merge(list<eblock> xs)
  requires eblocks(xs, true) &*& eblocks(xs, false);
  ensures msg_blocks(map(eptr, xs), map(elen, xs), map(ekind, xs));
{
  open eblocks(xs, true);
  open eblocks(xs, false);
  switch (xs) {
    case nil:
    case cons(x, xs0): eblocks_merge(xs0);
  }
  close msg_blocks(map(eptr, xs), map(elen, xs), map(ekind, xs));
}

lemma void msg_made(uint8 *m)
  requires ebuf(m, ?cap, ?bs, ?xs) &*& malloc_block(m, msg_offset(length(xs)) + cap) &*& eblocks(xs, true) &*& eblocks(xs, false) &*&
           fmt_at(bs, map(ekind, xs), m_tag) == true &*& words_typed(m, xs) == true;
  ensures msg_whole(m);
{
  int n = length(xs);
  open ebuf(m, cap, bs, xs);
  open etable(m, n, xs);
  open chars_((char *)m + MESSAGING_HEADER_SIZE + n * sizeof(void *), 0, _);
  open chars_((char *)m + MESSAGING_HEADER_SIZE + n * sizeof(void *) + n * sizeof(unsigned int), 0, _);
  uint_of_chars((void *)m, length(bs));
  uint_of_chars((void *)((char *)m + sizeof(unsigned int)), n);
  close uints((unsigned int *)m + 2, 0, nil);
  close uints((unsigned int *)m + 1, 1, cons(n, nil));
  close uints((unsigned int *)m, 2, cons(length(bs), cons(n, nil)));
  eptrs_pointers((char *)m + MESSAGING_HEADER_SIZE, xs);
  elens_uints((char *)m + MESSAGING_HEADER_SIZE + n * sizeof(void *), xs);
  close msg_head(m, length(bs), n, map(eptr, xs), map(elen, xs));
  close msg_buf(m, map(eptr, xs), map(elen, xs), bs);
  eblocks_merge(xs);
  close msg_whole(m);
}
@*/
