// Copyright (C) 2019 Toitware ApS.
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

import fs
import fs.xdg
import host.file
import host.os
import io
import monitor

PACKAGE-CACHE-PATH := "toit/tpkg/"

/// Finds the directories where to look for downloaded (cached) packages.
find-package-cache-paths -> List:
  cache-paths := os.env.get "TOIT_PACKAGE_CACHE_PATHS"
  if cache-paths:
    entries := cache-paths.split ":"
    if not entries.is-empty: return entries

  catch:
    cache-path := xdg.cache-home
    return [fs.join cache-path PACKAGE-CACHE-PATH]

  return []

/**
Returns the number of bytes of the UTF-8 sequence that starts with the
  given $lead byte.
*/
utf-8-sequence-size_ lead/int -> int:
  if lead < 0xC0: return 1  // ASCII, or a (malformed) continuation byte.
  if lead < 0xE0: return 2
  if lead < 0xF0: return 3
  return 4

/**
Returns the byte offset in $content of the LSP position that is given by
  $line and $character.

See $TextChangeBuffer.offset-for-position for the interpretation of the
  position.

Use a $TextChangeBuffer to look up several positions in the same content.
*/
offset-for-position content/string --line/int --character/int --round-up/bool=false -> int:
  buffer := TextChangeBuffer content
  return buffer.offset-for-position --line=line --character=character --round-up=round-up

/**
Returns the number of UTF-16 code units of the $content between the byte
  offsets $from and $to.
*/
utf-16-size content/string from/int to/int -> int:
  units := 0
  for i := from; i < to; i++:
    c := content.at --raw i
    // Continuation bytes are part of a character that was already counted.
    if c & 0xC0 == 0x80: continue
    units += c >= 0xF0 ? 2 : 1
  return units

/**
Applies a text change to the given $content and returns the result.

The change replaces the text between the LSP positions ($start-line,
  $start-character) and ($end-line, $end-character) with the $new-text.
  See $TextChangeBuffer.replace for the interpretation of the positions.

Use a $TextChangeBuffer to apply several changes to the same content.
*/
apply-text-change content/string -> string
    --start-line/int
    --start-character/int
    --end-line/int
    --end-character/int
    --new-text/string:
  buffer := TextChangeBuffer content
  buffer.replace
      --start-line=start-line
      --start-character=start-character
      --end-line=end-line
      --end-character=end-character
      --new-text=new-text
  return buffer.to-string

/**
The text of a document that is modified by LSP text changes.

Editors can send thousands of changes in one notification (multi-cursor
  edits, replace-all). Applying each of them to a string would search the
  line of the change from the beginning of the document, and copy the whole
  document. This class keeps the text as bytes and remembers where the lines
  start, so that a change only costs as much as the text it moves.
*/
class TextChangeBuffer:
  /**
  The UTF-8 bytes of the text.
  Only the first $size_ bytes are in use.
  */
  bytes_ /ByteArray := ?
  size_ /int := ?

  /**
  The byte offsets of the starts of the first lines.

  The list is extended when a later line is needed, and cut back at
    each change, as the lines after a change move.
  */
  line-starts_ /List := [0]

  constructor content/string:
    bytes_ = content.to-byte-array
    size_ = bytes_.size

  /** The current text. */
  to-string -> string:
    return bytes_.to-string 0 size_

  /**
  Returns the byte offset of the start of the given $line.
  Returns the size of the text if there is no such line.
  */
  line-start_ line/int -> int:
    if line < 0: return 0
    while line-starts_.size <= line:
      // The primitive search is far faster than looking at the bytes one by one.
      newline := bytes_.index-of '\n' --from=line-starts_.last --to=size_
      if newline == -1: return size_
      line-starts_.add newline + 1
    return line-starts_[line]

  /**
  Returns the byte offset of the LSP position that is given by $line and
    $character.

  Both the $line and the $character are 0-based. The $character counts
    UTF-16 code units, as required by the LSP protocol.

  Lines end with a '\n'. A preceding '\r' is part of the line terminator. This
    is consistent with how the compiler counts lines.

  Positions after the end of a line are moved to the end of that line, and
    positions after the last line to the end of the text. Negative values
    are treated as 0.

  A position can point into the middle of a character that needs two UTF-16
    code units (a surrogate pair). Such a position is moved to the start of
    the character, unless $round-up is true, in which case it is moved to the
    end of the character.
  */
  offset-for-position --line/int --character/int --round-up/bool=false -> int:
    offset := line-start_ line
    units := 0
    while offset < size_ and units < character:
      c := bytes_[offset]
      if c == '\n': break
      if c == '\r' and offset + 1 < size_ and bytes_[offset + 1] == '\n': break
      sequence-size := utf-8-sequence-size_ c
      // Characters outside the basic multilingual plane need 4 bytes in UTF-8
      // and a surrogate pair (2 code units) in UTF-16.
      character-units := sequence-size == 4 ? 2 : 1
      // The position is in the middle of the surrogate pair.
      if units + character-units > character and not round-up: break
      units += character-units
      offset += sequence-size
    return min offset size_

  /**
  Replaces the text between the LSP positions ($start-line, $start-character)
    and ($end-line, $end-character) with the $new-text.

  See $offset-for-position for the interpretation of the positions.

  A position in the middle of a surrogate pair can't split the character.
    The start of the range is moved to the start of the character, and the
    end of the range to its end, so that the whole character is replaced.
    An empty range stays empty: the $new-text is inserted in front of the
    character.

  The specification doesn't allow ranges that end before they start, but
    being lenient is better than losing the synchronization with the editor.
    The two positions are swapped in that case.
  */
  replace -> none
      --start-line/int
      --start-character/int
      --end-line/int
      --end-character/int
      --new-text/string:
    // Negative values are treated as 0. Doing this first makes sure that the
    // order of the positions is the order of their offsets.
    start-line = max 0 start-line
    start-character = max 0 start-character
    end-line = max 0 end-line
    end-character = max 0 end-character
    if end-line < start-line or (end-line == start-line and end-character < start-character):
      tmp := start-line
      start-line = end-line
      end-line = tmp
      tmp = start-character
      start-character = end-character
      end-character = tmp
    is-insertion := start-line == end-line and start-character == end-character
    start := offset-for-position --line=start-line --character=start-character
    end := is-insertion
        ? start
        : offset-for-position --line=end-line --character=end-character --round-up
    // The line that contains the start of the range still starts at the same
    // offset. All later lines move.
    valid-lines := start-line + 1
    if valid-lines < line-starts_.size: line-starts_.resize valid-lines

    new-size := size_ - (end - start) + new-text.size
    if new-size > bytes_.size:
      // Leave room for the next changes.
      grown := ByteArray (max new-size (2 * bytes_.size))
      grown.replace 0 bytes_ 0 start
      grown.replace (start + new-text.size) bytes_ end size_
      bytes_ = grown
    else:
      bytes_.replace (start + new-text.size) bytes_ end size_
    bytes_.replace start new-text
    size_ = new-size

class FakePipeLink:
  next := null
  data/ByteArray := ?

  constructor .data:

// TODO(florian): replace this with a "Buffer" class from io, once that one exists.
class FakePipe extends Object with io.CloseableOutMixin io.InMixin:
  first := null
  last := null
  is-closed := false
  channel := monitor.Channel 1

  try-write_ data from=0 to=data.size -> int:
    copied := null
    if data is string:
      copied = data.to-byte-array
      if from != 0 or to != copied.size: copied = copied.copy from to
    else:
      copied = data.copy from to
    assert: copied is ByteArray
    link := FakePipeLink copied
    if not first:
      first = last = link
    else:
      last.next = link
      last = link
    channel.send null
    return to - from

  read_ -> ByteArray?:
    while true:
      if not first and is-closed: return null
      if not first:
        signal := channel.receive
        continue
      result := first.data
      first = first.next
      if first == null: last = null
      return result

  close-writer_:
    is-closed = true
    channel.send null

/**
A Reader/Writer that logs all read/written data.
*/
class LoggingIO extends Object with io.InMixin io.CloseableOutMixin:
  /// The wrapped reader/writer.
  wrapped_ ::= ?

  /// The writer all read messages should go to.
  log-writer_ / file.Stream ::= ?

  must-close-writer_ /bool ::= false

  constructor .log-writer_ .wrapped_:
  constructor.path path/string .wrapped_ :
    must-close-writer_ = true
    log-writer_ = file.Stream path file.CREAT | file.WRONLY 0x1ff

  read_:
    msg := wrapped_.read
    if msg != null: log-writer_.out.write msg
    return msg

  try-write_ data from=0 to=data.size -> int:
    log-writer_.out.write data from to
    return wrapped_.write data from to

  close-writer_:
    if must-close-writer_: log-writer_.close
    wrapped_.close

log-to-file msg:
  log-file := file.Stream "/tmp/lsp.log" (file.WRONLY | file.CREAT | file.APPEND) 0x1ff
  log-file.out.write "$Time.monotonic-us: $msg\n"

/**
A binary search to find a $needle in a $list of intervals.

Assumes that the $list is sorted.
Returns the greatest index such that element at that slot is less than or equal to $needle.

If $try-first is given, tries that index first.
*/
interval-binary-search list/List needle/int --try-first=null -> int:
  assert: not list.is-empty
  assert: needle >= list.first
  if needle >= list.last: return list.size - 1

  if try-first and
      try-first < list.size - 1 and
      try-first < list[try-first] <= needle < list[try-first]:
    return try-first

  result := list.index-of needle --binary --if-absent=: | insertion-index |
    // $insertion_index points to the index where $needle would need to
    //   inserted. As such, it lies in the range delimited by
    //   $insertion_index - 1 and $insertion_index.
    insertion-index - 1
  // The list might contain empty intervals. Skip over them.
  // Not that $list.last is different from $needle (see above), and
  //   that we thus won't access out of bounds.
  while list[result + 1] == needle: result++
  assert: list[result] <= needle < list[result + 1]
  return result

/** Whether the given $uri is inside a .packages folder. */
is-inside-dot-packages --uri/string -> bool:
  return uri.contains "/.packages/" or
      uri.contains "%5C.packages%5C" or
      uri.contains "%5c.packages%5c"

