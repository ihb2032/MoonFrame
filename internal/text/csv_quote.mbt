// The strict CSV quote grammar check over bit-parallel block masks. The
// validator rejects the three malformed quote shapes RFC-4180 disallows —
// a quote inside an unquoted field, non-separator text after a closing
// quote, and an unterminated quoted field — while keeping the tokeniser's
// (NyaCSV's) lenient repair out of this pass. Per block of Q_BITS code
// units, one mask pass finds quotes, the delimiter, CR and LF; ordinary
// character runs are skipped in O(1), and only the special positions walk
// the record state machine.

///|
/// Which strict CSV quote rule a malformed text broke: a quote inside an
/// unquoted field, a character after a closing quote that is neither the
/// delimiter nor a line break, or a quoted field left open at the end.
#derive(Eq, Debug)
pub(all) enum CsvQuoteFault {
  QuoteInUnquoted
  AfterQuote
  Unterminated
}

///|
priv enum CsvScanState {
  FieldStart
  Unquoted
  Quoted
  AfterQuote
}

///|
/// Validate `text`'s CSV quoting grammar under the given delimiter and
/// header mode, returning the first fault and its 1-based data row (or 1 for
/// a fault in the pending header record). Blank records (`skip_empty_lines`)
/// neither advance the row number nor start a record; CRLF counts as one
/// record end. `None` when the quoting is well-formed.
pub fn csv_quote_check(
  text : StringView,
  delimiter_code : Int32,
  has_header : Bool,
) -> (CsvQuoteFault, Int32)? {
  let units = text.code_units()
  let n = units.length()
  let mut state = CsvScanState::FieldStart
  let mut data_row = 0
  let mut header_pending = has_header
  let mut record_started = false
  let mut prev_cr = false
  let mut base = 0
  while base < n {
    let m = if n - base < Q_BITS { n - base } else { Q_BITS }
    let mut quotes = Q_ZERO
    let mut delims = Q_ZERO
    let mut crs = Q_ZERO
    let mut lfs = Q_ZERO
    let mut bit = Q_ONE
    for j in 0..<m {
      let u = units.unsafe_get(base + j).to_int()
      if u == 0x22 {
        quotes = quotes | bit
      } else if u == delimiter_code {
        delims = delims | bit
      } else if u == 0x0D {
        crs = crs | bit
      } else if u == 0x0A {
        lfs = lfs | bit
      }
      bit = bit << 1
    }
    let mut events = quotes | delims | crs | lfs
    let mut cursor = 0
    while events != Q_ZERO {
      let p = events.ctz()
      events = events & (Q_ONE << p).lnot()
      if p > cursor {
        // An ordinary (non-special) character run between events.
        match state {
          CsvScanState::AfterQuote =>
            return Some(
              (
                CsvQuoteFault::AfterQuote,
                if header_pending {
                  1
                } else {
                  data_row + 1
                },
              ),
            )
          CsvScanState::Quoted => ()
          CsvScanState::FieldStart => {
            state = CsvScanState::Unquoted
            record_started = true
            prev_cr = false
          }
          CsvScanState::Unquoted => {
            record_started = true
            prev_cr = false
          }
        }
      }
      cursor = p + 1
      let ev_bit = Q_ONE << p
      let quoted_before = state is CsvScanState::Quoted
      let is_quote = (quotes & ev_bit) != Q_ZERO
      let is_cr = (crs & ev_bit) != Q_ZERO
      let is_lf = (lfs & ev_bit) != Q_ZERO
      match state {
        CsvScanState::FieldStart =>
          state = if is_quote {
            CsvScanState::Quoted
          } else {
            CsvScanState::FieldStart
          }
        CsvScanState::Unquoted =>
          if is_quote {
            return Some(
              (
                CsvQuoteFault::QuoteInUnquoted,
                if header_pending {
                  1
                } else {
                  data_row + 1
                },
              ),
            )
          } else {
            state = CsvScanState::FieldStart
          }
        CsvScanState::Quoted =>
          state = if is_quote {
            CsvScanState::AfterQuote
          } else {
            CsvScanState::Quoted
          }
        CsvScanState::AfterQuote =>
          state = if is_quote {
            CsvScanState::Quoted
          } else {
            CsvScanState::FieldStart
          }
      }
      if !quoted_before {
        let ends_record = is_cr || (is_lf && !prev_cr)
        if ends_record {
          if record_started {
            if header_pending {
              header_pending = false
            } else {
              data_row = data_row + 1
            }
          }
          record_started = false
        } else if !(is_lf && prev_cr) {
          record_started = true
        }
        prev_cr = is_cr
      }
    }
    if cursor < m {
      // The ordinary tail of the block after its last special character.
      match state {
        CsvScanState::AfterQuote =>
          return Some(
            (
              CsvQuoteFault::AfterQuote,
              if header_pending {
                1
              } else {
                data_row + 1
              },
            ),
          )
        CsvScanState::Quoted => ()
        CsvScanState::FieldStart => {
          state = CsvScanState::Unquoted
          record_started = true
          prev_cr = false
        }
        CsvScanState::Unquoted => {
          record_started = true
          prev_cr = false
        }
      }
    }
    base = base + m
  }
  if state is CsvScanState::Quoted {
    Some(
      (
        CsvQuoteFault::Unterminated,
        if header_pending {
          1
        } else {
          data_row + 1
        },
      ),
    )
  } else {
    None
  }
}
