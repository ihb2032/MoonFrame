"""The log cases: commit texts built by the generator from a table the
reference writer wrote — a member replaced, dropped or given a new value, a
line made something else, a commit added — each with the plan the codec is
expected to answer or the exact refusal. Written from the protocol and from
the task's wording, independently of the codec's own sources; the test
asserts the codec answers exactly what is written here.

A case is a dict: ``name`` and ``note``; ``commits`` — one list a commit,
each item a JSON value (an action object; anything else is a line the codec
must refuse) — or ``text``, the commit files' whole texts, for cases about
the lines themselves; ``versions``, the commit versions when they are not
0, 1, 2…; ``codec`` — ``reads`` or ``refuses``; for a refusal ``variant``
and ``message``; for a reading under the name mapping ``physical_names``,
and for one carrying a deletion vector ``vectors`` (the positions the
vector marks, by file path). The plan a ``reads`` case expects is derived
by the generator from the commits, the way a table's is.
"""
import copy
import json

COMMIT_INFO, PROTOCOL, META, ADD = 0, 1, 2, 3
Z_UUID = "vBn[lx{q8@P<9BNH/isA"  # the reference kernel's own test vector: a UUID's Z85 text
Z_UUID_FILE = "deletion_vector_61d16c75-6994-46b7-a15b-8b538852e50e.bin"
Z_INLINE = "^Bg9^0rr910000000000iXQKl0rr91000f55c8Xg0@@D72lkbi5=-{L"  # its inline vector


def at(version, line, text):
    return "delta: commit %d, line %d: %s" % (version, line, text)


def dumps(value):
    return json.dumps(value, separators=(",", ":"), ensure_ascii=False)


def lines_of(commit):
    return [dumps(a) for a in commit]


def edit(commit, index, mutate):
    """A copy of ``commit`` whose line ``index`` (counted from zero) is
    passed through ``mutate``."""
    out = copy.deepcopy(commit)
    mutate(out[index])
    return out


def set_member(action, key, value):
    action[key] = value
    return action


def field(name, type_, nullable=True, metadata=None):
    out = {"name": name, "type": type_, "nullable": nullable}
    if metadata is not None:
        out["metadata"] = metadata
    return out


def struct(fields):
    return {"type": "struct", "fields": fields}


def deep_struct(depth):
    """A struct type nesting ``depth`` fields deep, each named ``s``."""
    inner = "long"
    for _ in range(depth - 1):
        inner = struct([field("s", inner)])
    return struct([field("s", inner)])


def refuse(name, commits, variant, message, note="", versions=None):
    out = {"name": name, "commits": commits, "codec": "refuses", "variant": variant,
           "message": message, "note": note}
    if versions is not None:
        out["versions"] = versions
    return out


def reads(name, commits, note=""):
    return {"name": name, "commits": commits, "codec": "reads", "note": note}


def text_case(name, text, codec, note, variant=None, message=None):
    out = {"name": name, "text": text, "codec": codec, "note": note}
    if codec == "refuses":
        out["variant"] = variant
        out["message"] = message
    return out


def cases(base):
    """Every log case, over the three commits of the base table."""
    first, second, third = base
    add = first[ADD]["add"]
    path = add["path"]
    meta = first[META]["metaData"]
    lines = lines_of(first)
    out = []

    def one(name, commit, variant, message, note=""):
        out.append(refuse(name, [commit], variant, message, note))

    def whole(name, commits, variant, message, note="", versions=None):
        out.append(refuse(name, commits, variant, message, note, versions))

    def schema_commit(fields, config=None):
        commit = edit(first, META, lambda a: set_member(a["metaData"], "schemaString", dumps(struct(fields))))
        if config is not None:
            commit = edit(commit, META, lambda a: set_member(a["metaData"], "configuration", config))
        return commit

    # -- the log --------------------------------------------------------------------------
    whole("no commit", [], "Unsupported",
          "delta: the log holds no commit: this reader reads a log from version 0 and reads no checkpoint")
    whole("starts at version 2", [third], "Unsupported",
          "delta: the log starts at version 2: this reader reads a log from version 0 and reads no checkpoint",
          "the earlier commits were cleaned up behind a checkpoint", versions=[2])
    whole("starts at a negative version", [third], "Unsupported",
          "delta: the log starts at version -1: this reader reads a log from version 0 and reads no checkpoint",
          versions=[-1])
    whole("a version is missing", [first, third], "ParseError",
          "delta: commit 1 is version 2 where 1 follows 0: a log's versions run one after the other",
          versions=[0, 2])
    whole("versions run backwards", [first, first], "ParseError",
          "delta: commit 1 is version 0 where 1 follows 0: a log's versions run one after the other",
          versions=[0, 0])
    whole("no metaData action", [[first[COMMIT_INFO], first[PROTOCOL]]], "ParseError",
          "delta: the log names no metaData action, so the table has no schema")
    whole("no protocol action", [[first[COMMIT_INFO], first[META], first[ADD]]], "ParseError",
          "delta: the log names no protocol action")
    whole("an empty commit and nothing else", [[]], "ParseError",
          "delta: the log names no metaData action, so the table has no schema")
    out.append(reads("the first commit empty, the table created in the second", [[], first, third],
                    "an empty commit is a commit"))

    # -- a line ---------------------------------------------------------------------------
    # the parser's own fault is spelled by the codec with a 1-based column
    bad_json = lines[0] + "\n{not json\n" + "\n".join(lines[1:]) + "\n"
    out.append(text_case("a line that is not JSON", [bad_json], "refuses", "",
                         "ParseError", at(0, 2, "the line is not JSON: an invalid character 'n' at column 2")))
    out.append(text_case("a line cut short", ["\n".join(lines[:-1]) + "\n" + lines[-1][:-1]], "refuses",
                         "the last action's line is cut inside its object", "ParseError",
                         at(0, 4, "the line is not JSON: it ends before the JSON is complete")))
    comma = "{\"protocol\":{\"minReaderVersion\":1,}}"
    # the parser names the brace after the comma: the first of the two
    out.append(text_case("a line with a trailing comma", [comma], "refuses", "",
                         "ParseError", at(0, 1, "the line is not JSON: an invalid character '}' at column %d" % (comma.index("}") + 1))))
    zero = "{\"protocol\":{\"minReaderVersion\":01}}"
    out.append(text_case("a line with a digit after a leading zero", [zero], "refuses", "",
                         "ParseError", at(0, 1, "the line is not JSON: an invalid character '1' at column %d" % (zero.index("01") + 2))))
    lone = "{\"commitInfo\":{\"note\":\"\\ud800\"}}"
    out.append(text_case("a lone surrogate in a string", [lone], "refuses", "",
                         "ParseError", at(0, 1, "the line is not JSON: an invalid character '\\\\' at column %d" % (lone.index("\\ud800") + 1))))
    out.append(text_case("a byte order mark before the first line", ["﻿" + lines[0]], "refuses",
                         "the reference reader refuses this too", "ParseError",
                         at(0, 1, "the line is not JSON: an invalid character '\\u{feff}' at column 1")))
    # a key written twice on one line keeps its last value — the action named
    # twice, and a member named twice — as the reference reader reads a
    # commit line: the second add names another file, the second size wins
    other = copy.deepcopy(add)
    other["path"] = "other.parquet"
    twice = '{"add":' + dumps(add) + ',"add":' + dumps(other) + "}"
    out.append(text_case("an action named twice on one line",
                         [lines[0] + "\n" + "\n".join(lines[1:3]) + "\n" + twice + "\n"], "reads",
                         "the last value wins, as it does in the reference reader"))
    size = '"size":%d' % add["size"]
    out.append(text_case("a member named twice in an action",
                         [lines[0] + "\n" + lines[1] + "\n" + lines[2] + "\n" +
                          lines[3].replace(size, size + ',"size":999999', 1) + "\n"], "reads",
                         "the last value wins, as it does in the reference reader"))
    # the depth of a line is judged whatever action it names: an action the
    # reader passes over is parsed like any other
    whole_commit = lambda action: action + "\n" + "\n".join(lines[1:]) + "\n"  # noqa: E731
    deep = lambda brackets: "{\"somethingNew\":" + "[" * brackets + "]" * brackets + "}"  # noqa: E731
    out.append(text_case("a line nested too deep", [deep(300)], "refuses", "",
                         "ParseError", at(0, 1, "the line nests deeper than 256 brackets")))
    out.append(text_case("brackets inside a string are not nesting",
                         [whole_commit("{\"commitInfo\":{\"note\":\"" + "[" * 300 + "\"}}")], "reads",
                         "brackets inside a string do not count"))
    out.append(text_case("a line nested exactly to the bound",
                         [whole_commit(deep(255))], "reads",
                         "the object's brace and 255 brackets open 256 deep: at the bound"))
    out.append(text_case("a line nested one past the bound",
                         [whole_commit(deep(256))], "refuses", "",
                         "ParseError", at(0, 1, "the line nests deeper than 256 brackets")))
    for name, line, shape in (
        ("a JSON array on a line", "[1, 2]", "an array"),
        ("a JSON string on a line", "\"add\"", "a string"),
        ("a JSON number on a line", "5", "a number"),
        ("JSON null on a line", "null", "null"),
        ("JSON true on a line", "true", "a boolean"),
        ("JSON false on a line", "false", "a boolean"),
    ):
        out.append(text_case(name, [lines[0] + "\n" + line + "\n" + "\n".join(lines[1:]) + "\n"], "refuses", "",
                             "ParseError", at(0, 2, "the line is %s, not an action object" % shape)))
    one("a line naming no action", first[:1] + [{}] + first[1:], "ParseError",
        at(0, 2, "the line names 0 actions, where each line of a commit names one"))
    one("a line naming two actions", first[:1] + [{"add": add, "remove": {"path": "q"}}] + first[1:], "ParseError",
        at(0, 2, "the line names 2 actions, where each line of a commit names one"))
    one("a line naming three actions", first[:1] + [{"a": 1, "b": 2, "c": 3}] + first[1:], "ParseError",
        at(0, 2, "the line names 3 actions, where each line of a commit names one"))
    one("the addFiles action", first + [{"addFiles": [{"path": "part-00000-x.parquet"}]}], "Unsupported",
        at(0, 5, "the addFiles action stands for files no commit added, and this reader does not replay it"),
        "unbackfilled file-system additions are refused by name")

    # an action whose value is not an object
    for name, line, where, shape in (
        ("an add action that is a number", {"add": 5}, (0, ADD), "a number"),
        ("a cdc action that is an array", {"cdc": []}, (1, 0), "an array"),
        ("a protocol action that is null", {"protocol": None}, (0, PROTOCOL), "null"),
        ("a remove action that is a string", {"remove": "x"}, (1, 0), "a string"),
        ("a txn action that is a boolean", {"txn": True}, (1, 0), "a boolean"),
        ("a metaData action that is a number", {"metaData": 1}, (0, META), "a number"),
        ("a protocol action that is a string", {"protocol": "1"}, (0, PROTOCOL), "a string"),
        ("a setTransaction action that is an array", {"setTransaction": []}, (1, 0), "an array"),
        ("a domainMetadata action that is a number", {"domainMetadata": 1}, (1, 0), "a number"),
        ("a commitInfo action that is a string", {"commitInfo": "x"}, (0, 0), "a string"),
    ):
        (version, index) = where
        key = list(line)[0]
        if version == 0 and index < len(first):
            commit = edit(first, index, lambda a, line=line: (a.clear(), a.update(line)))
            message = at(0, index + 1, "the %s action is %s, not an object" % (key, shape))
        else:
            commit = first + [line]
            message = at(0, len(first) + 1, "the %s action is %s, not an object" % (key, shape))
        one(name, commit, "ParseError", message)

    # -- once-only actions ----------------------------------------------------------------
    one("a second metaData action", first + [{"metaData": copy.deepcopy(meta)}], "ParseError",
        at(0, 5, "the commit names a second metaData action"))
    one("a second protocol action", first + [{"protocol": {"minReaderVersion": 1, "minWriterVersion": 2}}], "ParseError",
        at(0, 5, "the commit names a second protocol action"))

    # -- members of the actions: every shape a reader refuses ------------------------------
    def member(name, index, key, value, expected, remove=False):
        """The action on line ``index`` with its member ``key`` — of the
        action's own object — replaced, or dropped."""
        kind = list(first[index])[0]

        def mutate(line):
            if remove:
                del line[kind][key]
            else:
                line[kind][key] = value
        one(name, edit(first, index, mutate), "ParseError", at(0, index + 1, expected))

    P, M, A = PROTOCOL, META, ADD
    member("add: size missing", A, "size", None, "size is missing", remove=True)
    member("add: size a string", A, "size", "5", "size is a string, not a 64-bit integer")
    member("add: size null", A, "size", None, "size is null, not a 64-bit integer")
    member("add: size false", A, "size", False, "size is a boolean, not a 64-bit integer")
    member("add: size a fraction", A, "size", 1.5, "size is a number, not a 64-bit integer")
    member("add: size with an exponent", A, "size", 1e3, "size is a number, not a 64-bit integer")
    member("add: size past Int64", A, "size", 9223372036854775808, "size is a number, not a 64-bit integer")
    member("add: size an array", A, "size", [], "size is an array, not a 64-bit integer")
    member("add: size negative", A, "size", -5, "the size of the file \"%s\" is -5, which is negative" % path)
    member("add: path missing", A, "path", None, "path is missing", remove=True)
    member("add: path a number", A, "path", 5, "path is a number, not a string")
    member("add: path null", A, "path", None, "path is null, not a string")
    member("add: path a boolean", A, "path", False, "path is a boolean, not a string")
    member("add: path an object", A, "path", {}, "path is an object, not a string")
    member("add: partitionValues missing", A, "partitionValues", None, "partitionValues is missing", remove=True)
    member("add: partitionValues an array", A, "partitionValues", [], "partitionValues is an array, not an object")
    member("add: partitionValues a string", A, "partitionValues", "", "partitionValues is a string, not an object")
    member("add: a partition value that is a number", A, "partitionValues", {"id": 5}, "partitionValues holds a number under \"id\", not a string")
    member("add: a partition value that is a boolean", A, "partitionValues", {"k": True}, "partitionValues holds a boolean under \"k\", not a string")
    member("add: a partition value that is an object", A, "partitionValues", {"k": {}}, "partitionValues holds an object under \"k\", not a string")
    member("add: a partition value that is an array", A, "partitionValues", {"k": []}, "partitionValues holds an array under \"k\", not a string")
    member("add: modificationTime missing", A, "modificationTime", None, "modificationTime is missing", remove=True)
    member("add: modificationTime a string", A, "modificationTime", "7", "modificationTime is a string, not a 64-bit integer")
    member("add: dataChange missing", A, "dataChange", None, "dataChange is missing", remove=True)
    member("add: dataChange a string", A, "dataChange", "x", "dataChange is a string, not a boolean")
    member("add: dataChange null", A, "dataChange", None, "dataChange is null, not a boolean")
    member("add: dataChange a number", A, "dataChange", 1, "dataChange is a number, not a boolean")
    member("add: stats a number", A, "stats", 5, "stats is a number, not a string")
    member("add: stats an object", A, "stats", {}, "stats is an object, not a string")
    member("add: tags a number", A, "tags", 5, "tags is a number, not an object")
    member("add: tags a string", A, "tags", "x", "tags is a string, not an object")
    member("add: a tag that is a number", A, "tags", {"k": 5}, "tags holds a number under \"k\", not a string")
    member("add: deletionVector a string", A, "deletionVector", "x", "deletionVector is a string, not an object")
    member("add: deletionVector an array", A, "deletionVector", [], "deletionVector is an array, not an object")
    member("add: deletionVector true", A, "deletionVector", True, "deletionVector is a boolean, not an object")
    member("metaData: id missing", M, "id", None, "id is missing", remove=True)
    member("metaData: id a number", M, "id", 5, "id is a number, not a string")
    member("metaData: name a number", M, "name", 5, "name is a number, not a string")
    member("metaData: description a boolean", M, "description", True, "description is a boolean, not a string")
    member("metaData: createdTime a string", M, "createdTime", "7", "createdTime is a string, not a 64-bit integer")
    member("metaData: createdTime a fraction", M, "createdTime", 1.5, "createdTime is a number, not a 64-bit integer")
    member("metaData: format missing", M, "format", None, "format is missing", remove=True)
    member("metaData: format a string", M, "format", "parquet", "format is a string, not an object")
    member("metaData: provider a number", M, "format", {"provider": 5}, "provider is a number, not a string")
    member("metaData: provider missing", M, "format", {}, "provider is missing")
    member("metaData: format.options an array", M, "format", {"provider": "parquet", "options": []}, "options is an array, not an object")
    member("metaData: an option that is a boolean", M, "format", {"provider": "parquet", "options": {"k": True}}, "options holds a boolean under \"k\", not a string")
    member("metaData: schemaString missing", M, "schemaString", None, "schemaString is missing", remove=True)
    member("metaData: partitionColumns missing", M, "partitionColumns", None, "partitionColumns is missing", remove=True)
    member("metaData: partitionColumns an object", M, "partitionColumns", {}, "partitionColumns is an object, not an array")
    member("metaData: partitionColumns a string", M, "partitionColumns", "id", "partitionColumns is a string, not an array")
    member("metaData: a partition column that is a number", M, "partitionColumns", [5], "partitionColumns holds a number, not a string")
    member("metaData: configuration an array", M, "configuration", [], "configuration is an array, not an object")
    member("metaData: configuration missing", M, "configuration", None, "configuration is missing", remove=True)
    member("metaData: a property that is an array", M, "configuration", {"k": []}, "configuration holds an array under \"k\", not a string")
    member("protocol: minReaderVersion missing", P, "minReaderVersion", None, "minReaderVersion is missing", remove=True)
    member("protocol: minReaderVersion a string", P, "minReaderVersion", "1", "minReaderVersion is a string, not a 64-bit integer")
    member("protocol: minReaderVersion null", P, "minReaderVersion", None, "minReaderVersion is null, not a 64-bit integer")
    member("protocol: minWriterVersion a fraction", P, "minWriterVersion", 2.5, "minWriterVersion is a number, not a 64-bit integer")
    member("protocol: readerFeatures a string", P, "readerFeatures", "x", "readerFeatures is a string, not an array")
    member("protocol: readerFeatures an object", P, "readerFeatures", {}, "readerFeatures is an object, not an array")
    member("protocol: readerFeatures holding a number", P, "readerFeatures", [1], "readerFeatures holds a number, not a string")
    member("protocol: writerFeatures holding an object", P, "writerFeatures", [{}], "writerFeatures holds an object, not a string")

    # -- the protocol ----------------------------------------------------------------------
    def protocol(name, value, message, variant="ParseError"):
        whole(name, [edit(first, P, lambda a: a["protocol"].update(value)), second, third], variant,
              at(0, P + 1, message) if variant == "ParseError" else "delta: " + message)

    protocol("protocol: reader version 0", {"minReaderVersion": 0}, "the protocol names reader version 0, which is below 1")
    protocol("protocol: reader version -1", {"minReaderVersion": -1}, "the protocol names reader version -1, which is below 1")
    protocol("protocol: writer version 0", {"minWriterVersion": 0}, "the protocol names writer version 0, which is below 1")
    protocol("protocol: reader 3 without readerFeatures", {"minReaderVersion": 3}, "the protocol needs reader version 3 and names no readerFeatures")
    protocol("protocol: readerFeatures without reader 3", {"readerFeatures": []}, "the protocol names readerFeatures without reader version 3")
    protocol("protocol: writer 7 without writerFeatures", {"minWriterVersion": 7}, "the protocol needs writer version 7 and names no writerFeatures")
    protocol("protocol: writerFeatures without writer 7", {"writerFeatures": ["appendOnly"]}, "the protocol names writerFeatures without writer version 7")
    protocol("protocol: reader 3 with writer 2", {"minReaderVersion": 3, "readerFeatures": []}, "the protocol needs reader version 3 with writer version 2, where the protocol asks for 7")
    protocol("protocol: a reader feature not listed for writers",
             {"minReaderVersion": 3, "minWriterVersion": 7, "readerFeatures": ["deletionVectors"], "writerFeatures": []},
             "the protocol lists \"deletionVectors\" for readers and not for writers")
    protocol("protocol: a reader-writer feature not listed for readers",
             {"minReaderVersion": 3, "minWriterVersion": 7, "readerFeatures": [], "writerFeatures": ["deletionVectors"]},
             "the protocol lists \"deletionVectors\" for writers and not for readers")
    protocol("protocol: a reader-writer feature under reader 2 with no readerFeatures",
             {"minReaderVersion": 2, "minWriterVersion": 7, "writerFeatures": ["deletionVectors"]},
             "the protocol lists \"deletionVectors\" for writers with no readerFeatures to list it for readers")
    protocol("protocol: the name mapping under reader 1",
             {"minWriterVersion": 7, "writerFeatures": ["columnMapping"]},
             "the protocol lists \"columnMapping\" for writers with no readerFeatures to list it for readers")
    protocol("protocol: reader version 4", {"minReaderVersion": 4},
             "the table needs reader version 4, and this reader implements versions 1 to 3", "Unsupported")
    protocol("protocol: a reader feature not implemented",
             {"minReaderVersion": 3, "minWriterVersion": 7, "readerFeatures": ["timestampNtz"], "writerFeatures": ["timestampNtz"]},
             "the table needs the reader feature \"timestampNtz\", which this reader does not implement", "Unsupported")
    protocol("protocol: an unknown reader feature",
             {"minReaderVersion": 3, "minWriterVersion": 7, "readerFeatures": ["someBrandNewFeature"], "writerFeatures": ["someBrandNewFeature", "appendOnly"]},
             "the table needs the reader feature \"someBrandNewFeature\", which this reader does not implement", "Unsupported")
    protocol("protocol: row tracking listed for readers",
             {"minReaderVersion": 3, "minWriterVersion": 7, "readerFeatures": ["rowTracking"], "writerFeatures": ["rowTracking"]},
             "the table needs the reader feature \"rowTracking\", which this reader does not implement", "Unsupported")
    protocol("protocol: type widening",
             {"minReaderVersion": 3, "minWriterVersion": 7, "readerFeatures": ["columnMapping", "typeWidening"], "writerFeatures": ["columnMapping", "typeWidening"]},
             "the table needs the reader feature \"typeWidening\", which this reader does not implement", "Unsupported")
    protocol("protocol: a catalog-managed table",
             {"minReaderVersion": 3, "minWriterVersion": 7, "readerFeatures": ["catalogManaged"], "writerFeatures": ["catalogManaged"]},
             "the table needs the reader feature \"catalogManaged\", which this reader does not implement", "Unsupported")

    def protocol_reads(name, value, note=""):
        out.append(reads(name, [edit(first, P, lambda a: a["protocol"].update(value)), second, third], note))

    protocol_reads("protocol: writer features are read past",
                   {"minWriterVersion": 7, "writerFeatures": ["appendOnly", "invariants", "someBrandNewWriterFeature"]},
                   "writer-only features, known or not, are the writers' own")
    protocol_reads("protocol: reader 2 and writer 5", {"minReaderVersion": 2, "minWriterVersion": 5})
    protocol_reads("protocol: the vacuum protocol check and deletion vectors",
                   {"minReaderVersion": 3, "minWriterVersion": 7, "readerFeatures": ["deletionVectors", "vacuumProtocolCheck"],
                    "writerFeatures": ["deletionVectors", "vacuumProtocolCheck", "invariants"]})
    protocol_reads("protocol: the name mapping listed for writers only",
                   {"minReaderVersion": 3, "minWriterVersion": 7, "readerFeatures": [], "writerFeatures": ["columnMapping"]},
                   "the legacy shape: the mapping is honoured by the table's configuration, which here names none")
    protocol_reads("protocol: readerFeatures null is no list", {"readerFeatures": None})
    protocol_reads("protocol: writer 8 without features", {"minWriterVersion": 8}, "the writer version is the writers' own")
    out.append(reads("a protocol raised to reader 3 and lowered back",
                    [[first[COMMIT_INFO], {"protocol": {"minReaderVersion": 3, "minWriterVersion": 7, "readerFeatures": ["v2Checkpoint"], "writerFeatures": ["v2Checkpoint"]}}, first[META], first[ADD]],
                     [first[COMMIT_INFO], first[PROTOCOL]], third],
                    "the final protocol is what is checked"))
    out.append(reads("a later protocol replaces the earlier one",
                    [first, [first[COMMIT_INFO], {"protocol": {"minReaderVersion": 2, "minWriterVersion": 5}}], third]))

    # -- the metadata ---------------------------------------------------------------------
    def meta_case(name, mutate, message, variant="ParseError"):
        one(name, edit(first, M, lambda a: mutate(a["metaData"])), variant, at(0, M + 1, message))

    meta_case("metadata: data files are csv", lambda m: m.update({"format": {"provider": "csv", "options": {}}}),
              "the table's data files are csv, and this reader reads parquet tables only", "Unsupported")
    meta_case("metadata: mapping by id", lambda m: m.update({"configuration": {"delta.columnMapping.mode": "id"}}),
              "the table maps its columns by id, which this reader does not read", "Unsupported")
    meta_case("metadata: a mapping mode never heard of", lambda m: m.update({"configuration": {"delta.columnMapping.mode": "NAME"}}),
              "the table maps its columns in the mode \"NAME\", which this reader does not read", "Unsupported")
    meta_case("metadata: a partition column that is not a column", lambda m: m.update({"partitionColumns": ["nope"]}),
              "the partition column \"nope\" is not a column of the schema")
    meta_case("metadata: a partition column named twice", lambda m: m.update({"partitionColumns": ["id", "id"]}),
              "the partition column \"id\" is named twice")
    meta_case("metadata: schemaString not JSON", lambda m: m.update({"schemaString": "{not json"}),
              "schemaString is not JSON: an invalid character 'n' at column 2")
    meta_case("metadata: schemaString an array", lambda m: m.update({"schemaString": "[]"}),
              "schemaString is an array, not an object")
    meta_case("metadata: schemaString a string", lambda m: m.update({"schemaString": "\"x\""}),
              "schemaString is a string, not an object")
    meta_case("metadata: schemaString null", lambda m: m.update({"schemaString": "null"}),
              "schemaString is null, not an object")
    meta_case("metadata: schemaString a number", lambda m: m.update({"schemaString": "5"}),
              "schemaString is a number, not an object")
    meta_case("metadata: schemaString nested too deep", lambda m: m.update({"schemaString": "[" * 300 + "]" * 300}),
              "the schema nests deeper than 256 brackets")
    # a key written twice in the schema's text is refused, as the reference
    # reader refuses it: the columns a schema declares are told apart by name
    twice = '{"type":"struct","fields":[{"name":"id","name":"zzz","type":"long","nullable":true}]}'
    meta_case("metadata: a field's name written twice in the schema",
              lambda m: m.update({"schemaString": twice}),
              "schemaString is not JSON: the key \"name\" at column %d repeats" % (twice.index("\"name\"", twice.index("\"name\"") + 1) + 1))

    # -- the schema -----------------------------------------------------------------------
    def schema_case(name, fields, message, config=None, variant="ParseError", raw=None, note=""):
        out.append(refuse(name, [schema_commit(fields, config)], variant, at(0, M + 1, message), note) if raw is None
                   else refuse(name, [edit(first, M, lambda a: set_member(a["metaData"], "schemaString", raw))], variant, at(0, M + 1, message), note))

    def raw_schema(name, raw, message, variant="ParseError"):
        out.append(refuse(name, [edit(first, M, lambda a: set_member(a["metaData"], "schemaString", raw))], variant, at(0, M + 1, message)))

    raw_schema("schema: not a struct", dumps({"type": "a", "fields": []}), "the schema spells the type \"a\" where a struct is asked for")
    raw_schema("schema: no type", dumps({"fields": []}), "type is missing")
    raw_schema("schema: no fields", dumps({"type": "struct"}), "fields is missing")
    raw_schema("schema: fields an object", dumps({"type": "struct", "fields": {}}), "fields is an object, not an array")
    raw_schema("schema: a field that is a number", dumps({"type": "struct", "fields": [5]}), "the schema holds a field that is a number, not an object")
    raw_schema("schema: a field that is an array", dumps({"type": "struct", "fields": [[]]}), "the schema holds a field that is an array, not an object")
    raw_schema("schema: a field that is a string", dumps({"type": "struct", "fields": ["x"]}), "the schema holds a field that is a string, not an object")
    schema_case("schema: two columns named alike", [field("id", "long"), field("id", "string")], "the schema has two columns named \"id\"")
    schema_case("schema: two fields named alike in a column",
                [field("s", struct([field("x", "long"), field("x", "long")]))], "the schema has two fields named \"x\" in the column \"s\"")
    schema_case("schema: a field without a name", [dict(type="long", nullable=True)], "name is missing")
    schema_case("schema: a field whose name is a number", [dict(name=5, type="long", nullable=True)], "name is a number, not a string")
    schema_case("schema: a field without nullable", [dict(name="a", type="long")], "nullable is missing")
    schema_case("schema: a field whose nullable is a string", [dict(name="a", type="long", nullable="yes")], "nullable is a string, not a boolean")
    schema_case("schema: a field whose nullable is null", [dict(name="a", type="long", nullable=None)], "nullable is null, not a boolean")
    schema_case("schema: a field without a type", [dict(name="a", nullable=True)], "the column \"a\" names no type")
    schema_case("schema: metadata that is not an object", [dict(name="a", type="long", nullable=True, metadata=[])], "metadata is an array, not an object")
    schema_case("schema: a type that is a number", [dict(name="a", type=5, nullable=True)], "the type of the column \"a\" is a number, not a type's name or a type definition")
    schema_case("schema: a type that is an array", [dict(name="a", type=[], nullable=True)], "the type of the column \"a\" is an array, not a type's name or a type definition")
    schema_case("schema: a type that is null", [dict(name="a", type=None, nullable=True)], "the type of the column \"a\" is null, not a type's name or a type definition")
    schema_case("schema: a type that is true", [dict(name="a", type=True, nullable=True)], "the type of the column \"a\" is a boolean, not a type's name or a type definition")
    schema_case("schema: an array without its element type", [field("a", {"type": "array"})], "the array of the column \"a\" names no elementType")
    schema_case("schema: an array whose containsNull is a string", [field("a", {"type": "array", "elementType": "long", "containsNull": "yes"})], "containsNull is a string, not a boolean")
    schema_case("schema: a struct without fields", [field("s", {"type": "struct"})], "fields is missing")
    schema_case("schema: a struct whose fields are an object", [field("s", {"type": "struct", "fields": {}})], "fields is an object, not an array")
    schema_case("schema: a struct whose type is not spelled", [field("s", {"fields": []})], "type is missing")
    schema_case("schema: a column nested deeper than 64 types", [field("s", deep_struct(65))],
                "the column \"%s\" nests deeper than 64 types, which this reader does not carry" % ".".join(["s"] * 65), variant="Unsupported")
    schema_case("schema: a nested struct that is not a struct", [field("s", {"type": "struct", "fields": [field("x", {"type": "q", "fields": []})]})],
                "the column \"s.x\" has the type \"q\", which this reader does not carry", variant="Unsupported")
    schema_case("schema: an array's element that is not a type", [field("s", {"type": "array", "elementType": 5})],
                "the type of the column \"s.element\" is a number, not a type's name or a type definition")
    schema_case("schema: an array's element without a type", [field("s", {"type": "array", "elementType": {"type": "q"}})],
                "the column \"s.element\" has the type \"q\", which this reader does not carry", variant="Unsupported")
    for label, type_ in (
        ("binary", "binary"), ("map", "map"), ("variant", "variant"), ("void", "void"),
        ("timestamp_ntz", "timestamp_ntz"), ("geometry", "geometry"), ("geography", "geography"),
        ("a type never heard of", "someNewType"),
        ("timestamp without a zone, spelled with spaces", "timestamp without time zone"),
        ("an integer spelled as int", "int"),
    ):
        schema_case("schema: a column of type %s" % label, [field("b", type_)],
                    "the column \"b\" has the type \"%s\", which this reader does not carry" % type_, variant="Unsupported")
    schema_case("schema: a map spelled as a definition", [field("m", {"type": "map", "keyType": "string", "valueType": "long"})],
                "the column \"m\" has the type \"map\", which this reader does not carry", variant="Unsupported")
    schema_case("schema: a type widened", [field("w", "long", metadata={"delta.typeChanges": [{"fromType": "integer", "toType": "long"}]})],
                "the column \"w\" widened its type, which this reader does not convert", variant="Unsupported")
    for spelled in ("decimal", "decimal(10)", "decimal(a,2)", "decimal(10,2,3)", "decimal(+10,2)", "decimal(10, 2", "decimal10,2)", "decimal()", "decimal(1.5,2)", "decimal( ,2)",
                    "decimal(10,x)", "decimal(010,2)", "decimal(10,02)"):
        schema_case("schema: a decimal spelled %s" % spelled, [field("d", spelled)], "the column \"d\" spells its decimal as \"%s\"" % spelled)
    for precision, scale in ((0, 0), (39, 1), (10, 11), (10, -1), (-1, 0)):
        schema_case("schema: a decimal (%d, %d) outside the limits" % (precision, scale), [field("d", "decimal(%d,%d)" % (precision, scale))],
                    "the column \"d\" is decimal(%d,%d), outside precision 1 to 38 and scale 0 to its precision" % (precision, scale))
    schema_case("schema: a decimal of 35 digits", [field("d", "decimal(35,2)")],
                "the column \"d\" is decimal(35,2), whose 35 digits the library's decimal does not hold exactly", variant="Unsupported")
    schema_case("schema: a nested decimal of 38 digits", [field("s", {"type": "array", "elementType": "decimal(38,0)"})],
                "the column \"s.element\" is decimal(38,0), whose 38 digits the library's decimal does not hold exactly", variant="Unsupported")
    # under the name mapping
    mapped = {"delta.columnMapping.mode": "name"}
    PN = "delta.columnMapping.physicalName"
    schema_case("mapping: a column without a physical name", [field("a", "long", metadata={"delta.columnMapping.id": 1})],
                "the column \"a\" names no physical name under the name mapping", config=mapped)
    schema_case("mapping: a column without metadata", [field("a", "long")], "the column \"a\" names no physical name under the name mapping", config=mapped)
    schema_case("mapping: an empty physical name", [field("a", "long", metadata={PN: ""})], "the column \"a\" names an empty physical name", config=mapped)
    schema_case("mapping: a physical name that is a number", [field("a", "long", metadata={PN: 7})],
                "the metadata of the column \"a\" spells its physical name as a number, not a string", config=mapped)
    schema_case("mapping: a physical name that is null", [field("a", "long", metadata={PN: None})],
                "the metadata of the column \"a\" spells its physical name as null, not a string", config=mapped)
    schema_case("mapping: a nested field renamed",
                [field("s", struct([field("x", "long", metadata={PN: "col-1"})]), metadata={PN: "col-2"})],
                "the column \"s.x\" has the physical name \"col-1\", and the plan carries the physical names of top-level columns only", config=mapped, variant="Unsupported")
    schema_case("mapping: a nested field without a physical name", [field("s", struct([field("x", "long")]), metadata={PN: "col-2"})],
                "the column \"s.x\" names no physical name under the name mapping", config=mapped)
    schema_case("mapping: an element's field renamed",
                [field("arr", {"type": "array", "elementType": struct([field("x", "long", metadata={PN: "col-1"})])}, metadata={PN: "col-3"})],
                "the column \"arr.element.x\" has the physical name \"col-1\", and the plan carries the physical names of top-level columns only", config=mapped, variant="Unsupported")

    # -- paths ----------------------------------------------------------------------------
    def path_case(name, spelled, message, variant="Unsupported"):
        one(name, edit(first, A, lambda a: a["add"].update({"path": spelled})), variant, at(0, A + 1, message))

    path_case("path: empty", "", "the path is empty", "ParseError")
    path_case("path: a file URI", "file:///elsewhere/part.parquet", "the path \"file:///elsewhere/part.parquet\" is absolute, and this reader reads table-relative paths only")
    path_case("path: an object-store URI", "s3://bucket/part.parquet", "the path \"s3://bucket/part.parquet\" is absolute, and this reader reads table-relative paths only")
    path_case("path: a leading slash", "/table/part.parquet", "the path \"/table/part.parquet\" is absolute, and this reader reads table-relative paths only")
    path_case("path: a leading backslash", "\\\\server\\share\\part.parquet", "the path \"\\\\server\\share\\part.parquet\" is absolute, and this reader reads table-relative paths only")
    path_case("path: a drive letter", "C:/tables/part.parquet", "the path \"C:/tables/part.parquet\" is absolute, and this reader reads table-relative paths only")
    path_case("path: a scheme with digits and signs", "s3+bn7-z.9://bucket/x", "the path \"s3+bn7-z.9://bucket/x\" is absolute, and this reader reads table-relative paths only")
    path_case("path: a parent segment", "../part.parquet", "the path \"../part.parquet\" decodes to \"../part.parquet\", which has a .. segment and climbs out of the table")
    path_case("path: a parent segment inside", "a/../part.parquet", "the path \"a/../part.parquet\" decodes to \"a/../part.parquet\", which has a .. segment and climbs out of the table")
    path_case("path: a parent segment spelled with escapes", "a/%2E%2E/part.parquet", "the path \"a/%2E%2E/part.parquet\" decodes to \"a/../part.parquet\", which has a .. segment and climbs out of the table")
    path_case("path: a parent segment after a backslash", "a\\..\\part.parquet", "the path \"a\\..\\part.parquet\" decodes to \"a\\..\\part.parquet\", which has a .. segment and climbs out of the table")
    path_case("path: a parent segment lower-cased with escapes", "a/%2e%2e/part.parquet", "the path \"a/%2e%2e/part.parquet\" decodes to \"a/../part.parquet\", which has a .. segment and climbs out of the table")
    path_case("path: a parent segment that is a whole name", "..", "the path \"..\" decodes to \"..\", which has a .. segment and climbs out of the table")
    path_case("path: an escape that is not hexadecimal", "part%2Gparquet", "the path \"part%2Gparquet\" has a percent escape that is not two hexadecimal digits", "ParseError")
    path_case("path: an escape with one digit", "part%2", "the path \"part%2\" has a percent escape that is not two hexadecimal digits", "ParseError")
    path_case("path: a lone percent sign", "part%", "the path \"part%\" has a percent escape that is not two hexadecimal digits", "ParseError")
    path_case("path: a percent sign and a non-ASCII character", "part%é", "the path \"part%é\" has a percent escape that is not two hexadecimal digits", "ParseError")
    path_case("path: an escape to bytes that are not UTF-8", "part%FF.parquet", "the path \"part%FF.parquet\" has bytes that are not well-formed UTF-8", "ParseError")
    path_case("path: an escape to a cut character", "part%C3.parquet", "the path \"part%C3.parquet\" has bytes that are not well-formed UTF-8", "ParseError")
    path_case("path: an escape to a NUL byte", "part%00.parquet", "the path \"part%00.parquet\" decodes to a path holding a NUL byte", "ParseError")
    path_case("path: decoding to a leading slash", "%2Ftable/part.parquet", "the path \"%2Ftable/part.parquet\" decodes to \"/table/part.parquet\", which is absolute, and this reader reads table-relative paths only")
    path_case("path: decoding to a scheme", "http%3A%2F%2Felsewhere%2Fpart.parquet", "the path \"http%3A%2F%2Felsewhere%2Fpart.parquet\" decodes to \"http://elsewhere/part.parquet\", which is absolute, and this reader reads table-relative paths only")
    path_case("path: decoding to a parent segment", "%2E%2E/part.parquet", "the path \"%2E%2E/part.parquet\" decodes to \"../part.parquet\", which has a .. segment and climbs out of the table")
    out.append(refuse("remove: an absolute path",
                      [first + [{"remove": {"path": "file:///elsewhere/part.parquet", "dataChange": True}}]], "Unsupported",
                      at(0, 5, "the path \"file:///elsewhere/part.parquet\" is absolute, and this reader reads table-relative paths only")))

    # -- the remove action ----------------------------------------------------------------
    def remove_case(name, remove, message, variant="ParseError"):
        out.append(refuse(name, [first + [{"remove": remove}]], variant, at(0, 5, message)))

    base_remove = {"path": path, "dataChange": True}
    remove_case("remove: dataChange missing", {"path": path}, "dataChange is missing")
    remove_case("remove: dataChange a number", {"path": path, "dataChange": 1}, "dataChange is a number, not a boolean")
    remove_case("remove: path missing", {"dataChange": True}, "path is missing")
    remove_case("remove: a negative size", dict(base_remove, size=-1), "the size of the removed file \"%s\" is negative" % path)
    remove_case("remove: a size that is a string", dict(base_remove, size="5"), "size is a string, not a 64-bit integer")
    remove_case("remove: deletionTimestamp a string", dict(base_remove, deletionTimestamp="x"), "deletionTimestamp is a string, not a 64-bit integer")
    remove_case("remove: extendedFileMetadata without what it promises", dict(base_remove, extendedFileMetadata=True),
                "the remove of the file \"%s\" names extendedFileMetadata without the partition values or the size it promises" % path)
    remove_case("remove: extendedFileMetadata with the size only", dict(base_remove, extendedFileMetadata=True, size=5),
                "the remove of the file \"%s\" names extendedFileMetadata without the partition values or the size it promises" % path)
    remove_case("remove: extendedFileMetadata a string", dict(base_remove, extendedFileMetadata="yes"), "extendedFileMetadata is a string, not a boolean")
    remove_case("remove: partitionValues an array", dict(base_remove, partitionValues=[]), "partitionValues is an array, not an object")
    remove_case("remove: a tag that is a number", dict(base_remove, tags={"k": 5}), "tags holds a number under \"k\", not a string")
    remove_case("remove: stats a number", dict(base_remove, stats=5), "stats is a number, not a string")
    remove_case("remove: a deletion vector of no known storage type",
                dict(base_remove, deletionVector={"storageType": "r", "pathOrInlineDv": "x", "sizeInBytes": 1, "cardinality": 1}),
                "a deletion vector has the storage type \"r\", which this reader does not read", "Unsupported")

    # -- the actions read past ------------------------------------------------------------
    def past(name, action, message, variant="ParseError"):
        out.append(refuse(name, [first + [action]], variant, at(0, 5, message)))

    cdc = {"path": "_change_data/cdc-1.parquet", "partitionValues": {}, "size": 100, "dataChange": False}
    past("cdc: a negative size", {"cdc": dict(cdc, size=-1)}, "the size of the change data file is -1, which is negative")
    past("cdc: size missing", {"cdc": {"path": "_change_data/cdc-1.parquet"}}, "size is missing")
    past("cdc: path a number", {"cdc": dict(cdc, path=5)}, "path is a number, not a string")
    past("cdc: dataChange missing", {"cdc": {k: v for k, v in cdc.items() if k != "dataChange"}}, "dataChange is missing")
    past("cdc: a tag that is a number", {"cdc": dict(cdc, tags={"k": 5})}, "tags holds a number under \"k\", not a string")
    past("cdc: a partition value that is a number", {"cdc": dict(cdc, partitionValues={"k": 5})}, "partitionValues holds a number under \"k\", not a string")
    past("txn: appId missing", {"txn": {"version": 1}}, "appId is missing")
    past("txn: version a string", {"txn": {"appId": "a", "version": "1"}}, "version is a string, not a 64-bit integer")
    past("txn: lastUpdated a fraction", {"txn": {"appId": "a", "version": 1, "lastUpdated": 1.5}}, "lastUpdated is a number, not a 64-bit integer")
    past("setTransaction: appId a number", {"setTransaction": {"appId": 5, "version": 1}}, "appId is a number, not a string")
    past("domainMetadata: configuration missing", {"domainMetadata": {"domain": "d", "removed": False}}, "configuration is missing")
    past("domainMetadata: removed a string", {"domainMetadata": {"domain": "d", "configuration": "{}", "removed": "no"}}, "removed is a string, not a boolean")
    past("domainMetadata: domain a number", {"domainMetadata": {"domain": 5, "configuration": "{}", "removed": False}}, "domain is a number, not a string")

    # -- deletion vectors -----------------------------------------------------------------
    def dv_case(name, descriptor, message, variant="ParseError"):
        one(name, edit(first, A, lambda a: a["add"].update({"deletionVector": descriptor})), variant, at(0, A + 1, message))

    def stored(**extra):
        out = {"storageType": "u", "pathOrInlineDv": Z_UUID, "offset": 1, "sizeInBytes": 36, "cardinality": 2}
        out.update(extra)
        return {k: v for k, v in out.items() if v is not None}

    dv_case("vector: storageType missing", {k: v for k, v in stored().items() if k != "storageType"}, "storageType is missing")
    dv_case("vector: storageType a number", stored(storageType=1), "storageType is a number, not a string")
    dv_case("vector: pathOrInlineDv missing", {k: v for k, v in stored().items() if k != "pathOrInlineDv"}, "pathOrInlineDv is missing")
    dv_case("vector: sizeInBytes missing", {k: v for k, v in stored().items() if k != "sizeInBytes"}, "sizeInBytes is missing")
    dv_case("vector: cardinality a string", stored(cardinality="1"), "cardinality is a string, not a 64-bit integer")
    dv_case("vector: offset a fraction", stored(offset=1.5), "offset is a number, not a 64-bit integer")
    dv_case("vector: a negative sizeInBytes", stored(sizeInBytes=-1), "a deletion vector's sizeInBytes is -1, which is negative")
    dv_case("vector: a negative cardinality", stored(cardinality=-1), "a deletion vector's cardinality is -1, which is negative")
    dv_case("vector: a negative offset", stored(offset=-1), "a deletion vector's offset is -1, which is negative")
    dv_case("vector: a path shorter than a UUID", stored(pathOrInlineDv="short"), "a deletion vector's pathOrInlineDv \"short\" is shorter than the 20 characters its UUID takes")
    dv_case("vector: a path whose end is not Z85", stored(pathOrInlineDv="_" * 20),
            "a deletion vector's pathOrInlineDv ends in \"____________________\", which is not the Z85 text of its UUID")
    dv_case("vector: a path whose end spells too many bits", stored(pathOrInlineDv="#" * 20),
            "a deletion vector's pathOrInlineDv ends in \"####################\", which is not the Z85 text of its UUID")
    dv_case("vector: a prefix that climbs out", stored(pathOrInlineDv="../" + Z_UUID),
            "a deletion vector lies in the file \"../%s\", whose path has a .. segment and climbs out of the table" % Z_UUID_FILE, "Unsupported")
    dv_case("vector: a prefix that is absolute", stored(pathOrInlineDv="s3://bucket/" + Z_UUID),
            "a deletion vector lies in the file \"s3://bucket/%s\", whose path is absolute, and this reader reads table-relative paths only" % Z_UUID_FILE, "Unsupported")
    dv_case("vector: stored under an absolute path", {"storageType": "p", "pathOrInlineDv": "file:///elsewhere/deletion_vector_x.bin", "sizeInBytes": 1, "cardinality": 1, "offset": 1},
            "a deletion vector lies under the absolute path \"file:///elsewhere/deletion_vector_x.bin\", and this reader reads table-relative paths only", "Unsupported")
    dv_case("vector: an inline vector carrying an offset", {"storageType": "i", "pathOrInlineDv": Z_UUID, "sizeInBytes": 1, "cardinality": 1, "offset": 0},
            "an inline deletion vector carries the offset 0, where the format leaves an inline vector none")
    dv_case("vector: an inline vector whose text is not Z85", {"storageType": "i", "pathOrInlineDv": "not z85", "sizeInBytes": 1, "cardinality": 1},
            "an inline deletion vector's pathOrInlineDv \"not z85\" is not Z85 text")
    dv_case("vector: an inline vector with a character outside the alphabet", {"storageType": "i", "pathOrInlineDv": "abcd_", "sizeInBytes": 1, "cardinality": 1},
            "an inline deletion vector's pathOrInlineDv \"abcd_\" is not Z85 text")
    dv_case("vector: an inline vector whose text spells too many bits", {"storageType": "i", "pathOrInlineDv": "#" * 20, "sizeInBytes": 1, "cardinality": 1},
            "an inline deletion vector's pathOrInlineDv \"####################\" is not Z85 text")
    long_inline = Z_UUID * 3 + "ab^"
    dv_case("vector: an inline vector whose text is long", {"storageType": "i", "pathOrInlineDv": long_inline, "sizeInBytes": 16, "cardinality": 1},
            "an inline deletion vector's pathOrInlineDv \"%s…\" is not Z85 text" % long_inline[:48])
    dv_case("vector: a storage type never heard of", stored(storageType="x"), "a deletion vector has the storage type \"x\", which this reader does not read", "Unsupported")

    # -- readings that pin what is read past, replaced or ordered --------------------------
    def both(name, commits, note=""):
        out.append(reads(name, commits, note))

    def edit_add(mutate):
        return edit(first, A, lambda a: mutate(a["add"]))

    both("read past: an action never heard of", [first[:1] + [{"somethingNew": {"a": 1}}] + first[1:]])
    both("read past: an action whose value is anything", [first[:1] + [{"somethingNew": [1, 2]}] + first[1:], second, third])
    both("read past: a checkpoint metadata action", [first[:1] + [{"checkpointMetadata": {"version": 0, "tags": {}}}] + first[1:]])
    both("read past: a sidecar action", [first[:1] + [{"sidecar": {"path": "x.parquet", "sizeInBytes": 1, "modificationTime": 1}}] + first[1:]])
    both("read past: cdc, txn, setTransaction and domainMetadata", [first + [
        {"cdc": dict(cdc, partitionValues={"k": "v"}, tags={"t": "1"})},
        {"txn": {"appId": "3ba13872-2d47-4e17-86a0-21afd2a22395", "version": 364475, "lastUpdated": 1700000000000}},
        {"setTransaction": {"appId": "a", "version": 1}},
        {"domainMetadata": {"domain": "delta.clustering", "configuration": "{\"clusteringColumns\":[[\"a\"]]}", "removed": False}},
    ], second, third])
    both("read past: a commitInfo holding anything", [[{"commitInfo": {}}] + first[1:], second, third])
    both("read past: an add's optional members", [edit_add(lambda a: a.update({
        "tags": None, "stats": None, "baseRowId": 7, "defaultRowCommitVersion": 0, "clusteringProvider": "liquid",
        "stats_parsed": {"numRecords": 3}, "size": 5})), second, third])
    both("read past: tags that are null or a string", [edit_add(lambda a: a.update({"tags": {"a": None, "b": "x"}})), second, third])
    both("read past: a negative modification time", [edit_add(lambda a: a.update({"modificationTime": -1})), second, third])
    both("read past: a remove's optional members", [first + [{"remove": {
        "path": "gone.parquet", "deletionTimestamp": None, "dataChange": False, "extendedFileMetadata": False,
        "partitionValues": {"k": None}, "size": 0, "stats": None, "tags": {"k": None}}}], second, third])
    both("read past: a remove of a file that is not present",
         [first, second + [{"remove": {"path": "never-there.parquet", "dataChange": True, "deletionTimestamp": 1}}], third],
         "a remove of a file that is not present is not an error")
    both("read past: a remove with everything it can carry", [first + [{"remove": dict(
        base_remove, extendedFileMetadata=True, partitionValues={}, size=5, deletionTimestamp=1, tags={"k": "v"},
        stats="{}", deletionVector=None)}], second, third])
    both("read past: a remove whose extendedFileMetadata is null",
         [first + [{"remove": dict(base_remove, extendedFileMetadata=None, deletionTimestamp=None)}], second, third])
    both("read past: a cdc file", [first + [{"cdc": cdc}], second, third])
    both("read past: an empty commit", [first, [], second, third])
    both("read past: a commit holding only a commitInfo", [first, [first[COMMIT_INFO]], third])
    both("read past: a name and a description on the table", [edit(first, M, lambda a: a["metaData"].update({"name": "t", "description": "d"})), second, third])
    both("read past: a property never heard of", [edit(first, M, lambda a: a["metaData"].update({"configuration": {"delta.someProperty": "x", "other": None}})), second, third])
    both("read past: an option of the format", [edit(first, M, lambda a: a["metaData"].update({"format": {"provider": "parquet", "options": {"k": None}}})), second, third])
    light = copy.deepcopy(meta)
    for key in ("name", "description", "createdTime"):
        del light[key]
    light["configuration"] = {}
    both("a metadata without its optional members", [[first[COMMIT_INFO], first[PROTOCOL], {"metaData": light}, first[ADD]]])
    out.append(text_case("blank lines between the actions",
                         ["\n" + lines[0] + "\n\n  \n" + "\n".join(lines[1:]) + "\n\n\n"], "reads", "blank lines are passed over"))
    out.append(text_case("no newline after the last action", ["\n".join(lines)], "reads", ""))
    out.append(text_case("lines ending in carriage return and newline", ["\r\n".join(lines) + "\r\n"], "reads", ""))
    out.append(text_case("spaces around the actions", ["  " + lines[0] + "  \n\t" + "\n".join(lines[1:]) + "\t\n"], "reads", ""))
    out.append(text_case("a commit of blanks only after the first", ["\n".join(lines) + "\n", "\n \n"], "reads", ""))

    # a file added again while present keeps its place with its new information
    readd = copy.deepcopy(first[ADD])
    readd["add"]["size"] = 999
    out.append(reads("a file added again while present", [first, [readd], third], "it keeps its place, with its new size"))
    out.append(reads("a file removed and added in one commit",
                    [first, [{"remove": dict(base_remove, deletionTimestamp=1)}, copy.deepcopy(first[ADD])], third],
                    "it leaves with its old information and joins with its new, at the end"))
    out.append(reads("a file added and removed in one commit",
                    [first, second, [{"add": dict(copy.deepcopy(add), path="later.parquet")}, {"remove": {"path": "later.parquet", "dataChange": False}}]]))
    out.append(reads("a file removed in a later commit", [first, [{"remove": dict(base_remove, deletionTimestamp=1)}], third]))
    out.append(reads("a file removed twice", [first, [{"remove": dict(base_remove)}, {"remove": dict(base_remove, path="later.parquet")}]]))
    out.append(reads("a file added again after a remove", [first, [{"remove": dict(base_remove)}], [copy.deepcopy(first[ADD])]]))
    grown = copy.deepcopy(meta)
    grown["schemaString"] = dumps(struct([field("id", "long"), field("name", "string"), field("c", "double")]))
    grown["configuration"] = {"delta.appendOnly": "true"}
    out.append(reads("a later metaData replaces the earlier one", [first, [first[COMMIT_INFO], {"metaData": grown}], third]))
    out.append(reads("the commitInfo after the actions", [first[1:] + [first[0]], second, third]))
    out.append(reads("the actions in another order", [[first[ADD], first[META], first[PROTOCOL], first[COMMIT_INFO]], second, third]))
    out.append(reads("a log of one commit", [first]))

    # partition values
    partitioned = copy.deepcopy(meta)
    partitioned["schemaString"] = dumps(struct([field("id", "long"), field("kind", "string"), field("day", "date")]))
    partitioned["partitionColumns"] = ["kind", "day"]

    def partition_reads(name, values, path_="kind=x/day=2024-01-02/part.parquet", note=""):
        padd = copy.deepcopy(add)
        padd["path"] = path_
        padd["partitionValues"] = values
        out.append(reads(name, [[first[COMMIT_INFO], first[PROTOCOL], {"metaData": partitioned}, {"add": padd}]], note))

    partition_reads("partition values in the table's order, an extra key after",
                    {"day": "2024-01-02", "kind": "x", "extra": "e"})
    partition_reads("a null partition value and the name the format gives it", {"kind": None, "day": "__HIVE_DEFAULT_PARTITION__"})
    partition_reads("an empty and an escaped partition value answer as written", {"kind": "", "day": "a b/c%d"})
    partition_reads("partition values in the table's order with two extra keys", {"z": "1", "day": "d", "a": "2", "kind": "k"})
    partition_reads("values under names that are not partition columns", {"x": "1"}, path_="part.parquet")
    padd = copy.deepcopy(add)
    padd["path"] = "b%20c=y/part%20x.parquet"
    both("a percent-encoded path decodes once", [[first[COMMIT_INFO], first[PROTOCOL], first[META], {"add": padd}]])
    padd = copy.deepcopy(add)
    padd["path"] = "M%C3%BCnchen/%E6%97%A5%E6%9C%AC/part.parquet"
    both("a path whose escapes spell non-ASCII text", [[first[COMMIT_INFO], first[PROTOCOL], first[META], {"add": padd}]])
    padd = copy.deepcopy(add)
    padd["path"] = "ts=2024-01-02T03%253A04%253A05.006000Z/a%2525b/part.parquet"
    both("a doubly-encoded path decodes once, as the reference writes it", [[first[COMMIT_INFO], first[PROTOCOL], first[META], {"add": padd}]],
         "the decoded path is what lies on disk")
    padd = copy.deepcopy(add)
    padd["path"] = "a/b:c/part.parquet"
    both("a colon after a slash is no scheme", [[first[COMMIT_INFO], first[PROTOCOL], first[META], {"add": padd}]])
    padd = copy.deepcopy(add)
    padd["path"] = "a/./b/part.parquet"
    both("a dot segment stays", [[first[COMMIT_INFO], first[PROTOCOL], first[META], {"add": padd}]])
    padd = copy.deepcopy(add)
    padd["path"] = "..hidden/part.parquet"
    both("a name that starts with two dots is no parent segment", [[first[COMMIT_INFO], first[PROTOCOL], first[META], {"add": padd}]])
    padd = copy.deepcopy(add)
    padd["path"] = "a..b/part.parquet"
    both("two dots inside a name are no parent segment", [[first[COMMIT_INFO], first[PROTOCOL], first[META], {"add": padd}]])

    # schema readings
    def schema_reads(name, fields, note="", config=None, physical=None):
        commit = schema_commit(fields, config)
        out.append(reads(name, [commit], note))
        if physical is not None:
            out[-1]["physical_names"] = physical

    schema_reads("every type the reader carries", [
        field("b", "boolean"), field("i8", "byte"), field("i16", "short"), field("i32", "integer"), field("i64", "long"),
        field("f", "float"), field("d", "double"), field("s", "string"), field("date", "date"), field("ts", "timestamp"),
        field("dec", "decimal(10,2)"), field("dec34", "decimal(34, 0)"), field("dec1", "decimal(1,1)"), field("dec38", "decimal(34,34)"),
        field("arr", {"type": "array", "elementType": "long", "containsNull": False}),
        field("st", struct([field("x", "long", False), field("y", "string")])),
        field("arr_st", {"type": "array", "elementType": struct([field("x", "long")])}),
        field("st_arr", struct([field("a", {"type": "array", "elementType": {"type": "array", "elementType": "integer"}})])),
        field("arr_ts", {"type": "array", "elementType": {"type": "array", "elementType": "date"}}),
        field("req", "long", False),
    ])
    schema_reads("a decimal with blanks around its numbers", [field("d", "decimal( 7 , 3 )")])
    schema_reads("a decimal of one digit and no scale", [field("d", "decimal(1,0)")])
    schema_reads("an array whose containsNull is null", [field("a", {"type": "array", "elementType": "long", "containsNull": None})])
    # the column itself is the first of the 64 types, and the struct under
    # it the other 63
    schema_reads("a column nested 64 types deep", [field("s", deep_struct(63))])
    schema_reads("a field without metadata and an array without containsNull", [dict(name="a", type={"type": "array", "elementType": "string"}, nullable=False)])
    schema_reads("a column named with blanks, dots and non-ASCII text", [field("a b.c", "long"), field("ünïcödé", "string"), field("日本語", "string")])
    schema_reads("an empty schema", [], "a table with no column")
    schema_reads("a type change recorded under another key", [field("w", "long", metadata={"other": "x"})])
    schema_reads("the id of a column under the mapping, without the mapping", [field("a", "long", metadata={"delta.columnMapping.id": 1, "delta.columnMapping.physicalName": "col-a"})])
    schema_reads("a nested field keeping its name under the mapping",
                 [field("s", struct([field("x", "long", metadata={PN: "x"})]), metadata={PN: "col-s"})],
                 "a nested field whose physical name is its own name loses nothing", config=mapped, physical={"s": "col-s"})
    schema_reads("an array under the mapping", [field("arr", {"type": "array", "elementType": "long"}, metadata={PN: "col-arr"})],
                 "an array's element has no name to map", config=mapped, physical={"arr": "col-arr"})

    # the name mapping
    named = [field("a", "long", metadata={"delta.columnMapping.id": 1, PN: "col-aaa"}),
             field("b c", "string", metadata={"delta.columnMapping.id": 2, PN: "col-bbb"})]

    def mapping_reads(name, config, protocol, note="", values=None, path_="ab/part.parquet"):
        commit = schema_commit(named, config)
        if protocol is not None:
            commit = edit(commit, P, lambda a: set_member(a, "protocol", protocol))
        commit = edit(commit, M, lambda a: a["metaData"].update({"partitionColumns": ["b c"]}))
        if values is not None:
            commit = edit(commit, A, lambda a: a["add"].update({"partitionValues": values, "path": path_}))
        out.append(reads(name, [commit], note))
        out[-1]["physical_names"] = {"a": "col-aaa", "b c": "col-bbb"}

    mapping_reads("the name mapping", {"delta.columnMapping.mode": "name", "delta.columnMapping.maxColumnId": "2"},
                  {"minReaderVersion": 2, "minWriterVersion": 5}, "partition values are keyed by physical names", {"col-bbb": "y"})
    mapping_reads("the name mapping under reader 3", {"delta.columnMapping.mode": "name"},
                  {"minReaderVersion": 3, "minWriterVersion": 7, "readerFeatures": ["columnMapping"], "writerFeatures": ["columnMapping"]})
    mapping_reads("the name mapping with a partition value keyed by no column", {"delta.columnMapping.mode": "name"},
                  {"minReaderVersion": 2, "minWriterVersion": 5},
                  "a key that names no column of the table stays as written, after the partition columns",
                  {"col-bbb": "y", "stranger": "z"})
    mapping_reads("the name mapping on a protocol that never heard of it", {"delta.columnMapping.mode": "name"},
                  {"minReaderVersion": 1, "minWriterVersion": 2}, "the property is honoured wherever it is set")
    for name, config, note in (
        ("physical names spelled but no mapping active", {"delta.columnMapping.mode": "none"}, ""),
        ("physical names spelled and no mode at all", {"delta.columnMapping.maxColumnId": "2"}, ""),
        ("a mapping mode spelled null", {"delta.columnMapping.mode": None}, ""),
    ):
        out.append(reads(name, [schema_commit(named, config)], note))
        out[-1]["physical_names"] = {}

    # deletion vectors in the plan
    def vector_reads(name, descriptor, positions, note=""):
        out.append(reads(name, [edit(first, A, lambda a: a["add"].update({"deletionVector": descriptor})), second, third], note))
        out[-1]["vectors"] = {path: positions}

    vector_reads("an inline deletion vector", {"storageType": "i", "pathOrInlineDv": Z_INLINE, "sizeInBytes": 44, "cardinality": 6}, [3, 4, 7, 11, 18, 29])
    vector_reads("a deletion vector in a file", {"storageType": "u", "pathOrInlineDv": "ab^-aqEH.-t@S}K{vb[*k^", "offset": 4, "sizeInBytes": 40, "cardinality": 6}, [3, 4, 7, 11, 18, 29])
    vector_reads("a deletion vector in a file with a null offset", {"storageType": "u", "pathOrInlineDv": Z_UUID, "offset": None, "sizeInBytes": 36, "cardinality": 2}, [0, 9])
    vector_reads("a deletion vector in a file with no offset", {"storageType": "u", "pathOrInlineDv": Z_UUID, "sizeInBytes": 36, "cardinality": 2}, [0, 9])
    vector_reads("a deletion vector without the feature in the protocol", stored(), [0, 9],
                 "the protocol says reader 1: the vector is honoured anyway, as the reference reader honours it")
    vector_reads("a deletion vector with a size of zero and no rows", {"storageType": "u", "pathOrInlineDv": Z_UUID, "offset": 1, "sizeInBytes": 0, "cardinality": 0}, None)
    vector_reads("an inline vector whose declared size is not its decoded length",
                 {"storageType": "i", "pathOrInlineDv": Z_UUID, "sizeInBytes": 17, "cardinality": 2}, None,
                 "the size is kept as declared: the encoding pads a vector, and the reference reader reads it by its bitmap alone")
    return out
