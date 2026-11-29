///|
/// One page of a column: the row it starts at, how many rows it holds,
/// its buffers, and the message its encoding is.
priv struct PageDef {
  rows : Int64
  first_row : Int64
  buffers : Array[Bytes]
  encoding : PbMsg
  url : String
}

///|
/// The pages of one column, in row order.
priv struct ColumnDef {
  pages : Array[PageDef]
}

///|
/// A data file: how many rows it holds and its columns.
priv struct DataFile {
  rows : Int64
  columns : Array[ColumnDef]
}

///|
/// The data file footer's length: three positions, two counts, two
/// version numbers and the magic.
const FILE_FOOTER : Int32 = 40

///|
/// The magic a data file ends with, as the little-endian 32-bit word it
/// spells: "LANC".
const FILE_MAGIC : UInt64 = 0x434E414CUL

///|
/// A data file's footer: where its column metadata starts, where its two
/// tables start, how many global buffers and columns it holds, and its
/// format's major and minor numbers.
priv struct Footer {
  meta_start : Int64
  cmo_start : Int64
  gbo_start : Int64
  global_count : Int32
  column_count : Int32
  major : Int32
  minor : Int32
}

///|
/// The footer at the end of the bytes: a file shorter than one, or one
/// without the magic, is refused. Its regions are checked apart, once the
/// format it names is one this reader reads — a legacy file's footer holds
/// other fields in their place.
fn read_footer(bytes : Bytes, path : String) -> Footer raise @types.DataError {
  let size = bytes.length()
  if size < FILE_FOOTER {
    raise malformed(
      "the data file \"\{path}\": \{size} bytes, shorter than its footer",
    )
  }
  if uint_at(bytes, size - 4, 4) != FILE_MAGIC {
    raise malformed("the data file \"\{path}\": it does not end with the magic")
  }
  let at = size - FILE_FOOTER
  let meta_start = uint_at(bytes, at, 8)
  let cmo_start = uint_at(bytes, at + 8, 8)
  let gbo_start = uint_at(bytes, at + 16, 8)
  let global_count = uint_at(bytes, at + 24, 4)
  let column_count = uint_at(bytes, at + 28, 4)
  let major = uint_at(bytes, at + 32, 2)
  let minor = uint_at(bytes, at + 34, 2)
  {
    meta_start: meta_start.reinterpret_as_int64(),
    cmo_start: cmo_start.reinterpret_as_int64(),
    gbo_start: gbo_start.reinterpret_as_int64(),
    global_count: global_count.to_int(),
    column_count: column_count.to_int(),
    major: major.to_int(),
    minor: minor.to_int(),
  }
}

///|
/// A footer's regions: not too many, and in order, each where the bytes
/// of the file hold it — the column-metadata table between its start and
/// the global table's, the global one between its start and the footer.
fn check_regions(
  footer : Footer,
  size : Int32,
  path : String,
) -> Unit raise @types.DataError {
  let limit = (size - FILE_FOOTER).to_uint64()
  let column_count = footer.column_count.to_uint64()
  let global_count = footer.global_count.to_uint64()
  if column_count > MAX_PB_ENTRIES.to_uint64() ||
    global_count > MAX_PB_ENTRIES.to_uint64() {
    raise malformed(
      "the data file \"\{path}\": a footer naming too many columns or buffers",
    )
  }
  let meta_start = footer.meta_start.reinterpret_as_uint64()
  let cmo_start = footer.cmo_start.reinterpret_as_uint64()
  let gbo_start = footer.gbo_start.reinterpret_as_uint64()
  if meta_start > cmo_start ||
    cmo_start > gbo_start ||
    gbo_start > limit ||
    gbo_start - cmo_start < column_count * 16UL ||
    limit - gbo_start != global_count * 16UL {
    raise malformed(
      "the data file \"\{path}\": a footer naming regions that do not fit its bytes in order",
    )
  }
}

///|
/// The `(position, length)` pairs of a footer table — `count` of them,
/// each within `[from, to)`.
fn table_ranges(
  bytes : Bytes,
  table_at : Int32,
  count : Int32,
  from : Int64,
  to : Int64,
  what : String,
) -> Array[(Int64, Int64)] raise @types.DataError {
  let out : Array[(Int64, Int64)] = []
  for i = 0; i < count; i = i + 1 {
    let at = table_at + 16 * i
    let position = uint_at(bytes, at, 8).reinterpret_as_int64()
    let size = uint_at(bytes, at + 8, 8).reinterpret_as_int64()
    if position < 0L || size < 0L || position < from || position > to - size {
      raise malformed(
        "\{what} \{i}: \{size} bytes at byte \{position}, outside its region",
      )
    }
    out.push((position, size))
  }
  out
}

///|
/// The typed message an `Encoding` names: the type name it is carried
/// under and the message itself. An encoding that sits in a deferred
/// buffer, or names none, is refused — `what` says whether it is a page's
/// or a column's.
fn typed_message(
  encoding : PbMsg,
  depth : Int32,
  path : String,
  what : String,
) -> (String, PbMsg) raise @types.DataError {
  if encoding.has(1) {
    raise cannot_carry(
      "the data file \"\{path}\": \{what} whose encoding sits in a deferred buffer",
    )
  }
  let direct = match encoding.sub(2, 3) {
    Some(direct) => direct
    None =>
      raise cannot_carry(
        "the data file \"\{path}\": \{what} naming no encoding",
      )
  }
  let any = match direct.bytes(1) {
    Some(any) => PbMsg::parse(any, depth + 1)
    None =>
      raise malformed(
        "the data file \"\{path}\": \{what} encoding naming no message",
      )
  }
  // The encoding is a typed message: a type name and the bytes of the
  // message it names.
  let value = match any.bytes(2) {
    Some(value) => PbMsg::parse(value, depth + 2)
    None =>
      raise malformed(
        "the data file \"\{path}\": \{what} encoding naming no message",
      )
  }
  (any.text(1), value)
}

///|
/// A column's own encoding: the empty "values" — a column that is not
/// wrapped in anything else — or nothing at all, as an older file has it.
fn check_column_encoding(
  raw : PbMsg,
  path : String,
) -> Unit raise @types.DataError {
  let located = match raw.sub(1, 2) {
    None => return
    Some(located) => located
  }
  let (url, body) = typed_message(located, 3, path, "a column")
  if url != "/lance.encodings.ColumnEncoding" {
    raise cannot_carry(
      "the data file \"\{path}\": a column of the encoding type \"\{url}\"",
    )
  }
  for field in body.fields {
    if field.num != 1 {
      raise cannot_carry(
        "the data file \"\{path}\": a column wrapped in another encoding",
      )
    }
  }
}

///|
/// The pages of a column, each starting where the one before it ended and
/// the first at row zero, their buffers among the file's data bytes, and
/// each carrying its encoding in its own metadata.
fn read_pages(
  raw : PbMsg,
  bytes : Bytes,
  meta_start : Int64,
  path : String,
) -> ColumnDef raise @types.DataError {
  check_column_encoding(raw, path)
  let pages : Array[PageDef] = []
  let mut next_row = 0L
  for page in raw.subs(2, 2) {
    let offsets = page.varints(1)
    let sizes = page.varints(2)
    let rows = match page.varint(3) {
      Some(rows) => row_count_of(rows, "the data file \"\{path}\": a page of")
      None => 0L
    }
    let first_row = match page.varint(5) {
      Some(first) =>
        row_count_of(first, "the data file \"\{path}\": a page starting at row")
      None => 0L
    }
    if first_row != next_row {
      raise malformed(
        "the data file \"\{path}\": a page starting at row \{first_row} where row \{next_row} was due",
      )
    }
    if offsets.length() != sizes.length() {
      raise malformed(
        "the data file \"\{path}\": a page with \{offsets.length()} buffer offsets beside \{sizes.length()} buffer sizes",
      )
    }
    let encoding = match page.sub(4, 3) {
      Some(located) => located
      None =>
        raise malformed("the data file \"\{path}\": a page naming no encoding")
    }
    let (url, layout) = typed_message(encoding, 3, path, "a page")
    let buffers : Array[Bytes] = []
    for i, offset in offsets {
      let start = offset.reinterpret_as_int64()
      let size = sizes[i].reinterpret_as_int64()
      if start < 0L || size < 0L || start > meta_start - size {
        raise malformed(
          "the data file \"\{path}\": a page buffer of \{size} bytes at byte \{start}, outside the data",
        )
      }
      buffers.push(view(bytes, start.to_int(), (start + size).to_int()))
    }
    pages.push({ rows, first_row, buffers, encoding: layout, url, })
    next_row = next_row + rows
    check_page_count(pages.length(), path)
  }
  { pages, }
}

///|
/// A column of more pages than a message may hold is refused. A test of
/// the bound would build a million pages, so the guard stands unwalked.
#coverage.skip
fn check_page_count(
  count : Int32,
  path : String,
) -> Unit raise @types.DataError {
  if count > MAX_PB_ENTRIES {
    raise malformed(
      "the data file \"\{path}\": more than \{MAX_PB_ENTRIES} pages in one column",
    )
  }
}

///|
/// The data layout a pair of version numbers names: the legacy first
/// format by its stamp, then a second-format version — 2.0, which the
/// standard writer stamps 0.3 — or the numbers themselves when they name
/// none.
fn format_of(major : Int32, minor : Int32) -> String {
  if major == 0 && minor <= 2 {
    "the legacy format (\{major}.\{minor})"
  } else if (major == 0 && minor == 3) || (major == 2 && minor == 0) {
    "2.0"
  } else if major == 2 && minor <= 3 {
    "2.\{minor}"
  } else {
    "\{major}.\{minor}"
  }
}

///|
/// Whether a pair of version numbers names a data layout this reader
/// reads: 2.1 or 2.2.
fn format_read(major : Int32, minor : Int32) -> Bool {
  major == 2 && (minor == 1 || minor == 2)
}

///|
/// The data file in the bytes: its footer, its tables, the schema its
/// first global buffer holds and every column's pages. A file's format is
/// the one its footer spells, it must be the one the manifest names, and
/// every field the manifest's entry gives a column must be in the file's
/// schema — which lists the container fields too — spelled as the
/// manifest spells it. A field the manifest's schema no longer holds — a
/// column dropped since the file was written — is read past.
fn read_data_file(
  bytes : Bytes,
  path : String,
  def : DataFileDef,
  schema : Array[FieldDef],
) -> DataFile raise @types.DataError {
  let footer = read_footer(bytes, path)
  if !format_read(footer.major, footer.minor) {
    raise cannot_carry(
      "the data file \"\{path}\" of \{format_of(footer.major, footer.minor)}, where this reader reads 2.1 and 2.2",
    )
  }
  check_regions(footer, bytes.length(), path)
  if (def.major != 0 || def.minor != 0) &&
    format_of(def.major, def.minor) != format_of(footer.major, footer.minor) {
    raise malformed(
      "the data file \"\{path}\": of format \{format_of(footer.major, footer.minor)} where the manifest names \{format_of(def.major, def.minor)}",
    )
  }
  if footer.global_count < 1 {
    raise malformed(
      "the data file \"\{path}\": no global buffer holds its schema",
    )
  }
  let globals = table_ranges(
    bytes,
    footer.gbo_start.to_int(),
    footer.global_count,
    0L,
    footer.meta_start,
    "the data file \"\{path}\": global buffer",
  )
  let (schema_at, schema_size) = globals[0]
  let descriptor = PbMsg::parse(
    view(bytes, schema_at.to_int(), (schema_at + schema_size).to_int()),
    0,
  )
  let rows = match descriptor.varint(2) {
    Some(rows) => row_count_of(rows, "the data file \"\{path}\"'s row count")
    None => 0L
  }
  let field_ids : Array[Int32] = []
  let logical : Array[String] = []
  let fields = descriptor.sub(1, 1)
  if fields is Some(fields) {
    for field in fields.subs(1, 2) {
      let id = match field.varint(3) {
        Some(id) => int32_of(id, "the data file \"\{path}\": a field id")
        None => 0
      }
      field_ids.push(id)
      logical.push(field.text(5))
    }
  }
  let columns = table_ranges(
    bytes,
    footer.cmo_start.to_int(),
    footer.column_count,
    footer.meta_start,
    footer.cmo_start,
    "the data file \"\{path}\": column metadata",
  )
  let listed : Array[Int32] = []
  for i, id in def.field_ids {
    for seen in listed {
      if seen == id {
        raise malformed(
          "the data file \"\{path}\": the field \{id} named twice among its columns",
        )
      }
    }
    listed.push(id)
    if def.columns[i] < 0 || def.columns[i] >= columns.length() {
      raise malformed(
        "the data file \"\{path}\": column \{def.columns[i]} for the field \{id} where it holds \{columns.length()}",
      )
    }
    let mut known = false
    let mut spelled = ""
    for field in schema {
      if field.id == id {
        known = true
        spelled = field.logical
      }
    }
    if !known {
      continue
    }
    let mut found = -1
    for k, candidate in field_ids {
      if candidate == id {
        found = k
      }
    }
    if found < 0 {
      raise malformed(
        "the data file \"\{path}\": its schema does not name the field \{id} the manifest gives column \{def.columns[i]}",
      )
    }
    if logical[found] != spelled {
      raise malformed(
        "the data file \"\{path}\": it spells the field \{id} as \{logical[found]} where the manifest spells \{spelled}",
      )
    }
  }
  let out : Array[ColumnDef] = []
  for column in columns {
    let (at, size) = column
    out.push(
      read_pages(
        PbMsg::parse(view(bytes, at.to_int(), (at + size).to_int()), 0),
        bytes,
        footer.meta_start,
        path,
      ),
    )
  }
  { rows, columns: out, }
}
