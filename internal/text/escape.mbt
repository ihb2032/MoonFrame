// Debug-rendering helper shared, as a `pub` cross-package helper, by the
// handwritten `Show` impls for the value types (`Scalar`, `DataError`, and
// `Field` —
// and through `Field`, the `Schema`) and by the expression and lazy plan
// renderers (`explain`), which escape column names, string
// literals, and file-source paths the same way. The `Show` impls wrap a
// string payload in double quotes
// (`String("ab")`, `ColumnNotFound("age")`, `Field { name: "age", ... }`),
// so a payload that itself contains a `"` or `\` would otherwise render
// ambiguously and non-round-trippably (`String("a"b")`). Escaping `\`, `"`,
// and the control characters `\n` / `\r` / `\t` keeps the quoted form
// unambiguous and on one line, the way a debug renderer escapes a
// string literal. Scalar value-form rendering (`Scalar::to_string`) leaves
// top-level `String` cells unquoted, while nested `List` / `Struct` values
// and the variant / struct `Show` forms escape through this helper.
//
// One-file-one-test exemption: this helper has no dedicated
// test file of its own. (doc-guard: unresolved) It is covered through the `Scalar` / `DataError` /
// `Field` `Show` tests that render payloads containing `"` and `\`.

///|
/// Escape `s` for embedding inside a double-quoted debug rendering: a
/// backslash becomes `\\`, a double quote becomes `\"`, and the control
/// characters newline / carriage-return / tab become `\n` / `\r` / `\t`.
/// Every other control character — the rest of the C0 range, `DEL`, and the
/// Unicode line/paragraph separators `NEL` / `LS` / `PS` — becomes a `\uXXXX`
/// escape, so a hostile payload (e.g. an `ESC` from a malformed CSV header)
/// cannot inject a newline or forge an extra line into the quoted form. (The
/// escape set targets line injection; the C1 range 0x80–0x9F is left as-is —
/// harmless under UTF-8 output, which emits it as multi-byte sequences rather
/// than raw 8-bit controls.) A single forward pass, so a backslash introduced
/// here is never itself re-escaped. Total — pure string assembly, no failure
/// path.
pub fn escape_debug(s : String) -> String {
  let buf = StringBuilder()
  for ch in s.iter() {
    match ch {
      '\\' => {
        buf.write_char('\\')
        buf.write_char('\\')
      }
      '"' => {
        buf.write_char('\\')
        buf.write_char('"')
      }
      '\n' => {
        buf.write_char('\\')
        buf.write_char('n')
      }
      '\r' => {
        buf.write_char('\\')
        buf.write_char('r')
      }
      '\t' => {
        buf.write_char('\\')
        buf.write_char('t')
      }
      _ => {
        // The remaining control characters — the rest of the C0 range, `DEL`,
        // and the Unicode line/paragraph separators — take the `\uXXXX` form;
        // `\n` / `\r` / `\t` were matched by their own short escapes above.
        let cp = ch.to_int()
        if cp < 0x20 || cp == 0x7f || cp == 0x85 || cp == 0x2028 || cp == 0x2029 {
          write_unicode_escape(buf, ch)
        } else {
          buf.write_char(ch)
        }
      }
    }
  }
  buf.to_string()
}

///|
/// Append the `\uXXXX` (four lowercase hex digits) escape of `ch` to `buf`.
/// Every escaped code point (C0 / DEL / the separators) is below `U+10000`,
/// so four digits suffice.
fn write_unicode_escape(buf : StringBuilder, ch : Char) -> Unit {
  let digits : ReadOnlyArray[Char] = [
    '0', '1', '2', '3', '4', '5', '6', '7', '8', '9', 'a', 'b', 'c', 'd', 'e', 'f',
  ]
  let cp = ch.to_int()
  buf.write_char('\\')
  buf.write_char('u')
  buf.write_char(digits[(cp >> 12) & 0xF])
  buf.write_char(digits[(cp >> 8) & 0xF])
  buf.write_char(digits[(cp >> 4) & 0xF])
  buf.write_char(digits[cp & 0xF])
}
