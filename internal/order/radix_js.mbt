// On `js`, `UInt64` arithmetic is BigInt-backed; the 64-bit radix key path
// is slower there than the comparator merge sort, so the typed entry points
// delegate to the stable index sort with a direct buffer comparator. Null
// placement and descending follow the same rules as the radix path.

///|
fn js_compare_missing(
  mi : Bool,
  mj : Bool,
  nulls_last : Bool,
  descending : Bool,
  raw : Int32,
) -> Int32 {
  if mi {
    if mj {
      0
    } else if nulls_last {
      1
    } else {
      -1
    }
  } else if mj {
    if nulls_last {
      -1
    } else {
      1
    }
  } else if descending {
    -raw
  } else {
    raw
  }
}

///|
/// Stable permutation of an `Int64` column on `js`.
pub fn sort_i64_indices(
  data : ArrayView[Int64],
  valid : @buffer.Bitmap,
  descending : Bool,
  nulls_last : Bool,
) -> Array[Int32] {
  stable_mergesort_indices(data.length(), (i, j) => {
    let mi = !@buffer.Bitmap::is_valid_total(valid, i)
    let mj = !@buffer.Bitmap::is_valid_total(valid, j)
    let raw = if mi || mj {
      0
    } else {
      let a = data.unsafe_get(i)
      let b = data.unsafe_get(j)
      if a < b {
        -1
      } else if a > b {
        1
      } else {
        0
      }
    }
    js_compare_missing(mi, mj, nulls_last, descending, raw)
  })
}

///|
/// Stable permutation of a `Double` column on `js` under the IEEE total
/// order (`NaN` past every value, ±0 equal).
pub fn sort_f64_indices(
  data : ArrayView[Double],
  valid : @buffer.Bitmap,
  descending : Bool,
  nulls_last : Bool,
) -> Array[Int32] {
  stable_mergesort_indices(data.length(), (i, j) => {
    let mi = !@buffer.Bitmap::is_valid_total(valid, i)
    let mj = !@buffer.Bitmap::is_valid_total(valid, j)
    let raw = if mi || mj {
      0
    } else {
      let a = data.unsafe_get(i)
      let b = data.unsafe_get(j)
      if a.is_nan() {
        if b.is_nan() {
          0
        } else {
          1
        }
      } else if b.is_nan() {
        -1
      } else if a < b {
        -1
      } else if a > b {
        1
      } else {
        0
      }
    }
    js_compare_missing(mi, mj, nulls_last, descending, raw)
  })
}

///|
/// Stable permutation of a `Bool` column on `js` (`false < true`).
pub fn sort_bool_indices(
  data : ArrayView[Bool],
  valid : @buffer.Bitmap,
  descending : Bool,
  nulls_last : Bool,
) -> Array[Int32] {
  stable_mergesort_indices(data.length(), (i, j) => {
    let mi = !@buffer.Bitmap::is_valid_total(valid, i)
    let mj = !@buffer.Bitmap::is_valid_total(valid, j)
    let raw = if mi || mj {
      0
    } else {
      let a = data.unsafe_get(i)
      let b = data.unsafe_get(j)
      if !a && b {
        -1
      } else if a && !b {
        1
      } else {
        0
      }
    }
    js_compare_missing(mi, mj, nulls_last, descending, raw)
  })
}

///|
/// One stable reorder of `order` on `js`: the positions are merge-sorted by
/// `cmp` over their row indices and mapped back to the rows.
fn js_order_pass(
  order : Array[Int32],
  cmp : (Int32, Int32) -> Int32,
) -> Array[Int32] {
  let positions = stable_mergesort_indices(order.length(), (p, q) => {
    cmp(order.unsafe_get(p), order.unsafe_get(q))
  })
  positions.map(p => order.unsafe_get(p))
}

///|
/// The `js` multi-key pass comparator: null placement, direction and `raw`
/// over two rows, matching the radix path's `js_compare_missing` rules.
fn js_order_cmp(
  i : Int32,
  j : Int32,
  valid : @buffer.Bitmap,
  descending : Bool,
  nulls_last : Bool,
  raw : () -> Int32,
) -> Int32 {
  let mi = !@buffer.Bitmap::is_valid_total(valid, i)
  let mj = !@buffer.Bitmap::is_valid_total(valid, j)
  let r = if mi || mj { 0 } else { raw() }
  js_compare_missing(mi, mj, nulls_last, descending, r)
}

///|
/// One stable pass of a multi-key sort over an `Int64` key on `js`.
pub fn sort_order_i64_indices(
  order : Array[Int32],
  data : ArrayView[Int64],
  valid : @buffer.Bitmap,
  descending : Bool,
  nulls_last : Bool,
) -> Array[Int32] {
  js_order_pass(order, (i, j) => {
    js_order_cmp(i, j, valid, descending, nulls_last, () => {
      let a = data.unsafe_get(i)
      let b = data.unsafe_get(j)
      if a < b {
        -1
      } else if a > b {
        1
      } else {
        0
      }
    })
  })
}

///|
/// One stable pass of a multi-key sort over a `Double` key on `js`.
pub fn sort_order_f64_indices(
  order : Array[Int32],
  data : ArrayView[Double],
  valid : @buffer.Bitmap,
  descending : Bool,
  nulls_last : Bool,
) -> Array[Int32] {
  js_order_pass(order, (i, j) => {
    js_order_cmp(i, j, valid, descending, nulls_last, () => {
      let a = data.unsafe_get(i)
      let b = data.unsafe_get(j)
      if a.is_nan() {
        if b.is_nan() {
          0
        } else {
          1
        }
      } else if b.is_nan() {
        -1
      } else if a < b {
        -1
      } else if a > b {
        1
      } else {
        0
      }
    })
  })
}

///|
/// One stable pass of a multi-key sort over a `Bool` key on `js`.
pub fn sort_order_bool_indices(
  order : Array[Int32],
  data : ArrayView[Bool],
  valid : @buffer.Bitmap,
  descending : Bool,
  nulls_last : Bool,
) -> Array[Int32] {
  js_order_pass(order, (i, j) => {
    js_order_cmp(i, j, valid, descending, nulls_last, () => {
      let a = data.unsafe_get(i)
      let b = data.unsafe_get(j)
      if !a && b {
        -1
      } else if a && !b {
        1
      } else {
        0
      }
    })
  })
}

///|
/// One stable pass of a multi-key sort over a dictionary key on `js`.
pub fn sort_order_dictionary_indices(
  order : Array[Int32],
  codes : ArrayView[Int32],
  rank_of_code : ArrayView[Int32],
  valid : @buffer.Bitmap,
  descending : Bool,
  nulls_last : Bool,
) -> Array[Int32] {
  js_order_pass(order, (i, j) => {
    js_order_cmp(i, j, valid, descending, nulls_last, () => {
      let a = rank_of_code.unsafe_get(codes.unsafe_get(i))
      let b = rank_of_code.unsafe_get(codes.unsafe_get(j))
      if a < b {
        -1
      } else if a > b {
        1
      } else {
        0
      }
    })
  })
}
