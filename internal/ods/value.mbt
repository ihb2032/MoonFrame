// The values a cell's attributes spell: a number by the XML Schema double
// lexical space; a date, a date with a clock, and a UTC offset turned into
// a day count or a count of microseconds; a duration and a clock reading
// turned into a count of microseconds. Every one that does not parse
// refuses, naming the attribute and its byte.

///|
/// An attribute of the element being read, as a message needs it: its
/// name, its value as spelled, and the byte of content.xml it starts at.
priv struct Attr {
  name : String
  value : String
  byte : Int32
}

///|
/// The refusal for an attribute that does not spell what it should:
/// `ParseError` naming the attribute, its byte and — cut to 32 characters
/// when longer — its value.
fn Attr::refusal(self : Attr, wrong : String) -> @types.DataError {
  bad(
    "ods: content.xml byte \{self.byte}: the \{self.name} attribute \"\{cut(self.value, 32)}\" \{wrong}",
  )
}

///|
/// A string cut to its first `most` characters.
fn cut(text : String, most : Int32) -> String {
  let kept = StringBuilder()
  let mut count = 0
  for c in text {
    if count >= most {
      break
    }
    kept.write_char(c)
    count += 1
  }
  kept.to_string()
}

///|
/// The number an `office:value` attribute spells — the XML Schema double
/// lexical space: an optional sign; digits with an optional fraction, or
/// a fraction alone; an optional exponent — or exactly `INF`, `-INF` or
/// `NaN`. Whitespace around the number is not part of it. Anything else is
/// not a number, and so is a finite spelling too large for a double.
fn parse_number(text : String, attr : Attr) -> Double raise @types.DataError {
  let trimmed = text.trim()
  if trimmed == "INF" {
    return @double.infinity
  }
  if trimmed == "-INF" {
    return @double.neg_infinity
  }
  if trimmed == "NaN" {
    return @double.not_a_number
  }
  let units = trimmed.code_units()
  let length = units.length()
  let mut i = 0
  if i < length && (unit(units, i) == 0x2B || unit(units, i) == 0x2D) {
    i += 1
  }
  let from = i
  i = digits_end(units, i)
  let whole = i - from
  let mut fraction = 0
  if i < length && unit(units, i) == 0x2E {
    i += 1
    let from = i
    i = digits_end(units, i)
    fraction = i - from
  }
  if whole == 0 && fraction == 0 {
    raise attr.refusal("is not a number")
  }
  if i < length && (unit(units, i) == 0x65 || unit(units, i) == 0x45) {
    i += 1
    if i < length && (unit(units, i) == 0x2B || unit(units, i) == 0x2D) {
      i += 1
    }
    let from = i
    i = digits_end(units, i)
    if i == from {
      raise attr.refusal("is not a number")
    }
  }
  if i != length {
    raise attr.refusal("is not a number")
  }
  // The spelling is one the format defines; the parser does the rounding,
  // and refuses a finite magnitude no double holds.
  let parsed : Result[Double, _] = Ok(@string.parse_double(trimmed)) catch {
    _ => Err(())
  }
  match parsed {
    Ok(number) => number
    Err(_) => raise attr.refusal("is not a number")
  }
}

///|
/// A trimmed attribute value, read one ASCII code unit at a time.
priv struct Cursor {
  units : ArrayView[UInt16]
  mut at : Int32
}

///|
/// A cursor over an attribute's value with the whitespace around it cut.
fn cursor(text : String) -> Cursor {
  Cursor::{ units: text.trim().code_units(), at: 0, }
}

///|
/// The code unit at `at` as a number, or -1 past the end.
fn unit(units : ArrayView[UInt16], at : Int32) -> Int32 {
  if at < units.length() {
    units[at].to_int()
  } else {
    -1
  }
}

///|
/// Whether a code unit is an ASCII digit.
fn is_digit(code : Int32) -> Bool {
  code >= 0x30 && code <= 0x39
}

///|
/// Where the run of digits from `from` ends.
fn digits_end(units : ArrayView[UInt16], from : Int32) -> Int32 {
  let mut i = from
  while i < units.length() && is_digit(units[i].to_int()) {
    i += 1
  }
  i
}

///|
/// The code unit the cursor is at, or -1 past the end.
fn Cursor::peek(self : Cursor) -> Int32 {
  unit(self.units, self.at)
}

///|
/// Whether the cursor is at a character, and passes it when it is.
fn Cursor::eat(self : Cursor, code : Int32) -> Bool {
  if self.peek() == code {
    self.at += 1
    true
  } else {
    false
  }
}

///|
/// A run of digits as a count; nothing when none follows or more than
/// eighteen do, so a count never overflows what carries it.
fn Cursor::count(self : Cursor) -> Int64? {
  let end = digits_end(self.units, self.at)
  if end == self.at || end - self.at > 18 {
    return None
  }
  let mut value = 0L
  for i in self.at..<end {
    value = value * 10L + (self.units[i].to_int() - 0x30).to_int64()
  }
  self.at = end
  Some(value)
}

///|
/// The fraction of a second a run of digits spells, in microseconds: the
/// first six digits, the rest dropped; nothing when no digit follows.
fn Cursor::fraction(self : Cursor) -> Int64? {
  let end = digits_end(self.units, self.at)
  if end == self.at {
    return None
  }
  let mut micros = 0L
  let from = self.at
  let taken = if end - from < 6 { end - from } else { 6 }
  for i in from..<(from + taken) {
    micros = micros * 10L + (self.units[i].to_int() - 0x30).to_int64()
  }
  for _ in taken..<6 {
    micros = micros * 10L
  }
  self.at = end
  Some(micros)
}

///|
/// Whether the cursor has passed every code unit.
fn Cursor::done(self : Cursor) -> Bool {
  self.at >= self.units.length()
}

///|
/// The micros in a day.
const DAY_MICROS : Int64 = 86400000000L

///|
/// The largest count of microseconds a time value can hold.
const MOST_MICROS : Int64 = 9223372036854775807L

///|
/// Whether `t` starts with the ODS date's extended `YYYY-MM-DD`: four year
/// digits, the two dashes, and the month and day two digits each. The
/// shared parser also reads the basic form and expanded years; the format's
/// lexical space has only this shape, so it is checked first.
fn date_shape(t : String) -> Bool {
  if t.length() < 10 {
    return false
  }
  for i in 0..<10 {
    let c = t[i]
    if i == 4 || i == 7 {
      if c != '-' {
        return false
      }
    } else if c < '0' || c > '9' {
      return false
    }
  }
  true
}

///|
/// The clock text with its parts the way the shared parser spells them: a
/// one-digit hour padded, and a missing seconds field added as `:00`. The
/// format's own grammar is hours (one or two digits), minutes and seconds
/// (two digits each), and a fraction of one or more digits; anything else
/// is not a clock reading.
fn clock_prefix(t : String, from : Int32) -> (String, Int32)? {
  let units = t.code_units()
  let length = units.length()
  let mut at = from
  let start = at
  while at < length && at - start < 2 && is_digit(unit(units, at)) {
    at = at + 1
  }
  if at == start || at >= length || unit(units, at) != 0x3A {
    return None
  }
  let hour = if at - start == 1 {
    unit(units, start) - 0x30
  } else {
    (unit(units, start) - 0x30) * 10 + (unit(units, start + 1) - 0x30)
  }
  if hour > 23 {
    return None
  }
  let hour_text = if at - start == 1 {
    "0\{t[start:at].to_owned()}"
  } else {
    t[start:at].to_owned()
  }
  at = at + 1
  if at + 2 > length ||
    !is_digit(unit(units, at)) ||
    !is_digit(unit(units, at + 1)) {
    return None
  }
  let minutes = (unit(units, at) - 0x30) * 10 + (unit(units, at + 1) - 0x30)
  if minutes > 59 {
    return None
  }
  let minutes_text = t[at:at + 2].to_owned()
  at = at + 2
  let mut seconds_text : String = "00"
  let mut fraction = ""
  if at < length && unit(units, at) == 0x3A {
    at = at + 1
    if at + 2 > length ||
      !is_digit(unit(units, at)) ||
      !is_digit(unit(units, at + 1)) {
      return None
    }
    let seconds = (unit(units, at) - 0x30) * 10 + (unit(units, at + 1) - 0x30)
    if seconds > 59 {
      return None
    }
    seconds_text = t[at:at + 2].to_owned()
    at = at + 2
    if at < length && unit(units, at) == 0x2E {
      at = at + 1
      let begin = at
      while at < length && is_digit(unit(units, at)) {
        at = at + 1
      }
      if at == begin {
        return None
      }
      fraction = "." + t[begin:at].to_owned()
    }
  }
  Some(("\{hour_text}:\{minutes_text}:\{seconds_text}\{fraction}", at))
}

///|
/// Whether `zone` is the ODS date's offset — `Z`, `z`, or a sign, two
/// hour digits, a colon and two minute digits — or empty (no offset). The
/// shared parser also reads the basic offset spelling; the format's
/// lexical space has only the colon form.
fn zone_shape(zone : String) -> Bool {
  if zone.length() == 0 {
    return true
  }
  if zone.length() == 1 {
    return zone[0] == 'Z' || zone[0] == 'z'
  }
  if zone.length() != 6 {
    return false
  }
  if zone[0] != '+' && zone[0] != '-' {
    return false
  }
  let units = zone.code_units()
  if !is_digit(unit(units, 1)) ||
    !is_digit(unit(units, 2)) ||
    unit(units, 3) != 0x3A ||
    !is_digit(unit(units, 4)) ||
    !is_digit(unit(units, 5)) {
    return false
  }
  let hours = (unit(units, 1) - 0x30) * 10 + (unit(units, 2) - 0x30)
  let minutes = (unit(units, 4) - 0x30) * 10 + (unit(units, 5) - 0x30)
  hours <= 23 && minutes <= 59
}

///|
/// The value an `office:date-value` attribute spells: a calendar date —
/// four digits of year, a month and a day of the proleptic Gregorian
/// calendar — or that date with a clock after a `T`, a `t` or a space; and
/// last a UTC offset optionally — `Z`, or hours and minutes from it. A
/// fraction's digits past the sixth are dropped. A date with no offset and
/// either no clock or a zero microsecond clock (midnight / sub-microsecond
/// fraction only) is a `Day`; every other is the `Instant` it names.
fn parse_date(text : String, attr : Attr) -> OdsValue raise @types.DataError {
  let wrong = attr.refusal("is not a date")
  let t = text.trim().to_owned()
  if !date_shape(t) {
    raise wrong
  }
  let date = t[0:10].to_owned()
  let rest = t[10:t.length()].to_owned()
  let normalized = if rest.length() == 0 {
    date
  } else if rest[0] == 'Z' || rest[0] == 'z' || rest[0] == '+' || rest[0] == '-' {
    // A date carrying a zone but no clock is midnight where that zone runs.
    if !zone_shape(rest) {
      raise wrong
    }
    "\{date}T00:00:00\{rest}"
  } else if rest[0] == 'T' || rest[0] == 't' || rest[0] == ' ' {
    match clock_prefix(t, 11) {
      Some((clock, end)) => {
        let zone = t[end:t.length()].to_owned()
        if !zone_shape(zone) {
          raise wrong
        }
        "\{date}T\{clock}\{zone}"
      }
      None => raise wrong
    }
  } else {
    raise wrong
  }
  let moment = @moondate.parse(normalized) catch { _ => raise wrong }
  ods_value_of(moment, wrong)
}

///|
/// The value a date attribute's moment names: a `Day` when no clock — or
/// only a sub-microsecond fraction — is present, the `Instant` otherwise.
/// A clock alone is not a date value: the shape check refuses it before
/// the parser could return one, and this arm keeps the refusal.
fn ods_value_of(
  moment : @moondate.Moment,
  wrong : @types.DataError,
) -> OdsValue raise @types.DataError {
  match moment {
    @moondate.Moment::Day(date~) => OdsValue::Day(date.days().to_int64())
    @moondate.Moment::Plain(date~, time~) => {
      let micros = time.nanos() / 1000L
      if micros == 0L {
        OdsValue::Day(date.days().to_int64())
      } else {
        OdsValue::Instant(date.days().to_int64() * DAY_MICROS + micros)
      }
    }
    @moondate.Moment::Zoned(date~, time~, zone~) =>
      OdsValue::Instant(
        date.days().to_int64() * DAY_MICROS +
        time.nanos() / 1000L -
        zone.nanos() / 1000L,
      )
    @moondate.Moment::Clock(_) => raise wrong
  }
}

///|
/// The value an `office:time-value` attribute spells: a duration since
/// midnight — `P`, days optionally, then `T` and hours, minutes and
/// seconds optionally, in that order and at least one of them when `T` is
/// written; at least one part altogether. Seconds take a fraction, the
/// digits past the sixth dropped. No sign, and no years, months or weeks:
/// a time of day has none. A count of microseconds no 64-bit integer holds
/// is not a time value.
fn parse_duration(text : String, attr : Attr) -> Int64 raise @types.DataError {
  let c = cursor(text)
  if !c.eat(0x50) {
    raise attr.refusal("is not a time value")
  }
  let mut total = 0L
  let mut any = false
  if is_digit(c.peek()) {
    // Days: a count, then `D`.
    let days = match c.count() {
      Some(days) => days
      None => raise attr.refusal("is not a time value")
    }
    if !c.eat(0x44) {
      raise attr.refusal("is not a time value")
    }
    total = scaled(total, days, DAY_MICROS, attr)
    any = true
  }
  if c.eat(0x54) {
    // A count and its unit, hours then minutes then seconds — each left
    // out, none repeated and none out of order — the seconds alone taking
    // a fraction.
    let mut stage = 0
    while is_digit(c.peek()) || c.peek() == 0x2E {
      let count = if is_digit(c.peek()) {
        match c.count() {
          Some(count) => count
          None => raise attr.refusal("is not a time value")
        }
      } else {
        0L
      }
      let fraction = if c.eat(0x2E) {
        match c.fraction() {
          Some(fraction) => Some(fraction)
          None => raise attr.refusal("is not a time value")
        }
      } else {
        None
      }
      let unit = c.peek()
      if unit == 0x48 && stage == 0 && fraction is None {
        total = scaled(total, count, 3600000000L, attr)
        stage = 1
      } else if unit == 0x4D && stage < 2 && fraction is None {
        total = scaled(total, count, 60000000L, attr)
        stage = 2
      } else if unit == 0x53 {
        total = scaled(total, count, 1000000L, attr)
        if fraction is Some(fraction) {
          total = added(total, fraction, attr)
        }
        stage = 3
      } else {
        raise attr.refusal("is not a time value")
      }
      c.at += 1
      any = true
      if stage == 3 {
        break
      }
    }
    if stage == 0 {
      raise attr.refusal("is not a time value")
    }
  }
  if !any || !c.done() {
    raise attr.refusal("is not a time value")
  }
  total
}

///|
/// `total` with `count` units of `unit` microseconds added, refusing a
/// count that would carry the sum past what a 64-bit integer holds.
fn scaled(
  total : Int64,
  count : Int64,
  unit : Int64,
  attr : Attr,
) -> Int64 raise @types.DataError {
  if count > (MOST_MICROS - total) / unit {
    raise attr.refusal("is not a time value")
  }
  total + count * unit
}

///|
/// `total` with `more` added, refusing a sum a 64-bit integer cannot hold.
fn added(
  total : Int64,
  more : Int64,
  attr : Attr,
) -> Int64 raise @types.DataError {
  if more > MOST_MICROS - total {
    raise attr.refusal("is not a time value")
  }
  total + more
}

///|
/// The time a cell's text spells when the cell carries no time value: a
/// clock reading — hours, a colon and minutes, then seconds and a fraction
/// optionally — with the whitespace around it not part of the reading.
/// Anything else refuses, naming the cell's byte and its text.
fn parse_clock_text(
  text : String,
  byte : Int32,
) -> Int64 raise @types.DataError {
  let wrong = "ods: content.xml byte \{byte}: the text of a time cell, \"\{cut(text, 32)}\", is not a clock reading"
  let t = text.trim().to_owned()
  let normalized = match clock_prefix(t, 0) {
    Some((clock, end)) => {
      if end != t.length() {
        raise bad(wrong)
      }
      clock
    }
    None => raise bad(wrong)
  }
  let parsed = Ok(@moondate.parse(normalized)) catch { e => Err(e) }
  clock_micros_of(parsed, wrong)
}

///|
/// The micros a time cell's parsed moment names: a clock reading. A refused
/// parse or a moment of another shape is not one — the shape check above
/// rules both out, and the arms keep the refusal explicit.
fn clock_micros_of(
  parsed : Result[@moondate.Moment, @moondate.Refused],
  wrong : String,
) -> Int64 raise @types.DataError {
  let moment = match parsed {
    Ok(m) => m
    Err(_) => raise bad(wrong)
  }
  match moment {
    @moondate.Moment::Clock(time~) => time.nanos() / 1000L
    _ => raise bad(wrong)
  }
}
