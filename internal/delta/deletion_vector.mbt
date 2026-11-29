// A file's deletion vector as its add action describes it: where the vector
// lies and what it holds. A vector is stored three ways — in a file whose
// table-relative path is rebuilt from a UUID, inline in the log, or in a
// file under an absolute path — and its text is Z85-encoded: four bytes
// spelled as five characters of an alphabet JSON strings can carry.

///|
/// The Z85 alphabet: the eighty-five characters the encoding spells bytes
/// with.
const Z85 : String = "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ.-:+=^!/*?&<>()[]{}@%$#"

///|
/// How many characters the encoded UUID at the end of a file vector's text
/// takes: sixteen bytes, four to five characters.
const UUID_TEXT : Int32 = 20

///|
/// How much of a vector's text a message quotes.
const QUOTED : Int32 = 48

///|
/// The storage type of a vector stored in a file the table holds.
const STORED_IN_TABLE : String = "u"

///|
/// The storage type of a vector stored inline in the log.
const STORED_INLINE : String = "i"

///|
/// The text with at most its first `QUOTED` characters, for a message.
fn quoted(text : String) -> String {
  if text.length() <= QUOTED {
    text
  } else {
    "\{text[:QUOTED].to_owned()}…"
  }
}

///|
/// Where `c` stands in the Z85 alphabet, or `None` when it is not one of
/// its characters.
fn z85_digit(c : Char) -> Int64? {
  let mut place = 0
  for letter in Z85.iter() {
    if letter == c {
      return Some(place.to_int64())
    }
    place = place + 1
  }
  None
}

///|
/// The bytes a Z85 text spells: every five characters one 32-bit number,
/// its bytes big-endian. A text whose length is not a multiple of five, a
/// character outside the alphabet, or a group that spells more than 32 bits
/// answers `None`.
fn z85_decode(text : String) -> Bytes? {
  if text.length() % 5 != 0 {
    return None
  }
  let out : Array[Byte] = []
  let mut value = 0L
  let mut places = 0
  for c in text.iter() {
    match z85_digit(c) {
      None => return None
      Some(digit) => {
        value = value * 85L + digit
        places = places + 1
      }
    }
    if places == 5 {
      if value > 4294967295L {
        return None
      }
      for shift = 24; shift >= 0; shift = shift - 8 {
        out.push(((value >> shift) & 0xFFL).to_byte())
      }
      value = 0L
      places = 0
    }
  }
  Some(Bytes::from_array(out))
}

///|
/// The canonical text of a UUID: its sixteen bytes as thirty-two lowercase
/// hexadecimal digits, hyphenated after the eighth, twelfth, sixteenth and
/// twentieth.
fn uuid_text(bytes : Bytes) -> String {
  let out = StringBuilder()
  for i in 0..<16 {
    if i == 4 || i == 6 || i == 8 || i == 10 {
      out.write_char('-')
    }
    out.write_string(bytes[i].to_hex())
  }
  out.to_string()
}

///|
/// The file a `u` vector lies in, relative to the table root: the UUID's
/// name under the random prefix the log gives it, when it gives one —
/// a folder, which a prefix ending in a slash already spells.
fn vector_file(prefix : String, uuid : String) -> String {
  let name = "deletion_vector_\{uuid}.bin"
  if prefix.is_empty() {
    name
  } else if prefix.has_suffix("/") {
    "\{prefix}\{name}"
  } else {
    "\{prefix}/\{name}"
  }
}

///|
/// A deletion vector as its descriptor spells it.
///
/// Raises `DataError`:
/// - `ParseError` when a size or the offset is negative, when the text of
///   a `u` vector does not end in the Z85 text of a UUID, when an inline
///   vector's text is not Z85, and when an inline vector carries an offset;
/// - `Unsupported` for any storage type but `u` and `i` — `p` names an
///   absolute path — and when the file a `u` vector names would lead
///   outside the table.
fn read_deletion_vector(
  place : Where,
  descriptor : Map[String, Json],
) -> DeltaDeletionVector raise @types.DataError {
  let storage = want_string(place, descriptor, "storageType")
  let spelled = want_string(place, descriptor, "pathOrInlineDv")
  let size = want_integer(place, descriptor, "sizeInBytes")
  let cardinality = want_integer(place, descriptor, "cardinality")
  let offset = opt_integer(place, descriptor, "offset")
  if size < 0 {
    raise place.bad(
      "a deletion vector's sizeInBytes is \{size}, which is negative",
    )
  }
  if cardinality < 0 {
    raise place.bad(
      "a deletion vector's cardinality is \{cardinality}, which is negative",
    )
  }
  match offset {
    Some(at) =>
      if at < 0 {
        raise place.bad(
          "a deletion vector's offset is \{at}, which is negative",
        )
      }
    None => ()
  }
  if storage == STORED_IN_TABLE {
    let units = spelled.length()
    if units < UUID_TEXT {
      raise place.bad(
        "a deletion vector's pathOrInlineDv \"\{quoted(spelled)}\" is shorter than the \{UUID_TEXT} characters its UUID takes",
      )
    }
    let suffix = spelled[units - UUID_TEXT:].to_owned()
    let uuid = match z85_decode(suffix) {
      Some(bytes) => uuid_text(bytes)
      None =>
        raise place.bad(
          "a deletion vector's pathOrInlineDv ends in \"\{quoted(suffix)}\", which is not the Z85 text of its UUID",
        )
    }
    let prefix = spelled[:units - UUID_TEXT].to_owned()
    let path = vector_file(prefix, uuid)
    if is_absolute(path) {
      raise place.refuse(
        "a deletion vector lies in the file \"\{path}\", whose path is absolute, and this reader reads table-relative paths only",
      )
    }
    if climbs_out(path) {
      raise place.refuse(
        "a deletion vector lies in the file \"\{path}\", whose path has a .. segment and climbs out of the table",
      )
    }
    let start = match offset {
      Some(at) => at
      // The record of the file's first vector starts after the file's
      // version byte, which is where a descriptor without an offset points.
      None => 1L
    }
    {
      storage_type: storage,
      path,
      inline: b"",
      offset: start,
      size_in_bytes: size,
      cardinality,
    }
  } else if storage == STORED_INLINE {
    match offset {
      Some(at) =>
        raise place.bad(
          "an inline deletion vector carries the offset \{at}, where the format leaves an inline vector none",
        )
      None => ()
    }
    let data = match z85_decode(spelled) {
      Some(bytes) => bytes
      None =>
        raise place.bad(
          "an inline deletion vector's pathOrInlineDv \"\{quoted(spelled)}\" is not Z85 text",
        )
    }
    // The declared size is kept as declared and not held against the
    // decoded length: the encoding spells four bytes as five characters, so
    // a writer pads a vector whose length is not a multiple of four, and
    // the reference reader reads such a vector by its bitmap alone.
    {
      storage_type: storage,
      path: "",
      inline: data,
      offset: 0L,
      size_in_bytes: size,
      cardinality,
    }
  } else if storage == "p" {
    raise place.refuse(
      "a deletion vector lies under the absolute path \"\{quoted(spelled)}\", and this reader reads table-relative paths only",
    )
  } else {
    raise place.refuse(
      "a deletion vector has the storage type \"\{storage}\", which this reader does not read",
    )
  }
}
