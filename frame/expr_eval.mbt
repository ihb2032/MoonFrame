///|
/// Vectorized evaluation of `Expr` against a `DataFrame` — the
/// engine behind `DataFrame::with_columns` (and every other expression
/// consumer: `select` / `filter` / `agg`).
///
/// Evaluation is a DataFrame question, not an expression-tree one: what a
/// column name resolves to, what shape a result must have, which error
/// surfaces first, and how a scope narrows the rows. The reading and the
/// arithmetic sit below it — `series` owns a column's cells and the
/// kernel layer the vectorized pass over them, and this package reaches
/// both through helpers that hand back a `Series`, a scalar, or a fresh
/// array. It holds no column buffer of its own; the layering guard refuses
/// the import that would let it.
///
/// The public `Expr` is an opaque handle; the AST it wraps is a
/// module-internal `ExprNode`. Evaluation enters through
/// the `Expr::node()` seam and matches the `ExprNode` tree
/// directly — the walk is over the AST node, not the handle, and a
/// downstream module can reach neither.
///
/// `scope` is the ordered row-index set an expression is evaluated under:
/// `[0, nrows)` for whole-frame contexts, a group's row indices under
/// `agg`.
///
/// **The length contract**, which every consuming verb enforces through
/// `broadcast_series` and none of them restates: a result of `|scope|`
/// cells passes through, a length-1 result (a literal, an aggregation)
/// broadcasts over the scope — down to zero rows on an empty one — and **any
/// other length raises `LengthMismatch`**. The built-in algebra only ever
/// produces the first two, which is why the third is easy to forget; the two
/// nodes carrying a caller's own data do not. A `lit_series(s)` keeps `s`'s own
/// length and a `map_batches` closure returns whatever length it likes, so a
/// three-row frame and a two-cell series is the `LengthMismatch` case, not a
/// silently reshaped frame. Under `agg` the contract narrows to one cell per
/// group, since a group's reduction is a single value.
///
/// Semantics, in one place (every rule inherited
/// from the existing `Series` / `Scalar` surface, no new invention):
/// - **Arithmetic** (`+ - *`): `Int op Int → Int`, any `Float` operand
///   promotes to `Float`, `Decimal` arithmetic stays `Decimal` (`Int` lifts
///   exactly, `Float` promotes to `Float`), and `+` / `-` also cover temporal
///   pairs (`Date` / `Timestamp` / `Duration`); a null on either side nulls
///   the output cell, and any other operand pair is `TypeMismatch`. `Int`
///   arithmetic wraps (MoonBit `Int64` — total, never aborts); `Float` follows
///   IEEE 754, so NaN propagates as a value.
/// - **Division** (`/`): always `Float`, `Int` operands
///   promote; division by zero follows IEEE 754 (`±inf` / `nan`) on every
///   backend — `Int` division by zero is backend-divergent, so it is
///   never emitted.
/// - **Comparisons** (`eq/ne/lt/le/gt/ge`): produce `Bool`; `Int ↔ Float`
///   compare **exactly** — the `Int64` is never promoted to `Double`, so two
///   distinct values cannot collide above `2^53` (`cmp_int_double`,
///   over the numeric primitives `int64_eq_double` /
///   `int64_lt_double` / `double_lt_int64`), `String` compares by `compare_string_lex`
///   (dictionary order, not MoonBit's shortlex), `Bool` orders
///   `false < true`; mixed non-numeric pairs are `TypeMismatch`. A null
///   on either side nulls the cell; NaN is a *value* under IEEE 754
///   (`NaN == NaN` is `false`, every other comparison with NaN is
///   `false`, `ne` is `true`) — the comparison kernel's own matrix.
/// - **Logic** (`&` / `|` / `not`): `Bool` operands only, Kleene
///   three-valued (`false & null = false`, `true | null = true`,
///   `not(null) = null`).
/// - **Null probes** (`is_null` / `is_not_null`): read validity only —
///   total, the output is never null.
/// - **String namespace** (`str_to_uppercase` / `str_contains` / …): apply a
///   `StrOp` to each cell of a String operand — case (`to_uppercase` /
///   `to_lowercase`), `strip_chars` (the Unicode `White_Space` set by
///   default, or a given charset), the length probes `len_chars` / `len_bytes` (Int), the shape
///   transforms `reverse` / `pad_start` / `pad_end` / `zfill` / `slice` /
///   `split_get`, the literal predicates `contains` /
///   `starts_with` / `ends_with` (Bool), and the literal substitutions
///   `replace` (first) / `replace_all` (all), plus the regex operations
///   (`str_contains` / `str_replace` / `str_replace_all` with `literal=false`,
///   and `str_extract` / `str_count_matches`), implemented in the
///   kernel's string pass. Null cells stay null and a non-String operand is a
///   `TypeMismatch`; a literal operation is total per value, but a regex
///   operation compiles its pattern once per evaluation and may raise
///   `InvalidOperation` for an invalid pattern — the one non-total path.
/// - **Aggregations** (`sum/mean/min/max/count/std/var/median/n_unique/
///   first/last`): reduce the operand over
///   the scope to a length-1 column through the shared reduce kernel —
///   `sum` / `mean` / `std` / `var` / `median` propagate NaN and reject
///   non-numeric dtypes (`median` numeric-only; `min` / `max` are the ones
///   that skip it),
///   `count` counts non-null cells, `n_unique` the distinct values (a null
///   cell among them),
///   and `first` / `last` are positional. This enumeration is the
///   evaluator-side view of rules the series reducer's header states
///   canonically — change them there first. One deliberate divergence: an
///   empty / all-null `mean` is a **null cell**, not
///   `InvalidOperation` — per-group reductions (E4) must be able to
///   produce a null for an all-null group.
/// - **Map** (`map_elements` / `map_many`, the closure escape hatch): apply
///   an opaque host closure row by row across the input columns (each cell a
///   `Scalar`, a null as `Scalar::Null`, the closure called for every row
///   and free to `raise`). The output dtype is the first non-null result's,
///   except that a mix of `Int` and `Float` results promotes to `Float` (the
///   engine's `Int ↔ Float` rule) rather than nulling the minority. An
///   all-null result has no non-null cell to fix the dtype, so it borrows the
///   leftmost input's *logical dtype* and yields an all-null column of
///   that dtype (a null-returning map is tolerated) — the dtype only,
///   never that input's storage backend, which the result decides from its own
///   content like any computed column. Any input can be that witness, a literal
///   included; only a *zero-input* map (nothing to borrow a dtype from, e.g.
///   `map_many([], _ => Null)`) has no dtype witness and raises
///   `Unsupported`, as for the `Null` literal.
///   The map's height follows its inputs, like every other expression: a
///   *column* input makes it frame-tall, so over an empty scope the closure
///   runs zero times and the result is an empty column (dtype mirrored from
///   the leftmost input); an *all-literal* map (every input length-1, no
///   column read) is length-1 like a bare `lit`, so the closure runs once and
///   the one result broadcasts even over a 0-row frame — the same all-constant
///   projection rule that makes `select([lit])` a single row at any height.
/// - **Literal series** (`lit_series`): the embedded `Series` is returned
///   verbatim, the data analogue of a scalar literal's length-1 column. Its
///   length is the series' own; the consumers broadcast it like any other
///   result — a length-1 series fills the scope, a frame-tall one passes
///   through, anything else is `LengthMismatch`. It reads no frame column, so
///   evaluation never raises on the frame's contents.
/// - **Backend convention**: a *computed*
///   result converges onto the `Numeric` fast path whenever it is an
///   all-valid numeric column (`try_column_to_numeric`), and lands on
///   `Builtin` otherwise (nullable, `Bool`, `String`). A `col(...)` reference
///   is canonicalised the same way — to the backend its *content* implies, not
///   the source's: an all-valid numeric column converges to `Numeric`
///   (`gather_series` / `try_column_to_numeric`), and this content-determined
///   backend is the invariant predicate pushdown relies on. `cast` follows
///   `Series::cast`.
/// - **Common-subexpression evaluation**: a stage's expressions are flattened
///   into one register program before evaluation, hash-consing every pure
///   subtree (`Col`, `Lit` with an exact key, the arithmetic / string /
///   positional / cast / fill / predicate nodes) across all expressions of
///   the stage; `Map` / `MapBatches` / `Over` / `LitSeries` and literals
///   without an exact bit key stay uncached. Operations emit in first-
///   occurrence postorder (children left-to-right in the eager evaluation
///   order), so the first `DataError` a failing plan raises is exactly the
///   eager one's. Register use counts release an intermediate column back to
///   a placeholder as soon as its last consumer has read it.

///|
/// One compiled operation in the expression DAG evaluator: the operator tag
/// plus the registers of its operands (in evaluation order).
priv enum EvalOp {
  Col(String)
  Lit(@types.Scalar)
  LitSeries(Series)
  Binary(@ir.BinOp)
  Unary(@ir.UnOp)
  Agg(ReduceOp)
  Str(@ir.StrOp)
  Positional(@ir.PositionalOp)
  Cast(@types.DataType)
  Alias(String)
  Ternary
  Fill(FillKind)
  Diff(Int32)
  Clip(Bool, Bool)
  IsIn(ArrayView[@types.Scalar])
  IsBetween(@types.ClosedInterval)
  Map((Array[@types.Scalar]) -> @types.Scalar raise @types.DataError)
  MapBatches((Array[Series]) -> Series raise @types.DataError)
  Over(@ir.ExprNode, Array[@ir.ExprNode])
}

///|
/// Which emptiness a fill step patches: `Nulls` fills null cells (guarding on
/// the validity mask), `Nans` fills `Float` and `Decimal` NaN cells. One word both call
/// sites and the combiner read, instead of each re-deriving "true = nulls"
/// from a boolean.
priv enum FillKind {
  Nulls
  Nans
}

///|
/// One node of a compiled expression program: the operator and the registers
/// of its input operands.
priv struct EvalOpNode {
  op : EvalOp
  inputs : Array[Int32]
}

///|
/// A set of expressions compiled into one linear operation sequence with
/// ordinary common-subexpression elimination over their pure subtrees.
/// `roots[i]` is the register holding expression `i`'s result;
/// `initial_uses` holds each register's reference count (one per consumer
/// operand edge plus one per root reference), copied into every run's state
/// so the program itself stays immutable and reusable across batches.
priv struct ExprProgram {
  ops : Array[EvalOpNode]
  roots : Array[Int32]
  initial_uses : Array[Int32]
}

///|
/// One evaluation of an `ExprProgram`: the register file (each intermediate
/// released to the shared placeholder column as soon as its last consumer
/// has read it), the remaining-use counts, and the current operation index.
priv struct ExprState {
  regs : Array[Series]
  uses : Array[Int32]
  mut next_op : Int32
  placeholder : Series
  identity_scope : Bool
  df : DataFrame
  scope : Array[Int32]
}

///|
/// Build-time step of the iterative compiler: visit a node's children or
/// emit the node once its child registers are on the id stack.
priv enum CompileStep {
  Visit(@ir.ExprNode)
  Emit(@ir.ExprNode, Int32)
}

///|
/// Serialize a string payload with a length prefix, so payload boundaries are
/// unambiguous in a CSE key.
fn cse_push_str(sb : StringBuilder, s : String) -> Unit {
  sb.write_string(s.length().to_string())
  sb.write_char(':')
  sb.write_string(s)
  sb.write_char(',')
}

///|
fn cse_push_bool(sb : StringBuilder, v : Bool) -> Unit {
  sb.write_char(if v { '1' } else { '0' })
  sb.write_char(',')
}

///|
fn cse_push_i32(sb : StringBuilder, v : Int32) -> Unit {
  sb.write_string(v.to_string())
  sb.write_char(',')
}

///|
fn cse_push_i64(sb : StringBuilder, v : Int64) -> Unit {
  sb.write_string(v.to_string())
  sb.write_char(',')
}

///|
fn cse_push_u64(sb : StringBuilder, v : UInt64) -> Unit {
  sb.write_string(v.to_string())
  sb.write_char(',')
}

///|

///|
/// Encode one `Scalar` literal into the key, exact for every dtype whose
/// value has a canonical finite spelling (Float by IEEE bit pattern, so NaN
/// payloads and signed zero stay distinct). Returns `false` — the node is
/// left out of CSE — for a Decimal or nested literal, whose equality is a
/// value-layer question rather than a plain bit pattern.
fn cse_push_scalar(sb : StringBuilder, v : @types.Scalar) -> Bool {
  match v {
    @types.Scalar::Null => {
      sb.write_string("null,")
      true
    }
    @types.Scalar::Bool(b) => {
      sb.write_char('b')
      cse_push_bool(sb, b)
      true
    }
    @types.Scalar::Int(i) => {
      sb.write_char('i')
      cse_push_i64(sb, i)
      true
    }
    @types.Scalar::Float(f) => {
      sb.write_char('f')
      cse_push_u64(sb, f.reinterpret_as_uint64())
      true
    }
    @types.Scalar::String(s) => {
      sb.write_char('s')
      cse_push_str(sb, s)
      true
    }
    @types.Scalar::Date(v) => {
      sb.write_char('d')
      cse_push_i64(sb, v)
      true
    }
    @types.Scalar::Timestamp(v) => {
      sb.write_char('t')
      cse_push_i64(sb, v)
      true
    }
    @types.Scalar::Duration(v) => {
      sb.write_char('u')
      cse_push_i64(sb, v)
      true
    }
    @types.Scalar::Decimal(_)
    | @types.Scalar::List(_)
    | @types.Scalar::Struct(_) => false
  }
}

///|
/// Append a derived-`Debug` payload's rendered representation (payload enums
/// here are shallow and their representation is injective per variant).
fn[T : @debug.Debug] cse_push_repr(sb : StringBuilder, value : T) -> Unit {
  sb.write_string(@debug.render(value.to_repr(), max_depth=64))
  sb.write_char(',')
}

///|
/// The structural CSE key of a pure node: its operator tag, every immediate
/// payload, and the canonical ids of its child registers (which already stand
/// for the whole child subtrees). `None` means the node is excluded from CSE
/// — `Map` / `MapBatches` / `Over` / `LitSeries` carry opaque or self-evaluating
/// work, and a literal with no exact bit key makes its enclosing node unique
/// as well because its child id is fresh.
fn cse_key(node : @ir.ExprNode, inputs : Array[Int32]) -> String? {
  let sb = StringBuilder()
  match node {
    @ir.ExprNode::Col(name) => {
      sb.write_char('c')
      cse_push_str(sb, name)
    }
    @ir.ExprNode::Lit(v) => {
      sb.write_char('l')
      if !cse_push_scalar(sb, v) {
        return None
      }
    }
    @ir.ExprNode::Binary(op, _, _) => {
      sb.write_char('B')
      cse_push_repr(sb, op)
    }
    @ir.ExprNode::Unary(op, _) => {
      sb.write_char('U')
      cse_push_repr(sb, op)
    }
    @ir.ExprNode::Agg(op, _) => {
      sb.write_char('G')
      match op {
        @series.ReduceOp::Sum => sb.write_string("sum,")
        @series.ReduceOp::Mean => sb.write_string("mean,")
        @series.ReduceOp::Min => sb.write_string("min,")
        @series.ReduceOp::Max => sb.write_string("max,")
        @series.ReduceOp::Count => sb.write_string("count,")
        @series.ReduceOp::Std => sb.write_string("std,")
        @series.ReduceOp::Var => sb.write_string("var,")
        @series.ReduceOp::Median => sb.write_string("median,")
        @series.ReduceOp::Quantile(q, interp) => {
          sb.write_string("quantile,")
          cse_push_u64(sb, q.reinterpret_as_uint64())
          cse_push_repr(sb, interp)
        }
        @series.ReduceOp::NUnique => sb.write_string("nunique,")
        @series.ReduceOp::ArgMin => sb.write_string("argmin,")
        @series.ReduceOp::ArgMax => sb.write_string("argmax,")
        @series.ReduceOp::Mode => sb.write_string("mode,")
        @series.ReduceOp::First => sb.write_string("first,")
        @series.ReduceOp::Last => sb.write_string("last,")
      }
    }
    @ir.ExprNode::Str(op, _) => {
      sb.write_char('S')
      cse_push_repr(sb, op)
    }
    @ir.ExprNode::Positional(op, _) => {
      sb.write_char('P')
      cse_push_repr(sb, op)
    }
    @ir.ExprNode::Cast(_, target) => {
      sb.write_char('C')
      cse_push_str(sb, target.to_string())
    }
    @ir.ExprNode::Alias(_, name) => {
      sb.write_char('A')
      cse_push_str(sb, name)
    }
    @ir.ExprNode::Ternary(_, _, _) => sb.write_string("T,")
    @ir.ExprNode::FillNull(_, _) => sb.write_string("FN,")
    @ir.ExprNode::FillNan(_, _) => sb.write_string("FNA,")
    @ir.ExprNode::Diff(_, n) => {
      sb.write_char('D')
      cse_push_i32(sb, n)
    }
    @ir.ExprNode::Clip(_, lo, hi) => {
      sb.write_char('K')
      cse_push_bool(sb, lo is Some(_))
      cse_push_bool(sb, hi is Some(_))
    }
    @ir.ExprNode::IsIn(_, members) => {
      sb.write_char('I')
      cse_push_i32(sb, members.length())
      for i in 0..<members.length() {
        if !cse_push_scalar(sb, members[i]) {
          return None
        }
      }
    }
    @ir.ExprNode::IsBetween(_, _, _, closed) => {
      sb.write_char('R')
      cse_push_repr(sb, closed)
    }
    @ir.ExprNode::LitSeries(_)
    | @ir.ExprNode::Map(_, _, _)
    | @ir.ExprNode::MapBatches(_, _, _, _)
    | @ir.ExprNode::Over(_, _) => return None
  }
  sb.write_char('#')
  cse_push_i32(sb, inputs.length())
  for id in inputs {
    cse_push_i32(sb, id)
  }
  Some(sb.to_string())
}

///|
/// The operation tag for one AST node — exhaustive over the closed node set,
/// so a new variant fails compilation until both the compiler and this mapping
/// carry it.
fn eval_op_of_node(node : @ir.ExprNode) -> EvalOp {
  match node {
    @ir.ExprNode::Col(name) => EvalOp::Col(name)
    @ir.ExprNode::Lit(v) => EvalOp::Lit(v)
    @ir.ExprNode::LitSeries(s) => EvalOp::LitSeries(s)
    @ir.ExprNode::Binary(op, _, _) => EvalOp::Binary(op)
    @ir.ExprNode::Unary(op, _) => EvalOp::Unary(op)
    @ir.ExprNode::Agg(op, _) => EvalOp::Agg(op)
    @ir.ExprNode::Str(op, _) => EvalOp::Str(op)
    @ir.ExprNode::Positional(op, _) => EvalOp::Positional(op)
    @ir.ExprNode::Cast(_, target) => EvalOp::Cast(target)
    @ir.ExprNode::Alias(_, name) => EvalOp::Alias(name)
    @ir.ExprNode::Ternary(_, _, _) => EvalOp::Ternary
    @ir.ExprNode::FillNull(_, _) => EvalOp::Fill(FillKind::Nulls)
    @ir.ExprNode::FillNan(_, _) => EvalOp::Fill(FillKind::Nans)
    @ir.ExprNode::Diff(_, n) => EvalOp::Diff(n)
    @ir.ExprNode::Clip(_, lo, hi) => EvalOp::Clip(lo is Some(_), hi is Some(_))
    @ir.ExprNode::IsIn(_, members) => EvalOp::IsIn(members)
    @ir.ExprNode::IsBetween(_, _, _, closed) => EvalOp::IsBetween(closed)
    @ir.ExprNode::Map(_, _, f) => EvalOp::Map(f)
    @ir.ExprNode::MapBatches(_, _, _, f) => EvalOp::MapBatches(f)
    @ir.ExprNode::Over(inner, keys) => EvalOp::Over(inner, keys)
  }
}

///|
/// Emit one compiled node (or reuse the register of an identical pure node
/// already emitted) and return its register id.
fn emit_compiled_node(
  node : @ir.ExprNode,
  inputs : Array[Int32],
  ops : Array[EvalOpNode],
  memo : @flat_map.FlatHashMap[String, Int32],
) -> Int32 {
  let key = cse_key(node, inputs)
  if key is Some(k) {
    if memo.get(k) is Some(id) {
      return id
    }
  }
  let id = ops.length()
  ops.push({ op: eval_op_of_node(node), inputs, })
  if key is Some(k) {
    ignore(memo.set(k, id))
  }
  id
}

///|
/// Compile expressions into one operation sequence, hash-consing pure
/// subtrees across all roots. The traversal is iterative (an explicit
/// work stack) and visits children in the exact order the eager evaluator
/// did — left-to-right, condition before branches, operand before bounds —
/// so the emitted sequence preserves the eager first-error priority.
fn compile_program(exprs : Array[@expr.Expr]) -> ExprProgram {
  let ops : Array[EvalOpNode] = []
  let roots : Array[Int32] = []
  let memo : @flat_map.FlatHashMap[String, Int32] = @flat_map.FlatHashMap::FlatHashMap([],
  )
  for expr in exprs {
    let work : Array[CompileStep] = [CompileStep::Visit(expr.node())]
    let ids : Array[Int32] = []
    while work.length() > 0 {
      match pop_top(work) {
        CompileStep::Visit(node) =>
          match node {
            @ir.ExprNode::Col(_)
            | @ir.ExprNode::Lit(_)
            | @ir.ExprNode::LitSeries(_)
            | @ir.ExprNode::Over(_, _) =>
              ids.push(emit_compiled_node(node, [], ops, memo))
            @ir.ExprNode::Binary(_, l, r) => {
              work.push(CompileStep::Emit(node, 2))
              work.push(CompileStep::Visit(r))
              work.push(CompileStep::Visit(l))
            }
            @ir.ExprNode::Unary(_, e)
            | @ir.ExprNode::Agg(_, e)
            | @ir.ExprNode::Str(_, e)
            | @ir.ExprNode::Positional(_, e)
            | @ir.ExprNode::Cast(e, _)
            | @ir.ExprNode::Alias(e, _)
            | @ir.ExprNode::Diff(e, _)
            | @ir.ExprNode::IsIn(e, _) => {
              work.push(CompileStep::Emit(node, 1))
              work.push(CompileStep::Visit(e))
            }
            @ir.ExprNode::Ternary(c, t, f) => {
              work.push(CompileStep::Emit(node, 3))
              work.push(CompileStep::Visit(f))
              work.push(CompileStep::Visit(t))
              work.push(CompileStep::Visit(c))
            }
            @ir.ExprNode::FillNull(o, v) | @ir.ExprNode::FillNan(o, v) => {
              work.push(CompileStep::Emit(node, 2))
              work.push(CompileStep::Visit(v))
              work.push(CompileStep::Visit(o))
            }
            @ir.ExprNode::Clip(x, lo, hi) => {
              work.push(
                CompileStep::Emit(
                  node,
                  1 +
                  (if lo is Some(_) { 1 } else { 0 }) +
                  (if hi is Some(_) { 1 } else { 0 }),
                ),
              )
              if hi is Some(h) {
                work.push(CompileStep::Visit(h))
              }
              if lo is Some(l) {
                work.push(CompileStep::Visit(l))
              }
              work.push(CompileStep::Visit(x))
            }
            @ir.ExprNode::IsBetween(x, lo, hi, _) => {
              work.push(CompileStep::Emit(node, 3))
              work.push(CompileStep::Visit(hi))
              work.push(CompileStep::Visit(lo))
              work.push(CompileStep::Visit(x))
            }
            @ir.ExprNode::Map(_, inputs, _)
            | @ir.ExprNode::MapBatches(_, inputs, _, _) => {
              let arity = inputs.length()
              work.push(CompileStep::Emit(node, arity))
              for i = arity - 1; i >= 0; i = i - 1 {
                work.push(CompileStep::Visit(inputs[i]))
              }
            }
          }
        CompileStep::Emit(node, arity) => {
          let inputs = Array::make(arity, 0)
          for k in 0..<arity {
            inputs[arity - 1 - k] = pop_top(ids)
          }
          ids.push(emit_compiled_node(node, inputs, ops, memo))
        }
      }
    }
    roots.push(pop_top(ids))
  }
  let uses : Array[Int32] = Array::make(ops.length(), 0)
  for compiled in ops {
    for id in compiled.inputs {
      uses[id] = uses[id] + 1
    }
  }
  for id in roots {
    uses[id] = uses[id] + 1
  }
  { ops, roots, initial_uses: uses, }
}

///|
fn ExprProgram::start(
  self : ExprProgram,
  df : DataFrame,
  scope : Array[Int32],
) -> ExprState {
  let placeholder = Series::from_ints("", [])
  let regs : Array[Series] = Array::make(self.ops.length(), placeholder)
  {
    regs,
    uses: self.initial_uses.copy(),
    next_op: 0,
    placeholder,
    identity_scope: is_identity_perm(scope, df.nrows()),
    df,
    scope,
  }
}

///|
/// Drop one reference to every operand register in `inputs`, returning a
/// register to the shared placeholder the moment its last consumer has read
/// it.
fn ExprState::release(self : ExprState, inputs : Array[Int32]) -> Unit {
  for id in inputs {
    let remaining = self.uses[id] - 1
    self.uses[id] = remaining
    if remaining == 0 {
      self.regs[id] = self.placeholder
    }
  }
}

///|
/// Execute compiled operations until root `index` has its register and
/// answer it. Roots share the state's registers, so a subtree evaluated for
/// an earlier root is reused by a later one; an expression's own result stays
/// alive for its later roots or consumers through the reference counts.
fn ExprProgram::value(
  self : ExprProgram,
  state : ExprState,
  index : Int32,
) -> Series raise @types.DataError {
  let target = self.roots[index]
  while state.next_op <= target {
    let at = state.next_op
    state.next_op = at + 1
    let result = eval_compiled_op(self.ops[at], state)
    state.regs[at] = result
  }
  state.regs[target]
}

///|
/// Execute one compiled operation over the registers its inputs name.
fn eval_compiled_op(
  compiled : EvalOpNode,
  state : ExprState,
) -> Series raise @types.DataError {
  let inputs = compiled.inputs
  match compiled.op {
    EvalOp::Col(name) =>
      if state.identity_scope {
        state.df.get_column(name).try_column_to_numeric()
      } else {
        state.df.get_column(name).gather_series(state.scope)
      }
    EvalOp::Lit(value) => @kernel.singleton_series(value)
    EvalOp::LitSeries(s) => s
    EvalOp::Over(inner, keys) => eval_over(state.df, inner, keys)
    EvalOp::Binary(op) => {
      let lhs = state.regs[inputs[0]]
      let rhs = state.regs[inputs[1]]
      state.release(inputs)
      @kernel.eval_binary(op, lhs, rhs)
    }
    EvalOp::Unary(op) => {
      let operand = state.regs[inputs[0]]
      state.release(inputs)
      @kernel.eval_unary(op, operand)
    }
    EvalOp::Agg(op) => {
      let operand = state.regs[inputs[0]]
      state.release(inputs)
      let (reducer, probe) = operand.reducer_for(op)
      let cell = reducer(operand.len(), k => k)
      scalars_to_series(probe, operand.name(), [cell])
    }
    EvalOp::Str(op) => {
      let operand = state.regs[inputs[0]]
      state.release(inputs)
      @kernel.eval_str(op, operand)
    }
    EvalOp::Positional(op) => {
      let operand = state.regs[inputs[0]]
      state.release(inputs)
      @kernel.eval_positional(op, operand).try_column_to_numeric()
    }
    EvalOp::Cast(target) => {
      let operand = state.regs[inputs[0]]
      state.release(inputs)
      operand.cast(target).try_column_to_numeric()
    }
    EvalOp::Alias(name) => {
      let operand = state.regs[inputs[0]]
      state.release(inputs)
      operand.rename(name)
    }
    EvalOp::Ternary => {
      let cond = state.regs[inputs[0]]
      let then_v = state.regs[inputs[1]]
      let else_v = state.regs[inputs[2]]
      state.release(inputs)
      @kernel.eval_ternary(cond, then_v, else_v)
    }
    EvalOp::Fill(kind) => {
      let operand = state.regs[inputs[0]]
      let value_v = state.regs[inputs[1]]
      state.release(inputs)
      let guard_op = match kind {
        FillKind::Nulls => @ir.UnOp::IsNotNull
        FillKind::Nans => @ir.UnOp::IsNotNan
      }
      let cond = @kernel.eval_unary(guard_op, operand)
      @kernel.eval_ternary(cond, operand, value_v)
    }
    EvalOp::Diff(n) => {
      let operand = state.regs[inputs[0]]
      state.release(inputs)
      @kernel.eval_diff(operand, n)
    }
    EvalOp::Clip(has_lo, has_hi) => {
      let x_v = state.regs[inputs[0]]
      let mut at = 1
      let lo_v : Series? = if has_lo {
        let value = state.regs[inputs[at]]
        at = at + 1
        Some(value)
      } else {
        None
      }
      let hi_v : Series? = if has_hi {
        Some(state.regs[inputs[at]])
      } else {
        None
      }
      state.release(inputs)
      @kernel.eval_clip(x_v, lower?=lo_v, upper?=hi_v)
    }
    EvalOp::IsIn(members) => {
      let operand = state.regs[inputs[0]]
      state.release(inputs)
      @kernel.eval_is_in(operand, members)
    }
    EvalOp::IsBetween(closed) => {
      let x_v = state.regs[inputs[0]]
      let lo_v = state.regs[inputs[1]]
      let hi_v = state.regs[inputs[2]]
      state.release(inputs)
      @kernel.eval_is_between(x_v, lo_v, hi_v, closed)
    }
    EvalOp::Map(f) => {
      let operands = Array::makei(inputs.length(), i => state.regs[inputs[i]])
      state.release(inputs)
      @kernel.eval_map_apply(operands, f)
    }
    EvalOp::MapBatches(f) => {
      let operands = Array::makei(inputs.length(), i => state.regs[inputs[i]])
      state.release(inputs)
      f(operands).try_column_to_numeric()
    }
  }
}

///|
/// Evaluate `expr` to a `Series` under `scope`. Callers guarantee every
/// scope index is in `[0, nrows)` (the public consumers build it from
/// `nrows` themselves). Errors — unknown column, dtype mismatch, the
/// unrepresentable `Null` literal — surface here; building the tree was
/// total. The dispatch is a closed `match` over the `ExprNode` variants
/// (each kernel a closed dtype `match` in turn) with no wildcard, so a future
/// node fails compilation here rather than silently falling
/// through. Compilation and execution are both iterative over explicit
/// stacks, so an arbitrarily deep tree evaluates without overflowing and
/// aborting. `df` / `scope` are constant across a compiled program's
/// operations (a sub-scope is fixed by the caller), so only the `Col` leaves
/// consult them.
fn eval_expr(
  root : @expr.Expr,
  df : DataFrame,
  scope : Array[Int32],
) -> Series raise @types.DataError {
  let program = compile_program([root])
  let state = program.start(df, scope)
  program.value(state, 0)
}

///|
/// Evaluate a column-free expression to its one cell — the fold engine the
/// lazy optimizer's constant folding consults. A column-free tree evaluates
/// to a length-1 result at any scope height (the all-constant projection
/// rule), so this evaluates it once against an empty frame and hands back
/// the cell; `None` means the evaluation raised, which is exactly the
/// caller's keep-the-subtree signal — a fold that would raise is no fold.
/// A shorter-than-one result (no reachable producer today, but a
/// column-free `map_batches` closure can build one from public API) folds
/// to nothing rather than indexing past the end — the same keep-the-subtree
/// verdict, never an out-of-bounds read. The evaluator is the one home of
/// evaluation semantics, so the folded value and the collected value come
/// from the same code path by construction. Total.
fn evaluate_column_free(expr : @expr.Expr) -> @types.Scalar? {
  let empty = DataFrame::DataFrame([]) catch { _ => return None }
  eval_expr(expr, empty, []).to_scalars().get(0) catch {
    _ => None
  }
}
