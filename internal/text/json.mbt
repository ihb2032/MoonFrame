// The JSON nesting bound the readers keep. The 1.0 parser made deep
// containers stack-safe and deprecated its own depth label, so the depth a
// reader's own walks can afford is counted here, before the parse.

///|
/// Whether `text`'s bracket nesting stays within `limit`: a scan over the
/// code units that ignores string contents and the escapes inside them, so a
/// depth bound counts the containers a parse would build, not braces a string
/// happens to spell. Counts through the bit-parallel quote mask shared
/// with the readers' nesting pre-scan.
pub fn json_depth_within(text : StringView, limit : Int32) -> Bool {
  json_nesting_violation(text, limit) is None
}

///|
/// Split a `@json.ParseError` `Show` message of the form
/// `"<head> at line <line>, column <column>"` on its final `" at line "`
/// marker. Returns `None` when the text does not carry that suffix or either
/// coordinate is not a non-negative 32-bit decimal integer.
pub fn split_at_line_column(text : StringView) -> (StringView, Int32, Int32)? {
  let marker : StringView = " at line "
  let col_marker : StringView = ", column "
  match text.rev_find(marker) {
    None => None
    Some(at) => {
      let head = text[:at]
      let coords = text[at + marker.length():]
      match coords.find(col_marker) {
        None => None
        Some(comma) => {
          let line_str = coords[:comma]
          let col_str = coords[comma + col_marker.length():]
          match (parse_nonneg_int32(line_str), parse_nonneg_int32(col_str)) {
            (Some(line), Some(col)) => Some((head, line, col))
            _ => None
          }
        }
      }
    }
  }
}

///|
/// Parse a non-empty ASCII decimal string into a non-negative `Int32`.
fn parse_nonneg_int32(text : StringView) -> Int32? {
  if text.length() == 0 {
    return None
  }
  let mut acc = 0L
  for c in text {
    if c < '0' || c > '9' {
      return None
    }
    acc = acc * 10L + (c.to_int() - '0'.to_int()).to_int64()
    if acc > 2147483647L {
      return None
    }
  }
  Some(acc.to_int())
}
