///|
/// The deferred query IR behind `LazyFrame`: a private tree with one node
/// per eager `DataFrame` verb, and nothing else — the tree's consumers each
/// read in a file of their own: the shared traversal helpers, plan execution
/// (`execute` behind `collect`), and plan display (`render` behind
/// `explain`). The enum stays `priv`: every
/// `match` over it lives in this package, so nothing of the IR leaks into
/// the public surface (`LazyFrame` exposes builders and the two walkers' results
/// only). Building nodes is total — a plan is plain data — and every failure a
/// pipeline can produce is deferred to `execute`, which surfaces the
/// underlying eager operator's `DataError`.
///
/// `Head` / `Tail` are nodes of their own rather than sugar over `Slice`:
/// folding them into `Slice` would need the input's row count at *build*
/// time (a lazy plan doesn't have it) — `tail(n)` is `slice(-n)` only
/// against a known height. Keeping the nodes separate lets the executor
/// defer that resolution to collect time without inventing a sentinel
/// offset — breaking the executor's faithfulness contract. One node per
/// distinct eager semantic keeps `collect ≡ eager` literally true.
///
/// `Aggregate` is the one *fused* node — `group_by(keys).agg(exprs)`
/// in a single step — because the eager intermediate (`GroupedDataFrame`)
/// is not a frame: every plan stage must output rows, so the keys ride on
/// `LazyGroupBy` (plain builder state, no node) until `agg` completes
/// them into a plan stage that does.
///
/// `AggregateAll` is the convenience half of the same stage —
/// `group_by(keys).sum()` and its siblings, one aggregation over **every
/// non-key column**. A plan cannot name those columns (only the collected
/// input frame has them), so the node carries the operation *tag*
/// (`LazyAggAll`) and the executor resolves it against the eager
/// `GroupedDataFrame` verb at collect — `collect ≡ eager` by construction.
/// The price of the unresolvable column list is optimizer conservatism:
/// the node reads everything its input produces (a projection barrier,
/// handing its input `None`) and fences descending predicates (the crossing
/// rules cannot see the aggregation cells a predicate would read).
///
/// A file source of a `Scan` leaf *reads* at collect time rather than
/// capturing an already-built frame: it holds the format's driver — which
/// knows the path and the options to read under — plus the push-down state
/// the optimizer fills in. The pushed projection starts empty (read every
/// column, the faithful mirror of an eager read) and is filled with the
/// columns a pipeline provably consumes, so the driver builds only those.
/// The absorbed **predicate** starts empty too: the optimizer moves a filter
/// sitting on the leaf into the node, and the driver then builds the
/// predicate's columns, prunes the rows, and parses the rest for the survivors
/// alone (columnar and SQL sources stream batch by batch through `BatchCursor`,
/// while textual CSV / NDJSON / JSON sources still read whole). Unlike the
/// in-memory `Scan`, whose narrowing *inserts* a `Select`, a file source
/// narrows in place by carrying its own projection. The single-array JSON
/// shape `[{...}]` is another driver on the same file source (`io`'s
/// `scan_json`): a JSON array must be parsed whole to find its records,
/// so its driver has no row window of its own to push down — its pruning
/// happens at the assembly level (a pushed projection leaves dropped
/// columns uninferred and unbuilt; an absorbed predicate leaves the
/// dropped rows' remaining cells unparsed), never at the read.
priv enum LogicalPlan {
  Scan(ScanSource)
  Unary(LogicalPlan, FrameOp)
  Join(LogicalPlan, LogicalPlan, JoinOptions)
  Aggregate(LogicalPlan, Array[@expr.Expr], Array[@expr.Expr])
  AggregateAll(LogicalPlan, Array[@expr.Expr], LazyAggAll)
}

///|
/// The leaf a `Scan` node reads at collect time — an in-memory frame or a file
/// source. Collapsing the three per-format `LogicalPlan` scan variants this
/// replaced behind one `Scan(ScanSource)` leaf keeps each per-source concern in
/// one ScanSource-keyed place — execution (`execute_scan`), rendering
/// (`write_scan_label`), and the projection / predicate push-down
/// (`narrow_scan_source` and `place_filter`'s floor) — so a new scannable
/// format is one driver plus its `scan_*` builder (`internal/scan`), not a
/// `ScanSource` or `LogicalPlan` variant in every plan walk. A file source carries the pushed
/// projection (the column list) and the absorbed predicate the optimizer fills
/// in; the in-memory source carries neither (its narrowing inserts a `Select`).
/// The per-format read state of a file-backed leaf: the driver that knows the
/// format (handed in by the `scan_*` builder, built in `io`) plus the push-down
/// state the optimizer fills in — the projection it narrows and the predicate
/// it absorbs — and the temporal value-risk probe the scan builder stated
/// when it built the leaf. Neither the push-down state nor the probe is
/// driver state: the same driver value can sit under any number of plan
/// shapes.
priv struct FileScan {
  driver : @scan.ScanDriver
  projection : Array[String]?
  predicate : @expr.Expr?
  // The row window the slice pass sank into the leaf — the deepest
  // position a `head` / `tail` / `slice` reached, absorbed only when the
  // driver can pay for it (a columnar source skips the row groups
  // outside the window). Applied by the driver before the predicate,
  // the order the plan spelled (the window sank below the filter).
  window : @scan.ScanWindow?
  // Whether this read may produce columns of the temporal value-fence
  // family whose names the plan cannot know — the risk walk's `any` flag
  // for the leaf, raised by the `Scan(File(_))` arm. The family reaches a
  // text read only through a `dtypes` pin (`Date` / `Timestamp` are
  // riders, never inference verdicts), which the io scan builder reads off
  // the options it already captures; a parquet footer can name the family
  // without the builder reading it, so that source carries the
  // conservative `true`.
  may_carry_temporal : Bool
}

///|
priv enum ScanSource {
  InMemory(DataFrame)
  File(FileScan)
}

///|
/// The single-input frame operation a `Unary` node defers — one per eager
/// `DataFrame` verb it mirrors. Collapsing the former sixteen unary
/// `LogicalPlan` variants behind one `Unary(input, FrameOp)` keeps each per-op
/// concern in one FrameOp-keyed place — execution (`apply_frame_op`), rendering
/// (`write_frame_op_label`), the projection requirement (`frame_op_required`),
/// and the predicate-crossing rule (in `place_filter`'s descent) — so a new verb
/// adds a `FrameOp` arm to those few functions rather than a variant to every
/// plan walk (`plan_children`, `execute`, the optimizer passes and rules, `render`).
/// `Filter` is a `FrameOp` like the rest; the predicate pass singles it out by
/// matching `Unary(_, Filter(_))`. Its payload is the ordered predicate list a
/// stage applies first-to-last: the builder always wraps one predicate, and
/// the predicate pass appends later predicates when it fuses two adjacent
/// row-stable filters that stay clear of the value fence. Each predicate is
/// evaluated over the rows its predecessors kept, so a shorter list is a
/// different plan — order is evaluation order.
priv enum FrameOp {
  Select(Array[@expr.Expr])
  WithColumns(Array[@expr.Expr])
  Filter(Array[@expr.Expr])
  Sort(Array[(@expr.Expr, Bool, Bool)])
  Head(Int32)
  Tail(Int32)
  Slice(Int32, Int32?)
  GatherEvery(Int32, Int32)
  TopK(Int32, Array[@expr.Expr], Bool)
  BottomK(Int32, Array[@expr.Expr], Bool)
  Drop(Array[@expr.Expr])
  Rename(Array[(String, String)])
  RenameWith((String) -> String)
  Unique(KeepStrategy, Array[@expr.Expr]?)
  Reverse
  WithRowIndex(String, Int64)
  DropNulls(Array[@expr.Expr]?)
  FillNull(@types.Scalar)
  FillNullDir(Bool, Int32?)
  Pivot(Array[@expr.Expr], Array[@expr.Expr]?, Array[@expr.Expr]?, PivotAgg?)
  Unpivot(Array[@expr.Expr]?, Array[@expr.Expr]?, String, String)
  FillNan(Double)
  Reduce(FrameReduceOp)
}

///|
/// The plan spelling of a scan window, for composing a newly sunk window
/// with one the leaf already absorbed.
fn window_as_frame_op(window : @scan.ScanWindow) -> FrameOp {
  match window {
    @scan.ScanWindow::Head(n) => Head(n)
    @scan.ScanWindow::Tail(n) => Tail(n)
    @scan.ScanWindow::Slice(offset, length) => Slice(offset, length)
  }
}

///|
/// Which convenience aggregation an `AggregateAll` node applies to every
/// non-key column — one per `LazyGroupBy` convenience method, each executing
/// as the matching eager `GroupedDataFrame` verb so `collect` is bit-for-bit
/// the eager result. Kept lazy-local for the same reason the node is: the
/// column list it expands over exists only on the collected input frame, so
/// the *name* of the operation is all a plan can carry.
priv enum LazyAggAll {
  Sum
  Mean
  Median
  Quantile(Double, @series.QuantileInterpolation)
  Std
  Var
  Min
  Max
  Count
  First
  Last
  NUnique
  Len
}
