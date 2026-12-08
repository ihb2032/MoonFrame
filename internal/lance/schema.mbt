///|
/// A time unit, as the logical types spell it.
priv enum TimeUnit {
  Seconds
  Millis
  Micros
  Nanos
}

///|
/// The type a field's logical type spells. A type this reader does not
/// carry is `LRefused`, with the reason it is not.
priv enum LType {
  LBool
  LInt(Int32, Bool)
  LFloat(Int32)
  LText
  LBytes(Int32)
  LDate32
  LDate64
  LTimestamp(TimeUnit)
  LDuration(TimeUnit)
  LDecimal(Int32, Int32)
  LList(Int32, LType)
  LStruct
  LDict(Int32, LType)
  LMap
  LNull
  LRefused(String)
}

///|
/// The components of a logical type, cut by `:`.
fn components(logical : String) -> Array[String] {
  let out : Array[String] = []
  let mut start = 0
  for i = 0; i < logical.length(); i = i + 1 {
    if logical[i] == ':' {
      out.push(logical[start:i].to_owned())
      start = i + 1
    }
  }
  out.push(logical[start:].to_owned())
  out
}

///|
/// The text of a logical type's components `from` up to `to`, joined again
/// by `:`.
fn joined(parts : Array[String], from : Int32, to : Int32) -> String {
  let mut out = ""
  for i = from; i < to; i = i + 1 {
    if i > from {
      out = "\{out}:"
    }
    out = "\{out}\{parts[i]}"
  }
  out
}

///|
/// The type a field's logical type spells, read off its decoded text: a text
/// the format does not define is a type this reader does not carry (non-UTF-8
/// protobuf strings are already rejected as `ParseError` when decoded).
fn type_of(logical : String) -> LType {
  let parts = components(logical)
  let head = parts[0]
  if head == "fixed_size_list" && parts.length() >= 3 {
    let width = parts[parts.length() - 1]
    let inner = joined(parts, 1, parts.length() - 1)
    if all_digits(width) && width.length() < 10 {
      let fixed = digits_to_uint(width)
      if fixed is Some(fixed) && fixed > 0UL && fixed <= 0x7FFFFFFFUL {
        let item = type_of(inner)
        // A fixed-size list is one column of a primitive; of a struct the
        // schema spells the fields as child fields. Of anything else it
        // is not carried.
        if is_value_type(item) || item is LStruct {
          return LList(fixed.to_int(), item)
        }
      }
    }
    return LRefused("the type \"\{logical}\", which this reader does not carry")
  }
  if head == "dict" && parts.length() == 4 {
    let inner = type_of(parts[1])
    // The key's type says how many bytes one index is.
    let key = match parts[2] {
      "int8" | "uint8" => 1
      "int16" | "uint16" => 2
      "int32" | "uint32" => 4
      "int64" => 8
      _ => 0
    }
    if is_value_type(inner) && key > 0 {
      return LDict(key, inner)
    }
    return LRefused("the type \"\{logical}\", which this reader does not carry")
  }
  match logical {
    "bool" => LBool
    "int8" => LInt(1, true)
    "int16" => LInt(2, true)
    "int32" => LInt(4, true)
    "int64" => LInt(8, true)
    "uint8" => LInt(1, false)
    "uint16" => LInt(2, false)
    "uint32" => LInt(4, false)
    "uint64" => LInt(8, false)
    "halffloat" => LFloat(16)
    "float" => LFloat(32)
    "double" => LFloat(64)
    "string" => LText
    "large_string" => LText
    "binary" => LBytes(0)
    "large_binary" => LBytes(0)
    "date32:day" => LDate32
    "date64:ms" => LDate64
    // A list's logical type says whether its item is a struct; the item
    // field spells the type either way.
    "list" | "list.struct" => LList(0, LRefused("a list's item"))
    "large_list" | "large_list.struct" => LList(0, LRefused("a list's item"))
    "struct" => LStruct
    "map" => LMap
    "null" => LNull
    "blob" => LRefused("a blob column")
    _ =>
      if head == "fixed_size_binary" &&
        parts.length() == 2 &&
        all_digits(parts[1]) &&
        parts[1].length() < 10 {
        let width = digits_to_uint(parts[1])
        if width is Some(width) && width <= 0x7FFFFFFFUL {
          return LBytes(width.to_int())
        }
        LRefused("the type \"\{logical}\", which this reader does not carry")
      } else if head == "time32" || head == "time64" {
        LRefused("a \{logical} column, a time of day")
      } else if head == "timestamp" && parts.length() == 3 {
        let unit = unit_of(parts[1])
        match unit {
          Some(unit) => LTimestamp(unit)
          None =>
            LRefused(
              "the type \"\{logical}\", which this reader does not carry",
            )
        }
      } else if head == "duration" && parts.length() == 2 {
        let unit = unit_of(parts[1])
        match unit {
          Some(unit) => LDuration(unit)
          None =>
            LRefused(
              "the type \"\{logical}\", which this reader does not carry",
            )
        }
      } else if head == "decimal" &&
        parts.length() == 4 &&
        (parts[1] == "128" || parts[1] == "256") {
        decimal_type(parts[1], parts[2], parts[3], logical)
      } else {
        LRefused("the type \"\{logical}\", which this reader does not carry")
      }
  }
}

///|
/// The time unit a logical type's component spells.
fn unit_of(text : String) -> TimeUnit? {
  match text {
    "s" => Some(Seconds)
    "ms" => Some(Millis)
    "us" => Some(Micros)
    "ns" => Some(Nanos)
    _ => None
  }
}

///|
/// How far a decimal's scale may sit from zero, either way: past it a
/// power of ten is no number a decimal is scaled by here.
const DECIMAL_SCALE_MAX : Int32 = 38

///|
/// The number a string of up to nine digits spells. The caller has checked
/// that every code unit is a digit, so the number fits 32 bits.
fn small_digits(digits : String) -> UInt64 {
  let mut value = 0UL
  for i = 0; i < digits.length(); i = i + 1 {
    value = value * 10UL + (digits[i].to_int() - 48).to_uint64()
  }
  value
}

///|
/// A decimal's type from its three components: the width of its unscaled
/// integer in bytes, its precision and its scale.
fn decimal_type(
  width : String,
  precision : String,
  scale : String,
  logical : String,
) -> LType {
  let negative = scale.has_prefix("-")
  let scale_digits = if negative { scale[1:].to_owned() } else { scale }
  if !all_digits(precision) ||
    !all_digits(scale_digits) ||
    precision.length() > 9 ||
    scale_digits.length() > 9 {
    return LRefused("the type \"\{logical}\", which this reader does not carry")
  }
  let precision_value = small_digits(precision).to_int()
  let scale_value = small_digits(scale_digits).to_int()
  let signed_scale = if negative { -scale_value } else { scale_value }
  if precision_value < 1 ||
    precision_value > 76 ||
    signed_scale < -DECIMAL_SCALE_MAX ||
    signed_scale > DECIMAL_SCALE_MAX {
    return LRefused(
      "a decimal of precision \{precision} and scale \{scale}, outside the range a decimal here is scaled by",
    )
  }
  LDecimal(if width == "128" { 16 } else { 32 }, signed_scale)
}
