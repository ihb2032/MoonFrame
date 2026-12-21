///|
/// Unboxed single-pass column builder for nullable fixed-width columns.
///
/// A caller preallocates the row count and writes each slot's value and
/// validity bit together: null slots receive the dtype's canonical placeholder
/// (`I64 = 0`, `F64 = 0.0`, `Bool = false`, `Dec = Dec128::nan()`), and the
/// validity bits accumulate in a lazy `BitmapBuilder` that allocates no words
/// when every pushed slot is valid. `finish` hands the preallocated buffer and
/// bitmap to the ownership constructor without copying.
pub struct ColumnBuilder {
  priv dtype : @types.DataType
  priv len : Int32
  priv mut at : Int32
  priv data : BuilderData
  priv validity : @buffer.BitmapBuilder
}

///|
/// Backing storage for `ColumnBuilder`, one preallocated fixed array per
/// fixed-width physical type.
priv enum BuilderData {
  I64(FixedArray[Int64])
  F64(FixedArray[Double])
  Bool(FixedArray[Bool])
  Dec(FixedArray[@types.Dec128])
}

///|
/// A negative capacity clamps to zero so the builder never aborts on an empty
/// window.
fn builder_len(len : Int32) -> Int32 {
  if len < 0 {
    0
  } else {
    len
  }
}

///|
/// An `I64`-backed column builder (an `Int` or a date-like rider) of `len`
/// slots, with `dtype` fixing the logical identity.
pub fn ColumnBuilder::new_i64(
  dtype : @types.DataType,
  len : Int32,
) -> ColumnBuilder {
  let n = builder_len(len)
  {
    dtype,
    len: n,
    at: 0,
    data: I64(FixedArray::make(n, 0L)),
    validity: @buffer.BitmapBuilder::new(n),
  }
}

///|
/// A `Float` column builder of `len` slots.
pub fn ColumnBuilder::new_f64(len : Int32) -> ColumnBuilder {
  let n = builder_len(len)
  {
    dtype: @types.DataType::Float,
    len: n,
    at: 0,
    data: F64(FixedArray::make(n, 0.0)),
    validity: @buffer.BitmapBuilder::new(n),
  }
}

///|
/// A `Bool` column builder of `len` slots.
pub fn ColumnBuilder::new_bool(len : Int32) -> ColumnBuilder {
  let n = builder_len(len)
  {
    dtype: @types.DataType::Bool,
    len: n,
    at: 0,
    data: Bool(FixedArray::make(n, false)),
    validity: @buffer.BitmapBuilder::new(n),
  }
}

///|
/// A `Decimal` column builder of `len` slots.
pub fn ColumnBuilder::new_decimal(len : Int32) -> ColumnBuilder {
  let n = builder_len(len)
  {
    dtype: @types.DataType::Decimal,
    len: n,
    at: 0,
    data: Dec(FixedArray::make(n, @types.Dec128::nan())),
    validity: @buffer.BitmapBuilder::new(n),
  }
}

///|
/// Append one `I64` slot. A null slot (`valid = false`) stores `0` regardless
/// of `value`. Pushes past capacity or on a builder of another physical type
/// are ignored.
pub fn ColumnBuilder::push_i64(
  self : ColumnBuilder,
  value : Int64,
  valid : Bool,
) -> Unit {
  if self.at < self.len {
    match self.data {
      I64(a) => {
        a.unsafe_set(self.at, if valid { value } else { 0L })
        @buffer.BitmapBuilder::push(self.validity, valid)
        self.at = self.at + 1
      }
      _ => ()
    }
  }
}

///|
/// Append one `Float` slot. A null slot stores `0.0` regardless of `value`;
/// capacity overrun and wrong-type pushes are ignored.
pub fn ColumnBuilder::push_f64(
  self : ColumnBuilder,
  value : Double,
  valid : Bool,
) -> Unit {
  if self.at < self.len {
    match self.data {
      F64(a) => {
        a.unsafe_set(self.at, if valid { value } else { 0.0 })
        @buffer.BitmapBuilder::push(self.validity, valid)
        self.at = self.at + 1
      }
      _ => ()
    }
  }
}

///|
/// Append one `Bool` slot. A null slot stores `false` regardless of `value`;
/// capacity overrun and wrong-type pushes are ignored.
pub fn ColumnBuilder::push_bool(
  self : ColumnBuilder,
  value : Bool,
  valid : Bool,
) -> Unit {
  if self.at < self.len {
    match self.data {
      Bool(a) => {
        a.unsafe_set(self.at, if valid { value } else { false })
        @buffer.BitmapBuilder::push(self.validity, valid)
        self.at = self.at + 1
      }
      _ => ()
    }
  }
}

///|
/// Append one `Decimal` slot. A null slot stores `Dec128::nan()` regardless
/// of `value`; capacity overrun and wrong-type pushes are ignored.
pub fn ColumnBuilder::push_decimal(
  self : ColumnBuilder,
  value : @types.Dec128,
  valid : Bool,
) -> Unit {
  if self.at < self.len {
    match self.data {
      Dec(a) => {
        a.unsafe_set(self.at, if valid { value } else { @types.Dec128::nan() })
        @buffer.BitmapBuilder::push(self.validity, valid)
        self.at = self.at + 1
      }
      _ => ()
    }
  }
}

///|
/// Finish the builder into a `BuiltinColumn`, transferring the preallocated
/// buffer and validity bitmap without copying. Slots never pushed stay null
/// with their placeholder.
pub fn ColumnBuilder::finish(self : ColumnBuilder) -> BuiltinColumn {
  let validity = @buffer.BitmapBuilder::finish(self.validity)
  match self.data {
    I64(a) =>
      BuiltinColumn::from_raw_i64_with_dtype(
        self.dtype,
        a.exact_view(),
        validity,
      )
    F64(a) => BuiltinColumn::from_raw_floats(a.exact_view(), validity)
    Bool(a) => BuiltinColumn::from_raw_bools(a.exact_view(), validity)
    Dec(a) => BuiltinColumn::from_raw_decs(a.exact_view(), validity)
  }
}
