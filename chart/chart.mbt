// Vega-Lite v6 chart-spec export for `DataFrame`. `format_vega_lite`
// produces a complete, standalone Vega-Lite v6 top-level specification —
// `$schema` + the optional chrome (`name` / `description` / `title` /
// `autosize` / `background` / `padding` / `width` / `height`) + `mark` +
// `encoding` + an inline `data.values` array — as a JSON string. The
// output drops straight into the Vega editor
// (<https://vega.github.io/editor/>) or any Vega-Lite v6 runtime and
// renders without further wiring, so there is no private chart-data shape
// to learn: it is the standard declarative spec.
//
// The export is a typed mirror of the format, held honest by a vendored
// copy of the schema itself: the property lists transcribed into these
// types are `.github/fixtures/vega_lite_v6_5_0.schema.json`'s (the home
// of the format's facts), and the corpus guard
// (`.github/scripts/check_vega_corpus.py`) walks the emitted specs of
// `chart/corpus/` against that schema, so a key the schema does not know
// fails the build rather than shipping as a plausible-looking spec. The
// mirror's surface is split two ways: the main face a caller builds a
// chart from (the spec type, the mark enum, the channel family, its
// builders) rides the facade, and the deep spec-object trees the later
// mirror stages add (scales, axes, legends, transforms, config) are
// reached through `@chart` qualification — the facade-surface guard pins
// the line both ways.
//
// This is its own package rather than a method on `DataFrame` or a corner
// of `io`: chart-spec export is serialisation to an external interchange
// format, not pure rendering (`frame` keeps `to_markdown` / `to_html`)
// and not tabular interchange (`io` owns the CSV / JSON / NDJSON readers
// and writers). It stays aligned with the JSON serialisers' cell
// conventions by driving the same records walk as `format_json` /
// `format_ndjson` — the `@io`-internal `df_to_json_records` seam — so a
// `data.values` cell follows exactly the same conventions as a
// JSON-records cell (nulls and non-finite floats become JSON `null`).
//
// Unlike `format_json` (which is **total**), `format_vega_lite`
// `raise`s: a `ChartSpec` names its channels' columns, and a name absent
// from the frame surfaces as `ColumnNotFound` rather than producing a
// spec that references a non-existent field.

///|
/// A chart specification: the `mark` kind, its encoding channels (each a
/// `VegaChannel`, built with `field` / `VegaChannel::repeat` /
/// `constant` / `datum`), and the
/// optional top-level chrome (`title`, `width` / `height` as a
/// `VegaExtent`, `name`, `description`, `autosize`, `padding`,
/// `background`). Fields are read-only outside the package — build a
/// spec through one of the mark-named constructors (`ChartSpec::bar(x,
/// y)` / `line` / `point` / `area` / `tick` / `rect` / `rule` / `circle`
/// / `square` / `trail` / `boxplot`, the polar `ChartSpec::arc(theta)`,
/// `ChartSpec::text(x, y, text)`, `ChartSpec::image(x, y, url)`,
/// `ChartSpec::geoshape(shape)`, and the error composites
/// `ChartSpec::errorbar` / `errorband`), each naming the channels that
/// mark commonly consumes — or through `ChartSpec::of`, the general form
/// that carries every channel and every chrome property there is:
///
///   `ChartSpec::bar(field("region"), field("revenue"), title="Revenue")`
///
/// Every field channel's column resolves against the frame at
/// `format_vega_lite` time in a fixed order — `x`, `y`, `x2`, `y2`,
/// `xError`, `xError2`, `yError`, `yError2`, `xOffset`, `yOffset`,
/// `longitude`, `longitude2`, `latitude`, `latitude2`, `theta`,
/// `theta2`, `radius`, `radius2`, `color`, `fill`, `stroke`, `opacity`,
/// `fillOpacity`, `strokeOpacity`, `strokeWidth`, `strokeDash`, `size`,
/// `shape`, `angle`, `time`, `text`, `tooltip`, `href`, `url`,
/// `description` (the ARIA channel, `description_channel` here because
/// the top-level prose description takes the plain name), `key`,
/// `detail`, `order` — and the first name absent from the frame raises
/// `ColumnNotFound` (a count channel reads no column). Each channel's
/// dtype decides its Vega-Lite field `type` (the dtype→type rule
/// `format_vega_lite`'s doc states) unless the channel's `type_override`
/// replaces it; the declared modifiers pass through to the Vega-Lite
/// runtime, which computes them at render time.
#derive(Eq, Debug)
pub struct ChartSpec {
  kind : ChartKind
  x : VegaChannel?
  y : VegaChannel?
  x2 : VegaChannel?
  y2 : VegaChannel?
  x_error : VegaChannel?
  x_error2 : VegaChannel?
  y_error : VegaChannel?
  y_error2 : VegaChannel?
  x_offset : VegaChannel?
  y_offset : VegaChannel?
  longitude : VegaChannel?
  longitude2 : VegaChannel?
  latitude : VegaChannel?
  latitude2 : VegaChannel?
  theta : VegaChannel?
  theta2 : VegaChannel?
  radius : VegaChannel?
  radius2 : VegaChannel?
  color : VegaChannel?
  fill : VegaChannel?
  stroke : VegaChannel?
  opacity : VegaChannel?
  fill_opacity : VegaChannel?
  stroke_opacity : VegaChannel?
  stroke_width : VegaChannel?
  stroke_dash : VegaChannel?
  size : VegaChannel?
  shape : VegaChannel?
  angle : VegaChannel?
  time : VegaChannel?
  text : VegaChannel?
  tooltip : VegaChannel?
  href : VegaChannel?
  url : VegaChannel?
  description_channel : VegaChannel?
  key : VegaChannel?
  detail : VegaChannel?
  order : VegaChannel?
  title : VegaTitle?
  width : VegaExtent?
  height : VegaExtent?
  name : String?
  description : String?
  autosize : VegaAutoSize?
  padding : VegaPadding?
  background : String?
  projection : VegaProjection?
  view : VegaViewBackground?
  priv transform : Array[VegaTransform]?
  priv params : Array[VegaParam]?
  config : VegaConfig?
  usermeta : Json?
}

///|
pub extend ChartSpec with Eq::{equal, not_equal}

///|
pub extend ChartSpec with Debug::{to_repr}

///|
/// The parameter declarations, copied — reading the field itself would
/// hand the caller the array the spec holds.
pub fn ChartSpec::params(self : ChartSpec) -> Array[VegaParam]? {
  self.params.map(ps => ps.copy())
}

///|
/// The transform pipeline, copied — reading the field itself would
/// hand the caller the array the spec holds.
pub fn ChartSpec::transform(self : ChartSpec) -> Array[VegaTransform]? {
  self.transform.map(ts => ts.copy())
}

///|
/// The blank a constructor fills in: a spec of the given kind with every
/// channel and every chrome property unset, so each mark-named
/// constructor names only what it sets.
fn empty_channel_spec(kind : ChartKind) -> ChartSpec {
  {
    kind,
    x: None,
    y: None,
    x2: None,
    y2: None,
    x_error: None,
    x_error2: None,
    y_error: None,
    y_error2: None,
    x_offset: None,
    y_offset: None,
    longitude: None,
    longitude2: None,
    latitude: None,
    latitude2: None,
    theta: None,
    theta2: None,
    radius: None,
    radius2: None,
    color: None,
    fill: None,
    stroke: None,
    opacity: None,
    fill_opacity: None,
    stroke_opacity: None,
    stroke_width: None,
    stroke_dash: None,
    size: None,
    shape: None,
    angle: None,
    time: None,
    text: None,
    tooltip: None,
    href: None,
    url: None,
    description_channel: None,
    key: None,
    detail: None,
    order: None,
    title: None,
    width: None,
    height: None,
    name: None,
    description: None,
    autosize: None,
    padding: None,
    background: None,
    projection: None,
    view: None,
    transform: None,
    params: None,
    config: None,
    usermeta: None,
  }
}

///|
/// The chrome a mark constructor hands the spec: a bare title string
/// wrapped as the spec title, shared by every mark constructor so the
/// wrapping is spelled once.
fn opt_title(title : String?) -> VegaTitle? {
  title.map(t => VegaTitle::Text(t))
}

///|
/// A bar chart of `y` against `x` (Vega-Lite `mark: "bar"`); a `size`
/// channel is the bar thickness, and `x2` / `y2` name the bar's far end
/// for a ranged bar.
///
/// The optional parameters carry the `ChartSpec` doc's channel contract.
pub fn ChartSpec::bar(
  x : VegaChannel,
  y : VegaChannel,
  color? : VegaChannel,
  size? : VegaChannel,
  opacity? : VegaChannel,
  tooltip? : VegaChannel,
  detail? : VegaChannel,
  x2? : VegaChannel,
  y2? : VegaChannel,
  title? : String,
  width? : VegaExtent,
  height? : VegaExtent,
) -> ChartSpec {
  {
    ..empty_channel_spec(Bar),
    x: Some(x),
    y: Some(y),
    color,
    size,
    opacity,
    tooltip,
    detail,
    x2,
    y2,
    title: opt_title(title),
    width,
    height,
  }
}

///|
/// A line chart of `y` against `x` (Vega-Lite `mark: "line"`); a `detail`
/// channel splits the line into one per group without coloring them.
///
/// The optional parameters carry the `ChartSpec` doc's channel contract.
pub fn ChartSpec::line(
  x : VegaChannel,
  y : VegaChannel,
  color? : VegaChannel,
  size? : VegaChannel,
  opacity? : VegaChannel,
  tooltip? : VegaChannel,
  detail? : VegaChannel,
  title? : String,
  width? : VegaExtent,
  height? : VegaExtent,
) -> ChartSpec {
  {
    ..empty_channel_spec(Line),
    x: Some(x),
    y: Some(y),
    color,
    size,
    opacity,
    tooltip,
    detail,
    title: opt_title(title),
    width,
    height,
  }
}

///|
/// A scatter (point) chart of `y` against `x` (Vega-Lite `mark:
/// "point"`); a `size` channel is the symbol area, an `opacity` channel
/// the per-point transparency.
///
/// The optional parameters carry the `ChartSpec` doc's channel contract.
pub fn ChartSpec::point(
  x : VegaChannel,
  y : VegaChannel,
  color? : VegaChannel,
  size? : VegaChannel,
  opacity? : VegaChannel,
  tooltip? : VegaChannel,
  detail? : VegaChannel,
  title? : String,
  width? : VegaExtent,
  height? : VegaExtent,
) -> ChartSpec {
  {
    ..empty_channel_spec(Point),
    x: Some(x),
    y: Some(y),
    color,
    size,
    opacity,
    tooltip,
    detail,
    title: opt_title(title),
    width,
    height,
  }
}

///|
/// An area chart of `y` against `x` (Vega-Lite `mark: "area"`); `x2` /
/// `y2` name the band's far edge for a ranged area.
///
/// The optional parameters carry the `ChartSpec` doc's channel contract.
pub fn ChartSpec::area(
  x : VegaChannel,
  y : VegaChannel,
  color? : VegaChannel,
  size? : VegaChannel,
  opacity? : VegaChannel,
  tooltip? : VegaChannel,
  detail? : VegaChannel,
  x2? : VegaChannel,
  y2? : VegaChannel,
  title? : String,
  width? : VegaExtent,
  height? : VegaExtent,
) -> ChartSpec {
  {
    ..empty_channel_spec(Area),
    x: Some(x),
    y: Some(y),
    color,
    size,
    opacity,
    tooltip,
    detail,
    x2,
    y2,
    title: opt_title(title),
    width,
    height,
  }
}

///|
/// A tick chart of `y` against `x` (Vega-Lite `mark: "tick"`) — a dense
/// column of short strokes, one per row; a `size` channel is the tick
/// thickness.
///
/// The optional parameters carry the `ChartSpec` doc's channel contract.
pub fn ChartSpec::tick(
  x : VegaChannel,
  y : VegaChannel,
  color? : VegaChannel,
  size? : VegaChannel,
  opacity? : VegaChannel,
  tooltip? : VegaChannel,
  detail? : VegaChannel,
  title? : String,
  width? : VegaExtent,
  height? : VegaExtent,
) -> ChartSpec {
  {
    ..empty_channel_spec(Tick),
    x: Some(x),
    y: Some(y),
    color,
    size,
    opacity,
    tooltip,
    detail,
    title: opt_title(title),
    width,
    height,
  }
}

///|
/// A rectangle chart of `y` against `x` (Vega-Lite `mark: "rect"`) — the
/// heatmap grid; `x2` / `y2` name each cell's far corner for explicit
/// spans.
///
/// The optional parameters carry the `ChartSpec` doc's channel contract.
pub fn ChartSpec::rect(
  x : VegaChannel,
  y : VegaChannel,
  color? : VegaChannel,
  size? : VegaChannel,
  opacity? : VegaChannel,
  tooltip? : VegaChannel,
  detail? : VegaChannel,
  x2? : VegaChannel,
  y2? : VegaChannel,
  title? : String,
  width? : VegaExtent,
  height? : VegaExtent,
) -> ChartSpec {
  {
    ..empty_channel_spec(Rect),
    x: Some(x),
    y: Some(y),
    color,
    size,
    opacity,
    tooltip,
    detail,
    x2,
    y2,
    title: opt_title(title),
    width,
    height,
  }
}

///|
/// A rule chart of `y` against `x` (Vega-Lite `mark: "rule"`) — a line
/// spanning the plot, one per row; `x2` / `y2` name the rule's far
/// endpoint, and a rule with only x and y2 (or y and x2) draws a
/// zero-width segment at each row.
///
/// The optional parameters carry the `ChartSpec` doc's channel contract.
pub fn ChartSpec::rule(
  x : VegaChannel,
  y : VegaChannel,
  color? : VegaChannel,
  size? : VegaChannel,
  opacity? : VegaChannel,
  tooltip? : VegaChannel,
  detail? : VegaChannel,
  x2? : VegaChannel,
  y2? : VegaChannel,
  title? : String,
  width? : VegaExtent,
  height? : VegaExtent,
) -> ChartSpec {
  {
    ..empty_channel_spec(Rule),
    x: Some(x),
    y: Some(y),
    color,
    size,
    opacity,
    tooltip,
    detail,
    x2,
    y2,
    title: opt_title(title),
    width,
    height,
  }
}

///|
/// A scatter chart of filled circles of `y` against `x` (Vega-Lite
/// `mark: "circle"`); a `size` channel is the circle area.
///
/// The optional parameters carry the `ChartSpec` doc's channel contract.
pub fn ChartSpec::circle(
  x : VegaChannel,
  y : VegaChannel,
  color? : VegaChannel,
  size? : VegaChannel,
  opacity? : VegaChannel,
  tooltip? : VegaChannel,
  detail? : VegaChannel,
  title? : String,
  width? : VegaExtent,
  height? : VegaExtent,
) -> ChartSpec {
  {
    ..empty_channel_spec(Circle),
    x: Some(x),
    y: Some(y),
    color,
    size,
    opacity,
    tooltip,
    detail,
    title: opt_title(title),
    width,
    height,
  }
}

///|
/// A scatter chart of filled squares of `y` against `x` (Vega-Lite
/// `mark: "square"`); a `size` channel is the square area.
///
/// The optional parameters carry the `ChartSpec` doc's channel contract.
pub fn ChartSpec::square(
  x : VegaChannel,
  y : VegaChannel,
  color? : VegaChannel,
  size? : VegaChannel,
  opacity? : VegaChannel,
  tooltip? : VegaChannel,
  detail? : VegaChannel,
  title? : String,
  width? : VegaExtent,
  height? : VegaExtent,
) -> ChartSpec {
  {
    ..empty_channel_spec(Square),
    x: Some(x),
    y: Some(y),
    color,
    size,
    opacity,
    tooltip,
    detail,
    title: opt_title(title),
    width,
    height,
  }
}

///|
/// A trail chart of `y` against `x` (Vega-Lite `mark: "trail"`) — a line
/// whose stroke width follows the `size` channel at each point.
///
/// The optional parameters carry the `ChartSpec` doc's channel contract.
pub fn ChartSpec::trail(
  x : VegaChannel,
  y : VegaChannel,
  color? : VegaChannel,
  size? : VegaChannel,
  opacity? : VegaChannel,
  tooltip? : VegaChannel,
  detail? : VegaChannel,
  title? : String,
  width? : VegaExtent,
  height? : VegaExtent,
) -> ChartSpec {
  {
    ..empty_channel_spec(Trail),
    x: Some(x),
    y: Some(y),
    color,
    size,
    opacity,
    tooltip,
    detail,
    title: opt_title(title),
    width,
    height,
  }
}

///|
/// A text chart of `y` against `x` (Vega-Lite `mark: "text"`) — the
/// `text` channel's cell drawn as a label at each point; a `size`
/// channel is the font size.
///
/// The optional parameters carry the `ChartSpec` doc's channel contract.
pub fn ChartSpec::text(
  x : VegaChannel,
  y : VegaChannel,
  text : VegaChannel,
  color? : VegaChannel,
  size? : VegaChannel,
  opacity? : VegaChannel,
  tooltip? : VegaChannel,
  title? : String,
  width? : VegaExtent,
  height? : VegaExtent,
) -> ChartSpec {
  {
    ..empty_channel_spec(Text),
    x: Some(x),
    y: Some(y),
    text: Some(text),
    color,
    size,
    opacity,
    tooltip,
    title: opt_title(title),
    width,
    height,
  }
}

///|
/// A polar arc chart (Vega-Lite `mark: "arc"`): the `theta` channel is
/// the slice angle (a pie names a `color` grouping), `radius2` cuts the
/// center out for a donut, and a `radius` channel varies the slice
/// length for a rose.
///
/// The optional parameters carry the `ChartSpec` doc's channel contract.
pub fn ChartSpec::arc(
  theta : VegaChannel,
  color? : VegaChannel,
  opacity? : VegaChannel,
  tooltip? : VegaChannel,
  radius? : VegaChannel,
  radius2? : VegaChannel,
  title? : String,
  width? : VegaExtent,
  height? : VegaExtent,
) -> ChartSpec {
  {
    ..empty_channel_spec(Arc),
    theta: Some(theta),
    color,
    opacity,
    tooltip,
    radius,
    radius2,
    title: opt_title(title),
    width,
    height,
  }
}

///|
/// An image chart of `y` against `x` (Vega-Lite `mark: "image"`) — the
/// `url` channel's cell (an image URL) drawn at each point.
///
/// The optional parameters carry the `ChartSpec` doc's channel contract.
pub fn ChartSpec::image(
  x : VegaChannel,
  y : VegaChannel,
  url : VegaChannel,
  opacity? : VegaChannel,
  tooltip? : VegaChannel,
  title? : String,
  width? : VegaExtent,
  height? : VegaExtent,
) -> ChartSpec {
  {
    ..empty_channel_spec(Image),
    x: Some(x),
    y: Some(y),
    url: Some(url),
    opacity,
    tooltip,
    title: opt_title(title),
    width,
    height,
  }
}

///|
/// A geographic-shape chart (Vega-Lite `mark: "geoshape"`): the `shape`
/// channel names the GeoJSON column (`field("geo", type_override=Geojson)`
/// — the dtype rule never infers geojson from a `String` column).
///
/// The optional parameters carry the `ChartSpec` doc's channel contract.
pub fn ChartSpec::geoshape(
  shape : VegaChannel,
  color? : VegaChannel,
  opacity? : VegaChannel,
  tooltip? : VegaChannel,
  title? : String,
  width? : VegaExtent,
  height? : VegaExtent,
) -> ChartSpec {
  {
    ..empty_channel_spec(Geoshape),
    shape: Some(shape),
    color,
    opacity,
    tooltip,
    title: opt_title(title),
    width,
    height,
  }
}

///|
/// A box-and-whisker summary of `y` for each `x` group (Vega-Lite `mark:
/// "boxplot"`); the Vega-Lite runtime computes the quartiles and whiskers
/// itself, so a plain x / y pair is a complete box plot.
///
/// The optional parameters carry the `ChartSpec` doc's channel contract.
pub fn ChartSpec::boxplot(
  x : VegaChannel,
  y : VegaChannel,
  color? : VegaChannel,
  size? : VegaChannel,
  opacity? : VegaChannel,
  tooltip? : VegaChannel,
  title? : String,
  width? : VegaExtent,
  height? : VegaExtent,
) -> ChartSpec {
  {
    ..empty_channel_spec(Boxplot),
    x: Some(x),
    y: Some(y),
    color,
    size,
    opacity,
    tooltip,
    title: opt_title(title),
    width,
    height,
  }
}

///|
/// An error-bar chart of `y` against `x` (Vega-Lite `mark: "errorbar"`)
/// — a point with an error interval; the interval comes from an error
/// channel (`x_error` / `y_error`, optionally with its far end in
/// `x_error2` / `y_error2`) or, absent one, from the channel's own
/// spread, which the runtime computes.
///
/// The optional parameters carry the `ChartSpec` doc's channel contract.
pub fn ChartSpec::errorbar(
  x : VegaChannel,
  y : VegaChannel,
  x_error? : VegaChannel,
  x_error2? : VegaChannel,
  y_error? : VegaChannel,
  y_error2? : VegaChannel,
  color? : VegaChannel,
  size? : VegaChannel,
  opacity? : VegaChannel,
  tooltip? : VegaChannel,
  title? : String,
  width? : VegaExtent,
  height? : VegaExtent,
) -> ChartSpec {
  {
    ..empty_channel_spec(Errorbar),
    x: Some(x),
    y: Some(y),
    x_error,
    x_error2,
    y_error,
    y_error2,
    color,
    size,
    opacity,
    tooltip,
    title: opt_title(title),
    width,
    height,
  }
}

///|
/// An error-band chart of `y` against `x` (Vega-Lite `mark:
/// "errorband"`) — a line or area with a band around it; the band comes
/// from an error channel (`y_error` / `x_error`, optionally with its far
/// end in the `2` form) or, absent one, from the channel's own spread,
/// which the runtime computes.
///
/// The optional parameters carry the `ChartSpec` doc's channel contract.
pub fn ChartSpec::errorband(
  x : VegaChannel,
  y : VegaChannel,
  x_error? : VegaChannel,
  x_error2? : VegaChannel,
  y_error? : VegaChannel,
  y_error2? : VegaChannel,
  color? : VegaChannel,
  opacity? : VegaChannel,
  tooltip? : VegaChannel,
  detail? : VegaChannel,
  title? : String,
  width? : VegaExtent,
  height? : VegaExtent,
) -> ChartSpec {
  {
    ..empty_channel_spec(Errorband),
    x: Some(x),
    y: Some(y),
    x_error,
    x_error2,
    y_error,
    y_error2,
    color,
    opacity,
    tooltip,
    detail,
    title: opt_title(title),
    width,
    height,
  }
}

///|
/// The general form: a spec of any `kind` with any channel and any
/// top-level chrome property named — every encoding channel the schema's
/// `Encoding` lists (the mark-named constructors carry only the channels
/// their mark commonly consumes), plus `title`, `width`, `height`,
/// `name`, `description`, `autosize`, `padding`, and `background`.
/// Channels resolve in the fixed order the `ChartSpec` doc states.
pub fn ChartSpec::of(
  kind : ChartKind,
  x? : VegaChannel,
  y? : VegaChannel,
  x2? : VegaChannel,
  y2? : VegaChannel,
  x_error? : VegaChannel,
  x_error2? : VegaChannel,
  y_error? : VegaChannel,
  y_error2? : VegaChannel,
  x_offset? : VegaChannel,
  y_offset? : VegaChannel,
  longitude? : VegaChannel,
  longitude2? : VegaChannel,
  latitude? : VegaChannel,
  latitude2? : VegaChannel,
  theta? : VegaChannel,
  theta2? : VegaChannel,
  radius? : VegaChannel,
  radius2? : VegaChannel,
  color? : VegaChannel,
  fill? : VegaChannel,
  stroke? : VegaChannel,
  opacity? : VegaChannel,
  fill_opacity? : VegaChannel,
  stroke_opacity? : VegaChannel,
  stroke_width? : VegaChannel,
  stroke_dash? : VegaChannel,
  size? : VegaChannel,
  shape? : VegaChannel,
  angle? : VegaChannel,
  time? : VegaChannel,
  text? : VegaChannel,
  tooltip? : VegaChannel,
  href? : VegaChannel,
  url? : VegaChannel,
  description_channel? : VegaChannel,
  key? : VegaChannel,
  detail? : VegaChannel,
  order? : VegaChannel,
  title? : VegaTitle,
  width? : VegaExtent,
  height? : VegaExtent,
  name? : String,
  description? : String,
  autosize? : VegaAutoSize,
  padding? : VegaPadding,
  background? : String,
  projection? : VegaProjection,
  view? : VegaViewBackground,
  transform? : Array[VegaTransform],
  params? : Array[VegaParam],
  config? : VegaConfig,
  usermeta? : Json,
) -> ChartSpec {
  {
    ..empty_channel_spec(kind),
    x,
    y,
    x2,
    y2,
    x_error,
    x_error2,
    y_error,
    y_error2,
    x_offset,
    y_offset,
    longitude,
    longitude2,
    latitude,
    latitude2,
    theta,
    theta2,
    radius,
    radius2,
    color,
    fill,
    stroke,
    opacity,
    fill_opacity,
    stroke_opacity,
    stroke_width,
    stroke_dash,
    size,
    shape,
    angle,
    time,
    text,
    tooltip,
    href,
    url,
    description_channel,
    key,
    detail,
    order,
    title,
    width,
    height,
    name,
    description,
    autosize,
    padding,
    background,
    projection,
    view,
    transform: match transform {
      Some(a) => Some(a.copy())
      None => None
    },
    params: match params {
      Some(a) => Some(a.copy())
      None => None
    },
    config,
    usermeta,
  }
}

///|
/// Render `df` and `chart` (a single `ChartSpec` view or a composition:
/// `Layer`, `VConcat`, `HConcat`, `Concat`, `Facet`, `Repeat`) as a complete
/// Vega-Lite v6 specification JSON string: `$schema` (pinned to the Vega-Lite
/// v6 schema URL) + the optional chrome (`name`, `description`, `title`,
/// `autosize`, `background`, `padding`, `width`, `height`) + the view's `mark`
/// / `encoding` or composition operator + `data.values` (the frame inlined as
/// JSON records, sharing `format_json`'s cell mapping — null and
/// non-finite-float cells become JSON `null`, while `Duration` cells emit as
/// microsecond numbers and `Decimal` cells as JSON numbers, non-finite
/// decimals as `null`). A frame with the encoded columns but zero rows yields
/// `"data":{"values":[]}`.
///
/// Each field channel's `type` follows its column's dtype through the
/// dtype→type rule `vega_type_of_dtype` states — a numeric column (`Int` /
/// `Float` / `Decimal`) is `"quantitative"`, a `Date` / `Timestamp` column
/// is `"temporal"`, a `Duration` column is `"quantitative"` (its
/// `data.values` cells leave as microsecond counts — Vega's temporal has no
/// ISO-duration parser), and every other dtype is `"nominal"` — unless the
/// channel carries an explicit `type_override` its field definition admits.
/// A count channel reads no column and is `"quantitative"`.
///
/// The spec's channels are resolved in the fixed order the `ChartSpec`
/// doc states (`x` first through `order` last), and the first name
/// absent from `df` raises `ColumnNotFound(name)`. The function is not
/// **total**, and this is the full set of reasons it raises:
///
/// - `ColumnNotFound` — a channel column, a facet channel's column, or a
///   repeat field-list name absent from `df` (the composition halves are
///   resolved ahead of their children, in the order they are written).
/// - `InvalidOperation` — a constant or datum on a channel whose
///   definition union has no such branch; a constant whose JSON shape the
///   channel's value definition refuses (a position / far-corner channel
///   takes a number or `"width"` / `"height"`, an offset channel, an error
///   channel and `order` a number, `text` a string or string array, the
///   string and color families a string / `null` / object, `shape` a
///   string / `null`, `strokeDash` a number array, the numeric mark
///   properties a number); a `type_override` outside the channel's type
///   union (only a `shape` channel takes `geojson`; `latitude` /
///   `longitude` take `quantitative` alone); an argmax / argmin
///   aggregate on a channel with no field to name; a channel carrying both
///   a `field` and a repeat reference; a facet sort keyed on another
///   channel (the bare-channel form); a nested variable parameter (the
///   top-level host alone carries one); a non-finite number anywhere in
///   the emitted tree (the schema has no JSON spelling for `NaN` /
///   `±Infinity`); and a composition shape the schema rejects: a layer
///   member or a facet's spec that is not a single view or a layer, or a
///   layer / concat / facet / repeat with nothing to compose (see
///   `chart_emit`).
///
/// The declared modifiers are not computed here — a modifier outside its
/// channel's field-definition union is dropped, as the `field` builder's
/// doc states, for example `order`'s sort keeps only the bare ascending /
/// descending arms — and the
/// Vega-Lite runtime evaluates the emitted modifiers at render time. The
/// emitted text
/// is always valid JSON (it is built through `@json` and stringified),
/// so it round-trips through any standards-compliant JSON / Vega-Lite
/// reader.
pub fn format_vega_lite(
  df : @frame.DataFrame,
  chart : Chart,
) -> String raise @types.DataError {
  let obj : Map[String, Json] = Map([])
  obj["$schema"] = Json::string(
    "https://vega.github.io/schema/vega-lite/v6.json",
  )
  chart_emit(chart, df, obj, None)
  let data : Map[String, Json] = Map([])
  data["values"] = Json::array(chart_data_values(df))
  obj["data"] = Json::object(data)
  let tree = Json::object(obj)
  refuse_non_finite_json(tree)
  tree.stringify()
}

///|
/// The schema has no JSON spelling for `NaN` or `±Infinity`; the core
/// encoder renders such a number as a JSON *string*, which lands in a
/// position the schema types as a number and makes the whole spec
/// invalid. Refuse the tree instead, wherever the value sits.
fn refuse_non_finite_json(root : Json) -> Unit raise @types.DataError {
  let stack : Array[Json] = [root]
  for ;; {
    match stack.pop() {
      None => return
      Some(v) =>
        match v {
          Number(n, ..) =>
            if !n.is_finite() {
              raise @types.DataError::InvalidOperation(
                "a chart property carries a non-finite number (NaN or ±Infinity); the Vega-Lite schema has no JSON spelling for it",
              )
            }
          Array(items) =>
            for item in items {
              stack.push(item)
            }
          Object(obj) =>
            for item in obj.values() {
              stack.push(item)
            }
          _ => ()
        }
    }
  }
}

///|
/// The frame as Vega-Lite `data.values`: the shared JSON-records walk
/// (`@io`'s `df_to_json_records` seam, so every other cell convention
/// matches `format_json` exactly), with two chart-specific departures —
/// a `Duration` column's cells leave as their microsecond count and a
/// `Decimal` column's as numbers instead of the strings the records walk
/// writes. Both channels are typed `"quantitative"` (see
/// `format_vega_lite`'s dtype→type rule), and a quantitative scale reads
/// numbers: Vega's temporal has no ISO-duration parser, and a decimal
/// channel would otherwise hand the runtime strings. A non-finite
/// decimal has no JSON-number spelling and leaves as null.
fn chart_data_values(
  df : @frame.DataFrame,
) -> Array[Json] raise @types.DataError {
  let records = @io.df_to_json_records(df)
  let duration_cols : Array[String] = []
  let decimal_cols : Array[String] = []
  for series in df.iter() {
    if series.dtype() is @types.DataType::Duration {
      duration_cols.push(series.name())
    }
    if series.dtype() is @types.DataType::Decimal {
      decimal_cols.push(series.name())
    }
  }
  if duration_cols.length() > 0 {
    // Rebuild each duration column's cells from the series itself — the
    // record holds the ISO spelling, and the count is not derivable
    // from it here. A null cell stays null.
    for col in duration_cols {
      let series = df.get_column(col)
      let len = series.len()
      let micros : Array[Json] = Array::make(len, Json::null())
      for i in 0..<len {
        micros[i] = match series.get(i) {
          Duration(v) => Json::number(v.to_double(), repr=v.to_string())
          _ => Json::null()
        }
      }
      for r in 0..<records.length() {
        // The records walk yields objects only; the `is` keeps the
        // patch total without inventing a fallback for a shape that
        // cannot occur.
        if records[r] is Object(obj) {
          obj[col] = micros[r]
        }
      }
    }
  }
  if decimal_cols.length() > 0 {
    // A decimal cell leaves the records walk as its value string; a
    // quantitative channel needs the number itself. The string spelling
    // rides along as the number's `repr`, so the chart keeps the exact
    // value text where the double is only an approximation.
    for col in decimal_cols {
      let series = df.get_column(col)
      let len = series.len()
      let values : Array[Json] = Array::make(len, Json::null())
      for i in 0..<len {
        values[i] = match series.get(i) {
          Decimal(v) => {
            let d = v.to_double()
            if d.is_nan() || d.is_inf() {
              Json::null()
            } else {
              Json::number(d, repr=v.to_string())
            }
          }
          _ => Json::null()
        }
      }
      for r in 0..<records.length() {
        if records[r] is Object(obj) {
          obj[col] = values[r]
        }
      }
    }
  }
  records
}

///|
/// Where a nested child is being placed — the host decides which of a
/// `ChartSpec`'s chrome keys the child may still carry. `LayerMember` is
/// the schema's `UnitSpec` (a member of a `layer` array): no view-frame
/// chrome at all. `CompositionChild` is the frame-carrying child host
/// (the `spec` of a facet / repeat, a concat member — the schema's
/// `FacetedUnitSpec` / `UnitSpecWithFrame`): the view frame is allowed,
/// the top-level-only chrome is not.
priv enum VegaChildHost {
  LayerMember
  CompositionChild
}

///|
/// Emit one chart into `obj` — a single view's fields, or a composition
/// operator's own shape — without `$schema` and `data`: those belong to
/// the top level alone, so a nested child (a layer member, a facet's
/// spec) reuses this same emission over the shared frame. `host` says
/// which nested shape the chart is being emitted into (`None` is the
/// top level, where every chrome key is legal); a unit child's chrome is
/// filtered against its host's allowed set, and a nested child's
/// selection params drop their `views` key (it exists only on the
/// top-level parameter form).
///
/// The composition hosts validate their own shape here rather than
/// emitting a spec the schema would reject: a `layer` member and a
/// facet's `spec` take a single view or a layer alone (a concat, facet,
/// or repeat cannot nest there), and every composition carries
/// something to compose — a layer or concat with children, a facet with
/// a row or column channel, a repeat with a non-empty field list. Each
/// violation raises `InvalidOperation`, naming the host and the child
/// shape that does not fit it.
fn chart_emit(
  chart : Chart,
  df : @frame.DataFrame,
  obj : Map[String, Json],
  host : VegaChildHost?,
) -> Unit raise @types.DataError {
  match chart {
    Single(spec) => unit_emit(spec, df, obj, host)
    Layer(layer) => {
      require_non_empty("layer", layer.layer.length())
      for child in layer.layer {
        require_layer_host("a layer member", child)
      }
      obj["layer"] = Json::array(
        layer.layer.map(child => chart_child(child, df, LayerMember)),
      )
      put_layer_chrome(layer, obj)
    }
    VConcat(concat) => {
      require_non_empty("vconcat", concat.concat.length())
      obj["vconcat"] = Json::array(
        concat.concat.map(child => chart_child(child, df, CompositionChild)),
      )
      put_concat_chrome(concat, obj, false)
    }
    HConcat(concat) => {
      require_non_empty("hconcat", concat.concat.length())
      obj["hconcat"] = Json::array(
        concat.concat.map(child => chart_child(child, df, CompositionChild)),
      )
      put_concat_chrome(concat, obj, false)
    }
    Concat(concat) => {
      require_non_empty("concat", concat.concat.length())
      obj["concat"] = Json::array(
        concat.concat.map(child => chart_child(child, df, CompositionChild)),
      )
      put_concat_chrome(concat, obj, true)
    }
    Facet(facet) => {
      if facet.row is None && facet.column is None {
        raise @types.DataError::InvalidOperation(
          "a facet needs a row or a column channel to facet on — both are unset, and there is nothing to compose",
        )
      }
      require_layer_host("a facet's spec", facet.spec)
      // The facet's own channels resolve before its spec: the row /
      // column fields name columns of the shared frame, and a missing one
      // raises `ColumnNotFound` ahead of the child.
      let facet_obj : Map[String, Json] = Map([])
      if facet.row is Some(row) {
        facet_obj["row"] = facet_channel_json(row, resolve_facet(df, row))
      }
      if facet.column is Some(column) {
        facet_obj["column"] = facet_channel_json(
          column,
          resolve_facet(df, column),
        )
      }
      obj["facet"] = Json::object(facet_obj)
      obj["spec"] = chart_child(facet.spec, df, CompositionChild)
      put_facet_chrome(facet, obj)
    }
    Repeat(repeat) => {
      if is_empty_list(repeat.row) && is_empty_list(repeat.column) {
        raise @types.DataError::InvalidOperation(
          "a repeat needs a non-empty row or column field list — both are unset or empty, and there is nothing to repeat over",
        )
      }
      let repeat_obj : Map[String, Json] = Map([])
      // The repeat lists name columns of the shared frame — each is
      // resolved the way an encoding channel's field is (a missing one
      // raises `ColumnNotFound`), then escapes like any other field
      // reference: a dotted column repeats on itself, not on a nested
      // path.
      if repeat.row is Some(row) {
        repeat_obj["row"] = repeat_list_json(df, row)
      }
      if repeat.column is Some(column) {
        repeat_obj["column"] = repeat_list_json(df, column)
      }
      obj["repeat"] = Json::object(repeat_obj)
      obj["spec"] = chart_child(repeat.spec, df, CompositionChild)
      put_repeat_chrome(repeat, obj)
    }
  }
}

///|
/// A repeat field list as the schema's array: each name resolved against
/// the frame (a missing one raises `ColumnNotFound` — the repeat sibling
/// of the encoding channels' existence check) and escaped like any other
/// field reference.
fn repeat_list_json(
  df : @frame.DataFrame,
  names : Array[String],
) -> Json raise @types.DataError {
  let out : Array[Json] = []
  for name in names {
    ignore(df.get_column(name))
    out.push(Json::string(escape_vega_field(name)))
  }
  Json::array(out)
}

///|
/// Whether a repeat list carries no fields at all — unset, or empty.
fn is_empty_list(names : Array[String]?) -> Bool {
  match names {
    Some(list) => list.length() == 0
    None => true
  }
}

///|
/// Refuse an empty composition array loudly — a layer or concat with no
/// children has nothing to compose, and the emitted spec would be one
/// the schema's minItems rejects.
fn require_non_empty(
  host : String,
  length : Int32,
) -> Unit raise @types.DataError {
  if length == 0 {
    raise @types.DataError::InvalidOperation(
      "the \{host} array is empty — a composition needs at least one child chart",
    )
  }
}

///|
/// The composition hosts whose child is a single view or a layer alone
/// (the schema's `LayerAndUnitSpec`): a `layer` member and a facet's
/// `spec`. A concat, facet, or repeat child there raises
/// `InvalidOperation`, naming the host and the shape that does not fit.
fn require_layer_host(
  host : String,
  child : Chart,
) -> Unit raise @types.DataError {
  match child {
    Single(_) | Layer(_) => ()
    VConcat(_) =>
      raise @types.DataError::InvalidOperation(
        "\{host} must be a single view or a layer; a vertical concat cannot nest there (the schema's LayerAndUnitSpec takes a unit or layer spec alone)",
      )
    HConcat(_) =>
      raise @types.DataError::InvalidOperation(
        "\{host} must be a single view or a layer; a horizontal concat cannot nest there (the schema's LayerAndUnitSpec takes a unit or layer spec alone)",
      )
    Concat(_) =>
      raise @types.DataError::InvalidOperation(
        "\{host} must be a single view or a layer; a wrapped concat cannot nest there (the schema's LayerAndUnitSpec takes a unit or layer spec alone)",
      )
    Facet(_) =>
      raise @types.DataError::InvalidOperation(
        "\{host} must be a single view or a layer; a facet cannot nest there (the schema's LayerAndUnitSpec takes a unit or layer spec alone)",
      )
    Repeat(_) =>
      raise @types.DataError::InvalidOperation(
        "\{host} must be a single view or a layer; a repeat cannot nest there (the schema's LayerAndUnitSpec takes a unit or layer spec alone)",
      )
  }
}

///|
/// One nested child as a JSON object — the same emission as the top
/// level, minus the `$schema` / `data` that belong there alone and the
/// chrome its host does not carry.
fn chart_child(
  chart : Chart,
  df : @frame.DataFrame,
  host : VegaChildHost,
) -> Json raise @types.DataError {
  let obj : Map[String, Json] = Map([])
  chart_emit(chart, df, obj, Some(host))
  Json::object(obj)
}

///|
/// The layer spec's chrome: the title block, the names, the view size
/// and background, the projection, and the resolve block.
fn put_layer_chrome(layer : VegaLayer, obj : Map[String, Json]) -> Unit {
  if layer.name is Some(name) {
    obj["name"] = Json::string(name)
  }
  if layer.description is Some(description) {
    obj["description"] = Json::string(description)
  }
  if layer.title is Some(title) {
    obj["title"] = vega_title_emit_json(title)
  }
  if layer.width is Some(width) {
    obj["width"] = extent_json(width)
  }
  if layer.height is Some(height) {
    obj["height"] = extent_json(height)
  }
  if layer.view is Some(view) {
    obj["view"] = vega_view_background_emit_json(view)
  }
  if layer.projection is Some(projection) {
    obj["projection"] = vega_projection_emit_json(projection)
  }
  if layer.resolve is Some(resolve) {
    obj["resolve"] = vega_resolve_emit_json(resolve)
  }
  if layer.transform is Some(transforms) {
    obj["transform"] = vega_transforms_emit_json(transforms)
  }
}

///|
/// The concat family's chrome and layout: bounds, centering, and
/// spacing for all three; the alignment and wrap column count only for
/// the wrapped `Concat` (a vertical / horizontal concat's direction
/// fixes those); the title block, names, and resolve for all.
fn put_concat_chrome(
  concat : VegaConcat,
  obj : Map[String, Json],
  wrapped : Bool,
) -> Unit {
  if concat.bounds is Some(bounds) {
    obj["bounds"] = Json::string(vega_bounds_string(bounds))
  }
  if concat.center is Some(center) {
    obj["center"] = vega_center_emit_json(center)
  }
  if concat.spacing is Some(spacing) {
    obj["spacing"] = vega_spacing_emit_json(spacing)
  }
  if wrapped && concat.align is Some(align) {
    obj["align"] = vega_align_mode_emit_json(align)
  }
  if wrapped && concat.columns is Some(columns) {
    obj["columns"] = Json::number(columns)
  }
  if concat.name is Some(name) {
    obj["name"] = Json::string(name)
  }
  if concat.description is Some(description) {
    obj["description"] = Json::string(description)
  }
  if concat.title is Some(title) {
    obj["title"] = vega_title_emit_json(title)
  }
  if concat.resolve is Some(resolve) {
    obj["resolve"] = vega_resolve_emit_json(resolve)
  }
  if concat.transform is Some(transforms) {
    obj["transform"] = vega_transforms_emit_json(transforms)
  }
}

///|
/// The facet / repeat shared chrome and layout: alignment, bounds,
/// centering, spacing, the wrap column count, the title block, the names,
/// the resolve block, and the transform pipeline — the ten fields both
/// compositions carry, emitted under their schema keys in one place. A facet
/// and a repeat pass their
/// own fields here; the emission order is written once.
fn put_composition_chrome(
  obj : Map[String, Json],
  align : VegaAlignMode?,
  bounds : VegaBounds?,
  center : VegaCenter?,
  spacing : VegaSpacing?,
  columns : Double?,
  name : String?,
  description : String?,
  title : VegaTitle?,
  resolve : VegaResolve?,
  transform : Array[VegaTransform]?,
) -> Unit {
  if align is Some(align) {
    obj["align"] = vega_align_mode_emit_json(align)
  }
  if bounds is Some(bounds) {
    obj["bounds"] = Json::string(vega_bounds_string(bounds))
  }
  if center is Some(center) {
    obj["center"] = vega_center_emit_json(center)
  }
  if spacing is Some(spacing) {
    obj["spacing"] = vega_spacing_emit_json(spacing)
  }
  if columns is Some(columns) {
    obj["columns"] = Json::number(columns)
  }
  if name is Some(name) {
    obj["name"] = Json::string(name)
  }
  if description is Some(description) {
    obj["description"] = Json::string(description)
  }
  if title is Some(title) {
    obj["title"] = vega_title_emit_json(title)
  }
  if resolve is Some(resolve) {
    obj["resolve"] = vega_resolve_emit_json(resolve)
  }
  if transform is Some(transforms) {
    obj["transform"] = vega_transforms_emit_json(transforms)
  }
}

///|
/// The facet spec's chrome and layout — the shared composition chrome
/// over the facet's own fields.
fn put_facet_chrome(facet : VegaFacet, obj : Map[String, Json]) -> Unit {
  put_composition_chrome(
    obj,
    facet.align,
    facet.bounds,
    facet.center,
    facet.spacing,
    facet.columns,
    facet.name,
    facet.description,
    facet.title,
    facet.resolve,
    facet.transform,
  )
}

///|
/// The repeat spec's chrome and layout — the shared composition chrome
/// over the repeat's own fields (the same set a facet carries).
fn put_repeat_chrome(repeat : VegaRepeat, obj : Map[String, Json]) -> Unit {
  put_composition_chrome(
    obj,
    repeat.align,
    repeat.bounds,
    repeat.center,
    repeat.spacing,
    repeat.columns,
    repeat.name,
    repeat.description,
    repeat.title,
    repeat.resolve,
    repeat.transform,
  )
}

///|
/// Resolve a facet channel's column against the frame — the facet
/// sibling of the encoding channels' existence check: a non-count
/// channel's field is read for its dtype (a count aggregate needs no
/// column), and a missing name raises `ColumnNotFound`.
fn resolve_facet(
  df : @frame.DataFrame,
  channel : VegaFacetChannel,
) -> @types.DataType? raise @types.DataError {
  if channel.aggregate is Some(Count) {
    None
  } else {
    match channel.field {
      Some(name) => Some(df.get_column(name).dtype())
      None => None
    }
  }
}

///|
/// One facet channel's JSON: the emitted field definition plus its
/// `type`, which a facet channel carries like any encoding channel —
/// inferred from the column dtype through the shared dtype→type rule, or
/// overridden within the schema's `FacetFieldDef` type union
/// (`StandardType`, so a `Geojson` override raises `InvalidOperation`); a
/// count facet channel
/// carries no `type`. The field name is escaped the way an encoding
/// channel's is (`escape_vega_field`), so a column literally named
/// `a.b` facets on `a.b` and not on a nested path. The facet host has
/// no bare-channel sort form, so `ByChannel` raises `InvalidOperation`
/// here rather than emitting a string the schema's `FacetFieldDef.sort`
/// would reject; its `bin` arm has no `"binned"` marker (the same union
/// the `time` channel carries), so a `Binned` is dropped, and an
/// aggregate emits the schema's object forms for the arg extrema and the
/// exponential pair exactly as an encoding channel does.
fn facet_channel_json(
  channel : VegaFacetChannel,
  dtype : @types.DataType?,
) -> Json raise @types.DataError {
  let ch : Map[String, Json] = Map([])
  match channel.field {
    Some(field) =>
      match dtype {
        Some(d) => {
          ch["field"] = Json::string(escape_vega_field(field))
          // The type rides directly after the field, as in an encoding
          // channel: inferred from the column dtype, or overridden; a
          // count facet channel carries neither — `resolve_facet`
          // hands back no dtype for one, so this arm is the
          // present-field case alone.
          let inferred : String = match channel.type_override {
            Some(t) =>
              if t is Geojson {
                raise @types.DataError::InvalidOperation(
                  "a facet channel's type is the schema's StandardType (quantitative / nominal / ordinal / temporal); geojson belongs to a shape encoding channel",
                )
              } else {
                vega_type_string(t)
              }
            None => vega_type_of_dtype(d)
          }
          ch["type"] = Json::string(inferred)
        }
        None => ()
      }
    None => ()
  }
  if channel.aggregate is Some(op) {
    // The same `Aggregate` union an encoding channel carries, so the arg
    // extrema and the exponential pair take their object forms.
    ch["aggregate"] = channel_aggregate_json(op, channel.field)
  }
  if channel.bin is Some(bin) && bin_fits_channel("facet", bin) {
    ch["bin"] = bin_json(bin)
  }
  if channel.time_unit is Some(unit) {
    ch["timeUnit"] = Json::string(time_unit_string(unit))
  }
  if channel.sort is Some(sort) {
    match sort {
      ByChannel(_, _) =>
        raise @types.DataError::InvalidOperation(
          "a facet channel's sort cannot key on another channel (the schema's FacetFieldDef.sort has no bare-channel form); sort by a field or an explicit order instead",
        )
      Ascending | Descending | ByField(_, _) | Values(_) | Off =>
        ch["sort"] = sort_json(sort)
    }
  }
  if channel.title is Some(title) {
    ch["title"] = Json::string(title)
  }
  if channel.band_position is Some(band) {
    ch["bandPosition"] = Json::number(band)
  }
  if channel.header is Some(header) {
    ch["header"] = vega_header_emit_json(header)
  }
  Json::object(ch)
}

///|
/// A single view's own fields: the chrome (`name`, `description`,
/// `title`, `autosize`, `background`, `padding`, `width`, `height`,
/// `view`, `projection`), the `mark`, and the `encoding` with its
/// channels resolved in the fixed order — everything but `$schema` and
/// `data`, which belong to the top level. A nested child (`host` set)
/// keeps only the chrome its host carries: `autosize`, `background`,
/// `padding`, `config`, and `usermeta` exist on the top-level specs
/// alone, and a `layer` member (the schema's `UnitSpec`) carries no
/// `width` / `height` / `view` either — the layer itself sizes the
/// shared frame. `name`, `description`, `title`, `projection`,
/// `transform`, and selection `params` are legal at every host; a
/// variable parameter is top-level only (a nested host's `params` items
/// are `SelectionParameter`), and the emitter refuses one there.
fn unit_emit(
  spec : ChartSpec,
  df : @frame.DataFrame,
  obj : Map[String, Json],
  host : VegaChildHost?,
) -> Unit raise @types.DataError {
  if spec.name is Some(name) {
    obj["name"] = Json::string(name)
  }
  if spec.description is Some(description) {
    obj["description"] = Json::string(description)
  }
  if spec.title is Some(title) {
    obj["title"] = vega_title_emit_json(title)
  }
  if host is None {
    // The top-level-only chrome: no nested host the schema defines
    // carries these keys.
    if spec.autosize is Some(autosize) {
      obj["autosize"] = autosize_json(autosize)
    }
    if spec.background is Some(background) {
      obj["background"] = Json::string(background)
    }
    if spec.padding is Some(padding) {
      obj["padding"] = padding_json(padding)
    }
    if spec.config is Some(config) {
      obj["config"] = vega_config_emit_json(config)
    }
    if spec.usermeta is Some(usermeta) {
      obj["usermeta"] = usermeta
    }
  }
  if host is None || host is Some(CompositionChild) {
    // The view frame: a facet / repeat / concat child sizes itself; a
    // layer member shares its parent's frame and carries none of it.
    if spec.width is Some(width) {
      obj["width"] = extent_json(width)
    }
    if spec.height is Some(height) {
      obj["height"] = extent_json(height)
    }
    if spec.view is Some(view) {
      obj["view"] = vega_view_background_emit_json(view)
    }
  }
  if spec.projection is Some(projection) {
    obj["projection"] = vega_projection_emit_json(projection)
  }
  if spec.transform is Some(transforms) {
    obj["transform"] = vega_transforms_emit_json(transforms)
  }
  if spec.params is Some(params) {
    // A nested child's selection params carry no `views` key — it exists
    // only on the top-level parameter form.
    obj["params"] = vega_params_emit_json(params, host is Some(_))
  }
  // The Vega-Lite `mark` string for the chart kind.
  obj["mark"] = Json::string(mark_string(spec.kind))
  // Resolve the channels in the fixed order the `ChartSpec` doc states,
  // so a missing column raises `ColumnNotFound` in that order.
  // `channel_dtype` doubles as the existence check and the dtype source
  // for Vega-Lite's field-`type` inference; a count, constant, or datum
  // channel reads no column.
  let encoding : Map[String, Json] = Map([])
  put_channel(encoding, "x", df, spec.x)
  put_channel(encoding, "y", df, spec.y)
  put_channel(encoding, "x2", df, spec.x2)
  put_channel(encoding, "y2", df, spec.y2)
  put_channel(encoding, "xError", df, spec.x_error)
  put_channel(encoding, "xError2", df, spec.x_error2)
  put_channel(encoding, "yError", df, spec.y_error)
  put_channel(encoding, "yError2", df, spec.y_error2)
  put_channel(encoding, "xOffset", df, spec.x_offset)
  put_channel(encoding, "yOffset", df, spec.y_offset)
  put_channel(encoding, "longitude", df, spec.longitude)
  put_channel(encoding, "longitude2", df, spec.longitude2)
  put_channel(encoding, "latitude", df, spec.latitude)
  put_channel(encoding, "latitude2", df, spec.latitude2)
  put_channel(encoding, "theta", df, spec.theta)
  put_channel(encoding, "theta2", df, spec.theta2)
  put_channel(encoding, "radius", df, spec.radius)
  put_channel(encoding, "radius2", df, spec.radius2)
  put_channel(encoding, "color", df, spec.color)
  put_channel(encoding, "fill", df, spec.fill)
  put_channel(encoding, "stroke", df, spec.stroke)
  put_channel(encoding, "opacity", df, spec.opacity)
  put_channel(encoding, "fillOpacity", df, spec.fill_opacity)
  put_channel(encoding, "strokeOpacity", df, spec.stroke_opacity)
  put_channel(encoding, "strokeWidth", df, spec.stroke_width)
  put_channel(encoding, "strokeDash", df, spec.stroke_dash)
  put_channel(encoding, "size", df, spec.size)
  put_channel(encoding, "shape", df, spec.shape)
  put_channel(encoding, "angle", df, spec.angle)
  put_channel(encoding, "time", df, spec.time)
  put_channel(encoding, "text", df, spec.text)
  put_channel(encoding, "tooltip", df, spec.tooltip)
  put_channel(encoding, "href", df, spec.href)
  put_channel(encoding, "url", df, spec.url)
  put_channel(encoding, "description", df, spec.description_channel)
  put_channel(encoding, "key", df, spec.key)
  put_channel(encoding, "detail", df, spec.detail)
  put_channel(encoding, "order", df, spec.order)
  obj["encoding"] = Json::object(encoding)
}

///|
/// Write a Vega-Lite v6 spec for `df` / `chart` to `path`. Mirrors
/// `write_json`: a `ColumnNotFound` from `format_vega_lite` (a spec
/// column absent from `df`) propagates unchanged, a filesystem failure
/// surfaces as `raise IoError(message)`, and content holding an unpaired
/// UTF-16 surrogate is refused with `raise InvalidOperation`.
pub fn write_vega_lite(
  path : String,
  df : @frame.DataFrame,
  chart : Chart,
) -> Unit raise @types.DataError {
  let content = format_vega_lite(df, chart)
  @io.write_text(path, content)
}
