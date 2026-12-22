///|
/// Compact row selection over a source frame: every row (`All(len)`), a
/// contiguous window (`Slice(start, len)`), or an explicit ordered index list
/// (`Indices(FixedArray[Int32])`). Consecutive filters narrow a selection in
/// place instead of materialising a gathered intermediate frame; the row map
/// materialises only at the gather boundary (`to_indices` /
/// `ColumnStorage::gather_selection`), and an explicit `Indices` list stays a
/// zero-copy view.
pub(all) enum SelectionVector {
  All(Int32)
  Slice(Int32, Int32)
  Indices(FixedArray[Int32])
}

///|
/// Number of selected rows. `All` / `Slice` clamp a negative count to 0;
/// `Indices` reports its list length.
pub fn SelectionVector::len(self : SelectionVector) -> Int32 {
  match self {
    All(n) => if n < 0 { 0 } else { n }
    Slice(_, len) => if len < 0 { 0 } else { len }
    Indices(indices) => indices.length()
  }
}

///|
/// `true` when the selection holds no rows.
pub fn SelectionVector::is_empty(self : SelectionVector) -> Bool {
  self.len() == 0
}

///|
/// The source row indices this selection reads, in selection order, as a
/// read-only view. `Indices` returns its own storage without copying; `All`
/// and `Slice` materialise a fresh fixed array once and view it. A negative
/// `start` clamps to 0 and a negative length clamps to an empty selection.
pub fn SelectionVector::to_indices(self : SelectionVector) -> ArrayView[Int32] {
  match self {
    Indices(indices) => indices.exact_view()
    All(n) => {
      let count = if n < 0 { 0 } else { n }
      let out = FixedArray::make(count, 0)
      for i in 0..<count {
        out.unsafe_set(i, i)
      }
      out.exact_view()
    }
    Slice(start, len) => {
      let count = if len < 0 { 0 } else { len }
      let first = if start < 0 { 0 } else { start }
      let out = FixedArray::make(count, 0)
      for i in 0..<count {
        out.unsafe_set(i, first + i)
      }
      out.exact_view()
    }
  }
}

///|
/// Narrow this selection by relative positions `positions` (indices into the
/// current selection, in the order produced by a predicate mask). Out-of-range
/// or negative positions are ignored; duplicates and non-ascending order are
/// preserved in the mapped source rows.
///
/// Whole-selection identity keeps the source shape (`Indices` / `All` /
/// `Slice`), a contiguous valid run becomes a single `Slice`, and any other
/// pattern materialises one `Indices` list. This is the primitive consecutive
/// filters use to narrow a row set without gathering a frame between them.
pub fn SelectionVector::narrow(
  self : SelectionVector,
  positions : ArrayView[Int32],
) -> SelectionVector {
  let n = self.len()
  let m = positions.length()
  if m == 0 {
    return Slice(0, 0)
  }
  let mut count = 0
  let mut first = 0
  let mut identity = true
  let mut contiguous = true
  for k in 0..<m {
    let p = positions[k]
    if p >= 0 && p < n {
      if count == 0 {
        first = p
      }
      if p != first + count {
        contiguous = false
      }
      if p != k {
        identity = false
      }
      count = count + 1
    } else {
      identity = false
      contiguous = false
    }
  }
  if count == 0 {
    return Slice(0, 0)
  }
  if identity {
    match self {
      All(len) => if m == len { All(len) } else { Slice(0, m) }
      Slice(start, _) => Slice(start, m)
      Indices(indices) =>
        if m == indices.length() {
          Indices(indices)
        } else {
          let out = FixedArray::make(m, 0)
          for k in 0..<m {
            out.unsafe_set(k, indices[k])
          }
          Indices(out)
        }
    }
  } else if contiguous {
    match self {
      All(_) => Slice(first, m)
      Slice(start, _) => Slice(start + first, m)
      Indices(indices) => {
        let out = FixedArray::make(m, 0)
        for k in 0..<m {
          out.unsafe_set(k, indices[first + k])
        }
        Indices(out)
      }
    }
  } else {
    let out = FixedArray::make(count, 0)
    let mut at = 0
    for k in 0..<m {
      let p = positions[k]
      if p >= 0 && p < n {
        let mapped = match self {
          All(_) => p
          Slice(start, _) => start + p
          Indices(indices) => indices[p]
        }
        out.unsafe_set(at, mapped)
        at = at + 1
      }
    }
    Indices(out)
  }
}
