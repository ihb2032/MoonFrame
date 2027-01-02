// Row selection shared by the frame verbs that keep rows by validity
// alone: the intersection of every gating column's validity bitmap, read
// straight off the bitmaps instead of materialising a boolean mask per
// column.

///|
/// The row indices present in every gating column, in ascending order —
/// the shared intersection behind a null-dropping row set. Each column's
/// validity bitmap is read through the total bit probe, so a `Numeric`
/// column (all valid, no words) and a `Constant` (all valid or all null)
/// cost no more than a sparse one, and no intermediate mask array is
/// built. `rows` is the frame's row count, which an `N`-row, no-column
/// frame keeps on its own: with no gating column every row passes.
pub fn all_valid_rows(columns : Array[Series], rows : Int32) -> Array[Int32] {
  let bitmaps : Array[@buffer.Bitmap] = columns.map(c => c.storage().validity())
  let kept : Array[Int32] = []
  for r in 0..<rows {
    let mut present = true
    for bitmap in bitmaps {
      if !@buffer.Bitmap::is_valid_total(bitmap, r) {
        present = false
        break
      }
    }
    if present {
      kept.push(r)
    }
  }
  kept
}
