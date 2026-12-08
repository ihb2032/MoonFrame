///|
/// The string-namespace kernel: apply a `StrOp` to each cell of a String
/// operand — case, `strip_chars` (default or custom charset), `len_chars` /
/// `len_bytes`, `reverse`, `pad`, `zfill`, `slice`, `split_get`, the literal
/// `contains` /
/// `starts_with` / `ends_with` predicates and `replace` / `replace_all`, and the
/// POSIX-regex `contains_regex` / `replace_regex` / `replace_all_regex` /
/// `extract` / `count_matches`. A non-String operand raises `TypeMismatch`, null
/// cells stay null. Literal / positional ops are per-value total; the regex ops
/// compile their pattern once (an invalid pattern raises `InvalidOperation`).

///|
/// Elementwise string-namespace kernel: apply `op` to each cell of a String
/// operand. The operand must be `String` — any other dtype is a
/// `TypeMismatch`, decided once for the whole column (scope-independent, so
/// the optimizer treats a `Str` node as row-stable). A null cell maps to a
/// null result; a present cell maps through the underlying total `String`
/// method, so no *value* can raise. The output dtype follows the op: the
/// predicates (`Contains` / `StartsWith` / `EndsWith` / `ContainsRegex`) give a
/// Bool column; `LenChars` / `LenBytes` / `CountMatches` an Int (an all-valid
/// result converges onto the `Numeric` fast path like every computed numeric);
/// and everything else — the case, strip, replace, pad, `ZFill`, `Reverse`,
/// `Slice`, `SplitGet` and `Extract` forms — a String column. The `*Regex`
/// ops compile their POSIX pattern **once** (hoisted out of the per-cell map),
/// so an invalid pattern raises `InvalidOperation` once per evaluation; pad
/// widths past the per-cell width cap and string outputs past the `2^31 - 1`
/// payload bound likewise raise `InvalidOperation`, while literal matching
/// stays per-value total.
pub fn eval_str(
  op : @ir.StrOp,
  operand : Series,
) -> Series raise @types.DataError {
  // The pad verbs' width is the one parameter here that names an output
  // size rather than an input position: a hostile width asks
  // `String::make` for gigabytes per cell, an allocation with no correct
  // answer to return instead. The envelope check lives with the branch
  // it guards (the ewm family's own placement); the bound sits far past
  // any readable cell (16M characters) and far inside what one string
  // can allocate on any supported target.
  match op {
    @ir.StrOp::PadStart(width, _)
    | @ir.StrOp::PadEnd(width, _)
    | @ir.StrOp::ZFill(width) =>
      if width > 0x0100_0000 {
        raise @types.DataError::InvalidOperation(
          "string pad width must be at most 16777216 characters, got \{width}",
        )
      }
    _ => ()
  }
  // Decoded once up front: the string ops read materialised Strings (the
  // regex engine and the String methods speak UTF-16), one decode per cell.
  let data = match operand.storage().data() {
    @column.ColumnData::List(_) | @column.ColumnData::Struct(_) =>
      raise @types.DataError::TypeMismatch(
        @types.TypeMismatchDetail::Message(
          "string operation requires a String operand, got \{operand.dtype()}",
        ),
      )
    @column.ColumnData::Utf8(a) => a.to_strings()
    @column.ColumnData::I64(_)
    | @column.ColumnData::F64(_)
    | @column.ColumnData::Bool(_)
    | @column.ColumnData::Dec(_) =>
      raise @types.DataError::TypeMismatch(
        @types.TypeMismatchDetail::Message(
          "string operation requires a String operand, got \{operand.dtype()}",
        ),
      )
  }
  let valid = operand.validity_bools()
  let name = operand.name()
  let n = data.length()
  let out = match op {
    @ir.StrOp::ToUppercase =>
      Series::from_string_options(
        name,
        map_present(n, valid, i => @text.map_case(data[i], upper=true)),
      )
    @ir.StrOp::ToLowercase =>
      Series::from_string_options(
        name,
        map_present(n, valid, i => @text.map_case(data[i], upper=false)),
      )
    @ir.StrOp::StripChars =>
      Series::from_string_options(
        name,
        map_present(n, valid, i => {
          data[i].trim(chars=@text.unicode_white_space()).to_owned()
        }),
      )
    @ir.StrOp::LenChars =>
      Series::from_int_options(
        name,
        map_present(n, valid, i => @text.char_count_wtf8(data[i]).to_int64()),
      )
    @ir.StrOp::Contains(pattern) =>
      Series::from_bool_options(
        name,
        map_present(n, valid, i => data[i].contains(pattern)),
      )
    @ir.StrOp::StartsWith(prefix) =>
      Series::from_bool_options(
        name,
        map_present(n, valid, i => data[i].has_prefix(prefix)),
      )
    @ir.StrOp::EndsWith(suffix) =>
      Series::from_bool_options(
        name,
        map_present(n, valid, i => data[i].has_suffix(suffix)),
      )
    @ir.StrOp::Replace(pattern, value) =>
      Series::from_string_options(
        name,
        map_present(n, valid, i => data[i].replace(old=pattern, new=value)),
      )
    @ir.StrOp::ReplaceAll(pattern, value) =>
      Series::from_string_options(
        name,
        map_present(n, valid, i => data[i].replace_all(old=pattern, new=value)),
      )
    @ir.StrOp::Reverse =>
      Series::from_string_options(
        name,
        map_present(n, valid, i => data[i].rev()),
      )
    @ir.StrOp::PadStart(width, fill) =>
      Series::from_string_options(
        name,
        map_present(n, valid, i => pad_start_chars(data[i], width, fill)),
      )
    @ir.StrOp::PadEnd(width, fill) =>
      Series::from_string_options(
        name,
        // The right-pad mirror of `pad_start_chars`: append the fill until
        // `width` **characters** (codepoint-based, consistent with
        // `str_len_chars`).
        map_present(n, valid, i => {
          let s = data[i]
          let len = @text.char_count_wtf8(s)
          if len >= width {
            s
          } else {
            "\{s}\{String::make(width - len, fill)}"
          }
        }),
      )
    // The `*Regex` ops compile the pattern once here — outside `map_present`, so
    // an invalid pattern raises once per evaluation, never per cell — then run
    // it over each present cell (`String` cells auto-coerce to `StringView`).
    @ir.StrOp::ContainsRegex(pattern) => {
      let re = compile_regex(pattern)
      Series::from_bool_options(
        name,
        map_present(n, valid, i => re.execute(data[i]) is Some(_)),
      )
    }
    @ir.StrOp::ReplaceRegex(pattern, value) => {
      let re = compile_regex(pattern)
      Series::from_string_options(
        name,
        map_present(n, valid, i => {
          re.replace_by(data[i], _ => value, limit=1).to_owned()
        }),
      )
    }
    @ir.StrOp::ReplaceAllRegex(pattern, value) => {
      let re = compile_regex(pattern)
      Series::from_string_options(
        name,
        map_present(n, valid, i => re.replace_by(data[i], _ => value).to_owned()),
      )
    }
    // `Extract` nulls a present cell that does not match (or whose group is
    // absent), so it builds `Array[String?]` directly rather than through
    // `map_present`, whose `f` cannot itself produce a null.
    @ir.StrOp::Extract(pattern, group) => {
      let re = compile_regex(pattern)
      Series::from_string_options(
        name,
        Array::makei(n, i => {
          if valid[i] {
            extract_match(re, data[i], group)
          } else {
            None
          }
        }),
      )
    }
    @ir.StrOp::CountMatches(pattern) => {
      let re = compile_regex(pattern)
      Series::from_int_options(
        name,
        map_present(n, valid, i => re.find(data[i]).count().to_int64()),
      )
    }
    @ir.StrOp::Slice(offset, length) =>
      Series::from_string_options(
        name,
        map_present(n, valid, i => slice_chars(data[i], offset, length)),
      )
    @ir.StrOp::LenBytes =>
      Series::from_int_options(
        name,
        map_present(n, valid, i => utf8_len_wtf8(data[i])),
      )
    @ir.StrOp::StripCharsCustom(chars) =>
      Series::from_string_options(
        name,
        map_present(n, valid, i => data[i].trim(chars~).to_owned()),
      )
    // `SplitGet` nulls a present cell that has no `index`-th field, so it builds
    // `Array[String?]` directly rather than through `map_present`.
    @ir.StrOp::SplitGet(sep, index) =>
      Series::from_string_options(
        name,
        Array::makei(n, i => {
          // The `index`-th field of the split, `None` for a negative `index`
          // or one past the last field (`str_split_get`).
          if valid[i] {
            if index < 0 {
              None
            } else {
              data[i].split(sep).nth(index).map(v => v.to_owned())
            }
          } else {
            None
          }
        }),
      )
    @ir.StrOp::ZFill(width) =>
      Series::from_string_options(
        name,
        map_present(n, valid, i => zfill_chars(data[i], width)),
      )
  }
  out.try_column_to_numeric()
}

///|
/// Substring of `s` by **character** position (`str_slice`). `offset` is
/// 0-based; a negative `offset` counts from the end. `length` is a character
/// count (`None` = to the end, `<= 0` = empty). Both are clamped to `s`, so it
/// is total. Character-based — `char_count_wtf8` / `iter` walk codepoints, so
/// a surrogate pair is never split and unpaired surrogates do not abort.
fn slice_chars(s : String, offset : Int32, length : Int32?) -> String {
  let len = @text.char_count_wtf8(s)
  let start = if offset < 0 {
    let from_end = len + offset
    if from_end < 0 {
      0
    } else {
      from_end
    }
  } else if offset > len {
    len
  } else {
    offset
  }
  let count = match length {
    None => len - start
    Some(n) =>
      if n <= 0 {
        0
      } else if start + n > len {
        len - start
      } else {
        n
      }
  }
  String::from_iter(s.iter().drop(start).take(count))
}

///|
/// Extract the `group`-th capture (`0` = the whole match) of the first match of
/// `re` in `cell`, as a `String?`: `None` when the cell does not match or the
/// chosen group did not participate. Behind `Extract`; `re` is compiled once by
/// the caller.
fn extract_match(re : @string.Regex, cell : String, group : Int32) -> String? {
  match re.execute(cell) {
    None => None
    Some(m) =>
      if group == 0 {
        Some(m.content().to_owned())
      } else {
        m.group(group).map(v => v.to_owned())
      }
  }
}

///|
/// Compile a regex `pattern` once, mapping the core engine's parse error to an
/// `InvalidOperation` — the `*Regex` string ops' one raising path, hoisted out
/// of the per-cell map so it is taken once per evaluation, never per cell.
/// `frame`'s `cols_matching` selector compiles through here too, matching
/// column names rather than cells. The engine's dialect is POSIX, so a PCRE
/// class like `\d` is itself a parse error, surfaced here with the engine's own
/// message. The `DataError` translation is also why this compiles here and
/// not in `internal/text` beside the other string machinery: text sits below
/// `types` — `types` imports it for its rendering — so a raising helper there
/// would cycle the two packages.
pub fn compile_regex(pattern : String) -> @string.Regex raise @types.DataError {
  @string.Regex::Regex(pattern) catch {
    e =>
      raise @types.DataError::InvalidOperation(
        "invalid regex pattern \"\{pattern}\": \{e}",
      )
  }
}

///|
/// The UTF-8 length of `s` counting an unpaired surrogate half at its
/// 3-byte WTF-8 spelling, so every backend answers the same number for
/// every value: core's encoder aborts on an unpaired half outside JS and
/// replaces it with U+FFFD on JS — a replacement that happens to be 3
/// bytes too, but only by accident. Rides `Int64` so a single giant
/// string cannot wrap the length before the column's payload cap sees it.
fn utf8_len_wtf8(s : String) -> Int64 {
  let units = s.code_units()
  let n = units.length()
  let mut len : Int64 = 0L
  let mut i = 0
  while i < n {
    let cu = units[i]
    if cu.is_leading_surrogate() &&
      i + 1 < n &&
      units[i + 1].is_trailing_surrogate() {
      len += 4L
      i += 2
    } else if cu.is_leading_surrogate() || cu.is_trailing_surrogate() {
      len += 3L
      i += 1
    } else if cu < 0x80 {
      len += 1L
      i += 1
    } else if cu < 0x800 {
      len += 2L
      i += 1
    } else {
      len += 3L
      i += 1
    }
  }
  len
}

///|
/// Left-pad `s` with `fill` until it is `width` **characters** long, else
/// return it unchanged. Codepoint-based (`char_count_wtf8` + `String::make`,
/// both counting characters), so the width is consistent with `str_len_chars` —
/// unlike `String::pad_start`, whose width counts UTF-16 units.
fn pad_start_chars(s : String, width : Int32, fill : Char) -> String {
  let len = @text.char_count_wtf8(s)
  if len >= width {
    s
  } else {
    "\{String::make(width - len, fill)}\{s}"
  }
}

///|
/// Left-pad `s` with `'0'` to `width` **characters**, keeping a leading sign
/// ahead of the zeros. `"-5"` to width 4 is `"-005"`.
/// The width counts characters (sign included) and a cell already that wide is
/// returned unchanged. Delegates the zero-padding to `pad_start_chars`: with a
/// leading sign, the digits after it pad to a one-narrower field (the sign is a
/// single ASCII character, so `s[1:]` drops exactly it).
fn zfill_chars(s : String, width : Int32) -> String {
  // A negative width is the no-op the `len >= width` shortcut already
  // gives every other negative; normalising it here keeps `width - 1`
  // from wrapping at `Int::min_value()` into a huge pad.
  let width = if width < 0 { 0 } else { width }
  if s.has_prefix("-") {
    "-\{pad_start_chars(s[1:].to_owned(), width - 1, '0')}"
  } else if s.has_prefix("+") {
    "+\{pad_start_chars(s[1:].to_owned(), width - 1, '0')}"
  } else {
    pad_start_chars(s, width, '0')
  }
}
