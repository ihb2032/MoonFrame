///|
/// How many values one block of the format's bit packer holds.
const PACK_CHUNK : Int32 = 1024

///|
/// Where the format's bit packer puts the `row`-th field of a lane: the
/// eighth of the block it lands in, by the packer's own order.
fn fl_order(eighth : Int32) -> Int32 {
  match eighth {
    1 => 4
    2 => 2
    3 => 6
    4 => 1
    5 => 5
    6 => 3
    7 => 7
    _ => 0
  }
}

///|
/// One block of the format's bit packing, read into its 1024 values. The
/// values are `packed_bits` bits each — fewer than a word holds —, in
/// words of `width` bytes, the uncompressed width of a value, from `at`:
/// for each lane, the values are the successive fields of that lane's own
/// words, taken in turn, and the `row`-th field of lane `lane` is the
/// value at the permuted place `fl_order(row / 8) * 16 + (row % 8) * 128
/// + lane`. The caller has bounded the words: `1024 * packed_bits /
/// (width * 8)` of them.
fn lane_unpack(
  bytes : Bytes,
  at : Int32,
  packed_bits : Int32,
  width : Int32,
  block : Array[UInt64],
) -> Unit {
  let word_bits = width * 8
  let lanes = PACK_CHUNK / word_bits
  let word_count = PACK_CHUNK * packed_bits / word_bits
  let mask = low_mask(packed_bits)
  let words : Array[UInt64] = []
  for i = 0; i < word_count; i = i + 1 {
    words.push(uint_at(bytes, at + i * width, width))
  }
  for lane = 0; lane < lanes; lane = lane + 1 {
    let mut bit = 0
    for row = 0; row < word_bits; row = row + 1 {
      let word = bit / word_bits
      let shift = bit % word_bits
      let low = words[lanes * word + lane] >> shift
      let value = if word_bits - shift >= packed_bits {
        low & mask
      } else {
        // The field runs past this word: its high bits open the lane's
        // next word.
        let have = word_bits - shift
        (low | (words[lanes * (word + 1) + lane] << have)) & mask
      }
      block[fl_order(row / 8) * 16 + row % 8 * 128 + lane] = value
      bit = bit + packed_bits
    }
  }
}

///|
/// The mask that keeps the low `bits` bits of a word.
fn low_mask(bits : Int32) -> UInt64 {
  if bits >= 64 {
    0xFFFFFFFFFFFFFFFFUL
  } else {
    (1UL << bits) - 1UL
  }
}

///|
/// A block decoded by `lane_unpack`, masked to `bits` per value, written
/// into `out`.
fn unpack_block(
  bytes : Bytes,
  at : Int32,
  packed_bits : Int32,
  bits : Int32,
  width : Int32,
  take : Int32,
  out : Array[Byte],
  put : Int32,
) -> Unit {
  if packed_bits == bits {
    // As wide as its values: stored as they are, in the permuted order.
    let block : Array[UInt64] = []
    for i = 0; i < PACK_CHUNK; i = i + 1 {
      block.push(uint_at(bytes, at + i * width, width))
    }
    let mask = low_mask(bits)
    for i = 0; i < take; i = i + 1 {
      put_uint(out, put + i * width, width, block[i] & mask)
    }
    return
  }
  let block = Array::make(PACK_CHUNK, 0UL)
  lane_unpack(bytes, at, packed_bits, width, block)
  let mask = low_mask(bits)
  for i = 0; i < take; i = i + 1 {
    put_uint(out, put + i * width, width, block[i] & mask)
  }
}

///|
/// The inline bit packing: block by block, each a word of `width` bytes
/// naming how many bits each of its values takes, then the packed block —
/// none at all when that is zero. `count` values are read, each a word of
/// `width` bytes in `out`; a block that names more bits than a value
/// holds, a block that ends before its bytes, and bytes past the last
/// block are refused.
fn unpack_inline(
  bytes : Bytes,
  bits : Int32,
  width : Int32,
  count : Int32,
  out : Array[Byte],
) -> Unit raise @types.DataError {
  let mut at = 0
  let mut done = 0
  while done < count {
    if bytes.length() - at < width {
      raise malformed("a bit-packed block that ends before its last chunk")
    }
    let packed = uint_at(bytes, at, width)
    at = at + width
    if packed > bits.to_uint64() {
      raise malformed(
        "a bit-packed chunk of \{packed} bits for values of \{bits}",
      )
    }
    let take = if count - done < PACK_CHUNK { count - done } else { PACK_CHUNK }
    let packed_bits = packed.to_int()
    if packed_bits == 0 {
      // Every value zero: no packed bytes follow the width.
      done = done + take
      continue
    }
    let need = packed_bits * PACK_CHUNK / 8
    if bytes.length() - at < need {
      raise malformed("a bit-packed chunk that ends before its last value")
    }
    unpack_block(bytes, at, packed_bits, bits, width, take, out, done * width)
    at = at + need
    done = done + take
  }
  if at != bytes.length() {
    raise malformed(
      "a bit-packed block with \{bytes.length() - at} bytes past its last chunk",
    )
  }
}

///|
/// The out-of-line bit packing: every value `packed_bits` bits, block by
/// block, each block `1024 * packed_bits` bits. The tail past the whole
/// blocks is stored raw — one word per value — or as a padded last block;
/// which one is told by the buffer's length. Values as wide as their
/// words are stored as they are.
fn unpack_out_of_line(
  bytes : Bytes,
  bits : Int32,
  packed_bits : Int32,
  width : Int32,
  count : Int32,
  out : Array[Byte],
) -> Unit raise @types.DataError {
  let word_bits = width * 8
  let word_count = PACK_CHUNK * packed_bits / word_bits
  let whole = count / PACK_CHUNK
  let tail = count % PACK_CHUNK
  let padded = (whole + (if tail > 0 { 1 } else { 0 })) * word_count
  let plain = whole * word_count + tail
  let words = bytes.length() / width
  if words != padded && words != plain {
    raise malformed(
      "an out-of-line bit-packed block of \{words} words for \{count} values",
    )
  }
  if packed_bits == 0 {
    return
  }
  if packed_bits == bits {
    // Each value one word, in the permuted order of its block.
    for i = 0; i < count; i = i + 1 {
      put_uint(out, i * width, width, uint_at(bytes, i * width, width))
    }
    return
  }
  for chunk = 0; chunk < whole; chunk = chunk + 1 {
    unpack_block(
      bytes,
      chunk * word_count * width,
      packed_bits,
      bits,
      width,
      PACK_CHUNK,
      out,
      chunk * PACK_CHUNK * width,
    )
  }
  if tail > 0 {
    if words == plain {
      // The raw tail: one word per value.
      let start = whole * word_count * width
      for i = 0; i < tail; i = i + 1 {
        put_uint(
          out,
          (whole * PACK_CHUNK + i) * width,
          width,
          uint_at(bytes, start + i * width, width),
        )
      }
    } else {
      unpack_block(
        bytes,
        whole * word_count * width,
        packed_bits,
        bits,
        width,
        tail,
        out,
        whole * PACK_CHUNK * width,
      )
    }
  }
}
