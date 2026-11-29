// The table format: a group whose attributes name a frame and its
// columns, and its compound dataset, whose members hold the frame's blocks
// — each a row of one-dtype cells, or one data column held as a scalar
// member — read into columns.

///|
/// The unit a datetime or a timedelta block's ticks are counted in.
priv enum Tick {
  Secs
  Millis
  Micros
  Nanos
}

///|
/// What one block's cells hold: an integer, a floating-point number, a
/// boolean, text with the sentinel a missing value is stored as, an
/// instant, or a span — each with the bytes its cells are spelled in.
priv enum Kind {
  Whole(Int32, Bool, Bool)
  Number(Int32, Bool)
  Flag
  Words(Int32, Bool, String?)
  Instant(Tick, Bool)
  Span(Tick, Bool)
}

///|
/// Read the table whose group is `group`, filed under `key`: the frame's
/// attributes off the group, its blocks off the compound dataset the
/// group's `table` link names, and the columns — the frame's own, in its
/// own order — off the dataset's data. The frame's index columns are not
/// read: the library's rows are positional.
///
/// Raises `Unsupported`, naming the column, for a kind of column this
/// reader does not carry — a categorical, a period count, a complex
/// number, a datetime with a time zone — and for an encoding other than
/// UTF-8, a transposed table, a column label that is neither text nor an
/// integer, and a block or a chunk this reader does not read. Raises
/// `ParseError`, naming the byte, for attributes that contradict the
/// dataset, and `InvalidOperation`, naming the column, for a cell a
/// library dtype cannot hold.
fn read_table(
  file : File,
  group : Object,
  key : String,
) -> (Array[(String, @series.Series)], Int32) raise @types.DataError {
  let place = "the group \"\{key}\""
  let encoding = group.header
    .require(file, "encoding", place)
    .string(file, "the attribute \"encoding\" of \{place}")
  if !is_utf8(encoding) {
    raise nope(
      "the encoding \"\{encoding}\" named by \{place}, which this reader does not decode",
    )
  }
  let labels = labels_of(file, group.header, place)
  let table_at = match find_link(file, group, "table") {
    Some(Target::Object(found)) => found
    Some(Target::Soft(value)) =>
      match resolve(file, group, value) {
        Some(found) => found
        None =>
          raise bad(
            "\{place}: its \"table\" link names a path the file does not hold",
          )
      }
    None => raise bad("\{place} holds no \"table\" dataset")
  }
  let table = object(file, table_at)
  match table.shape {
    Dataset => ()
    OldGroup(_, _) | NewGroup | Other =>
      raise bad("byte \{table_at}: the \"table\" of \{place} is not a dataset")
  }
  let set = dataset(file, table)
  let data_place = "the dataset \"\{key}/table\""
  if set.space.dims.length() != 1 {
    raise bad(
      "\{data_place}: a table dataset of rank \{set.space.dims.length()}",
    )
  }
  let rows64 = set.space.dims[0]
  if rows64 > 2147483647L {
    raise bad("\{data_place}: \{rows64} rows, past a frame's own height")
  }
  let rows = rows64.to_int()
  let (stride, members) = match set.dtype {
    Compound(size, found) => (size, found)
    _ =>
      raise bad(
        "\{data_place}: a table dataset whose datatype is not a compound",
      )
  }
  let data = set.bytes(file)
  let values_cols = match
    pick_of(file, group.header, "values_cols", place).list() {
    Some(items) => items
    None => raise bad("\{place}: the attribute \"values_cols\" is not a list")
  }
  let marker = match group.header.attribute(file, "data_col_nan_rep") {
    Some(attr) =>
      attr.flag(file, "the attribute \"data_col_nan_rep\" of \{place}")
    None => false
  }
  // Each label's column, in its place; a label no block names keeps none.
  let columns : Array[@series.Series?] = Array::make(labels.length(), None)
  for item in values_cols {
    let member_name = match item.text() {
      Some(found) => found
      None =>
        raise bad(
          "\{place}: the attribute \"values_cols\" names a block that is not a string",
        )
    }
    let part = match find_member(members, member_name) {
      Some(found) => found
      None =>
        raise bad(
          "\{data_place}: the block \"\{member_name}\" names no member of the table dataset",
        )
    }
    let names = names_of(
      pick_of(file, table.header, "\{member_name}_kind", data_place),
      "\{data_place}: the attribute \"\{member_name}_kind\" is not a list of column names",
    )
    if names.is_empty() {
      raise bad(
        "\{data_place}: the attribute \"\{member_name}_kind\" names no column",
      )
    }
    let named = naming(names)
    let spell = table.header
      .require(file, "\{member_name}_dtype", data_place)
      .string(file, "the attribute \"\{member_name}_dtype\" of \{data_place}")
    // The block's metadata kind is a text attribute: `category` for a
    // categorical column, `str` for a text one, and — for none at all —
    // the pickled None.
    match table.header.attribute(file, "\{member_name}_meta") {
      Some(attr) => {
        let what = "the attribute \"\{member_name}_meta\" of \{data_place}"
        if !spells(attr.raw(file, what), "N.") {
          let meta = attr.string(file, what)
          if meta == "category" {
            raise nope(categorical(named))
          }
          if meta != "str" && meta != "string" {
            raise nope(
              "\{named} is stored with the metadata kind \"\{meta}\", which this reader does not carry",
            )
          }
        }
      }
      None => ()
    }
    if spell == "category" {
      raise nope(categorical(named))
    }
    let (count, base) = match part.dtype {
      Array(length, inner) => (length, inner)
      single => (1L, single)
    }
    if count != names.length().to_int64() {
      raise bad(
        "\{data_place}: the member \"\{member_name}\" holds \{count} values a row where its kind attribute names \{names.length()} columns",
      )
    }
    let sentinel = if is_text(spell) {
      sentinel_of(
        file,
        table.header,
        group,
        member_name,
        marker,
        place,
        data_place,
      )
    } else {
      None
    }
    let kind = kind_of(spell, base, file, named, sentinel)
    if kind is Instant(_, _) {
      zones(file, group.header, member_name, names, place)
    }
    let cell_width = base.size(file)
    for j in 0..<names.length() {
      let column = names[j]
      let cells : Array[@types.Scalar] = []
      for row in 0..<rows {
        let at = (row.to_int64() * stride +
        part.offset +
        j.to_int64() * cell_width).to_int()
        cells.push(cell(data, at, kind, file, row + 1, column))
      }
      let series = @series.Series::from_scalars(
        column,
        cells,
        dtype=dtype_of(kind),
      )
      // The first label of the name not yet filled takes the column.
      let mut found = -1
      for k in 0..<labels.length() {
        if found < 0 && columns[k] is None && labels[k] == column {
          found = k
        }
      }
      if found < 0 {
        raise bad(
          "\{place}: the block \"\{member_name}\" names the column \"\{column}\", which the attribute \"non_index_axes\" does not name, or names once too often",
        )
      }
      columns[found] = Some(series)
    }
  }
  let out : Array[(String, @series.Series)] = []
  for k in 0..<labels.length() {
    match columns[k] {
      Some(series) => out.push((labels[k], series))
      None =>
        raise bad("\{place}: the column \"\{labels[k]}\" is named by no block")
    }
  }
  (out, rows)
}

///|
/// The frame's column labels, in its own order, off the attribute
/// `non_index_axes`: its one axis, which must be the column axis, and the
/// labels under it — text as spelled, an integer as its decimal.
fn labels_of(
  file : File,
  header : Header,
  place : String,
) -> Array[String] raise @types.DataError {
  let what = "the attribute \"non_index_axes\" of \{place}"
  let axes = match pick_of(file, header, "non_index_axes", place).list() {
    Some(found) => found
    None => raise bad("\{what} is not a list")
  }
  if axes.length() != 1 {
    raise bad("\{what} names \{axes.length()} axes, not one")
  }
  let pair = match axes[0].tuple() {
    Some(found) => found
    None => raise bad("\{what} does not spell an axis and its column labels")
  }
  if pair.length() != 2 {
    raise bad("\{what} does not spell an axis and its column labels")
  }
  let axis = match pair[0].number() {
    Some(found) => found
    None => raise bad("\{what} does not spell an axis and its column labels")
  }
  if axis != 1L {
    raise nope(
      "\{place}: a table stored transposed, its columns on axis \{axis}, which this reader does not read",
    )
  }
  let names = match pair[1].list() {
    Some(found) => found
    None => raise bad("\{what} does not spell an axis and its column labels")
  }
  let labels : Array[String] = []
  for label in names {
    match label.text() {
      Some(found) => labels.push(found)
      None =>
        match label.number() {
          Some(found) => labels.push(found.to_string())
          None =>
            raise nope(
              "\{what} names a column with a label that is neither text nor an integer, which this reader does not carry",
            )
        }
    }
  }
  labels
}

///|
/// The attribute's pickled value. `what` names the attribute.
fn unpickled(
  file : File,
  attr : Attr,
  what : String,
) -> Pick raise @types.DataError {
  unpickle(attr.raw(file, what), attr.at, what)
}

///|
/// The pickled value of the attribute `name` of the header's object;
/// `what` names the attribute.
fn pick_of(
  file : File,
  header : Header,
  name : String,
  what : String,
) -> Pick raise @types.DataError {
  let named = "the attribute \"\{name}\" of \{what}"
  unpickled(file, header.require(file, name, what), named)
}

///|
/// The column names the pickled value lists, or a refusal when it is not
/// a list of labels — text as spelled, an integer as its decimal, which is
/// how the frame's default labels are stored.
fn names_of(pick : Pick, what : String) -> Array[String] raise @types.DataError {
  let items = match pick.list() {
    Some(found) => found
    None => raise bad(what)
  }
  let names : Array[String] = []
  for item in items {
    match item.text() {
      Some(found) => names.push(found)
      None =>
        match item.number() {
          Some(found) => names.push(found.to_string())
          None => raise bad(what)
        }
    }
  }
  names
}

///|
/// Whether the encoding name spells UTF-8, in any case and with any of
/// its separators.
fn is_utf8(name : String) -> Bool {
  let plain = StringBuilder()
  for unit in name.code_units() {
    let code = unit.to_int()
    if code >= 65 && code <= 90 {
      plain.write_char((code + 32).unsafe_to_char())
    } else if code != 45 && code != 95 {
      plain.write_char(code.unsafe_to_char())
    }
  }
  plain.to_string() == "utf8"
}

///|
/// How the columns are named in a refusal: one column, or several.
fn naming(names : Array[String]) -> String {
  let quoted = names.map(name => "\"\{name}\"")
  if names.length() == 1 {
    "column \{quoted[0]}"
  } else {
    "columns \{quoted.join(", ")}"
  }
}

///|
/// Whether the dtype attribute spells text.
fn is_text(spell : String) -> Bool {
  spell.has_prefix("bytes") || spell.has_prefix("string") || spell == "str"
}

///|
/// The refusal of a categorical column: its codes and categories lie in a
/// metadata table this reader does not carry.
fn categorical(named : String) -> String {
  "\{named} is a categorical column, whose codes and categories this reader does not carry"
}

///|
/// The text a missing value of the block is stored as, when there is
/// one. With the group's `data_col_nan_rep` marker set — a file of the
/// current spelling — it is the block's own `nan_rep` attribute, present
/// only when the block holds a missing value; without the marker it is
/// the group's `nan_rep`, whose default is `nan`.
fn sentinel_of(
  file : File,
  header : Header,
  group : Object,
  block : String,
  marker : Bool,
  place : String,
  data_place : String,
) -> String? raise @types.DataError {
  if marker {
    match header.attribute(file, "\{block}_nan_rep") {
      Some(attr) =>
        Some(
          attr.string(
            file,
            "the attribute \"\{block}_nan_rep\" of \{data_place}",
          ),
        )
      None => None
    }
  } else {
    // Without the marker the group's `nan_rep` is the sentinel: the
    // pickled None, which means `nan`; a text — stored as text, or pickled
    // when it ends as a pickle does; anything else is refused.
    let what = "the attribute \"nan_rep\" of \{place}"
    let attr = group.header.require(file, "nan_rep", place)
    let raw = attr.raw(file, what)
    let pickled = raw.length() > 0 &&
      raw[raw.length() - 1] == b'.' &&
      (
        raw[0] == b'N' ||
        raw[0] == b'V' ||
        raw[0] == b'(' ||
        raw[0] == b'I' ||
        raw[0] == b'L' ||
        raw[0] == b'F' ||
        raw[0] == b']' ||
        raw[0] == b'}' ||
        raw[0] == b')'
      )
    if pickled {
      match unpickled(file, attr, what) {
        PStr(found) => Some(found)
        PNone => Some("nan")
        _ => raise bad("\{what} is neither text nor None")
      }
    } else {
      Some(attr.string(file, what))
    }
  }
}

///|
/// What the block's cells hold, from the dtype its attribute spells, the
/// datatype its member carries, and the sentinel its missing values use.
/// A dtype this reader does not carry is refused by name, and a dtype
/// spelled over a member of another datatype as a contradiction.
fn kind_of(
  spell : String,
  base : DType,
  file : File,
  named : String,
  sentinel : String?,
) -> Kind raise @types.DataError {
  if spell.has_prefix("int") {
    whole(spell, base, named, true)
  } else if spell.has_prefix("uint") {
    whole(spell, base, named, false)
  } else if spell.has_prefix("float") {
    let width = if spell == "float32" {
      4
    } else if spell == "float64" {
      8
    } else {
      0
    }
    if width == 0 {
      raise nope(
        "\{named} has the dtype \"\{spell}\", which this reader does not carry",
      )
    }
    match base {
      Real(found, big) =>
        if found == width {
          Number(found, big)
        } else {
          mismatch(spell, named)
        }
      _ => mismatch(spell, named)
    }
  } else if spell == "bool" {
    match base {
      Flag => Kind::Flag
      Choice(Integer(1, _, _)) => Kind::Flag
      Integer(1, _, _) => Kind::Flag
      _ => mismatch(spell, named)
    }
  } else if is_text(spell) {
    match base {
      Text(width) => Words(width, false, sentinel)
      VlenText => Words(file.off + 8, true, sentinel)
      _ => mismatch(spell, named)
    }
  } else if spell.has_prefix("datetime64") {
    match base {
      Integer(8, true, big) => Instant(unit_of(spell, named), big)
      _ => mismatch(spell, named)
    }
  } else if spell.has_prefix("timedelta64") {
    match base {
      Integer(8, true, big) => Span(unit_of(spell, named), big)
      _ => mismatch(spell, named)
    }
  } else {
    raise nope(
      "\{named} has the dtype \"\{spell}\", which this reader does not carry",
    )
  }
}

///|
/// The integer block the dtype spells: the dtype names the width and the
/// sign, and the member must carry exactly that.
fn whole(
  spell : String,
  base : DType,
  named : String,
  signed : Bool,
) -> Kind raise @types.DataError {
  let width = if spell.has_suffix("64") {
    8
  } else if spell.has_suffix("32") {
    4
  } else if spell.has_suffix("16") {
    2
  } else if spell.has_suffix("8") {
    1
  } else {
    0
  }
  if width == 0 {
    raise nope(
      "\{named} has the dtype \"\{spell}\", which this reader does not carry",
    )
  }
  match base {
    Integer(found, sign, big) =>
      if found == width && sign == signed {
        Whole(found, sign, big)
      } else {
        mismatch(spell, named)
      }
    _ => mismatch(spell, named)
  }
}

///|
/// The refusal of a dtype spelled over a member of another datatype.
fn mismatch(spell : String, named : String) -> Kind raise @types.DataError {
  raise bad(
    "\{named}: the dtype \"\{spell}\" is spelled over a member of another datatype",
  )
}

///|
/// The unit the dtype spells: the text in its brackets; a dtype without
/// brackets is the old spelling, in nanoseconds.
fn unit_of(spell : String, named : String) -> Tick raise @types.DataError {
  let close = spell.length() - 1
  let mut open = close
  while open > 0 && spell[open] != '[' {
    open = open - 1
  }
  if open == 0 {
    return Nanos
  }
  let unit = spell[open + 1:close].to_owned()
  if unit == "s" {
    Secs
  } else if unit == "ms" {
    Millis
  } else if unit == "us" {
    Micros
  } else if unit == "ns" {
    Nanos
  } else {
    raise nope(
      "\{named} has the dtype \"\{spell}\", a unit this reader does not carry",
    )
  }
}

///|
/// Refuse a datetime block that the `info` attribute gives a time zone —
/// under the block's own name or one of its columns': the library's
/// instants carry none.
fn zones(
  file : File,
  header : Header,
  block : String,
  names : Array[String],
  place : String,
) -> Unit raise @types.DataError {
  let what = "the attribute \"info\" of \{place}"
  let info = match header.attribute(file, "info") {
    Some(attr) => unpickled(file, attr, what)
    None => return ()
  }
  let pairs = match info.pairs() {
    Some(found) => found
    None => raise bad("\{what} is not a dict")
  }
  for (key, value) in pairs {
    let owner = match key.text() {
      Some(found) if found == block || names.contains(found) => found
      _ => continue
    }
    let fields = match value.pairs() {
      Some(found) => found
      None =>
        raise bad("\{what} gives \"\{owner}\" something that is not a dict")
    }
    for (name, setting) in fields {
      if name.text() == Some("tz") && !(setting is PNone) {
        let named = if owner == block {
          naming(names)
        } else {
          "column \"\{owner}\""
        }
        raise nope(
          "\{named} of \{place} is a datetime with a time zone, which this reader does not carry",
        )
      }
    }
  }
}

///|
/// The member of the compound named `name`, when there is one.
fn find_member(members : Array[Member], name : String) -> Member? {
  for part in members {
    if part.name == name {
      return Some(part)
    }
  }
  None
}

///|
/// One cell of the block, at the byte `at` of the dataset's data.
/// `row` is one-based and `column` names the column, in a refusal.
fn cell(
  data : Bytes,
  at : Int32,
  kind : Kind,
  file : File,
  row : Int32,
  column : String,
) -> @types.Scalar raise @types.DataError {
  match kind {
    Whole(width, signed, big) =>
      match integer_at(data, at, width, signed, big) {
        Some(found) => @types.Scalar::Int(found)
        None =>
          raise oops(
            "row \{row}, column \"\{column}\": the unsigned value \{uint_at(data, at, width, big)}, past a 64-bit integer",
          )
      }
    Number(width, big) => {
      let value = real_at(data, at, width, big)
      if value.is_nan() {
        @types.Scalar::Null
      } else {
        @types.Scalar::Float(value)
      }
    }
    Flag => @types.Scalar::Bool(data[at] != b'\x00')
    Words(width, vlen, sentinel) => {
      let raw : BytesView = if vlen {
        heap_object(
          file,
          data[at:at + width],
          "row \{row}, column \"\{column}\"",
        )
      } else {
        data[at:at + width]
      }
      let value = decode(raw, row, column)
      match sentinel {
        Some(missing) if value == missing => @types.Scalar::Null
        _ => @types.Scalar::String(value)
      }
    }
    Instant(unit, big) => {
      let value = uint_at(data, at, 8, big).reinterpret_as_int64()
      if value == -9223372036854775808L {
        @types.Scalar::Null
      } else {
        @types.Scalar::Timestamp(micros(value, unit, row, column))
      }
    }
    Span(unit, big) => {
      let value = uint_at(data, at, 8, big).reinterpret_as_int64()
      if value == -9223372036854775808L {
        @types.Scalar::Null
      } else {
        @types.Scalar::Duration(micros(value, unit, row, column))
      }
    }
  }
}

///|
/// The text cell's bytes — trailing NULs cut — decoded as UTF-8; text
/// that is not well formed is refused, naming the row and the column.
fn decode(
  raw : BytesView,
  row : Int32,
  column : String,
) -> String raise @types.DataError {
  let text_bytes = raw[:cut_nul(raw, 0, raw.length())]
  @utf8.decode(text_bytes) catch {
    _ =>
      raise bad(
        "row \{row}, column \"\{column}\": the text is not well-formed UTF-8",
      )
  }
}

///|
/// The count of microseconds a datetime or a timedelta tick count names:
/// multiplied up from seconds or milliseconds, taken as it is from
/// microseconds, and divided down from nanoseconds — a nanosecond tick
/// that is not a whole microsecond, and a count past what 64 bits hold,
/// are refused by name, naming the column.
fn micros(
  value : Int64,
  unit : Tick,
  row : Int32,
  column : String,
) -> Int64 raise @types.DataError {
  let top = 9223372036854775807L
  match unit {
    Micros => value
    Millis =>
      if value < -(top / 1000L) || value > top / 1000L {
        out_of_range(value, "milliseconds", row, column)
      } else {
        value * 1000L
      }
    Secs =>
      if value < -(top / 1000000L) || value > top / 1000000L {
        out_of_range(value, "seconds", row, column)
      } else {
        value * 1000000L
      }
    Nanos =>
      if value % 1000L != 0L {
        raise oops(
          "row \{row}, column \"\{column}\": a nanosecond tick that is not a whole number of microseconds, which this reader does not carry",
        )
      } else {
        value / 1000L
      }
  }
}

///|
/// The refusal of a tick count past what a microsecond count holds; `unit`
/// names the ticks.
fn out_of_range(
  value : Int64,
  unit : String,
  row : Int32,
  column : String,
) -> Int64 raise @types.DataError {
  raise oops(
    "row \{row}, column \"\{column}\": the \{value} \{unit} past the epoch, past what a microsecond count can hold",
  )
}

///|
/// The library dtype the block's kind reads as.
fn dtype_of(kind : Kind) -> @types.DataType {
  match kind {
    Whole(_, _, _) => @types.DataType::Int
    Number(_, _) => @types.DataType::Float
    Flag => @types.DataType::Bool
    Words(_, _, _) => @types.DataType::String
    Instant(_, _) => @types.DataType::Timestamp
    Span(_, _) => @types.DataType::Duration
  }
}
