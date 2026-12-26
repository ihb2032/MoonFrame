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
///
/// The operand buffer is read through `StringViewArray` without materialising a
/// column-wide decoded string array: byte-length, ASCII character count and
/// ASCII literal predicates (`contains` / `starts_with` / `ends_with`) read
/// `cell_bytes` views directly (`@memscan` for the substring scan and ASCII
/// probe), `starts_with` also rejects on the view's big-endian prefix before
/// touching payload bytes, while operations that genuinely need Unicode
/// values decode only the valid cells they visit.

///|
/// A pattern's UTF-8 bytes when every byte is ASCII, or `None` for a
/// non-ASCII pattern (which falls back to decoded cell matching). An ASCII
/// pattern cannot occur inside a multi-byte UTF-8 sequence, so byte matching
/// over stored cells is exact.
fn ascii_pattern_bytes(pattern : String) -> Bytes? {
  let bytes = @utf8.encode(pattern)
  if @memscan.is_valid_ascii(bytes.exact_view()) {
    Some(bytes)
  } else {
    None
  }
}

///|
/// Whether `cell` begins with `prefix` (byte equality).
fn bytes_starts_with(cell : BytesView, prefix : BytesView) -> Bool {
  if prefix.length() > cell.length() {
    return false
  }
  for i in 0..<prefix.length() {
    if cell[i] != prefix[i] {
      return false
    }
  }
  true
}

///|
/// The first four bytes of `bytes` as a big-endian `UInt32` (caller passes a
/// view of at least four bytes) — the same prefix the string-view buffer
/// stores in each cell slot, so a pattern's prefix rejects unequal cells
/// without touching their payload bytes.
fn bytes_prefix4(bytes : BytesView) -> UInt32 {
  (bytes.at(0).to_uint() << 24) |
  (bytes.at(1).to_uint() << 16) |
  (bytes.at(2).to_uint() << 8) |
  bytes.at(3).to_uint()
}

///|
/// Whether `cell` ends with `suffix` (byte equality).
fn bytes_ends_with(cell : BytesView, suffix : BytesView) -> Bool {
  let n = cell.length()
  let m = suffix.length()
  if m > n {
    return false
  }
  let start = n - m
  for i in 0..<m {
    if cell[start + i] != suffix[i] {
      return false
    }
  }
  true
}

///|
/// Build a nullable `Bool` String-kernel result: `f(i)` runs only on present
/// cells, null cells stay `None`, and the column is built through the public
/// nullable constructor.
fn bool_column(
  name : String,
  operand : Series,
  n : Int32,
  f : (Int32) -> Bool,
) -> Series {
  let valid = operand.storage().validity()
  let cells : Array[Bool?] = Array::make(n, None)
  for i in 0..<n {
    if valid.is_valid_total(i) {
      cells.unsafe_set(i, Some(f(i)))
    }
  }
  Series::from_bool_options(name, cells)
}

///|
/// Build a nullable `Int` String-kernel result: `f(i)` runs only on present
/// cells, null cells stay `None`, and the column converges onto the
/// `Numeric` fast path when all cells are valid.
fn int_column(
  name : String,
  operand : Series,
  n : Int32,
  f : (Int32) -> Int64,
) -> Series {
  let valid = operand.storage().validity()
  let cells : Array[Int64?] = Array::make(n, None)
  for i in 0..<n {
    if valid.is_valid_total(i) {
      cells.unsafe_set(i, Some(f(i)))
    }
  }
  Series::from_int_options(name, cells)
}

///|
/// Elementwise string-namespace kernel: apply `op` to each cell of a String
/// operand. The operand must be `String` — any other dtype is a
/// `TypeMismatch`, decided once for the whole column (scope-independent, so
/// the optimizer treats a `Str` node as row-stable). A null cell maps to a
/// null result; a present cell maps through the underlying total `String`
/// operation, so no *value* can raise. The output dtype follows the op: the
/// predicates (`Contains` / `StartsWith` / `EndsWith` / `ContainsRegex`) give a
/// Bool column; `LenChars` / `LenBytes` / `CountMatches` an Int (an all-valid
/// result converges onto the `Numeric` fast path like every computed numeric);
/// and everything else — the case, strip, replace, pad, `ZFill`, `Reverse`,
/// `Slice`, `SplitGet` and `Extract` forms — a String column. The `*Regex`
/// ops compile their POSIX pattern **once** (hoisted out of the per-cell loop),
/// so an invalid pattern raises `InvalidOperation` once per evaluation; pad
/// widths past the per-cell width cap and string outputs past the `2^31 - 1`
/// payload bound likewise raise `InvalidOperation`, while literal matching
/// stays per-value total.
pub fn eval_str(
  op : @ir.StrOp,
  operand : Series,
) -> Series raise @types.DataError {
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
  if operand.storage() is @column.ColumnStorage::Dictionary(d) {
    return eval_str_dictionary(op, operand, d)
  }
  let utf8 = match operand.storage().data() {
    @column.ColumnData::List(_) | @column.ColumnData::Struct(_) =>
      raise @types.DataError::TypeMismatch(
        @types.TypeMismatchDetail::Message(
          "string operation requires a String operand, got \{operand.dtype()}",
        ),
      )
    @column.ColumnData::Utf8(a) => a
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
  let valid = operand.storage().validity()
  let name = operand.name()
  let n = utf8.len()
  let out = match op {
    @ir.StrOp::ToUppercase => {
      let cells : Array[String?] = Array::make(n, None)
      for i in 0..<n {
        if valid.is_valid_total(i) {
          cells.unsafe_set(i, Some(@text.map_case(utf8.get(i), upper=true)))
        }
      }
      Series::from_string_options(name, cells)
    }
    @ir.StrOp::ToLowercase => {
      let cells : Array[String?] = Array::make(n, None)
      for i in 0..<n {
        if valid.is_valid_total(i) {
          cells.unsafe_set(i, Some(@text.map_case(utf8.get(i), upper=false)))
        }
      }
      Series::from_string_options(name, cells)
    }
    @ir.StrOp::StripChars => {
      let cells : Array[String?] = Array::make(n, None)
      for i in 0..<n {
        if valid.is_valid_total(i) {
          cells.unsafe_set(
            i,
            Some(utf8.get(i).trim(chars=@text.unicode_white_space()).to_owned()),
          )
        }
      }
      Series::from_string_options(name, cells)
    }
    @ir.StrOp::LenChars =>
      int_column(name, operand, n, i => {
        let count = if utf8.is_ascii_range(i) {
          utf8.cell_bytes(i).length()
        } else {
          @text.char_count_wtf8(utf8.get(i))
        }
        count.to_int64()
      })
    @ir.StrOp::Contains(pattern) =>
      match ascii_pattern_bytes(pattern) {
        Some(needle) =>
          bool_column(name, operand, n, i => {
            @memscan.find_bytes(utf8.cell_bytes(i), needle.exact_view())
            is Some(_)
          })
        None =>
          bool_column(name, operand, n, i => utf8.get(i).contains(pattern))
      }
    @ir.StrOp::StartsWith(prefix) =>
      match ascii_pattern_bytes(prefix) {
        Some(needle) =>
          if needle.length() >= 4 {
            let want = bytes_prefix4(needle.exact_view())
            let needle_view = needle.exact_view()
            bool_column(name, operand, n, i => {
              if utf8.prefix_be(i) != want {
                false
              } else {
                bytes_starts_with(utf8.cell_bytes(i), needle_view)
              }
            })
          } else {
            let needle_view = needle.exact_view()
            bool_column(name, operand, n, i => {
              bytes_starts_with(utf8.cell_bytes(i), needle_view)
            })
          }
        None =>
          bool_column(name, operand, n, i => utf8.get(i).has_prefix(prefix))
      }
    @ir.StrOp::EndsWith(suffix) =>
      match ascii_pattern_bytes(suffix) {
        Some(needle) =>
          bool_column(name, operand, n, i => {
            bytes_ends_with(utf8.cell_bytes(i), needle.exact_view())
          })
        None =>
          bool_column(name, operand, n, i => utf8.get(i).has_suffix(suffix))
      }
    @ir.StrOp::Replace(pattern, value) => {
      let cells : Array[String?] = Array::make(n, None)
      for i in 0..<n {
        if valid.is_valid_total(i) {
          cells.unsafe_set(i, Some(utf8.get(i).replace(old=pattern, new=value)))
        }
      }
      Series::from_string_options(name, cells)
    }
    @ir.StrOp::ReplaceAll(pattern, value) => {
      let cells : Array[String?] = Array::make(n, None)
      for i in 0..<n {
        if valid.is_valid_total(i) {
          cells.unsafe_set(
            i,
            Some(utf8.get(i).replace_all(old=pattern, new=value)),
          )
        }
      }
      Series::from_string_options(name, cells)
    }
    @ir.StrOp::Reverse => {
      let cells : Array[String?] = Array::make(n, None)
      for i in 0..<n {
        if valid.is_valid_total(i) {
          cells.unsafe_set(i, Some(utf8.get(i).rev()))
        }
      }
      Series::from_string_options(name, cells)
    }
    @ir.StrOp::PadStart(width, fill) => {
      let cells : Array[String?] = Array::make(n, None)
      for i in 0..<n {
        if valid.is_valid_total(i) {
          cells.unsafe_set(i, Some(pad_start_chars(utf8.get(i), width, fill)))
        }
      }
      Series::from_string_options(name, cells)
    }
    @ir.StrOp::PadEnd(width, fill) => {
      let cells : Array[String?] = Array::make(n, None)
      for i in 0..<n {
        if valid.is_valid_total(i) {
          let s = utf8.get(i)
          let len = @text.char_count_wtf8(s)
          cells.unsafe_set(
            i,
            Some(
              if len >= width {
                s
              } else {
                "\{s}\{String::make(width - len, fill)}"
              },
            ),
          )
        }
      }
      Series::from_string_options(name, cells)
    }
    @ir.StrOp::ContainsRegex(pattern) => {
      let re = compile_regex(pattern)
      bool_column(name, operand, n, i => re.execute(utf8.get(i)) is Some(_))
    }
    @ir.StrOp::ReplaceRegex(pattern, value) => {
      let re = compile_regex(pattern)
      let cells : Array[String?] = Array::make(n, None)
      for i in 0..<n {
        if valid.is_valid_total(i) {
          cells.unsafe_set(
            i,
            Some(re.replace_by(utf8.get(i), _ => value, limit=1).to_owned()),
          )
        }
      }
      Series::from_string_options(name, cells)
    }
    @ir.StrOp::ReplaceAllRegex(pattern, value) => {
      let re = compile_regex(pattern)
      let cells : Array[String?] = Array::make(n, None)
      for i in 0..<n {
        if valid.is_valid_total(i) {
          cells.unsafe_set(
            i,
            Some(re.replace_by(utf8.get(i), _ => value).to_owned()),
          )
        }
      }
      Series::from_string_options(name, cells)
    }
    @ir.StrOp::Extract(pattern, group) => {
      let re = compile_regex(pattern)
      let cells : Array[String?] = Array::make(n, None)
      for i in 0..<n {
        if valid.is_valid_total(i) {
          cells.unsafe_set(i, extract_match(re, utf8.get(i), group))
        }
      }
      Series::from_string_options(name, cells)
    }
    @ir.StrOp::CountMatches(pattern) => {
      let re = compile_regex(pattern)
      int_column(name, operand, n, i => re.find(utf8.get(i)).count().to_int64())
    }
    @ir.StrOp::Slice(offset, length) => {
      let cells : Array[String?] = Array::make(n, None)
      for i in 0..<n {
        if valid.is_valid_total(i) {
          cells.unsafe_set(i, Some(slice_chars(utf8.get(i), offset, length)))
        }
      }
      Series::from_string_options(name, cells)
    }
    @ir.StrOp::LenBytes =>
      int_column(name, operand, n, i => utf8.cell_bytes(i).length().to_int64())
    @ir.StrOp::StripCharsCustom(chars) => {
      let cells : Array[String?] = Array::make(n, None)
      for i in 0..<n {
        if valid.is_valid_total(i) {
          cells.unsafe_set(i, Some(utf8.get(i).trim(chars~).to_owned()))
        }
      }
      Series::from_string_options(name, cells)
    }
    @ir.StrOp::SplitGet(sep, index) => {
      let cells : Array[String?] = Array::make(n, None)
      for i in 0..<n {
        if valid.is_valid_total(i) && index >= 0 {
          cells.unsafe_set(
            i,
            utf8.get(i).split(sep).nth(index).map(v => v.to_owned()),
          )
        }
      }
      Series::from_string_options(name, cells)
    }
    @ir.StrOp::ZFill(width) => {
      let cells : Array[String?] = Array::make(n, None)
      for i in 0..<n {
        if valid.is_valid_total(i) {
          cells.unsafe_set(i, Some(zfill_chars(utf8.get(i), width)))
        }
      }
      Series::from_string_options(name, cells)
    }
  }
  out.try_column_to_numeric()
}

///|
#coverage.skip
/// Dictionary-domain string kernel pushdown: evaluate the op once over the
/// small value set and map row codes to the verdicts (Bool / Int outputs) or
/// to a new Dictionary column over the transformed value set (String
/// outputs), so a low-cardinality dictionary string column never expands its
/// payload per row. A dictionary of a non-String dtype raises the same
/// `TypeMismatch` as the dense arm; a temporary-series construction that
/// fails returns the dense evaluation's own error path (unreachable for flat
/// value sets).
fn eval_str_dictionary(
  op : @ir.StrOp,
  operand : Series,
  d : @column.DictionaryColumn,
) -> Series raise @types.DataError {
  if !(operand.dtype() is @types.DataType::String) {
    raise @types.DataError::TypeMismatch(
      @types.TypeMismatchDetail::Message(
        "string operation requires a String operand, got \{operand.dtype()}",
      ),
    )
  }
  let k = d.dictionary_len()
  let data = d.dictionary_data()
  let vals = Array::make(k, @types.Scalar::String(""))
  for i in 0..<k {
    vals.unsafe_set(i, @column.scalar_of(@types.DataType::String, data, i))
  }
  let vals_series = Series::from_scalars(
    operand.name(),
    vals,
    dtype=@types.DataType::String,
  )
  let small = eval_str(op, vals_series)
  let valid = operand.storage().validity()
  let codes = d.codes()
  let n = operand.len()
  if small.dtype() is @types.DataType::Bool {
    let builder = @column.ColumnBuilder::new_bool(n)
    for i in 0..<n {
      if @buffer.Bitmap::is_valid_total(valid, i) {
        let verdict = if small.get(codes[i]) is @types.Scalar::Bool(b) {
          b
        } else {
          false
        }
        @column.ColumnBuilder::push_bool(builder, verdict, true)
      } else {
        @column.ColumnBuilder::push_bool(builder, false, false)
      }
    }
    Series::from_builder(operand.name(), builder)
  } else if small.dtype() is @types.DataType::Int {
    let builder = @column.ColumnBuilder::new_i64(@types.DataType::Int, n)
    for i in 0..<n {
      if @buffer.Bitmap::is_valid_total(valid, i) {
        let value = if small.get(codes[i]) is @types.Scalar::Int(v) {
          v
        } else {
          0L
        }
        @column.ColumnBuilder::push_i64(builder, value, true)
      } else {
        @column.ColumnBuilder::push_i64(builder, 0L, false)
      }
    }
    Series::from_builder(operand.name(), builder).try_column_to_numeric()
  } else {
    let out_cells = Array::make(k, @types.Scalar::String(""))
    for i in 0..<k {
      out_cells.unsafe_set(
        i,
        @types.Scalar::String(
          if small.get(i) is @types.Scalar::String(s) {
            s
          } else {
            ""
          },
        ),
      )
    }
    let out_dict = @column.BuiltinColumn::from_scalars(
      @types.DataType::String,
      out_cells,
      name=operand.name(),
    )
    let builder = @column.DictionaryBuilder::new(out_dict, n)
    for i in 0..<n {
      if @buffer.Bitmap::is_valid_total(valid, i) {
        let code = codes[i]
        let present = small.get(code) is @types.Scalar::String(_)
        if present {
          builder.push(code, true)
        } else {
          builder.push(0, false)
        }
      } else {
        builder.push(0, false)
      }
    }
    Series::from_dictionary(operand.name(), builder.finish())
  }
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
