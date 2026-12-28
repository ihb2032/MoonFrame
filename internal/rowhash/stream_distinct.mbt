// Per-group distinct-value bookkeeping shared by the streaming `n_unique`
// and `mode` accumulators: a canonical (group, cell) key built on the
// rowhash key normalization — every NaN one bucket, ±0 folded, decimals
// compared by canonical key parts, nested cells recursively — plus the
// first-occurrence bookkeeping `mode` reads.

///|
/// One (group, cell) pair under the canonical cell key normalization.
/// Equality and hashing go through `scalar_key_equal` / `scalar_key_hash`,
/// so the bucket semantics match the canonical cell keys (every NaN is one
/// value, `-0.0` folds into `+0.0`, decimals compare canonical key parts,
/// nested cells recursively).
priv struct DistinctKey {
  gid : Int32
  cell : @types.Scalar
}

///|
impl Hash for DistinctKey with fn hash_combine(self, hasher) {
  hasher.combine_uint64(scalar_key_hash(self.cell))
  hasher.combine_int(self.gid)
}

///|
impl Hash for DistinctKey with fn hash(self) {
  @hash.mix64(scalar_key_hash(self.cell) ^ i32_key_bits(self.gid)).to_int()
}

///|
impl Eq for DistinctKey with fn equal(self, other) {
  self.gid == other.gid && scalar_key_equal(self.cell, other.cell)
}

///|
/// The per-key `mode` bookkeeping: how many rows share the key, the
/// group-local position of its first occurrence (`first_k`), and the cell
/// at that first occurrence — the value `mode` returns when the key wins.
/// The first-occurrence cell is kept because the later occurrences of a
/// folded key may carry another spelling (`-0.0` after `+0.0`, another NaN
/// payload), and `mode` answers the first-appearing spelling.
priv struct ModeEntry {
  count : Int64
  first_k : Int64
  cell : @types.Scalar
}
