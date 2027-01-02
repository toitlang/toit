// Copyright (C) 2018 Toitware ApS. All rights reserved.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import io
import reader show Reader BufferedReader
import .json-like-encoder_

MAX-BUFFER-GROWTH_ ::= 1024

UNEXPECTED-END_ ::= "UNEXPECTED_END_OF_JSON"

/**
Variant of $(encode obj).
If the $obj is or contains a non-supported type, then the converter
  block is called with the object and an instance of the $Encoder class.
  The converter is not called for map keys, which must still be strings.
The $converter block is passed an object to be serialized and an instance
  of the $Encoder class.  If it returns a non-null value, that value will
  be serialized instead of the object that was passed in.  Alternatively,
  the $converter block can call the $Encoder.encode, $Encoder.put-list,
  or $Encoder.put-unquoted methods on the encoder.
*/
encode obj [converter] -> ByteArray:
  buffer := io.Buffer
  e := Encoder.private_ buffer
  e.encode obj converter
  return buffer.bytes

/**
Variant of $(encode obj [converter]).
Takes a $Lambda instead of a block as $converter.
*/
encode obj converter/Lambda -> ByteArray:
  return encode obj: | obj encoder | converter.call obj encoder

/**
Encodes the $obj as a JSON ByteArray.
The $obj must be a supported type, which means null, or an instance of int,
  bool, float, string, List or Map.
Maps must have only string keys.  The elements of lists and the values of
  maps can be any of the above supported types.
UTF-8 encoding is used for strings.
*/
encode obj -> ByteArray:
  return encode obj: throw "INVALID_JSON_OBJECT"

/**
Variant of $(encode-stream --writer obj).
If the $obj is or contains a non-supported type, then the converter
  block is called with the object and an instance of the $Encoder class.
  The converter is not called for map keys, which must still be strings.
The $converter block is passed an object to be serialized and an instance
  of the $Encoder class.  If it returns a non-null value, that value will
  be serialized instead of the object that was passed in.  Alternatively,
  the $converter block can call the $Encoder.encode, $Encoder.put-list,
  or $Encoder.put-unquoted methods on the encoder.
*/
encode-stream --writer/io.Writer obj [converter] -> none:
  e := Encoder.private_ writer
  e.encode obj converter

/**
Variant of $(encode-stream --writer obj [converter]).
Takes a $Lambda instead of a block as $converter.
*/
encode-stream --writer/io.Writer obj converter/Lambda -> none:
  encode-stream --writer=writer obj: | obj encoder | converter.call obj encoder

/**
Encodes the $obj onto an $io.Writer in JSON format.
The $obj must be a supported type, which means null, or an instance of int,
  bool, float, string, List or Map.
Maps must have only string keys.  The elements of lists and the values of
  maps can be any of the above supported types.
UTF-8 encoding is used on the writer.
*/
encode-stream --writer/io.Writer obj -> none:
  encode-stream --writer=writer obj: throw "INVALID_JSON_OBJECT"

/**
Decodes the $bytes, which is a ByteArray in JSON format.
The result is null, or an instance of int, bool, float, string, List, or Map.
  The list elements and map values will also be one of these types.

Throws "UNEXPECTED_END_OF_JSON" if the $bytes are empty or end too early. This
  often means that the data was cut off.
*/
decode bytes/ByteArray -> any:
  d := Decoder
  return d.decode bytes

/**
Variant of $(stringify obj).
If the $obj is or contains a non-supported type, then the converter
  block is called with the object and an instance of the $Encoder class.
  The converter is not called for map keys, which must still be strings.
The $converter block is passed an object to be serialized and an instance
  of the $Encoder class.  If it returns a non-null value, that value will
  be serialized instead of the object that was passed in.  Alternatively,
  the $converter block can call the $Encoder.encode, $Encoder.put-list,
  or $Encoder.put-unquoted methods on the encoder.
*/
stringify obj/any [converter] -> string:
  buffer := io.Buffer
  e := Encoder.private_ buffer
  e.encode obj converter
  return buffer.to-string

/**
Variant of $(stringify obj [converter]).
Takes a $Lambda instead of a block as $converter.
*/
stringify obj converter/Lambda -> string:
  return stringify obj: | obj encoder | converter.call obj encoder

/**
Encodes the $obj as a JSON string.
The $obj must be a supported type, which means null, or an instance of int,
  bool, float, string, List or Map.
Maps must have only string keys.  The elements of lists and the values of
  maps can be any of the above supported types.
*/
stringify obj/any -> string:
  return stringify obj: throw "INVALID_JSON_OBJECT"

/**
Decodes the $str, which is a string in JSON format.
The result is null, or an instance of of int, bool, float, string, List, or Map.
  The list elements and map values will also be one of these types.

Throws "UNEXPECTED_END_OF_JSON" if the $str is empty or ends too early.
*/
parse str/string:
  d := Decoder
  // size --runes is a highly optimized way to find the number of code points in a string.
  if str.size == (str.size --runes):
    return d.decode str
  // String contains non-ASCII UTF-8 characters, so we have to use a shim that
  // makes the string more like a ByteArray.
  return d.decode (StringView_ str)

/// $reader can be either an io.Reader, $Reader or a $BufferedReader.
/// Support for $Reader and $BufferedReader will be removed in the future.
///
/// Throws "EMPTY_READER" if the $reader doesn't have any data, for example if the
///   body of an HTTP response is empty.
/// Throws "UNEXPECTED_END_OF_JSON" if the data ends too early.
decode-stream reader:
  d := StreamingDecoder
  return d.decode-stream reader

class Encoder extends EncoderBase_:
  /**
  Deprecated.  Use the top-level json.encode functions instead.
  Returns an encoder that encodes into an internal buffer.  The
    result can be extracted with $to-string or $to-byte-array.
  */
  constructor:
    super io.Buffer

  /**
  Returns an encoder that encodes onto an $io.Writer.
  */
  constructor.private_ writer/io.Writer:
    super writer

  /** See $EncoderBase_.encode */
  // TODO(florian): Remove when toitdoc compile understands inherited methods
  encode obj/any converter/Lambda:
    return super obj converter

  /** See $EncoderBase_.put-unquoted */
  // TODO(florian): Remove when toitdoc compile understands inherited methods
  put-unquoted data -> none:
    super data

  encode-string_ str:
    escaped := escape-string str
    size := escaped.size
    writer_.write-byte '"'
    writer_.write escaped
    writer_.write-byte '"'

  encode-number_ number:
    if number is float and not number.is-finite:
      throw "INVALID_JSON_NUMBER"
    str := number.to-string
    writer_.write str

  encode-true_:
    writer_.write "true"

  encode-false_:
    writer_.write "false"

  encode-null_:
    writer_.write "null"

  encode-map_ map [converter]:
    writer_.write-byte '{'

    first := true
    map.do: |key value|
      if not first: writer_.write-byte ','
      first = false
      if key is not string:
        throw "INVALID_JSON_OBJECT"
      encode-string_ key
      writer_.write-byte ':'
      encode value converter

    writer_.write-byte '}'

  encode-list_ list [converter]:
    put-list list.size (: list[it]) converter

  /**
  Outputs a list-like thing to the JSON stream.
  This can be used by converter blocks.
  The generator is called repeatedly with indices from 0 to size - 1.
  */
  put-list size/int [generator] [converter]:
    writer_.write-byte '['

    for i := 0; i < size; i++:
      if i > 0: writer_.write-byte ','
      encode (generator.call i) converter

    writer_.write-byte ']'

class Decoder:
  bytes_ := null
  offset_ := 0
  tmp-buffer_ ::= io.Buffer
  utf-8-buffer_/ByteArray? := null
  seen-strings_/Set? := null
  static MAX-DEDUPED-STRING-SIZE_ ::= 128
  static MAX-DEDUPED-STRINGS_ ::= 128

  decode bytes -> any:
    bytes_ = bytes
    offset_ = 0
    seen-strings_ = {}

    result := decode_
    offset_ = skip-whitespaces_ bytes_ offset_
    if offset_ != bytes.size: throw "INVALID_JSON_CHARACTER"
    return result

  decode_:
    c := skip-to-next_
    if c == '"': return decode-string_
    else if c == '{': return decode-map_
    else if c == '[': return decode-list_
    else if c == 't': return decode-true_
    else if c == 'f': return decode-false_
    else if c == 'n': return decode-null_
    else if c == '-' or '0' <= c <= '9': return decode-number_
    else: throw "INVALID_JSON_CHARACTER"

  // Gets the hash of a string that contains no backslashes and ends
  // at the next double quote character.  Returns -1 if this is too
  // difficult.
  static hash-simple-string_ bytes offset -> int:
    #primitive.core.hash-simple-json-string:
      return -1

  // Uses blob_index_of primitive to get the size of a string that ends at the
  // next double quote character.  We know from hash_simple_string_ that there
  // are no backslash-escapes before the closing double quote.
  static end-of-json-string_ bytes character offset end -> int:
    #primitive.core.blob-index-of

  // Compares the found string (from the set) with the bytes in
  // the buffer, terminated by a double quote.
  static compare-simple-string_ bytes offset found/string -> bool:
    #primitive.core.compare-simple-json-string

  decode-string_:
    expect_ '"'

    hash := hash-simple-string_ bytes_ offset_
    if hash == -1:
      return slow-decode-string_

    result := null
    seen-strings_.get-by-hash_ hash
      --initial=:
        length := (end-of-json-string_ bytes_ '"' offset_ bytes_.size) - offset_
        result = bytes_.to-string offset_ offset_ + length
        offset_ += length + 1
        // Don't put huge strings in the cache, and don't grow it when it has
        // likely seen all the repeated key strings.
        put-in-set := result.size <= MAX-DEDUPED-STRING-SIZE_ and seen-strings_.size < MAX-DEDUPED-STRINGS_
        put-in-set ? result : null
      --compare=: | found |
        if compare-simple-string_ bytes_ offset_ found:
          offset_ += found.size + 1
          return found
        false
    return result

  slow-decode-string_:
    buffer := tmp-buffer_
    buffer.clear
    while true:
      ensure-in-string_ 1

      c := bytes_[offset_]

      if c == '"':
        break
      else if c == '\\':
        offset_++
        ensure-in-string_ 1
        c = bytes_[offset_]
        if      c == 'b': c = '\b'
        else if c == 'f': c = '\f'
        else if c == 'n': c = '\n'
        else if c == 'r': c = '\r'
        else if c == 't': c = '\t'
        else if c == 'u':
          offset_++
          // Read 4 hex digits.
          ensure-in-string_ 4
          c = read-four-hex-digits_
          if 0xd800 <= c <= 0xdbff:
            // First part of a surrogate pair.
            ensure-in-string_ 6
            if bytes_[offset_] != '\\' or bytes_[offset_ + 1] != 'u': throw "UNPAIRED_SURROGATE"
            offset_ += 2
            part-2 := read-four-hex-digits_
            if not 0xdc00 <= part-2 <= 0xdfff: throw "INVALID_SURROGATE_PAIR"
            c = 0x10000 + ((c & 0x3ff) << 10) | (part-2 & 0x3ff)
          buf-8 := utf-8-buffer_
          if not buf-8:
            utf-8-buffer_ = ByteArray 4
            buf-8 = utf-8-buffer_
          bytes := utf-8-bytes c
          write-utf-8-to-byte-array buf-8 0 c
          buffer.write buf-8 0 bytes
          continue

      buffer.write-byte c
      offset_++

    offset_++
    result := buffer.to-string
    if seen-strings_.size >= MAX-DEDUPED-STRINGS_ or result.size > MAX-DEDUPED-STRING-SIZE_:
      return result
    return seen-strings_.get-by-hash_ result.hash-code
      --initial=: result
      --compare=: | found | found == result

  read-four-hex-digits_ -> int:
    hex-value := 0
    4.repeat:
      hex-value <<= 4
      hex-value += hex-char-to-value bytes_[offset_++] --if-error=(: throw "BAD \\u ESCAPE IN JSON STRING")
    return hex-value

  decode-map_:
    expect_ '{'

    map := {:}

    while true:
      if skip-to-next_ == '}': break

      if map.size > 0: expect_ ','

      skip-to-next_
      key := decode-string_

      skip-to-next_
      expect_ ':'

      value := decode_
      map[key] = value

    offset_++
    return map

  decode-list_:
    expect_ '['

    list := []

    while true:
      if skip-to-next_ == ']': break

      if list.size > 0: expect_ ','

      value := decode_
      list.add value

    offset_++
    return list

  /**
  Appends more input to $bytes_, and drops the bytes before $offset_.

  Returns false if there is no more input.
  Overridden by $StreamingDecoder.
  */
  get-more_ -> bool:
    return false

  /**
  Skips whitespace and returns the byte at the new $offset_.
  */
  skip-to-next_ -> int:
    while true:
      offset_ = skip-whitespaces_ bytes_ offset_
      if offset_ < bytes_.size: return bytes_[offset_]
      if not get-more_: throw UNEXPECTED-END_

  /**
  Ensures that the next $count bytes are available.
  */
  ensure-in-string_ count/int -> none:
    while offset_ + count > bytes_.size:
      if not get-more_: throw "UNTERMINATED_JSON_STRING"

  // An int used as a 32-entry bitmap that distinguishes between
  // characters that can continue a number and characters that
  // can terminate a number.  See explanation in the primitive code.
  static NUMBER-TABLE ::= 0x3ff6820
  // A bitmap that identifies which characters indicate a floating
  // point number.  Those characters are '.', 'e', and 'E'.
  static FLOAT-TABLE  ::=    0x4020

  static simple-size-of-number bytes offset -> int:
    #primitive.core.size-of-json-number:
      is-float := 0
      o := offset + 1
      for ; o < bytes.size; o++:
        c := bytes[o]
        // Unicode characters can't be part of a number.  Carriage return is
        // misidentified as a continuation of a number by the bitmap and must
        // be handled specially.
        if c == null or c == '\r': break
        if (NUMBER-TABLE >> (c & 0x1f)) & 1 == 0: break
        is-float |= (FLOAT-TABLE >> (c & 0x1f)) & 1
      return is-float == 1 ? -o : o

  decode-number_:
    o/int := simple-size-of-number bytes_ offset_
    // If the number ends at the end of the buffer we need to read more to
    // see if it continues in the next byte array.
    while o.abs == bytes_.size and get-more_:
      o = simple-size-of-number bytes_ offset_
    start := offset_
    offset_ = o.abs

    data := bytes_ is StringView_ ? bytes_.str_ : bytes_
    if o < 0: return float.parse_ data start -o --if-error=: throw it
    return int.parse_ data start o --radix=10 --if-error=: throw it

  decode-true_:
    "true".do: expect_ it
    return true

  decode-false_:
    "false".do: expect_ it
    return false

  decode-null_:
    "null".do: expect_ it
    return null

  expect_ byte:
    if offset_ == bytes_.size and not get-more_: throw UNEXPECTED-END_
    if bytes_[offset_++] != byte: throw "INVALID_JSON_CHARACTER"

  static skip-whitespaces_ bytes offset -> int:
    #primitive.core.json-skip-whitespace:
      while offset < bytes.size:
        c := bytes[offset]
        if c != ' ' and c != '\n' and c != '\t' and c != '\r':
          return offset
        offset++
      return offset


class StreamingDecoder extends Decoder:
  buffered-reader_/io.Reader? := null

  /// $reader can be either an $io.Reader, $Reader or a $BufferedReader.
  /// Support for $Reader and $BufferedReader will be removed in a future.
  decode-stream reader -> any:
    if reader is not io.Reader:
      buffered-reader_ = io.Reader.adapt reader
    else:
      buffered-reader_ = reader as io.Reader
    seen-strings_ = {}
    bytes_ = #[]
    offset_ = 0
    // Skip whitespace to get to the first data.
    while offset_ == bytes_.size:
      if not get-more_: throw "EMPTY_READER"
      offset_ = Decoder.skip-whitespaces_ bytes_ offset_

    result := decode_
    if offset_ != bytes_.size:
      buffered-reader_.unget bytes_[offset_..]
      if reader is BufferedReader and buffered-reader_.buffered-size != 0:
        // Copy over the buffered data to the reader that was passed in.
        (reader as BufferedReader).unget (buffered-reader_.peek-bytes buffered-reader_.buffered-size)
    bytes_ = null
    offset_ = 0
    return result

  get-more_ -> bool:
    next-bytes/ByteArray? := null
    while true:
      next-bytes = buffered-reader_.read
      if not next-bytes: return false
      if next-bytes.size != 0: break
    bytes_ = offset_ == bytes_.size ? next-bytes : bytes_[offset_..] + next-bytes
    offset_ = 0
    return true

class StringView_:
  str_ ::= ?

  constructor .str_:

  operator [] i:
    return str_.at --raw i

  operator [..] --from=0 --to=size:
    return StringView_ str_[from..to]

  to-string from to:
    return str_.copy from to

  size:
    return str_.size
