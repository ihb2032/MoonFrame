// The streaming aggregation hand-off: what a `StreamAgg` span runs when a
// flow run is followed directly by a composable grouped reduction. Each
// incoming batch's keys are materialised and interned into the shared
// cross-batch grouping, every bare-column composable aggregate folds the
// batch's rows into its incremental per-group state, and the drained state
// projects the aggregated frame once — no intermediate frame is stacked.
// Anything outside that envelope (a non-flow input, a scope-dependent key,
// a derived aggregation expression, an unsupported op or physical dtype, a
// zero-row first batch) falls back to the existing whole-frame reduction
// with its exact schema, values and first error.

///|
/// Whether the aggregation expressions are bare-column reductions — the
/// shape the streaming accumulators cover. Top-level aliases are peeled by
/// `bare_col_agg`; any derived operand or non-aggregation declines.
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
/// Whether a convenience aggregation is one of the composable streaming
/// reductions. The order statistics, distinct count, and row count decline
/// and keep the blocking path.
fn agg_all_streamable(op : LazyAggAll) -> Bool {
  op is LazyAggAll::Sum ||
  op is LazyAggAll::Mean ||
  op is LazyAggAll::Std ||
  op is LazyAggAll::Var ||
  op is LazyAggAll::Min ||
  op is LazyAggAll::Max ||
  op is LazyAggAll::Count ||
  op is LazyAggAll::First ||
  op is LazyAggAll::Last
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
      } else if op is LazyAggAll::Std {
        base.std()
      } else if op is LazyAggAll::Var {
        base.variance()
      } else if op is LazyAggAll::Min {
        base.min()
      } else if op is LazyAggAll::Max {
        base.max()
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
/// `variance` / `std` always type `Float`, `count` always `Int`, and the
/// remaining ops keep the source column's own dtype.
fn agg_probe_dtype(
  op : @series.ReduceOp,
  dtype : @types.DataType,
) -> @types.DataType {
  if op is @series.ReduceOp::Count {
    @types.DataType::Int
  } else if op is @series.ReduceOp::Mean ||
    op is @series.ReduceOp::Var ||
    op is @series.ReduceOp::Std {
    @types.DataType::Float
  } else {
    dtype
  }
}

///|
/// The state a streaming aggregation carries across batches: the shared
/// cross-batch grouping, the key-column witnesses from the first batch, and
/// one incremental accumulator per aggregation expression.
priv struct StreamRunner {
  keys : Array[@expr.Expr]
  groups : @rowhash.StreamGroups
  witness : Array[Series]
  col_names : Array[String]
  out_names : Array[String]
  probes : Array[@types.DataType]
  accs : Array[@rowhash.StreamAgg]
}

///|
/// Materialise this batch's key columns, intern their rows into the shared
/// grouping, and fold every aggregation expression's column into its
/// accumulator under the resulting global group ids.
fn StreamRunner::feed(
  self : StreamRunner,
  frame : DataFrame,
) -> Unit raise @types.DataError {
  let n = frame.nrows()
  let key_cols = materialize_key_columns(self.keys, frame, n, identity_scope(n))
  let gids = self.groups.insert_batch(key_cols, n)
  let ng = self.groups.ngroups()
  for i, acc in self.accs {
    acc.push(frame.get_column(self.col_names[i]), gids, ng)
  }
}

///|
/// Build the runner on the first non-empty batch and fold that batch into
/// it. Returns `None` when any aggregation expression's op or physical
/// dtype has no incremental accumulator — the caller then buffers the
/// batches and takes the whole-frame reduction path.
fn init_stream_runner(
  frame : DataFrame,
  plan : StreamAggPlan,
) -> StreamRunner? raise @types.DataError {
  let n = frame.nrows()
  let keys = match plan {
    Explicit(keys, _) => keys
    All(keys, _) => keys
  }
  let key_cols = materialize_key_columns(keys, frame, n, identity_scope(n))
  let exprs = match plan {
    Explicit(_, exprs) => exprs
    All(_, op) => agg_all_exprs(frame, key_cols, op)
  }
  let groups = @rowhash.StreamGroups::new(key_cols.length())
  let col_names : Array[String] = []
  let out_names : Array[String] = []
  let probes : Array[@types.DataType] = []
  let accs : Array[@rowhash.StreamAgg] = []
  for expr in exprs {
    match bare_col_agg(expr.node()) {
      Some((col_name, rop)) => {
        let column = frame.get_column(col_name)
        match @rowhash.StreamAgg::create(column, rop) {
          Some(acc) => {
            col_names.push(col_name)
            out_names.push(expr.output_name())
            probes.push(agg_probe_dtype(rop, column.dtype()))
            accs.push(acc)
          }
          None => return None
        }
      }
      None => return None
    }
  }
  let gids = groups.insert_batch(key_cols, n)
  let ng = groups.ngroups()
  let runner : StreamRunner = StreamRunner::{
    keys,
    groups,
    witness: key_cols,
    col_names,
    out_names,
    probes,
    accs,
  }
  for i, acc in runner.accs {
    acc.push(frame.get_column(runner.col_names[i]), gids, ng)
  }
  Some(runner)
}

///|
/// Project the drained runner: key columns from their representative cells
/// and aggregation columns from each accumulator's cells, using the same
/// cell-derived witness fallback as the whole-frame aggregation.
fn StreamRunner::finish(
  self : StreamRunner,
) -> DataFrame raise @types.DataError {
  let ng = self.groups.ngroups()
  let out_cols : Array[Series] = []
  for i, witness in self.witness {
    let cells = self.groups.representative_cells(i)
    out_cols.push(scalars_to_series(witness.dtype(), witness.name(), cells))
  }
  for i, acc in self.accs {
    let cells = acc.finish(ng)
    let witness = match @kernel.infer_cells_dtype(cells) {
      Some(dtype) => dtype
      None => self.probes[i]
    }
    out_cols.push(scalars_to_series(witness, self.out_names[i], cells))
  }
  DataFrame::from_parts(out_cols, ng)
}

///|
/// Run a `StreamAgg` span: pull each input batch from `cursor`, fold it into
/// the streaming runner, and answer the aggregated frame once at the drain.
/// A zero-row batch before the first non-empty batch switches to the
/// fallback path — the whole-frame reduction over every buffered batch —
/// because an empty input's schema and error surface belong to the
/// blocking path; a zero-row batch after streaming started contributes no
/// rows and is skipped. A cursor that yields nothing runs the whole-frame
/// reduction over the 0×0 assembled frame, matching the blocking path.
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
        } else if frame.nrows() == 0 {
          if runners.length() == 0 {
            fallback_mode = true
            fallback.push(frame)
          }
        } else if runners.length() == 0 {
          match init_stream_runner(frame, plan) {
            Some(runner) => runners.push(runner)
            None => {
              fallback_mode = true
              fallback.push(frame)
            }
          }
        } else {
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
