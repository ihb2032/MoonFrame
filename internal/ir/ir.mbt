// The expression AST, module-internal. `ExprNode` and its operator tags are
// the shape an `Expr` wraps and the shape `frame`'s evaluator and optimizer
// walk. Keeping them in an internal package makes them a hard,
// language-enforced boundary — a downstream module cannot import this package
// at all — rather than a documentation convention, so the AST genuinely cannot
// leak into the public surface. The public `Expr` handle above it
// is buildable but **opaque** (no variants to match from outside); only the
// in-module engine reads the `ExprNode` stored inside it. The
// constructible-by-callers `ClosedInterval` belongs to the value-type layer.
//
// A node's children are `ExprNode`, not the `Expr` wrapper: the wrapper
// references this package for its field, so this package cannot reference the
// wrapper back without a cycle. `expr` bridges the two — its constructors
// unwrap child `Expr`s to `ExprNode`, and its walks wrap `ExprNode` children
// back into `Expr`.

///|
/// The expression AST. `pub(all)` so `expr` can construct nodes and the engine
/// (`frame`) can `match` them, but reachable only inside this module.
/// The variant tour is carried by the public `Expr` handle's documentation, the
/// public face.
pub(all) enum ExprNode {
  Col(String)
  Lit(@types.Scalar)
  LitSeries(@series.Series)
  Binary(BinOp, ExprNode, ExprNode)
  Unary(UnOp, ExprNode)
  Agg(@series.ReduceOp, ExprNode)
  Str(StrOp, ExprNode)
  Positional(PositionalOp, ExprNode)
  Cast(ExprNode, @types.DataType)
  Alias(ExprNode, String)
  Ternary(ExprNode, ExprNode, ExprNode)
  FillNull(ExprNode, ExprNode)
  FillNan(ExprNode, ExprNode)
  Diff(ExprNode, Int32)
  Clip(ExprNode, ExprNode?, ExprNode?)
  IsIn(ExprNode, ArrayView[@types.Scalar])
  IsBetween(ExprNode, ExprNode, ExprNode, @types.ClosedInterval)
  Map(
    String,
    ArrayView[ExprNode],
    (Array[@types.Scalar]) -> @types.Scalar raise @types.DataError,
  )
  MapBatches(
    String,
    ArrayView[ExprNode],
    Bool,
    (Array[@series.Series]) -> @series.Series raise @types.DataError,
  )
  Over(ExprNode, Array[ExprNode])
}

///|
/// The immediate sub-nodes of a node, left to right — the one place the AST's
/// recursive *shape* is encoded, and only the shape. Every walk rides this for
/// its descent: the engine's `referenced_columns` / `output_name` (via
/// the `Expr` handle) and the lazy optimizer's `row_stable` /
/// `group_cell_stable`.
/// What none of them inherits from here is the *semantics* of a new variant.
/// `referenced_columns` alone is uniform enough to be automatic; the others
/// classify per variant — naming (the `leftmost_name` rule, where
/// `Alias` / `LitSeries` / `Ternary` mean something particular) and pushdown
/// soundness (row-local vs value barrier vs shape barrier) are decisions, so a
/// variant added here fails to compile against their exhaustive `match`es until
/// each one is made. The demand reaches one level further for the operator
/// tags: a variant that only *carries* a tag would hand a new member the
/// container's verdict silently, so the soundness matches enumerate the tag
/// members too (`UnOp` / `StrOp` in `row_stable`, `BinOp` in
/// `signed_zero_safe`, `ReduceOp` in `group_cell_stable`). That is the
/// intended sequence, not an inconvenience.
///
/// A `Ternary` lists all three arms, condition first; a `Map` walks its
/// inputs' view (no copy — the callback only reads); leaves (`Col` / `Lit`
/// / `LitSeries`) call nothing. Total, and allocation-free: every engine
/// walk rides this for its descent without materialising a per-node array.
pub fn ExprNode::each_child(self : ExprNode, f : (ExprNode) -> Unit) -> Unit {
  match self {
    Col(_) | Lit(_) | LitSeries(_) => ()
    Binary(_, l, r) => {
      f(l)
      f(r)
    }
    Unary(_, e)
    | Agg(_, e)
    | Str(_, e)
    | Positional(_, e)
    | Cast(e, _)
    | Alias(e, _) => f(e)
    Ternary(c, t, fl) => {
      f(c)
      f(t)
      f(fl)
    }
    FillNull(o, v) | FillNan(o, v) => {
      f(o)
      f(v)
    }
    Diff(e, _) => f(e)
    // Only the bounds that exist are children; an omitted side is no node at
    // all, so the walk never sees a `None` as a child.
    Clip(x, lo, hi) => {
      f(x)
      if lo is Some(l) {
        f(l)
      }
      if hi is Some(h) {
        f(h)
      }
    }
    IsIn(e, _) => f(e)
    IsBetween(x, lo, hi, _) => {
      f(x)
      f(lo)
      f(hi)
    }
    Map(_, inputs, _) =>
      for e in inputs {
        f(e)
      }
    MapBatches(_, inputs, _, _) =>
      for e in inputs {
        f(e)
      }
    // The windowed expression first, then its key expressions left to
    // right — both are read columns for the walks that keep inputs alive,
    // and both are rewritten by the rename walk below.
    Over(inner, keys) => {
      f(inner)
      for k in keys {
        f(k)
      }
    }
  }
}

///|
/// The immediate sub-nodes as an array, left to right — the package's own
/// convenience form of `each_child` for the walks that need the children
/// together (the leftmost-name rule reads them in order). A fresh array every
/// call, built over the same single shape encoding, so a caller cannot
/// alias — and mutate — a `Map` node's own inputs.
fn ExprNode::children(self : ExprNode) -> Array[ExprNode] {
  let kids : Array[ExprNode] = []
  self.each_child(k => kids.push(k))
  kids
}

///|
/// A bottom-up fold over the expression tree — the walk shape the engine's
/// analyses and rewrites share. Discovery emits every node ahead of its
/// descendants while recording each node's child count; iterating that
/// emission backwards then hands `visit` each node with its children's
/// already-folded values in **input order** (the value stack yields them
/// last-first, so the walk reverses the pop — a `Binary`'s operands and an
/// `IsBetween`'s operand and bounds are not interchangeable). Explicit
/// stacks, not the call stack — a machine-built expression of any depth
/// folds without overflowing and aborting. Total; `each_child` is the only
/// place the tree's shape is spelled, so a variant added to `ExprNode`
/// joins this walk the moment it declares its children there.
pub fn[T] ExprNode::fold_postorder(
  self : ExprNode,
  visit : (ExprNode, Array[T]) -> T,
) -> T {
  let discover : Array[ExprNode] = [self]
  let order : Array[ExprNode] = []
  let arities : Array[Int32] = []
  for ;; {
    match discover.pop() {
      None => break
      Some(node) => {
        let mut count = 0
        order.push(node)
        node.each_child(k => {
          discover.push(k)
          count += 1
        })
        arities.push(count)
      }
    }
  }
  let values : Array[T] = []
  for i = order.length() - 1; i >= 0; i = i - 1 {
    values.push(visit(order[i], pop_in_order(values, arities[i])))
  }
  values[values.length() - 1]
}

///|
/// The gated twin of `fold_postorder`, for the rewrites that treat some
/// subtrees as opaque units: `descends` says which nodes' children enter
/// the walk — any other node is an opaque unit whose value `unit` hands
/// out directly, a sealed box the fold neither walks nor rebuilds. Every
/// descended node combines through `visit` exactly as the plain fold
/// does. The gate itself stays an exhaustive `match` at the caller (which
/// shapes stay opaque is a semantic decision per rewrite, so a variant
/// added to `ExprNode` fails that match until it picks a side).
pub fn[T] ExprNode::fold_postorder_opaque(
  self : ExprNode,
  descends : (ExprNode) -> Bool,
  unit : (ExprNode) -> T,
  visit : (ExprNode, Array[T]) -> T,
) -> T {
  let discover : Array[ExprNode] = [self]
  let order : Array[ExprNode] = []
  let arities : Array[Int32] = []
  for ;; {
    match discover.pop() {
      None => break
      Some(node) =>
        if descends(node) {
          let mut count = 0
          order.push(node)
          node.each_child(k => {
            discover.push(k)
            count += 1
          })
          arities.push(count)
        } else {
          order.push(node)
          arities.push(-1)
        }
    }
  }
  let values : Array[T] = []
  for i = order.length() - 1; i >= 0; i = i - 1 {
    if arities[i] < 0 {
      values.push(unit(order[i]))
    } else {
      values.push(visit(order[i], pop_in_order(values, arities[i])))
    }
  }
  values[values.length() - 1]
}

///|
/// Pop `arity` values off a fold's value stack and return them in input
/// order. The stack yields children last-first, so the result reverses the
/// pop; `arity` 0 reads an empty array (a leaf visits with no children).
fn[T] pop_in_order(stack : Array[T], arity : Int32) -> Array[T] {
  let popped : Array[T] = []
  for _ in 0..<arity {
    popped.push(stack[stack.length() - 1])
    let _ = stack.pop()
  }
  Array::makei(popped.length(), k => popped[popped.length() - 1 - k])
}

///|
/// Rebuild one node over new children, every other payload — operator tags,
/// literals, aliases, the `Map` / `MapBatches` closures — carried verbatim:
/// the tree-shaped twin of `each_child`, and the one place the tree's
/// *reassembly* shape is spelled. The kids array carries only the children
/// that exist, in the `each_child` order (a `Clip`'s omitted bound is no
/// slot at all, an `Over`'s keys are the tail), so the original node's own
/// structure decides which slot each rebuilt kid returns to. Exhaustive on
/// purpose, like `each_child`: a variant added to `ExprNode` fails this
/// match until its rebuild arm exists, so no child can hide under an
/// unrewritten payload.
pub fn ExprNode::rebuild_children(
  self : ExprNode,
  kids : Array[ExprNode],
) -> ExprNode {
  match self {
    Col(_) | Lit(_) | LitSeries(_) => self
    Binary(op, _, _) => Binary(op, kids[0], kids[1])
    Unary(op, _) => Unary(op, kids[0])
    Agg(op, _) => Agg(op, kids[0])
    Str(op, _) => Str(op, kids[0])
    Positional(op, _) => Positional(op, kids[0])
    Cast(_, target) => Cast(kids[0], target)
    Alias(_, name) => Alias(kids[0], name)
    Ternary(_, _, _) => Ternary(kids[0], kids[1], kids[2])
    FillNull(_, _) => FillNull(kids[0], kids[1])
    FillNan(_, _) => FillNan(kids[0], kids[1])
    Diff(_, n) => Diff(kids[0], n)
    Clip(_, lo, hi) => {
      fn take(present : Bool, idx : Int32) -> ExprNode? {
        if present {
          Some(kids[idx])
        } else {
          None
        }
      }
      Clip(
        kids[0],
        take(lo is Some(_), 1),
        take(hi is Some(_), if lo is Some(_) { 2 } else { 1 }),
      )
    }
    IsIn(_, members) => IsIn(kids[0], members)
    IsBetween(_, _, _, closed) => IsBetween(kids[0], kids[1], kids[2], closed)
    Map(label, _, f) => Map(label, kids.copy(), f)
    MapBatches(label, _, returns_bool, f) =>
      MapBatches(label, kids.copy(), returns_bool, f)
    // The rebuilt keys are the tail of the kids array (the `each_child`
    // order: the windowed expression first, then one key each).
    Over(_, keys) => {
      let rebuilt : Array[ExprNode] = Array::makei(keys.length(), k => {
        kids[k + 1]
      })
      Over(kids[0], rebuilt)
    }
  }
}

///|
/// Rewrite every `Col` reference through `mapping`, keeping any name the
/// mapping does not carry. The tree-shaped twin of `children`: the same
/// shape-only walk, rebuilding each node over its rewritten children with
/// every other payload — operator tags, literals, aliases, the `Map` /
/// `MapBatches` closures — carried verbatim, so the result evaluates the
/// same expression against a frame that bears the new spellings. Total.
///
/// Rides `fold_postorder` — iterative, like every engine walk, so a
/// machine-built predicate of any depth renames without overflowing the
/// stack — with the rebuild delegated to `rebuild_children`, the one
/// exhaustive shape match; only the `Col` renaming is this walk's own.
pub fn ExprNode::rename_columns(
  self : ExprNode,
  mapping : Map[String, String],
) -> ExprNode {
  self.fold_postorder((node, kids) => {
    match node {
      Col(name) =>
        match mapping.get(name) {
          Some(renamed) => Col(renamed)
          None => node
        }
      _ => node.rebuild_children(kids)
    }
  })
}

///|
/// Binary operator tag carried by `Binary`. `And` / `Or` are the Kleene
/// three-valued logical connectives (`&` / `|` at the call site), and `Atan2`
/// / `Hypot` are the two-argument math functions spelled as methods.
#derive(Eq, Debug)
pub(all) enum BinOp {
  Add
  Sub
  Mul
  Div
  FloorDiv
  Mod
  Pow
  Atan2
  Hypot
  Eq
  Ne
  Lt
  Le
  Gt
  Ge
  And
  Or
}

///|
pub extend BinOp with Eq::{equal, not_equal}

///|
pub extend BinOp with Debug::{to_repr}

///|
/// Unary operator tag carried by `Unary`. `Neg` is numeric negation, `Not` is
/// Kleene logical negation, the null probes `IsNull` / `IsNotNull` read validity
/// only, the NaN probes `IsNan` / `IsNotNan` test for the IEEE `NaN` value,
/// the finiteness probes `IsFinite` / `IsInfinite` the IEEE `NaN` /
/// infinity split (an `Int` cell is always finite, never either), the
/// calendar `Dt*` members read a `Date` or `Timestamp` cell's calendar
/// components (ISO weekday, Monday 1 through Sunday 7) while the clock
/// `Dt*` members read a `Timestamp` cell's time-of-day, `Round` carries its
/// decimal-place count, and the `Sin` .. `Sqrt` members are the
/// always-`Float` elementwise math functions (trigonometric, hyperbolic and
/// inverse-hyperbolic, logarithmic, exponential, and root), routed through
/// `core/math` / the `Double` builtin.
#derive(Eq, Debug)
pub(all) enum UnOp {
  Neg
  Not
  IsNull
  IsNotNull
  IsNan
  IsNotNan
  IsFinite
  IsInfinite
  DtYear
  DtMonth
  DtDay
  DtWeekday
  DtHour
  DtMinute
  DtSecond
  DtMicrosecond
  Abs
  Floor
  Ceil
  Sign
  Round(Int32)
  Sin
  Cos
  Tan
  Asin
  Acos
  Atan
  Sinh
  Cosh
  Tanh
  Asinh
  Acosh
  Atanh
  Ln
  Log2
  Log10
  Exp
  Cbrt
  Sqrt
}

///|
pub extend UnOp with Eq::{equal, not_equal}

///|
pub extend UnOp with Debug::{to_repr}

///|
/// String-operation tag carried by `Str` — the lowered forms of the
/// `Expr::str_*` namespace, the parameterised ones carrying their literal
/// arguments so a tag is self-contained and structurally comparable. Not one
/// variant per method: a method whose argument selects the matching mode lowers
/// to a different tag per mode, which is why the regex variants
/// (`ContainsRegex` / `ReplaceRegex` / `ReplaceAllRegex` / `Extract` /
/// `CountMatches`, each carrying a POSIX pattern) outnumber the `literal?`-taking
/// methods that reach them, and why `StripChars` and `StripCharsCustom` are two
/// tags for one method.
#derive(Eq, Debug)
pub(all) enum StrOp {
  ToUppercase
  ToLowercase
  StripChars
  LenChars
  Contains(String)
  StartsWith(String)
  EndsWith(String)
  Replace(String, String)
  ReplaceAll(String, String)
  Reverse
  PadStart(Int32, Char)
  PadEnd(Int32, Char)
  ContainsRegex(String)
  ReplaceRegex(String, String)
  ReplaceAllRegex(String, String)
  Extract(String, Int32)
  CountMatches(String)
  Slice(Int32, Int32?)
  LenBytes
  StripCharsCustom(String)
  SplitGet(String, Int32)
  ZFill(Int32)
}

///|
pub extend StrOp with Eq::{equal, not_equal}

///|
/// Which statistic a `Rolling` window computes: `sum` / `mean` / `min` /
/// `max` / `std` / `var` / `median`. Named by no public signature — the
/// builders spell the verb, the tag carries it — so it stays inside the
/// AST package.
#derive(Eq, Debug)
pub(all) enum RollStat {
  Sum
  Mean
  Min
  Max
  Std
  Var
  Median
}

///|
pub extend RollStat with Eq::{equal, not_equal}

///|
pub extend RollStat with Debug::{to_repr}

///|
/// Positional operator tag carried by `Positional` — the history-dependent
/// transforms whose cell at row `i` reads the operand's cells at other rows:
/// `Shift(n, fill)` moves values by `n` (positive `n` = SQL `LAG` — a value
/// lands `n` rows below — vacated slots taking `fill`, `Null` for a plain
/// gap); the `Cum*` family accumulates with the `Bool` flag naming
/// `reverse` (a null slot keeps its null, the running aggregate skips it);
/// `Rank(method, descending)` numbers the non-null cells per
/// `@types.RankMethod`; `ArgSort(descending, nulls_last)` emits the stable
/// permutation that would sort the operand. Every member keeps the
/// operand's dtype except `CumCount` / `Rank` non-`Average` / `ArgSort` /
/// `UniqueCounts` (`Int`), `IsFirstDistinct` / `IsLastDistinct` (`Bool`), and
/// `Rank(Average)` / `Rolling(Mean | Std | Var | Median)` / `Ewm` (`Float`).
///
/// `Rolling(stat, window, min_samples, center)` is the windowed half: the
/// `stat` over a `window`-wide trailing window (centred under `center`,
/// the label at the middle with `floor(window/2)` elements before it),
/// computed only where the window holds at least `min_samples` non-null
/// cells (`None` = every cell). Numeric only; `Sum` /
/// `Min` / `Max` keep the operand dtype, the rest are `Float`.
///
/// `Ewm(stat, alpha, adjust, min_samples, ignore_nulls)` is the
/// exponentially-weighted half: each cell the normalised-ratio form under
/// `adjust=true`, or the recursive blend `y = (1 - alpha) * y_prev + alpha * x`
/// under `adjust=false`, carried across nulls per `ignore_nulls` and
/// gated to null until `min_samples` non-null cells have been seen.
/// Always `Float`, numeric operand only.
#derive(Eq, Debug)
pub(all) enum PositionalOp {
  Shift(Int32, @types.Scalar)
  CumSum(Bool)
  CumMin(Bool)
  CumMax(Bool)
  CumProd(Bool)
  CumCount(Bool)
  Rank(@types.RankMethod, Bool)
  ArgSort(Bool, Bool)
  Rolling(RollStat, Int32, Int32?, Bool)
  ForwardFill(Int32?)
  BackwardFill(Int32?)
  UniqueCounts
  IsFirstDistinct
  IsLastDistinct
  Ewm(EwmStat, Double, Bool, Int32, Bool)
}

///|
/// The exponentially-weighted statistic — mean, or the standard deviation /
/// variance derived from the running second moment (the biased estimator;
/// the unbiased correction is not carried).
#derive(Eq, Debug)
pub(all) enum EwmStat {
  EwmMean
  EwmStd
  EwmVariance
}

///|
pub extend EwmStat with Eq::{equal, not_equal}

///|
pub extend EwmStat with Debug::{to_repr}

///|
pub extend PositionalOp with Eq::{equal, not_equal}

///|
pub extend PositionalOp with Debug::{to_repr}

///|
pub extend StrOp with Debug::{to_repr}
