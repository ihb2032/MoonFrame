// Stable single-column permutation sorts over typed buffers. Non-null rows
// are mapped to a monotonically ordered `UInt64` key — Int64 flips its sign
// bit, Double uses the IEEE total-order bit mapping (NaN canonicalised past
// +inf, ±0 folded to one key, negative values bit-flipped) — and ordered by
// a stable 8-bit LSD radix pass above the insertion threshold. Null rows keep
// their input order and are placed first or last by `nulls_last`; descending
// complements the key, so ties stay in input order.

///|
const INSERTION_LIMIT : Int32 = 64

///|
const SIGN_BIT : UInt64 = 0x8000_0000_0000_0000UL

///|
const F64_NAN_KEY : UInt64 = 0xFFF8_0000_0000_0000UL

///|
const BYTE_MASK : UInt64 = 0xFFUL

///|
/// The ascending `UInt64` key of one finite or infinite `Double`: ±0 folds
/// to one key, negatives bit-flip and positives flip their sign bit, and
/// every NaN maps to one key past `+inf`.
fn f64_order_key(x : Double) -> UInt64 {
  if x.is_nan() {
    F64_NAN_KEY
  } else if x == 0.0 {
    SIGN_BIT
  } else {
    let bits = x.reinterpret_as_uint64()
    if (bits & SIGN_BIT) != 0UL {
      bits.lnot()
    } else {
      bits ^ SIGN_BIT
    }
  }
}

///|
/// Stable insertion sort of the first `m` `(key, index)` pairs.
fn insertion_sort_pairs(
  keys : Array[UInt64],
  idx : Array[Int32],
  m : Int32,
) -> Unit {
  let mut i = 1
  while i < m {
    let key = keys.unsafe_get(i)
    let row = idx.unsafe_get(i)
    let mut j = i
    while j > 0 && keys.unsafe_get(j - 1) > key {
      keys.unsafe_set(j, keys.unsafe_get(j - 1))
      idx.unsafe_set(j, idx.unsafe_get(j - 1))
      j = j - 1
    }
    keys.unsafe_set(j, key)
    idx.unsafe_set(j, row)
    i = i + 1
  }
}

///|
/// Stable 8-bit LSD radix sort of the first `m` `(key, index)` pairs in
/// place. Every pass scatters to the alternate buffers and swaps roles, so
/// after the eight passes the sorted pairs are back in `keys` / `idx`.

///|
/// One byte bucket of a key at the given bit shift.
fn radix_bucket(
  key : UInt64,
  shift : Int32,
) -> Int32 where {
  proof_ensure: res => radix_bucket_bound(res),
} {
  ((key >> shift) & BYTE_MASK).to_int()
}

///|
fn radix_sort_pairs(
  keys : Array[UInt64],
  idx : Array[Int32],
  m : Int32,
) -> Unit {
  let dst_idx = Array::make(m, 0)
  let dst_keys = Array::make(m, 0UL)
  let counts = Array::make(256, 0)
  let mut src_idx = idx
  let mut src_keys = keys
  let mut out_idx = dst_idx
  let mut out_keys = dst_keys
  for pass in 0..<8 {
    let shift = pass * 8
    for bucket in 0..<256 {
      counts.unsafe_set(bucket, 0)
    }
    for i in 0..<m {
      let key = src_keys.unsafe_get(i)
      let bucket = radix_bucket(key, shift)
      counts.unsafe_set(bucket, counts.unsafe_get(bucket) + 1)
    }
    let mut sum = 0
    for bucket in 0..<256 {
      let c = counts.unsafe_get(bucket)
      counts.unsafe_set(bucket, sum)
      sum = sum + c
    }
    for i in 0..<m {
      let key = src_keys.unsafe_get(i)
      let bucket = radix_bucket(key, shift)
      let pos = counts.unsafe_get(bucket)
      counts.unsafe_set(bucket, pos + 1)
      out_idx.unsafe_set(pos, src_idx.unsafe_get(i))
      out_keys.unsafe_set(pos, key)
    }
    let swap_idx = src_idx
    src_idx = out_idx
    out_idx = swap_idx
    let swap_keys = src_keys
    src_keys = out_keys
    out_keys = swap_keys
  }
}

///|
/// Sort the non-null row indices by their ascending `key_at` key (complement
/// when descending), then place the null row indices first or last in their
/// input order. Stable: equal keys keep input order.
fn sort_by_u64_key(
  n : Int32,
  valid : @buffer.Bitmap,
  descending : Bool,
  nulls_last : Bool,
  key_at : (Int32) -> UInt64,
) -> Array[Int32] {
  let idx = Array::make(n, 0)
  let keys = Array::make(n, 0UL)
  let mut m = 0
  for i in 0..<n {
    if @buffer.Bitmap::is_valid_total(valid, i) {
      let base = key_at(i)
      let key = if descending { base.lnot() } else { base }
      idx.unsafe_set(m, i)
      keys.unsafe_set(m, key)
      m = m + 1
    }
  }
  if m <= INSERTION_LIMIT {
    insertion_sort_pairs(keys, idx, m)
  } else {
    radix_sort_pairs(keys, idx, m)
  }
  let out = Array::make(n, 0)
  let mut pos = 0
  if !nulls_last {
    for i in 0..<n {
      if !@buffer.Bitmap::is_valid_total(valid, i) {
        out.unsafe_set(pos, i)
        pos = pos + 1
      }
    }
  }
  for k in 0..<m {
    out.unsafe_set(pos, idx.unsafe_get(k))
    pos = pos + 1
  }
  if nulls_last {
    for i in 0..<n {
      if !@buffer.Bitmap::is_valid_total(valid, i) {
        out.unsafe_set(pos, i)
        pos = pos + 1
      }
    }
  }
  out
}

///|
/// Stable reorder of an existing row permutation by one 64-bit-keyed column:
/// the valid rows are sorted by their complemented-when-descending `key_at`
/// key and the null rows keep their relative order before or after them per
/// `nulls_last`. Chaining passes from the last key of a multi-key sort to the
/// first yields the stable lexicographic order of the key list.
fn sort_order_by_u64_key(
  order : Array[Int32],
  valid : @buffer.Bitmap,
  descending : Bool,
  nulls_last : Bool,
  key_at : (Int32) -> UInt64,
) -> Array[Int32] {
  let n = order.length()
  let idx = Array::make(n, 0)
  let keys = Array::make(n, 0UL)
  let mut m = 0
  for p in 0..<n {
    let row = order.unsafe_get(p)
    if @buffer.Bitmap::is_valid_total(valid, row) {
      let base = key_at(row)
      idx.unsafe_set(m, row)
      keys.unsafe_set(m, if descending { base.lnot() } else { base })
      m = m + 1
    }
  }
  if m <= INSERTION_LIMIT {
    insertion_sort_pairs(keys, idx, m)
  } else {
    radix_sort_pairs(keys, idx, m)
  }
  let out = Array::make(n, 0)
  let mut pos = 0
  if !nulls_last {
    for p in 0..<n {
      let row = order.unsafe_get(p)
      if !@buffer.Bitmap::is_valid_total(valid, row) {
        out.unsafe_set(pos, row)
        pos = pos + 1
      }
    }
  }
  for k in 0..<m {
    out.unsafe_set(pos, idx.unsafe_get(k))
    pos = pos + 1
  }
  if nulls_last {
    for p in 0..<n {
      let row = order.unsafe_get(p)
      if !@buffer.Bitmap::is_valid_total(valid, row) {
        out.unsafe_set(pos, row)
        pos = pos + 1
      }
    }
  }
  out
}

///|
/// One stable pass of a multi-key sort over an `Int64`-backed key (Int and
/// the day / instant / duration riders), reordering `order` under the key's
/// direction and null placement.
pub fn sort_order_i64_indices(
  order : Array[Int32],
  data : ArrayView[Int64],
  valid : @buffer.Bitmap,
  descending : Bool,
  nulls_last : Bool,
) -> Array[Int32] {
  sort_order_by_u64_key(order, valid, descending, nulls_last, row => {
    data.unsafe_get(row).reinterpret_as_uint64() ^ SIGN_BIT
  })
}

///|
/// One stable pass of a multi-key sort over a `Double` key (the IEEE total
/// order), reordering `order` under the key's direction and null placement.
pub fn sort_order_f64_indices(
  order : Array[Int32],
  data : ArrayView[Double],
  valid : @buffer.Bitmap,
  descending : Bool,
  nulls_last : Bool,
) -> Array[Int32] {
  sort_order_by_u64_key(order, valid, descending, nulls_last, row => {
    f64_order_key(data.unsafe_get(row))
  })
}

///|
/// One stable pass of a multi-key sort over a `Bool` key (`false < true`),
/// reordering `order` under the key's direction and null placement.
pub fn sort_order_bool_indices(
  order : Array[Int32],
  data : ArrayView[Bool],
  valid : @buffer.Bitmap,
  descending : Bool,
  nulls_last : Bool,
) -> Array[Int32] {
  sort_order_by_u64_key(order, valid, descending, nulls_last, row => {
    if data.unsafe_get(row) {
      1UL
    } else {
      0UL
    }
  })
}

///|
/// One stable pass of a multi-key sort over a dictionary-encoded key: each
/// row's key is its code's dense ascending rank, reordering `order` under the
/// key's direction and null placement.
pub fn sort_order_dictionary_indices(
  order : Array[Int32],
  codes : ArrayView[Int32],
  rank_of_code : ArrayView[Int32],
  valid : @buffer.Bitmap,
  descending : Bool,
  nulls_last : Bool,
) -> Array[Int32] {
  sort_order_by_u64_key(order, valid, descending, nulls_last, row => {
    rank_of_code.unsafe_get(codes.unsafe_get(row)).to_uint64()
  })
}

///|
/// Stable permutation of an `Int64`-backed column (Int and the day / instant
/// / duration riders) under the column's direction and null placement.
pub fn sort_i64_indices(
  data : ArrayView[Int64],
  valid : @buffer.Bitmap,
  descending : Bool,
  nulls_last : Bool,
) -> Array[Int32] {
  sort_by_u64_key(data.length(), valid, descending, nulls_last, i => {
    data.unsafe_get(i).reinterpret_as_uint64() ^ SIGN_BIT
  })
}

///|
/// Stable permutation of a `Double` column under the IEEE total order
/// (`NaN` past every value, ±0 equal), the column's direction and null
/// placement.
pub fn sort_f64_indices(
  data : ArrayView[Double],
  valid : @buffer.Bitmap,
  descending : Bool,
  nulls_last : Bool,
) -> Array[Int32] {
  sort_by_u64_key(data.length(), valid, descending, nulls_last, i => {
    f64_order_key(data.unsafe_get(i))
  })
}

///|
/// Stable permutation of a `Bool` column (`false < true`), the column's
/// direction and null placement.
pub fn sort_bool_indices(
  data : ArrayView[Bool],
  valid : @buffer.Bitmap,
  descending : Bool,
  nulls_last : Bool,
) -> Array[Int32] {
  sort_by_u64_key(data.length(), valid, descending, nulls_last, i => {
    if data.unsafe_get(i) {
      1UL
    } else {
      0UL
    }
  })
}
