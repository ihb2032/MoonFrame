// The pickle reader on its own: every opcode it accepts read back as the
// value it spells, every opcode it refuses by name, and the streams that
// contradict the protocol's stack, memo, marks and escapes.

///|
/// The value a protocol 0 stream spells; the attribute is named as the
/// reader's refusals expect.
fn pickled(stream : Bytes) -> Pick raise @types.DataError {
  unpickle(stream[0:], 0, "the attribute \"a\"")
}

///|
/// The refusal with which a stream is refused; `answered` when it is not.
fn pickle_refusal(stream : Bytes) -> String {
  let answered : Result[Pick, @types.DataError] = Ok(pickled(stream)) catch {
    e => Err(e)
  }
  match answered {
    Ok(_) => "answered"
    Err(error) => error.message()
  }
}

///|
/// A value as text, for a comparison: `None`, `Int <n>`, `Str <text>`, and
/// a list, a tuple or a dict of the values it holds.
fn spelled_pick(pick : Pick) -> String {
  match pick {
    PNone => "None"
    PInt(n) => "Int \{n}"
    PStr(s) => "Str \{s}"
    PList(items) => "List [\{items.map(spelled_pick).join(", ")}]"
    PTuple(items) => "Tuple [\{items.map(spelled_pick).join(", ")}]"
    PDict(pairs) =>
      "Dict [\{pairs.map(pair => spelled_pick(pair.0) + ": " + spelled_pick(pair.1)).join(", ")}]"
  }
}

///|
/// The value a stream spells, as text.
fn spelled_stream(stream : Bytes) -> String raise @types.DataError {
  spelled_pick(pickled(stream))
}

///|
/// The accessors of a value as text: the list, the tuple, the pairs, the
/// text and the number it answers, each `?` when it answers none.
fn accessor_text(pick : Pick) -> String {
  let list = match pick.list() {
    Some(items) => "List [\{items.map(spelled_pick).join(", ")}]"
    None => "?"
  }
  let tuple = match pick.tuple() {
    Some(items) => "Tuple [\{items.map(spelled_pick).join(", ")}]"
    None => "?"
  }
  let pairs = match pick.pairs() {
    Some(items) =>
      "Dict [\{items.map(pair => spelled_pick(pair.0) + ": " + spelled_pick(pair.1)).join(", ")}]"
    None => "?"
  }
  let text = match pick.text() {
    Some(found) => found
    None => "?"
  }
  let number = match pick.number() {
    Some(found) => found.to_string()
    None => "?"
  }
  "\{list} | \{tuple} | \{pairs} | \{text} | \{number}"
}

///|
test "the opcodes of protocol 0 spell None, integers and text" {
  assert_eq(spelled_stream(b"N."), "None")
  assert_eq(spelled_stream(b"I42\n."), "Int 42")
  assert_eq(spelled_stream(b"I-7\n."), "Int -7")
  // The old spelling of the two booleans reads as one and zero.
  assert_eq(spelled_stream(b"I01\n."), "Int 1")
  assert_eq(spelled_stream(b"I00\n."), "Int 0")
  assert_eq(spelled_stream(b"L37\n."), "Int 37")
  assert_eq(
    spelled_stream(b"I-9223372036854775808\n."),
    "Int -9223372036854775808",
  )
  assert_eq(
    spelled_stream(b"I9223372036854775807\n."),
    "Int 9223372036854775807",
  )
  assert_eq(spelled_stream(b"Vhello\np0\n."), "Str hello")
  assert_eq(spelled_stream(b"V\np0\n."), "Str ")
  // Escapes: four and eight hexadecimal digits.
  assert_eq(spelled_stream(b"V\\u00e9\\U000065e5\np0\n."), "Str é日")
  let smile = (0x1F600).unsafe_to_char()
  assert_eq(spelled_stream(b"V\\U0001F600\np0\n."), "Str \{smile}")
  assert_eq(spelled_stream(b"V\\u000a\np0\n."), "Str \n")
  assert_eq(spelled_stream(b"V\\u0041\\u00e9\np0\n."), "Str Aé")
  // The escape's digits read in either case.
  assert_eq(spelled_stream(b"V\\U0001f600\np0\n."), "Str \{smile}")
  assert_eq(spelled_stream(b"V\\u00E9\np0\n."), "Str é")
}

///|
test "the opcodes of protocol 0 spell lists, tuples and dicts" {
  assert_eq(spelled_stream(b"(lp0\n."), "List []")
  assert_eq(spelled_stream(b"]."), "List []")
  assert_eq(spelled_stream(b")."), "Tuple []")
  assert_eq(spelled_stream(b"}."), "Dict []")
  assert_eq(spelled_stream(b"(lp0\nVx\np1\naVz\np2\na."), "List [Str x, Str z]")
  assert_eq(spelled_stream(b"(lp0\n(Vx\np1\nVz\np2\ne."), "List [Str x, Str z]")
  assert_eq(spelled_stream(b"(Vx\np1\nVz\np2\ntp3\n."), "Tuple [Str x, Str z]")
  assert_eq(spelled_stream(b"(dp0\nVk\np1\nVv\np2\ns."), "Dict [Str k: Str v]")
  assert_eq(
    spelled_stream(b"(dp0\n(Vk\np1\nVv\np2\nVw\np3\nVz\np4\nu."),
    "Dict [Str k: Str v, Str w: Str z]",
  )
  assert_eq(spelled_stream(b"(Vk\np1\nVv\np2\nd."), "Dict [Str k: Str v]")
  assert_eq(spelled_stream(b"(dp0\nI1\np1\nNp2\ns."), "Dict [Int 1: None]")
  assert_eq(spelled_stream(b"}(Vk\np1\nVv\np2\nu."), "Dict [Str k: Str v]")
  // POP drops the top, DUP copies it, PUT stores it and GET brings it back.
  assert_eq(spelled_stream(b"]N0."), "List []")
  assert_eq(spelled_stream(b"]N20a."), "List [None]")
  assert_eq(spelled_stream(b"(lp0\nVx\np1\ng1\n0a."), "List [Str x]")
  assert_eq(spelled_stream(b"(lp0\n(Va\np1\nVb\np2\ne."), "List [Str a, Str b]")
}

///|
test "the accessors answer none for a value of another kind" {
  assert_eq(accessor_text(pickled(b"N.")), "? | ? | ? | ? | ?")
  assert_eq(accessor_text(pickled(b"I3\n.")), "? | ? | ? | ? | 3")
  assert_eq(accessor_text(pickled(b"(dp0\n.")), "? | ? | Dict [] | ? | ?")
  assert_eq(accessor_text(pickled(b"(lp0\n.")), "List [] | ? | ? | ? | ?")
  assert_eq(accessor_text(pickled(b"Vx\np0\n.")), "? | ? | ? | x | ?")
  assert_eq(
    accessor_text(pickled(b"(Vx\ntp0\n.")),
    "? | Tuple [Str x] | ? | ? | ?",
  )
}

///|
test "the opcodes outside protocol 0 are refused by name" {
  assert_eq(
    pickle_refusal(b"\x80\x02]q\x00."),
    "Unsupported: hdf: byte 0: the attribute \"a\" is a pickle stream carrying the opcode PROTO, which this reader does not read",
  )
  assert_eq(
    pickle_refusal(b"cfoo\nbar\n."),
    "Unsupported: hdf: byte 0: the attribute \"a\" is a pickle stream carrying the opcode GLOBAL, which this reader does not read",
  )
  assert_eq(
    pickle_refusal(b"R."),
    "Unsupported: hdf: byte 0: the attribute \"a\" is a pickle stream carrying the opcode REDUCE, which this reader does not read",
  )
  assert_eq(
    pickle_refusal(b"X\x01\x00\x00\x00a."),
    "Unsupported: hdf: byte 0: the attribute \"a\" is a pickle stream carrying the opcode BINUNICODE, which this reader does not read",
  )
  assert_eq(
    pickle_refusal(b"(lp0\nq\x00."),
    "Unsupported: hdf: byte 5: the attribute \"a\" is a pickle stream carrying the opcode of number 113, which this reader does not read",
  )
  assert_eq(
    pickle_refusal(b"Z."),
    "Unsupported: hdf: byte 0: the attribute \"a\" is a pickle stream carrying the opcode of number 90, which this reader does not read",
  )
}

///|
test "a stream that contradicts the stack, the memo, the marks or its own end is refused, naming the byte" {
  assert_eq(
    pickle_refusal(b""),
    "Parse error: hdf: byte 0: the attribute \"a\" is a pickle stream that ends inside an opcode",
  )
  assert_eq(
    pickle_refusal(b"N"),
    "Parse error: hdf: byte 1: the attribute \"a\" is a pickle stream that ends inside an opcode",
  )
  assert_eq(
    pickle_refusal(b"a."),
    "Parse error: hdf: byte 0: the attribute \"a\" is a pickle stream that takes a value off an empty stack",
  )
  assert_eq(
    pickle_refusal(b"(lp0\nNas."),
    "Parse error: hdf: byte 7: the attribute \"a\" is a pickle stream that takes a value off an empty stack",
  )
  assert_eq(
    pickle_refusal(b"(lp0\nN0a."),
    "Parse error: hdf: byte 7: the attribute \"a\" is a pickle stream that takes a value off an empty stack",
  )
  assert_eq(
    pickle_refusal(b"(lp0\nNs."),
    "Parse error: hdf: byte 6: the attribute \"a\" is a pickle stream that takes a value off an empty stack",
  )
  assert_eq(
    pickle_refusal(b"l."),
    "Parse error: hdf: byte 0: the attribute \"a\" is a pickle stream with no mark where one is needed",
  )
  assert_eq(
    pickle_refusal(b"Vx\nt."),
    "Parse error: hdf: byte 3: the attribute \"a\" is a pickle stream with no mark where one is needed",
  )
  assert_eq(
    pickle_refusal(b"NN(N00l."),
    "Parse error: hdf: byte 6: the attribute \"a\" is a pickle stream with a mark past its stack",
  )
  assert_eq(
    pickle_refusal(b"2."),
    "Parse error: hdf: byte 0: the attribute \"a\" is a pickle stream that duplicates nothing",
  )
  assert_eq(
    pickle_refusal(b"NN."),
    "Parse error: hdf: byte 0: the attribute \"a\" is a pickle stream that leaves 2 values, not one",
  )
  assert_eq(
    pickle_refusal(b"."),
    "Parse error: hdf: byte 0: the attribute \"a\" is a pickle stream that leaves 0 values, not one",
  )
  assert_eq(
    pickle_refusal(b"N. junk"),
    "Parse error: hdf: byte 2: the attribute \"a\" is a pickle stream with 5 bytes after its stop",
  )
  assert_eq(
    pickle_refusal(b"I\n."),
    "Parse error: hdf: byte 0: the attribute \"a\" is a pickle stream whose integer does not read",
  )
  assert_eq(
    pickle_refusal(b"Ix\n."),
    "Parse error: hdf: byte 0: the attribute \"a\" is a pickle stream whose integer does not read",
  )
  assert_eq(
    pickle_refusal(b"I99999999999999999999\n."),
    "Parse error: hdf: byte 0: the attribute \"a\" is a pickle stream whose integer does not read",
  )
  assert_eq(
    pickle_refusal(b"I-9223372036854775809\n."),
    "Parse error: hdf: byte 0: the attribute \"a\" is a pickle stream whose integer does not read",
  )
  assert_eq(
    pickle_refusal(b"I+\n."),
    "Parse error: hdf: byte 0: the attribute \"a\" is a pickle stream whose integer does not read",
  )
  assert_eq(
    pickle_refusal(b"I-\n."),
    "Parse error: hdf: byte 0: the attribute \"a\" is a pickle stream whose integer does not read",
  )
  assert_eq(
    pickle_refusal(b"Vx\np\n."),
    "Parse error: hdf: byte 3: the attribute \"a\" is a pickle stream whose integer does not read",
  )
  assert_eq(
    pickle_refusal(b"Vx\np-1\n."),
    "Parse error: hdf: byte 3: the attribute \"a\" is a pickle stream with the memo index -1, past what its bytes can spell",
  )
  assert_eq(
    pickle_refusal(b"Vx\np99\n."),
    "Parse error: hdf: byte 3: the attribute \"a\" is a pickle stream with the memo index 99, past what its bytes can spell",
  )
  assert_eq(
    pickle_refusal(b"p0\n."),
    "Parse error: hdf: byte 0: the attribute \"a\" is a pickle stream that stores nothing in its memo",
  )
  assert_eq(
    pickle_refusal(b"g0\n."),
    "Parse error: hdf: byte 0: the attribute \"a\" is a pickle stream that refers to the memo index 0, which it never stored",
  )
  assert_eq(
    pickle_refusal(b"Vx\np1\ng2\n."),
    "Parse error: hdf: byte 6: the attribute \"a\" is a pickle stream that refers to the memo index 2, which it never stored",
  )
  assert_eq(
    pickle_refusal(b"V"),
    "Parse error: hdf: byte 1: the attribute \"a\" is a pickle stream whose operand does not end",
  )
  assert_eq(
    pickle_refusal(b"Vx"),
    "Parse error: hdf: byte 1: the attribute \"a\" is a pickle stream whose operand does not end",
  )
  assert_eq(
    pickle_refusal(b"V\\x\n."),
    "Parse error: hdf: byte 1: the attribute \"a\" is a pickle stream with a string escape that is not \\u or \\U",
  )
  assert_eq(
    pickle_refusal(b"V\\u12\n."),
    "Parse error: hdf: byte 1: the attribute \"a\" is a pickle stream with a string escape that does not end",
  )
  assert_eq(
    pickle_refusal(b"V\\uzzzz\n."),
    "Parse error: hdf: byte 1: the attribute \"a\" is a pickle stream with a string escape that is not hexadecimal",
  )
  assert_eq(
    pickle_refusal(b"V\\U00110000\n."),
    "Parse error: hdf: byte 1: the attribute \"a\" is a pickle stream with a string escape past the last code point",
  )
  assert_eq(
    pickle_refusal(b"V\\ud800\n."),
    "Parse error: hdf: byte 1: the attribute \"a\" is a pickle stream with a string escape that names no character",
  )
  assert_eq(
    pickle_refusal(b"(Vx\nd."),
    "Parse error: hdf: byte 4: the attribute \"a\" is a pickle stream that builds a dict from an odd number of values",
  )
  assert_eq(
    pickle_refusal(b"(lp0\nVk\np1\nNNs."),
    "Parse error: hdf: byte 13: the attribute \"a\" is a pickle stream that sets an item of a value that is not a dict",
  )
  assert_eq(
    pickle_refusal(b"}Na."),
    "Parse error: hdf: byte 2: the attribute \"a\" is a pickle stream that appends to a value that is not a list",
  )
  assert_eq(
    pickle_refusal(b"}(Vx\ne."),
    "Parse error: hdf: byte 5: the attribute \"a\" is a pickle stream that appends to a value that is not a list",
  )
  assert_eq(
    pickle_refusal(b"](Vk\np1\nu."),
    "Parse error: hdf: byte 8: the attribute \"a\" is a pickle stream that fills a dict from an odd number of values",
  )
  assert_eq(
    pickle_refusal(b"](Vk\np1\nVv\np2\nu."),
    "Parse error: hdf: byte 14: the attribute \"a\" is a pickle stream that fills a value that is not a dict",
  )
}
