// Paths as the log spells them: percent-encoded, and relative to the table
// root. A path is decoded once, and it is refused when it would lead
// outside the table — an absolute path, or one with a `..` segment.

///|
/// `true` when `path` is absolute: it starts with a slash, or it names a
/// scheme — a letter and then letters, digits, `+`, `-` or `.`, up to a
/// colon — the way `file:///…`, `s3://…` and a drive letter do.
fn is_absolute(path : String) -> Bool {
  let mut first = true
  for c in path.iter() {
    if first {
      if c == '/' || c == '\\' {
        return true
      }
      let letter = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
      if !letter {
        return false
      }
      first = false
    } else if c == ':' {
      return true
    } else {
      let digit = c >= '0' && c <= '9'
      let letter = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
      let sign = c == '+' || c == '-' || c == '.'
      if !(letter || digit || sign) {
        return false
      }
    }
  }
  false
}

///|
/// The value of a hexadecimal digit, or `None` for any other byte.
fn hex_digit(byte : Byte) -> Int32? {
  let value = byte.to_int()
  if value >= '0'.to_int() && value <= '9'.to_int() {
    Some(value - '0'.to_int())
  } else if value >= 'a'.to_int() && value <= 'f'.to_int() {
    Some(value - 'a'.to_int() + 10)
  } else if value >= 'A'.to_int() && value <= 'F'.to_int() {
    Some(value - 'A'.to_int() + 10)
  } else {
    None
  }
}

///|
/// `text` with every `%XX` escape replaced by the byte it spells. A percent
/// sign that two hexadecimal digits do not follow, or bytes that are not
/// well-formed UTF-8 once decoded, answers the reason.
fn percent_decode(text : String) -> Result[String, String] {
  let raw = @utf8.encode(text)
  let n = raw.length()
  let out : Array[Byte] = []
  let mut escaped = false
  let mut i = 0
  while i < n {
    let byte = raw[i]
    if byte == b'%' {
      if i + 2 >= n {
        return Err("a percent escape that is not two hexadecimal digits")
      }
      match (hex_digit(raw[i + 1]), hex_digit(raw[i + 2])) {
        (Some(high), Some(low)) => {
          out.push((high * 16 + low).to_byte())
          escaped = true
          i = i + 3
        }
        _ => return Err("a percent escape that is not two hexadecimal digits")
      }
    } else {
      out.push(byte)
      i = i + 1
    }
  }
  if !escaped {
    return Ok(text)
  }
  let decoded = Bytes::from_array(out)
  try @utf8.decode(decoded) catch {
    _ => Err("bytes that are not well-formed UTF-8")
  } noraise {
    plain => Ok(plain)
  }
}

///|
/// `true` when a `/`- or `\`-separated segment of `path` is `..`: the two
/// separators are read alike, so a path mixing them is no way out.
fn climbs_out(path : String) -> Bool {
  for segment in path.replace_all(old="\\", new="/").split("/") {
    if segment.equal_to_string("..") {
      return true
    }
  }
  false
}

///|
/// A data path as the log spells it, decoded to the table-relative path
/// the data file lies at.
///
/// Raises `DataError`:
/// - `ParseError` when the path is empty, when a percent escape is not two
///   hexadecimal digits, when the decoded bytes are not well-formed UTF-8
///   or hold a NUL byte;
/// - `Unsupported` when the path is absolute — before or after decoding —
///   or has a `..` segment: every path the plan names stays inside the
///   table.
fn decode_path(
  place : Where,
  spelled : String,
) -> String raise @types.DataError {
  if spelled.is_empty() {
    raise place.bad("the path is empty")
  }
  if is_absolute(spelled) {
    raise place.refuse(
      "the path \"\{spelled}\" is absolute, and this reader reads table-relative paths only",
    )
  }
  let decoded = match percent_decode(spelled) {
    Ok(plain) => plain
    Err(reason) => raise place.bad("the path \"\{spelled}\" has \{reason}")
  }
  if is_absolute(decoded) {
    raise place.refuse(
      "the path \"\{spelled}\" decodes to \"\{decoded}\", which is absolute, and this reader reads table-relative paths only",
    )
  }
  if decoded.contains_char('\u{0}') {
    raise place.bad(
      "the path \"\{spelled}\" decodes to a path holding a NUL byte",
    )
  }
  if climbs_out(decoded) {
    raise place.refuse(
      "the path \"\{spelled}\" decodes to \"\{decoded}\", which has a .. segment and climbs out of the table",
    )
  }
  decoded
}
