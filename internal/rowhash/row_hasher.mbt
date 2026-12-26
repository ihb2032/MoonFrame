///|
/// Columnar row hashing: every key column contributes a canonical cell hash
/// read straight off its typed buffer (no `Scalar`/`KeyCell` boxing), and the
/// per-column hashes are combined with `@hash.mix64`. The normalization
/// matches `row_eq` cell for cell: nulls hash to one constant, floats collapse
/// NaN and fold ±0, decimals hash canonical key parts, UTF-8 hashes raw cell
/// bytes, and nested cells fall back to the recursive scalar key hash.

///|
const HASH_NULL : UInt64 = 0xD1B54A32D192ED03UL

///|
const HASH_EMPTY : UInt64 = 0x243F6A8885A308D3UL

///|
const HASH_BOOL_FALSE : UInt64 = 0x13198A2E03707344UL

///|
const HASH_BOOL_TRUE : UInt64 = 0xA4093822299F31D0UL

///|
const HASH_LIST : UInt64 = 0x082EFA98EC4E6C89UL

///|
const HASH_STRUCT : UInt64 = 0x452821E638D01377UL

///|
const MIX_SALT : UInt64 = 0x9E3779B97F4A7C15UL

///|
const NAN_KEY_BITS : UInt64 = 0x7FF8000000000000UL

///|
/// The 64-bit integer encoding of an `Int32` field for hashing.
#inline
fn i32_key_bits(x : Int32) -> UInt64 {
  x.reinterpret_as_uint().to_uint64()
}

///|
/// Canonical float key bits: every NaN maps to one bit pattern, ±0 to the
/// positive-zero pattern, and every other double to its IEEE bit pattern. Two
/// floats are one key exactly when their canonical bits are equal.
#inline
fn float_key_bits(v : Double) -> UInt64 {
  if v.is_nan() {
    NAN_KEY_BITS
  } else if v == 0.0 {
    0UL
  } else {
    v.reinterpret_as_uint64()
  }
}

///|
/// Hash the canonical decimal key parts; two decimals hash alike when their
/// `key_parts` tuples agree.
fn decimal_key_hash(d : @types.Dec128) -> UInt64 {
  let (kind, exp, l0, l1, l2, l3) = @types.Dec128::key_parts(d)
  let mut h = @hash.hash_uint64(i32_key_bits(kind))
  h = @hash.mix64(h ^ i32_key_bits(exp) ^ MIX_SALT)
  h = @hash.mix64(h ^ i32_key_bits(l0) ^ 0xBF58476D1CE4E5B9UL)
  h = @hash.mix64(h ^ i32_key_bits(l1) ^ 0x94D049BB133111EBUL)
  h = @hash.mix64(h ^ i32_key_bits(l2) ^ 0xD6E8FEB86659FD93UL)
  @hash.mix64(h ^ i32_key_bits(l3) ^ 0xA0761D6478BD642FUL)
}

///|
/// Whether two decimals are one key: their canonical key-part tuples agree
/// (finite cohort equal, ±0 equal, NaN equal regardless of sign).
fn decimal_key_equal(a : @types.Dec128, b : @types.Dec128) -> Bool {
  let (ka, ea, a0, a1, a2, a3) = @types.Dec128::key_parts(a)
  let (kb, eb, b0, b1, b2, b3) = @types.Dec128::key_parts(b)
  ka == kb && ea == eb && a0 == b0 && a1 == b1 && a2 == b2 && a3 == b3
}

///|
/// The integer value of an `I64`-rider scalar (`Int`, `Date`, `Timestamp`,
/// `Duration`), or `None` for any other scalar — the `KInt` normalization the
/// nested key comparison mirrors.
fn scalar_key_int(sc : @types.Scalar) -> Int64? {
  match sc {
    @types.Scalar::Int(v) => Some(v)
    @types.Scalar::Date(v) => Some(v)
    @types.Scalar::Timestamp(v) => Some(v)
    @types.Scalar::Duration(v) => Some(v)
    @types.Scalar::Float(_)
    | @types.Scalar::Bool(_)
    | @types.Scalar::String(_)
    | @types.Scalar::Decimal(_)
    | @types.Scalar::List(_)
    | @types.Scalar::Struct(_)
    | @types.Scalar::Null => None
  }
}

///|
/// Recursive canonical hash for a nested scalar cell, mirroring the key
/// normalization `scalar_key_equal` compares with.
fn scalar_key_hash(sc : @types.Scalar) -> UInt64 {
  match sc {
    @types.Scalar::Null => HASH_NULL
    @types.Scalar::Float(v) => @hash.hash_uint64(float_key_bits(v))
    @types.Scalar::Bool(v) => if v { HASH_BOOL_TRUE } else { HASH_BOOL_FALSE }
    @types.Scalar::String(v) => @hash.hash_string(v)
    @types.Scalar::Decimal(v) => decimal_key_hash(v)
    @types.Scalar::List(v) => {
      let cells = v.cells()
      let mut h = HASH_LIST
      for cell in cells {
        h = @hash.mix64(h ^ scalar_key_hash(cell) ^ MIX_SALT)
      }
      @hash.mix64(h ^ i32_key_bits(cells.length()))
    }
    @types.Scalar::Struct(v) => {
      let fields = v.fields()
      let mut h = HASH_STRUCT
      for field in fields {
        h = @hash.mix64(
          h ^ @hash.hash_string(field.name()) ^ scalar_key_hash(field.value()),
        )
      }
      @hash.mix64(h ^ i32_key_bits(fields.length()))
    }
    @types.Scalar::Int(v)
    | @types.Scalar::Date(v)
    | @types.Scalar::Timestamp(v)
    | @types.Scalar::Duration(v) => @hash.hash_int64(v)
  }
}

///|
/// Whether two nested scalar cells are one key under the canonical
/// normalization (`Int`/`Date`/`Timestamp`/`Duration` share the raw I64
/// bucket, floats collapse NaN and fold ±0, decimals compare canonical key
/// parts, lists/structs compare recursively).
fn scalar_key_equal(a : @types.Scalar, b : @types.Scalar) -> Bool {
  match (a, b) {
    (@types.Scalar::Null, @types.Scalar::Null) => true
    (@types.Scalar::Float(x), @types.Scalar::Float(y)) =>
      float_key_bits(x) == float_key_bits(y)
    (@types.Scalar::Bool(x), @types.Scalar::Bool(y)) => x == y
    (@types.Scalar::String(x), @types.Scalar::String(y)) => x == y
    (@types.Scalar::Decimal(x), @types.Scalar::Decimal(y)) =>
      decimal_key_equal(x, y)
    (@types.Scalar::List(x), @types.Scalar::List(y)) => {
      let xs = x.cells()
      let ys = y.cells()
      if xs.length() != ys.length() {
        false
      } else {
        let mut same = true
        for i in 0..<xs.length() {
          if !scalar_key_equal(xs[i], ys[i]) {
            same = false
            break
          }
        }
        same
      }
    }
    (@types.Scalar::Struct(x), @types.Scalar::Struct(y)) => {
      let xs = x.fields()
      let ys = y.fields()
      if xs.length() != ys.length() {
        false
      } else {
        let mut same = true
        for i in 0..<xs.length() {
          let fx = xs[i]
          let fy = ys[i]
          if fx.name() != fy.name() || !scalar_key_equal(fx.value(), fy.value()) {
            same = false
            break
          }
        }
        same
      }
    }
    _ =>
      match (scalar_key_int(a), scalar_key_int(b)) {
        (Some(x), Some(y)) => x == y
        _ => false
      }
  }
}

///|
#coverage.skip
/// Canonical hash of one dictionary value at `index` — the same cell hash
/// `column_hash_at` gives a dense column of that kind. A dictionary value
/// set is flat by construction, so the nested arms only complete the match.
fn dictionary_value_hash(data : @column.ColumnData, index : Int32) -> UInt64 {
  match data {
    @column.ColumnData::I64(a) => @hash.hash_int64(a[index])
    @column.ColumnData::F64(a) => @hash.hash_uint64(float_key_bits(a[index]))
    @column.ColumnData::Bool(a) =>
      if a[index] {
        HASH_BOOL_TRUE
      } else {
        HASH_BOOL_FALSE
      }
    @column.ColumnData::Utf8(a) => @hash.hash_bytes(a.cell_bytes(index))
    @column.ColumnData::Dec(a) => decimal_key_hash(a[index])
    @column.ColumnData::List(_) | @column.ColumnData::Struct(_) => HASH_NULL
  }
}

///|
/// Canonical hash of one cell of a key column at `row`, read directly from
/// the column's typed buffer. An invalid slot hashes to `HASH_NULL`; a
/// dictionary column hashes its dictionary entry at the row's code (the
/// value set's code hashes are precomputed by the bulk pass).
fn column_hash_at(storage : @column.ColumnStorage, row : Int32) -> UInt64 {
  let validity = storage.validity()
  if !@buffer.Bitmap::is_valid_total(validity, row) {
    return HASH_NULL
  }
  match storage {
    @column.ColumnStorage::Dictionary(d) =>
      dictionary_value_hash(d.dictionary_data(), d.codes().unsafe_get(row))
    @column.ColumnStorage::Builtin(_)
    | @column.ColumnStorage::Numeric(_)
    | @column.ColumnStorage::Constant(_) =>
      match storage.data() {
        @column.ColumnData::I64(a) => @hash.hash_int64(a[row])
        @column.ColumnData::F64(a) => @hash.hash_uint64(float_key_bits(a[row]))
        @column.ColumnData::Bool(a) =>
          if a[row] {
            HASH_BOOL_TRUE
          } else {
            HASH_BOOL_FALSE
          }
        @column.ColumnData::Utf8(a) => @hash.hash_bytes(a.cell_bytes(row))
        @column.ColumnData::Dec(a) => decimal_key_hash(a[row])
        @column.ColumnData::List(_) | @column.ColumnData::Struct(_) =>
          scalar_key_hash(@column.storage_get_total(storage, row))
      }
  }
}

///|
/// Fill `out` with each key column's per-row cell hash, combined column by
/// column over the whole row range (a cache-local pass per column). A single
/// column skips the combine step; zero columns give every row the empty-key
/// hash.
fn hash_column_into(
  key : @series.Series,
  n : Int32,
  out : FixedArray[UInt64],
  salt : UInt64,
  combine : Bool,
) -> Unit {
  let storage = key.storage()
  let validity = storage.validity()
  // Dictionary key: hash the small value set once and look each row's hash
  // up by its code — no per-row value hashing and no dense expansion.
  if storage is @column.ColumnStorage::Dictionary(d) {
    let dict_len = d.dictionary_len()
    let code_hashes = FixedArray::make(dict_len, HASH_NULL)
    let dict_data = d.dictionary_data()
    for c in 0..<dict_len {
      code_hashes.unsafe_set(c, dictionary_value_hash(dict_data, c))
    }
    let codes = d.codes()
    for i in 0..<n {
      let h = if @buffer.Bitmap::is_valid_total(validity, i) {
        code_hashes.unsafe_get(codes.unsafe_get(i))
      } else {
        HASH_NULL
      }
      if combine {
        out.unsafe_set(i, @hash.mix64(out.unsafe_get(i) ^ h ^ salt))
      } else {
        out.unsafe_set(i, h)
      }
    }
    return
  }
  match storage.data() {
    @column.ColumnData::I64(a) =>
      for i in 0..<n {
        let h = if @buffer.Bitmap::is_valid_total(validity, i) {
          @hash.hash_int64(a[i])
        } else {
          HASH_NULL
        }
        if combine {
          out.unsafe_set(i, @hash.mix64(out.unsafe_get(i) ^ h ^ salt))
        } else {
          out.unsafe_set(i, h)
        }
      }
    @column.ColumnData::F64(a) =>
      for i in 0..<n {
        let h = if @buffer.Bitmap::is_valid_total(validity, i) {
          @hash.hash_uint64(float_key_bits(a[i]))
        } else {
          HASH_NULL
        }
        if combine {
          out.unsafe_set(i, @hash.mix64(out.unsafe_get(i) ^ h ^ salt))
        } else {
          out.unsafe_set(i, h)
        }
      }
    @column.ColumnData::Bool(a) =>
      for i in 0..<n {
        let h = if @buffer.Bitmap::is_valid_total(validity, i) {
          if a[i] {
            HASH_BOOL_TRUE
          } else {
            HASH_BOOL_FALSE
          }
        } else {
          HASH_NULL
        }
        if combine {
          out.unsafe_set(i, @hash.mix64(out.unsafe_get(i) ^ h ^ salt))
        } else {
          out.unsafe_set(i, h)
        }
      }
    @column.ColumnData::Utf8(a) =>
      for i in 0..<n {
        let h = if @buffer.Bitmap::is_valid_total(validity, i) {
          @hash.hash_bytes(a.cell_bytes(i))
        } else {
          HASH_NULL
        }
        if combine {
          out.unsafe_set(i, @hash.mix64(out.unsafe_get(i) ^ h ^ salt))
        } else {
          out.unsafe_set(i, h)
        }
      }
    @column.ColumnData::Dec(a) =>
      for i in 0..<n {
        let h = if @buffer.Bitmap::is_valid_total(validity, i) {
          decimal_key_hash(a[i])
        } else {
          HASH_NULL
        }
        if combine {
          out.unsafe_set(i, @hash.mix64(out.unsafe_get(i) ^ h ^ salt))
        } else {
          out.unsafe_set(i, h)
        }
      }
    @column.ColumnData::List(_) | @column.ColumnData::Struct(_) =>
      for i in 0..<n {
        let h = if @buffer.Bitmap::is_valid_total(validity, i) {
          scalar_key_hash(@column.storage_get_total(storage, i))
        } else {
          HASH_NULL
        }
        if combine {
          out.unsafe_set(i, @hash.mix64(out.unsafe_get(i) ^ h ^ salt))
        } else {
          out.unsafe_set(i, h)
        }
      }
  }
}

///|
/// The 64-bit row hashes for every row of `keys` (`nrows` rows): one
/// column-major hash pass per key column, then `@hash.mix64` combines the
/// columns' hashes. `keys` is empty for a keyless grouping: every row gets
/// the same empty-key hash.
pub fn row_hashes(
  keys : ArrayView[@series.Series],
  nrows : Int32,
) -> FixedArray[UInt64] {
  let n = if nrows < 0 { 0 } else { nrows }
  let out = FixedArray::make(n, HASH_EMPTY)
  let nk = keys.length()
  if nk == 0 {
    for i in 0..<n {
      out.unsafe_set(i, HASH_EMPTY)
    }
    return out
  }
  if nk == 1 {
    hash_column_into(keys[0], n, out, 0UL, false)
    return out
  }
  for ci in 0..<nk {
    let salt = (ci + 1).to_int64().reinterpret_as_uint64() * MIX_SALT
    hash_column_into(keys[ci], n, out, salt, true)
  }
  out
}

///|
/// Whether any key cell of `row` is null — the join key's unmatchable
/// test (`null != null`), checked straight off the key columns' validity
/// bitmaps before probing the row table.
pub fn row_has_null(keys : ArrayView[@series.Series], row : Int32) -> Bool {
  for key in keys {
    if !@buffer.Bitmap::is_valid_total(key.storage().validity(), row) {
      return true
    }
  }
  false
}

///|
/// One row's combined hash, using the same column order and mixing as
/// `row_hashes` so a single probe row hashes like the build rows.
pub fn row_hash(keys : ArrayView[@series.Series], row : Int32) -> UInt64 {
  let nk = keys.length()
  if nk == 0 {
    return HASH_EMPTY
  }
  if nk == 1 {
    return column_hash_at(keys[0].storage(), row)
  }
  let mut h = HASH_EMPTY
  for ci in 0..<nk {
    let salt = (ci + 1).to_int64().reinterpret_as_uint64() * MIX_SALT
    h = @hash.mix64(h ^ column_hash_at(keys[ci].storage(), row) ^ salt)
  }
  h
}
