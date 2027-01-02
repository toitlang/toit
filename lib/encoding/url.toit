// Copyright (C) 2022 Toitware ApS. All rights reserved.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import io

NEEDS-ENCODING_ ::= ByteArray '~' - '-' + 1:
  c := it + '-'
  (c == '-' or c == '_' or c == '.' or c == '~' or '0' <= c <= '9' or 'A' <= c <= 'Z' or 'a' <= c <= 'z') ? 0 : 1

// Takes an ASCII string or a byte array.
// Counts the number of bytes that need escaping.
count-escapes_ data/io.Data -> int:
  count := 0
  table := NEEDS-ENCODING_
  data.byte-size.repeat: | i/int |
    c := data.byte-at i
    if not '-' <= c <= '~':
      count++
    else if table[c - '-'] == 1:
      count++
  return count

url-encode_ from/io.Data -> string:
  escaped := count-escapes_ from
  if escaped == 0:
    if from is string: return from as string
    if from is not ByteArray:
      from = ByteArray.from from
    return (from as ByteArray).to-string

  result := ByteArray from.byte-size + escaped * 2
  pos := 0
  table := NEEDS-ENCODING_
  from.byte-size.repeat: | i/int |
    c := from.byte-at i
    if not '-' <= c <= '~' or table[c - '-'] == 1:
      result[pos] = '%'
      result[pos + 1] = to-upper-case-hex c >> 4
      result[pos + 2] = to-upper-case-hex c & 0xf
      pos += 3
    else:
      result[pos++] = c
  return result.to-string

/**
Encodes the given $data using URL-encoding, also known as percent encoding.

The characters 0-9, A-Z, and a-z are unchanged by the encoding, as are the
  characters '-', '_', '.', and '~'.  All other characters are encoded in
  hexadecimal, using the percent sign.  Thus a space character is encoded
  as "%20", and the Unicode snowman (☃) is encoded as "%E2%98%83".
*/
encode data/io.Data -> string:
  return url-encode_ data

/**
Decodes the given $data using URL-encoding, also known as percent encoding.
The function is liberal, accepting unencoded characters that should be
  encoded, with the exception of '%'.

Plus signs (+) are not decoded to spaces.

# Example
```
  url.decode "foo%20b%C3%A5r"  // Returns "foo bår".
```
*/
decode data/string -> string:
  if not data.contains "%": return data
  return (decode-binary data).to-string

/**
Variant of $decode.

Decodes the given $data using URL-encoding and returns the result as a byte array.
The encoded $data may contain characters that are not valid UTF-8.
*/
decode-binary data/string -> ByteArray:
  return decode-binary_ data: throw "INVALID_ARGUMENT"

/**
Variant of $decode that never throws.

Leaves percent signs that aren't followed by two hexadecimal digits unchanged,
  and replaces invalid UTF-8 with the Unicode replacement character. This is the
  behavior that https://url.spec.whatwg.org/ requires for parsing.
*/
decode-lenient_ data/string -> string:
  if not data.contains "%": return data
  return (decode-binary_ data: null).to-string-non-throwing

// Calls $if-malformed for each percent sign that isn't followed by two
// hexadecimal digits. If the block returns, then the percent sign is copied.
decode-binary_ data/string [if-malformed] -> ByteArray:
  count := 0
  data.size.repeat: | i/int |
    if (data.at --raw i) == '%':
      if escaped-byte_ data i: count++
      else: if-malformed.call

  if count == 0: return data.to-byte-array

  result := ByteArray data.size - 2 * count

  j := 0
  for i := 0; i < data.size; i++:
    c := data.at --raw i
    if c == '%':
      escaped := escaped-byte_ data i
      if escaped:
        c = escaped
        i += 2
    result[j++] = c
  return result

// Returns the byte that is encoded by the percent sign at the given $index, or
// null if the percent sign isn't followed by two hexadecimal digits.
escaped-byte_ data/string index/int -> int?:
  if index + 2 >= data.size: return null
  high := hex-char-to-value (data.at --raw index + 1) --if-error=: return null
  low := hex-char-to-value (data.at --raw index + 2) --if-error=: return null
  return (high << 4) | low

/**
A $QueryString is a part of a uniform resource locator (URL) that assigns
  values to specified parameters. It fits between the resource parts and
  the fragment part in the URL encoding:

  https://example.com/over/there?name=ferret#fish

The query part starts at the '?' character and ends at the start of the
  fragment part (if any). The fragment part starts at the '#' character.
  The encoding of the query part uses the application/x-www-form-urlencoded
  content type.

For convenience, the $QueryString collects any resource parts (scheme,
  authority, and path) as $QueryString.resource and the fragment as
  $QueryString.fragment.
*/
class QueryString:
  /**
  The resource of the input given to $QueryString.parse.
  The resource is the part of the URL that is before the first '?' character.
  It is decoded. For example, a '%20' is replaced by a space.
  May be the empty string if the input starts with a '?'.
  */
  resource/string
  /**
  The parsed and decoded query parameters.
  If a query parameter appears only once, then the value for that key is a string.
  If a query parameter appears multiple times, then the value for that key is a list of
    strings.
  */
  parameters/Map
  /**
  The fragment of the input given to $QueryString.parse.
  The fragment is the part of the URL that follows a '#' character.
  May be the empty string if the input ends with or does not contain a '#'.
  */
  fragment/string
  constructor.internal_ --.resource --.parameters --.fragment:

  /**
  Parses an $input string into a $QueryString by following the steps
    from https://url.spec.whatwg.org/#urlencoded-parsing and collects
    the resource parts and the fragment part as part of the parsing.

  The resource parts (scheme, authority, and path) and the fragment part
    are decoded, but not parsed any further, so $QueryString.parse supports partial URLs, like
    the ones where the the scheme and authority have been stripped.
  */
  static parse input/string -> QueryString:
    fragment := ""
    hash := input.index-of "#"
    if hash >= 0:
      fragment = input[hash + 1 ..]
      input = input[..hash]

    resource := input
    parameters := {:}
    question := input.index-of "?"
    if question >= 0:
      resource = input[..question]
      query := input[question + 1 ..]
      query.split "&" --drop-empty: | component/string |
        assign := component.index-of "="
        key/string := ?
        value/string := ?
        if assign >= 0:
          key = decode-form-urlencoded_ component[..assign]
          value = decode-form-urlencoded_ component[assign + 1 ..]
        else:
          key = decode-form-urlencoded_ component
          value = ""
        existing := parameters.get key
        if existing is string:
          parameters[key] = [existing, value]
        else if existing is List:
          existing.add value
        else:
          parameters[key] = value

    return QueryString.internal_
        --resource=decode-lenient_ resource
        --parameters=parameters
        --fragment=decode-lenient_ fragment

  /// Decodes the application/x-www-form-urlencoded $component string.
  static decode-form-urlencoded_ component/string -> string:
    return decode-lenient_ (component.replace --all "+" " ")
