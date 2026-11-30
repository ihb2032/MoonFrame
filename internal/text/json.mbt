// The JSON nesting bound the readers keep. The 1.0 parser made deep
// containers stack-safe and deprecated its own depth label, so the depth a
// reader's own walks can afford is counted here, before the parse.

///|
/// Whether `text`'s bracket nesting stays within `limit`: a scan over the
/// code units that ignores string contents and the escapes inside them, so a
/// depth bound counts the containers a parse would build, not braces a string
/// happens to spell.
pub fn json_depth_within(text : StringView, limit : Int32) -> Bool {
  let units = text.code_units()
  let mut depth = 0
  let mut in_string = false
  let mut escaped = false
  for i = 0; i < units.length(); i = i + 1 {
    let c = units[i].to_int()
    if in_string {
      if escaped {
        escaped = false
      } else if c == 0x5C {
        escaped = true
      } else if c == 0x22 {
        in_string = false
      }
    } else if c == 0x22 {
      in_string = true
    } else if c == 0x7B || c == 0x5B {
      depth = depth + 1
      if depth > limit {
        return false
      }
    } else if c == 0x7D || c == 0x5D {
      depth = depth - 1
    }
  }
  true
}
