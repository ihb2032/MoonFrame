// Blackbox tests of a compound file's layout where the sector size
// matters: a version 4 file's header is one 4096-byte sector, so sector 0
// — the workbook stream's — begins at byte 4096, not at byte 512. The
// fixture's header, file allocation table and directory are read at those
// bytes here, so the file and the reader cannot agree on the wrong layout.

///|
/// An unsigned two-byte integer at `at`, little-endian.
fn word_at(bytes : Bytes, at : Int32) -> Int32 {
  bytes[at].to_int() | (bytes[at + 1].to_int() << 8)
}

///|
/// An unsigned four-byte integer at `at`, little-endian.
fn dword_at(bytes : Bytes, at : Int32) -> Int64 {
  word_at(bytes, at).to_int64() | (word_at(bytes, at + 2).to_int64() << 16)
}

///|
test "a version 4 file places sector 0 after its 4096-byte header" {
  let bytes = fixture(".github/fixtures/xls/reference/syn_sector_4096.xls")
  // The header, one sector wide: version 4, 2^12-byte sectors, the
  // directory at sector 2, the cutoff 4096, and the file allocation table
  // at sector 1 named in the DIFAT's first entry.
  assert_eq(bytes.length(), 16384)
  assert_eq(word_at(bytes, 26), 4)
  assert_eq(word_at(bytes, 30), 12)
  assert_eq(dword_at(bytes, 40), 0)
  assert_eq(dword_at(bytes, 48), 2)
  assert_eq(dword_at(bytes, 56), 4096)
  // The little-endian byte order, no DIFAT sector chained after the
  // header, and the file allocation table at sector 1 in the DIFAT's
  // first entry.
  assert_eq(word_at(bytes, 28), 0xFFFE)
  assert_eq(dword_at(bytes, 68), 0xFFFFFFFE)
  assert_eq(dword_at(bytes, 72), 0)
  assert_eq(dword_at(bytes, 76), 1)
  // What the header's fields do not fill is the header's, all zero.
  for i in 512..<4096 {
    if bytes[i] != b'\x00' {
      fail("byte \{i} of the header is not zero")
    }
  }
  // Sector 0, at byte 4096: the workbook stream, opening with a BOF record.
  assert_eq(word_at(bytes, 4096), 0x0809)
  // Sector 1, at byte 8192: the file allocation table, whose entries end
  // the stream's chain, mark itself, and end the directory's chain.
  assert_eq(dword_at(bytes, 8192), 0xFFFFFFFE)
  assert_eq(dword_at(bytes, 8192 + 4), 0xFFFFFFFD)
  assert_eq(dword_at(bytes, 8192 + 8), 0xFFFFFFFE)
  // Sector 2, at byte 12288: the directory, whose second entry names the
  // Workbook stream at sector 0, 4096 bytes long.
  let entry = 12288 + 128
  assert_eq(word_at(bytes, entry + 64), 18)
  assert_eq(bytes[entry + 66].to_int(), 2)
  assert_eq(dword_at(bytes, entry + 116), 0)
  assert_eq(dword_at(bytes, entry + 120), 4096)
  // The codec reads the workbook the sectors hold.
  let grid = sheet_grid(bytes)
  let cells = grid.cells()
  assert_eq(cells.length(), 3)
  assert_true(cells[0].value() is Text("text"))
  assert_true(cells[1].value() is Number(1.5, Builtin(0)))
  assert_true(cells[2].value() is Number(3.0, Builtin(0)))
  // A version 4 file cut inside its 4096-byte header refuses, naming the
  // byte, rather than reading sectors from the header's zero padding.
  let cut = Ok(ignore(sheet_grid(bytes[:3000].to_owned()))) catch {
    e => Err(e)
  }
  assert_true(
    cut
    is Err(@types.DataError::ParseError(@types.ParseErrorDetail::Message(m))) &&
    m ==
    "xls: byte 3000: the file ends inside the compound file's 4096-byte header",
  )
}
