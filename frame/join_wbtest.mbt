// Whitebox guard for the one `JoinOptions` state the public constructors make
// unspellable. `on` and `left_on` / `right_on` are mutually exclusive, and
// since `JoinOptions::on` / `left_on` / `cross` each fill exactly one key
// shape — the fields being private outside `frame` — no caller can hand the
// join both. The defensive check in `join_key_exprs` stays anyway, because a
// future in-package builder could reintroduce the state; it is reachable only
// from here, through a record literal.

///|
test "join rejects options carrying both `on` and `left_on` / `right_on`" {
  let left = DataFrame::DataFrame([Series::from_ints("k", [1])])
  let right = DataFrame::DataFrame([Series::from_ints("k", [1])])
  let both = JoinOptions::{
    on: [@expr.col("k")],
    left_on: [@expr.col("k")],
    right_on: [@expr.col("k")],
    how: Inner,
    suffix: "_right",
    coalesce: None,
  }
  assert_true(
    (Ok(left.join(right, both)) catch { e => Err(e) })
    is Err(@types.DataError::InvalidOperation(_)),
  )
}

///|
test "join probe reports a filtered row the table still lacks" {
  // A Bloom false positive would admit a row whose probe then misses the
  // table; the filtered probe path answers false without filling the group.
  let keys = Series::from_ints("k", [0L, 100000L])
  let table = @rowhash.RowTable::build([keys], 2)
  let index = table.group_index()
  let probe = Series::from_ints("k", [50000L])
  let hashes = @rowhash.row_hashes([probe], 1)
  let filter = Some({ allowed: FixedArray::make(1, true), hashes, })
  let buf : Array[Int32] = []
  assert_false(probe_group_filtered(table, index, [probe], 0, buf, filter))
}
