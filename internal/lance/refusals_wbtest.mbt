// Whitebox tests asserting the exact text of the refusals the corpus and
// the malformed sweep do not reach, one site each.

///|
/// The text a refused call spells.
fn refused_text(make : () -> Unit raise @types.DataError) -> String {
  let outcome : Result[Unit, @types.DataError] = Ok(make()) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => "read"
    Err(error) => error.message()
  }
}

///|
test "an assembly's layers must number its fields" {
  let node = Node::{ field_id: 1, name: "c", ty: LInt(4, true), children: [], }
  let chain : LeafChain = LeafChain::{ node, chain: [node], path: "c", }
  let page = LeafPage::{
    layers: [LAYER_NULLABLE_ITEM, LAYER_NULLABLE_ITEM],
    rep: [],
    def: [],
    vals: VFixed(8, Bytes::make(0, b'\x00')),
    first_row: 0L,
  }
  @test.assert_eq(
    refused_text(() => ignore(leaf_state(chain, page))),
    "Parse error: lance: column \"c\": 2 layers where the schema spells 1 fields",
  )
}

///|
test "a flat block of too few bytes, or of a width only a packing reads, is refused" {
  @test.assert_eq(
    refused_text(() => {
      ignore(decode_block(EFlat(8, None), Bytes::make(0, b'\x00'), 1, 1))
    }),
    "Parse error: lance: a flat block of 0 bytes for 1 values of 8 bits",
  )
  @test.assert_eq(
    refused_text(() => {
      ignore(decode_block(EFlat(3, None), Bytes::make(1, b'\x00'), 1, 0))
    }),
    "Unsupported: lance: a flat encoding of 3 bits per value outside a bit-packing, which this reader does not decode",
  )
}

///|
test "a data file's footer, its regions and its tables are refused by text" {
  @test.assert_eq(
    refused_text(() => ignore(read_footer(Bytes::make(10, b'\x00'), "d"))),
    "Parse error: lance: the data file \"d\": 10 bytes, shorter than its footer",
  )
  @test.assert_eq(
    refused_text(() => ignore(read_footer(Bytes::make(40, b'\x00'), "d"))),
    "Parse error: lance: the data file \"d\": it does not end with the magic",
  )
  let too_many = Footer::{
    meta_start: 0L,
    cmo_start: 0L,
    gbo_start: 0L,
    global_count: 0,
    column_count: 1048577,
    major: 2,
    minor: 2,
  }
  @test.assert_eq(
    refused_text(() => ignore(check_regions(too_many, 40, "d"))),
    "Parse error: lance: the data file \"d\": a footer naming too many columns or buffers",
  )
  let backwards = Footer::{
    meta_start: 5L,
    cmo_start: 0L,
    gbo_start: 0L,
    global_count: 0,
    column_count: 0,
    major: 2,
    minor: 2,
  }
  @test.assert_eq(
    refused_text(() => ignore(check_regions(backwards, 40, "d"))),
    "Parse error: lance: the data file \"d\": a footer naming regions that do not fit its bytes in order",
  )
  @test.assert_eq(
    refused_text(() => {
      ignore(table_ranges(Bytes::make(16, b'\x00'), 0, 1, 1L, 2L, "a table"))
    }),
    "Parse error: lance: a table 0: 0 bytes at byte 0, outside its region",
  )
}

///|
test "an encoding that names no message, or a column of another type, is refused" {
  let no_message = mk_bytes([(2, 2, 0UL, mk_bytes([]))])
  @test.assert_eq(
    refused_text(() => {
      ignore(typed_message(PbMsg::parse(no_message, 0), 3, "d", "a page"))
    }),
    "Parse error: lance: the data file \"d\": a page encoding naming no message",
  )
  let no_value = mk_bytes([(2, 2, 0UL, mk_bytes([(1, 2, 0UL, mk_bytes([]))]))])
  @test.assert_eq(
    refused_text(() => {
      ignore(typed_message(PbMsg::parse(no_value, 0), 3, "d", "a page"))
    }),
    "Parse error: lance: the data file \"d\": a page encoding naming no message",
  )
  let wrong_type = mk_bytes([(1, 2, 0UL, typed("/other.Page", mk_bytes([])))])
  @test.assert_eq(
    refused_text(() => {
      ignore(check_column_encoding(PbMsg::parse(wrong_type, 0), "d"))
    }),
    "Unsupported: lance: the data file \"d\": a column of the encoding type \"/other.Page\"",
  )
  let wrapped = mk_bytes([
    (
      1,
      2,
      0UL,
      typed(
        "/lance.encodings.ColumnEncoding",
        mk_bytes([(2, 2, 0UL, mk_bytes([]))]),
      ),
    ),
  ])
  @test.assert_eq(
    refused_text(() => {
      ignore(check_column_encoding(PbMsg::parse(wrapped, 0), "d"))
    }),
    "Unsupported: lance: the data file \"d\": a column wrapped in another encoding",
  )
}

///|
test "a page whose offsets and sizes differ is refused" {
  let page = mk_bytes([(1, 2, 0UL, bytes_of([0]))])
  let raw = mk_bytes([(2, 2, 0UL, page)])
  @test.assert_eq(
    refused_text(() => {
      ignore(read_pages(PbMsg::parse(raw, 0), Bytes::make(0, b'\x00'), 0L, "d"))
    }),
    "Parse error: lance: the data file \"d\": a page with 1 buffer offsets beside 0 buffer sizes",
  )
}

///|
/// A data file of  empty columns, one global buffer (an empty
/// descriptor) and its footer.
fn plain_file(columns : Int32) -> Bytes {
  let units : Array[Int32] = []
  for i = 0; i < columns * 16 + 16; i = i + 1 {
    units.push(0)
  }
  // The metadata, the column table and the global table start: no data,
  // then the column table's `columns` entries, then the global table's.
  for unit in le_word(0) {
    units.push(unit)
  }
  for unit in le_word(0) {
    units.push(unit)
  }
  for unit in le_word(columns * 16) {
    units.push(unit)
  }
  for
    word in [
      1,
      0,
      0,
      0,
      columns & 0xFF,
      (columns >> 8) & 0xFF,
      (columns >> 16) & 0xFF,
      (columns >> 24) & 0xFF,
    ] {
    units.push(word)
  }
  for unit in [2, 0, 2, 0, 76, 65, 78, 67] {
    units.push(unit)
  }
  bytes_of(units)
}

///|
test "a data file whose format disagrees with its manifest, or whose fields repeat or miss a column, is refused" {
  let empty = Bytes::make(0, b'\x00')
  let def = DataFileDef::{
    path: "f",
    field_ids: [],
    columns: [],
    major: 2,
    minor: 1,
    base_id: None,
  }
  @test.assert_eq(
    refused_text(() => {
      ignore(read_data_file(data_file_bytes(empty, 0, 0, 1, 0), "d", def, []))
    }),
    "Parse error: lance: the data file \"d\": of format 2.2 where the manifest names 2.1",
  )
  let twice = DataFileDef::{
    path: "f",
    field_ids: [1, 1],
    columns: [0, 0],
    major: 2,
    minor: 2,
    base_id: None,
  }
  let fields : Array[FieldDef] = [
    { id: 1, parent: -1, name: "a", logical: "int32", },
  ]
  @test.assert_eq(
    refused_text(() => ignore(read_data_file(plain_file(1), "d", twice, []))),
    "Parse error: lance: the data file \"d\": the field 1 named twice among its columns",
  )
  let past = DataFileDef::{
    path: "f",
    field_ids: [1],
    columns: [5],
    major: 2,
    minor: 2,
    base_id: None,
  }
  @test.assert_eq(
    refused_text(() => ignore(read_data_file(plain_file(1), "d", past, fields))),
    "Parse error: lance: the data file \"d\": column 5 for the field 1 where it holds 1",
  )
}

///|
test "a mini-block chunk's sections are bounded by its bytes" {
  @test.assert_eq(
    refused_text(() => {
      ignore(parse_chunk(Bytes::make(4, b'\x00'), 0, 4, false, false, 2, false))
    }),
    "Parse error: lance: a mini-block chunk that ends before its buffers' sizes",
  )
  @test.assert_eq(
    refused_text(() => {
      ignore(
        parse_chunk(
          bytes_of([0, 0, 10, 0, 0, 0, 0, 0]),
          0,
          8,
          false,
          true,
          0,
          false,
        ),
      )
    }),
    "Parse error: lance: a mini-block chunk whose definition buffer runs past it",
  )
  @test.assert_eq(
    refused_text(() => {
      ignore(
        parse_chunk(
          bytes_of([0, 0, 10, 0, 0, 0, 0, 0]),
          0,
          8,
          false,
          false,
          1,
          false,
        ),
      )
    }),
    "Parse error: lance: a mini-block chunk whose value buffer runs past it",
  )
  @test.assert_eq(
    refused_text(() => {
      ignore(
        parse_chunk(Bytes::make(16, b'\x00'), 0, 16, false, false, 0, false),
      )
    }),
    "Parse error: lance: a mini-block chunk whose sections leave 8 of its 16 bytes",
  )
}

///|
test "a mini-block page of too many buffers, chunks past its data, or a level count it does not spell is refused" {
  let value = pb_message([
    (3, 2, 0UL, flat_enc(8)),
    (7, 0, 65UL, Bytes::make(0, b'\x00')),
  ])
  @test.assert_eq(
    refused_text(() => {
      ignore(decode_miniblock(dl_page([], 0L), value, LInt(4, true), 0, 0))
    }),
    "Parse error: lance: a mini-block chunk of 65 buffers",
  )
  let chunk_past = pb_message([(3, 2, 0UL, flat_enc(8))])
  let (meta, _) = (bytes_of([0x10, 0]), 0)
  @test.assert_eq(
    refused_text(() => {
      ignore(
        decode_miniblock(
          dl_page([meta, Bytes::make(0, b'\x00')], 0L),
          chunk_past,
          LInt(4, true),
          0,
          0,
        ),
      )
    }),
    "Parse error: lance: mini-block chunks past the 0 bytes of their buffer",
  )
  let total = pb_message([(3, 2, 0UL, flat_enc(8))])
  let (meta, _) = (bytes_of([0, 0]), 0)
  @test.assert_eq(
    refused_text(() => {
      ignore(
        decode_miniblock(
          dl_page([meta, Bytes::make(16, b'\x00')], 0L),
          total,
          LInt(4, true),
          0,
          0,
        ),
      )
    }),
    "Parse error: lance: mini-block chunks of 8 bytes in a data buffer of 16",
  )
  // One definition level of one, which is not a visible item.
  let levels = pb_message([
    (2, 2, 0UL, flat_enc(16)),
    (3, 2, 0UL, flat_enc(8)),
    (9, 0, 1UL, Bytes::make(0, b'\x00')),
  ])
  let data = bytes_of([1, 0, 2, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0])
  @test.assert_eq(
    refused_text(() => {
      ignore(
        decode_miniblock(
          dl_page([bytes_of([0x10, 0]), data], 0L),
          levels,
          LInt(4, true),
          0,
          0,
        ),
      )
    }),
    "Parse error: lance: a mini-block chunk of 1 values where its levels spell 0 items",
  )
  @test.assert_eq(
    refused_text(() => ignore(check_level_pair(1, 2))),
    "Parse error: lance: a mini-block chunk with 1 repetition levels beside 2 definition levels",
  )
  @test.assert_eq(
    refused_text(() => ignore(check_item_budget(1048577))),
    "Parse error: lance: a full-zip page of more than 1048576 items",
  )
}

///|
test "a full-zip page ending inside a value's length is refused" {
  let layout = pb_message([
    (2, 0, 1UL, Bytes::make(0, b'\x00')),
    (4, 0, 8UL, Bytes::make(0, b'\x00')),
    (5, 0, 1UL, Bytes::make(0, b'\x00')),
    (7, 2, 0UL, bytes_of([0x12, 0x06, 0x0A, 0x04, 0x0A, 0x02, 0x08, 0x20])),
  ])
  @test.assert_eq(
    dfz_text(dl_page([bytes_of([0])], 1L), layout, LText),
    "Parse error: lance: a full-zip page that ends inside a value's length",
  )
}

///|
test "a manifest file shorter than its footer, without its magic, or with a bad position or length is refused" {
  @test.assert_eq(
    refused_text(() => ignore(manifest_message(Bytes::make(10, b'\x00')))),
    "Parse error: lance: a manifest file of 10 bytes, shorter than its footer",
  )
  @test.assert_eq(
    refused_text(() => ignore(manifest_message(Bytes::make(20, b'\x00')))),
    "Parse error: lance: a manifest file that does not end with the magic",
  )
  let units : Array[Int32] = []
  for i = 0; i < 16; i = i + 1 {
    units.push(0)
  }
  for unit in [76, 65, 78, 67] {
    units.push(unit)
  }
  @test.assert_eq(
    refused_text(() => ignore(manifest_message(bytes_of(units)))),
    "Parse error: lance: a manifest at byte 0, outside its file",
  )
  let declared : Array[Int32] = [
    0, 0, 0, 0, 6, 0, 0, 0, 1, 2, 3, 4, 5, 4, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2, 0, 76,
    65, 78, 67,
  ]
  @test.assert_eq(
    refused_text(() => ignore(manifest_message(bytes_of(declared)))),
    "Parse error: lance: a manifest message of 6 bytes in a file that holds 5",
  )
}

///|
test "a fragment's field ids and column indices must run in parallel" {
  let file = mk_bytes([
    (2, 2, 0UL, bytes_of([1])),
    (3, 2, 0UL, bytes_of([0, 1])),
  ])
  let fragment = mk_bytes([(2, 2, 0UL, file)])
  @test.assert_eq(
    refused_text(() => ignore(fragment_files(PbMsg::parse(fragment, 0)))),
    "Parse error: lance: the data file \"\": 1 field ids beside 2 column indices",
  )
}

///|
test "a page's levels are checked against its layers and rows" {
  let page = LeafPage::{
    layers: [LAYER_NULLABLE_ITEM],
    rep: [2],
    def: [0],
    vals: VFixed(8, Bytes::make(0, b'\x00')),
    first_row: 0L,
  }
  let def = dl_page([], 1L)
  @test.assert_eq(
    refused_text(() => ignore(check_levels(page, def))),
    "Parse error: lance: the page at row 0: a level pair (2, 0) outside its layers",
  )
  let wide = LeafPage::{
    layers: [],
    rep: [0, 0],
    def: [0, 0],
    vals: VFixed(8, Bytes::make(0, b'\x00')),
    first_row: 0L,
  }
  @test.assert_eq(
    refused_text(() => ignore(check_levels(wide, def))),
    "Parse error: lance: the page at row 0: 2 items for 1 rows",
  )
}

///|
test "a protobuf tag, field number, text or byte range outside its bounds is refused" {
  // A tag of 2^32.
  let tag = bytes_of([0x80, 0x80, 0x80, 0x80, 0x10])
  @test.assert_eq(
    refused_text(() => ignore(PbMsg::parse(tag, 0))),
    "Parse error: lance: a protobuf tag past 32 bits",
  )
  @test.assert_eq(
    refused_text(() => ignore(PbMsg::parse(bytes_of([0x00, 0x00]), 0))),
    "Parse error: lance: a protobuf field number of zero",
  )
  let message = PbMsg::parse(bytes_of([0x0A, 0x01, 0xFF]), 0)
  @test.assert_eq(
    refused_text(() => ignore(message.text(1))),
    "Parse error: lance: a protobuf string that is not UTF-8",
  )
  let cursor = Cursor::{ bytes: bytes_of([1, 2]), at: 0, }
  @test.assert_eq(
    refused_text(() => ignore(cursor.take(3))),
    "Parse error: lance: 3 bytes at byte 0, past what the file holds",
  )
  let cursor = Cursor::{ bytes: bytes_of([1]), at: 0, }
  @test.assert_eq(
    refused_text(() => ignore(cursor.uint(2))),
    "Parse error: lance: 2 bytes at byte 0, past what the file holds",
  )
}

///|
test "a data file the directory lacks, or one of another row count, is refused" {
  let fields : Array[FieldDef] = [
    { id: 1, parent: -1, name: "a", logical: "int32", },
  ]
  let roots = field_tree(fields)
  let leaves : Array[LeafChain] = []
  leaf_chains(roots[0], [], "", leaves)
  let fragment = FragmentDef::{
    id: 1,
    rows: 0L,
    files: [
      {
        path: "x",
        field_ids: [1],
        columns: [0],
        major: 2,
        minor: 2,
        base_id: None,
      },
    ],
    deletion: None,
  }
  let files : Array[DataFile?] = [None]
  let bounds : Array[Int64] = [0L, 0L]
  @test.assert_eq(
    refused_text(() => {
      ignore(column_of(leaves[0], fragment, files, empty_dir(), bounds, fields))
    }),
    "Parse error: lance: the data file \"data/x\", which the directory does not hold",
  )
  let dir = dir_files([("data/x", plain_file(1))])
  let rows = FragmentDef::{
    id: 1,
    rows: 1L,
    files: [
      {
        path: "x",
        field_ids: [1],
        columns: [0],
        major: 2,
        minor: 2,
        base_id: None,
      },
    ],
    deletion: None,
  }
  let files : Array[DataFile?] = [None]
  let bounds : Array[Int64] = [0L, 1L]
  @test.assert_eq(
    refused_text(() => {
      ignore(column_of(leaves[0], rows, files, dir, bounds, []))
    }),
    "Parse error: lance: the data file \"data/x\": 0 rows where its fragment holds 1",
  )
}

///|
test "a deletion file the directory lacks is refused" {
  let fragment = FragmentDef::{
    id: 1,
    rows: 2L,
    files: [],
    deletion: Some({ bitmap: false, read_version: 0UL, id: 7UL, base_id: None, }),
  }
  @test.assert_eq(
    refused_text(() => ignore(deleted_rows(empty_dir(), fragment))),
    "Parse error: lance: the deletion file \"_deletions/1-0-7.arrow\", which the directory does not hold",
  )
}

///|
/// A data file of one column whose one global buffer is `descriptor`.
fn file_with_descriptor(descriptor : Bytes) -> Bytes {
  let units : Array[Int32] = []
  for i = 0; i < descriptor.length(); i = i + 1 {
    units.push(descriptor[i].to_int())
  }
  let meta = units.length()
  let cmo = meta + 16
  let gbo = cmo + 16
  for i = 0; i < 48; i = i + 1 {
    units.push(0)
  }
  // The column metadata table's one entry: an empty message at the table.
  let position = le_word(meta)
  for i = 0; i < 8; i = i + 1 {
    units[cmo + i] = position[i]
  }
  // The global table's one entry: the descriptor at byte zero.
  for i = 0; i < 8; i = i + 1 {
    units[gbo + i] = 0
  }
  let size = le_word(descriptor.length())
  for i = 0; i < 8; i = i + 1 {
    units[gbo + 8 + i] = size[i]
  }
  let limit = units.length()
  for unit in le_word(meta) {
    units.push(unit)
  }
  for unit in le_word(cmo) {
    units.push(unit)
  }
  for unit in le_word(gbo) {
    units.push(unit)
  }
  for word in [1, 0, 0, 0, 1, 0, 0, 0] {
    units.push(word)
  }
  for unit in [2, 0, 2, 0, 76, 65, 78, 67] {
    units.push(unit)
  }
  ignore(limit)
  bytes_of(units)
}

///|
test "a data file whose schema does not name its field, or spells it another way, is refused" {
  let fields : Array[FieldDef] = [
    { id: 1, parent: -1, name: "a", logical: "int32", },
  ]
  let def = DataFileDef::{
    path: "f",
    field_ids: [1],
    columns: [0],
    major: 2,
    minor: 2,
    base_id: None,
  }
  @test.assert_eq(
    refused_text(() => {
      ignore(
        read_data_file(file_with_descriptor(mk_bytes([])), "d", def, fields),
      )
    }),
    "Parse error: lance: the data file \"d\": its schema does not name the field 1 the manifest gives column 0",
  )
  let text : Array[Int32] = []
  for i = 0; i < 6; i = i + 1 {
    text.push("string"[i].to_int())
  }
  let field_message = mk_bytes([
    (3, 0, 1UL, Bytes::make(0, b'\x00')),
    (5, 2, 0UL, bytes_of(text)),
  ])
  let schema_message = mk_bytes([(1, 2, 0UL, field_message)])
  let descriptor = mk_bytes([(1, 2, 0UL, schema_message)])
  @test.assert_eq(
    refused_text(() => {
      ignore(read_data_file(file_with_descriptor(descriptor), "d", def, fields))
    }),
    "Parse error: lance: the data file \"d\": it spells the field 1 as string where the manifest spells int32",
  )
}
