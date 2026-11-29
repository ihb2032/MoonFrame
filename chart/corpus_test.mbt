// The corpus: golden emitted specs, committed under `chart/corpus/`, one
// per feature family of the export. Every run re-emits each spec and
// compares against the committed file, so the corpus cannot fall behind
// the emitter; the guard `.github/scripts/check_vega_corpus.py` then
// walks each committed spec against the vendored Vega-Lite 6.5.0 schema,
// so a key or enum string the schema does not know fails the build. That
// is the machine-checked half of the hand-written mirror's fidelity.
//
// Refresh (after an intended emission change):
//   MOONFRAME_VEGA_CORPUS_REFRESH=1 moon test -p ihb2032/MoonFrame/chart
// then review the corpus diffs the way a snapshot diff is reviewed —
// every changed byte is a change to what callers' charts look like.

///|
/// The frame every corpus spec renders against: the same column set the
/// channel tests use, so a corpus spec can reach any dtype family.
fn corpus_df() -> @frame.DataFrame raise @types.DataError {
  @frame.DataFrame::DataFrame([
    @series.Series::from_strings("cat", ["x", "y"]),
    @series.Series::from_ints("val", [1, 2]),
    @series.Series::from_strings("grp", ["a", "b"]),
    @series.Series::from_timestamp_options("ts", [
      Some(1_704_067_200_000_000L),
      Some(1_704_075_840_000_000L),
    ]),
    // A duration column rides every spec's data.values so the corpus
    // pins its cell form: the microsecond count, not the ISO spelling.
    @series.Series::from_duration_options("dur", [Some(3600_000_000_000L), None]),
    // A dotted column name, so the corpus pins the escaping of
    // references to it while the record keys stay raw.
    @series.Series::from_strings("price.usd", ["3", "4"]),
  ])
}

///|
/// The corpus itself: one spec per feature family, in the order the
/// files are named.
fn corpus_specs() -> Array[(String, @chart.ChartSpec)] {
  [
    (
      "bar_basic.json",
      @chart.ChartSpec::bar(
        @chart.field("cat"),
        @chart.field("val"),
        color=@chart.field("grp"),
      ),
    ),
    (
      "chrome_full.json",
      @chart.ChartSpec::of(
        @chart.ChartKind::Bar,
        x=@chart.field("cat"),
        y=@chart.field("val"),
        name="revenue-chart",
        description="Revenue by region",
        title=@chart.VegaTitle::Text("Revenue"),
        autosize=@chart.VegaAutoSize::FitX,
        background="#f8f8f8",
        padding=@chart.VegaPadding::Sides(
          @chart.VegaSides::VegaSides(top=10, left=5),
        ),
        width=@chart.VegaExtent::Px(320),
        height=@chart.VegaExtent::Step(24),
      ),
    ),
    (
      "pie_arc_sum.json",
      @chart.ChartSpec::arc(
        @chart.field("val", aggregate=Sum),
        color=@chart.field("grp"),
      ),
    ),
    (
      "donut_arc.json",
      @chart.ChartSpec::arc(
        @chart.field("val", aggregate=Sum),
        color=@chart.field("grp"),
        radius2=@chart.field("val"),
      ),
    ),
    (
      "histogram_bin_count.json",
      @chart.ChartSpec::bar(
        @chart.field(
          "val",
          bin=@chart.VegaBin::Params(
            @chart.VegaBinParams::VegaBinParams(maxbins=20, extent=(0.0, 3.0)),
          ),
        ),
        @chart.VegaChannel::count(),
      ),
    ),
    (
      "line_timeunit.json",
      @chart.ChartSpec::line(
        @chart.field("ts", time_unit=@chart.VegaTimeUnit::Month),
        @chart.field("val", aggregate=Sum),
      ),
    ),
    (
      "scatter_of_channels.json",
      @chart.ChartSpec::of(
        @chart.ChartKind::Point,
        x=@chart.field("cat"),
        y=@chart.field("val"),
        x_error=@chart.field("val"),
        x_error2=@chart.field("val"),
        y_error=@chart.field("val"),
        y_error2=@chart.field("val"),
        x_offset=@chart.field("val"),
        y_offset=@chart.field("val"),
        fill=@chart.field("grp"),
        stroke=@chart.field("grp"),
        fill_opacity=@chart.field("val"),
        stroke_opacity=@chart.field("val"),
        stroke_width=@chart.field("val"),
        stroke_dash=@chart.field("val"),
        shape=@chart.field("grp"),
        angle=@chart.field("val"),
        time=@chart.field("ts"),
        href=@chart.field("grp"),
        url=@chart.field("grp"),
        description_channel=@chart.field("grp"),
        key=@chart.field("grp"),
        order=@chart.field("val"),
      ),
    ),
    (
      "errorbar_channels.json",
      @chart.ChartSpec::errorbar(
        @chart.field("cat"),
        @chart.field("val"),
        y_error=@chart.field("val"),
        y_error2=@chart.field("val"),
      ),
    ),
    (
      "geoshape_geojson.json",
      @chart.ChartSpec::geoshape(
        @chart.field("cat", type_override=@chart.VegaType::Geojson),
      ),
    ),
    (
      "image_url.json",
      @chart.ChartSpec::image(
        @chart.field("cat"),
        @chart.field("val"),
        @chart.field("grp"),
      ),
    ),
    (
      "sort_forms.json",
      @chart.ChartSpec::of(
        @chart.ChartKind::Bar,
        x=@chart.field(
          "cat",
          sort=@chart.VegaChannelSort::ByChannel(
            @chart.VegaSortChannel::Size,
            Some(true),
          ),
        ),
        y=@chart.field("val"),
        // The x sort keys on the size channel's values (`-size`), so the
        // channel rides the spec too — a by-channel sort on a channel
        // the spec never encodes sorts on nothing.
        size=@chart.field("val"),
        color=@chart.field(
          "grp",
          sort=@chart.VegaChannelSort::ByField(
            "val",
            Some(@chart.VegaSort::Descending),
          ),
        ),
      ),
    ),
    (
      "constant_datum_stack.json",
      @chart.ChartSpec::of(
        @chart.ChartKind::Bar,
        x=@chart.field(
          "cat",
          sort=@chart.VegaChannelSort::values([
            Json::string("y"),
            Json::string("x"),
          ]),
        ),
        y=@chart.field("val", stack=@chart.VegaStack::Normalize, format="d"),
        y2=@chart.constant(Json::number(0)),
        color=@chart.constant(Json::string("steelblue")),
        size=@chart.datum(Json::number(60.0)),
      ),
    ),
    (
      "scale_axis.json",
      @chart.ChartSpec::bar(
        @chart.field(
          "cat",
          scale=@chart.VegaScaleRef::Config(
            @chart.VegaScale::VegaScale(
              type_=@chart.VegaScaleType::Band,
              padding_inner=0.3,
            ),
          ),
          axis=@chart.VegaAxisRef::Config(
            @chart.VegaAxis::VegaAxis(
              orient=@chart.VegaAxisOrient::Bottom,
              grid=false,
              label_angle=-30.0,
              label_bound=@chart.VegaLabelBound::Amount(2.0),
              label_overlap=@chart.VegaLabelOverlap::Parity,
              tick_count=@chart.VegaTickInterval::Step(
                @chart.VegaTimeInterval::Month,
                2,
              ),
            ),
          ),
        ),
        @chart.field(
          "val",
          scale=@chart.VegaScaleRef::Config(
            @chart.VegaScale::VegaScale(
              type_=@chart.VegaScaleType::Log,
              base=10,
              clamp=true,
              zero=false,
              nice=@chart.VegaNice::Ticks(7),
              interpolate=@chart.VegaInterpolate::Params(
                @chart.VegaInterpolateParams::VegaInterpolateParams(
                  type_=@chart.VegaInterpolateParamType::Cubehelix_long,
                  gamma=0.5,
                ),
              ),
            ),
          ),
        ),
      ),
    ),
    (
      "legend_scheme.json",
      @chart.ChartSpec::of(
        @chart.ChartKind::Point,
        x=@chart.field("val"),
        y=@chart.field("val", aggregate=Mean),
        color=@chart.field(
          "val",
          scale=@chart.VegaScaleRef::Config(
            @chart.VegaScale::VegaScale(
              scheme=@chart.VegaScheme::Params(
                @chart.VegaSchemeParams::VegaSchemeParams(
                  name="viridis",
                  count=7,
                ),
              ),
            ),
          ),
          legend=@chart.VegaLegendRef::Config(
            @chart.VegaLegend::VegaLegend(
              type_=@chart.VegaLegendType::Gradient,
              orient=@chart.VegaLegendOrient::TopRight,
              gradient_length=200,
              title="Mean value",
              format=".1f",
            ),
          ),
        ),
      ),
    ),
    (
      "title_view_projection.json",
      @chart.ChartSpec::of(
        @chart.ChartKind::Geoshape,
        shape=@chart.field("grp", type_override=@chart.VegaType::Geojson),
        title=@chart.VegaTitle::Params(
          @chart.VegaTitleParams::VegaTitleParams(
            text="Regions",
            subtitle="by revenue",
            anchor=@chart.VegaAnchor::End,
            offset=10,
          ),
        ),
        view=@chart.VegaViewBackground::VegaViewBackground(
          fill="#ffffff",
          stroke="#dddddd",
          stroke_dash=[4.0, 2.0],
          corner_radius=4,
        ),
        projection=@chart.VegaProjection::VegaProjection(
          type_=@chart.VegaProjectionType::Mercator,
          center=(0.0, 0.0),
          scale=120,
        ),
      ),
    ),
    (
      "boxplot_plain.json",
      @chart.ChartSpec::boxplot(@chart.field("cat"), @chart.field("val")),
    ),
    (
      "duration_quantitative.json",
      // A duration column types quantitative and its cells leave as
      // microsecond counts — Vega's temporal has no ISO-duration parser.
      @chart.ChartSpec::line(@chart.field("dur"), @chart.field("val")),
    ),
    (
      "field_escape.json",
      // A column literally named `price.usd` escapes in every reference
      // — the encoding field, the by-field sort, the filter predicate,
      // the aggregate's input and group-by — while the record key in
      // data.values stays raw.
      @chart.ChartSpec::of(
        @chart.ChartKind::Point,
        x=@chart.field(
          "price.usd",
          type_override=@chart.VegaType::Quantitative,
          sort=@chart.VegaChannelSort::ByField("grp", None),
        ),
        y=@chart.field("val"),
        transform=[
          @chart.VegaTransform::Filter(
            @chart.VegaFilterTransform::VegaFilterTransform(
              filter=@chart.VegaPredicate::OneOf(
                "price.usd",
                [Json::string("3"), Json::string("4")],
                None,
              ),
            ),
          ),
          @chart.VegaTransform::Aggregate(
            @chart.VegaAggregateTransform::VegaAggregateTransform(
              aggregate=[
                @chart.VegaAggField::VegaAggField(
                  op=@chart.VegaAggregate::Sum,
                  field="val",
                  as_="total",
                ),
              ],
              groupby=["price.usd"],
            ),
          ),
        ],
      ),
    ),
    // The one-mark-per-spec half of the mark coverage: every ChartKind
    // the corpus had no spec for gets one, so each mark's own emitted
    // spelling rides a schema-walked file.
    (
      "mark_tick.json",
      @chart.ChartSpec::tick(@chart.field("cat"), @chart.field("val")),
    ),
    (
      "mark_rect.json",
      @chart.ChartSpec::rect(@chart.field("cat"), @chart.field("val")),
    ),
    (
      "mark_rule.json",
      @chart.ChartSpec::rule(@chart.field("cat"), @chart.field("val")),
    ),
    (
      "mark_circle.json",
      @chart.ChartSpec::circle(@chart.field("val"), @chart.field("val")),
    ),
    (
      "mark_square.json",
      @chart.ChartSpec::square(@chart.field("val"), @chart.field("val")),
    ),
    (
      "mark_trail.json",
      @chart.ChartSpec::trail(@chart.field("ts"), @chart.field("val")),
    ),
    (
      "mark_text.json",
      @chart.ChartSpec::text(
        @chart.field("cat"),
        @chart.field("val"),
        @chart.field("grp"),
        size=@chart.field("val"),
      ),
    ),
    (
      "mark_errorband.json",
      @chart.ChartSpec::errorband(
        @chart.field("cat"),
        @chart.field("val"),
        y_error=@chart.field("val"),
        y_error2=@chart.field("val"),
      ),
    ),
    // The one-transform-per-spec half of the transform coverage: every
    // VegaTransform variant the corpus had no spec for gets one. The
    // encodings reference original frame columns (or `count()`) — the
    // emitter resolves channel fields against the frame, not against
    // what the transforms will have produced.
    (
      "transform_bin.json",
      @chart.ChartSpec::of(
        @chart.ChartKind::Bar,
        x=@chart.field("cat"),
        y=@chart.VegaChannel::count(),
        transform=[
          @chart.VegaTransform::Bin(
            @chart.VegaBinTransform::VegaBinTransform(
              bin=@chart.VegaBin::Params(
                @chart.VegaBinParams::VegaBinParams(maxbins=10),
              ),
              field="val",
              as_=@chart.VegaAsField::Pair("val_start", "val_end"),
            ),
          ),
        ],
      ),
    ),
    (
      "transform_density.json",
      @chart.ChartSpec::of(
        @chart.ChartKind::Area,
        x=@chart.field("val"),
        y=@chart.VegaChannel::count(),
        transform=[
          @chart.VegaTransform::Density(
            @chart.VegaDensityTransform::VegaDensityTransform(
              density="val",
              as_=["v", "d"],
              bandwidth=0.5,
              counts=true,
              cumulative=true,
              extent=[0.0, 10.0],
              groupby=["grp"],
              steps=20,
              minsteps=2,
              maxsteps=50,
            ),
          ),
        ],
      ),
    ),
    (
      "transform_extent.json",
      @chart.ChartSpec::of(
        @chart.ChartKind::Bar,
        x=@chart.field("cat"),
        y=@chart.field("val"),
        transform=[
          @chart.VegaTransform::Extent(
            @chart.VegaExtentTransform::VegaExtentTransform(
              extent="val",
              param="extent_param",
            ),
          ),
        ],
      ),
    ),
    (
      "transform_flatten.json",
      @chart.ChartSpec::of(
        @chart.ChartKind::Bar,
        x=@chart.field("grp"),
        y=@chart.VegaChannel::count(),
        transform=[
          @chart.VegaTransform::Flatten(
            @chart.VegaFlattenTransform::VegaFlattenTransform(flatten=["cat"], as_=[
              "flat",
            ]),
          ),
        ],
      ),
    ),
    (
      "transform_impute.json",
      @chart.ChartSpec::of(
        @chart.ChartKind::Point,
        x=@chart.field("grp"),
        y=@chart.field("val"),
        transform=[
          @chart.VegaTransform::Impute(
            @chart.VegaImputeTransform::VegaImputeTransform(
              impute="val",
              key="ts",
              method_=@chart.VegaImputeMethod::Mean,
              groupby=["grp"],
              frame=[-1.0, 1.0],
            ),
          ),
        ],
      ),
    ),
    (
      "transform_joinaggregate.json",
      @chart.ChartSpec::of(
        @chart.ChartKind::Bar,
        x=@chart.field("cat"),
        y=@chart.field("val"),
        color=@chart.field("grp"),
        transform=[
          @chart.VegaTransform::JoinAggregate(
            @chart.VegaJoinAggregateTransform::VegaJoinAggregateTransform(
              joinaggregate=[
                @chart.VegaAggField::VegaAggField(
                  op=@chart.VegaAggregate::Mean,
                  field="val",
                  as_="avg",
                ),
              ],
              groupby=["grp"],
            ),
          ),
        ],
      ),
    ),
    (
      "transform_loess.json",
      @chart.ChartSpec::of(
        @chart.ChartKind::Point,
        x=@chart.field("ts"),
        y=@chart.field("val"),
        transform=[
          @chart.VegaTransform::Loess(
            @chart.VegaLoessTransform::VegaLoessTransform(
              loess="val",
              on="ts",
              as_=["f", "d"],
              bandwidth=0.3,
              groupby=["grp"],
            ),
          ),
        ],
      ),
    ),
    (
      "transform_pivot.json",
      // The pivot consumes `cat` and `val` (they become columns), so the
      // encoding counts rows over what survives — the same rule the
      // window corpus spec follows.
      @chart.ChartSpec::of(
        @chart.ChartKind::Bar,
        x=@chart.field("grp"),
        y=@chart.VegaChannel::count(),
        transform=[
          @chart.VegaTransform::Pivot(
            @chart.VegaPivotTransform::VegaPivotTransform(
              pivot="cat",
              value="val",
              groupby=["grp"],
              limit=5,
              op=@chart.VegaAggregate::Sum,
            ),
          ),
        ],
      ),
    ),
    (
      "transform_quantile.json",
      @chart.ChartSpec::of(
        @chart.ChartKind::Point,
        x=@chart.field("grp"),
        y=@chart.VegaChannel::count(),
        transform=[
          @chart.VegaTransform::Quantile(
            @chart.VegaQuantileTransform::VegaQuantileTransform(
              quantile="val",
              as_=["q", "v"],
              probs=[0.25, 0.75],
              step=0.01,
              groupby=["grp"],
            ),
          ),
        ],
      ),
    ),
    (
      "transform_regression.json",
      @chart.ChartSpec::of(
        @chart.ChartKind::Line,
        x=@chart.field("ts"),
        y=@chart.field("val"),
        transform=[
          @chart.VegaTransform::Regression(
            @chart.VegaRegressionTransform::VegaRegressionTransform(
              regression="val",
              on="ts",
              as_=["f", "d"],
              method_=@chart.VegaRegressionMethod::Poly,
              order=2,
              groupby=["grp"],
              params=true,
            ),
          ),
        ],
      ),
    ),
    (
      "transform_sample.json",
      @chart.ChartSpec::of(
        @chart.ChartKind::Point,
        x=@chart.field("cat"),
        y=@chart.field("val"),
        transform=[
          @chart.VegaTransform::Sample(
            @chart.VegaSampleTransform::VegaSampleTransform(sample=1),
          ),
        ],
      ),
    ),
    (
      "transform_stack.json",
      @chart.ChartSpec::of(
        @chart.ChartKind::Bar,
        x=@chart.field("cat"),
        y=@chart.field("val"),
        color=@chart.field("grp"),
        transform=[
          @chart.VegaTransform::Stack(
            @chart.VegaStackTransform::VegaStackTransform(
              stack="val",
              groupby=["cat"],
              as_=@chart.VegaAsField::Pair("lo", "hi"),
              offset=@chart.VegaStackOffset::Normalize,
              sort=[
                @chart.VegaSortField::VegaSortField(
                  field="ts",
                  order=@chart.VegaSort::Descending,
                ),
              ],
            ),
          ),
        ],
      ),
    ),
    (
      "transform_timeunit.json",
      @chart.ChartSpec::of(
        @chart.ChartKind::Line,
        x=@chart.field("ts", time_unit=@chart.VegaTimeUnit::Month),
        y=@chart.field("val"),
        transform=[
          @chart.VegaTransform::TimeUnit(
            @chart.VegaTimeUnitTransform::VegaTimeUnitTransform(
              time_unit=@chart.VegaTimeUnit::Month,
              field="ts",
              as_="month",
            ),
          ),
        ],
      ),
    ),
    (
      "channel_aggregate_forms.json",
      // The four aggregate variants whose schema arm is an object: the arg
      // extrema name the channel's own field (`{"argmax": field}`), the
      // exponential pair carries its required scale parameter
      // (`{"exponential": n}`) — the bare strings are in neither union.
      @chart.ChartSpec::of(
        @chart.ChartKind::Bar,
        x=@chart.field("cat"),
        y=@chart.field("val", aggregate=@chart.VegaAggregate::Argmax),
        color=@chart.field("grp", aggregate=@chart.VegaAggregate::Argmin),
        size=@chart.field(
          "val",
          aggregate=@chart.VegaAggregate::Exponential(2.5),
        ),
        opacity=@chart.field(
          "val",
          aggregate=@chart.VegaAggregate::Exponentialb(0.5),
        ),
      ),
    ),
    (
      "transform_aggregate_forms.json",
      // The aggregate transform's `op` union: the exponential pair as
      // objects, the arg extrema bare (NonArgAggregateFieldOp lists them).
      @chart.ChartSpec::of(
        @chart.ChartKind::Bar,
        x=@chart.field("cat"),
        y=@chart.VegaChannel::count(),
        transform=[
          @chart.VegaTransform::Aggregate(
            @chart.VegaAggregateTransform::VegaAggregateTransform(
              aggregate=[
                @chart.VegaAggField::VegaAggField(
                  op=@chart.VegaAggregate::Exponential(2.0),
                  field="val",
                  as_="smooth",
                ),
                @chart.VegaAggField::VegaAggField(
                  op=@chart.VegaAggregate::Exponentialb(0.5),
                  field="val",
                  as_="smooth_b",
                ),
                @chart.VegaAggField::VegaAggField(
                  op=@chart.VegaAggregate::Argmax,
                  field="val",
                  as_="top",
                ),
              ],
              groupby=["grp"],
            ),
          ),
        ],
      ),
    ),
    (
      "channel_value_arms.json",
      // One constant per value-definition family the schema types
      // differently: a number on the error / order / far-corner channels,
      // a string on the text / href / color channels, a number array on
      // strokeDash. The schema walker holds each to its own arm.
      @chart.ChartSpec::of(
        @chart.ChartKind::Point,
        x=@chart.field("cat"),
        y=@chart.field("val"),
        x_error=@chart.constant(Json::number(0.5)),
        order=@chart.constant(Json::number(1)),
        latitude2=@chart.constant(Json::number(10)),
        text=@chart.constant(Json::string("point")),
        href=@chart.constant(Json::string("https://example.com")),
        color=@chart.constant(Json::string("steelblue")),
        stroke_dash=@chart.constant(
          Json::array([Json::number(4), Json::number(2)]),
        ),
      ),
    ),
    (
      "channel_modifier_narrowing.json",
      // Modifiers outside the channel's own arm set are dropped: `order`'s
      // sort is the bare sort-order enum (a by-field sort is dropped), a
      // secondary channel's bin arm is null alone, and the time channel
      // carries its full Sort union but no "binned" marker.
      @chart.ChartSpec::of(
        @chart.ChartKind::Bar,
        x=@chart.field("cat"),
        y=@chart.field("val"),
        order=@chart.field(
          "val",
          sort=@chart.VegaChannelSort::ByField("grp", None),
        ),
        x2=@chart.field("val", bin=@chart.VegaBin::Binned),
        time=@chart.field(
          "ts",
          sort=@chart.VegaChannelSort::values([Json::string("a")]),
          bin=@chart.VegaBin::Binned,
        ),
      ),
    ),
    (
      "channel_geoposition.json",
      // The latitude / longitude field definition (`LatLongFieldDef`) types
      // its field the "quantitative" const and carries a null-only bin arm,
      // so a set bin is dropped; the far corners are secondary channels.
      @chart.ChartSpec::of(
        @chart.ChartKind::Point,
        x=@chart.field("cat"),
        y=@chart.field("val"),
        latitude=@chart.field("val", bin=@chart.VegaBin::Binned),
        longitude=@chart.field("val"),
        latitude2=@chart.constant(Json::number(1)),
        longitude2=@chart.constant(Json::number(2)),
      ),
    ),
  ]
}

///|
/// The composition half of the corpus: one chart per operator.
fn corpus_charts() -> Array[(String, @chart.Chart)] {
  [
    (
      "layer_line_point.json",
      @chart.Chart::Layer(
        @chart.VegaLayer::VegaLayer(
          [
            @chart.Chart::of(
              @chart.ChartSpec::point(@chart.field("val"), @chart.field("val")),
            ),
            @chart.Chart::of(
              @chart.ChartSpec::line(
                @chart.field("val"),
                @chart.field("val"),
                color=@chart.field("grp"),
              ),
            ),
          ],
          title=@chart.VegaTitle::Text("Value against itself"),
          resolve=@chart.VegaResolve::VegaResolve(
            legend=@chart.VegaLegendResolve::VegaLegendResolve(
              color=@chart.VegaResolveMode::Independent,
            ),
          ),
        ),
      ),
    ),
    (
      "layer_transform.json",
      // The layer operator carries its own pipeline: the filter runs
      // before the children render, so every member plots the filtered
      // rows — the same wrapper-level `transform` the concat / facet /
      // repeat corpus specs pin for their operators.
      @chart.Chart::Layer(
        @chart.VegaLayer::VegaLayer(
          [
            @chart.Chart::of(
              @chart.ChartSpec::line(@chart.field("cat"), @chart.field("val")),
            ),
            @chart.Chart::of(
              @chart.ChartSpec::point(@chart.field("val"), @chart.field("val")),
            ),
          ],
          transform=[
            @chart.VegaTransform::Filter(
              @chart.VegaFilterTransform::VegaFilterTransform(
                filter=@chart.VegaPredicate::Valid("val", true, None),
              ),
            ),
          ],
        ),
      ),
    ),
    (
      "facet_header.json",
      @chart.Chart::Facet(
        @chart.VegaFacet::VegaFacet(
          @chart.Chart::of(
            @chart.ChartSpec::bar(@chart.field("cat"), @chart.field("val")),
          ),
          row=@chart.VegaFacetChannel::VegaFacetChannel(
            field="grp",
            header=@chart.VegaHeader::VegaHeader(
              title="Group",
              label_angle=-30.0,
            ),
          ),
          column=@chart.VegaFacetChannel::VegaFacetChannel(
            field="cat",
            sort=@chart.VegaChannelSort::ByField(
              "val",
              Some(@chart.VegaSort::Descending),
            ),
            bin=@chart.VegaBin::On,
          ),
          columns=2,
          spacing=@chart.VegaSpacing::Px(8),
        ),
      ),
    ),
    (
      "repeat_columns.json",
      @chart.Chart::Repeat(
        @chart.VegaRepeat::VegaRepeat(
          @chart.Chart::of(
            @chart.ChartSpec::line(
              @chart.field("cat"),
              // The y channel references the repeat variable itself —
              // each panel plots the field that panel repeats over,
              // which is what makes the panels differ; a plain field
              // here would render every panel identical.
              @chart.VegaChannel::repeat(
                repeat_ref=@chart.VegaRepeatRef::Column,
                aggregate=Mean,
              ),
              title="Measures",
            ),
          ),
          column=["val", "ts", "price.usd"],
          spacing=@chart.VegaSpacing::Px(6),
        ),
      ),
    ),
    (
      "concat_wrap.json",
      @chart.Chart::Concat(
        @chart.VegaConcat::VegaConcat(
          [
            @chart.Chart::of(
              @chart.ChartSpec::bar(@chart.field("cat"), @chart.field("val")),
            ),
            @chart.Chart::Layer(
              @chart.VegaLayer::VegaLayer([
                @chart.Chart::of(
                  @chart.ChartSpec::point(
                    @chart.field("val"),
                    @chart.field("val"),
                  ),
                ),
              ]),
            ),
          ],
          align=@chart.VegaAlignMode::Layout(@chart.VegaLayoutAlign::Each),
          columns=1,
          resolve=@chart.VegaResolve::VegaResolve(
            scale=@chart.VegaScaleResolve::VegaScaleResolve(
              y=@chart.VegaResolveMode::Independent,
            ),
          ),
        ),
      ),
    ),
    (
      "vconcat_pair.json",
      @chart.Chart::VConcat(
        @chart.VegaConcat::VegaConcat(
          [
            @chart.Chart::of(
              @chart.ChartSpec::bar(@chart.field("cat"), @chart.field("val")),
            ),
            @chart.Chart::of(
              @chart.ChartSpec::area(
                @chart.field("ts", time_unit=@chart.VegaTimeUnit::Month),
                @chart.field("val"),
              ),
            ),
          ],
          bounds=@chart.VegaBounds::Flush,
        ),
      ),
    ),
    (
      "hconcat_pair.json",
      // The horizontal half of the concat operators — the one direction
      // the corpus had no spec for; its children and chrome mirror
      // `vconcat_pair`'s so the pair of files pins the layout
      // difference alone.
      @chart.Chart::HConcat(
        @chart.VegaConcat::VegaConcat(
          [
            @chart.Chart::of(
              @chart.ChartSpec::bar(@chart.field("cat"), @chart.field("val")),
            ),
            @chart.Chart::of(
              @chart.ChartSpec::point(@chart.field("val"), @chart.field("val")),
            ),
          ],
          bounds=@chart.VegaBounds::Flush,
        ),
      ),
    ),
    (
      "transforms_filter.json",
      @chart.Chart::of(
        @chart.ChartSpec::of(
          @chart.ChartKind::Bar,
          x=@chart.field("cat"),
          y=@chart.field("val"),
          transform=[
            @chart.VegaTransform::Filter(
              @chart.VegaFilterTransform::VegaFilterTransform(
                filter=@chart.VegaPredicate::all_of([
                  @chart.VegaPredicate::Valid("val", true, None),
                  @chart.VegaPredicate::Expr("datum.cat != 'z'"),
                ]),
              ),
            ),
            @chart.VegaTransform::Calculate(
              @chart.VegaCalculateTransform::VegaCalculateTransform(
                calculate="datum.val * 2",
                as_="doubled",
              ),
            ),
          ],
        ),
      ),
    ),
    (
      "transforms_window.json",
      @chart.Chart::of(
        @chart.ChartSpec::of(
          @chart.ChartKind::Line,
          x=@chart.field("ts", time_unit=@chart.VegaTimeUnit::Month),
          // The fold below removes `val` and `running` from the data
          // (replacing them with the key / value pair), so the encoding
          // counts rows instead of reading a folded-away field — a
          // column the runtime can resolve after every transform has
          // run. `ts` and `grp` survive the fold untouched.
          y=@chart.VegaChannel::count(),
          color=@chart.field("grp"),
          transform=[
            @chart.VegaTransform::Window(
              @chart.VegaWindowTransform::VegaWindowTransform(
                window=[
                  @chart.VegaWindowField::VegaWindowField(
                    op=@chart.VegaWindowFieldOp::Aggregate(
                      @chart.VegaAggregate::Sum,
                    ),
                    field="val",
                    as_="running",
                  ),
                  // The window-only half of the op union: a field-less
                  // rank, and a lag with its param offset.
                  @chart.VegaWindowField::VegaWindowField(
                    op=@chart.VegaWindowFieldOp::WindowOnly(Rank),
                    as_="rank",
                  ),
                  @chart.VegaWindowField::VegaWindowField(
                    op=@chart.VegaWindowFieldOp::WindowOnly(Lag),
                    field="val",
                    as_="previous",
                    param=1,
                  ),
                ],
                sort=[
                  @chart.VegaSortField::VegaSortField(
                    field="ts",
                    order=@chart.VegaSort::Ascending,
                  ),
                ],
                frame=(
                  @chart.VegaFrameLimit::Open,
                  @chart.VegaFrameLimit::Num(0),
                ),
              ),
            ),
            @chart.VegaTransform::Fold(
              @chart.VegaFoldTransform::VegaFoldTransform(
                fold=["val", "running"],
                as_=["measure", "amount"],
              ),
            ),
          ],
        ),
      ),
    ),
    (
      "params_brush.json",
      @chart.Chart::of(
        @chart.ChartSpec::of(
          @chart.ChartKind::Area,
          x=@chart.field("ts"),
          y=@chart.field("val"),
          params=[
            @chart.VegaParam::Selection(
              @chart.VegaSelectionParam::VegaSelectionParam(
                name="brush",
                select=@chart.VegaSelect::Interval(
                  @chart.VegaIntervalSelect::VegaIntervalSelect(
                    encodings=["x"],
                    mark=@chart.VegaBrush::VegaBrush(
                      fill="#669eff",
                      fill_opacity=0.2,
                    ),
                  ),
                ),
                bind=@chart.VegaBind::Range(
                  @chart.VegaBindRange::VegaBindRange(min=0, max=100),
                ),
              ),
            ),
            @chart.VegaParam::Variable(
              @chart.VegaVariableParam::VegaVariableParam(
                name="cutoff",
                value=Json::number(10),
                bind=@chart.VegaBind::Checkbox(
                  @chart.VegaBindCheckbox::VegaBindCheckbox(),
                ),
              ),
            ),
          ],
        ),
      ),
    ),
    (
      "params_condition.json",
      @chart.Chart::of(
        @chart.ChartSpec::of(
          @chart.ChartKind::Point,
          x=@chart.field("val"),
          y=@chart.field("val"),
          color=@chart.field(
            "grp",
            condition=@chart.VegaCondition::When(
              @chart.VegaPredicate::Expr("datum.val > 1"),
              Json::string("orangered"),
            ),
          ),
          params=[
            @chart.VegaParam::Selection(
              @chart.VegaSelectionParam::VegaSelectionParam(
                name="picked",
                select=@chart.VegaSelect::Point(
                  @chart.VegaPointSelect::VegaPointSelect(
                    on="click",
                    fields=["cat"],
                    nearest=true,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    ),
    (
      "layer_nested_chrome.json",
      @chart.Chart::Layer(
        @chart.VegaLayer::VegaLayer(
          [
            // A member built with the full top-level chrome: every
            // host-disallowed key (width, height, autosize, background,
            // padding, config, usermeta) is filtered at emission — the
            // corpus spec pins the filtered shape against the schema.
            @chart.Chart::of(
              @chart.ChartSpec::of(
                @chart.ChartKind::Bar,
                x=@chart.field("cat"),
                y=@chart.field("val"),
                name="member",
                title=@chart.VegaTitle::Text("Chrome-heavy member"),
                width=@chart.VegaExtent::Px(400),
                height=@chart.VegaExtent::Step(20),
                autosize=@chart.VegaAutoSize::Fit,
                background="#123456",
                padding=@chart.VegaPadding::Px(5),
                config=@chart.VegaConfig::VegaConfig(background="#654321"),
                usermeta=Json::object({ "k": Json::string("v") }),
              ),
            ),
            @chart.Chart::of(
              @chart.ChartSpec::line(@chart.field("val"), @chart.field("val")),
            ),
          ],
          title=@chart.VegaTitle::Text("Layered"),
        ),
      ),
    ),
    (
      "facet_nested_params.json",
      @chart.Chart::Facet(
        @chart.VegaFacet::VegaFacet(
          // The facet child keeps its view frame but drops top-level
          // chrome, and its selection param drops the `views` key that
          // only the top-level parameter form carries.
          @chart.Chart::of(
            @chart.ChartSpec::of(
              @chart.ChartKind::Point,
              x=@chart.field("val"),
              y=@chart.field("val"),
              width=@chart.VegaExtent::Px(150),
              view=@chart.VegaViewBackground::VegaViewBackground(fill="#eee"),
              autosize=@chart.VegaAutoSize::FitX,
              config=@chart.VegaConfig::VegaConfig(background="#000000"),
              params=[
                @chart.VegaParam::Selection(
                  @chart.VegaSelectionParam::VegaSelectionParam(
                    name="brush",
                    select=@chart.VegaSelect::Interval(
                      @chart.VegaIntervalSelect::VegaIntervalSelect(encodings=[
                        "x",
                      ]),
                    ),
                    views=["view_1", "view_2"],
                  ),
                ),
              ],
            ),
          ),
          row=@chart.VegaFacetChannel::VegaFacetChannel(field="grp"),
        ),
      ),
    ),
    (
      "lookup_param.json",
      @chart.Chart::of(
        @chart.ChartSpec::of(
          @chart.ChartKind::Bar,
          x=@chart.field("cat"),
          y=@chart.field("val"),
          transform=[
            // The parameter-driven lookup source: the schema's
            // LookupSelection, whose `key` and `param` are both required.
            @chart.VegaTransform::Lookup(
              @chart.VegaLookupTransform::VegaLookupTransform(
                lookup="cat",
                from_=@chart.VegaLookupFrom::Param("grp", "picked"),
              ),
            ),
          ],
          params=[
            @chart.VegaParam::Selection(
              @chart.VegaSelectionParam::VegaSelectionParam(
                name="picked",
                select=@chart.VegaSelect::Point(
                  @chart.VegaPointSelect::VegaPointSelect(fields=["grp"]),
                ),
              ),
            ),
          ],
        ),
      ),
    ),
    (
      "lookup_data_named.json",
      @chart.Chart::of(
        @chart.ChartSpec::of(
          @chart.ChartKind::Bar,
          x=@chart.field("cat"),
          y=@chart.field("val"),
          transform=[
            // The Data-form lookup source: the schema's `LookupData.data`
            // is a `Data` object, carried here as a named source.
            @chart.VegaTransform::Lookup(
              @chart.VegaLookupTransform::VegaLookupTransform(
                lookup="cat",
                from_=@chart.VegaLookupFrom::Data(
                  @chart.VegaLookupData::VegaLookupData(
                    data="regions",
                    key="name",
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    ),
    (
      "config_selection.json",
      @chart.Chart::of(
        @chart.ChartSpec::of(
          @chart.ChartKind::Bar,
          x=@chart.field("cat"),
          y=@chart.field("val"),
          config=@chart.VegaConfig::VegaConfig(
            selection=@chart.VegaSelectionConfig::VegaSelectionConfig(
              point=@chart.VegaPointSelect::VegaPointSelect(nearest=true, fields=[
                "cat",
              ]),
              interval=@chart.VegaIntervalSelect::VegaIntervalSelect(
                zoom="wheel!",
                encodings=["x"],
              ),
            ),
          ),
        ),
      ),
    ),
    (
      "config_theme.json",
      @chart.Chart::of(
        @chart.ChartSpec::of(
          @chart.ChartKind::Bar,
          x=@chart.field("cat"),
          y=@chart.field("val"),
          config=@chart.VegaConfig::VegaConfig(
            background="#fafafa",
            font="sans-serif",
            count_title="Rows",
            mark=@chart.VegaMarkStyle::VegaMarkStyle(
              color="steelblue",
              fill_opacity=0.8,
              interpolate=@chart.VegaMarkInterpolate::Monotone,
            ),
            bar=@chart.VegaMarkStyle::VegaMarkStyle(bin_spacing=2),
            scale=@chart.VegaScaleConfig::VegaScaleConfig(
              clamp=true,
              invalid=@chart.VegaScaleInvalidDataConfig::VegaScaleInvalidDataConfig(
                color=@chart.VegaScaleInvalidData::ZeroOrMin,
                x=@chart.VegaScaleInvalidData::Value(Json::number(0)),
              ),
            ),
            axis=@chart.VegaAxis::VegaAxis(grid=false),
            legend=@chart.VegaLegendConfig::VegaLegendConfig(
              orient=@chart.VegaLegendOrient::Right,
              symbol_type="circle",
              columns=2,
            ),
            title=@chart.VegaTitleConfig::VegaTitleConfig(
              anchor=@chart.VegaAnchor::End,
              subtitle_font_size=11,
            ),
            view=@chart.VegaViewConfig::VegaViewConfig(
              step=24,
              fill="#fff",
              discrete_width=@chart.VegaDiscreteSize::Step(30),
            ),
            range=@chart.VegaRangeConfig::VegaRangeConfig(category=[
              "#1f77b4", "#ff7f0e",
            ]),
            number_format=".2f",
          ),
          usermeta=Json::object({ "owner": Json::string("dashboard") }),
        ),
      ),
    ),
  ]
}

///|
test "corpus: every committed spec matches the emitter byte for byte" {
  let df = corpus_df()
  let refresh = @env.get_env_var("MOONFRAME_VEGA_CORPUS_REFRESH") is Some("1")
  for entry in corpus_specs() {
    let (file, spec) = entry
    let emitted = @chart.format_vega_lite(df, @chart.Chart::of(spec))
    let path = "chart/corpus/" + file
    if refresh {
      @fs.write_string_to_file(path, emitted)
    } else {
      assert_eq(emitted, @fs.read_file_to_string(path))
    }
  }
  for entry in corpus_charts() {
    let (file, chart) = entry
    let emitted = @chart.format_vega_lite(df, chart)
    let path = "chart/corpus/" + file
    if refresh {
      @fs.write_string_to_file(path, emitted)
    } else {
      assert_eq(emitted, @fs.read_file_to_string(path))
    }
  }
  if refresh {
    println(
      "corpus: refreshed — review the diffs, then rerun without the variable",
    )
  }
}
