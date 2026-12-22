///|
/// SoA group member chains: three flat `FixedArray[Int32]` arrays (`head`,
/// `tail`, `next`) replace one `Array[Int32]` per group, so any group count
/// costs three allocations and no per-group heap objects. Groups preserve
/// first-appearance order and each group's rows stay in ascending row order.
pub struct GroupIndex {
  priv nrows : Int32
  priv ngroups : Int32
  priv head : FixedArray[Int32]
  priv tail : FixedArray[Int32]
  priv next : FixedArray[Int32]
}

///|
/// Build the member chains from each row's group id (`group_of[row]` must lie
/// in `[0, ngroups)`; an out-of-range id leaves the row out of every chain)
/// and the group count — groups with no rows keep an empty (`-1`) head/tail.
pub fn GroupIndex::build(
  group_of : ArrayView[Int32],
  ngroups : Int32,
) -> GroupIndex {
  let nrows = group_of.length()
  let ng = if ngroups < 0 { 0 } else { ngroups }
  let head = FixedArray::make(ng, -1)
  let tail = FixedArray::make(ng, -1)
  let next = FixedArray::make(nrows, -1)
  for row in 0..<nrows {
    let gid = group_of[row]
    if gid >= 0 && gid < ng {
      let last = tail.unsafe_get(gid)
      if last < 0 {
        head.unsafe_set(gid, row)
      } else {
        next.unsafe_set(last, row)
      }
      tail.unsafe_set(gid, row)
    }
  }
  { nrows, ngroups: ng, head, tail, next, }
}

///|
/// Number of rows covered by the chains.
pub fn GroupIndex::nrows(self : GroupIndex) -> Int32 {
  self.nrows
}

///|
/// Number of groups (empty groups included).
pub fn GroupIndex::ngroups(self : GroupIndex) -> Int32 {
  self.ngroups
}

///|
/// First row of group `gid`, or `-1` when the group is empty or out of range.
pub fn GroupIndex::head(self : GroupIndex, gid : Int32) -> Int32 {
  if gid >= 0 && gid < self.ngroups {
    self.head.unsafe_get(gid)
  } else {
    -1
  }
}

///|
/// Last row of group `gid`, or `-1` when the group is empty or out of range.
pub fn GroupIndex::tail(self : GroupIndex, gid : Int32) -> Int32 {
  if gid >= 0 && gid < self.ngroups {
    self.tail.unsafe_get(gid)
  } else {
    -1
  }
}

///|
/// The next row in the same group after `row`, or `-1` at the end of the
/// chain or outside `[0, nrows)`.
pub fn GroupIndex::next_row(self : GroupIndex, row : Int32) -> Int32 {
  if row >= 0 && row < self.nrows {
    self.next.unsafe_get(row)
  } else {
    -1
  }
}
