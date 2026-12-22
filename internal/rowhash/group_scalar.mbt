// Scalar 16-byte control-byte matching for the row table (`wasm-gc`, `js`).

///|
/// Bitmask of the 16 control bytes at `ctrl[offset .. offset + 16)` equal to
/// the 7-bit `h2` tag.
fn match_h2_16(ctrl : FixedArray[Byte], offset : Int32, h2 : Byte) -> UInt32 {
  let mut mask : UInt32 = 0U
  for i in 0..<16 {
    if ctrl.unsafe_get(offset + i) == h2 {
      mask = mask | (1U << i)
    }
  }
  mask
}

///|
/// Bitmask of the 16 control bytes at `ctrl[offset .. offset + 16)` equal to
/// the empty marker.
fn match_empty_16(ctrl : FixedArray[Byte], offset : Int32) -> UInt32 {
  let mut mask : UInt32 = 0U
  for i in 0..<16 {
    if ctrl.unsafe_get(offset + i) == CTRL_EMPTY {
      mask = mask | (1U << i)
    }
  }
  mask
}
