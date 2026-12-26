// Copyright (C) 2020 Toitware ApS. All rights reserved.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import ..io as io

STD-ALPHABET_ ::= "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
URL-ALPHABET_ ::= "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"

use-soft_ := false

/**
Encodes the given $data as base64 or base64url.
*/
encode data/io.Data --url-mode/bool=false -> string:
  if use-soft_: return soft-encode_ data --url-mode=url-mode
  catch --unwind=(: it != "PRIMITIVE_LOOKUP_FAILED" and it != "PERMISSION_DENIED"):
    return prim-encode_ data --url-mode=url-mode
  use-soft_ = true
  return soft-encode_ data --url-mode=url-mode

/**
Takes a valid base64 encoding (without newlines or other non-base64 characters)
  and returns the binary data.
In URL mode the data must be valid base64url encoding.
*/
decode data/io.Data --url-mode/bool=false -> ByteArray:
  if use-soft_: return soft-decode_ data --url-mode=url-mode
  catch --unwind=(: it != "PRIMITIVE_LOOKUP_FAILED" and it != "PERMISSION_DENIED"):
    return prim-decode_ data --url-mode=url-mode
  use-soft_ = true
  return soft-decode_ data --url-mode=url-mode

prim-encode_ data/io.Data --url-mode/bool -> string:
  #primitive.encoding.base64-encode:
    return io.primitive-redo-io-data_ it data: | bytes |
      prim-encode_ bytes --url-mode=url-mode

prim-decode_ data/io.Data --url-mode/bool -> ByteArray:
  #primitive.encoding.base64-decode:
    return io.primitive-redo-io-data_ it data: | bytes |
      prim-decode_ bytes --url-mode=url-mode

soft-encode_ data/io.Data --url-mode/bool -> string:
  len := data.byte-size
  if len == 0: return ""
  out-len := url-mode ? (((len + 1) * 4) - 2) / 3 : ((len + 2) / 3) * 4
  out := ByteArray out-len
  alphabet := url-mode ? URL-ALPHABET_ : STD-ALPHABET_
  i := 0
  j := 0
  while i + 3 <= len:
    b0 := data.byte-at i
    b1 := data.byte-at (i + 1)
    b2 := data.byte-at (i + 2)
    w := (b0 << 16) | (b1 << 8) | b2
    out[j] = alphabet.at --raw ((w >> 18) & 0x3f)
    out[j + 1] = alphabet.at --raw ((w >> 12) & 0x3f)
    out[j + 2] = alphabet.at --raw ((w >> 6) & 0x3f)
    out[j + 3] = alphabet.at --raw (w & 0x3f)
    i += 3
    j += 4
  rem := len - i
  if rem == 1:
    b0 := data.byte-at i
    out[j] = alphabet.at --raw ((b0 >> 2) & 0x3f)
    out[j + 1] = alphabet.at --raw ((b0 & 0x3) << 4)
    if not url-mode:
      out[j + 2] = '='
      out[j + 3] = '='
  else if rem == 2:
    b0 := data.byte-at i
    b1 := data.byte-at (i + 1)
    w := (b0 << 8) | b1
    out[j] = alphabet.at --raw ((w >> 10) & 0x3f)
    out[j + 1] = alphabet.at --raw ((w >> 4) & 0x3f)
    out[j + 2] = alphabet.at --raw ((w & 0xf) << 2)
    if not url-mode:
      out[j + 3] = '='
  return out.to-string

decode-char_ x/int url-mode/bool -> int:
  if url-mode and x == '_': return 63
  if x >= 'a':
    if x > 'z': return -1
    return x - 'a' + 26
  if x >= 'A':
    if x > 'Z': return -1
    return x - 'A'
  if '0' <= x <= '9': return x + 52 - '0'
  if url-mode:
    if x == '-': return 62
  else:
    if x == '+': return 62
    if x == '/': return 63
  return -1

soft-decode_ data/io.Data --url-mode/bool -> ByteArray:
  length := data.byte-size
  out-len := 0
  if url-mode:
    out-len = (length >> 2) * 3
    last-group-length := length & 3
    if last-group-length == 1:
      throw "OUT_OF_RANGE"
    else if last-group-length == 2:
      out-len++
    else if last-group-length == 3:
      out-len += 2
  else:
    if (length & 3) != 0: throw "OUT_OF_RANGE"
    out-len = (length >> 2) * 3
    if length > 0 and (data.byte-at (length - 1)) == '=': out-len--
    if length > 1 and (data.byte-at (length - 2)) == '=': out-len--

  result := ByteArray out-len
  i := 0
  j := 0
  while i <= out-len - 3:
    c0 := decode-char_ (data.byte-at j) url-mode
    c1 := decode-char_ (data.byte-at (j + 1)) url-mode
    c2 := decode-char_ (data.byte-at (j + 2)) url-mode
    c3 := decode-char_ (data.byte-at (j + 3)) url-mode
    if (c0 | c1 | c2 | c3) < 0: throw "OUT_OF_RANGE"
    wrd := (c0 << 18) | (c1 << 12) | (c2 << 6) | c3
    result[i] = (wrd >> 16) & 0xff
    result[i + 1] = (wrd >> 8) & 0xff
    result[i + 2] = wrd & 0xff
    i += 3
    j += 4

  j = (out-len / 3) * 4
  rem := out-len % 3
  if rem == 1:
    if not url-mode:
      if (data.byte-at (j + 2)) != '=' or (data.byte-at (j + 3)) != '=':
        throw "OUT_OF_RANGE"
    c0 := decode-char_ (data.byte-at j) url-mode
    c1 := decode-char_ (data.byte-at (j + 1)) url-mode
    if (c0 | c1) < 0: throw "OUT_OF_RANGE"
    wrd := (c0 << 6) | c1
    if (wrd & 0xf) != 0: throw "OUT_OF_RANGE"
    result[out-len - 1] = (wrd >> 4) & 0xff
  else if rem == 2:
    if not url-mode:
      if (data.byte-at (j + 3)) != '=':
        throw "OUT_OF_RANGE"
    c0 := decode-char_ (data.byte-at j) url-mode
    c1 := decode-char_ (data.byte-at (j + 1)) url-mode
    c2 := decode-char_ (data.byte-at (j + 2)) url-mode
    if (c0 | c1 | c2) < 0: throw "OUT_OF_RANGE"
    wrd := (c0 << 12) | (c1 << 6) | c2
    if (wrd & 0x3) != 0: throw "OUT_OF_RANGE"
    result[out-len - 2] = (wrd >> 10) & 0xff
    result[out-len - 1] = (wrd >> 2) & 0xff
  return result
