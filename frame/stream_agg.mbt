// The streaming aggregation hand-off: what a `StreamAgg` span runs when a
// flow run is followed directly by a composable grouped reduction. Each
// incoming batch's keys are materialised and interned into the shared
// cross-batch grouping, every composable aggregation leaf folds its operand
// for the batch's rows into incremental per-group state, and the drained
// state projects the aggregated frame once — no intermediate frame is
// stacked. A leaf's operand is either a bare column or a row-stable derived
// expression evaluated over the batch (its cells cannot observe which rows
// exist, so the batch scope gives the same values the whole-frame group
// scope would); a compound aggregation expression over the leaves
// (`col("a").sum() + col("b").min()`) is evaluated once at the drain over
// the finished per-group leaf cells instead of once per group. Anything
// outside that envelope (a non-flow input, a scope-dependent key, a
// non-row-stable or value-raising operand, an unsupported op or physical
// dtype) falls back to the existing whole-frame reduction with its exact
// schema, values and first error.

///|
/// Whether the aggregation expressions can ride the streaming span: the
/// input ends in a flow run and the grouping keys are row-stable. What the
/// expressions themselves stream is decided at the first batch, where the
/// physical dtypes and schema are known.
fn stream_aggregate_eligible(
  below : Pipeline,
  keys : Array[@expr.Expr],
) -> Bool {
  last_span_is_flow(below) && all_row_stable(keys)
}

///|
/// Whether a pipeline ends in a `Flow` span — the stream's input shape the
/// in-place reduction attaches to.
fn last_span_is_flow(below : Pipeline) -> Bool {
  match below.spans.get(below.spans.length() - 1) {
    Some(Flow(_)) => true
    _ => false
  }
}

///|
/// Whether a convenience aggregation is one of the streaming reductions:
/// every `AggregateAll` op streams, the row count through the runner's
/// per-group row counters and the rest through their column accumulators.
fn agg_all_streamable(op : LazyAggAll) -> Bool {
  op is LazyAggAll::Sum ||
  op is LazyAggAll::Mean ||
  op is LazyAggAll::Median ||
  op is LazyAggAll::Quantile(_, _) ||
  op is LazyAggAll::Std ||
  op is LazyAggAll::Var ||
  op is LazyAggAll::Min ||
  op is LazyAggAll::Max ||
  op is LazyAggAll::Count ||
  op is LazyAggAll::First ||
  op is LazyAggAll::Last ||
  op is LazyAggAll::NUnique ||
  op is LazyAggAll::Len
}

///|
/// Whether an `AggregateAll` node can stream: its input ends in a flow run,
/// its keys are row-stable, and its convenience op is composable.
fn stream_agg_all_eligible(
  below : Pipeline,
  keys : Array[@expr.Expr],
  op : LazyAggAll,
) -> Bool {
  if !last_span_is_flow(below) || !all_row_stable(keys) {
    return false
  }
  agg_all_streamable(op)
}

///|
/// Expand a supported convenience aggregation into the explicit per-column
/// aggregation expressions the streaming runner folds — every non-key
/// column of `frame` (the key columns' output names excluded), in the
/// source's column order, exactly as the eager convenience method expands.
fn agg_all_exprs(
  frame : DataFrame,
  key_cols : Array[Series],
  op : LazyAggAll,
) -> Array[@expr.Expr] {
  let excluded : @flat_map.FlatHashSet[String] = @flat_map.FlatHashSet::FlatHashSet([],
  )
  for column in key_cols {
    ignore(excluded.insert(column.name()))
  }
  let exprs : Array[@expr.Expr] = []
  for name in frame.columns() {
    if !excluded.contains(name) {
      let base = @expr.col(name)
      let aggregated = if op is LazyAggAll::Sum {
        base.sum()
      } else if op is LazyAggAll::Mean {
        base.mean()
      } else if op is LazyAggAll::Median {
        base.median()
      } else if op is LazyAggAll::Quantile(q, interpolation) {
        base.quantile(q, interpolation~)
      } else if op is LazyAggAll::Std {
        base.std()
      } else if op is LazyAggAll::Var {
        base.variance()
      } else if op is LazyAggAll::Min {
        base.min()
      } else if op is LazyAggAll::Max {
        base.max()
      } else if op is LazyAggAll::NUnique {
        base.n_unique()
      } else if op is LazyAggAll::Count {
        base.count()
      } else if op is LazyAggAll::First {
        base.first()
      } else {
        base.last()
      }
      exprs.push(aggregated)
    }
  }
  exprs
}

///|
/// The dtype witness an aggregation output falls back to when no reduced
/// cell names a dtype (zero groups, or an all-null result). `mean` /
/// `variance` / `std` / `median` / `quantile` always type `Float`, `count`
/// / `n_unique` / `arg_min` / `arg_max` always `Int`, and the remaining ops
/// keep the source column's own dtype — the same probes `reducer_for`
/// resolves.
fn agg_probe_dtype(
  op : @series.ReduceOp,
  dtype : @types.DataType,
) -> @types.DataType {
  if op is @series.ReduceOp::Count ||
    op is @series.ReduceOp::NUnique ||
    op is @series.ReduceOp::ArgMin ||
    op is @series.ReduceOp::ArgMax {
    @types.DataType::Int
  } else if op is @series.ReduceOp::Mean ||
    op is @series.ReduceOp::Var ||
    op is @series.ReduceOp::Std ||
    op is @series.ReduceOp::Median ||
    op is @series.ReduceOp::Quantile(_, _) {
    @types.DataType::Float
  } else {
    dtype
  }
}

///|
/// Where one streaming aggregation leaf reads its per-row operand: a bare
/// column pushed straight from each batch, or a row-stable derived
/// expression evaluated over the batch before it is folded.
priv enum StreamAggSource {
  Bare(String)
  Derived(@expr.Expr)
}

///|
/// One streaming aggregation leaf before its accumulator exists: the
/// reduction op and the source of the per-row operand it folds.
priv struct StreamLeafSpec {
  rop : @series.ReduceOp
  source : StreamAggSource
}

///|
/// One output expression's streaming shape: the leaf indices it folds (in
/// evaluation order) and the residual expression combining their finished
/// cells — absent when the output is one leaf verbatim.
priv struct StreamOutputPlan {
  out_name : String
  leaves : Array[Int32]
  residual : @expr.Expr?
}

///|
/// The planned streaming decomposition of a grouped aggregation's
/// expressions: the distinct leaf accumulations to fold and the outputs
/// that project them.
priv struct StreamPlan {
  leaves : Array[StreamLeafSpec]
  outputs : Array[StreamOutputPlan]
}

///|
/// A fold value while planning one aggregation expression over its
/// streaming leaves: a leaf index, a rebuilt residual node, or a shape the
/// streaming envelope declines.
priv enum AggPlanNode {
  AggLeaf(Int32)
  AggResidual(@ir.ExprNode)
  AggUnsupported
}

///|
/// The synthetic column name a planned residual reads in place of the
/// finished leaf at `index`. The NUL prefix cannot collide with a source
/// column name the residual could legitimately read, because the planning
/// walk rejects any column reference outside a leaf.
fn stream_leaf_placeholder(index : Int32) -> String {
  "\u{0}stream_agg_leaf_" + index.to_string()
}

///|
/// Resolve one aggregation leaf's operand: a bare column reference streams
/// straight from the batch column; any other operand streams only when it
/// is row-stable and reads at least one column (so its result is frame-tall
/// and its cells cannot observe which rows exist). Anything else declines.
fn stream_leaf_source(operand : @ir.ExprNode) -> StreamAggSource? {
  match operand {
    @ir.ExprNode::Col(name) => Some(Bare(name))
    _ => {
      let expr = @expr.Expr::of_node(operand)
      if row_stable(operand) && !expr.referenced_columns().is_empty() {
        Some(Derived(expr))
      } else {
        None
      }
    }
  }
}

///|
/// Plan the aggregation expressions against the streaming leaves: every
/// reduction (`Agg`) over a streamable operand becomes a leaf, and the
/// combinators above them are rebuilt into a residual that reads the
/// leaves' finished cells through placeholder columns. `None` when any
/// expression is outside the envelope: a bare column outside an
/// aggregation, a leaf whose operand is not row-stable, a residual that is
/// not row-stable, or an expression with no aggregation at all. The
/// residual only ever reads the placeholder columns this walk inserts — a
/// column reference outside a leaf declines instead of leaking into it.
fn plan_stream_aggs(exprs : Array[@expr.Expr]) -> StreamPlan? {
  let leaves : Array[StreamLeafSpec] = []
  let outputs : Array[StreamOutputPlan] = []
  for expr in exprs {
    let out_name = expr.output_name()
    let expr_leaves : Array[Int32] = []
    let planned = strip_alias_layers(expr.node()).fold_postorder((node, kids) => {
      match node {
        @ir.ExprNode::Agg(rop, operand) =>
          match stream_leaf_source(operand) {
            Some(source) => {
              let index = leaves.length()
              leaves.push({ rop, source, })
              expr_leaves.push(index)
              AggLeaf(index)
            }
            None => AggUnsupported
          }
        @ir.ExprNode::Col(_) => AggUnsupported
        _ => {
          let rebuilt : Array[@ir.ExprNode] = []
          let mut ok = true
          for kid in kids {
            match kid {
              AggLeaf(index) =>
                rebuilt.push(@ir.ExprNode::Col(stream_leaf_placeholder(index)))
              AggResidual(inner) => rebuilt.push(inner)
              AggUnsupported => ok = false
            }
          }
          if ok {
            AggResidual(node.rebuild_children(rebuilt))
          } else {
            AggUnsupported
          }
        }
      }
    })
    match planned {
      AggUnsupported => return None
      AggLeaf(index) =>
        outputs.push({ out_name, leaves: [index], residual: None, })
      AggResidual(residual) =>
        if expr_leaves.is_empty() || !row_stable(residual) {
          return None
        } else {
          outputs.push({
            out_name,
            leaves: expr_leaves.copy(),
            residual: Some(@expr.Expr::of_node(residual)),
          })
        }
    }
  }
  Some({ leaves, outputs, })
}

///|
/// The value-risk view of one batch frame: the names of its temporal
/// columns, the family the optimizer's value fence reads. A derived
/// operand or residual that touches one of these through an `Add` / `Sub`
/// shape is declined: that shape is the only row-stable refusal that
/// depends on cell values, and evaluating it over a whole batch could raise
/// on a different first cell than the whole-frame evaluator's per-group
/// order.
fn batch_value_risk(frame : DataFrame) -> ValueRisk {
  let names : @flat_map.FlatHashSet[String] = @flat_map.FlatHashSet::FlatHashSet([],
  )
  for field in frame.schema().fields() {
    let dtype = field.dtype()
    if dtype is @types.DataType::Date ||
      dtype is @types.DataType::Timestamp ||
      dtype is @types.DataType::Duration {
      ignore(names.insert(field.name()))
    }
  }
  { names, any: false, }
}

///|
/// The placeholder-named risk view of a compound residual: the leaves whose
/// witness dtype is temporal are the names an `Add` / `Sub` in the residual
/// could check.
fn residual_value_risk(leaves : Array[StreamLeaf]) -> ValueRisk {
  let names : @flat_map.FlatHashSet[String] = @flat_map.FlatHashSet::FlatHashSet([],
  )
  for i, leaf in leaves {
    let dtype = leaf.probe
    if dtype is @types.DataType::Date ||
      dtype is @types.DataType::Timestamp ||
      dtype is @types.DataType::Duration {
      ignore(names.insert(stream_leaf_placeholder(i)))
    }
  }
  { names, any: false, }
}

///|
/// One live streaming leaf: the source its per-row operand comes from, the
/// incremental accumulator folding it, and the dtype witness a cell-less
/// finish falls back to.
priv struct StreamLeaf {
  source : StreamAggSource
  acc : @rowhash.StreamAgg
  probe : @types.DataType
}

///|
/// The state a streaming aggregation carries across batches: the shared
/// cross-batch grouping, the key-column witnesses from the first batch, one
/// incremental accumulator per aggregation leaf, the output plans that
/// project the leaves' finished cells, and the per-group row counters when
/// the plan is the row-count convenience (`len`), which reads no column.
priv struct StreamRunner {
  keys : Array[@expr.Expr]
  groups : @rowhash.StreamGroups
  witness : Array[Series]
  leaves : Array[StreamLeaf]
  outputs : Array[StreamOutputPlan]
  group_rows : Array[Int64]?
}

///|
/// Add one row to each group's row counter — `gids` is the batch's
/// row-to-group map — growing the counters to the group count first.
fn add_group_rows(
  counts : Array[Int64],
  gids : Array[Int32],
  ng : Int32,
) -> Unit {
  while counts.length() < ng {
    counts.push(0L)
  }
  for i in 0..<gids.length() {
    let g = gids[i]
    counts[g] = counts[g] + 1
  }
}

///|
/// The per-row operand of one leaf on this batch: the bare column itself,
/// or the row-stable derived expression evaluated over the batch's whole
/// row scope — the batch-local twin of the group scope the whole-frame
/// evaluator uses.
fn leaf_operand(
  source : StreamAggSource,
  frame : DataFrame,
  scope : Array[Int32],
) -> Series raise @types.DataError {
  match source {
    Bare(name) => frame.get_column(name)
    Derived(expr) => eval_expr(expr, frame, scope)
  }
}

///|
/// Materialise this batch's key columns, intern their rows into the shared
/// grouping, and fold every aggregation leaf's operand into its accumulator
/// under the resulting global group ids.
fn StreamRunner::feed(
  self : StreamRunner,
  frame : DataFrame,
) -> Unit raise @types.DataError {
  let n = frame.nrows()
  let scope = identity_scope(n)
  let key_cols = materialize_key_columns(self.keys, frame, n, scope)
  let gids = self.groups.insert_batch(key_cols, n)
  let ng = self.groups.ngroups()
  match self.group_rows {
    Some(counts) => add_group_rows(counts, gids, ng)
    None => ()
  }
  for leaf in self.leaves {
    leaf.acc.push(leaf_operand(leaf.source, frame, scope), gids, ng)
  }
}

///|
/// Build the runner on the first batch and fold that batch into it. Returns
/// `None` when any aggregation expression is outside the streaming
/// envelope — a shape the planner declines, a value-raising derived operand
/// or residual, or an op or physical dtype with no incremental accumulator
/// — and the caller then buffers the batches and takes the whole-frame
/// reduction path.
fn init_stream_runner(
  frame : DataFrame,
  plan : StreamAggPlan,
) -> StreamRunner? raise @types.DataError {
  let n = frame.nrows()
  let keys = match plan {
    Explicit(keys, _) => keys
    All(keys, _) => keys
  }
  let scope = identity_scope(n)
  let key_cols = materialize_key_columns(keys, frame, n, scope)
  // The row-count convenience reads no column: it plans no leaf and counts
  // each group's rows per batch instead.
  let len_mode = match plan {
    All(_, op) => op is LazyAggAll::Len
    Explicit(_, _) => false
  }
  let planned = if len_mode {
    { leaves: [], outputs: [], }
  } else {
    let exprs = match plan {
      Explicit(_, exprs) => exprs
      All(_, op) => agg_all_exprs(frame, key_cols, op)
    }
    match plan_stream_aggs(exprs) {
      Some(planned) => planned
      None => return None
    }
  }
  let groups = @rowhash.StreamGroups::new(key_cols.length())
  let risk = batch_value_risk(frame)
  let leaves : Array[StreamLeaf] = []
  let first_operands : Array[Series] = []
  for spec in planned.leaves {
    let operand = match spec.source {
      Derived(expr) =>
        if value_raises_on_values(expr.node(), risk) {
          return None
        } else {
          leaf_operand(spec.source, frame, scope)
        }
      Bare(_) => leaf_operand(spec.source, frame, scope)
    }
    match @rowhash.StreamAgg::create(operand, spec.rop) {
      Some(acc) => {
        leaves.push({
          source: spec.source,
          acc,
          probe: agg_probe_dtype(spec.rop, operand.dtype()),
        })
        first_operands.push(operand)
      }
      None => return None
    }
  }
  let residual_risk = residual_value_risk(leaves)
  for output in planned.outputs {
    match output.residual {
      Some(residual) =>
        if value_raises_on_values(residual.node(), residual_risk) {
          return None
        }
      None => ()
    }
  }
  let gids = groups.insert_batch(key_cols, n)
  let ng = groups.ngroups()
  let group_rows : Array[Int64]? = if len_mode { Some([]) } else { None }
  match group_rows {
    Some(counts) => add_group_rows(counts, gids, ng)
    None => ()
  }
  for i, leaf in leaves {
    leaf.acc.push(first_operands[i], gids, ng)
  }
  Some(StreamRunner::{
    keys,
    groups,
    witness: key_cols,
    leaves,
    outputs: planned.outputs,
    group_rows,
  })
}

///|
/// Project the drained runner: key columns from their representative cells
/// and each aggregation output from its leaves' cells — a single leaf
/// verbatim, or a compound output by evaluating its residual once over a
/// frame of the finished leaf columns — using the same cell-derived
/// witness fallback as the whole-frame aggregation. A row-count plan
/// appends the per-group row counts as the trailing `len` column.
fn StreamRunner::finish(
  self : StreamRunner,
) -> DataFrame raise @types.DataError {
  let ng = self.groups.ngroups()
  let out_cols : Array[Series] = []
  for i, witness in self.witness {
    let cells = self.groups.representative_cells(i)
    out_cols.push(scalars_to_series(witness.dtype(), witness.name(), cells))
  }
  let leaf_cells : Array[Array[@types.Scalar]] = []
  let leaf_dtypes : Array[@types.DataType] = []
  for leaf in self.leaves {
    let cells = leaf.acc.finish(ng)
    let witness = match @kernel.infer_cells_dtype(cells) {
      Some(dtype) => dtype
      None => leaf.probe
    }
    leaf_cells.push(cells)
    leaf_dtypes.push(witness)
  }
  let scope = identity_scope(ng)
  for output in self.outputs {
    match output.residual {
      None => {
        let index = output.leaves[0]
        out_cols.push(
          scalars_to_series(
            leaf_dtypes[index],
            output.out_name,
            leaf_cells[index],
          ),
        )
      }
      Some(residual) => {
        let cols : Array[Series] = []
        for index in output.leaves {
          cols.push(
            scalars_to_series(
              leaf_dtypes[index],
              stream_leaf_placeholder(index),
              leaf_cells[index],
            ),
          )
        }
        let leaf_frame = DataFrame::from_parts(cols, ng)
        let reduced = eval_expr(residual, leaf_frame, scope)
        let cells = reduced.to_scalars()
        let witness = match @kernel.infer_cells_dtype(cells) {
          Some(dtype) => dtype
          None => reduced.dtype()
        }
        out_cols.push(scalars_to_series(witness, output.out_name, cells))
      }
    }
  }
  match self.group_rows {
    Some(counts) => out_cols.push(Series::from_ints("len", counts))
    None => ()
  }
  DataFrame::from_parts(out_cols, ng)
}

///|
/// Run a `StreamAgg` span: pull each input batch from `cursor`, fold it into
/// the streaming runner, and answer the aggregated frame once at the drain.
/// A zero-row batch before the first non-empty batch still initializes the
/// streaming runner from its schema-carrying columns when the plan and
/// dtypes can stream; only a plan that cannot stream falls back to buffering
/// the batches for the whole-frame reduction. A zero-row batch after
/// streaming started contributes no rows and is skipped. A cursor that
/// yields nothing runs the whole-frame reduction over the 0×0 assembled
/// frame, matching the blocking path.
fn run_stream_agg(
  cursor : @scan.BatchCursor,
  plan : StreamAggPlan,
) -> DataFrame raise @types.DataError {
  let keys = match plan {
    Explicit(keys, _) => keys
    All(keys, _) => keys
  }
  let fallback : Array[DataFrame] = []
  let mut fallback_mode = false
  let runners : Array[StreamRunner] = []
  while true {
    match cursor.next() {
      None => break
      Some(batch) => {
        let frame = DataFrame::from_parts(batch.columns(), batch.height())
        if fallback_mode {
          fallback.push(frame)
        } else if runners.length() == 0 {
          match init_stream_runner(frame, plan) {
            Some(runner) => runners.push(runner)
            None => {
              fallback_mode = true
              fallback.push(frame)
            }
          }
        } else if frame.nrows() > 0 {
          runners[0].feed(frame)
        }
      }
    }
  }
  if fallback_mode || runners.length() == 0 {
    let stacked = if fallback_mode {
      stack_frames("scan assembly", fallback)
    } else {
      DataFrame::from_parts([], 0)
    }
    match plan {
      Explicit(_, exprs) => stacked.group_by(keys).agg(exprs)
      All(_, op) => agg_all_frame(stacked, keys, op)
    }
  } else {
    runners[0].finish()
  }
}
