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
