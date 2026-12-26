///|
/// Stable permutation of a dictionary-encoded column: each row's key is its
/// code's dense ascending rank in the value set (`rank_of_code`), so the
/// common per-row pass sorts small integer keys through the numeric radix
/// instead of comparing dictionary values per row. `descending` complements
/// the rank and `nulls_last` places null slots, matching `sort_i64_indices`;
/// equal ranks (duplicate dictionary values) keep input order.
pub fn sort_dictionary_indices(
  codes : ArrayView[Int32],
  rank_of_code : ArrayView[Int32],
  valid : @buffer.Bitmap,
  descending : Bool,
  nulls_last : Bool,
) -> Array[Int32] {
  let n = codes.length()
  let keys : Array[Int64] = Array::make(n, 0L)
  for i in 0..<n {
    if @buffer.Bitmap::is_valid_total(valid, i) {
      keys.unsafe_set(
        i,
        rank_of_code.unsafe_get(codes.unsafe_get(i)).to_int64(),
      )
    }
  }
  sort_i64_indices(keys.exact_view(), valid, descending, nulls_last)
}
