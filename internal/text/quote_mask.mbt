// Bit-parallel quote-mask scanning shared by the JSON nesting pre-scans and
// the strict CSV quote validator. A block of `Q_BITS` UTF-16 code units is
// reduced to quote / backslash / structural masks in one word; the prefix
// XOR of the unescaped-quote mask yields every position's in-string state in
// one word operation instead of a per-character branch-predicting state
// machine. `Q_BITS` is 64 on `wasm` / `wasm-gc` / `native` and 32 on `js`
// (no `UInt64` BigInt in bit arithmetic).

///|
/// The escaped mask of a block: bit `j` is 1 when code unit `j` is escaped
/// by an odd-length run of backslashes ending at `j - 1`. `prev_escaped`
/// carries the previous block's trailing backslash escaping this block's
/// first unit. Every run of backslashes alternates escaped / unescaped
/// units, so each run contributes the alternating positions from just after
/// its first backslash.
fn qword_escaped_mask(
  backslashes : QWord,
  m : Int32,
  prev_escaped : Bool,
) -> QWord {
  let cap = if m < Q_BITS { m } else { Q_BITS }
  let mut e : QWord = Q_ZERO
  let mut runs = backslashes & qword_low_mask(cap)
  if prev_escaped {
    // The previous block ended on an unescaped backslash, which escapes
    // this block's first unit; if that unit is itself a backslash it is
    // escaped and so does not start an escape chain of its own.
    e = Q_ONE
    runs = runs & Q_ONE.lnot()
  }
  while runs != Q_ZERO {
    let s = runs.ctz()
    let shifted = runs >> s
    let len = shifted.lnot().ctz()
    let last_off = len - 1 + (len & 1)
    let last_abs = s + last_off
    let end = if last_abs < cap { last_abs } else { cap - 1 }
    let start = s + 1
    if start <= end {
      let interval = qword_low_mask(end - start + 1) << start
      let alt = if (s & 1) == 0 { Q_ODD_BITS } else { Q_EVEN_BITS }
      e = e | (interval & alt)
    }
    let run_mask = if len >= Q_BITS { Q_ALL } else { qword_low_mask(len) << s }
    runs = runs & run_mask.lnot()
  }
  e & qword_low_mask(cap)
}

///|
/// One block's in-string mask and carried escape / string state:
/// `inside` bit `j` is 1 when code unit `j` lies inside a string literal
/// (counting from before the unit, so an opening quote is outside and
/// content after it is inside); `next_in_string` is the state after the
/// block and `next_escaped` says whether the next block's first unit is
/// escaped by a trailing unescaped backslash.
fn quote_state_masks(
  quotes : QWord,
  backslashes : QWord,
  m : Int32,
  prev_in_string : Bool,
  prev_escaped : Bool,
) -> (QWord, Bool, Bool) {
  let e = qword_escaped_mask(backslashes, m, prev_escaped)
  let unescaped_quotes = quotes & e.lnot()
  // Prefix XOR of the unescaped quote bits: bit i is the parity of quotes
  // through i, i.e. the in-string state after code unit i. The state before
  // code unit 0 carries through every position of the block, so flip all
  // bits when the block starts inside a string.
  let p = qword_prefix_xor(unescaped_quotes)
  let low = qword_low_mask(m)
  let prev_mask = if prev_in_string { low } else { Q_ZERO }
  let inside = ((p << 1) ^ prev_mask) & low
  let next_in_string = prev_in_string != (((p >> (m - 1)) & Q_ONE) != Q_ZERO)
  let last = m - 1
  let next_escaped = ((backslashes >> last) & Q_ONE) != Q_ZERO &&
    ((e >> last) & Q_ONE) == Q_ZERO
  (inside, next_in_string, next_escaped)
}

///|
/// The scalar reference for `json_nesting_violation`: the same scan as a
/// per-code-unit state machine. The bit-parallel path runs it whenever a
/// backslash appears outside a string (malformed JSON), where treating
/// escapes globally could diverge from the string-only escape rule.
fn json_nesting_violation_scalar(
  text : StringView,
  cap : Int32,
) -> (Int32, Int32)? {
  let n = text.length()
  let mut depth = 0
  let mut in_string = false
  let mut line = 1
  let mut line_start = 0
  let mut i = 0
  while i < n {
    let u = text.unsafe_get(i)
    if in_string {
      if u == 0x5C {
        i = i + 2
        continue
      }
      if u == 0x22 {
        in_string = false
      }
    } else if u == 0x22 {
      in_string = true
    } else if u == 0x5B || u == 0x7B {
      depth = depth + 1
      if depth > cap {
        return Some((line, i - line_start + 1))
      }
    } else if u == 0x5D || u == 0x7D {
      depth = depth - 1
    } else if u == 0x0A {
      line = line + 1
      line_start = i + 1
    }
    i = i + 1
  }
  None
}

///|
/// String-aware bracket-depth pre-scan: `Some((line, column))` of the first
/// bracket outside a string literal that pushes the nesting past `cap`,
/// `None` when the payload stays under. Line and column are 1-based and
/// count UTF-16 code units. Blocks of quote / backslash masks are turned
/// into in-string masks with one prefix XOR per word; brackets and newlines
/// are visited only outside strings.
pub fn json_nesting_violation(
  text : StringView,
  cap : Int32,
) -> (Int32, Int32)? {
  let units = text.code_units()
  let n = units.length()
  let mut base = 0
  let mut depth = 0
  let mut in_string = false
  let mut prev_escaped = false
  let mut line = 1
  let mut line_start = 0
  while base < n {
    let m = if n - base < Q_BITS { n - base } else { Q_BITS }
    let mut quotes = Q_ZERO
    let mut backslashes = Q_ZERO
    let mut opens = Q_ZERO
    let mut closes = Q_ZERO
    let mut newlines = Q_ZERO
    let mut bit = Q_ONE
    for j in 0..<m {
      let u = units.unsafe_get(base + j).to_int()
      if u == 0x22 {
        quotes = quotes | bit
      } else if u == 0x5C {
        backslashes = backslashes | bit
      } else if u == 0x7B || u == 0x5B {
        opens = opens | bit
      } else if u == 0x7D || u == 0x5D {
        closes = closes | bit
      } else if u == 0x0A {
        newlines = newlines | bit
      }
      bit = bit << 1
    }
    let (inside, next_in_string, next_escaped) = quote_state_masks(
      quotes, backslashes, m, in_string, prev_escaped,
    )
    let outside = inside.lnot()
    if (backslashes & outside) != Q_ZERO {
      return json_nesting_violation_scalar(text, cap)
    }
    let mut events = (opens | closes | newlines) & outside
    while events != Q_ZERO {
      let p = events.ctz()
      let ev_bit = Q_ONE << p
      events = events & ev_bit.lnot()
      if (newlines & ev_bit) != Q_ZERO {
        line = line + 1
        line_start = base + p + 1
      } else if (opens & ev_bit) != Q_ZERO {
        depth = depth + 1
        if depth > cap {
          return Some((line, base + p - line_start + 1))
        }
      } else {
        depth = depth - 1
      }
    }
    in_string = next_in_string
    prev_escaped = next_escaped
    base = base + m
  }
  None
}
