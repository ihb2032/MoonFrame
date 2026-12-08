// The dtype registry: one row per logical `DataType`, holding every fact about
// the dtype that is not a variant of the type itself — its display name, the
// physical buffer its columns materialise into, and whether numeric kernels
// accept it. The registry is why adding a logical dtype is a local edit: a new
// dtype writes one row here (plus the `DataType` / `Scalar` variants and
// whatever rendering it needs) and every scattered "is this dtype numeric /
// what does it render as / which buffer does it ride" decision reads the row,
// instead of growing an arm in another package.
//
// This file is also where the physical buffer vocabulary lives. The logical
// and physical sets grow independently: logical dtypes arrive often (a `Date`
// rides the `I64` buffer), while the physical set is frozen by design and only
// grows for a buffer no existing one can serve (the `Dec` buffer `Decimal`
// materialises into).
// A dtype riding an existing buffer is *defined* by how it reinterprets the
// buffer's raw cell on read — that lift is `i64_rider_scalar` below, the row
// where the next I64 rider registers its read side (the write side carries the
// dtype through `from_i64_options`, so it needs no per-dtype branch at all).

///|
/// The physical buffer kind a column's logical `DataType` is materialised
/// into. Module-internal (`#doc(hidden)` + `#internal(engine)`): a downstream
/// user never needs it — creating, transforming, or reading a column is
/// expressed entirely in logical `DataType`s — so exposing it would pin the
/// physical layout into the public compatibility surface.
///
/// Carries no `Show` / `Debug` / `Eq`: callers *match* on a physical tag
/// (`series`' empty-column dispatch and `internal/column`'s cast gate), and
/// nothing renders or
/// compares one. Deriving or hand-writing a trait here would publish it —
/// MoonBit promotes a trait impl's methods to regular methods, so an impl this
/// package needs to keep visible cannot avoid putting `to_string` / `to_repr` /
/// `equal` in the generated interface with it — which is capability this side
/// of the module boundary can reach for no reason any of it has. A future
/// diagnostic that wants the tag's name adds the derive then, with a caller to
/// point at.
#doc(hidden)
#internal(engine, "MoonFrame execution engine API")
pub(all) enum PhysicalType {
  I64
  F64
  Bool
  Utf8
  Dec
}

///|
/// One logical dtype's registered facts. Private: the registry is read through
/// the accessors below, so the row layout can grow (an FFI tag column, cast
/// targets) without touching a reader.
priv struct DTypeProfile {
  /// The `Show` spelling of a flat dtype (the `display` rendering, e.g.
  /// `Date`); parameterised dtypes (`List` / `Struct`) format their payloads
  /// in `Show for DataType`.
  display : String
  /// The buffer kind the dtype's columns materialise into; `None` for the
  /// value-level `Null` (which has no storable representation) and for the
  /// nested `List` / `Struct` dtypes (which hold child columns rather than a
  /// single flat buffer).
  physical : PhysicalType?
  /// Whether numeric kernels (arithmetic, sum / mean / std / var / median)
  /// accept the dtype. `Date` is `false`: its `I64` cells are days, and
  /// summing them is a bug, not a reduction.
  numeric : Bool
  /// Whether the reduction `sum` accepts the dtype — wider than `numeric`
  /// for exactly one dtype: a `Decimal` column folds through the engine's
  /// value arithmetic (NaN propagates, an overflow is ±∞), while the
  /// approximate statistics stay behind the `numeric` gate.
  summable : Bool
  /// Whether the whole-frame `min` / `max` reductions order the dtype —
  /// the orderable columns are the numerics and the temporal riders
  /// (whose raw `I64` counts order chronologically); a span or a scaled
  /// magnitude orders like its count, and a nested column by the total
  /// order its sort reads. `Bool` / `String` / `Null` have no whole-frame
  /// extremum (the `Series`-level min / max still order them).
  orderable : Bool
}

///|
/// The registry itself — one row per variant, wildcard-free so a dtype added
/// to `DataType` fails compilation here until its row is written. That is the
/// intended sequence: the row is the dtype's registration.
fn DataType::dtype_profile(self : DataType) -> DTypeProfile {
  match self {
    Int =>
      {
        display: "Int",
        physical: Some(I64),
        numeric: true,
        summable: true,
        orderable: true,
      }
    Float =>
      {
        display: "Float",
        physical: Some(F64),
        numeric: true,
        summable: true,
        orderable: true,
      }
    Bool =>
      {
        display: "Bool",
        physical: Some(Bool),
        numeric: false,
        summable: false,
        orderable: false,
      }
    String =>
      {
        display: "String",
        physical: Some(Utf8),
        numeric: false,
        summable: false,
        orderable: false,
      }
    Date =>
      {
        display: "Date",
        physical: Some(I64),
        numeric: false,
        summable: false,
        orderable: true,
      }
    Timestamp =>
      {
        display: "Timestamp",
        physical: Some(I64),
        numeric: false,
        summable: false,
        orderable: true,
      }
    Decimal =>
      {
        display: "Decimal",
        physical: Some(Dec),
        numeric: false,
        summable: true,
        orderable: true,
      }
    Duration =>
      {
        display: "Duration",
        physical: Some(I64),
        numeric: false,
        summable: false,
        orderable: true,
      }
    Null =>
      {
        display: "Null",
        physical: None,
        numeric: false,
        summable: false,
        orderable: false,
      }
    List(_) =>
      {
        display: "List",
        // A nested column's body is not one buffer the registry could
        // name: a list is an offsets column over a flattened child, laid
        // out by the column layer for whatever element dtype this is.
        physical: None,
        numeric: false,
        summable: false,
        orderable: true,
      }
    Struct(_) =>
      {
        display: "Struct",
        // As for a list: one child column per field, no buffer of its own.
        physical: None,
        numeric: false,
        summable: false,
        orderable: true,
      }
  }
}

///|
/// The physical buffer a logical `DataType` needs, or `None` for `Null` and
/// for the nested `List` / `Struct` dtypes. `Null` deliberately has **no**
/// `PhysicalType`: it is a value-level concept (a missing cell, `Scalar::Null`),
/// not a storable column kind, which is why a `Null`-dtype column cannot be
/// built — while `List` / `Struct` store offsets and child columns rather than
/// a single flat buffer.
#doc(hidden)
#internal(engine, "MoonFrame execution engine API")
pub fn DataType::physical(self : DataType) -> PhysicalType? {
  self.dtype_profile().physical
}

///|
/// Whether the whole-frame `min` / `max` reductions order the dtype —
/// the registry row's `orderable` column, read by the frame-level
/// extremum gate (the `Series`-level min / max order every dtype; this is
/// the *reduction* question, which dtypes a summary row can carry).
#doc(hidden)
#internal(engine, "MoonFrame execution engine API")
pub fn DataType::orderable(self : DataType) -> Bool {
  self.dtype_profile().orderable
}

///|
/// How an `I64`-riding dtype reinterprets a raw buffer cell on read — the
/// value-side definition of a rider, registered once here: every reader that
/// must turn an `Int64` cell back into the column's own `Scalar` (the column
/// layer's `scalar_of`, the extremum reducers lifting their best value) goes
/// through this lift instead of branching per dtype at its own site. `None`
/// for every dtype that is its own `I64` meaning (`Int`) or does not ride the
/// buffer at all — the caller's plain-`Int` path. Wildcard-free, like the
/// registry row: the next I64 rider fails compilation here until its lift is
/// written, so its cells can never silently read back as `Int`.
#doc(hidden)
#internal(engine, "MoonFrame execution engine API")
pub fn DataType::i64_rider_scalar(self : DataType, v : Int64) -> Scalar? {
  match self {
    Date => Some(Scalar::Date(v))
    Timestamp => Some(Scalar::Timestamp(v))
    Duration => Some(Scalar::Duration(v))
    Decimal => None // the Dec128 buffer is no I64 rider
    Int => None
    Float => None
    Bool => None
    String => None
    Null => None
    List(_) => None // no I64 buffer to ride
    Struct(_) => None // no I64 buffer to ride
  }
}
