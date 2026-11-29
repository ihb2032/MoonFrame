// Blackbox tests for the `VegaChannel` family: the modifier enums, their
// emitted Vega-Lite keys, and the array-ownership contracts on the
// builders. The big enums (`VegaAggregate`'s twenty-five ops,
// `VegaTimeUnit`'s eighty units) are covered by generated tables that
// name every variant with the exact schema string it must emit — the
// same table shape the schema generator wrote the enums from, so a
// variant and its expected spelling live one line apart.

///|
/// The fixture frame every channel test renders against.
fn channel_df() -> @frame.DataFrame raise @types.DataError {
  @frame.DataFrame::DataFrame([
    @series.Series::from_strings("cat", ["x", "y"]),
    @series.Series::from_ints("val", [1, 2]),
    @series.Series::from_timestamp_options("ts", [
      Some(1_704_067_200_000_000L),
      Some(1_704_075_840_000_000L),
    ]),
  ])
}

///|
/// `format_vega_lite` of a one-channel spec reading `key` of the `y`
/// channel — the reader the tables below share.
fn y_key(spec : String, key : String) -> String {
  let parsed = @json.parse(spec) catch { _ => return "<unparsable>" }
  match parsed {
    Object(obj) =>
      match obj.get("encoding") {
        Some(Object(enc)) =>
          match enc.get("y") {
            Some(Object(c)) =>
              match c.get(key) {
                Some(String(t)) => t
                Some(True) => "true"
                Some(False) => "false"
                _ => "<missing>"
              }
            _ => "<missing>"
          }
        _ => "<missing>"
      }
    _ => "<unparsable>"
  }
}

///|
/// `format_vega_lite` of a bar whose `y` is `field("val", aggregate=op)`.
fn aggregate_spec(
  df : @frame.DataFrame,
  op : @chart.VegaAggregate,
) -> String raise @types.DataError {
  @chart.format_vega_lite(
    df,
    @chart.Chart::of(
      @chart.ChartSpec::bar(
        @chart.field("cat"),
        @chart.field("val", aggregate=op),
      ),
    ),
  )
}

///|
/// The stringified JSON of one key of the `y` channel (or `<missing>`) —
/// the reader for values that are objects rather than bare strings.
fn y_json(spec : String, key : String) -> String {
  let parsed = @json.parse(spec) catch { _ => return "<unparsable>" }
  match parsed {
    Object(obj) =>
      match obj.get("encoding") {
        Some(Object(enc)) =>
          match enc.get("y") {
            Some(Object(c)) =>
              match c.get(key) {
                Some(v) => v.stringify()
                None => "<missing>"
              }
            _ => "<missing>"
          }
        _ => "<missing>"
      }
    _ => "<unparsable>"
  }
}

///|
test "each VegaAggregate variant emits its schema aggregate form" {
  let df = channel_df()
  // The argument-free operations are the schema's bare-string
  // `NonArgAggregateOp` list.
  let bare = [
    (@chart.VegaAggregate::Average, "average"),
    (@chart.VegaAggregate::Count, "count"),
    (@chart.VegaAggregate::Distinct, "distinct"),
    (@chart.VegaAggregate::Max, "max"),
    (@chart.VegaAggregate::Mean, "mean"),
    (@chart.VegaAggregate::Median, "median"),
    (@chart.VegaAggregate::Min, "min"),
    (@chart.VegaAggregate::Missing, "missing"),
    (@chart.VegaAggregate::Product, "product"),
    (@chart.VegaAggregate::Q1, "q1"),
    (@chart.VegaAggregate::Q3, "q3"),
    (@chart.VegaAggregate::CI0, "ci0"),
    (@chart.VegaAggregate::CI1, "ci1"),
    (@chart.VegaAggregate::Stderr, "stderr"),
    (@chart.VegaAggregate::Stdev, "stdev"),
    (@chart.VegaAggregate::Stdevp, "stdevp"),
    (@chart.VegaAggregate::Sum, "sum"),
    (@chart.VegaAggregate::Valid, "valid"),
    (@chart.VegaAggregate::Values, "values"),
    (@chart.VegaAggregate::Variance, "variance"),
    (@chart.VegaAggregate::Variancep, "variancep"),
  ]
  for case in bare {
    let (op, expected) = case
    let spec = aggregate_spec(df, op)
    assert_eq(y_key(spec, "aggregate"), expected)
    // The aggregation is declared, not applied: dtype inference stands
    // untouched, and the field key survives — except for Count, the one
    // aggregate that reads no column.
    assert_eq(y_key(spec, "type"), "quantitative")
    if !(op is @chart.VegaAggregate::Count) {
      assert_eq(y_key(spec, "field"), "val")
    } else {
      assert_eq(y_key(spec, "field"), "<missing>")
    }
  }
  // The arg extrema leave the string arm for the schema's object form,
  // naming the channel's own field (`ArgmaxDef` / `ArgminDef` require one).
  assert_eq(
    y_json(aggregate_spec(df, @chart.VegaAggregate::Argmax), "aggregate"),
    "{\"argmax\":\"val\"}",
  )
  assert_eq(
    y_json(aggregate_spec(df, @chart.VegaAggregate::Argmin), "aggregate"),
    "{\"argmin\":\"val\"}",
  )
  // The exponential pair carries its required scale parameter; the bare
  // string is in neither the channel union nor the transform's `op` union.
  assert_eq(
    y_json(
      aggregate_spec(df, @chart.VegaAggregate::Exponential(2.5)),
      "aggregate",
    ),
    "{\"exponential\":2.5}",
  )
  assert_eq(
    y_json(
      aggregate_spec(df, @chart.VegaAggregate::Exponentialb(0.5)),
      "aggregate",
    ),
    "{\"exponentialb\":0.5}",
  )
  // An arg extremum on a channel with no field (a repeat reference) has no
  // name the required object could carry.
  let unnamed = Ok(
    @chart.format_vega_lite(
      df,
      @chart.Chart::of(
        @chart.ChartSpec::bar(
          @chart.field("cat"),
          @chart.VegaChannel::repeat(
            repeat_ref=@chart.VegaRepeatRef::Column,
            aggregate=@chart.VegaAggregate::Argmax,
          ),
        ),
      ),
    ),
  ) catch {
    e => Err(e)
  }
  assert_true(unnamed is Err(@types.DataError::InvalidOperation(_)))
}

///|
test "each VegaTimeUnit variant emits the schema's own timeUnit string" {
  let df = channel_df()
  let cases = [
    (@chart.VegaTimeUnit::Year, "year"),
    (@chart.VegaTimeUnit::Quarter, "quarter"),
    (@chart.VegaTimeUnit::Month, "month"),
    (@chart.VegaTimeUnit::Week, "week"),
    (@chart.VegaTimeUnit::Day, "day"),
    (@chart.VegaTimeUnit::Dayofyear, "dayofyear"),
    (@chart.VegaTimeUnit::Date, "date"),
    (@chart.VegaTimeUnit::Hours, "hours"),
    (@chart.VegaTimeUnit::Minutes, "minutes"),
    (@chart.VegaTimeUnit::Seconds, "seconds"),
    (@chart.VegaTimeUnit::Milliseconds, "milliseconds"),
    (@chart.VegaTimeUnit::UtcYear, "utcyear"),
    (@chart.VegaTimeUnit::UtcQuarter, "utcquarter"),
    (@chart.VegaTimeUnit::UtcMonth, "utcmonth"),
    (@chart.VegaTimeUnit::UtcWeek, "utcweek"),
    (@chart.VegaTimeUnit::UtcDay, "utcday"),
    (@chart.VegaTimeUnit::UtcDayofyear, "utcdayofyear"),
    (@chart.VegaTimeUnit::UtcDate, "utcdate"),
    (@chart.VegaTimeUnit::UtcHours, "utchours"),
    (@chart.VegaTimeUnit::UtcMinutes, "utcminutes"),
    (@chart.VegaTimeUnit::UtcSeconds, "utcseconds"),
    (@chart.VegaTimeUnit::UtcMilliseconds, "utcmilliseconds"),
    (@chart.VegaTimeUnit::Yearquarter, "yearquarter"),
    (@chart.VegaTimeUnit::Yearquartermonth, "yearquartermonth"),
    (@chart.VegaTimeUnit::Yearmonth, "yearmonth"),
    (@chart.VegaTimeUnit::Yearmonthdate, "yearmonthdate"),
    (@chart.VegaTimeUnit::Yearmonthdatehours, "yearmonthdatehours"),
    (
      @chart.VegaTimeUnit::Yearmonthdatehoursminutes,
      "yearmonthdatehoursminutes",
    ),
    (
      @chart.VegaTimeUnit::Yearmonthdatehoursminutesseconds,
      "yearmonthdatehoursminutesseconds",
    ),
    (@chart.VegaTimeUnit::Yearweek, "yearweek"),
    (@chart.VegaTimeUnit::Yearweekday, "yearweekday"),
    (@chart.VegaTimeUnit::Yearweekdayhours, "yearweekdayhours"),
    (@chart.VegaTimeUnit::Yearweekdayhoursminutes, "yearweekdayhoursminutes"),
    (
      @chart.VegaTimeUnit::Yearweekdayhoursminutesseconds,
      "yearweekdayhoursminutesseconds",
    ),
    (@chart.VegaTimeUnit::Yeardayofyear, "yeardayofyear"),
    (@chart.VegaTimeUnit::Quartermonth, "quartermonth"),
    (@chart.VegaTimeUnit::Monthdate, "monthdate"),
    (@chart.VegaTimeUnit::Monthdatehours, "monthdatehours"),
    (@chart.VegaTimeUnit::Monthdatehoursminutes, "monthdatehoursminutes"),
    (
      @chart.VegaTimeUnit::Monthdatehoursminutesseconds,
      "monthdatehoursminutesseconds",
    ),
    (@chart.VegaTimeUnit::Weekday, "weekday"),
    (@chart.VegaTimeUnit::Weekdayhours, "weekdayhours"),
    (@chart.VegaTimeUnit::Weekdayhoursminutes, "weekdayhoursminutes"),
    (
      @chart.VegaTimeUnit::Weekdayhoursminutesseconds,
      "weekdayhoursminutesseconds",
    ),
    (@chart.VegaTimeUnit::Dayhours, "dayhours"),
    (@chart.VegaTimeUnit::Dayhoursminutes, "dayhoursminutes"),
    (@chart.VegaTimeUnit::Dayhoursminutesseconds, "dayhoursminutesseconds"),
    (@chart.VegaTimeUnit::Hoursminutes, "hoursminutes"),
    (@chart.VegaTimeUnit::Hoursminutesseconds, "hoursminutesseconds"),
    (@chart.VegaTimeUnit::Minutesseconds, "minutesseconds"),
    (@chart.VegaTimeUnit::Secondsmilliseconds, "secondsmilliseconds"),
    (@chart.VegaTimeUnit::UtcYearquarter, "utcyearquarter"),
    (@chart.VegaTimeUnit::UtcYearquartermonth, "utcyearquartermonth"),
    (@chart.VegaTimeUnit::UtcYearmonth, "utcyearmonth"),
    (@chart.VegaTimeUnit::UtcYearmonthdate, "utcyearmonthdate"),
    (@chart.VegaTimeUnit::UtcYearmonthdatehours, "utcyearmonthdatehours"),
    (
      @chart.VegaTimeUnit::UtcYearmonthdatehoursminutes,
      "utcyearmonthdatehoursminutes",
    ),
    (
      @chart.VegaTimeUnit::UtcYearmonthdatehoursminutesseconds,
      "utcyearmonthdatehoursminutesseconds",
    ),
    (@chart.VegaTimeUnit::UtcYearweek, "utcyearweek"),
    (@chart.VegaTimeUnit::UtcYearweekday, "utcyearweekday"),
    (@chart.VegaTimeUnit::UtcYearweekdayhours, "utcyearweekdayhours"),
    (
      @chart.VegaTimeUnit::UtcYearweekdayhoursminutes,
      "utcyearweekdayhoursminutes",
    ),
    (
      @chart.VegaTimeUnit::UtcYearweekdayhoursminutesseconds,
      "utcyearweekdayhoursminutesseconds",
    ),
    (@chart.VegaTimeUnit::UtcYeardayofyear, "utcyeardayofyear"),
    (@chart.VegaTimeUnit::UtcQuartermonth, "utcquartermonth"),
    (@chart.VegaTimeUnit::UtcMonthdate, "utcmonthdate"),
    (@chart.VegaTimeUnit::UtcMonthdatehours, "utcmonthdatehours"),
    (@chart.VegaTimeUnit::UtcMonthdatehoursminutes, "utcmonthdatehoursminutes"),
    (
      @chart.VegaTimeUnit::UtcMonthdatehoursminutesseconds,
      "utcmonthdatehoursminutesseconds",
    ),
    (@chart.VegaTimeUnit::UtcWeekday, "utcweekday"),
    (@chart.VegaTimeUnit::UtcWeekdayhours, "utcweekdayhours"),
    (@chart.VegaTimeUnit::UtcWeekdayhoursminutes, "utcweekdayhoursminutes"),
    (
      @chart.VegaTimeUnit::UtcWeekdayhoursminutesseconds,
      "utcweekdayhoursminutesseconds",
    ),
    (@chart.VegaTimeUnit::UtcDayhours, "utcdayhours"),
    (@chart.VegaTimeUnit::UtcDayhoursminutes, "utcdayhoursminutes"),
    (
      @chart.VegaTimeUnit::UtcDayhoursminutesseconds,
      "utcdayhoursminutesseconds",
    ),
    (@chart.VegaTimeUnit::UtcHoursminutes, "utchoursminutes"),
    (@chart.VegaTimeUnit::UtcHoursminutesseconds, "utchoursminutesseconds"),
    (@chart.VegaTimeUnit::UtcMinutesseconds, "utcminutesseconds"),
    (@chart.VegaTimeUnit::UtcSecondsmilliseconds, "utcsecondsmilliseconds"),
  ]
  for case in cases {
    let (unit, expected) = case
    let spec = @chart.format_vega_lite(
      df,
      @chart.Chart::of(
        @chart.ChartSpec::line(
          @chart.field("ts", time_unit=unit),
          @chart.field("val"),
        ),
      ),
    )
    assert_eq(channel_key(spec, "x", "timeUnit"), expected)
  }
}

///|
test "a count channel emits aggregate count with no field" {
  inspect(
    @chart.format_vega_lite(
      channel_df(),
      @chart.Chart::of(
        @chart.ChartSpec::bar(@chart.field("cat"), @chart.VegaChannel::count()),
      ),
    ),
    content=(
      #|{"$schema":"https://vega.github.io/schema/vega-lite/v6.json","mark":"bar","encoding":{"x":{"field":"cat","type":"nominal"},"y":{"aggregate":"count","type":"quantitative"}},"data":{"values":[{"cat":"x","val":1,"ts":"2024-01-01T00:00:00.000000"},{"cat":"y","val":2,"ts":"2024-01-01T02:24:00.000000"}]}}
    ),
  )
}

///|
test "a count channel skips column resolution entirely" {
  // `field("nox", aggregate=Count)` names a column the frame does not
  // have, and that is fine — the count aggregate ignores the field, so
  // no `ColumnNotFound` is raised and no `field` key is emitted. This is
  // the histogram shape: a binned x with a row-count y.
  let spec = @chart.format_vega_lite(
    channel_df(),
    @chart.Chart::of(
      @chart.ChartSpec::bar(
        @chart.field("val", bin=@chart.VegaBin::On),
        @chart.field("nox", aggregate=Count),
      ),
    ),
  )
  assert_eq(y_key(spec, "aggregate"), "count")
  assert_eq(y_key(spec, "field"), "<missing>")
  assert_eq(y_key(spec, "type"), "quantitative")
  assert_eq(channel_key(spec, "x", "bin"), "true")
}

///|
test "each VegaBin form emits its own shape" {
  let df = channel_df()
  // `On` is the bare boolean; `Params` the object with every set field.
  let on = @chart.format_vega_lite(
    df,
    @chart.Chart::of(
      @chart.ChartSpec::bar(
        @chart.field("val", bin=@chart.VegaBin::On),
        @chart.VegaChannel::count(),
      ),
    ),
  )
  assert_eq(channel_key(on, "x", "bin"), "true")
  let params = @chart.format_vega_lite(
    df,
    @chart.Chart::of(
      @chart.ChartSpec::bar(
        @chart.field(
          "val",
          bin=@chart.VegaBin::Params(
            @chart.VegaBinParams::VegaBinParams(
              maxbins=20,
              anchor=0.0,
              base=10,
              nice=true,
              step=5.0,
              minstep=1.0,
              binned=false,
              extent=(0.0, 100.0),
              divide=[5.0, 2.0],
              steps=[1.0, 2.0, 5.0],
            ),
          ),
        ),
        @chart.VegaChannel::count(),
      ),
    ),
  )
  let parsed = @json.parse(params) catch { _ => Json::null() }
  let bin = match parsed {
    Object(obj) =>
      match obj.get("encoding") {
        Some(Object(enc)) =>
          match enc.get("x") {
            Some(Object(x)) =>
              match x.get("bin") {
                Some(b) => b
                _ => Json::null()
              }
            _ => Json::null()
          }
        _ => Json::null()
      }
    _ => Json::null()
  }
  // The bin object emits in the params' fixed key order, so its
  // stringified form is a stable pin.
  // The bin object emits in the params' fixed key order, so its
  // stringified form is a stable pin.
  if bin is Object(_) {
    assert_eq(
      bin.stringify(),
      "{\"maxbins\":20,\"anchor\":0,\"base\":10,\"nice\":true,\"step\":5,\"minstep\":1,\"binned\":false,\"extent\":[0,100],\"divide\":[5,2],\"steps\":[1,2,5]}",
    )
  } else {
    fail("bin key missing from the emitted channel")
  }
  // `Binned` is the marker string: the data is already binned.
  let binned = @chart.format_vega_lite(
    df,
    @chart.Chart::of(
      @chart.ChartSpec::bar(
        @chart.field("val", bin=@chart.VegaBin::Binned),
        @chart.field("val"),
      ),
    ),
  )
  assert_eq(channel_key(binned, "x", "bin"), "binned")
}

///|
test "each VegaChannelSort form emits its own shape" {
  let df = channel_df()
  let bare = @chart.format_vega_lite(
    df,
    @chart.Chart::of(
      @chart.ChartSpec::bar(
        @chart.field("cat", sort=@chart.VegaChannelSort::Ascending),
        @chart.field("val", sort=@chart.VegaChannelSort::Descending),
      ),
    ),
  )
  assert_eq(channel_key(bare, "x", "sort"), "ascending")
  assert_eq(y_key(bare, "sort"), "descending")
  let by_channel = @chart.format_vega_lite(
    df,
    @chart.Chart::of(
      @chart.ChartSpec::bar(
        @chart.field(
          "cat",
          sort=ByChannel(@chart.VegaSortChannel::Size, Some(true)),
        ),
        @chart.field("val"),
      ),
    ),
  )
  assert_eq(channel_key(by_channel, "x", "sort"), "-size")
  let plain_channel = @chart.format_vega_lite(
    df,
    @chart.Chart::of(
      @chart.ChartSpec::bar(
        @chart.field(
          "cat",
          sort=@chart.VegaChannelSort::ByChannel(
            @chart.VegaSortChannel::X,
            None,
          ),
        ),
        @chart.field("val"),
      ),
    ),
  )
  assert_eq(channel_key(plain_channel, "x", "sort"), "x")
  let by_field = @chart.format_vega_lite(
    df,
    @chart.Chart::of(
      @chart.ChartSpec::bar(
        @chart.field(
          "cat",
          sort=@chart.VegaChannelSort::ByField(
            "val",
            Some(@chart.VegaSort::Descending),
          ),
        ),
        @chart.field("val"),
      ),
    ),
  )
  let by_field_sort = @json.parse(by_field) catch { _ => Json::null() }
  let by_field_value = match by_field_sort {
    Object(obj) =>
      match obj.get("encoding") {
        Some(Object(enc)) =>
          match enc.get("x") {
            Some(Object(x)) =>
              match x.get("sort") {
                Some(v) => v
                _ => Json::null()
              }
            _ => Json::null()
          }
        _ => Json::null()
      }
    _ => Json::null()
  }
  assert_eq(
    by_field_value.stringify(),
    "{\"field\":\"val\",\"order\":\"descending\"}",
  )
  let off = @chart.format_vega_lite(
    df,
    @chart.Chart::of(
      @chart.ChartSpec::bar(
        @chart.field("cat", sort=@chart.VegaChannelSort::Off),
        @chart.field("val"),
      ),
    ),
  )
  // `null` reads back as the JSON null, which the key reader spells
  // "<missing>" — present but not a string.
  let parsed = @json.parse(off) catch { _ => Json::null() }
  let sort = match parsed {
    Object(obj) =>
      match obj.get("encoding") {
        Some(Object(enc)) =>
          match enc.get("x") {
            Some(Object(x)) =>
              match x.get("sort") {
                Some(s) => s
                _ => Json::null()
              }
            _ => Json::null()
          }
        _ => Json::null()
      }
    _ => Json::null()
  }
  assert_eq(sort.stringify(), "null")
}

///|
test "each VegaSortChannel variant emits the schema's channel name" {
  let df = channel_df()
  let cases = [
    (@chart.VegaSortChannel::X, "x"),
    (@chart.VegaSortChannel::Y, "y"),
    (@chart.VegaSortChannel::Color, "color"),
    (@chart.VegaSortChannel::Fill, "fill"),
    (@chart.VegaSortChannel::Stroke, "stroke"),
    (@chart.VegaSortChannel::StrokeWidth, "strokeWidth"),
    (@chart.VegaSortChannel::Size, "size"),
    (@chart.VegaSortChannel::Shape, "shape"),
    (@chart.VegaSortChannel::FillOpacity, "fillOpacity"),
    (@chart.VegaSortChannel::StrokeOpacity, "strokeOpacity"),
    (@chart.VegaSortChannel::Opacity, "opacity"),
    (@chart.VegaSortChannel::Text, "text"),
  ]
  for case in cases {
    let (channel, expected) = case
    let spec = @chart.format_vega_lite(
      df,
      @chart.Chart::of(
        @chart.ChartSpec::bar(
          @chart.field(
            "cat",
            sort=@chart.VegaChannelSort::ByChannel(channel, None),
          ),
          @chart.field("val"),
        ),
      ),
    )
    assert_eq(channel_key(spec, "x", "sort"), expected)
  }
}

///|
test "a Values sort emits the caller's list, copied" {
  let order = [Json::string("b"), Json::string("a")]
  let spec = @chart.ChartSpec::bar(
    @chart.field("cat", sort=@chart.VegaChannelSort::values(order)),
    @chart.field("val"),
  )
  // Mutating the caller's array after the build cannot move the spec —
  // the builder copied it.
  order.set(0, Json::string("zzz"))
  let emitted = @chart.format_vega_lite(channel_df(), @chart.Chart::of(spec))
  let parsed = @json.parse(emitted) catch { _ => Json::null() }
  let sort = match parsed {
    Object(obj) =>
      match obj.get("encoding") {
        Some(Object(enc)) =>
          match enc.get("x") {
            Some(Object(x)) =>
              match x.get("sort") {
                Some(s) => s
                _ => Json::null()
              }
            _ => Json::null()
          }
        _ => Json::null()
      }
    _ => Json::null()
  }
  assert_eq(sort.stringify(), "[\"b\",\"a\"]")
}

///|
test "VegaBinParams copies divide and steps at construction and on read" {
  let divide = [5.0, 2.0]
  let steps = [1.0, 5.0]
  let params = @chart.VegaBinParams::VegaBinParams(divide~, steps~)
  divide.set(0, 99.0)
  steps.set(0, 99.0)
  // The params kept their own copies of both arrays...
  assert_eq(params.divide(), Some([5.0, 2.0]))
  assert_eq(params.steps(), Some([1.0, 5.0]))
  // ...and each read hands back a fresh copy.
  let first = params.divide()
  match first {
    Some(arr) => {
      arr.set(0, 99.0)
      assert_eq(params.divide(), Some([5.0, 2.0]))
    }
    None => fail("divide accessor returned None")
  }
}

///|
test "constant and datum channels emit value and datum definitions" {
  let df = channel_df()
  let spec = @chart.format_vega_lite(
    df,
    @chart.Chart::of(
      @chart.ChartSpec::of(
        Point,
        x=@chart.field("val"),
        y=@chart.field("val"),
        color=@chart.constant(Json::string("steelblue")),
        size=@chart.datum(Json::number(60.0)),
      ),
    ),
  )
  assert_eq(channel_key(spec, "color", "value"), "steelblue")
  // A value definition carries no `type` — the key reader's
  // "<missing>" is the assertion.
  assert_eq(channel_key(spec, "color", "type"), "<missing>")
  let size_channel = @json.parse(spec) catch { _ => Json::null() }
  let size_datum = match size_channel {
    Object(obj) =>
      match obj.get("encoding") {
        Some(Object(enc)) =>
          match enc.get("size") {
            Some(Object(c)) =>
              match c.get("datum") {
                Some(v) => v
                _ => Json::null()
              }
            _ => Json::null()
          }
        _ => Json::null()
      }
    _ => Json::null()
  }
  assert_eq(size_datum.stringify(), "60")
}

///|
test "stack overrides emit the schema's stack strings and null" {
  let df = channel_df()
  let cases = [
    (@chart.VegaStack::Zero, "zero"),
    (@chart.VegaStack::Center, "center"),
    (@chart.VegaStack::Normalize, "normalize"),
  ]
  for case in cases {
    let (stack, expected) = case
    let spec = @chart.format_vega_lite(
      df,
      @chart.Chart::of(
        @chart.ChartSpec::bar(@chart.field("cat"), @chart.field("val", stack~)),
      ),
    )
    assert_eq(y_key(spec, "stack"), expected)
  }
  let off = @chart.format_vega_lite(
    df,
    @chart.Chart::of(
      @chart.ChartSpec::bar(
        @chart.field("cat"),
        @chart.field("val", stack=@chart.VegaStack::Off),
      ),
    ),
  )
  let parsed = @json.parse(off) catch { _ => Json::null() }
  let stack = match parsed {
    Object(obj) =>
      match obj.get("encoding") {
        Some(Object(enc)) =>
          match enc.get("y") {
            Some(Object(y)) =>
              match y.get("stack") {
                Some(s) => s
                _ => Json::null()
              }
            _ => Json::null()
          }
        _ => Json::null()
      }
    _ => Json::null()
  }
  assert_eq(stack.stringify(), "null")
}

///|
test "each VegaAutoSize variant emits the schema's autosize string" {
  let df = channel_df()
  let cases = [
    (@chart.VegaAutoSize::Pad, "pad"),
    (@chart.VegaAutoSize::Fit, "fit"),
    (@chart.VegaAutoSize::FitX, "fit-x"),
    (@chart.VegaAutoSize::FitY, "fit-y"),
    (@chart.VegaAutoSize::None, "none"),
  ]
  for case in cases {
    let (autosize, expected) = case
    let spec = @chart.format_vega_lite(
      df,
      @chart.Chart::of(
        @chart.ChartSpec::of(
          Bar,
          x=@chart.field("cat"),
          y=@chart.field("val"),
          autosize~,
        ),
      ),
    )
    let got = match @json.parse(spec) {
      Object(obj) =>
        match obj.get("autosize") {
          Some(String(a)) => a
          _ => "<missing>"
        }
      _ => "<unparsable>"
    }
    assert_eq(got, expected)
  }
}

///|
test "a channel title rides any field definition, format the string family" {
  // `format` is legal only on the string-bearing channels (text, tooltip,
  // href, url) — the schema carries none on a position definition, so a
  // format set on y is dropped rather than emitted into an invalid spec.
  let spec = @chart.format_vega_lite(
    channel_df(),
    @chart.Chart::of(
      @chart.ChartSpec::of(
        @chart.ChartKind::Bar,
        x=@chart.field("cat"),
        y=@chart.field("val", title="Revenue €", format=".2f"),
        tooltip=@chart.field("val", format=".2f"),
      ),
    ),
  )
  assert_eq(y_key(spec, "title"), "Revenue €")
  assert_eq(y_key(spec, "format"), "<missing>")
  assert_eq(channel_key(spec, "tooltip", "format"), ".2f")
}

///|
test "padding's two forms and a band position complete their arms" {
  let df = channel_df()
  // `Px` padding (one number, all sides) and the per-side form with all
  // four sides named — the chrome test leaves the right / bottom arms
  // and the plain-number form unexercised.
  let px = @chart.format_vega_lite(
    df,
    @chart.Chart::of(
      @chart.ChartSpec::of(
        @chart.ChartKind::Bar,
        x=@chart.field("cat"),
        y=@chart.field("val"),
        padding=@chart.VegaPadding::Px(8),
      ),
    ),
  )
  let px_padding = match @json.parse(px) {
    Object(obj) =>
      match obj.get("padding") {
        Some(Number(n, ..)) => n.to_string()
        _ => "<missing>"
      }
    _ => "<unparsable>"
  }
  assert_eq(px_padding, "8")
  let full_sides = @chart.format_vega_lite(
    df,
    @chart.Chart::of(
      @chart.ChartSpec::of(
        @chart.ChartKind::Bar,
        x=@chart.field("cat"),
        y=@chart.field("val"),
        padding=@chart.VegaPadding::Sides(
          @chart.VegaSides::VegaSides(top=1, right=2, bottom=3, left=4),
        ),
      ),
    ),
  )
  let sides = match @json.parse(full_sides) {
    Object(obj) =>
      match obj.get("padding") {
        Some(Object(p)) => Json::object(p).stringify()
        _ => "<missing>"
      }
    _ => "<unparsable>"
  }
  assert_eq(sides, "{\"top\":1,\"right\":2,\"bottom\":3,\"left\":4}")
  // A by-field sort with the ascending order spelled, and a band position.
  let spec = @chart.format_vega_lite(
    df,
    @chart.Chart::of(
      @chart.ChartSpec::bar(
        @chart.field(
          "cat",
          sort=@chart.VegaChannelSort::ByField("val", Some(Ascending)),
          band_position=0.5,
        ),
        @chart.field("val"),
      ),
    ),
  )
  let ascending_sort = @json.parse(spec) catch { _ => Json::null() }
  let ascending_value = match ascending_sort {
    Object(obj) =>
      match obj.get("encoding") {
        Some(Object(enc)) =>
          match enc.get("x") {
            Some(Object(x)) =>
              match x.get("sort") {
                Some(v) => v
                _ => Json::null()
              }
            _ => Json::null()
          }
        _ => Json::null()
      }
    _ => Json::null()
  }
  assert_eq(
    ascending_value.stringify(),
    "{\"field\":\"val\",\"order\":\"ascending\"}",
  )
  assert_eq(channel_key(spec, "x", "bandPosition"), "0.5")
}

///|
test "a secondary channel drops the modifiers its host disallows" {
  // SecondaryFieldDef carries no condition (nor sort / format / stack /
  // type): a builder that sets one on the `2` / error forms is dropped
  // at emission rather than shipped into a spec the schema would
  // reject.
  let spec = @chart.format_vega_lite(
    channel_df(),
    @chart.Chart::of(
      @chart.ChartSpec::of(
        @chart.ChartKind::Rule,
        x=@chart.field("cat"),
        y=@chart.field("val"),
        x2=@chart.field(
          "val",
          sort=@chart.VegaChannelSort::Descending,
          condition=@chart.VegaCondition::When(
            @chart.VegaPredicate::Expr("datum.val > 1"),
            Json::number(2),
          ),
        ),
      ),
    ),
  )
  let parsed = @json.parse(spec) catch { _ => Json::null() }
  let x2 = match parsed {
    Object(obj) =>
      match obj.get("encoding") {
        Some(Object(enc)) =>
          match enc.get("x2") {
            Some(v) => v
            _ => Json::null()
          }
        _ => Json::null()
      }
    _ => Json::null()
  }
  assert_eq(x2.stringify(), "{\"field\":\"val\"}")
}

///|
test "a position channel constant must be a number or width / height" {
  // The schema's PositionValueDef allows a number, or the plot's own
  // "width" / "height" by name — anything else is refused loudly.
  let df = channel_df()
  let number = @chart.format_vega_lite(
    df,
    @chart.Chart::of(
      @chart.ChartSpec::bar(
        @chart.field("cat"),
        @chart.constant(Json::number(2)),
      ),
    ),
  )
  assert_eq(channel_key(number, "y", "value"), "2")
  let named = @chart.format_vega_lite(
    df,
    @chart.Chart::of(
      @chart.ChartSpec::of(
        @chart.ChartKind::Bar,
        x=@chart.field("cat"),
        y=@chart.constant(Json::string("height")),
        y2=@chart.constant(Json::number(0)),
      ),
    ),
  )
  assert_eq(channel_key(named, "y", "value"), "height")
  assert_eq(channel_key(named, "y2", "value"), "0")
  let refused = Ok(
    @chart.format_vega_lite(
      df,
      @chart.Chart::of(
        @chart.ChartSpec::bar(
          @chart.field("cat"),
          @chart.constant(Json::string("steelblue")),
        ),
      ),
    ),
  ) catch {
    e => Err(e)
  }
  assert_true(refused is Err(@types.DataError::InvalidOperation(_)))
  // And so does a non-string, non-number JSON value.
  let refused_too = Ok(
    @chart.format_vega_lite(
      df,
      @chart.Chart::of(
        @chart.ChartSpec::bar(
          @chart.constant(Json::boolean(true)),
          @chart.field("val"),
        ),
      ),
    ),
  ) catch {
    e => Err(e)
  }
  assert_true(refused_too is Err(@types.DataError::InvalidOperation(_)))
}

///|
/// One slot of one encoding channel, stringified whole — the reader the
/// repeat-reference test needs, since its `field` value is an object
/// rather than a string.
fn encoding_slot(spec : String, channel : String, key : String) -> String {
  let parsed = @json.parse(spec) catch { _ => return "<missing>" }
  match parsed {
    Object(obj) =>
      match obj.get("encoding") {
        Some(Object(enc)) =>
          match enc.get(channel) {
            Some(Object(c)) =>
              match c.get(key) {
                Some(v) => v.stringify()
                None => "<missing>"
              }
            _ => "<missing>"
          }
        _ => "<missing>"
      }
    _ => "<missing>"
  }
}

///|
test "a repeat-reference channel emits the placeholder in the field slot" {
  // The schema's Field union is a name or a RepeatRef, and the repeat
  // placeholder rides the field slot as an object — each panel of a
  // Repeat composition resolves it to the field that panel repeats over.
  let column_ref = @chart.format_vega_lite(
    channel_df(),
    @chart.Chart::of(
      @chart.ChartSpec::line(
        @chart.field("cat"),
        @chart.VegaChannel::repeat(
          repeat_ref=@chart.VegaRepeatRef::Column,
          aggregate=Mean,
        ),
      ),
    ),
  )
  assert_eq(encoding_slot(column_ref, "y", "field"), "{\"repeat\":\"column\"}")
  assert_eq(channel_key(column_ref, "y", "aggregate"), "mean")
  // No column is read (the column varies per panel), so the dtype rule
  // types it quantitative — and a type_override replaces that.
  assert_eq(channel_key(column_ref, "y", "type"), "quantitative")
  let row_ref = @chart.format_vega_lite(
    channel_df(),
    @chart.Chart::of(
      @chart.ChartSpec::line(
        @chart.VegaChannel::repeat(repeat_ref=@chart.VegaRepeatRef::Row),
        @chart.field("val"),
        title="Per row",
      ),
    ),
  )
  assert_eq(encoding_slot(row_ref, "x", "field"), "{\"repeat\":\"row\"}")
  let overridden = @chart.format_vega_lite(
    channel_df(),
    @chart.Chart::of(
      @chart.ChartSpec::line(
        @chart.field("cat"),
        @chart.VegaChannel::repeat(
          repeat_ref=@chart.VegaRepeatRef::Column,
          type_override=@chart.VegaType::Temporal,
        ),
      ),
    ),
  )
  assert_eq(channel_key(overridden, "y", "type"), "temporal")
}

///|
test "an offset channel constant must be a number alone" {
  // The schema's OffsetDef value arm is the number-only
  // ValueDef<number> — without the position channels' "width" /
  // "height" exception, so even those strings are refused.
  let df = channel_df()
  let number = @chart.format_vega_lite(
    df,
    @chart.Chart::of(
      @chart.ChartSpec::of(
        @chart.ChartKind::Point,
        x=@chart.field("cat"),
        y=@chart.field("val"),
        x_offset=@chart.constant(Json::number(12)),
      ),
    ),
  )
  assert_eq(channel_key(number, "xOffset", "value"), "12")
  let refused = Ok(
    @chart.format_vega_lite(
      df,
      @chart.Chart::of(
        @chart.ChartSpec::of(
          @chart.ChartKind::Point,
          x=@chart.field("cat"),
          y=@chart.field("val"),
          y_offset=@chart.constant(Json::string("width")),
        ),
      ),
    ),
  ) catch {
    e => Err(e)
  }
  assert_true(refused is Err(@types.DataError::InvalidOperation(_)))
  let refused_too = Ok(
    @chart.format_vega_lite(
      df,
      @chart.Chart::of(
        @chart.ChartSpec::of(
          @chart.ChartKind::Point,
          x=@chart.field("cat"),
          y=@chart.field("val"),
          y_offset=@chart.constant(Json::boolean(true)),
        ),
      ),
    ),
  ) catch {
    e => Err(e)
  }
  assert_true(refused_too is Err(@types.DataError::InvalidOperation(_)))
}

///|
test "channel modifiers follow the schema's per-channel field definition" {
  let df = channel_df()
  // A condition is legal on mark-property and string channels only; a
  // position channel's field definition has no condition property.
  let positional = @chart.format_vega_lite(
    df,
    @chart.Chart::of(
      @chart.ChartSpec::of(
        @chart.ChartKind::Bar,
        x=@chart.field(
          "cat",
          condition=@chart.VegaCondition::When(
            @chart.VegaPredicate::Expr("datum.cat"),
            Json::string("red"),
          ),
        ),
        y=@chart.field("val"),
      ),
    ),
  )
  assert_true(!positional.contains("\"condition\""))
  // `format` is legal on the string family, `description` included.
  let formatted = @chart.format_vega_lite(
    df,
    @chart.Chart::of(
      @chart.ChartSpec::of(
        @chart.ChartKind::Bar,
        x=@chart.field("cat"),
        y=@chart.field("val"),
        description_channel=@chart.field("cat", format=".2f"),
      ),
    ),
  )
  assert_true(formatted.contains("\"format\":\".2f\""))
  // `scale` is legal on the time channel.
  let scaled = @chart.format_vega_lite(
    df,
    @chart.Chart::of(
      @chart.ChartSpec::of(
        @chart.ChartKind::Bar,
        x=@chart.field("cat"),
        y=@chart.field("val"),
        time=@chart.field(
          "ts",
          type_override=@chart.VegaType::Temporal,
          scale=@chart.VegaScaleRef::Off,
        ),
      ),
    ),
  )
  assert_true(scaled.contains("\"scale\":null"))
  // `sort` is not legal on a string channel (text/tooltip/...).
  let text_sorted = @chart.format_vega_lite(
    df,
    @chart.Chart::of(
      @chart.ChartSpec::of(
        @chart.ChartKind::Text,
        x=@chart.field("cat"),
        y=@chart.field("val"),
        text=@chart.field("cat", sort=@chart.VegaChannelSort::Descending),
      ),
    ),
  )
  assert_true(!text_sorted.contains("\"sort\":\"descending\""))
}

///|
/// A bar spec carrying `ch` on the channel named `key` (the families the
/// channel-union tests below name); an unknown key lands on `detail`.
fn channel_named(key : String, ch : @chart.VegaChannel) -> @chart.ChartSpec {
  match key {
    "x" =>
      @chart.ChartSpec::of(@chart.ChartKind::Bar, x=ch, y=@chart.field("val"))
    "x2" =>
      @chart.ChartSpec::of(
        @chart.ChartKind::Bar,
        x=@chart.field("cat"),
        x2=ch,
        y=@chart.field("val"),
      )
    "x_error" =>
      @chart.ChartSpec::of(
        @chart.ChartKind::Point,
        x=@chart.field("cat"),
        y=@chart.field("val"),
        x_error=ch,
      )
    "order" =>
      @chart.ChartSpec::of(
        @chart.ChartKind::Bar,
        x=@chart.field("cat"),
        y=@chart.field("val"),
        order=ch,
      )
    "latitude2" =>
      @chart.ChartSpec::of(
        @chart.ChartKind::Point,
        x=@chart.field("cat"),
        y=@chart.field("val"),
        latitude2=ch,
      )
    "latitude" =>
      @chart.ChartSpec::of(
        @chart.ChartKind::Point,
        x=@chart.field("cat"),
        y=@chart.field("val"),
        latitude=ch,
      )
    "text" =>
      @chart.ChartSpec::of(
        @chart.ChartKind::Text,
        x=@chart.field("cat"),
        y=@chart.field("val"),
        text=ch,
      )
    "href" =>
      @chart.ChartSpec::of(
        @chart.ChartKind::Point,
        x=@chart.field("cat"),
        y=@chart.field("val"),
        href=ch,
      )
    "color" =>
      @chart.ChartSpec::of(
        @chart.ChartKind::Bar,
        x=@chart.field("cat"),
        y=@chart.field("val"),
        color=ch,
      )
    "stroke_dash" =>
      @chart.ChartSpec::of(
        @chart.ChartKind::Point,
        x=@chart.field("cat"),
        y=@chart.field("val"),
        stroke_dash=ch,
      )
    "shape" => @chart.ChartSpec::of(@chart.ChartKind::Geoshape, shape=ch)
    "size" =>
      @chart.ChartSpec::of(
        @chart.ChartKind::Point,
        x=@chart.field("cat"),
        y=@chart.field("val"),
        size=ch,
      )
    "time" =>
      @chart.ChartSpec::of(
        @chart.ChartKind::Bar,
        x=@chart.field("cat"),
        y=@chart.field("val"),
        time=ch,
      )
    _ =>
      @chart.ChartSpec::of(
        @chart.ChartKind::Bar,
        x=@chart.field("cat"),
        y=@chart.field("val"),
        detail=ch,
      )
  }
}

///|
/// `format_vega_lite` of `channel_named(key, ch)` over `df`.
fn format_channel(
  df : @frame.DataFrame,
  key : String,
  ch : @chart.VegaChannel,
) -> String raise @types.DataError {
  @chart.format_vega_lite(df, @chart.Chart::of(channel_named(key, ch)))
}

///|
test "a constant must fit its channel's schema value arm" {
  let df = channel_df()
  // One accepted shape per value-definition family.
  let accepted = [
    ("x_error", @chart.constant(Json::number(2))),
    ("order", @chart.constant(Json::number(1))),
    ("latitude2", @chart.constant(Json::number(3))),
    ("text", @chart.constant(Json::string("label"))),
    (
      "text",
      @chart.constant(Json::array([Json::string("a"), Json::string("b")])),
    ),
    ("href", @chart.constant(Json::string("https://example.com"))),
    ("color", @chart.constant(Json::string("#336699"))),
    ("color", @chart.constant(Json::null())),
    // A gradient object is the color family's third arm.
    (
      "color",
      @chart.constant(
        Json::object({
          "gradient": Json::string("linear"),
          "stops": Json::array([
            Json::object({
              "offset": Json::number(0),
              "color": Json::string("white"),
            }),
          ]),
        }),
      ),
    ),
    ("shape", @chart.constant(Json::string("circle"))),
    ("size", @chart.constant(Json::number(60))),
    (
      "stroke_dash",
      @chart.constant(Json::array([Json::number(4), Json::number(2)])),
    ),
  ]
  for entry in accepted {
    let (key, ch) = entry
    assert_true(format_channel(df, key, ch).contains("\"value\":"))
  }
  // The shapes each arm refuses: a number-only arm takes no string or
  // boolean, `text` takes no number and no non-string array, the gradient
  // arms take no number, `shape` no boolean, `strokeDash` no string and no
  // non-number array.
  let refused = [
    ("x_error", @chart.constant(Json::string("2"))),
    ("x_error", @chart.constant(Json::boolean(true))),
    ("order", @chart.constant(Json::string("ascending"))),
    ("latitude2", @chart.constant(Json::boolean(true))),
    ("text", @chart.constant(Json::number(7))),
    ("text", @chart.constant(Json::array([Json::number(1)]))),
    ("href", @chart.constant(Json::number(7))),
    ("color", @chart.constant(Json::number(7))),
    ("shape", @chart.constant(Json::boolean(true))),
    ("size", @chart.constant(Json::string("large"))),
    ("stroke_dash", @chart.constant(Json::string("dash"))),
    ("stroke_dash", @chart.constant(Json::array([Json::string("4")]))),
  ]
  for entry in refused {
    let (key, ch) = entry
    let result = Ok(format_channel(df, key, ch)) catch { e => Err(e) }
    assert_true(result is Err(@types.DataError::InvalidOperation(_)))
  }
}

///|
test "a type override outside the channel's type union refuses" {
  let df = channel_df()
  // `geojson` is a shape-channel field type alone; no other field
  // definition's StandardType lists it, and shape's TypeForShape lists
  // nothing quantitative / temporal.
  let refused = [
    ("x", @chart.field("val", type_override=@chart.VegaType::Geojson)),
    ("time", @chart.field("ts", type_override=@chart.VegaType::Geojson)),
    ("order", @chart.field("val", type_override=@chart.VegaType::Geojson)),
    ("text", @chart.field("cat", type_override=@chart.VegaType::Geojson)),
    ("detail", @chart.field("cat", type_override=@chart.VegaType::Geojson)),
    ("latitude", @chart.field("val", type_override=@chart.VegaType::Temporal)),
    ("latitude", @chart.field("cat", type_override=@chart.VegaType::Nominal)),
    ("shape", @chart.field("cat", type_override=@chart.VegaType::Quantitative)),
    ("shape", @chart.field("cat", type_override=@chart.VegaType::Temporal)),
  ]
  for entry in refused {
    let (key, ch) = entry
    let result = Ok(format_channel(df, key, ch)) catch { e => Err(e) }
    assert_true(result is Err(@types.DataError::InvalidOperation(_)))
  }
  // The latitude / longitude field definition is the "quantitative" const:
  // a string column still types quantitative, its bin arm drops any set
  // bin, and only a Quantitative override fits.
  let lat = format_channel(
    df,
    "latitude",
    @chart.field("cat", bin=@chart.VegaBin::Binned),
  )
  assert_true(lat.contains("\"type\":\"quantitative\""))
  assert_true(!lat.contains("\"bin\""))
  let lat_override = format_channel(
    df,
    "latitude",
    @chart.field("val", type_override=@chart.VegaType::Quantitative),
  )
  assert_true(lat_override.contains("\"type\":\"quantitative\""))
  // The arms the shape union does list survive.
  let geojson = format_channel(
    df,
    "shape",
    @chart.field("cat", type_override=@chart.VegaType::Geojson),
  )
  assert_true(geojson.contains("\"type\":\"geojson\""))
  let nominal = format_channel(
    df,
    "shape",
    @chart.field("cat", type_override=@chart.VegaType::Nominal),
  )
  assert_true(nominal.contains("\"type\":\"nominal\""))
  // And a non-shape channel keeps the overrides its StandardType lists.
  let temporal = format_channel(
    df,
    "x",
    @chart.field("val", type_override=@chart.VegaType::Temporal),
  )
  assert_true(temporal.contains("\"type\":\"temporal\""))
}

///|
test "bin and sort keep only the arms the channel's definition carries" {
  let df = channel_df()
  // `order`'s sort is the bare sort-order enum: a by-field sort is dropped, an
  // order survives.
  let by_field = format_channel(
    df,
    "order",
    @chart.field("val", sort=@chart.VegaChannelSort::ByField("grp", None)),
  )
  assert_true(!by_field.contains("\"sort\""))
  let descending = format_channel(
    df,
    "order",
    @chart.field("val", sort=@chart.VegaChannelSort::Descending),
  )
  assert_true(descending.contains("\"sort\":\"descending\""))
  // A secondary channel's bin arm is null alone.
  let secondary = format_channel(
    df,
    "x2",
    @chart.field("val", bin=@chart.VegaBin::Binned),
  )
  assert_true(!secondary.contains("\"bin\""))
  // The time channel carries boolean / params binning but no "binned".
  let time_binned = format_channel(
    df,
    "time",
    @chart.field("ts", bin=@chart.VegaBin::Binned),
  )
  assert_true(!time_binned.contains("\"bin\""))
  let time_on = format_channel(
    df,
    "time",
    @chart.field("ts", bin=@chart.VegaBin::On),
  )
  assert_true(time_on.contains("\"bin\":true"))
}

///|
test "a value or datum on a channel without that branch refuses" {
  let df = channel_df()
  for
    channel in [
      ("detail", @chart.constant(Json::number(1))),
      ("latitude", @chart.constant(Json::number(1))),
      ("order", @chart.datum(Json::number(1))),
      ("detail", @chart.datum(Json::number(1))),
      ("time", @chart.datum(Json::number(1))),
    ] {
    let (which, ch) = channel
    let spec = match which {
      "detail" =>
        @chart.ChartSpec::of(
          @chart.ChartKind::Bar,
          x=@chart.field("cat"),
          y=@chart.field("val"),
          detail=ch,
        )
      "latitude" =>
        @chart.ChartSpec::of(
          @chart.ChartKind::Point,
          x=@chart.field("cat"),
          y=@chart.field("val"),
          latitude=ch,
        )
      "order" =>
        @chart.ChartSpec::of(
          @chart.ChartKind::Bar,
          x=@chart.field("cat"),
          y=@chart.field("val"),
          order=ch,
        )
      _ =>
        @chart.ChartSpec::of(
          @chart.ChartKind::Bar,
          x=@chart.field("cat"),
          y=@chart.field("val"),
          time=ch,
        )
    }
    let result = Ok(@chart.format_vega_lite(df, @chart.Chart::of(spec))) catch {
      e => Err(e)
    }
    assert_true(result is Err(@types.DataError::InvalidOperation(_)))
  }
}

///|
test "a non-finite number anywhere in the spec refuses" {
  let df = channel_df()
  let spec = @chart.ChartSpec::of(
    @chart.ChartKind::Bar,
    x=@chart.field("cat"),
    y=@chart.field("val"),
    color=@chart.field(
      "cat",
      condition=@chart.VegaCondition::When(
        @chart.VegaPredicate::Range("cat", (0.0, @double.infinity), None),
        Json::string("red"),
      ),
    ),
  )
  let result = Ok(@chart.format_vega_lite(df, @chart.Chart::of(spec))) catch {
    e => Err(e)
  }
  assert_true(result is Err(@types.DataError::InvalidOperation(_)))
}

///|
test "text accepts a datum while tooltip does not" {
  let df = channel_df()
  let text_datum = @chart.format_vega_lite(
    df,
    @chart.Chart::of(
      @chart.ChartSpec::of(
        @chart.ChartKind::Text,
        x=@chart.field("cat"),
        y=@chart.field("val"),
        text=@chart.datum(Json::string("hi")),
      ),
    ),
  )
  assert_true(text_datum.contains("\"datum\":\"hi\""))
  let tooltip_datum = Ok(
    @chart.format_vega_lite(
      df,
      @chart.Chart::of(
        @chart.ChartSpec::of(
          @chart.ChartKind::Bar,
          x=@chart.field("cat"),
          y=@chart.field("val"),
          tooltip=@chart.datum(Json::number(1)),
        ),
      ),
    ),
  ) catch {
    e => Err(e)
  }
  assert_true(tooltip_datum is Err(@types.DataError::InvalidOperation(_)))
}
