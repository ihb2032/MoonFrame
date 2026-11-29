"""Prove that every refusal the codec can raise has a test asserting its
message.

Every raise site in the package's production sources — a call on the three
functions that build a refusal — is read as a skeleton: its literal words,
each interpolation standing for anything. A site is covered when a sidecar's
refusal message, or a test literal that names a `lance: ` message, holds the
site's words. The corpus test asserts, for every refused dataset, exactly the
sidecar's text, so a matching sidecar message is a test of the site. A raise
whose text is its caller's (an argument passed through) is a combinator and
is listed apart. Exit non-zero on a site without a test.

    uv run --no-project python -I -X utf8 .github/fixtures/lance/check_refusal_tests.py
"""
from __future__ import annotations

import json
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(os.path.dirname(HERE)))
PACKAGE = os.path.join(ROOT, "internal", "lance")
FIXTURES = os.path.join(HERE, "reference")
BUILDERS = ("malformed", "cannot_carry", "refused_operation")
PREFIXES = ("Parse error: ", "Unsupported: ", "Invalid operation: ")


def read(path):
    with open(path, encoding="utf-8") as handle:
        return handle.read()


def strip_comments(text):
    """The source with its `//` comments blanked, so a call named in a
    comment is not taken for one."""
    return re.sub(r"//[^\n]*", lambda match: " " * len(match.group(0)), text)


def arguments(text, open_at):
    """The argument strings of a call whose opening parenthesis is at
    `open_at`, split at the top-level commas."""
    depth, start, args, i = 0, open_at + 1, [], open_at
    while i < len(text):
        c = text[i]
        if c == '"':
            i += 1
            while i < len(text) and text[i] != '"':
                i += 2 if text[i] == "\\" else 1
        elif c in "([{":
            depth += 1
        elif c in ")]}":
            depth -= 1
            if depth == 0:
                args.append(text[start:i].strip())
                return [arg for arg in args if arg], i
        elif c == "," and depth == 1:
            args.append(text[start:i].strip())
            start = i + 1
        i += 1
    raise SystemExit("unbalanced call at %d" % open_at)


def literal_of(arg):
    """The literal an argument spells, or None for a bare name — a
    caller's text passed on."""
    if re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", arg):
        return None
    parts = re.findall(r'"((?:[^"\\]|\\.)*)"', arg, flags=re.S)
    if not parts:
        return None
    return "".join(parts)


def fragments(literal):
    """The literal's static words: the text between its interpolations."""
    text = literal.replace('\\"', '"').replace("\\\\", "\\")
    out, at, start = [], 0, 0
    while at < len(text):
        if text.startswith("\\{", at):
            if at > start:
                out.append(text[start:at])
            depth, end = 1, at + 2
            while end < len(text) and depth > 0:
                depth += {"{": 1, "}": -1}.get(text[end], 0)
                end += 1
            at = end
            start = end
        else:
            at += 1
    if start < len(text):
        out.append(text[start:])
    return [part for part in out if part.strip()]


def sites():
    found = []
    for name in sorted(os.listdir(PACKAGE)):
        if not name.endswith(".mbt") or name.endswith("_test.mbt") or name.endswith("_wbtest.mbt"):
            continue
        text = strip_comments(read(os.path.join(PACKAGE, name)))
        for match in re.finditer(r"\b(%s)\(" % "|".join(BUILDERS), text):
            before = text[: match.start()].rstrip()
            if before.endswith("fn"):
                continue
            args, _ = arguments(text, match.end() - 1)
            literal = literal_of(args[0])
            line = text.count("\n", 0, match.start()) + 1
            found.append((name, line, match.group(1), literal))
    return found


def candidates():
    """The refusal texts the tests assert: every sidecar's message and every
    literal a test spells with a `lance: ` text, with the library prefix
    stripped."""
    texts = []
    if os.path.isdir(FIXTURES):
        for name in sorted(os.listdir(FIXTURES)):
            if name.endswith(".json") and name != "index.json":
                sidecar = json.loads(read(os.path.join(FIXTURES, name)))
                if sidecar.get("codec") == "refuses":
                    texts.append((name, sidecar["message"]))
    for name in sorted(os.listdir(PACKAGE)):
        if name.endswith("_test.mbt") or name.endswith("_wbtest.mbt"):
            for literal in re.findall(r'"((?:[^"\\]|\\.)*)"', read(os.path.join(PACKAGE, name))):
                if "lance: " in literal:
                    texts.append((name, literal))
    out = []
    for where, text in texts:
        for prefix in PREFIXES:
            if text.startswith(prefix):
                text = text[len(prefix):]
                break
        out.append((where, text))
    return out


def static_text(literal):
    return "".join(fragments(literal))


def main():
    raised = sites()
    texts = [(where, static_text(text)) for where, text in candidates()]
    missing = 0
    combinators = 0
    for name, line, function, literal in raised:
        if literal is None:
            combinators += 1
            print("combinator  %s:%d %s(...)  the text is its caller's" % (name, line, function))
            continue
        parts = fragments(literal)
        matched = [where for where, text in texts
                   if parts and all(part in text for part in parts)]
        if matched:
            print("covered     %s:%d %s  by %s" % (name, line, function, matched[0]))
        else:
            missing += 1
            print("MISSING     %s:%d %s  %s" % (name, line, function, literal))
    print("raise sites: %d; with a test asserting their text: %d; combinators: %d; without a test: %d"
          % (len(raised), len(raised) - combinators - missing, combinators, missing))
    return 1 if missing else 0


if __name__ == "__main__":
    sys.exit(main())
