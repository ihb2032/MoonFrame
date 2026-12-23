///|
/// Parse a plain base-10 integer, or `None`. One ASCII pass over the
/// code units: an optional sign, at least one digit, no prefixes or
/// underscores, and a digit bound checked before every accumulation step
/// (overflow answers `None`). The shared routine behind the CSV reader's
/// `Int` inference, the JSON reader's recovery of an over-large integer
/// from its preserved text, and the column-level String→Int cast, so an
/// inferred column and an explicit cast agree on what text is an integer.
pub fn parse_decimal_int_opt(s : String) -> Int64? {
  let n = s.length()
  if n == 0 {
    return None
  }
  let neg = s[0] == '-'
  let mut i = if neg || s[0] == '+' { 1 } else { 0 }
  if i >= n {
    return None
  }
  // Accumulate the magnitude as a negative `Int64` (the wider negative
  // range reaches `Int64::MIN`), checking the digit bound before each
  // multiply so no step wraps.
  let last_limit : Int64 = if neg { 8L } else { 7L }
  let mut acc = 0L
  while i < n {
    let ch = s[i]
    if ch < '0' || ch > '9' {
      return None
    }
    let d = (ch.to_int() - '0'.to_int()).to_int64()
    if acc < -922337203685477580L ||
      (acc == -922337203685477580L && d > last_limit) {
      return None
    }
    acc = acc * 10L - d
    i = i + 1
  }
  if neg {
    Some(acc)
  } else {
    Some(-acc)
  }
}

///|
/// Exact powers of ten through `10^22` — the `Double` range Clinger's fast
/// path reads directly (the leading significand fits 2^53 and the scaling
/// power is exact, so one multiply/divide is the correctly rounded value).
let pow10_double : ReadOnlyArray[Double] = [
  1.0, 10.0, 100.0, 1000.0, 10000.0, 100000.0, 1000000.0, 10000000.0, 100000000.0,
  1000000000.0, 10000000000.0, 100000000000.0, 1000000000000.0, 10000000000000.0,
  100000000000000.0, 1000000000000000.0, 10000000000000000.0, 100000000000000000.0,
  1000000000000000000.0, 10000000000000000000.0, 100000000000000000000.0, 1000000000000000000000.0,
  10000000000000000000000.0,
]

///|
/// The Clinger fast path for a plain decimal literal: an optional sign, at
/// least one digit around at most one dot, an optional exponent, no
/// underscore or non-decimal spelling; the integer significand must fit
/// the exact `Double` range (`<= 2^53 - 1`) and the decimal exponent fall
/// in `[-22, 22]`. Anything outside returns `None` so the caller's
/// `@string.parse_double` path handles overflow, underflow, non-finite
/// names and long mantissas.
fn parse_clinger_double(s : String) -> Double? {
  let n = s.length()
  if n == 0 {
    return None
  }
  let mut i = 0
  let mut neg = false
  if s[0] == '-' || s[0] == '+' {
    neg = s[0] == '-'
    i = 1
  }
  let mut sig = 0L
  let mut exp10 = 0
  let mut seen_point = false
  let mut saw_digit = false
  while i < n {
    let ch = s[i]
    if ch >= '0' && ch <= '9' {
      saw_digit = true
      let d = (ch.to_int() - '0'.to_int()).to_int64()
      if seen_point {
        exp10 = exp10 - 1
      }
      if sig != 0L || d != 0L {
        if sig > 900719925474099L || (sig == 900719925474099L && d > 1L) {
          return None
        }
        sig = sig * 10L + d
      }
      i = i + 1
    } else if ch == '.' && !seen_point {
      seen_point = true
      i = i + 1
    } else {
      break
    }
  }
  if !saw_digit {
    return None
  }
  let mut exp_val = 0
  if i < n && (s[i] == 'e' || s[i] == 'E') {
    i = i + 1
    let mut esign = 1
    if i < n && (s[i] == '+' || s[i] == '-') {
      if s[i] == '-' {
        esign = -1
      }
      i = i + 1
    }
    let mut exp_digits = 0
    while i < n && s[i] >= '0' && s[i] <= '9' {
      exp_digits = exp_digits + 1
      if exp_val < 1000 {
        exp_val = exp_val * 10 + (s[i].to_int() - '0'.to_int())
      }
      i = i + 1
    }
    if exp_digits == 0 {
      return None
    }
    exp10 = exp10 + esign * exp_val
  }
  if i != n || exp10 < -22 || exp10 > 22 {
    return None
  }
  let mant = sig.to_double()
  let value = if exp10 >= 0 {
    mant * pow10_double[exp10]
  } else {
    mant / pow10_double[-exp10]
  }
  if neg {
    Some(-value)
  } else {
    Some(value)
  }
}

///|
/// Parse a "plain" `Double`, or `None`. A plain decimal literal whose integer
/// significand fits 2^53 and whose decimal exponent lies in [-22, 22]
/// answers through the Clinger fast path; anything else falls back to
/// `.parse_double`. Rejects `1_000`-style underscore
/// grouping up front (`parse_double` would accept it), then hands the text
/// to `parse_double`. The `nan` / `inf` / `infinity` literals it
/// recognises are returned as-is — the caller decides whether to keep them (the
/// CSV reader gates them behind `allow_nonfinite`; the column-level
/// String→`Float` cast accepts them). A finite literal beyond the `Double`
/// range collapses to
/// a signed `Infinity` (IEEE 754 overflow), exactly like the explicit `inf`
/// literal — so it too is gated by `allow_nonfinite` on the CSV path, rather
/// than being rejected as unparseable. Shared so inference and an explicit cast
/// agree on what text is a `Float`.
pub fn parse_plain_double_opt(s : String) -> Double? {
  match parse_clinger_double(s) {
    Some(v) => Some(v)
    None => {
      if s.iter().any(c => c == '_') {
        return None
      }
      try @string.parse_double(s.clamped_view()) catch {
        // `parse_double` fails for two disjoint reasons: a genuine
        // non-number, or a finite literal whose magnitude overflows `Double`. Per
        // IEEE 754 (and the documented String→Float contract) the overflow case
        // rounds to a signed `Infinity` rather than failing — matching the explicit
        // `inf` literal — while a genuine non-number stays
        // `None`. We tell them apart *structurally*: if `s` is valid finite-decimal
        // syntax yet parsing failed, an overflow past `Double::MAX` is the only
        // possible cause. This deliberately avoids matching the stdlib's
        // human-readable error text (previously the load-bearing
        // `"value out of range"`), so a reworded or typed stdlib error can no longer
        // silently flip an overflowing literal to `None`. The sign is a leading `-`
        // (`parse_double` accepts no leading whitespace).
        _ =>
          if is_finite_decimal_literal(s) {
            Some(
              if s.get_char(0) == Some('-') {
                @double.neg_infinity
              } else {
                @double.infinity
              },
            )
          } else {
            None
          }
      } noraise {
        x => Some(x)
      }
    }
  }
}

///|
/// `true` when `s` is a syntactically valid **finite** decimal float literal —
/// an optional `+` / `-` sign, a mantissa carrying at least one digit (`123`,
/// `1.5`, `1.`, `.5`), and an optional `e` / `E` exponent whose own sign is
/// optional but which needs at least one digit. It deliberately rejects the
/// `nan` / `inf` / `infinity` forms (those *parse*, so never reach the caller's
/// failure path), the `0x…` hex-float form (`parse_double` rejects it
/// too), and `1_000` underscore grouping (screened earlier). The grammar is a
/// subset of what `parse_double` accepts as a finite number, so a `true` result
/// guarantees the parse failure was overflow, never a syntax error. Backs
/// `parse_plain_double_opt`'s structural overflow / non-number split, replacing
/// a match on the stdlib's error message.
fn is_finite_decimal_literal(s : String) -> Bool {
  let n = s.length()
  let mut i = 0
  if i < n && (s[i] == '+' || s[i] == '-') {
    i = i + 1
  }
  let mut mantissa_digits = 0
  while i < n && s[i] >= '0' && s[i] <= '9' {
    i = i + 1
    mantissa_digits = mantissa_digits + 1
  }
  if i < n && s[i] == '.' {
    i = i + 1
    while i < n && s[i] >= '0' && s[i] <= '9' {
      i = i + 1
      mantissa_digits = mantissa_digits + 1
    }
  }
  if mantissa_digits == 0 {
    return false
  }
  if i < n && (s[i] == 'e' || s[i] == 'E') {
    i = i + 1
    if i < n && (s[i] == '+' || s[i] == '-') {
      i = i + 1
    }
    let mut exp_digits = 0
    while i < n && s[i] >= '0' && s[i] <= '9' {
      i = i + 1
      exp_digits = exp_digits + 1
    }
    if exp_digits == 0 {
      return false
    }
  }
  i == n
}
