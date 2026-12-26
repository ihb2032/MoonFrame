///|
/// Row equality over key columns, reading the typed buffers and validity
/// bitmaps directly. The comparison mirrors the canonical key normalization
/// of `row_hash`: both-null cells are equal, a null and a value are not,
/// floats compare by canonical bits (NaN equals NaN, ±0 equal), decimals
/// compare canonical key parts, UTF-8 compares raw cell bytes, and nested
/// columns compare their recursively normalized scalar keys. A dictionary
/// column compares its dictionary entry at the row's code (through the
/// canonical scalar key) instead of expanding the column.
///
/// `left` and `right` are expected to carry the same key columns (same
/// length and matching physical variants, which the callers' dtype checks
/// establish); a mismatched column count or physical shape compares unequal.
pub fn rows_equal(
  left : ArrayView[@series.Series],
  lrow : Int32,
  right : ArrayView[@series.Series],
  rrow : Int32,
) -> Bool {
  let nk = left.length()
  if nk != right.length() {
    return false
  }
  for ci in 0..<nk {
    let ls = left[ci].storage()
    let rs = right[ci].storage()
    let lvalid = @buffer.Bitmap::is_valid_total(ls.validity(), lrow)
    let rvalid = @buffer.Bitmap::is_valid_total(rs.validity(), rrow)
    if lvalid != rvalid {
      return false
    }
    if !lvalid {
      continue
    }
    let ld = match ls {
      @column.ColumnStorage::Dictionary(d) => Some(d)
      @column.ColumnStorage::Builtin(_)
      | @column.ColumnStorage::Numeric(_)
      | @column.ColumnStorage::Constant(_) => None
    }
    let rd = match rs {
      @column.ColumnStorage::Dictionary(d) => Some(d)
      @column.ColumnStorage::Builtin(_)
      | @column.ColumnStorage::Numeric(_)
      | @column.ColumnStorage::Constant(_) => None
    }
    let same = if ld is Some(_) || rd is Some(_) {
      // A dictionary value set stays unexpanded: read the entry at the
      // row's code and compare it with the other side's canonical scalar.
      let (ldata, lidx) = match ld {
        Some(d) => (d.dictionary_data(), d.codes()[lrow])
        None => (ls.data(), lrow)
      }
      let (rdata, ridx) = match rd {
        Some(d) => (d.dictionary_data(), d.codes()[rrow])
        None => (rs.data(), rrow)
      }
      scalar_key_equal(
        @column.scalar_of(left[ci].dtype(), ldata, lidx),
        @column.scalar_of(right[ci].dtype(), rdata, ridx),
      )
    } else {
      match (ls.data(), rs.data()) {
        (@column.ColumnData::I64(a), @column.ColumnData::I64(b)) =>
          a[lrow] == b[rrow]
        (@column.ColumnData::F64(a), @column.ColumnData::F64(b)) =>
          float_key_bits(a[lrow]) == float_key_bits(b[rrow])
        (@column.ColumnData::Bool(a), @column.ColumnData::Bool(b)) =>
          a[lrow] == b[rrow]
        (@column.ColumnData::Utf8(a), @column.ColumnData::Utf8(b)) =>
          a.cell_eq(lrow, b, rrow)
        (@column.ColumnData::Dec(a), @column.ColumnData::Dec(b)) =>
          decimal_key_equal(a[lrow], b[rrow])
        (@column.ColumnData::List(_), @column.ColumnData::List(_))
        | (@column.ColumnData::Struct(_), @column.ColumnData::Struct(_)) =>
          scalar_key_equal(
            @column.storage_get_total(ls, lrow),
            @column.storage_get_total(rs, rrow),
          )
        _ => false
      }
    }
    if !same {
      return false
    }
  }
  true
}
