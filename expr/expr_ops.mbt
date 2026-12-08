// The default home of the constructor surface: the `col` / `lit` families,
// the arithmetic / comparison / logic operators, the predicates and probes,
// the fill verbs, the aggregations, and `cast` / `alias` all live here; a
// family with its own namespace (the `str_*` methods, the `map` escape
// hatch) gets a home of its own, and a new
// family (datetime, window) should follow that split rather than widen
// this one.

///|
/// Reference a column by name, for the operator call shape
/// `col("a") + col("b")`. The name resolves at *evaluation* time —
/// `ColumnNotFound` then if the frame has no such column; building the
/// reference itself is total. A free function, like the `lit*` family — the
/// facade re-exports it.
///
/// # Example
/// ```mbt check
/// test "col: renders as a reference" {
///   inspect(col("qty").to_string(), content="col(qty)")
/// }
/// ```
pub fn col(name : String) -> Expr {
  Expr::of_node(@ir.ExprNode::Col(name))
}

///|
/// Build a column-reference list from names: `cols(["a", "b"])` is exactly
/// `[col("a"), col("b")]`. The ergonomic shorthand for the common case of
/// projecting (or dropping) several existing columns by name through the
/// expression verbs — `df.select(cols(["a", "b"]))` reads almost like the
/// names-only projection it replaces. Each name resolves at evaluation
/// time, exactly like `col`; building the list is total.
///
/// # Example
/// ```mbt check
/// test "cols: shorthand for the reference list" {
///   debug_inspect(
///     cols(["a", "b"]).map(e => e.to_string()),
///     content="[\"col(a)\", \"col(b)\"]",
///   )
/// }
/// ```
pub fn cols(names : Array[String]) -> Array[Expr] {
  names.map(name => col(name))
}

///|
/// Embed a literal `Scalar`. At evaluation it becomes a length-1 column
/// broadcast against its siblings. Prefer the typed shorthands
/// (`lit_int` / `lit_float` / `lit_str` / `lit_bool`), which avoid
/// spelling the `Scalar` variant at call sites.
///
/// # Example
/// ```mbt check
/// test "lit: embeds any Scalar" {
///   inspect(lit(@types.Scalar::Int(3L)).to_string(), content="3")
/// }
/// ```
pub fn lit(value : @types.Scalar) -> Expr {
  Expr::of_node(@ir.ExprNode::Lit(value))
}

///|
/// `Int` literal (64-bit, like every MoonFrame integer cell).
///
/// # Example
/// ```mbt check
/// test "lit_int: renders bare" {
///   inspect(lit_int(5L).to_string(), content="5")
/// }
/// ```
pub fn lit_int(value : Int64) -> Expr {
  lit(@types.Scalar::Int(value))
}

///|
/// `Float` literal.
///
/// # Example
/// ```mbt check
/// test "lit_float: whole values keep their point" {
///   inspect(lit_float(2.0).to_string(), content="2.0")
/// }
/// ```
pub fn lit_float(value : Double) -> Expr {
  lit(@types.Scalar::Float(value))
}

///|
/// `String` literal.
///
/// # Example
/// ```mbt check
/// test "lit_str: renders quoted" {
///   inspect(lit_str("ab").to_string(), content="\"ab\"")
/// }
/// ```
pub fn lit_str(value : String) -> Expr {
  lit(@types.Scalar::String(value))
}

///|
/// `Bool` literal.
///
/// # Example
/// ```mbt check
/// test "lit_bool: renders bare" {
///   inspect(lit_bool(true).to_string(), content="true")
/// }
/// ```
pub fn lit_bool(value : Bool) -> Expr {
  lit(@types.Scalar::Bool(value))
}

///|
/// Embed a pre-materialised `Series` as a literal column, so a ready-made
/// column joins a pipeline beside the declarative `col(...) ...` expressions
/// (`df.with_columns([lit_series(s), (col("a") + col("b")).with_alias("c")])`).
/// At evaluation the series is used as-is: a length-1 series broadcasts over
/// the evaluation height (like a scalar `lit`), a series whose length matches
/// the frame supplies one cell per row, and any other length raises
/// `LengthMismatch`. The result column keeps the series' own name unless
/// `with_alias` overrides it — so `with_columns([lit_series(s)])` adds, or
/// in-place replaces, a column named `s.name()`. A free function (the argument
/// is a `Series`, not an `Expr`), like the `lit_*` family and `map_many`.
/// Building the node is total; the length check happens at evaluation, in
/// `frame`.
///
/// # Example
/// ```mbt check
/// test "lit_series: names its column after the series" {
///   let s = @series.Series::from_ints("score", [1, 2])
///   inspect(lit_series(s).output_name(), content="score")
/// }
/// ```
pub fn lit_series(series : @series.Series) -> Expr {
  Expr::of_node(@ir.ExprNode::LitSeries(series))
}

///|
/// `a + b` — numeric or temporal addition. Evaluation rules:
/// `Int + Int → Int`, any `Float` operand promotes to `Float`, a
/// `Decimal` pair stays `Decimal` (an `Int` lifts exactly; a `Float`
/// promotes the pair to `Float`), `Timestamp + Duration → Timestamp`,
/// `Date + Duration → Timestamp`, a null on either side nulls the output
/// cell, and any other operand pair is `TypeMismatch`.
pub impl Add for Expr with fn add(self, other) {
  Expr::of_node(@ir.ExprNode::Binary(@ir.BinOp::Add, self.node, other.node))
}

///|
pub extend Expr with Add::{add}

///|
/// `a - b` — numeric or temporal subtraction, same promotion / null rules as
/// `+`, plus `Timestamp - Timestamp → Duration`, `Date - Date → Duration`,
/// `Timestamp - Duration → Timestamp`, and `Date - Duration → Timestamp`.
pub impl Sub for Expr with fn sub(self, other) {
  Expr::of_node(@ir.ExprNode::Binary(@ir.BinOp::Sub, self.node, other.node))
}

///|
pub extend Expr with Sub::{sub}

///|
/// `a * b` — numeric multiplication, same promotion / null rules as `+`.
pub impl Mul for Expr with fn mul(self, other) {
  Expr::of_node(@ir.ExprNode::Binary(@ir.BinOp::Mul, self.node, other.node))
}

///|
pub extend Expr with Mul::{mul}

///|
/// `a / b` — division. `Int` operands promote to `Float`; a `Decimal`
/// pair stays `Decimal` (an `Int` lifts exactly, a `Float` promotes the
/// pair to `Float`). Division by zero follows IEEE 754 (`±inf` / `nan`) on
/// every backend rather than trapping — `Int` division-by-zero behaviour
/// differs across backends, so it is never emitted. A null on either side
/// nulls the output cell.
pub impl Div for Expr with fn div(self, other) {
  Expr::of_node(@ir.ExprNode::Binary(@ir.BinOp::Div, self.node, other.node))
}

///|
pub extend Expr with Div::{div}

///|
/// `a.floor_div(b)` — floor (integer) division, rounding the quotient toward
/// negative infinity. Named, not an operator: MoonBit's `//` is a line
/// comment. Same-dtype `Int / Int → Int` (`-7 // 2 = -4`, not the `-3`
/// truncation gives); any `Float` operand promotes the result to `Float`
/// (`floor(a / b)`). `Int` division by zero yields a **null** cell (integers
/// have no infinity, and a backend integer divide would trap); `Float`
/// division by zero follows IEEE 754 (`±inf` / `nan`) like `/`. A null on
/// either side nulls the output cell; a non-numeric operand raises
/// `TypeMismatch`.
pub fn Expr::floor_div(self : Expr, other : Expr) -> Expr {
  Expr::of_node(
    @ir.ExprNode::Binary(@ir.BinOp::FloorDiv, self.node, other.node),
  )
}

///|
/// `a.modulo(b)` — remainder (a named method — `%` maps to no `Expr`
/// operator). Same-dtype `Int / Int → Int` carrying the dividend's sign
/// (`-7 % 2 = -1`); any `Float` operand promotes to `Float`, the remainder
/// keeping the dividend's sign there too (`fmod` — not the IEEE 754
/// remainder, whose quotient rounds to nearest).
/// `Int` modulo by zero yields a **null** cell (as for `floor_div`); `Float`
/// modulo by zero is `NaN`. A null on either side nulls the output cell; a
/// non-numeric operand raises `TypeMismatch`.
pub fn Expr::modulo(self : Expr, other : Expr) -> Expr {
  Expr::of_node(@ir.ExprNode::Binary(@ir.BinOp::Mod, self.node, other.node))
}

///|
/// `a.pow(b)` — exponentiation, **always `Float`** (`Int` operands promote to
/// `Double`, like `/`): total for every base / exponent — a negative exponent,
/// a negative or fractional base, and overflow all resolve under IEEE 754
/// (`0.0 ** 0.0 = 1.0`, an out-of-range result is `±inf`, an invalid one
/// `NaN`). A null on either side nulls the output cell; a non-numeric operand
/// raises `TypeMismatch`.
pub fn Expr::pow(self : Expr, other : Expr) -> Expr {
  Expr::of_node(@ir.ExprNode::Binary(@ir.BinOp::Pow, self.node, other.node))
}

///|
/// `a.atan2(b)` — the two-argument arctangent `atan2(a, b)` (angle of the
/// point `(b, a)`), **always `Float`** (`Int` operands promote to `Double`,
/// like `/`), total under IEEE 754 — the sign of a zero operand is
/// observable (`atan2(±0.0, -1.0) = ±π`), and a `NaN` on either side gives
/// `NaN`. A null on either side nulls the output cell; a non-numeric
/// operand raises `TypeMismatch`.
pub fn Expr::atan2(self : Expr, other : Expr) -> Expr {
  Expr::of_node(@ir.ExprNode::Binary(@ir.BinOp::Atan2, self.node, other.node))
}

///|
/// `a.hypot(b)` — the Euclidean norm `sqrt(a² + b²)` computed without
/// intermediate overflow, **always `Float`** (`Int` operands promote to
/// `Double`, like `/`), total under IEEE 754; `hypot(±0.0, x)` treats the
/// zero's sign as unobservable, matching `abs`. A null on either side nulls
/// the output cell; a non-numeric operand raises `TypeMismatch`.
pub fn Expr::hypot(self : Expr, other : Expr) -> Expr {
  Expr::of_node(@ir.ExprNode::Binary(@ir.BinOp::Hypot, self.node, other.node))
}

///|
/// `a & b` — logical AND over `Bool` expressions, with Kleene three-valued
/// null semantics (`false & null = false`, `true & null = null`). `&` is
/// MoonBit's only overloadable conjunction (`&&` is built-in short-circuit
/// syntax). For chains that read better without operators, the impl method
/// itself is the alias: `a.land(b)` — `and` is a MoonBit reserved word
/// (mutual recursion), so the core trait's own spelling serves instead.
pub impl BitAnd for Expr with fn land(self, other) {
  Expr::of_node(@ir.ExprNode::Binary(@ir.BinOp::And, self.node, other.node))
}

///|
pub extend Expr with BitAnd::{land}

///|
/// `a | b` — logical OR over `Bool` expressions, with Kleene three-valued
/// null semantics (`true | null = true`, `false | null = null`). Same
/// operator-choice rationale as `&`; the method alias is likewise the impl
/// spelling, `a.lor(b)` (paired with `land` rather than a lone `or`).
pub impl BitOr for Expr with fn lor(self, other) {
  Expr::of_node(@ir.ExprNode::Binary(@ir.BinOp::Or, self.node, other.node))
}

///|
pub extend Expr with BitOr::{lor}

///|
/// `-e` — numeric negation. `Int` negation wraps on `Int64` minimum
/// (MoonBit semantics — total, never aborts); `Float` follows IEEE 754;
/// a `Decimal` takes the engine's exact negation (the zero sign flips as
/// a value).
pub impl Neg for Expr with fn neg(self) {
  Expr::of_node(@ir.ExprNode::Unary(@ir.UnOp::Neg, self.node))
}

///|
pub extend Expr with Neg::{neg}

///|
/// `a.abs()` — absolute value. `Int → Int` (`Int64::MIN` wraps, like `Neg`);
/// `Float → Float` (`|NaN| = NaN`, `|-0.0| = 0.0`); `Decimal → Decimal`
/// (the engine's exact absolute value, NaN passing). A null stays null; a
/// non-numeric operand raises `TypeMismatch`.
pub fn Expr::abs(self : Expr) -> Expr {
  Expr::of_node(@ir.ExprNode::Unary(@ir.UnOp::Abs, self.node))
}

///|
/// `a.floor()` — round toward −∞ to an integer value. `Float → Float`; `Int →
/// Int` unchanged (an integer is its own floor). `±inf` / `NaN` pass through.
/// A null stays null; a non-numeric operand raises `TypeMismatch`.
pub fn Expr::floor(self : Expr) -> Expr {
  Expr::of_node(@ir.ExprNode::Unary(@ir.UnOp::Floor, self.node))
}

///|
/// `a.ceil()` — round toward +∞ to an integer value. `Float → Float`; `Int →
/// Int` unchanged. `±inf` / `NaN` pass through. A null stays null; a
/// non-numeric operand raises `TypeMismatch`.
pub fn Expr::ceil(self : Expr) -> Expr {
  Expr::of_node(@ir.ExprNode::Unary(@ir.UnOp::Ceil, self.node))
}

///|
/// `a.sign()` — `-1` / `0` / `+1` by sign, in the operand's own dtype (`Int →
/// Int`, `Float → Float`). `Float` `NaN` stays `NaN` and `±0.0` gives `0.0`. A
/// null stays null; a non-numeric operand raises `TypeMismatch`.
pub fn Expr::sign(self : Expr) -> Expr {
  Expr::of_node(@ir.ExprNode::Unary(@ir.UnOp::Sign, self.node))
}

///|
/// `a.round()` — round to the nearest integer value, ties to even (banker's
/// rounding: `2.5` and `3.5` both round to `2` and `4`, `0.5 → 0`).
/// `Float → Float`; `Int → Int` unchanged (an integer is its own rounding).
/// `±inf` / `NaN` pass through and `±0.0` keeps its sign. A null stays null;
/// a non-numeric operand raises `TypeMismatch`. `decimals` (default `0`)
/// rounds to that many decimal places — on a `Float`, `decimals=2` sends
/// `1.005` to `1.0` or `1.01` as binary floating point dictates; a
/// `Decimal` operand takes the engine's exact quantize (ties to even, NaN
/// and ±∞ passing, an impossible target a NaN cell). A negative `decimals`
/// clamps to `0`, and an `Int` column is the identity at any setting. So is
/// a place finer than the value's own resolution: `round(decimals=20)`
/// returns `123456.789` unchanged rather than perturbing it by an ulp. (The
/// other rounding modes remain a deferred additive refinement; this is the
/// ties-to-even form.)
pub fn Expr::round(self : Expr, decimals~ : Int32 = 0) -> Expr {
  Expr::of_node(
    @ir.ExprNode::Unary(
      @ir.UnOp::Round(if decimals < 0 { 0 } else { decimals }),
      self.node,
    ),
  )
}

///|
/// `a.sin()` — the sine, **always `Float`** (`Int` promotes to `Double`, like
/// `/`): `sin(±inf)` / `sin(NaN)` are `NaN` under IEEE 754. A null stays
/// null; a non-numeric operand raises `TypeMismatch`.
pub fn Expr::sin(self : Expr) -> Expr {
  Expr::of_node(@ir.ExprNode::Unary(@ir.UnOp::Sin, self.node))
}

///|
/// `a.cos()` — the cosine, **always `Float`** (`Int` promotes to `Double`,
/// like `/`): `cos(±inf)` / `cos(NaN)` are `NaN` under IEEE 754. A null stays
/// null; a non-numeric operand raises `TypeMismatch`.
pub fn Expr::cos(self : Expr) -> Expr {
  Expr::of_node(@ir.ExprNode::Unary(@ir.UnOp::Cos, self.node))
}

///|
/// `a.tan()` — the tangent, **always `Float`** (`Int` promotes to `Double`,
/// like `/`); `tan(±π/2)` is finite only as rounded input dictates and
/// `tan(±inf)` / `tan(NaN)` are `NaN` under IEEE 754. A null stays null; a
/// non-numeric operand raises `TypeMismatch`.
pub fn Expr::tan(self : Expr) -> Expr {
  Expr::of_node(@ir.ExprNode::Unary(@ir.UnOp::Tan, self.node))
}

///|
/// `a.asin()` — the arcsine, **always `Float`** (`Int` promotes to `Double`,
/// like `/`); a cell outside the `[-1, 1]` domain (including `±inf`) is
/// `NaN` under IEEE 754. A null stays null; a non-numeric operand raises
/// `TypeMismatch`.
pub fn Expr::asin(self : Expr) -> Expr {
  Expr::of_node(@ir.ExprNode::Unary(@ir.UnOp::Asin, self.node))
}

///|
/// `a.acos()` — the arccosine, **always `Float`** (`Int` promotes to
/// `Double`, like `/`); a cell outside the `[-1, 1]` domain (including
/// `±inf`) is `NaN` under IEEE 754. A null stays null; a non-numeric operand
/// raises `TypeMismatch`.
pub fn Expr::acos(self : Expr) -> Expr {
  Expr::of_node(@ir.ExprNode::Unary(@ir.UnOp::Acos, self.node))
}

///|
/// `a.atan()` — the arctangent, **always `Float`** (`Int` promotes to
/// `Double`, like `/`), total under IEEE 754. A null stays null; a
/// non-numeric operand raises `TypeMismatch`.
pub fn Expr::atan(self : Expr) -> Expr {
  Expr::of_node(@ir.ExprNode::Unary(@ir.UnOp::Atan, self.node))
}

///|
/// `a.sinh()` — the hyperbolic sine, **always `Float`** (`Int` promotes to
/// `Double`, like `/`); an out-of-range result is `±inf` under IEEE 754. A
/// null stays null; a non-numeric operand raises `TypeMismatch`.
pub fn Expr::sinh(self : Expr) -> Expr {
  Expr::of_node(@ir.ExprNode::Unary(@ir.UnOp::Sinh, self.node))
}

///|
/// `a.cosh()` — the hyperbolic cosine, **always `Float`** (`Int` promotes to
/// `Double`, like `/`); an out-of-range result is `±inf` under IEEE 754. A
/// null stays null; a non-numeric operand raises `TypeMismatch`.
pub fn Expr::cosh(self : Expr) -> Expr {
  Expr::of_node(@ir.ExprNode::Unary(@ir.UnOp::Cosh, self.node))
}

///|
/// `a.tanh()` — the hyperbolic tangent, **always `Float`** (`Int` promotes
/// to `Double`, like `/`), total under IEEE 754 (`tanh(±inf) = ±1`). A null
/// stays null; a non-numeric operand raises `TypeMismatch`.
pub fn Expr::tanh(self : Expr) -> Expr {
  Expr::of_node(@ir.ExprNode::Unary(@ir.UnOp::Tanh, self.node))
}

///|
/// `a.asinh()` — the inverse hyperbolic sine, **always `Float`** (`Int`
/// promotes to `Double`, like `/`), total under IEEE 754. A null stays null;
/// a non-numeric operand raises `TypeMismatch`.
pub fn Expr::asinh(self : Expr) -> Expr {
  Expr::of_node(@ir.ExprNode::Unary(@ir.UnOp::Asinh, self.node))
}

///|
/// `a.acosh()` — the inverse hyperbolic cosine, **always `Float`** (`Int`
/// promotes to `Double`, like `/`); a cell below `1` (including `±inf`'s
/// domain miss and negatives) is `NaN` under IEEE 754. A null stays null; a
/// non-numeric operand raises `TypeMismatch`.
pub fn Expr::acosh(self : Expr) -> Expr {
  Expr::of_node(@ir.ExprNode::Unary(@ir.UnOp::Acosh, self.node))
}

///|
/// `a.atanh()` — the inverse hyperbolic tangent, **always `Float`** (`Int`
/// promotes to `Double`, like `/`); a cell outside `(-1, 1)` is `NaN` except
/// `±1` itself, which gives `±inf` under IEEE 754. A null stays null; a
/// non-numeric operand raises `TypeMismatch`.
pub fn Expr::atanh(self : Expr) -> Expr {
  Expr::of_node(@ir.ExprNode::Unary(@ir.UnOp::Atanh, self.node))
}

///|
/// `a.ln()` — the natural logarithm, **always `Float`** (`Int` promotes to
/// `Double`, like `/`); `ln(0)` is `-inf`, a negative cell is `NaN`, under
/// IEEE 754. A null stays null; a non-numeric operand raises `TypeMismatch`.
pub fn Expr::ln(self : Expr) -> Expr {
  Expr::of_node(@ir.ExprNode::Unary(@ir.UnOp::Ln, self.node))
}

///|
/// `a.log2()` — the base-2 logarithm, **always `Float`** (`Int` promotes to
/// `Double`, like `/`); `log2(0)` is `-inf`, a negative cell is `NaN`, under
/// IEEE 754. A null stays null; a non-numeric operand raises `TypeMismatch`.
pub fn Expr::log2(self : Expr) -> Expr {
  Expr::of_node(@ir.ExprNode::Unary(@ir.UnOp::Log2, self.node))
}

///|
/// `a.log10()` — the base-10 logarithm, **always `Float`** (`Int` promotes
/// to `Double`, like `/`); `log10(0)` is `-inf`, a negative cell is `NaN`,
/// under IEEE 754. A null stays null; a non-numeric operand raises
/// `TypeMismatch`.
pub fn Expr::log10(self : Expr) -> Expr {
  Expr::of_node(@ir.ExprNode::Unary(@ir.UnOp::Log10, self.node))
}

///|
/// `a.exp()` — the exponential, **always `Float`** (`Int` promotes to
/// `Double`, like `/`); an out-of-range result is `+inf` under IEEE 754
/// (`exp(-inf) = 0`). A null stays null; a non-numeric operand raises
/// `TypeMismatch`.
pub fn Expr::exp(self : Expr) -> Expr {
  Expr::of_node(@ir.ExprNode::Unary(@ir.UnOp::Exp, self.node))
}

///|
/// `a.cbrt()` — the cube root, **always `Float`** (`Int` promotes to
/// `Double`, like `/`), exact on every `Double` including negatives and
/// `±inf` (`cbrt(-8) = -2`); only `NaN` maps to `NaN`. A null stays null; a
/// non-numeric operand raises `TypeMismatch`.
pub fn Expr::cbrt(self : Expr) -> Expr {
  Expr::of_node(@ir.ExprNode::Unary(@ir.UnOp::Cbrt, self.node))
}

///|
/// `a.sqrt()` — the square root, **always `Float`** (`Int` promotes to
/// `Double`, like `/`); a negative cell is `NaN` and `sqrt(±0.0) = ±0.0`
/// under IEEE 754. A null stays null; a non-numeric operand raises
/// `TypeMismatch`.
pub fn Expr::sqrt(self : Expr) -> Expr {
  Expr::of_node(@ir.ExprNode::Unary(@ir.UnOp::Sqrt, self.node))
}

///|
/// `a.eq(b)` — elementwise equality, producing a `Bool` column. The whole
/// comparison family is methods, not operators: MoonBit pins the `Eq` /
/// `Compare` traits to `Bool` / `Int` returns, so they cannot build an
/// `Expr` — and the postfix method binds tighter than `&` / `|` anyway, so
/// `a.gt(x) & b.lt(y)` needs no parentheses. A null on either side nulls
/// the output cell.
pub fn Expr::eq(self : Expr, other : Expr) -> Expr {
  Expr::of_node(@ir.ExprNode::Binary(@ir.BinOp::Eq, self.node, other.node))
}

///|
/// `a.ne(b)` — elementwise inequality (`Bool` column, null-propagating).
pub fn Expr::ne(self : Expr, other : Expr) -> Expr {
  Expr::of_node(@ir.ExprNode::Binary(@ir.BinOp::Ne, self.node, other.node))
}

///|
/// `a.lt(b)` — elementwise `<` (`Bool` column, null-propagating).
pub fn Expr::lt(self : Expr, other : Expr) -> Expr {
  Expr::of_node(@ir.ExprNode::Binary(@ir.BinOp::Lt, self.node, other.node))
}

///|
/// `a.le(b)` — elementwise `<=` (`Bool` column, null-propagating).
pub fn Expr::le(self : Expr, other : Expr) -> Expr {
  Expr::of_node(@ir.ExprNode::Binary(@ir.BinOp::Le, self.node, other.node))
}

///|
/// `a.gt(b)` — elementwise `>` (`Bool` column, null-propagating).
pub fn Expr::gt(self : Expr, other : Expr) -> Expr {
  Expr::of_node(@ir.ExprNode::Binary(@ir.BinOp::Gt, self.node, other.node))
}

///|
/// `a.ge(b)` — elementwise `>=` (`Bool` column, null-propagating).
pub fn Expr::ge(self : Expr, other : Expr) -> Expr {
  Expr::of_node(@ir.ExprNode::Binary(@ir.BinOp::Ge, self.node, other.node))
}

///|
/// `a.is_in(members)` — a `Bool` column, `true` where the cell equals one of
/// the literal `members`. Each member is compared exactly as `a.eq(lit(member))`
/// would — the general path is an OR of `eq` over the set, and a
/// `String` / `Bool` / `Int` / `Float` / `Date` / `Timestamp` / `Decimal`
/// column whose members share its dtype takes an equivalent single-pass
/// membership test instead: `Int` / `Float`
/// members compare across types exactly (no `2^53` collision), and a member
/// whose dtype cannot compare with the column raises `TypeMismatch`. A `Null`
/// member matches nothing (it has no value to equal), an empty set is `false`
/// for every present cell, and a null cell yields null.
pub fn Expr::is_in(self : Expr, members : Array[@types.Scalar]) -> Expr {
  Expr::of_node(@ir.ExprNode::IsIn(self.node, members.copy()))
}

///|
/// `a.is_between(lo, hi)` — a `Bool` column, `true` where `a` falls in the
/// range. `closed` picks which endpoints count: `Both` (the default) is
/// `lo <= a <= hi`, `Left` / `Right` open the other end, and `None`
/// excludes both. Equivalent to the matching `ge` / `gt` and `le` / `lt` pair
/// joined by `land` — it inherits their exact `Int`/`Float` ordering, `String`
/// / `Bool` ordering, Kleene null propagation, and `TypeMismatch` on an
/// unorderable pair — but as a dedicated node the operand `a` is evaluated
/// once.
pub fn Expr::is_between(
  self : Expr,
  lo : Expr,
  hi : Expr,
  closed~ : @types.ClosedInterval = Both,
) -> Expr {
  Expr::of_node(@ir.ExprNode::IsBetween(self.node, lo.node, hi.node, closed))
}

///|
/// Kleene logical negation of a `Bool` expression (`not(null) = null`).
/// A method because MoonBit has no overloadable unary `~` / `!`.
pub fn Expr::not(self : Expr) -> Expr {
  Expr::of_node(@ir.ExprNode::Unary(@ir.UnOp::Not, self.node))
}

///|
/// `Bool` column that is `true` where the operand is null. Reads validity
/// only, so the result is itself never null (total).
pub fn Expr::is_null(self : Expr) -> Expr {
  Expr::of_node(@ir.ExprNode::Unary(@ir.UnOp::IsNull, self.node))
}

///|
/// `Bool` column that is `true` where the operand is non-null — the
/// complement of `is_null`, equally total.
pub fn Expr::is_not_null(self : Expr) -> Expr {
  Expr::of_node(@ir.ExprNode::Unary(@ir.UnOp::IsNotNull, self.node))
}

///|
/// `Bool` column that is `true` where the operand holds the IEEE `NaN` value.
/// The operand must be numeric: an `Int` cell is never `NaN` (`false`), a
/// `Float` or `Decimal` cell is tested by its own `is_nan`, and a
/// non-numeric operand is a `TypeMismatch` at evaluation. Unlike `is_null`,
/// this *propagates*
/// nulls — a missing cell is neither NaN nor not, so the result cell is
/// null — since `NaN` is a real value distinct from a missing one. Building
/// the node is total.
pub fn Expr::is_nan(self : Expr) -> Expr {
  Expr::of_node(@ir.ExprNode::Unary(@ir.UnOp::IsNan, self.node))
}

///|
/// `Bool` column that is `true` where the operand is a non-`NaN` numeric value
/// — the complement of `is_nan` on non-null cells, over `Float` and
/// `Decimal` alike, propagating nulls the same way (a missing cell stays
/// null). Same numeric-operand requirement.
pub fn Expr::is_not_nan(self : Expr) -> Expr {
  Expr::of_node(@ir.ExprNode::Unary(@ir.UnOp::IsNotNan, self.node))
}

///|
/// Replace every `NaN` cell of `self` with `value`, keeping the non-`NaN`
/// cells (including true nulls) verbatim. The dual of `fill_null`: where
/// `fill_null` replaces missing cells and leaves `NaN` (a value) alone,
/// `fill_nan` replaces `NaN` and leaves nulls alone.
///
/// It evaluates exactly like
/// `when(self.is_not_nan()).then(self).otherwise(value)` — **named after
/// `self`** (the operand), and a null cell — for which `is_not_nan` is null
/// — falls through the Kleene ternary to a null result, never to `value`.
/// The branches unify their dtype like any ternary (`Int` meets `Float` by
/// promoting to `Float`, any other mismatch is a `TypeMismatch`). Unlike
/// that ternary spelling, the dedicated `FillNan` node holds (and
/// evaluates) `self` once, so a chain of fills stays linear in tree size
/// and work. Building the node is total.
pub fn Expr::fill_nan(self : Expr, value : Expr) -> Expr {
  Expr::of_node(@ir.ExprNode::FillNan(self.node, value.node))
}

///|
/// Replace every null cell of `self` with `value`, keeping the non-null
/// cells verbatim — a coalesce of `self` over `value` when `value` is
/// itself a column. `value` is any expression: a literal (`lit_int(0)`),
/// another column (`col("fallback")`), or a computed tree.
///
/// It evaluates exactly like
/// `when(self.is_not_null()).then(self).otherwise(value)` — the result is
/// **named after `self`** (the filled column), never after `value`, so
/// `with_columns([col("x").fill_null(...)])` replaces `"x"` in place. The
/// branches must unify their dtype the way a ternary's do — `Int` meets
/// `Float` by promoting to `Float`, any other mismatch is a `TypeMismatch`
/// at evaluation. A non-null `NaN` is a *value* (validity 1), so it is
/// kept, not filled; only true nulls are replaced. Unlike that ternary
/// spelling, the dedicated `FillNull` node holds (and evaluates) `self`
/// once, so the chained-coalesce idiom
/// (`col("a").fill_null(col("b")).fill_null(lit_int(0))`) stays linear in
/// tree size and work — the lowering embedded `self` twice and grew
/// exponentially with chain length. Building the node is total; errors
/// surface when a consuming verb evaluates it — and the `value` branch is
/// evaluated even where nothing needs filling, so `fill_null(lit(Scalar::Null))`
/// is an `Unsupported` from the null literal, not a no-op.
pub fn Expr::fill_null(self : Expr, value : Expr) -> Expr {
  Expr::of_node(@ir.ExprNode::FillNull(self.node, value.node))
}

///|
/// Shift the operand's cells by `n` positions: a positive `n` moves values
/// down — each row reads the cell `n` rows above, SQL's `LAG` — a negative
/// one moves them up (`LEAD`), and `n = 0` is the
/// identity. The `n` vacated edge slots take `fill_value~` (a `Scalar` that
/// must type like the operand, `Null` by default for a plain gap). Nulls
/// are values: they shift with everything else, and a shifted-in gap is
/// `fill_value`, not the shifted-out neighbour's null. Building is total;
/// a mistyped fill surfaces as `TypeMismatch` at evaluation.
pub fn Expr::shift(
  self : Expr,
  n : Int32,
  fill_value~ : @types.Scalar = @types.Scalar::Null,
) -> Expr {
  Expr::of_node(
    @ir.ExprNode::Positional(@ir.PositionalOp::Shift(n, fill_value), self.node),
  )
}

///|
/// Cell-wise difference against the cell `n` rows above (default `n = 1`):
/// exactly the semantics of `self - self.shift(n)` — the leading `n` slots
/// null, a null in either operand null, and the subtraction under the
/// arithmetic kernel's dtype rules (`Int` stays `Int`, a `Float` operand
/// promotes) — but carried by a dedicated node that embeds the operand
/// once, so a chained difference stays linear where the composition
/// embedded it twice and grew exponentially with chain length. There is no
/// length-changing spelling here — no variant drops the nulled rows.
pub fn Expr::diff(self : Expr, n~ : Int32 = 1) -> Expr {
  Expr::of_node(@ir.ExprNode::Diff(self.node, n))
}

///|
/// Running sum of the operand's non-null cells: a null
/// slot keeps its null while the running total skips it, a `NaN` enters the
/// total and stays. Numeric only. `reverse~` accumulates from the end.
pub fn Expr::cum_sum(self : Expr, reverse~ : Bool = false) -> Expr {
  Expr::of_node(
    @ir.ExprNode::Positional(@ir.PositionalOp::CumSum(reverse), self.node),
  )
}

///|
/// Running minimum of the operand's non-null cells,
/// with `cum_sum`'s null / `reverse~` rules; a `NaN` is skipped (the
/// extrema rule, not the sum's). Numeric only.
pub fn Expr::cum_min(self : Expr, reverse~ : Bool = false) -> Expr {
  Expr::of_node(
    @ir.ExprNode::Positional(@ir.PositionalOp::CumMin(reverse), self.node),
  )
}

///|
/// Running maximum of the operand's non-null cells — `cum_min` with the
/// order reversed, sharing every rule.
pub fn Expr::cum_max(self : Expr, reverse~ : Bool = false) -> Expr {
  Expr::of_node(
    @ir.ExprNode::Positional(@ir.PositionalOp::CumMax(reverse), self.node),
  )
}

///|
/// Running product of the operand's non-null cells,
/// with `cum_sum`'s null / `NaN` / `reverse~` rules. Numeric only.
pub fn Expr::cum_prod(self : Expr, reverse~ : Bool = false) -> Expr {
  Expr::of_node(
    @ir.ExprNode::Positional(@ir.PositionalOp::CumProd(reverse), self.node),
  )
}

///|
/// Running count of the operand's non-null cells,
/// total over every dtype: a null slot repeats the count the prior cell
/// reached (`[x, k, null, d]` counts `1, 2, 2, 3`). Always an `Int` column.
/// `reverse~` counts from the end.
pub fn Expr::cum_count(self : Expr, reverse~ : Bool = false) -> Expr {
  Expr::of_node(
    @ir.ExprNode::Positional(@ir.PositionalOp::CumCount(reverse), self.node),
  )
}

///|
/// Rank the operand's cells among its non-null cells: `how~` picks the tie
/// rule (`Average` default — the mean of the tied ranks, a `Float` column;
/// `Min` / `Max` / `Dense` / `Ordinal` an `Int` column), `descending~`
/// flips the order, ties keep input order, null cells stay null, and a
/// `NaN` ranks past every other value (the total order `sort` uses).
pub fn Expr::rank(
  self : Expr,
  how~ : @types.RankMethod = @types.RankMethod::Average,
  descending~ : Bool = false,
) -> Expr {
  Expr::of_node(
    @ir.ExprNode::Positional(@ir.PositionalOp::Rank(how, descending), self.node),
  )
}

///|
/// The stable permutation that would sort the operand: an `Int` column
/// holding, for each output row, the operand position that lands there —
/// non-null positions ordered by value (ties in input order), the null
/// positions' own indices placed per `nulls_last~` (`false` mirrors the
/// sort kernel's nulls-first default). `descending~` flips the value
/// order. Feed it to `gather` to reorder a frame.
pub fn Expr::arg_sort(
  self : Expr,
  descending~ : Bool = false,
  nulls_last~ : Bool = false,
) -> Expr {
  Expr::of_node(
    @ir.ExprNode::Positional(
      @ir.PositionalOp::ArgSort(descending, nulls_last),
      self.node,
    ),
  )
}

///|
/// The rolling family's shared doc — the seven verbs below differ only in
/// the statistic, so their contract is stated once: each output cell is the
/// statistic over a `window_size`-wide window ending at that row (the
/// trailing window), computed only where the window holds at least
/// `min_samples` non-null cells (omitted: every cell — any null makes the
/// window null). `center~` moves the label to the window's middle
/// (`floor(window_size / 2)` cells before it), so both edges turn
/// null under the default `min_samples`. Nulls are skipped by the counting
/// and the statistic alike; a `NaN` is a value (it counts toward
/// `min_samples`, propagates through sum / mean / std / variance / median,
/// and is skipped by min / max). `sum` / `min` / `max` keep the operand's
/// dtype, the statistics are `Float`; a single-value window has no sample
/// standard deviation / variance and reduces that window to null. Numeric
/// only — a non-numeric operand is `TypeMismatch`, and `window_size < 1` or
/// a `min_samples` outside `[1, window_size]` raises `InvalidOperation` at
/// evaluation (building stays total).
fn Expr::rolling_of(
  self : Expr,
  stat : @ir.RollStat,
  window_size : Int32,
  min_samples? : Int32,
  center~ : Bool,
) -> Expr {
  Expr::of_node(
    @ir.ExprNode::Positional(
      @ir.PositionalOp::Rolling(stat, window_size, min_samples, center),
      self.node,
    ),
  )
}

///|
/// Rolling sum over a `window_size`-wide trailing window — the shared
/// rolling contract, the statistic keeping the operand's dtype.
pub fn Expr::rolling_sum(
  self : Expr,
  window_size : Int32,
  min_samples? : Int32,
  center~ : Bool = false,
) -> Expr {
  self.rolling_of(Sum, window_size, min_samples?, center~)
}

///|
/// Rolling arithmetic mean over a `window_size`-wide trailing window —
/// always `Float`.
pub fn Expr::rolling_mean(
  self : Expr,
  window_size : Int32,
  min_samples? : Int32,
  center~ : Bool = false,
) -> Expr {
  self.rolling_of(Mean, window_size, min_samples?, center~)
}

///|
/// Rolling minimum over a `window_size`-wide trailing window — `NaN`
/// skipped, the operand's dtype kept.
pub fn Expr::rolling_min(
  self : Expr,
  window_size : Int32,
  min_samples? : Int32,
  center~ : Bool = false,
) -> Expr {
  self.rolling_of(Min, window_size, min_samples?, center~)
}

///|
/// Rolling maximum over a `window_size`-wide trailing window —
/// `rolling_min` with the order reversed.
pub fn Expr::rolling_max(
  self : Expr,
  window_size : Int32,
  min_samples? : Int32,
  center~ : Bool = false,
) -> Expr {
  self.rolling_of(Max, window_size, min_samples?, center~)
}

///|
/// Rolling sample standard deviation (`ddof = 1`) over a `window_size`-wide
/// trailing window — `Float`; a single-value window has no sample
/// denominator and is null.
pub fn Expr::rolling_std(
  self : Expr,
  window_size : Int32,
  min_samples? : Int32,
  center~ : Bool = false,
) -> Expr {
  self.rolling_of(Std, window_size, min_samples?, center~)
}

///|
/// Rolling sample variance (`ddof = 1`) over a `window_size`-wide trailing
/// window (spelled out — `var` is a reserved word).
pub fn Expr::rolling_variance(
  self : Expr,
  window_size : Int32,
  min_samples? : Int32,
  center~ : Bool = false,
) -> Expr {
  self.rolling_of(Var, window_size, min_samples?, center~)
}

///|
/// Rolling median over a `window_size`-wide trailing window — always
/// `Float` (`Int` widens), the two middles averaged on an even count.
pub fn Expr::rolling_median(
  self : Expr,
  window_size : Int32,
  min_samples? : Int32,
  center~ : Bool = false,
) -> Expr {
  self.rolling_of(Median, window_size, min_samples?, center~)
}

///|
/// The `ewm_*` family's shared doc — the three verbs differ only in the
/// statistic, so their contract is stated once: each output cell is the
/// exponentially-weighted statistic of every value up to that row, blended
/// by `alpha ∈ (0, 1]` — given as `span~` (`alpha = 2 / (span + 1)`,
/// `span > 1`) or `alpha~`, at least one of the two; when both are given,
/// `span~` wins and `alpha~` is ignored (the builder reads `alpha~` only
/// when no `span~` was given, so a double-set build is exactly the
/// span-only tree). `adjust~` (default `true`)
/// keeps the earlier samples' full weight; the `adjust=false` form is the
/// recursive blend `y = (1 - alpha) * y + alpha * x`, and the variance is
/// the recursive second raw moment minus `y^2`. A null cell nulls the output but the recurrence
/// carries per `ignore_nulls~`: `true` (not the default) skips the cell
/// entirely, `false` lets its weight decay as if a value had been seen.
/// Cells stay null until `min_samples~` non-null values have occurred.
/// The deviation / variance are the biased estimator (the unbiased
/// correction is not carried). Always `Float`; numeric operand only — a
/// non-numeric operand is `TypeMismatch` and a bad `alpha` / `span` /
/// `min_samples` raises `InvalidOperation` at evaluation (building stays
/// total).
fn Expr::ewm_of(
  self : Expr,
  stat : @ir.EwmStat,
  span? : Double,
  alpha? : Double,
  adjust~ : Bool,
  min_samples~ : Int32,
  ignore_nulls~ : Bool,
) -> Expr {
  // Span first, alpha only when no span was given — the two-`Some` case
  // keeps a defined winner rather than dropping both into the `0.0`
  // sentinel, where it would be indistinguishable from neither-given.
  let a = match (span, alpha) {
    // `span` must exceed 1: 1 would decode to alpha 1, which is a legal
    // `alpha~` but outside the span parameter's documented envelope. A
    // negative sentinel keeps the builder total and lets evaluation
    // raise the shared InvalidOperation.
    (Some(s), _) => if s <= 1.0 { Some(-1.0) } else { Some(2.0 / (s + 1.0)) }
    (None, Some(a)) => Some(a)
    _ => None
  }
  Expr::of_node(
    @ir.ExprNode::Positional(
      @ir.PositionalOp::Ewm(
        stat,
        a.unwrap_or(0.0),
        adjust,
        min_samples,
        ignore_nulls,
      ),
      self.node,
    ),
  )
}

///|
/// Exponentially-weighted mean — the shared `ewm_*` contract.
pub fn Expr::ewm_mean(
  self : Expr,
  span? : Double,
  alpha? : Double,
  adjust~ : Bool = true,
  min_samples~ : Int32 = 1,
  ignore_nulls~ : Bool = false,
) -> Expr {
  self.ewm_of(EwmMean, span?, alpha?, adjust~, min_samples~, ignore_nulls~)
}

///|
/// Exponentially-weighted standard deviation — the shared `ewm_*`
/// contract, the biased estimator (always `Float`, the square root of
/// `ewm_variance`).
pub fn Expr::ewm_std(
  self : Expr,
  span? : Double,
  alpha? : Double,
  adjust~ : Bool = true,
  min_samples~ : Int32 = 1,
  ignore_nulls~ : Bool = false,
) -> Expr {
  self.ewm_of(EwmStd, span?, alpha?, adjust~, min_samples~, ignore_nulls~)
}

///|
/// Exponentially-weighted variance — the shared `ewm_*` contract, the
/// biased estimator (always `Float`).
pub fn Expr::ewm_variance(
  self : Expr,
  span? : Double,
  alpha? : Double,
  adjust~ : Bool = true,
  min_samples~ : Int32 = 1,
  ignore_nulls~ : Bool = false,
) -> Expr {
  self.ewm_of(EwmVariance, span?, alpha?, adjust~, min_samples~, ignore_nulls~)
}

///|
/// Evaluate this expression once per `keys` group, stitched back to the
/// frame's rows — the window wrapper. Inside a group, an aggregating
/// inner (`.sum()`, `.mean()`, …) broadcasts its single cell over the
/// group's rows; a group-length inner (`.rank()`, `.shift(n)`,
/// `.cum_sum()`, …) lands cell-for-cell; any other length raises
/// `InvalidOperation` at evaluation. The output column is named after the
/// inner expression (alias it to rename). Key semantics mirror
/// `group_by`: each key is an expression, a null key forms its own group,
/// and groups hold first-appearance order (invisible in the output, which
/// is row-aligned). An `over` inside an `over` — in the inner or in a key
/// — and an `over` inside an `agg` expression are both refused at
/// evaluation; building stays total. The optimizer fences the whole
/// wrapper: no predicate or projection crosses a stage that defines one.
pub fn Expr::over(self : Expr, keys : Array[Expr]) -> Expr {
  Expr::of_node(@ir.ExprNode::Over(self.node, keys.map(k => k.node())))
}

///|
/// Sum of the operand over the evaluation scope (whole frame, or one group
/// under `agg`). Inherits `Series::sum` semantics: NaN propagates, nulls
/// are skipped, a `Decimal` operand sums as a `Decimal` value (an
/// overflow is ±∞), non-numeric operands are `TypeMismatch`.
pub fn Expr::sum(self : Expr) -> Expr {
  Expr::of_node(@ir.ExprNode::Agg(@series.ReduceOp::Sum, self.node))
}

///|
/// Mean of the operand over the evaluation scope (`Series::mean`
/// semantics: NaN propagates, nulls are skipped).
pub fn Expr::mean(self : Expr) -> Expr {
  Expr::of_node(@ir.ExprNode::Agg(@series.ReduceOp::Mean, self.node))
}

///|
/// Minimum of the operand over the evaluation scope (`Series::min`
/// semantics: NaN and nulls are skipped).
pub fn Expr::min(self : Expr) -> Expr {
  Expr::of_node(@ir.ExprNode::Agg(@series.ReduceOp::Min, self.node))
}

///|
/// Maximum of the operand over the evaluation scope (`Series::max`
/// semantics: NaN and nulls are skipped).
pub fn Expr::max(self : Expr) -> Expr {
  Expr::of_node(@ir.ExprNode::Agg(@series.ReduceOp::Max, self.node))
}

///|
/// Count of non-null cells of the operand over the evaluation scope
/// (`Series::count` semantics).
pub fn Expr::count(self : Expr) -> Expr {
  Expr::of_node(@ir.ExprNode::Agg(@series.ReduceOp::Count, self.node))
}

///|
/// Sample standard deviation of the operand over the evaluation scope
/// (`ddof = 1`): NaN propagates through the mean, nulls are skipped, fewer
/// than two non-null cells reduce to null, and a non-numeric operand is
/// `TypeMismatch`. Always a `Float`.
pub fn Expr::std(self : Expr) -> Expr {
  Expr::of_node(@ir.ExprNode::Agg(@series.ReduceOp::Std, self.node))
}

///|
/// Sample variance of the operand over the evaluation scope (`ddof = 1`); the
/// square of `std`, with the identical null / NaN / dtype rules. Always a
/// `Float`. Spelled `variance` because `var` is a reserved MoonBit word (the
/// `with_alias` / `.land()` situation).
pub fn Expr::variance(self : Expr) -> Expr {
  Expr::of_node(@ir.ExprNode::Agg(@series.ReduceOp::Var, self.node))
}

///|
/// Median of the operand over the evaluation scope. Nulls are skipped, and a
/// `NaN` propagates (like `sum` / `mean`; `min` / `max` are the order
/// statistics that skip it, and `sort` orders `NaN` as the largest value). An
/// all-missing scope reduces to null, and a non-numeric operand is
/// `TypeMismatch`. Always a `Float` (`Int` widens), so an even count averages
/// its two middles.
pub fn Expr::median(self : Expr) -> Expr {
  Expr::of_node(@ir.ExprNode::Agg(@series.ReduceOp::Median, self.node))
}

///|
/// `q`-th quantile of the operand over the evaluation scope (default
/// `interpolation=Nearest`): the sorted non-null cells read at `q * (m - 1)`,
/// so an even count picks a middle cell rather than averaging (`Linear`
/// gives the median's average). Nulls are skipped, a `NaN` propagates (the
/// `median` rule), an all-missing scope reduces to null, a non-numeric
/// operand is `TypeMismatch`, and a `q` outside `[0, 1]` is
/// `InvalidOperation` at evaluation — tree building stays total. Always a
/// `Float` (`Int` widens).
pub fn Expr::quantile(
  self : Expr,
  q : Double,
  interpolation~ : @series.QuantileInterpolation = @series.QuantileInterpolation::Nearest,
) -> Expr {
  Expr::of_node(
    @ir.ExprNode::Agg(@series.ReduceOp::Quantile(q, interpolation), self.node),
  )
}

///|
/// Number of distinct values of the operand over the evaluation scope
/// (`Series::n_unique` semantics: a null cell counts as one distinct value,
/// every NaN is one bucket, `-0.0` folds into `+0.0`). Total over every
/// dtype, never null — an `Int`.
pub fn Expr::n_unique(self : Expr) -> Expr {
  Expr::of_node(@ir.ExprNode::Agg(@series.ReduceOp::NUnique, self.node))
}

///|
/// First cell of the operand over the evaluation scope, in row order, keeping
/// the operand's dtype. Positional — a null first cell is null, an empty scope
/// is null, and a present `NaN` passes through verbatim.
pub fn Expr::first(self : Expr) -> Expr {
  Expr::of_node(@ir.ExprNode::Agg(@series.ReduceOp::First, self.node))
}

///|
/// Window-local position of the minimum over the evaluation scope, as an
/// `Int` — `min`'s positional twin. Total over every dtype (`NaN` skipped
/// like `min`), a tie keeps the **earliest** position (deterministic), and
/// an empty / all-null scope reduces to null.
pub fn Expr::arg_min(self : Expr) -> Expr {
  Expr::of_node(@ir.ExprNode::Agg(@series.ReduceOp::ArgMin, self.node))
}

///|
/// Window-local position of the maximum over the evaluation scope — `arg_min`
/// with the order reversed, sharing its dtype-total, `NaN`-skipping, and
/// earliest-tie rules.
pub fn Expr::arg_max(self : Expr) -> Expr {
  Expr::of_node(@ir.ExprNode::Agg(@series.ReduceOp::ArgMax, self.node))
}

///|
/// Last cell of the operand over the evaluation scope, in row order, keeping
/// the operand's dtype. The positional mirror of `first`.
pub fn Expr::last(self : Expr) -> Expr {
  Expr::of_node(@ir.ExprNode::Agg(@series.ReduceOp::Last, self.node))
}

///|
/// Cast the operand to `target` at evaluation time, delegating to
/// `Series::cast` (so the supported dtype pairs — and the `Unsupported`
/// cases — are exactly the eager ones).
pub fn Expr::cast(self : Expr, target : @types.DataType) -> Expr {
  Expr::of_node(@ir.ExprNode::Cast(self.node, target))
}

///|
/// Name the result column (`(col("revenue") - col("cost"))
/// .with_alias("profit")`). Without an alias, an expression is named after
/// its leftmost column reference, or `"literal"` for a column-less tree.
/// Called `with_alias` — `alias` itself is a MoonBit reserved word.
pub fn Expr::with_alias(self : Expr, name : String) -> Expr {
  Expr::of_node(@ir.ExprNode::Alias(self.node, name))
}

///|
/// Replace each null cell with the nearest present value **above** it — a
/// leading null run before any present cell stays null. `limit?` caps how
/// many consecutive null slots a single present value may fill (`None` =
/// unlimited — a run longer than the limit keeps its tail null); `limit`
/// below 1 is `InvalidOperation` at evaluation. Dtype-generic — the values
/// copied are the operand's own cells. Positional, so a row permutation is
/// observable (the optimizer fences it).
pub fn Expr::forward_fill(self : Expr, limit? : Int32) -> Expr {
  Expr::of_node(
    @ir.ExprNode::Positional(@ir.PositionalOp::ForwardFill(limit), self.node),
  )
}

///|
/// Replace each null cell with the nearest present value **below** it —
/// `forward_fill`'s mirror, trailing null runs staying null, with the same
/// `limit?` cap and dtype-generic copying.
pub fn Expr::backward_fill(self : Expr, limit? : Int32) -> Expr {
  Expr::of_node(
    @ir.ExprNode::Positional(@ir.PositionalOp::BackwardFill(limit), self.node),
  )
}

///|
/// Whether each cell is a finite number — a present `Float` or `Decimal`
/// cell unless it is `NaN` or an infinity; a present `Int` cell always; a
/// null cell null (Kleene). Numeric only — a non-numeric operand is
/// `TypeMismatch`.
pub fn Expr::is_finite(self : Expr) -> Expr {
  Expr::of_node(@ir.ExprNode::Unary(@ir.UnOp::IsFinite, self.node))
}

///|
/// Whether each cell is an infinity — the `Float` and `Decimal` infinities
/// alone (`NaN` is a value, not an infinity: `false` here and under
/// `is_finite` both); a present `Int` cell never; a null cell null. Numeric
/// only.
pub fn Expr::is_infinite(self : Expr) -> Expr {
  Expr::of_node(@ir.ExprNode::Unary(@ir.UnOp::IsInfinite, self.node))
}

///|
/// Clamp each cell into `[lower?, upper?]`: a cell below `lower?` becomes
/// it, one above `upper?` becomes it, one inside passes through, and a null
/// cell stays null (the bounds are not applied to it). A **null bound cell
/// leaves the operand cell untouched** — a null bound is no bound on that
/// side, not a null answer. Either bound may be omitted — one-sided clamps —
/// and both omitted is the identity. With both bounds given the lower clamp
/// runs first, so a degenerate pair (`lower?` above `upper?`) clamps every
/// cell to `upper?`. Carried by a dedicated node that embeds the operand
/// once — the nested `when` composition embedded it four times — so a
/// chained clamp stays linear. Dtype unification and the `NaN`-stays-put
/// reading (no comparison holds against `NaN`) are the comparison kernel's
/// own. The result keeps the operand's own name, so a column bound does
/// not hand `with_columns` the bound's name.
pub fn Expr::clip(self : Expr, lower? : Expr, upper? : Expr) -> Expr {
  match (lower, upper) {
    (None, None) => self
    (Some(lo), Some(hi)) =>
      Expr::of_node(@ir.ExprNode::Clip(self.node, Some(lo.node), Some(hi.node)))
    (Some(lo), None) =>
      Expr::of_node(@ir.ExprNode::Clip(self.node, Some(lo.node), None))
    (None, Some(hi)) =>
      Expr::of_node(@ir.ExprNode::Clip(self.node, None, Some(hi.node)))
  }
}

///|
/// The `dt_*` family's shared doc — a `Date` or `Timestamp` operand's
/// calendar components and a `Timestamp` operand's clock components, each
/// an `Int` column with null cells kept null, any other dtype a
/// `TypeMismatch` at evaluation (building stays total). The components
/// come from the same calendar math the ISO renderings compose, so
/// `dt_year` / `dt_month` / `dt_day` read back exactly what the cell's own
/// date half displays and `dt_hour` .. `dt_microsecond` the six fraction
/// digits beside it.
fn Expr::dt_component(self : Expr, op : @ir.UnOp) -> Expr {
  Expr::of_node(@ir.ExprNode::Unary(op, self.node))
}

///|
/// The calendar year of each `Date` or `Timestamp` cell — the shared
/// `dt_*` contract, the component being the four-digit year.
pub fn Expr::dt_year(self : Expr) -> Expr {
  self.dt_component(@ir.UnOp::DtYear)
}

///|
/// The calendar month of each `Date` or `Timestamp` cell, `1`–`12`.
pub fn Expr::dt_month(self : Expr) -> Expr {
  self.dt_component(@ir.UnOp::DtMonth)
}

///|
/// The day of the month of each `Date` or `Timestamp` cell, `1`–`31`.
pub fn Expr::dt_day(self : Expr) -> Expr {
  self.dt_component(@ir.UnOp::DtDay)
}

///|
/// The ISO weekday of each `Date` or `Timestamp` cell — Monday `1` through
/// Sunday `7` (the epoch is a Thursday, and dates before 1970 land on the
/// right day too; a `Timestamp` reads its date half).
pub fn Expr::dt_day_of_week(self : Expr) -> Expr {
  self.dt_component(@ir.UnOp::DtWeekday)
}

///|
/// The hour of the day of each `Timestamp` cell, `0`–`23` — the shared
/// `dt_*` contract over the clock half; a `Date` operand is a
/// `TypeMismatch` (it names no time of day).
pub fn Expr::dt_hour(self : Expr) -> Expr {
  self.dt_component(@ir.UnOp::DtHour)
}

///|
/// The minute of the hour of each `Timestamp` cell, `0`–`59`.
pub fn Expr::dt_minute(self : Expr) -> Expr {
  self.dt_component(@ir.UnOp::DtMinute)
}

///|
/// The second of the minute of each `Timestamp` cell, `0`–`59`.
pub fn Expr::dt_second(self : Expr) -> Expr {
  self.dt_component(@ir.UnOp::DtSecond)
}

///|
/// The microsecond of the second of each `Timestamp` cell, `0`–`999999` —
/// together with the other clock verbs it reads back exactly the six
/// fraction digits the cell's own rendering shows.
pub fn Expr::dt_microsecond(self : Expr) -> Expr {
  self.dt_component(@ir.UnOp::DtMicrosecond)
}

///|
/// How many times each cell's own value occurs in the column — an `Int`
/// per cell, keyed by the shared distinct normalisation (`NaN` one bucket,
/// `-0.0` folded, a null its own bucket: a null cell reports the null
/// count). Total over every dtype.
pub fn Expr::unique_counts(self : Expr) -> Expr {
  Expr::of_node(
    @ir.ExprNode::Positional(@ir.PositionalOp::UniqueCounts, self.node),
  )
}

///|
/// Whether each cell is its value's **first** occurrence — a `Bool` per
/// cell, the shared distinct keying, so the first null is first-distinct.
/// The complement filter to `unique(keep=First)`:
/// `filter(col(x).is_first_distinct())` keeps one row per distinct value
/// in first-appearance order.
pub fn Expr::is_first_distinct(self : Expr) -> Expr {
  Expr::of_node(
    @ir.ExprNode::Positional(@ir.PositionalOp::IsFirstDistinct, self.node),
  )
}

///|
/// Whether each cell is its value's **last** occurrence — the trailing
/// mirror of `is_first_distinct`.
pub fn Expr::is_last_distinct(self : Expr) -> Expr {
  Expr::of_node(
    @ir.ExprNode::Positional(@ir.PositionalOp::IsLastDistinct, self.node),
  )
}

///|
/// The most frequent non-null value over the evaluation scope — total over
/// every dtype, nulls skipped, keeping the operand's dtype. A tie keeps the
/// **first-appearing** value among the tied — one deterministic answer. An
/// empty / all-null scope reduces to null.
pub fn Expr::mode(self : Expr) -> Expr {
  Expr::of_node(@ir.ExprNode::Agg(@series.ReduceOp::Mode, self.node))
}
