///|
/// A refusal of a directory that is not a Lance dataset, or not one that
/// holds together.
fn malformed(what : String) -> @types.DataError {
  @types.DataError::ParseError(
    @types.ParseErrorDetail::Message("lance: \{what}"),
  )
}

///|
/// A shape the format allows and this reader does not carry.
fn cannot_carry(what : String) -> @types.DataError {
  @types.DataError::Unsupported("lance: \{what}")
}

///|
/// A request this reader cannot answer: a projection naming no column.
fn refused_operation(what : String) -> @types.DataError {
  @types.DataError::InvalidOperation("lance: \{what}")
}

///|
/// How many bytes a compressed buffer may inflate to. A buffer declares
/// only its compressed size, or a length a corrupt file may overstate, so
/// this bound is what stands between a small file and an unbounded
/// allocation.
const MAX_INFLATED_BYTES : Int64 = 268435456L

///|
/// The rows a fragment may hold: the height a column's length is counted
/// in.
const MAX_ROWS : Int64 = 2147483647L

///|
/// How deep a protobuf message may nest: the encoding tree of a page.
const MAX_PB_DEPTH : Int32 = 48

///|
/// How many entries a repeated protobuf field may hold when nothing but
/// its own bytes bounds it.
const MAX_PB_ENTRIES : Int32 = 1048576

///|
/// How many cells a frame may hold — a row of a column, an item of a
/// list, a field of a struct. The reader builds one value per cell, and a
/// constant page names any number of rows in no bytes at all, so a budget
/// is what stands between a small file and an allocation the process
/// cannot hold.
const MAX_CELLS : Int64 = 4194304L

///|
/// How many level entries a page may hold: each keeps a repetition and a
/// definition level in memory, and a constant page's levels compress to
/// nothing.
const MAX_PAGE_ITEMS : Int64 = 8388608L

///|
/// A count of level entries that must fit a page's budget.
fn level_count_of(
  varint : UInt64,
  what : String,
) -> Int64 raise @types.DataError {
  if varint > MAX_PAGE_ITEMS.reinterpret_as_uint64() {
    raise malformed(
      "\{what}: \{varint}, past the reader's budget of \{MAX_PAGE_ITEMS}",
    )
  }
  varint.reinterpret_as_int64()
}

///|
/// The cells left to build in one frame.
priv struct Budget {
  mut left : Int64
}

///|
/// `count` cells spent, `what` naming the field they belong to; a frame
/// past its budget is refused before the values are built.
fn Budget::spend(
  self : Budget,
  count : Int64,
  what : String,
) -> Unit raise @types.DataError {
  if count < 0L || count > self.left {
    raise malformed(
      "\{what}: a frame of more than \{MAX_CELLS} cells, the reader's budget",
    )
  }
  self.left = self.left - count
}
