// Blackbox tests over the deletion-vector decode vectors in
// `.github/fixtures/delta/vectors.json`. The valid ones were built with the second
// reference: its own serialization of each set, framed in
// the 64-bit layout behind the protocol's magic number, in a file's record,
// or alone as a 32-bit bitmap; the positions are the set's. The refused
// ones were built by hand, each to reach one refusal of the decoder, with
// the exact variant and text. the generator beside them wrote both.

///|
test "every deletion-vector decode vector decodes to the positions the second reference spells, or is refused as it says" {
  let vectors = jarray(fixture_json(".github/fixtures/delta/vectors.json"))
  let differences : Array[String] = []
  let mut count = 0
  let mut decoded = 0
  let mut refused = 0
  let mut positions_compared = 0
  // what the vectors that decode are made of, so the shapes the decoder
  // reads are known to be reached
  let widths : Array[String] = []
  let forms : Array[String] = []
  let containers : Array[String] = []
  let cookies : Array[String] = []
  let mut several_buckets = 0
  for vector in vectors {
    let name = jstring(field(vector, "name"))
    let bytes = hex_bytes(jstring(field(vector, "bytes_hex")))
    let offset = jint(field(vector, "offset"))
    let size = jint(field(vector, "size"))
    let got : Result[Array[Int32], @types.DataError] = Ok(
      decode_deletion_vector(bytes, offset, size),
    ) catch {
      e => Err(e)
    }
    count += 1
    match (jstring(field(vector, "codec")), got) {
      ("reads", Ok(positions)) => {
        assert_eq(
          positions,
          ranges(field(vector, "positions")),
          msg="\{name}: the positions",
        )
        assert_true(ascending(positions), msg="\{name}: the positions ascend")
        decoded += 1
        positions_compared += positions.length()
        let width = jint(field(vector, "width")).to_string()
        if !widths.contains(width) {
          widths.push(width)
        }
        let form = jstring(field(vector, "form"))
        if !forms.contains(form) {
          forms.push(form)
        }
        for kind in jstrings(field(vector, "containers")) {
          if !containers.contains(kind) {
            containers.push(kind)
          }
        }
        for cookie in jarray(field(vector, "cookies")) {
          let spelled = jint(cookie).to_string()
          if !cookies.contains(spelled) {
            cookies.push(spelled)
          }
        }
        if jint(field(vector, "buckets")) > 1 {
          several_buckets += 1
        }
      }
      ("reads", Err(error)) =>
        differences.push(
          "\{name}: the decoder refuses a vector that decodes: \{error.message()}",
        )
      ("refuses", Ok(positions)) =>
        differences.push(
          "\{name}: the decoder answers \{positions.length()} positions; its sidecar says it refuses with \{rendered(jstring(field(vector, "variant")), jstring(field(vector, "message")))}",
        )
      ("refuses", Err(error)) => {
        refused += 1
        let wanted_variant = jstring(field(vector, "variant"))
        let wanted_message = jstring(field(vector, "message"))
        if variant(error) != wanted_variant ||
          error.message() != rendered(wanted_variant, wanted_message) {
          differences.push(
            "\{name}: the decoder refuses with \{error.message()}; its sidecar says \{rendered(wanted_variant, wanted_message)}",
          )
        }
      }
      (other, _) => fail("\{name}: its vector says the codec \"\{other}\"")
    }
  }
  // 99 vectors: 50 decode, 49 are refused
  if count < 90 || decoded < 45 || refused < 45 || positions_compared < 20000 {
    fail(
      "only \{count} vectors were checked, \{decoded} decoded and \{refused} refused, \{positions_compared} positions compared",
    )
  }
  for wanted in ["64", "32"] {
    if !widths.contains(wanted) {
      fail("no vector of width \{wanted} decodes")
    }
  }
  for wanted in ["inline", "file", "32"] {
    if !forms.contains(wanted) {
      fail("no vector of the form \{wanted} decodes")
    }
  }
  for wanted in ["array", "bitset", "run"] {
    if !containers.contains(wanted) {
      fail("no \{wanted} container decodes")
    }
  }
  for wanted in ["12346", "12347"] {
    if !cookies.contains(wanted) {
      fail("no bitmap with the cookie \{wanted} decodes")
    }
  }
  // A bitmap of several buckets marks positions from 2^32 up, past what a
  // 32-bit position holds: those are among the refused vectors, and none
  // of the vectors that decode has a second bucket.
  if several_buckets != 0 {
    fail(
      "\{several_buckets} vectors of several buckets decode, past the positions a 32-bit count holds",
    )
  }
  if !differences.is_empty() {
    fail(
      "\{differences.length()} vectors differ from their sidecars:\n\{differences.join("\n")}",
    )
  }
  println(
    "deletion-vector vectors: \{count}; decoded: \{decoded} (\{positions_compared} positions, widths \{widths.join("+")}, forms \{forms.join("+")}, containers \{containers.join("+")}, cookies \{cookies.join("+")}); refused by variant and exact text: \{refused}",
  )
}
