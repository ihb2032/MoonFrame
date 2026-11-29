// What the rest of the reader shares: the two forms every refusal takes,
// the place in the log a refusal names, the checked reads of JSON values —
// each refusing a value of the wrong shape by naming the member — the depth
// bound every document is held to before the parser sees it, and the
// checksum a deletion vector file carries.

///|
/// A refusal of bytes that do not hold together, or of a log the protocol
/// forbids: a malformed file.
fn malformed(what : String) -> @types.DataError {
  @types.DataError::ParseError(
    @types.ParseErrorDetail::Message("delta: " + what),
  )
}

///|
/// A shape the format allows and this reader does not carry.
fn cannot_carry(what : String) -> @types.DataError {
  @types.DataError::Unsupported("delta: " + what)
}

///|
/// A refusal of a deletion vector, naming the byte it was found at.
fn bad_byte(at : Int32, what : String) -> @types.DataError {
  malformed("byte \{at}: \{what}")
}

///|
/// A refusal of a deletion vector that names no byte: the range asked for
/// is itself at fault.
fn bad_vector(what : String) -> @types.DataError {
  malformed(what)
}

///|
/// Why the JSON parser refused a document, as a reader counts columns: the
/// first column is 1. A character or a text is spelled escaped, without
/// quotes of its own: the message supplies them.
fn json_fault(err : @json.ParseError) -> String {
  match err {
    InvalidChar(position, c) =>
      "an invalid character '\{c.escape(quote=false)}' at column \{position.column + 1}"
    InvalidEof => "it ends before the JSON is complete"
    InvalidNumber(position, text) =>
      "the number '\{text.escape(quote=false)}' at column \{position.column + 1} is not a number"
    InvalidIdentEscape(position) =>
      "an invalid escape at column \{position.column + 1}"
    DuplicateKey(position, key) =>
      "the key \"\{key.escape(quote=false)}\" at column \{position.column + 1} repeats"
    DepthLimitExceeded => "it nests deeper than \{JSON_MAX_DEPTH} brackets"
  }
}

///|
/// Where a line of the log is: the commit's version and the line's number
/// within the commit file, both as a reader would count them.
priv struct Where {
  version : Int64
  line : Int32
}

///|
/// The place spelled for a message: `commit 0, line 3: `.
fn Where::at(self : Where) -> String {
  "commit \{self.version}, line \{self.line}: "
}

///|
/// The log at this place does not hold together.
fn Where::bad(self : Where, what : String) -> @types.DataError {
  malformed("\{self.at()}\{what}")
}

///|
/// The log at this place spells a shape this reader does not carry.
fn Where::refuse(self : Where, what : String) -> @types.DataError {
  cannot_carry("\{self.at()}\{what}")
}

///|
/// How deep a document may nest before it is refused without being parsed:
/// the parser is given the same bound, so nothing it reads recurses past it.
const JSON_MAX_DEPTH : Int32 = 256

///|
/// `true` when `text` opens more than `cap` brackets outside its strings.
/// Backslashes inside a string step over the character they escape, so
/// `\"` never closes it and `\\"` does.
fn nesting_past(text : String, cap : Int32) -> Bool {
  let mut depth = 0
  let mut in_string = false
  let mut escaped = false
  for c in text.iter() {
    if in_string {
      if escaped {
        escaped = false
      } else if c == '\\' {
        escaped = true
      } else if c == '"' {
        in_string = false
      }
    } else if c == '"' {
      in_string = true
    } else if c == '{' || c == '[' {
      depth = depth + 1
      if depth > cap {
        return true
      }
    } else if c == '}' || c == ']' {
      depth = depth - 1
    }
  }
  false
}

///|
/// How a JSON value's kind is named in a message.
fn shape(json : Json) -> String {
  match json {
    Null => "null"
    True => "a boolean"
    False => "a boolean"
    Number(_, ..) => "a number"
    String(_) => "a string"
    Array(_) => "an array"
    Object(_) => "an object"
  }
}

///|
/// The string a required member holds.
fn want_string(
  place : Where,
  members : Map[String, Json],
  key : String,
) -> String raise @types.DataError {
  match members.get(key) {
    Some(String(text)) => text
    Some(other) => raise place.bad("\{key} is \{shape(other)}, not a string")
    None => raise place.bad("\{key} is missing")
  }
}

///|
/// The string an optional member holds: `None` when it is absent or null.
fn opt_string(
  place : Where,
  members : Map[String, Json],
  key : String,
) -> String? raise @types.DataError {
  match members.get(key) {
    Some(String(text)) => Some(text)
    Some(Null) => None
    Some(other) => raise place.bad("\{key} is \{shape(other)}, not a string")
    None => None
  }
}

///|
/// The boolean a required member holds.
fn want_bool(
  place : Where,
  members : Map[String, Json],
  key : String,
) -> Bool raise @types.DataError {
  match members.get(key) {
    Some(True) => true
    Some(False) => false
    Some(other) => raise place.bad("\{key} is \{shape(other)}, not a boolean")
    None => raise place.bad("\{key} is missing")
  }
}

///|
/// The boolean an optional member holds: `None` when it is absent or null.
fn opt_bool(
  place : Where,
  members : Map[String, Json],
  key : String,
) -> Bool? raise @types.DataError {
  match members.get(key) {
    Some(True) => Some(true)
    Some(False) => Some(false)
    Some(Null) => None
    Some(other) => raise place.bad("\{key} is \{shape(other)}, not a boolean")
    None => None
  }
}

///|
/// The object a required member holds.
fn want_object(
  place : Where,
  members : Map[String, Json],
  key : String,
) -> Map[String, Json] raise @types.DataError {
  match members.get(key) {
    Some(Object(inner)) => inner
    Some(other) => raise place.bad("\{key} is \{shape(other)}, not an object")
    None => raise place.bad("\{key} is missing")
  }
}

///|
/// The object an optional member holds: `None` when it is absent or null.
fn opt_object(
  place : Where,
  members : Map[String, Json],
  key : String,
) -> Map[String, Json]? raise @types.DataError {
  match members.get(key) {
    Some(Object(inner)) => Some(inner)
    Some(Null) => None
    Some(other) => raise place.bad("\{key} is \{shape(other)}, not an object")
    None => None
  }
}

///|
/// The array a required member holds.
fn want_array(
  place : Where,
  members : Map[String, Json],
  key : String,
) -> Array[Json] raise @types.DataError {
  match members.get(key) {
    Some(Array(items)) => items
    Some(other) => raise place.bad("\{key} is \{shape(other)}, not an array")
    None => raise place.bad("\{key} is missing")
  }
}

///|
/// The array an optional member holds: `None` when it is absent or null.
fn opt_array(
  place : Where,
  members : Map[String, Json],
  key : String,
) -> Array[Json]? raise @types.DataError {
  match members.get(key) {
    Some(Array(items)) => Some(items)
    Some(Null) => None
    Some(other) => raise place.bad("\{key} is \{shape(other)}, not an array")
    None => None
  }
}

///|
/// The 64-bit integer a JSON number's text spells, or `None` when the text
/// is not a whole number that fits: the grammar is JSON's own — an optional
/// minus and decimal digits, no fraction, no exponent and no leading zero —
/// and a value past `Int64`'s range is refused rather than wrapped.
fn integer_text(text : String) -> Int64? {
  let mut negative = false
  let mut value = 0UL
  let mut digits = 0
  for c in text.iter() {
    if digits == 0 && !negative && c == '-' {
      negative = true
      continue
    }
    if c < '0' || c > '9' {
      return None
    }
    if digits == 1 && value == 0UL {
      // A leading zero: JSON writes none.
      return None
    }
    let digit = (c.to_int() - '0'.to_int()).to_uint64()
    let limit = if negative {
      9223372036854775808UL
    } else {
      9223372036854775807UL
    }
    if value > (limit - digit) / 10UL {
      return None
    }
    value = value * 10UL + digit
    digits = digits + 1
  }
  if digits == 0 {
    return None
  }
  if negative {
    Some((0UL - value).reinterpret_as_int64())
  } else {
    Some(value.reinterpret_as_int64())
  }
}

///|
/// The 64-bit integer a JSON number spells, or `None` when it spells none.
/// Only the text the parser preserved is read — every document here is
/// parsed with its numbers' text kept — so a number too large for a
/// double's 53 bits keeps its digits.
fn integer_of(json : Json) -> Int64? {
  match json {
    Number(_, repr=Some(text)) => integer_text(text)
    _ => None
  }
}

///|
/// The 64-bit integer a required member holds.
fn want_integer(
  place : Where,
  members : Map[String, Json],
  key : String,
) -> Int64 raise @types.DataError {
  match members.get(key) {
    Some(number) =>
      match integer_of(number) {
        Some(value) => value
        None =>
          raise place.bad("\{key} is \{shape(number)}, not a 64-bit integer")
      }
    None => raise place.bad("\{key} is missing")
  }
}

///|
/// The 64-bit integer an optional member holds: `None` when it is absent or
/// null.
fn opt_integer(
  place : Where,
  members : Map[String, Json],
  key : String,
) -> Int64? raise @types.DataError {
  match members.get(key) {
    Some(Null) => None
    Some(number) =>
      match integer_of(number) {
        Some(value) => Some(value)
        None =>
          raise place.bad("\{key} is \{shape(number)}, not a 64-bit integer")
      }
    None => None
  }
}

///|
/// `true` when an optional integer is present and below zero.
fn is_negative(value : Int64?) -> Bool {
  match value {
    Some(number) => number < 0
    None => false
  }
}

///|
/// The strings an array member holds, in order.
fn string_array(
  place : Where,
  items : Array[Json],
  key : String,
) -> Array[String] raise @types.DataError {
  let names : Array[String] = []
  for item in items {
    match item {
      String(name) => names.push(name)
      other => raise place.bad("\{key} holds \{shape(other)}, not a string")
    }
  }
  names
}

///|
/// The pairs of an object that maps strings to strings or nulls, in the
/// document's order — each value as read, so a caller can tell a null from
/// a string.
fn string_pairs(
  place : Where,
  inner : Map[String, Json],
  key : String,
) -> Array[(String, String?)] raise @types.DataError {
  let pairs : Array[(String, String?)] = []
  for name, value in inner {
    match value {
      String(text) => pairs.push((name, Some(text)))
      Null => pairs.push((name, None))
      other =>
        raise place.bad(
          "\{key} holds \{shape(other)} under \"\{name}\", not a string",
        )
    }
  }
  pairs
}

///|
/// The pairs of a required member that maps strings to strings or nulls.
fn want_pairs(
  place : Where,
  members : Map[String, Json],
  key : String,
) -> Array[(String, String?)] raise @types.DataError {
  string_pairs(place, want_object(place, members, key), key)
}

///|
/// The pairs of an optional member that maps strings to strings or nulls:
/// `None` when the member is absent or null.
fn opt_pairs(
  place : Where,
  members : Map[String, Json],
  key : String,
) -> Array[(String, String?)]? raise @types.DataError {
  match opt_object(place, members, key) {
    Some(inner) => Some(string_pairs(place, inner, key))
    None => None
  }
}

///|
/// The CRC-32 of `bytes` from `start` up to `end`: the reflected polynomial
/// 0x04C11DB7, initialised and inverted — the checksum a deletion vector
/// file carries over its magic number and bitmap.
fn crc32(bytes : Bytes, start~ : Int32, end~ : Int32) -> UInt32 {
  let mut crc = 0xFFFFFFFFU
  for i = start; i < end; i = i + 1 {
    crc = crc ^ bytes[i].to_uint()
    for _ in 0..<8 {
      if (crc & 1U) == 1U {
        crc = (crc >> 1) ^ 0xEDB88320U
      } else {
        crc = crc >> 1
      }
    }
  }
  crc ^ 0xFFFFFFFFU
}
