// Blackbox tests of a table inside a cell: the nested table is a sheet of
// its own, and the cell around it keeps the text on both sides of it —
// with every level the nested cells opened closed again.

///|
test "a nested table's cells leave the cell around them composed and balanced" {
  let bytes = body_package(
    xtable(
      "Outer",
      xrow(
        xstring(
          xp("before") +
          xtable(
            "Inner",
            xrow(xstring(xp("A")) + xstring(xp("B"))) + xrow(xstring(xp("C"))),
          ) +
          xp("after"),
        ),
      ),
    ),
  )
  // The nested table is a sheet, as the format's readers count it.
  assert_eq(sheet_names(bytes), ["Outer", "Inner"])
  // The outer cell keeps the text before the nested table, every nested
  // cell's text, and the text after it: a greedy reader puts each nested
  // cell's close on the levels its open made, so nothing is dropped.
  cells_are(bytes, ["0,0 Text beforeABC\nafter"])
  let inner = sheet_grid(bytes, sheet=1).cells().map(cell_text)
  assert_eq(inner, ["0,0 Text A", "0,1 Text B", "1,0 Text C"])
}
