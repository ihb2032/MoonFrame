// The emitter half of the export: the functions that turn a `ChartSpec`
// into Vega-Lite JSON. Every key spelled here is a key the vendored
// `.github/fixtures/vega_lite_v6_5_0.schema.json` knows, and the corpus
// guard walks the emitted specs against that schema — a misspelled key or
// an enum string the schema never listed fails the build, which is the
// machine-checked half of a hand-written mirror's fidelity.

///|
/// The dtype backing a channel's type inference: a field channel's column
/// dtype (`get_column` doubles as the existence check — one of the
/// reasons `format_vega_lite` raises, per its doc), `None` for a channel
/// with no column to read — a `Count` aggregate (it tallies rows per
/// group), a repeat reference (the column varies per panel), or a
/// constant / datum definition.
fn channel_dtype(
  df : @frame.DataFrame,
  channel : VegaChannel,
) -> @types.DataType? raise @types.DataError {
  match (channel.aggregate, channel.field) {
    (Some(Count), _) => None
    (_, Some(name)) => Some(df.get_column(name).dtype())
    (_, None) => None
  }
}

///|
/// Build one Vega-Lite encoding-channel object. A constant channel emits
/// only its `value` (the schema's value definition carries no `type`; the
/// `constant` builder sets nothing else), and the value must fit the
/// channel's own `ValueDef` arm — see `constant_fits_channel`: a position
/// channel (and the far geo corners) takes a number or `"width"` /
/// `"height"`, an offset channel a number alone, the four error channels
/// and `order` a number alone, `text` a string or an array of strings, the
/// other string-bearing channels a string / `null` / object, the color
/// family a string / `null` / object (a gradient), `shape` a string or
/// `null`, `strokeDash` an array of numbers, and the numeric mark
/// properties a number. Any other JSON shape raises `InvalidOperation`
/// rather than emitting a constant the schema would reject. A datum
/// channel emits its `datum`. A field channel
/// emits `{"field": <name>, "type": <vega-type>}` plus its declared
/// modifiers — `aggregate`, `bin`, `timeUnit`, `sort`, `stack`,
/// `bandPosition`, `title`, `format` — each present only when set *and*
/// admitted by the channel's own field definition: `order`'s sort is the
/// bare sort-order enum (ascending / descending) alone, a secondary channel
/// carries no bin at all, the `time` channel and a facet's field definition
/// carry no `"binned"` marker, a `latitude` / `longitude` channel carries
/// no bin and types its field `"quantitative"` by the schema's const, and
/// `geojson` is a `shape`-channel field type alone (the other field
/// definitions spell `StandardType`); a
/// modifier outside its channel's union is dropped at emission, as the
/// `field` builder's contract states. A repeat-reference channel emits the
/// schema's placeholder object in the
/// `field` slot (`{"field": {"repeat": "row"|"column"}}`) with the same
/// modifiers, and a channel carrying both a `field` and a `repeat_ref`
/// raises `InvalidOperation` (the slot holds one or the other); a
/// `Count` aggregate emits no `field` key (its aggregate tallies rows per
/// group) and its ignored `field` never reaches the spec, while `Argmax` /
/// `Argmin` require one (the schema's object form names it). The `type`
/// follows the dtype→type rule — a numeric column (`Int` / `Float` /
/// `Decimal`) is `"quantitative"`, a `Date` / `Timestamp` column is
/// `"temporal"` (its ISO cells sort chronologically, and a temporal axis
/// orders by time rather than by first appearance), a `Duration` column
/// is `"quantitative"` (its `data.values` cells leave as microsecond
/// counts — Vega's temporal has no ISO-duration parser), and every other
/// dtype is `"nominal"` — unless the channel carries an explicit
/// `type_override` the channel's field definition admits (a `shape`
/// channel's `TypeForShape` is nominal / ordinal / geojson; every other
/// field definition is `StandardType`, so `Geojson` there raises
/// `InvalidOperation`); a channel with no column to read (count, a repeat
/// reference, and anything the builders cannot build) is
/// `"quantitative"` — a row count is a quantity by definition.
fn encoding_channel(
  key : String,
  channel : VegaChannel,
  dtype : @types.DataType?,
) -> Json raise @types.DataError {
  let ch : Map[String, Json] = Map([])
  if channel.field is Some(_) && channel.repeat_ref is Some(_) {
    raise @types.DataError::InvalidOperation(
      "a channel cannot carry both a field and a repeat reference — the schema's field slot holds one or the other; build the channel with `field` or with `VegaChannel::repeat`, not both",
    )
  }
  if channel.value is Some(value) {
    if !allows_value_key(key) {
      raise @types.DataError::InvalidOperation(
        "channel \{key} has no value definition in the Vega-Lite schema; a constant cannot stand in for its field",
      )
    }
    // The value definition: the constant must fit the channel's own
    // `ValueDef` arm — the schema's union is per channel, so the check is
    // too. A shape outside it is refused loudly rather than silently
    // shipped.
    if !constant_fits_channel(key, value) {
      raise @types.DataError::InvalidOperation(
        "a constant on channel \{key} must be \{constant_arms(key)} (the schema's value definition for this channel allows nothing else)",
      )
    }
    // The constant itself, nothing else — the `constant` builder sets no
    // modifiers, and the schema's ValueDef carries no `type`.
    ch["value"] = value
    return Json::object(ch)
  }
  if channel.datum is Some(datum) {
    // The datum definition: a constant that passes through the channel's
    // scale rather than being shown verbatim. Only the channel unions
    // that carry a datum branch can hold one.
    if !allows_datum_key(key) {
      raise @types.DataError::InvalidOperation(
        "channel \{key} has no datum definition in the Vega-Lite schema; use a field or a value",
      )
    }
    ch["datum"] = datum
    return Json::object(ch)
  }
  if channel.field is Some(field) && !(channel.aggregate is Some(Count)) {
    ch["field"] = Json::string(escape_vega_field(field))
  }
  if channel.repeat_ref is Some(reference) &&
    !(channel.aggregate is Some(Count)) {
    // The repeat placeholder occupies the field slot as an object — the
    // schema's Field union is a name or a RepeatRef, and the panel's
    // runtime substitutes the repeated field for it.
    let ref_obj : Map[String, Json] = Map([])
    ref_obj["repeat"] = Json::string(repeat_ref_string(reference))
    ch["field"] = Json::object(ref_obj)
  }
  if channel.aggregate is Some(op) {
    // The channel `aggregate` union is not the bare string list: the arg
    // extrema and the exponential pair take object forms (the helper
    // raises for an arg extremum with no field to name).
    ch["aggregate"] = channel_aggregate_json(op, channel.field)
  }
  if channel.bin is Some(bin) && bin_fits_channel(key, bin) {
    ch["bin"] = bin_json(bin)
  }
  if channel.time_unit is Some(unit) {
    ch["timeUnit"] = Json::string(time_unit_string(unit))
  }
  if channel.sort is Some(sort) && sort_fits_channel(key, sort) {
    ch["sort"] = sort_json(sort)
  }
  if channel.stack is Some(stack) && allows_stack_key(key) {
    ch["stack"] = stack_json(stack)
  }
  if channel.band_position is Some(band) {
    ch["bandPosition"] = Json::number(band)
  }
  if channel.title is Some(title) {
    ch["title"] = Json::string(title)
  }
  if channel.format is Some(format) && allows_format_key(key) {
    ch["format"] = Json::string(format)
  }
  if channel.scale is Some(scale) && allows_scale_key(key) {
    ch["scale"] = vega_scale_ref_emit_json(scale)
  }
  if channel.axis is Some(axis) && allows_axis_key(key) {
    ch["axis"] = vega_axis_ref_emit_json(axis)
  }
  if channel.legend is Some(legend) && allows_legend_key(key) {
    ch["legend"] = vega_legend_ref_emit_json(legend)
  }
  // A set `value` already returned above (the value-definition arm), so a
  // channel reaching here carries none — the condition key is purely the
  // secondary-channel gate.
  if channel.condition is Some(condition) && allows_condition_key(key) {
    ch["condition"] = vega_condition_emit_json(condition)
  }
  if !is_secondary_key(key) {
    ch["type"] = Json::string(channel_type_string(key, channel, dtype))
  }
  Json::object(ch)
}

///|
/// The schema's `aggregate` value for a channel's field definition, which
/// is the `Aggregate` union rather than the bare-string `AggregateOp`:
/// `Argmax` / `Argmin` emit the object form naming the channel's own field
/// (`{"argmax": field}` — the schema's `ArgmaxDef` requires a field name,
/// so a channel without one raises `InvalidOperation`), `Exponential` /
/// `Exponentialb` emit their required scale parameter as
/// `{"exponential": n}` / `{"exponentialb": n}`, and every other operation
/// (the argument-free list and the `Count` that carries no field) stays a
/// bare string.
fn channel_aggregate_json(
  op : VegaAggregate,
  field : String?,
) -> Json raise @types.DataError {
  match exponential_def_json(op) {
    Some(json) => json
    None =>
      match op {
        Argmax | Argmin => {
          let name = match field {
            Some(name) => name
            None =>
              raise @types.DataError::InvalidOperation(
                "the \{aggregate_string(op)} aggregate names the field it ranks (the schema's object form requires a field name); give the channel a field",
              )
          }
          let obj : Map[String, Json] = Map([])
          obj[aggregate_string(op)] = Json::string(escape_vega_field(name))
          Json::object(obj)
        }
        _ => Json::string(aggregate_string(op))
      }
  }
}

///|
/// Whether a constant on `key` fits the channel's own schema `ValueDef`
/// arm. The arms are the schema's per-channel unions: the primary
/// positions and the far geo corners take a number or `"width"` /
/// `"height"` (`PositionValueDef`), offsets a number alone (`OffsetDef`),
/// the error channels and `order` a number alone (`ValueDef<number>` /
/// `OrderValueDef`), `text` a string or an array of strings (`Text`), the
/// other string-bearing channels a string / `null` / object (`Gradient`
/// included), the color family a string / `null` / object, `shape` a
/// string or `null`, `strokeDash` an array of numbers, and the numeric
/// mark properties a number.
fn constant_fits_channel(key : String, value : Json) -> Bool {
  let is_number = value is Number(_, ..)
  if is_position_key(key) || key == "latitude2" || key == "longitude2" {
    match value {
      Number(_, ..) => true
      String(s) => s == "width" || s == "height"
      _ => false
    }
  } else if is_offset_key(key) ||
    key == "xError" ||
    key == "xError2" ||
    key == "yError" ||
    key == "yError2" ||
    key == "order" {
    is_number
  } else if key == "text" {
    match value {
      String(_) => true
      Array(items) => items.all(item => item is String(_))
      _ => false
    }
  } else if is_string_key(key) {
    // `tooltip` / `href` / `url` / `description`: a string, null, or the
    // schema's gradient object (their value definition reuses the mark
    // property arm), never a number or a bare boolean.
    match value {
      String(_) | Null | Object(_) => true
      _ => false
    }
  } else if key == "color" || key == "fill" || key == "stroke" {
    match value {
      String(_) | Null | Object(_) => true
      _ => false
    }
  } else if key == "shape" {
    match value {
      String(_) | Null => true
      _ => false
    }
  } else if key == "strokeDash" {
    match value {
      Array(items) => items.all(item => item is Number(_, ..))
      _ => false
    }
  } else {
    // `angle` / `size` / the opacities / the widths.
    is_number
  }
}

///|
/// The arms a constant on `key` may take, as the refusal message spells
/// them — the prose half of `constant_fits_channel`, category for
/// category.
fn constant_arms(key : String) -> String {
  if is_position_key(key) || key == "latitude2" || key == "longitude2" {
    "a number or the string \"width\" / \"height\""
  } else if is_offset_key(key) ||
    key == "xError" ||
    key == "xError2" ||
    key == "yError" ||
    key == "yError2" ||
    key == "order" {
    "a number"
  } else if key == "text" {
    "a string or an array of strings"
  } else if is_string_key(key) {
    "a string, null, or a gradient object"
  } else if key == "color" || key == "fill" || key == "stroke" {
    "a string, null, or a gradient object"
  } else if key == "shape" {
    "a string or null"
  } else if key == "strokeDash" {
    "an array of numbers"
  } else {
    "a number"
  }
}

///|
/// The secondary channels — the `2` / error forms that share their
/// primary's scale (`x2`, `y2`, `theta2`, `radius2`, the four error
/// channels, the far geo corners). The schema's field definition for one
/// (`SecondaryFieldDef`) carries no `type` (the primary's scale decides
/// it), no `sort`, no `format`, no `stack`, no `condition`, and a `bin`
/// that is `null` alone — a modifier of those names set on a secondary
/// channel is dropped here rather than emitted into a spec the schema
/// would reject.
fn is_secondary_key(key : String) -> Bool {
  key == "x2" ||
  key == "y2" ||
  key == "theta2" ||
  key == "radius2" ||
  key == "xError" ||
  key == "xError2" ||
  key == "yError" ||
  key == "yError2" ||
  key == "longitude2" ||
  key == "latitude2"
}

///|
/// Whether the channel is one of the two geographic position channels,
/// whose field definition (`LatLongFieldDef`) types its field
/// `"quantitative"` as a `const` and carries a `null`-only `bin` arm.
fn is_latlong_key(key : String) -> Bool {
  key == "latitude" || key == "longitude"
}

///|
/// Whether a channel's field definition admits this `bin` form. A
/// secondary channel's `bin` arm is `null` alone, and so does a
/// `latitude` / `longitude` channel's (`LatLongFieldDef`), so any set bin
/// is dropped there; the `time` channel's and a facet channel's arms (the
/// `facet` key this function also takes) are boolean / `BinParams` /
/// `null` (no `"binned"` marker), so a `Binned` there is dropped; every
/// other field definition carries the full boolean / `BinParams` /
/// `"binned"` / `null` union.
fn bin_fits_channel(key : String, bin : VegaBin) -> Bool {
  if is_secondary_key(key) || is_latlong_key(key) {
    false
  } else if key == "time" || key == "facet" {
    match bin {
      On | Params(_) => true
      Binned => false
    }
  } else {
    true
  }
}

///|
/// Whether a channel's field definition admits this `sort` form. `order`'s
/// definition (`OrderFieldDef`) types its `sort` as the bare enum —
/// `"ascending"` / `"descending"` alone — while every channel
/// `allows_sort_key` names otherwise carries the schema's full `Sort`
/// union. A form outside the channel's union is dropped at emission, the
/// same rule the other per-channel modifiers follow.
fn sort_fits_channel(key : String, sort : VegaChannelSort) -> Bool {
  if !allows_sort_key(key) {
    false
  } else if key == "order" {
    match sort {
      Ascending | Descending => true
      ByChannel(_, _) | ByField(_, _) | Values(_) | Off => false
    }
  } else {
    true
  }
}

///|
/// The mark-property channels, whose field definition is the schema's
/// `MarkPropFieldDef`: they carry a `condition`, a `legend`, a `scale`,
/// and a `sort`.
fn is_mark_prop_key(key : String) -> Bool {
  key == "angle" ||
  key == "color" ||
  key == "fill" ||
  key == "fillOpacity" ||
  key == "opacity" ||
  key == "shape" ||
  key == "size" ||
  key == "stroke" ||
  key == "strokeDash" ||
  key == "strokeOpacity" ||
  key == "strokeWidth"
}

///|
/// The string-bearing channels (`StringFieldDef`): they carry `format`
/// and `condition`, but no scale, sort, or legend.
fn is_string_key(key : String) -> Bool {
  key == "text" ||
  key == "tooltip" ||
  key == "href" ||
  key == "url" ||
  key == "description"
}

///|
/// Whether the channel's field definition admits a `condition`: the
/// mark-property and string families only. A position, offset, polar,
/// secondary, detail / key, order, or temporal field definition has no
/// `condition` property in the schema.
fn allows_condition_key(key : String) -> Bool {
  is_mark_prop_key(key) || is_string_key(key)
}

///|
/// Whether the channel's field definition admits a `sort`: the primary
/// positions, the offsets, the polar pair, the time channel, the
/// mark-property family, and `order` (whose definition admits the bare
/// sort-order arms alone — `sort_fits_channel` narrows it). A secondary,
/// lat/long, string, or detail / key definition has no `sort` property.
fn allows_sort_key(key : String) -> Bool {
  key == "x" ||
  key == "y" ||
  key == "theta" ||
  key == "radius" ||
  key == "time" ||
  key == "order" ||
  is_offset_key(key) ||
  is_mark_prop_key(key)
}

///|
/// Whether the channel's definition union carries a datum branch. Most
/// channels do; `detail` / `key` (a plain typed field), `time` (a field
/// only), `order` (order definitions), the `tooltip` / `href` / `url` /
/// `description` string channels (a field or a value), and the secondary
/// `xError` / `yError` pairs (a field or a value) do not. `text` is the
/// one string channel whose union adds a datum branch.
fn allows_datum_key(key : String) -> Bool {
  key == "x" ||
  key == "y" ||
  key == "x2" ||
  key == "y2" ||
  key == "theta" ||
  key == "radius" ||
  key == "theta2" ||
  key == "radius2" ||
  key == "latitude" ||
  key == "longitude" ||
  key == "latitude2" ||
  key == "longitude2" ||
  key == "text" ||
  is_offset_key(key) ||
  is_mark_prop_key(key)
}

///|
/// Whether the channel's definition union carries a value branch. The
/// plain `detail` / `key` and `time` channels do not, nor do the
/// `latitude` / `longitude` channels (their union is a field or a
/// datum); the secondary error channels and the far geo corners do.
fn allows_value_key(key : String) -> Bool {
  key == "x" ||
  key == "y" ||
  key == "x2" ||
  key == "y2" ||
  key == "theta" ||
  key == "radius" ||
  key == "theta2" ||
  key == "radius2" ||
  key == "xError" ||
  key == "xError2" ||
  key == "yError" ||
  key == "yError2" ||
  key == "latitude2" ||
  key == "longitude2" ||
  key == "order" ||
  is_offset_key(key) ||
  is_mark_prop_key(key) ||
  is_string_key(key)
}

///|
/// The position channels — the two primary positions, their far ends,
/// and the polar pair — whose value definition is the schema's
/// `PositionValueDef`: a number, or the plot's own `"width"` / `"height"`
/// by name, and nothing else.
fn is_position_key(key : String) -> Bool {
  key == "x" ||
  key == "y" ||
  key == "x2" ||
  key == "y2" ||
  key == "theta" ||
  key == "radius" ||
  key == "theta2" ||
  key == "radius2"
}

///|
/// The offset channels — `xOffset` / `yOffset` — whose value definition
/// is the number-only arm of the schema's `OffsetDef`: a constant there
/// must be a number, without the position channels' `"width"` /
/// `"height"` exception.
fn is_offset_key(key : String) -> Bool {
  key == "xOffset" || key == "yOffset"
}

///|
/// The channels whose field definition may carry a `format` — the
/// string-bearing family (`text`, `tooltip`, `href`, `url`,
/// `description`); a position or color channel formats its axis or
/// legend instead, so the schema carries no `format` on their
/// definitions.
fn allows_format_key(key : String) -> Bool {
  is_string_key(key)
}

///|
/// The channels a `stack` belongs to — the stackable positions (`x`,
/// `y`) and the polar angles / radii (`theta`, `radius`).
fn allows_stack_key(key : String) -> Bool {
  key == "x" || key == "y" || key == "theta" || key == "radius"
}

///|
/// The channels whose field definition may carry a `scale` — the
/// positions (`x`, `y`, the offsets, the polar pair), `time`, and the mark
/// properties (`color`, `fill`, `stroke`, `strokeDash`, the opacities and
/// widths, `size`, `shape`, `angle`).
fn allows_scale_key(key : String) -> Bool {
  allows_stack_key(key) ||
  key == "xOffset" ||
  key == "yOffset" ||
  key == "time" ||
  is_mark_prop_key(key)
}

///|
/// The channels an `axis` belongs to — the two primary positions alone
/// (`x`, `y`); every other channel guides its values with a legend or
/// nothing.
fn allows_axis_key(key : String) -> Bool {
  key == "x" || key == "y"
}

///|
/// The channels a `legend` belongs to — the mark properties (`color`,
/// `fill`, `stroke`, the opacities and widths, `size`, `shape`,
/// `angle`), which draw a legend swatch; positions draw axes instead.
fn allows_legend_key(key : String) -> Bool {
  is_mark_prop_key(key)
}

///|
/// The dtype→type rule every field channel reads: a numeric column (`Int` /
/// `Float` / `Decimal`) and a `Duration` column are `"quantitative"` (a
/// duration's `data.values` cells leave as their microsecond count — see
/// `chart_data_values` — and a number is what a quantitative scale reads;
/// Vega's temporal has no ISO-duration parser), a `Date` / `Timestamp`
/// column is `"temporal"`, and every other dtype is `"nominal"`. The single
/// statement of the rule: the encoding channels and the facet channels both
/// reach it through `channel_type_string` / `facet_channel_json`.
fn vega_type_of_dtype(d : @types.DataType) -> String {
  if d.is_numeric() ||
    d is @types.DataType::Decimal(_) ||
    d is @types.DataType::Duration {
    "quantitative"
  } else if d is @types.DataType::Date || d is @types.DataType::Timestamp {
    "temporal"
  } else {
    "nominal"
  }
}

///|
/// The field `type` of a channel: an explicit `type_override` wins when the
/// channel's own field definition admits it; otherwise the dtype→type rule
/// over the channel's column, or `"quantitative"` when there is no column
/// to read. The schema spells a field channel's type as `StandardType`
/// (quantitative / nominal / ordinal / temporal) except `shape`, whose
/// `TypeForShape` is nominal / ordinal / geojson, and `latitude` /
/// `longitude`, whose `LatLongFieldDef.type` is the `"quantitative"` const
/// — so `Geojson` on any other channel, `Quantitative` / `Temporal` on
/// `shape`, and any non-quantitative override on a geographic position
/// raise `InvalidOperation` rather than emitting a string the schema
/// rejects.
fn channel_type_string(
  key : String,
  channel : VegaChannel,
  dtype : @types.DataType?,
) -> String raise @types.DataError {
  if channel.type_override is Some(t) {
    guard type_override_fits_channel(key, t) else {
      raise @types.DataError::InvalidOperation(
        "the type override \{vega_type_string(t)} is not in channel \{key}'s schema type union (\{channel_type_arms(key)}); the field definition's type is fixed per channel",
      )
    }
    vega_type_string(t)
  } else if is_latlong_key(key) {
    // `LatLongFieldDef.type` is the const `"quantitative"`: a geographic
    // coordinate always types quantitative, whatever the column's dtype.
    "quantitative"
  } else {
    match dtype {
      Some(d) => vega_type_of_dtype(d)
      None => "quantitative"
    }
  }
}

///|
/// Whether a channel's field definition admits a `type_override` value: a
/// `shape` channel is the schema's `TypeForShape` (nominal / ordinal /
/// geojson), a `latitude` / `longitude` channel is the `"quantitative"`
/// const alone, and every other field definition is `StandardType`
/// (quantitative / nominal / ordinal / temporal).
fn type_override_fits_channel(key : String, t : VegaType) -> Bool {
  if key == "shape" {
    match t {
      Nominal | Ordinal | Geojson => true
      Quantitative | Temporal => false
    }
  } else if is_latlong_key(key) {
    match t {
      Quantitative => true
      Nominal | Ordinal | Temporal | Geojson => false
    }
  } else {
    match t {
      Quantitative | Nominal | Ordinal | Temporal => true
      Geojson => false
    }
  }
}

///|
/// The arms a channel's field `type` spells, for the refusal message above:
/// `shape`'s `TypeForShape`, the latitude / longitude `"quantitative"`
/// const, or the `StandardType` every other channel uses.
fn channel_type_arms(key : String) -> String {
  if key == "shape" {
    "nominal / ordinal / geojson"
  } else if is_latlong_key(key) {
    "quantitative"
  } else {
    "quantitative / nominal / ordinal / temporal"
  }
}

///|
/// The schema's `Type` string for a `VegaType` variant.
fn vega_type_string(t : VegaType) -> String {
  match t {
    Quantitative => "quantitative"
    Nominal => "nominal"
    Ordinal => "ordinal"
    Temporal => "temporal"
    Geojson => "geojson"
  }
}

///|
/// The JSON of a channel `bin`: `On` is `true` (the runtime picks the
/// bins), `Binned` is the `"binned"` marker, and `Params` is the parameter
/// object with every set field of the `VegaBinParams` (the `divide` /
/// `steps` arrays and the `extent` min / max pair included).
fn bin_json(bin : VegaBin) -> Json {
  match bin {
    On => Json::boolean(true)
    Binned => Json::string("binned")
    Params(params) => {
      let obj : Map[String, Json] = Map([])
      if params.maxbins is Some(maxbins) {
        obj["maxbins"] = Json::number(maxbins.to_double())
      }
      if params.anchor is Some(anchor) {
        obj["anchor"] = Json::number(anchor)
      }
      if params.base is Some(base) {
        obj["base"] = Json::number(base)
      }
      if params.nice is Some(nice) {
        obj["nice"] = Json::boolean(nice)
      }
      if params.step is Some(step) {
        obj["step"] = Json::number(step)
      }
      if params.minstep is Some(minstep) {
        obj["minstep"] = Json::number(minstep)
      }
      if params.binned is Some(binned) {
        obj["binned"] = Json::boolean(binned)
      }
      if params.extent is Some(extent) {
        let (lo, hi) = extent
        obj["extent"] = Json::array([Json::number(lo), Json::number(hi)])
      }
      if params.divide is Some(divide) {
        obj["divide"] = Json::array(divide.map(fn(d) { Json::number(d) }))
      }
      if params.steps is Some(steps) {
        obj["steps"] = Json::array(steps.map(fn(s) { Json::number(s) }))
      }
      Json::object(obj)
    }
  }
}

///|
/// The JSON of a channel `sort`: the bare orders as strings, a by-channel
/// sort as the channel's name (prefixed `-` for the descending form), a
/// by-field sort as `{"field", "order"?}` (the field escaped like any
/// other reference — it names a column), an explicit list as the array
/// itself (in that order), and `Off` as `null`.
fn sort_json(sort : VegaChannelSort) -> Json {
  match sort {
    Ascending => Json::string("ascending")
    Descending => Json::string("descending")
    ByChannel(channel, descending) => {
      let name = sort_channel_string(channel)
      match descending {
        Some(true) => Json::string("-" + name)
        _ => Json::string(name)
      }
    }
    ByField(field_name, order) => {
      let obj : Map[String, Json] = Map([])
      obj["field"] = Json::string(escape_vega_field(field_name))
      if order is Some(o) {
        obj["order"] = Json::string(
          if o is Ascending {
            "ascending"
          } else {
            "descending"
          },
        )
      }
      Json::object(obj)
    }
    Values(order) => Json::array(order.copy())
    Off => Json::null()
  }
}

///|
/// The schema's `SortByChannel` string for a `VegaSortChannel` variant —
/// the camelCase channel names verbatim (`"fillOpacity"`, `"strokeWidth"`).
fn sort_channel_string(channel : VegaSortChannel) -> String {
  match channel {
    X => "x"
    Y => "y"
    Color => "color"
    Fill => "fill"
    Stroke => "stroke"
    StrokeWidth => "strokeWidth"
    Size => "size"
    Shape => "shape"
    FillOpacity => "fillOpacity"
    StrokeOpacity => "strokeOpacity"
    Opacity => "opacity"
    Text => "text"
  }
}

///|
/// The JSON of a position channel's `stack`: the three stack offsets as
/// strings and `Off` as `null`.
fn stack_json(stack : VegaStack) -> Json {
  match stack {
    Zero => Json::string("zero")
    Center => Json::string("center")
    Normalize => Json::string("normalize")
    Off => Json::null()
  }
}

///|
/// The JSON of a top-level `width` / `height`: a pixel count as a number,
/// `"container"` as the responsive string, and a step size as
/// `{"step": n}`.
fn extent_json(extent : VegaExtent) -> Json {
  match extent {
    Px(px) => Json::number(px.to_double())
    Container => Json::string("container")
    Step(step) => {
      let obj : Map[String, Json] = Map([])
      obj["step"] = Json::number(step.to_double())
      Json::object(obj)
    }
  }
}

///|
/// The JSON of a top-level `autosize` string.
fn autosize_json(autosize : VegaAutoSize) -> Json {
  Json::string(
    match autosize {
      Pad => "pad"
      Fit => "fit"
      FitX => "fit-x"
      FitY => "fit-y"
      None => "none"
    },
  )
}

///|
/// The JSON of a top-level `padding`: one number on all sides, or the
/// per-side object with the sides that are set.
fn padding_json(padding : VegaPadding) -> Json {
  match padding {
    Px(px) => Json::number(px.to_double())
    Sides(sides) => {
      let obj : Map[String, Json] = Map([])
      if sides.top is Some(top) {
        obj["top"] = Json::number(top.to_double())
      }
      if sides.right is Some(right) {
        obj["right"] = Json::number(right.to_double())
      }
      if sides.bottom is Some(bottom) {
        obj["bottom"] = Json::number(bottom.to_double())
      }
      if sides.left is Some(left) {
        obj["left"] = Json::number(left.to_double())
      }
      Json::object(obj)
    }
  }
}

///|
/// Add one channel to the encoding object when the spec carries it,
/// resolving its column against `df` (a missing column raises
/// `ColumnNotFound(name)` — `channel_dtype` is where the name is checked).
fn put_channel(
  encoding : Map[String, Json],
  key : String,
  df : @frame.DataFrame,
  channel : VegaChannel?,
) -> Unit raise @types.DataError {
  if channel is Some(ch) {
    encoding[key] = encoding_channel(key, ch, channel_dtype(df, ch))
  }
}

///|
/// Escape a column name for use as a Vega-Lite encoding `field`. Vega-Lite
/// reads an unescaped `.` as nested-object access and `[...]` as array
/// indexing, so a column literally named `price.usd` or `a[0]` would resolve
/// to a missing nested path and silently plot nothing. Quote characters are
/// worse: Vega compiles the field into a `datum[...]` accessor expression,
/// where a bare `'` or `"` terminates the string early and the generated
/// expression fails to parse — the exported spec throws at compile time
/// instead of rendering. Prefixing `\`, `.`, `[`, `]`, `'`, and `"` with a
/// backslash makes the name a literal field access (the JSON stringifier
/// then escapes the backslash itself). A single forward pass, total.
fn escape_vega_field(name : String) -> String {
  let buf = StringBuilder()
  for ch in name.iter() {
    if ch == '\\' ||
      ch == '.' ||
      ch == '[' ||
      ch == ']' ||
      ch == '\'' ||
      ch == '"' {
      buf.write_char('\\')
      buf.write_char(ch)
    } else {
      buf.write_char(ch)
    }
  }
  buf.to_string()
}
