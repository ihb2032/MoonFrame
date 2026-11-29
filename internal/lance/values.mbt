///|
/// The cell of a leaf's value slot, typed as the leaf's physical type.
/// Every refusal names the column. A cell the dtype cannot hold exactly —
/// an unsigned 64-bit value past `Int64`'s range, a nanosecond count that
/// is not a whole microsecond, a decimal with more than 34 significant
/// digits, bytes that are not UTF-8 — is refused, never rounded.
fn cell_of(
  phys : LType,
  vals : Vals,
  slot : Int32,
  column : String,
) -> @types.Scalar raise @types.DataError {
  match phys {
    LNull => @types.Scalar::Null
    LBool =>
      match vals {
        VFixed(1, bytes) =>
          if slot >= 0 && slot < bytes.length() {
            @types.Scalar::Bool((bytes[slot].to_uint() & 1U) == 1U)
          } else {
            raise malformed(
              "column \"\{column}\": a boolean slot past its values",
            )
          }
        _ =>
          raise malformed(
            "column \"\{column}\": boolean values of another shape",
          )
      }
    LInt(width, signed) => {
      let value = fixed_cell(vals, slot, width, column)
      if signed {
        @types.Scalar::Int(sign_extend(value, width * 8))
      } else if value < 0L {
        raise cannot_carry(
          "column \"\{column}\": a UInt64 cell past Int64's range",
        )
      } else {
        @types.Scalar::Int(value)
      }
    }
    LFloat(16) =>
      @types.Scalar::Float(half_to_double(fixed_cell(vals, slot, 2, column)))
    LFloat(32) =>
      @types.Scalar::Float(
        @types.float32_bits_to_double(
          (fixed_cell(vals, slot, 4, column) & 0xFFFFFFFFL)
          .reinterpret_as_uint64()
          .to_uint(),
        ),
      )
    LFloat(_) =>
      @types.Scalar::Float(
        fixed_cell(vals, slot, 8, column).reinterpret_as_double(),
      )
    LText | LBytes(0) => {
      let (data, from, to) = span_of(vals, slot, column)
      @types.Scalar::String(text_of(data, from, to, column))
    }
    LBytes(fixed) => {
      // A fixed-size binary value is its bytes in a block of that width.
      let raw = view(
        fixed_data(vals, slot, fixed, column),
        slot * fixed,
        (slot + 1) * fixed,
      )
      @types.Scalar::String(text_of(raw, 0, fixed, column))
    }
    LDate32 =>
      @types.Scalar::Date(sign_extend(fixed_cell(vals, slot, 4, column), 32))
    LDate64 =>
      @types.Scalar::Timestamp(
        scaled(fixed_cell(vals, slot, 8, column), 1000L, column),
      )
    LTimestamp(unit) =>
      @types.Scalar::Timestamp(
        to_micros(fixed_cell(vals, slot, 8, column), unit, column),
      )
    LDuration(unit) =>
      @types.Scalar::Duration(
        to_micros(fixed_cell(vals, slot, 8, column), unit, column),
      )
    LDecimal(bytes, scale) =>
      @types.Scalar::Decimal(decimal_of(vals, slot, bytes, scale, column))
    LList(_, _) | LStruct | LDict(_) | LMap | LRefused(_) =>
      raise malformed(
        "column \"\{column}\": values of a shape the schema does not spell",
      )
  }
}

///|
/// The unsigned value of a fixed-width slot of `width` bytes, as the 64
/// bits it holds.
fn fixed_cell(
  vals : Vals,
  slot : Int32,
  width : Int32,
  column : String,
) -> Int64 raise @types.DataError {
  let bytes = fixed_data(vals, slot, width, column)
  uint_at(bytes, slot * width, width).reinterpret_as_int64()
}

///|
/// The bytes of a fixed-width block of `width` bytes a value that reaches
/// the slot.
fn fixed_data(
  vals : Vals,
  slot : Int32,
  width : Int32,
  column : String,
) -> Bytes raise @types.DataError {
  match vals {
    VFixed(bits, bytes) =>
      if bits % 8 != 0 ||
        bits / 8 != width ||
        slot < 0 ||
        (slot + 1) * width > bytes.length() {
        raise malformed("column \"\{column}\": a value slot past its values")
      } else {
        bytes
      }
    _ =>
      raise malformed(
        "column \"\{column}\": fixed-width values of another shape",
      )
  }
}

///|
/// The text of a cell's bytes; a cell that is not UTF-8 is refused.
fn text_of(
  data : Bytes,
  from : Int32,
  to : Int32,
  column : String,
) -> String raise @types.DataError {
  @utf8.decode(view(data, from, to)) catch {
    _ =>
      raise malformed(
        "column \"\{column}\": a cell that is not UTF-8; a binary column reads only when its bytes are text",
      )
  }
}

///|
/// The bytes of a variable-width slot: where they start and end.
fn span_of(
  vals : Vals,
  slot : Int32,
  column : String,
) -> (Bytes, Int32, Int32) raise @types.DataError {
  match vals {
    VVar(data, offsets) =>
      if slot < 0 || slot + 1 >= offsets.length() {
        raise malformed("column \"\{column}\": a value slot past its values")
      } else {
        (data, offsets[slot].to_int(), offsets[slot + 1].to_int())
      }
    _ =>
      raise malformed(
        "column \"\{column}\": variable-width values of another shape",
      )
  }
}

///|
/// A two's complement value of `bits` bits widened to 64.
fn sign_extend(value : Int64, bits : Int32) -> Int64 {
  let shift = 64 - bits
  value << shift >> shift
}

///|
/// A 16-bit float widened to the `Double` that holds it exactly: a
/// normal's 11-bit significand, a subnormal a multiple of the format's
/// least significant bit, an infinity or a NaN the same fraction.
fn half_to_double(half : Int64) -> Double {
  let bits = half.reinterpret_as_uint64() & 0xFFFFUL
  let negative = ((bits >> 15) & 1UL) == 1UL
  let exponent = (bits >> 10) & 0x1FUL
  let fraction = bits & 0x3FFUL
  let magnitude : Double = if exponent == 31UL {
    (0x7FF0000000000000UL | (fraction << 42)).reinterpret_as_double()
  } else if exponent == 0UL {
    fraction.to_double() * 5.960464477539063e-08
  } else {
    (1024UL | fraction).to_double() /
    1024.0 *
    ((exponent + 1008UL) << 52).reinterpret_as_double()
  }
  if negative {
    -magnitude
  } else {
    magnitude
  }
}

///|
/// A count of units as microseconds, for a timestamp or a duration: a
/// second or a millisecond count scales up within the range a
/// microsecond count reaches, a microsecond count is its own, and a
/// nanosecond count keeps every digit of its instant when it is a whole
/// number of microseconds — one that is not is refused.
fn to_micros(
  count : Int64,
  unit : TimeUnit,
  column : String,
) -> Int64 raise @types.DataError {
  match unit {
    Seconds => scaled(count, 1_000_000L, column)
    Millis => scaled(count, 1000L, column)
    Micros => count
    Nanos =>
      if count % 1000L == 0L {
        count / 1000L
      } else {
        raise cannot_carry(
          "column \"\{column}\": a nanosecond count that is not a whole microsecond",
        )
      }
  }
}

///|
/// A count of units scaled to microseconds, refusing a product that would
/// leave the `Int64` an instant is counted in: the greatest count to scale
/// is the one its own factor still multiplies within that range.
fn scaled(
  count : Int64,
  factor : Int64,
  column : String,
) -> Int64 raise @types.DataError {
  let bound = 9223372036854775807L / factor
  if count > bound || count < -bound {
    raise cannot_carry(
      "column \"\{column}\": a timestamp or a span past the range a microsecond count reaches",
    )
  }
  count * factor
}

///|
/// The decimal an unscaled integer carries: little-endian two's
/// complement in the bytes of its width. A 256-bit one must fit the 128
/// bits a decimal's coefficient holds: its upper bytes the sign of its
/// lower ones.
fn decimal_of(
  vals : Vals,
  slot : Int32,
  bytes : Int32,
  scale : Int32,
  column : String,
) -> @types.Dec128 raise @types.DataError {
  let raw = match vals {
    VFixed(bits, data) =>
      if (bytes != 16 && bytes != 32) ||
        bits / 8 != bytes ||
        bits % 8 != 0 ||
        slot < 0 ||
        (slot + 1) * bytes > data.length() {
        raise malformed("column \"\{column}\": a decimal slot past its values")
      } else {
        view(data, slot * bytes, (slot + 1) * bytes)
      }
    _ =>
      raise malformed("column \"\{column}\": decimal values of another shape")
  }
  let negative = (raw[15].to_uint() & 0x80U) != 0U
  if bytes == 32 {
    let sign = if negative { 0xFFU } else { 0U }
    for i = 16; i < 32; i = i + 1 {
      if raw[i].to_uint() != sign {
        raise cannot_carry(
          "column \"\{column}\": a decimal cell with more than 34 significant digits, past the 34 a decimal holds",
        )
      }
    }
  }
  // The magnitude of the integer: itself, or its two's complement when
  // it is negative.
  let low = uint_at(raw, 0, 8)
  let high = uint_at(raw, 8, 8)
  let (magnitude_low, magnitude_high) = if negative {
    let flipped = low.lnot() + 1UL
    (flipped, if flipped == 0UL { high.lnot() + 1UL } else { high.lnot() })
  } else {
    (low, high)
  }
  let decimal = @types.Dec128::of_unscaled(
    magnitude_low,
    magnitude_high,
    negative~,
    scale~,
  )
  match decimal {
    Some(decimal) => decimal
    None =>
      raise cannot_carry(
        "column \"\{column}\": a decimal cell with more than 34 significant digits, past the 34 a decimal holds",
      )
  }
}
