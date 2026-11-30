///|
/// A decoded block of values: fixed-width ones — `bits` bits each, a whole
/// number of bytes or a single bit — in their bytes; or variable-width
/// ones, their bytes beside `count + 1` offsets into them.
priv enum Block {
  BFixed(Int32, Bytes)
  BVar(Bytes, Array[Int64])
}

///|
/// The zstd frame's magic number; the bit that follows it in the fifth
/// byte is reserved and clear in every frame.
const ZSTD_MAGIC : UInt64 = 0xFD2FB528UL

///|
/// A buffer inflated from under a general compression: the LZ4 block
/// format under a four-byte length, or a zstd frame — under an eight-byte
/// length, or bare when it opens with the frame's magic. A buffer that
/// does not inflate, or inflates past `MAX_INFLATED_BYTES`, is refused.
fn inflate(scheme : Scheme, data : Bytes) -> Bytes raise @types.DataError {
  match scheme {
    Lz4 =>
      if data.length() < 4 {
        raise malformed(
          "an LZ4 buffer of \{data.length()} bytes, shorter than its length",
        )
      } else {
        let declared = uint_at(data, 0, 4)
        if declared > MAX_INFLATED_BYTES.reinterpret_as_uint64() {
          raise malformed("an LZ4 buffer declaring \{declared} bytes")
        }
        let plain = @lz4.decompress_block(
          view(data, 4, data.length()),
          max_output=declared.to_int(),
        ) catch {
          _ => raise malformed("an LZ4 buffer that does not decompress")
        }
        if plain.length().to_int64() != declared.reinterpret_as_int64() {
          raise malformed(
            "an LZ4 buffer inflating to \{plain.length()} bytes for \{declared}",
          )
        }
        plain
      }
    Zstd =>
      if data.length() >= 8 &&
        uint_at(data, 0, 4) == ZSTD_MAGIC &&
        (data[4].to_uint() & 0x10U) == 0U {
        @zstd.decompress(data, max_output=MAX_INFLATED_BYTES.to_int()) catch {
          _ => raise malformed("a zstd buffer that does not decompress")
        }
      } else if data.length() < 8 {
        raise malformed(
          "a zstd buffer of \{data.length()} bytes, shorter than its length",
        )
      } else {
        let declared = uint_at(data, 0, 8)
        if declared > MAX_INFLATED_BYTES.reinterpret_as_uint64() {
          raise malformed("a zstd buffer declaring \{declared} bytes")
        }
        let plain = @zstd.decompress(
          view(data, 8, data.length()),
          max_output=MAX_INFLATED_BYTES.to_int(),
        ) catch {
          _ => raise malformed("a zstd buffer that does not decompress")
        }
        if plain.length().to_int64() != declared.reinterpret_as_int64() {
          raise malformed(
            "a zstd buffer inflating to \{plain.length()} bytes for \{declared}",
          )
        }
        plain
      }
  }
}

///|
/// The bytes under an optional general compression.
fn inflate_opt(scheme : Scheme?, data : Bytes) -> Bytes raise @types.DataError {
  match scheme {
    None => data
    Some(scheme) => inflate(scheme, data)
  }
}

///|
/// The block a buffer holds under an encoding in a whole-buffer context —
/// a level stream, a dictionary's values, a full-zip page's value — for
/// `count` values; `width` is the byte width of one value, which a
/// constant encoding needs and the others say themselves. An encoding that
/// only a mini-block's chunk spells is refused by name.
fn decode_block(
  enc : Enc,
  data : Bytes,
  count : Int32,
  width : Int32,
) -> Block raise @types.DataError {
  if count < 0 {
    raise malformed("a block of \{count} values")
  }
  match enc {
    ERefused(what) =>
      raise cannot_carry("\{what}, which this reader does not decode")
    EFlat(bits, scheme) => {
      let bytes = inflate_opt(scheme, data)
      if bits % 8 == 0 || bits == 1 {
        let need = if bits == 1 { (count + 7) / 8 } else { count * (bits / 8) }
        if bytes.length() < need {
          raise malformed(
            "a flat block of \{bytes.length()} bytes for \{count} values of \{bits} bits",
          )
        }
        BFixed(bits, bytes)
      } else {
        raise cannot_carry(
          "a flat encoding of \{bits} bits per value outside a bit-packing, which this reader does not decode",
        )
      }
    }
    EConstant(value) => {
      // The constant's bytes are as wide as a value when the caller does
      // not say the width itself.
      let cell = match value {
        Some(value) => value
        None =>
          if width <= 0 {
            raise cannot_carry(
              "a constant encoding of no value where the width of a value is unknown",
            )
          } else {
            Bytes::make(width, b'\x00')
          }
      }
      if width > 0 && cell.length() != width {
        raise malformed(
          "a constant of \{cell.length()} bytes for a value of \{width}",
        )
      }
      let width = cell.length()
      if width <= 0 {
        raise malformed("a constant encoding with an empty value")
      }
      let out = Array::make(count * width, b'\x00')
      for i = 0; i < count; i = i + 1 {
        copy_bytes(cell, 0, out, i * width, width)
      }
      BFixed(width * 8, Bytes::from_array(out))
    }
    EVariable(offsets, scheme) => {
      // A whole buffer: the width of its offsets and where its bytes start
      // — then the offsets, one more than the values and counted from where
      // the bytes start —, and the bytes. An older header spelled the width
      // in one byte and the count of values beside it; the two are told
      // apart by the three bytes the newer one keeps zero.
      let bytes = inflate_opt(scheme, data)
      if bytes.length() < 4 {
        raise malformed("a variable-width block of \{bytes.length()} bytes")
      }
      let old = bytes[1] != b'\x00' ||
        bytes[2] != b'\x00' ||
        bytes[3] != b'\x00'
      let header : (Int32, Int64, Int32) = if old {
        match bytes[0].to_uint() {
          32U =>
            if bytes.length() < 9 {
              raise malformed("a variable-width block shorter than its header")
            } else {
              (32, uint_at(bytes, 5, 4).reinterpret_as_int64(), 9)
            }
          64U =>
            if bytes.length() < 17 {
              raise malformed("a variable-width block shorter than its header")
            } else {
              (64, uint_at(bytes, 9, 8).reinterpret_as_int64(), 17)
            }
          bits =>
            raise cannot_carry(
              "a variable-width block of \{bits}-bit offsets in the older header",
            )
        }
      } else {
        match uint_at(bytes, 0, 4) {
          32UL =>
            if bytes.length() < 8 {
              raise malformed("a variable-width block shorter than its header")
            } else {
              (32, uint_at(bytes, 4, 4).reinterpret_as_int64(), 8)
            }
          64UL =>
            if bytes.length() < 16 {
              raise malformed("a variable-width block shorter than its header")
            } else {
              // Four bytes kept zero, then where the bytes start.
              (64, uint_at(bytes, 8, 8).reinterpret_as_int64(), 16)
            }
          bits =>
            raise cannot_carry("a variable-width block of \{bits}-bit offsets")
        }
      }
      let (bits, start, table_at) = header
      match offsets {
        EFlat(offset_bits, None) =>
          if offset_bits != bits {
            raise cannot_carry(
              "a variable-width block of \{bits}-bit offsets spelled as \{offset_bits}-bit ones",
            )
          }
        _ =>
          raise cannot_carry(
            "a variable-width block whose offsets are \{offsets.name()}",
          )
      }
      let width = bits / 8
      let table_end = table_at + (count + 1) * width
      if start < table_at.to_int64() ||
        start > bytes.length().to_int64() ||
        start != table_end.to_int64() {
        raise malformed(
          "a variable-width block whose \{start} bytes of offsets do not end where its values start",
        )
      }
      let table = fixed_cells(
        view(bytes, table_at, table_end),
        bits,
        count + 1,
        "a variable-width block",
      )
      if table[0] != 0L {
        raise malformed("a variable-width block whose first offset is not zero")
      }
      let absolute : Array[Int64] = []
      for offset in table {
        absolute.push(offset + start)
      }
      variable_of(bytes, absolute, "a variable-width block")
    }
    EInlineBitpack(bits, scheme) => {
      let bytes = inflate_opt(scheme, data)
      let width = bits / 8
      let out = Array::make(count * width, b'\x00')
      unpack_inline(bytes, bits, width, count, out)
      BFixed(bits, Bytes::from_array(out))
    }
    EOutOfLine(bits, packed_bits, scheme) => {
      // The values a block widens to are a word the reader holds whole;
      // wider ones would be truncated silently, and a packed width wider
      // than its values cannot be read at all.
      if bits != 8 && bits != 16 && bits != 32 && bits != 64 {
        raise cannot_carry("an out-of-line bitpacking of \{bits}-bit values")
      }
      if packed_bits > bits {
        raise malformed(
          "an out-of-line bit-packed block of \{packed_bits} bits for values of \{bits}",
        )
      }
      let bytes = inflate_opt(scheme, data)
      let width = bits / 8
      if bytes.length() % width != 0 {
        raise malformed(
          "an out-of-line bit-packed block of \{bytes.length()} bytes",
        )
      }
      let out = Array::make(count * width, b'\x00')
      unpack_out_of_line(bytes, bits, packed_bits, width, count, out)
      BFixed(bits, Bytes::from_array(out))
    }
    EGeneral(scheme, inner) =>
      decode_block(inner, inflate(scheme, data), count, width)
    ERle(values, runs) => {
      // The whole-buffer frame: the size of the values, the values, the
      // run lengths.
      if data.length() < 8 {
        raise malformed("a run-length block of \{data.length()} bytes")
      }
      let values_size = uint_at(data, 0, 8)
      if values_size > (data.length() - 8).to_uint64() {
        raise malformed("a run-length block whose values run past its bytes")
      }
      let split = 8 + values_size.to_int()
      let lengths_bytes = view(data, split, data.length())
      let run_count = match infer_count(runs, lengths_bytes) {
        Some(run_count) => run_count
        None =>
          raise cannot_carry(
            "a run-length block whose run lengths are \{runs.name()}, a spelling whose count the bytes do not tell",
          )
      }
      let lengths = decode_block(runs, lengths_bytes, run_count, 0)
      let values_block = decode_block(
        values,
        view(data, 8, split),
        run_count,
        0,
      )
      rle_expand(values_block, lengths, count)
    }
    EFsst(_, _) | EBss(_) | EFsl(_, _, _) =>
      raise cannot_carry(
        "\{enc.name()} in a whole buffer, which this reader does not decode",
      )
  }
}

///|
/// How many values a buffer holds under an encoding whose bytes tell: a
/// flat block, or one under a general compression.
fn infer_count(enc : Enc, data : Bytes) -> Int32? raise @types.DataError {
  match enc {
    EFlat(bits, None) =>
      if bits % 8 == 0 {
        Some(data.length() / (bits / 8))
      } else if bits == 1 {
        Some(data.length() * 8)
      } else {
        None
      }
    EGeneral(scheme, inner) => infer_count(inner, inflate(scheme, data))
    _ => None
  }
}

///|
/// A run-length block expanded to `count` values: each run's value
/// repeated its length, a run cut where the count ends — one may run past
/// the end of the chunk it was written for — and the runs together
/// covering every value.
fn rle_expand(
  values : Block,
  lengths : Block,
  count : Int32,
) -> Block raise @types.DataError {
  let (value_bits, value_bytes) = match values {
    BFixed(bits, bytes) => (bits, bytes)
    BVar(_, _) =>
      raise cannot_carry("a run-length block of variable-width values")
  }
  let (run_bits, run_bytes) = match lengths {
    BFixed(bits, bytes) => (bits, bytes)
    BVar(_, _) =>
      raise malformed("a run-length block whose run lengths are variable-width")
  }
  if value_bits % 8 != 0 || run_bits % 8 != 0 || run_bits > 64 {
    raise cannot_carry(
      "a run-length block of \{value_bits}-bit values in \{run_bits}-bit runs",
    )
  }
  let value_width = value_bits / 8
  let run_width = run_bits / 8
  let runs = run_bytes.length() / run_width
  if runs * value_width > value_bytes.length() {
    raise malformed("a run-length block with fewer values than runs")
  }
  let out = Array::make(count * value_width, b'\x00')
  let mut done = 0
  for run = 0; run < runs; run = run + 1 {
    let length = uint_at(run_bytes, run * run_width, run_width)
    if length > MAX_ROWS.reinterpret_as_uint64() {
      raise malformed("a run of \{length} values")
    }
    let end = done + length.to_int()
    let end = if end > count { count } else { end }
    while done < end {
      copy_bytes(
        value_bytes,
        run * value_width,
        out,
        done * value_width,
        value_width,
      )
      done = done + 1
    }
  }
  if done < count {
    raise malformed(
      "a run-length block whose runs cover \{done} of \{count} values",
    )
  }
  BFixed(value_bits, Bytes::from_array(out))
}

///|
/// `count` unsigned integers of `bits` bits (a whole number of bytes) at
/// the start of the bytes: the offsets of a block, none past what a
/// signed 64-bit count holds.
fn fixed_cells(
  bytes : Bytes,
  bits : Int32,
  count : Int32,
  what : String,
) -> Array[Int64] raise @types.DataError {
  let width = bits / 8
  if width <= 0 || bytes.length() < count * width {
    raise malformed(
      "\{what}: \{bytes.length()} bytes for \{count} values of \{bits} bits",
    )
  }
  let out : Array[Int64] = []
  for i = 0; i < count; i = i + 1 {
    let value = uint_at(bytes, i * width, width)
    if value > 0x7FFFFFFFFFFFFFFFUL {
      raise malformed("\{what}: an offset of \{value}")
    }
    out.push(value.reinterpret_as_int64())
  }
  out
}

///|
/// The variable-width values a buffer holds under a table of `count + 1`
/// offsets counted from the buffer's start: the bytes from the first
/// offset to the last, and the offsets rebased to start at zero. An
/// offset below the one before it, or past the buffer's end, is refused.
fn variable_of(
  bytes : Bytes,
  table : Array[Int64],
  what : String,
) -> Block raise @types.DataError {
  let size = bytes.length().to_int64()
  let first = table[0]
  let mut last = first
  for offset in table {
    if offset < last || offset < 0L || offset > size {
      raise malformed(
        "\{what}: an offset \{offset} below the one before it, or past the buffer's \{size} bytes",
      )
    }
    last = offset
  }
  let offsets : Array[Int64] = []
  for offset in table {
    offsets.push(offset - first)
  }
  BVar(view(bytes, first.to_int(), last.to_int()), offsets)
}

///|
/// `need` bytes copied from `from` at `at` to `to` at `put`; the caller
/// has bounded both.
fn copy_bytes(
  from : Bytes,
  at : Int32,
  to : Array[Byte],
  put : Int32,
  need : Int32,
) -> Unit {
  for i = 0; i < need; i = i + 1 {
    to[put + i] = from[at + i]
  }
}

///|
/// An unsigned integer of `width` bytes written at `at`; the caller has
/// bounded both.
fn put_uint(
  bytes : Array[Byte],
  at : Int32,
  width : Int32,
  value : UInt64,
) -> Unit {
  let mut rest = value
  for i = 0; i < width; i = i + 1 {
    bytes[at + i] = (rest & 0xFFUL).to_byte()
    rest = rest >> 8
  }
}
