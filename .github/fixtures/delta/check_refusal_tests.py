"""Prove that every refusal the codec can raise is asserted by a test, by its
text.

Every string literal the production sources pass to a refusal builder inside a
``raise`` — ``place.bad(…)``, ``place.refuse(…)``, ``malformed(…)``,
``cannot_carry(…)``, ``bad_byte(…)``, ``bad_vector(…)`` — is a raise site.
Its text, with every interpolation read as "anything here", is a skeleton;
the skeleton is asserted when some text a test holds the codec to spells it:
a ``message`` of the corpus (every one of which the blackbox tests compare
the codec's refusal with, by variant and by exact text), or a ``delta: ``
literal of a test file. The reverse is checked too: every message of the
corpus must be spelled by some raise site, so a refusal can neither go
unasserted nor stay in the corpus after the site that spelled it is gone.

The sources are read with a small lexer, since a message's interpolations
hold braces, conditions and string literals of their own; the reader's own
cases run first, so a lexer that has stopped seeing a shape fails here
instead of passing vacuously.

    python -I -X utf8 .github/fixtures/delta/check_refusal_tests.py
"""
import glob
import json
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(os.path.dirname(HERE)))
PACKAGE = os.path.join(REPO, "internal", "delta")
FIXTURES = HERE
SIMPLE_ESCAPES = {"n": "\n", "r": "\r", "t": "\t", "b": "\b", "f": "\f", "v": "\v", "0": "\0",
                  "\\": "\\", '"': '"', "'": "'"}
METHOD_BUILDERS = ("bad", "refuse")  # called on a place: place.bad(…)
PLAIN_BUILDERS = ("malformed", "cannot_carry", "bad_byte", "bad_vector")
BOUNDARY = ";{}="  # what ends a statement, looking back from a call
FILLER = "\u27e6\u2026\u27e7"  # what stands for an interpolation when a test's own text is matched


# ---- the reader ------------------------------------------------------------------------


def skip_interpolation(source, at):
    """``source[at]`` is the brace that opens an interpolation: answer the
    index after the brace that closes it, reading braces by their depth and
    stepping over the strings and characters inside."""
    depth = 0
    i = at
    while i < len(source):
        c = source[i]
        if c == '"':
            i = read_literal(source, i)[1]
            continue
        if c == "'":
            i = skip_char(source, i)
            continue
        if c == "{":
            depth += 1
        elif c == "}":
            depth -= 1
            if depth == 0:
                return i + 1
        i += 1
    raise ValueError("an interpolation that never closes, opened at %d of %r" % (at, source[:200]))


def skip_char(source, at):
    """``source[at]`` opens a character literal: answer the index after its close."""
    if source[at + 1] == "\\":
        i = at + 2
        while source[i] != "'":
            i += 1
        return i + 1
    return at + 3


def decode_escape(source, at):
    """``source[at]`` is the backslash of an escape inside a string literal
    (not an interpolation): answer its text and the index after it."""
    c = source[at + 1]
    if c in SIMPLE_ESCAPES:
        return SIMPLE_ESCAPES[c], at + 2
    if c == "u" and source[at + 2] == "{":
        end = source.index("}", at)
        return chr(int(source[at + 3:end], 16)), end + 1
    if c == "x":
        return chr(int(source[at + 2:at + 4], 16)), at + 4
    raise ValueError("an escape this reader does not know: %r" % source[at:at + 4])


def read_literal(source, at):
    """``source[at]`` opens a string literal: answer its skeleton — a list of
    its texts and ``None`` for each interpolation — and the index after its
    close."""
    parts = []
    text = []
    i = at + 1
    while source[i] != '"':
        if source[i] == "\\" and source[i + 1] == "{":
            parts.append("".join(text))
            text = []
            parts.append(None)
            i = skip_interpolation(source, i + 1)
        elif source[i] == "\\":
            decoded, i = decode_escape(source, i)
            text.append(decoded)
        else:
            text.append(source[i])
            i += 1
    parts.append("".join(text))
    return [part for part in parts if part != "" or len(parts) == 1], i + 1


def tokens(source):
    """A MoonBit source as a list of tokens an identifier, a punctuation
    mark, or a string literal with its skeleton: ``(kind, text, start,
    skeleton)``. Comments are gone; numbers are punctuation to this reader."""
    out = []
    i = 0
    while i < len(source):
        c = source[i]
        if source.startswith("//", i):
            end = source.find("\n", i)
            i = len(source) if end < 0 else end
        elif source.startswith("/*", i):
            i = source.index("*/", i) + 2
        elif c == "'":
            i = skip_char(source, i)
        elif c == '"':
            skeleton, end = read_literal(source, i)
            out.append(("literal", source[i:end], i, skeleton))
            i = end
        elif c.isalpha() or c == "_":
            j = i
            while j < len(source) and (source[j].isalnum() or source[j] == "_"):
                j += 1
            out.append(("id", source[i:j], i, None))
            i = j
        elif c.isdigit():
            j = i
            while j < len(source) and (source[j].isalnum() or source[j] in "._"):
                j += 1
            out.append(("number", source[i:j], i, None))
            i = j
        else:
            out.append(("punct", c, i, None))
            i += 1
    return out


def raise_sites_of(source):
    """Every string literal a ``raise`` hands to a refusal builder, in order:
    the literal's line, whether the builder names a place, the literal's
    skeleton, and whether a sum begins with the literal."""
    out = []
    marks = tokens(source)
    for k, (kind, _, start, skeleton) in enumerate(marks):
        if kind != "literal":
            continue
        # the call the literal is an argument of: the nearest opening
        # parenthesis before it that is still unclosed there
        depth = 0
        call = None
        for j in range(k - 1, -1, -1):
            mark = marks[j][1] if marks[j][0] == "punct" else None
            if mark == ")":
                depth += 1
            elif mark == "(":
                if depth == 0:
                    call = j
                    break
                depth -= 1
            elif mark is not None and mark in ";{}" and depth == 0:
                break
        if call is None or call == 0 or marks[call - 1][0] != "id":
            continue
        name = marks[call - 1][1]
        on_a_place = call >= 2 and marks[call - 2][1] == "."
        builder = (name in METHOD_BUILDERS and on_a_place) or (name in PLAIN_BUILDERS and not on_a_place)
        if not builder:
            continue
        # the call must be what a raise statement opens: looking back from
        # its builder, a ``raise`` comes before any statement ends
        raised = False
        for j in range(call - 2, -1, -1):
            if marks[j][0] == "id" and marks[j][1] == "raise":
                raised = True
                break
            if marks[j][0] == "punct" and marks[j][1] in BOUNDARY:
                break
        if not raised:
            continue
        added = source[start + len(marks[k][1]):].lstrip()[:1] == "+"
        out.append((source.count("\n", 0, start) + 1, on_a_place, skeleton, added))
    return out


def pattern(parts, added):
    """A skeleton as a regular expression: its text as it is, each
    interpolation as anything."""
    body = "".join(".*?" if part is None else re.escape(part) for part in parts)
    return re.compile(body + (".*" if added else "") + r"\Z", re.S)


def sample(parts):
    """A skeleton with a stand-in where each interpolation is."""
    return "".join(part if part is not None else FILLER for part in parts)


PREFIX = re.compile(r"^(Parse error: |Unsupported: )?delta: ")


def bare(text, placed, byte=True):
    """A message without what wraps it: the variant's rendering, the
    ``delta: `` prefix, — for a site that names its place — the place, and
    the byte a vector's refusal names when ``byte`` is set (a site may spell
    the byte in its own text, so a message is read both ways)."""
    text = PREFIX.sub("", text)
    if placed:
        text = re.sub(r"^commit -?\d+, line \d+: ", "", text)
    if byte:
        text = re.sub(r"^byte -?\d+: ", "", text)
    return text


def spells(parts, added, message, placed):
    """Whether a site's skeleton is spelled by a message's text."""
    expression = pattern(parts, added)
    return bool(expression.fullmatch(bare(message, placed)) or
                expression.fullmatch(bare(message, placed, byte=False)))


def spelled(site_parts, site_added, test_parts, test_added, placed):
    """Whether a site's skeleton spells a test's own skeleton. Neither can be
    filled in to match the other exactly — the two may cut their text into
    literals and interpolations at different places — so each is filled with
    a stand-in for its interpolations and read by the other's pattern: one
    direction or the other holds for texts that spell the same thing, and
    neither holds for texts that do not."""
    site_re = pattern(site_parts, site_added)
    test_re = pattern(test_parts, test_added)
    return bool(
        site_re.fullmatch(bare(sample(test_parts), placed))
        or site_re.fullmatch(bare(sample(test_parts), placed, byte=False))
        or test_re.fullmatch(sample(site_parts)))


def shown(parts):
    return "".join(part if part is not None else "{…}" for part in parts)


# ---- the reader's own cases --------------------------------------------------------------


def self_test():
    """Each a MoonBit source and what the reader is to make of it."""
    literals = [
        ('"a \\{b} c"', [["a ", None, " c"]]),
        ('"x \\{if count == 1 { "is" } else { "are" }} y"', [["x ", None, " y"]]),
        ('"quote: \\" slash: \\\\ nl:\\n brace: { end"', [["quote: \" slash: \\ nl:\n brace: { end"]]),
        ('let x = 1 // it says "delta: x"\nlet y = "d"', [["d"]]),
        ('"a" + "b"', [["a"], ["b"]]),
        ("'{'", []),  # a character literal is no string
        ('"\\{\'\\u{0}\'.to_int()} and \\{nested("\\{inner}")}"', [[None, " and ", None]]),
        ('"tab\\t and \\u{e9}"', [["tab\t and é"]]),
        ('/* "delta: inside a block comment" */ ""', [[""]]),
        ('""', [[""]]),  # the empty literal keeps its one empty text
    ]
    for source, wanted in literals:
        got = [mark[3] for mark in tokens(source) if mark[0] == "literal"]
        if got != wanted:
            raise SystemExit("the reader's own case failed:\n  source: %r\n  read:   %r\n  wanted: %r"
                             % (source, got, wanted))
    sites = [
        ("fn f() {\n  raise place.bad(\n    \"the path \\{p} is \\\"quoted\\\"\",\n  )\n}",
         [(3, True, ["the path ", None, " is \"quoted\""], False)]),  # the line of the text itself
        ('fn g() { let m = malformed("kept: \\"\\""); ignore(m) }', []),  # built, not raised
        ("fn h() { raise bad_byte(at, \"byte's text\") }", [(1, False, ["byte's text"], False)]),
        ("fn i() { raise cannot_carry(\n  \"x\" + more,\n) }", [(2, False, ["x"], True)]),
        ("fn j() { raise place.refuse(\"a\") ; let k = malformed(\"b\") }",
         [(1, True, ["a"], False)]),
        ("fn k() { if c { raise bad_vector(\"v\") } else { ignore(\"w\") }", [(1, False, ["v"], False)]),
        ('fn l() { raise place.refuse("one \\{a}" + "two \\{b}") }',
         [(1, True, ["one ", None], True), (1, True, ["two ", None], False)]),
        ("fn m() { raise other(\"no builder\") }", []),
        ("fn n() { raise place.other(\"no builder either\") }", []),
    ]
    for source, wanted in sites:
        got = raise_sites_of(source)
        if got != wanted:
            raise SystemExit("the reader's own case failed:\n  source: %r\n  read:   %r\n  wanted: %r"
                             % (source, got, wanted))
    # a skeleton matches what spells it and nothing that does not
    yes = pattern(["the path ", None, " climbs out"], False)
    assert yes.fullmatch("the path \"a/../b\" climbs out")
    assert not yes.fullmatch("the path \"a/../b\" is absolute")
    assert pattern(["delta: "], True).fullmatch("delta: anything at all")
    # two skeletons that spell the same thing, cut at different places, and
    # two that do not
    same = ["the partition column \"", None, "\" is named twice"]
    other_cut = ["the partition column ", None, " is named twice"]
    assert spelled(same, False, other_cut, False, True)
    assert spelled(other_cut, False, same, False, True)
    assert not spelled(["the column ", None, " is named twice"], False, other_cut, False, True)
    assert bare("Parse error: delta: commit 0, line 3: x", True) == "x"
    assert bare("delta: x", True) == "x"
    assert bare("Unsupported: delta: x", False) == "x"
    return len(literals) + len(sites) + 9


# ---- the sources and the corpus ------------------------------------------------------------


def production_sources():
    out = []
    for path in sorted(glob.glob(os.path.join(PACKAGE, "*.mbt"))):
        if path.endswith(("_test.mbt", "_wbtest.mbt")):
            continue
        with open(path, encoding="utf-8") as fh:
            out.append((os.path.basename(path), fh.read()))
    return out


def raise_sites():
    """Every refusal literal after a ``raise``: (file, line, placed, skeleton, added)."""
    sites = []
    for name, source in production_sources():
        for line, placed, parts, added in raise_sites_of(source):
            sites.append((name, line, placed, parts, added))
    return sites


def corpus_messages():
    """Every refusal text the corpus spells."""
    out = []

    def walk(value):
        if isinstance(value, dict):
            for key, item in value.items():
                if key == "message" and isinstance(item, str):
                    out.append(item)
                else:
                    walk(item)
        elif isinstance(value, list):
            for item in value:
                walk(item)

    for path in sorted(glob.glob(os.path.join(FIXTURES, "reference", "*.json"))) + \
            [os.path.join(FIXTURES, "logs.json"), os.path.join(FIXTURES, "vectors.json")]:
        with open(path, encoding="utf-8") as fh:
            walk(json.load(fh))
    return out


def test_texts():
    """Every refusal text a test file spells, as a skeleton: a literal that
    begins a message — ``delta: …``, or the rendering a test compares a
    refusal's whole text with, ``Parse error: delta: …``."""
    out = []
    for path in sorted(glob.glob(os.path.join(PACKAGE, "*_test.mbt")) +
                       glob.glob(os.path.join(PACKAGE, "*_wbtest.mbt"))):
        with open(path, encoding="utf-8") as fh:
            source = fh.read()
        for kind, _, start, skeleton in tokens(source):
            if kind != "literal" or not skeleton or skeleton[0] is None:
                continue
            # a message begins here, and it is more than a prefix: the tests
            # that check every refusal starts with one spell the prefix alone
            if not PREFIX.match(skeleton[0]) or PREFIX.sub("", skeleton[0]).strip() == "":
                continue
            out.append((os.path.basename(path), source.count("\n", 0, start) + 1, skeleton))
    return out


def main():
    cases = self_test()
    sites = raise_sites()
    messages = corpus_messages()
    tests = test_texts()
    if not sites or not messages or not tests:
        raise SystemExit("nothing to check: %d sites, %d messages, %d texts" % (len(sites), len(messages), len(tests)))
    problems = []
    asserted = 0
    for name, line, placed, parts, added in sites:
        holders = [m for m in messages if spells(parts, added, m, placed)]
        holders += [t for t in tests if spelled(parts, added, t[2], False, placed)]
        if holders:
            asserted += 1
        else:
            problems.append("%s:%d: no test asserts this refusal: %s" % (name, line, shown(parts)))
    for message in messages:
        if not any(spells(parts, added, message, placed) for _, _, placed, parts, added in sites):
            problems.append("a message of the corpus that no raise site spells: %s" % message)
    for name, line, parts in tests:
        if not any(spelled(site_parts, site_added, parts, False, site_placed)
                   for _, _, site_placed, site_parts, site_added in sites):
            problems.append("%s:%d: a test's text that no raise site spells: %s" % (name, line, shown(parts)))
    for text in problems:
        print("PROBLEM " + text)
    print("the reader's own cases: %d" % cases)
    print("raise sites: %d in %d files; asserted by a test's text: %d; not asserted: %d" % (
        len(sites), len({s[0] for s in sites}), asserted, len(sites) - asserted))
    print("texts the tests hold the codec to: %d messages of the corpus, %d texts of the test files" % (
        len(messages), len(tests)))
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
