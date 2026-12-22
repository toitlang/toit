// Copyright (C) 2026 Toit contributors.
//
// The proofs of message_format.h (run.sh: `message-format`, LP64 and
// ILP32).

#include "message_format.h"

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
@*/
