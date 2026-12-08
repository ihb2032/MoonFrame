// Blackbox tests of the codec's package recognition: a package is an
// OpenDocument spreadsheet by its mimetype entry when it has one, and by
// the root of its content.xml when it does not — the judgment the Excel
// entries delegate to here, so a package without a mimetype is not left
// to another layout's refusal.

///|
/// A package of `entries` with no mimetype entry at all.
fn unmimetyped(entries : Array[(String, Bytes)]) -> Bytes {
  let archive = @zip.Archive::Archive()
  for entry in entries {
    archive.insert(entry.0, entry.1)
  }
  @zip.write(archive) catch {
    _ => b""
  }
}

///|
/// What the codec's recognizer answers for `bytes` — false for bytes its
/// ZIP reader refuses, as the entry that calls it does.
fn recognized(bytes : Bytes) -> Bool {
  let opened : Result[@zip.Archive, @zip.ZipError] = Ok(@zip.read_all(bytes)) catch {
    e => Err(e)
  }
  match opened {
    Ok(archive) => ods_recognizes(archive)
    Err(_) => false
  }
}

///|
test "a package is a spreadsheet by its mimetype, or by its root when it names none" {
  let table = xtable("S", xrow(xnumber("1")))
  assert_true(recognized(spreadsheet(document(table))))
  // No mimetype entry: the document-content root judges it.
  assert_true(
    recognized(unmimetyped([("content.xml", @utf8.encode(document(table)))])),
  )
  // A content.xml in UTF-16 is decoded before its root is judged.
  assert_true(
    recognized(
      unmimetyped([("content.xml", utf16(document(table), false, true))]),
    ),
  )
  // The root names the spreadsheet type itself.
  let named = document(table).replace(
    old="office:version=\"1.2\">",
    new="office:version=\"1.2\" office:mimetype=\"\{MIMETYPE}\">",
  )
  assert_true(recognized(unmimetyped([("content.xml", @utf8.encode(named))])))
  // A content.xml that does not decode, or that is not well-formed, is no
  // package to recognize.
  assert_eq(recognized(unmimetyped([("content.xml", b"\xFF\xFF")])), false)
  assert_eq(
    recognized(unmimetyped([("content.xml", b"<office:document-content")])),
    false,
  )
  // A well-formed content.xml with no start tag ends at EOF before any
  // root can judge it; an empty one is the same.
  assert_eq(
    recognized(
      unmimetyped([("content.xml", @utf8.encode("<?xml version=\"1.0\"?>"))]),
    ),
    false,
  )
  assert_eq(recognized(unmimetyped([("content.xml", b"")])), false)
  assert_eq(
    recognized(unmimetyped([("content.xml", @utf8.encode("<!-- c -->"))])),
    false,
  )
  // Another document type, named by the mimetype or by the root.
  assert_eq(
    recognized(
      with_mimetype(
        [("content.xml", @utf8.encode(document(table)))],
        @utf8.encode("application/vnd.oasis.opendocument.text"),
      ),
    ),
    false,
  )
  let styles = document(table).replace(
    old="office:document-content",
    new="office:document-styles",
  )
  assert_eq(
    recognized(unmimetyped([("content.xml", @utf8.encode(styles))])),
    false,
  )
  let other = document(table).replace(
    old="office:version=\"1.2\">",
    new="office:version=\"1.2\" office:mimetype=\"application/vnd.oasis.opendocument.text\">",
  )
  assert_eq(
    recognized(unmimetyped([("content.xml", @utf8.encode(other))])),
    false,
  )
  // No content.xml to judge by, and nothing at all to read.
  assert_eq(recognized(unmimetyped([("META-INF/manifest.xml", b"")])), false)
  assert_eq(recognized(b"not a package"), false)
}
