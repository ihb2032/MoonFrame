// A frame as one workbook. The sheet holds a header row when the options
// ask for one and a row per frame row after it, each cell written as its
// dtype is held: an integer, a float, and a boolean as the number or the
// boolean the sheet keeps; a `Date` and a `Timestamp` as the serial of
// their day and instant under a date format, so a spreadsheet shows them
// as dates; and text as text, whatever it spells — a number's look-alike
// stays text (unlike a CSV round trip, where numeric-looking text re-infers).

///|
/// The rows a sheet holds, its header among them.
const EXCEL_MAX_ROWS : Int32 = 1048576

///|
/// The columns a sheet holds.
const EXCEL_MAX_COLUMNS : Int32 = 16384

///|
/// The number format a `Date` is written under: the builtin short date.
const EXCEL_DAY_FORMAT : Int32 = 14

///|
/// The number format a `Timestamp` is written under.
const EXCEL_INSTANT_FORMAT : String = "yyyy-mm-dd hh:mm:ss"

///|
/// The largest magnitude an integer can have and still be held exactly
/// by a sheet's number.
const EXCEL_EXACT_INTEGER : Int64 = 9007199254740992L

///|
/// The date formats of the workbook being written, by style id.
priv struct ExcelStyles {
  day : Int32
  instant : Int32
}

///|
/// One column as the sheet writer reads it: a typed buffer with its
/// validity bitmap for every dtype the sheet holds natively, or the
/// column's cells for the dtypes written as their text forms.
priv enum ExcelCells {
  Ints(ArrayView[Int64], @buffer.Bitmap)
  Floats(ArrayView[Double], @buffer.Bitmap)
  Bools(ArrayView[Bool], @buffer.Bitmap)
  Strs(@buffer.StringViewArray, @buffer.Bitmap)
  Days(ArrayView[Int64], @buffer.Bitmap)
  Instants(ArrayView[Int64], @buffer.Bitmap)
  Scalars(Array[@types.Scalar])
}

///|
/// Decide how a column writes. `storage().data()` materialises a
/// `Dictionary` / `Constant` column densely (null slots carrying the
/// placeholder) and `storage().validity()` normalises every backend to one
/// bitmap, so each arm reads the same dense typed layout.
fn excel_cells(column : @series.Series) -> ExcelCells {
  let valid = column.storage().validity()
  match column.dtype() {
    @types.DataType::Int => ExcelCells::Ints(typed_i64_data(column), valid)
    @types.DataType::Float => ExcelCells::Floats(typed_f64_data(column), valid)
    @types.DataType::Bool => ExcelCells::Bools(typed_bool_data(column), valid)
    @types.DataType::String => ExcelCells::Strs(typed_utf8_data(column), valid)
    @types.DataType::Date => ExcelCells::Days(typed_i64_data(column), valid)
    @types.DataType::Timestamp =>
      ExcelCells::Instants(typed_i64_data(column), valid)
    @types.DataType::Decimal
    | @types.DataType::Duration
    | @types.DataType::Null
    | @types.DataType::List(_)
    | @types.DataType::Struct(_) => ExcelCells::Scalars(column.to_scalars())
  }
}

///|
/// Give a cell its style, the library's refusal being the entry's error.
fn excel_style_cell(
  workbook : @xlsx.Workbook,
  sheet : String,
  row : Int32,
  col : Int32,
  style : Int32,
) -> Unit raise @types.DataError {
  workbook.set_cell_style_rc(sheet, row, col, style) catch {
    e => raise excel_error(e)
  }
}

///|
/// The workbook's bytes, the library's refusal being the entry's error.
fn excel_book_bytes(workbook : @xlsx.Workbook) -> Bytes raise @types.DataError {
  @xlsx.write(workbook) catch {
    e => raise excel_error(e)
  }
}

///|
/// Write a typed value, the library's refusal being the entry's error.
fn excel_write(
  workbook : @xlsx.Workbook,
  sheet : String,
  row : Int32,
  col : Int32,
  value : @xlsx.CellValue,
) -> Unit raise @types.DataError {
  workbook.set_cell_value_rc(sheet, row, col, value) catch {
    e => raise excel_error(e)
  }
}

///|
/// The most characters a sheet's cell holds.
const EXCEL_MAX_TEXT : Int32 = 32767

///|
/// Write text as a text cell. A text a cell cannot hold refuses: the
/// workbook library writes one of any length, and no sheet opens the
/// workbook that holds it.
fn excel_write_text(
  workbook : @xlsx.Workbook,
  sheet : String,
  row : Int32,
  col : Int32,
  text : String,
) -> Unit raise @types.DataError {
  if text.length() > EXCEL_MAX_TEXT {
    raise @types.DataError::InvalidOperation(
      "excel: the cell at row \{row}, column \{col} holds a text of \{text.length()} characters, past the \{EXCEL_MAX_TEXT} a sheet's cell holds",
    )
  }
  workbook.set_cell_rc(sheet, row, col, text) catch {
    e => raise excel_error(e)
  }
}

///|
/// The frame as a workbook's bytes: a sheet named as the options say,
/// holding the frame's columns in its order — under a header row when
/// the options ask for one.
fn excel_workbook_bytes(
  df : @frame.DataFrame,
  options : ExcelWriteOptions,
) -> Bytes raise @types.DataError {
  let columns = df.column_series()
  let rows = df.nrows() + (if options.has_header { 1 } else { 0 })
  if rows > EXCEL_MAX_ROWS {
    raise @types.DataError::InvalidOperation(
      "excel: a frame of \{rows} rows with its header is past the \{EXCEL_MAX_ROWS} a sheet holds",
    )
  }
  if columns.length() > EXCEL_MAX_COLUMNS {
    raise @types.DataError::InvalidOperation(
      "excel: a frame of \{columns.length()} columns is past the \{EXCEL_MAX_COLUMNS} a sheet holds",
    )
  }
  let workbook = @xlsx.Workbook::new()
  let sheet = options.sheet
  ignore(workbook.add_sheet(sheet) catch { e => raise excel_error(e) })
  let styles = ExcelStyles::{
    day: workbook.new_style(
      @xlsx.Style::builtin_number_format(EXCEL_DAY_FORMAT),
    ),
    instant: workbook.new_style(
      @xlsx.Style::number_format(EXCEL_INSTANT_FORMAT),
    ),
  }
  // The first row of the frame's own rows: under the header, or the
  // sheet's first when there is none.
  let first = if options.has_header { 2 } else { 1 }
  let nrows = df.nrows()
  for c, column in columns {
    if options.has_header {
      excel_write_text(workbook, sheet, 1, c + 1, column.name())
    }
    let col = c + 1
    let name = column.name()
    match excel_cells(column) {
      Ints(data, valid) =>
        for r in 0..<nrows {
          if @buffer.Bitmap::is_valid_total(valid, r) {
            let v = data[r]
            if v > EXCEL_EXACT_INTEGER || v < -EXCEL_EXACT_INTEGER {
              raise @types.DataError::Unsupported(
                "excel: column \"\{name}\" holds the integer \{v}, past the \{EXCEL_EXACT_INTEGER} a sheet's number holds exactly; cast the column to Float or String",
              )
            }
            ignore(
              excel_write(
                workbook,
                sheet,
                first + r,
                col,
                @xlsx.CellValue::Numeric(v.to_double()),
              ),
            )
          }
        }
      Floats(data, valid) =>
        for r in 0..<nrows {
          if @buffer.Bitmap::is_valid_total(valid, r) {
            let v = data[r]
            if v.is_nan() || v.is_inf() {
              ignore(
                excel_write_text(workbook, sheet, first + r, col, v.to_string()),
              )
            } else {
              ignore(
                excel_write(
                  workbook,
                  sheet,
                  first + r,
                  col,
                  @xlsx.CellValue::Numeric(v),
                ),
              )
            }
          }
        }
      Bools(data, valid) =>
        for r in 0..<nrows {
          if @buffer.Bitmap::is_valid_total(valid, r) {
            ignore(
              excel_write(
                workbook,
                sheet,
                first + r,
                col,
                @xlsx.CellValue::Bool(data[r]),
              ),
            )
          }
        }
      Strs(views, valid) =>
        for r in 0..<nrows {
          if @buffer.Bitmap::is_valid_total(valid, r) {
            ignore(
              excel_write_text(workbook, sheet, first + r, col, views.get(r)),
            )
          }
        }
      Days(data, valid) =>
        for r in 0..<nrows {
          if @buffer.Bitmap::is_valid_total(valid, r) {
            let serial = excel_day_serial(data[r], false, name)
            ignore(
              excel_write(
                workbook,
                sheet,
                first + r,
                col,
                @xlsx.CellValue::Numeric(serial),
              ),
            )
            excel_style_cell(workbook, sheet, first + r, col, styles.day)
          }
        }
      Instants(data, valid) =>
        for r in 0..<nrows {
          if @buffer.Bitmap::is_valid_total(valid, r) {
            let serial = excel_instant_serial(data[r], false, name)
            ignore(
              excel_write(
                workbook,
                sheet,
                first + r,
                col,
                @xlsx.CellValue::Numeric(serial),
              ),
            )
            excel_style_cell(workbook, sheet, first + r, col, styles.instant)
          }
        }
      Scalars(cells) =>
        for r in 0..<nrows {
          let cell = cells[r]
          if !(cell is @types.Scalar::Null) {
            ignore(
              excel_write_text(
                workbook,
                sheet,
                first + r,
                col,
                cell.to_string(),
              ),
            )
          }
        }
    }
  }
  excel_book_bytes(workbook)
}

///|
/// Write a frame as one Excel workbook: a sheet named `options.sheet`,
/// holding the frame's column names as a header row when `options.has_header`
/// is on and a row per frame row after it, in the 1900 date system.
///
/// Each cell is written as its dtype is held. An `Int`, a `Float`, and a
/// `Bool` are the number or the boolean the sheet keeps — an integer past
/// 2^53 refuses, a sheet's number holding it only approximately, and a
/// float that is NaN or infinite is written as its text. A `Date` is the
/// serial of its day under a short-date format and a `Timestamp` the
/// serial of its instant under a date-and-time format, to the microsecond
/// the format's number holds; a day before 1900-01-01 or past 9999-12-31
/// refuses, the calendar having no cell for it. Text is a text cell
/// whatever it spells, and a `Duration`, a `Decimal`, a list, and a struct
/// are written as their text forms — a decimal as its text keeps every
/// digit, where a sheet's number is a double. A null is an empty cell.
/// A frame of more rows than a sheet holds, its header counted, or of
/// more columns, refuses before anything is written.
///
/// Raises `IoError` for the file write, `InvalidOperation` for a frame
/// or a sheet name the sheet cannot hold, `Unsupported` for an integer
/// or a day past what a cell holds, and `ParseError` when the workbook
/// cannot be built.
pub fn write_excel(
  df : @frame.DataFrame,
  path : String,
  options? : ExcelWriteOptions,
) -> Unit raise @types.DataError {
  let chosen = match options {
    Some(given) => given
    None => ExcelWriteOptions::ExcelWriteOptions()
  }
  let bytes = excel_workbook_bytes(df, chosen)
  @fs.write_bytes_to_file(path, bytes) catch {
    @fs.IOError(msg) => raise @types.DataError::IoError(msg)
  }
}
