// V128 16-byte control-byte matching for the row table (`wasm`, `native`).
//
// `offset` is a group-aligned index in `ctrl` (a multiple of 16, within the
// padded control array), so the 16-byte load is always in bounds.

///|
/// Bitmask of the 16 control bytes at `ctrl[offset .. offset + 16)` equal to
/// the 7-bit `h2` tag.
#inline
fn match_h2_16(ctrl : FixedArray[Byte], offset : Int32, h2 : Byte) -> UInt32 {
  let group = @simd.v128_load(ctrl, offset)
  let tag = @simd.i8x16_splat(h2)
  @simd.i8x16_bitmask(@simd.i8x16_eq(group, tag)).reinterpret_as_uint()
}

///|
/// Bitmask of the 16 control bytes at `ctrl[offset .. offset + 16)` equal to
/// the empty marker.
#inline
fn match_empty_16(ctrl : FixedArray[Byte], offset : Int32) -> UInt32 {
  let group = @simd.v128_load(ctrl, offset)
  let empty = @simd.i8x16_splat(CTRL_EMPTY)
  @simd.i8x16_bitmask(@simd.i8x16_eq(group, empty)).reinterpret_as_uint()
}
