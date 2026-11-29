"""Generate the reference corpus of Delta Lake tables under
``.github/fixtures/delta/reference`` with a JSON sidecar beside each table, the log cases
under ``.github/fixtures/delta/logs.json``, the deletion-vector decode vectors under
``.github/fixtures/delta/vectors.json`` and the malformed-input sweep under
``.github/fixtures/delta/sweep.json``, then verify all of it.

``make`` writes the corpus with the reference writer (deltalake 1.7.0): a
table's whole directory — its ``_delta_log``, its Parquet data files, and
any deletion-vector file — plus ``<table>.json``, which holds what the
reference *reader* itself answers for the table (version, protocol, schema,
partition columns, the active files, the snapshot's cells) and, for a table
the codec refuses, the exact variant and text of the refusal. Some tables
are derived from one the reference wrote, by a commit the generator appends
or patches — deletion vectors (the reference writer produces none on this
platform), paths outside the table, features the reference cannot switch on
— and the reference reader is asked about each of those too. A table's
random identifiers and clock stamps are re-spelled deterministically, so a
corpus generated again is the same bytes; ``verify`` proves the reference
reads the re-spelled tables to the same cells. Last comes the sweep (the
``sweep`` step builds it alone): every truncation of every commit file of
one small table, single-byte replacements and random byte strings, over the
commits and over one deletion-vector bitmap, each handed to a reference,
with its answer written down.

    uv run --no-project --with "deltalake" --with pyarrow --with tzdata --with pyroaring python -I -X utf8 .github/fixtures/delta/gen_fixtures.py make
    uv run --no-project --with "deltalake" --with pyarrow --with tzdata --with pyroaring python -I -X utf8 .github/fixtures/delta/gen_fixtures.py verify
    uv run --no-project --with "deltalake" --with pyarrow --with tzdata --with pyroaring python -I -X utf8 .github/fixtures/delta/gen_fixtures.py sweep
"""
import copy
import datetime
import decimal
import json
import os
import re
import shutil
import struct
import sys
import uuid
import zlib

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import deltatools as T  # noqa: E402

import pyarrow as pa  # noqa: E402
from deltalake import DeltaTable, write_deltalake  # noqa: E402
from deltalake.table import TableFeatures  # noqa: E402

REPO = os.path.dirname(os.path.dirname(os.path.dirname(HERE)))
FIX = os.path.join(HERE, "reference")
LOG = os.path.join(REPO, "_build", "delta_fixture_logs")
ST = pa.struct([("x", pa.int64()), ("y", pa.string())])
DV_CONFIG = {"delta.enableDeletionVectors": "true"}


def log(text):
    print(text, flush=True)


def dump(path, value):
    """JSON for a person to read, its members sorted by name so that a
    corpus generated again is the same bytes."""
    with open(path, "w", encoding="utf-8", newline="\n") as fh:
        json.dump(value, fh, ensure_ascii=False, indent=1, sort_keys=True)
        fh.write("\n")


def dump_compact(path, value):
    """JSON without blanks between the tokens: the log cases and the decode
    vectors are read by a test, not by a person, and the corpus has a size
    to keep."""
    with open(path, "w", encoding="utf-8", newline="\n") as fh:
        json.dump(value, fh, ensure_ascii=False, separators=(",", ":"), sort_keys=True)
        fh.write("\n")


# ---- tables the reference writer writes ------------------------------------------------


def rows_table(path):
    write_deltalake(path, pa.table({"id": [1, 2, 3], "name": ["a", "b", None]}), mode="error")


def appends_table(path):
    rows_table(path)
    write_deltalake(path, pa.table({"id": [4], "name": ["d"]}), mode="append")
    write_deltalake(path, pa.table({"id": [9, 8], "name": ["i", "h"]}), mode="append")


def overwrite_table(path):
    appends_table(path)
    write_deltalake(path, pa.table({"id": [100], "name": ["over"]}), mode="overwrite")
    write_deltalake(path, pa.table({"id": [101], "name": ["again"]}), mode="append")


def delete_rewrite_table(path):
    write_deltalake(path, pa.table({"id": list(range(20)), "g": ["a"] * 20}), mode="error")
    DeltaTable(path).delete("id < 3 or id = 7 or id = 11 or id = 18")


def dv_base_table(path):
    write_deltalake(path, pa.table({"id": list(range(40)), "g": ["a"] * 40}),
                    mode="error", configuration=DV_CONFIG)


def dv_partitioned_table(path):
    data = pa.table({"id": list(range(12)), "kind": ["x"] * 7 + ["y"] * 5})
    write_deltalake(path, data, mode="error", partition_by=["kind"], configuration=DV_CONFIG)


def partitioned_string_table(path):
    kinds = ["x", "y", None, "z", "x y", "a/b", "100%", "é", "a=b", "x"]
    write_deltalake(path, pa.table({"id": list(range(len(kinds))), "kind": kinds}),
                    mode="error", partition_by=["kind"])
    write_deltalake(path, pa.table({"id": [len(kinds)], "kind": ["y"]}), mode="append")


def partitioned_date_table(path):
    days = [datetime.date(2024, 1, 2), None, datetime.date(1999, 12, 31),
            datetime.date(2024, 1, 2), datetime.date(1, 1, 1), datetime.date(9999, 12, 31)]
    write_deltalake(path, pa.table({"id": list(range(len(days))), "day": pa.array(days, pa.date32())}),
                    mode="error", partition_by=["day"])


def partitioned_mixed_table(path):
    data = pa.table({
        "id": [1, 2, 3, 4, 5, 6],
        "kind": ["x", "y", "x", None, "z", "y"],
        "day": pa.array([None, datetime.date(2024, 1, 2), datetime.date(2024, 1, 2),
                         datetime.date(1999, 12, 31), datetime.date(2024, 1, 3),
                         datetime.date(2024, 1, 2)], pa.date32()),
    })
    write_deltalake(path, data, mode="error", partition_by=["kind", "day"])


def evolution_table(path):
    write_deltalake(path, pa.table({"a": [1, 2], "b": ["x", "y"]}), mode="error")
    write_deltalake(path, pa.table({"a": [3], "b": ["z"], "c": [1.5]}), mode="append", schema_mode="merge")


def nested_table(path):
    data = pa.table({
        "arr": pa.array([[1, 2], None, [3]], pa.list_(pa.int64())),
        "arr_s": pa.array([["a"], None, []], pa.list_(pa.string())),
        "arr_arr": pa.array([[[1], [2, 3]], None, []], pa.list_(pa.list_(pa.int32()))),
        "st": pa.array([{"x": 1, "y": "a"}, None, {"x": None, "y": None}], ST),
        "st_nested": pa.array([{"a": {"b": 1}, "c": [1, 2]}, None, None],
                              pa.struct([("a", pa.struct([("b", pa.int32())])), ("c", pa.list_(pa.int16()))])),
        "arr_st": pa.array([[{"x": 1, "y": "q"}], None, []], pa.list_(ST)),
        "k": [1, 2, 3],
    })
    write_deltalake(path, data, mode="error")


def types_table(path):
    D = decimal.Decimal
    stamp = pa.array([datetime.datetime(2024, 1, 2, 3, 4, 5, 6), None,
                      datetime.datetime(1969, 12, 31, 23, 59, 59, 999999)], pa.timestamp("us", tz="UTC"))
    data = pa.table({
        "b": pa.array([True, None, False], pa.bool_()),
        "i8": pa.array([1, None, -128], pa.int8()),
        "i16": pa.array([1, None, -32768], pa.int16()),
        "i32": pa.array([1, None, -2147483648], pa.int32()),
        "i64": pa.array([1, None, -9223372036854775808], pa.int64()),
        "i8max": pa.array([127, None, 0], pa.int8()),
        "i32max": pa.array([2147483647, None, 0], pa.int32()),
        "i64max": pa.array([9223372036854775807, None, 0], pa.int64()),
        "f32": pa.array([1.5, None, -3.25], pa.float32()),
        "f64": pa.array([1.5, None, -3.25], pa.float64()),
        "s": pa.array(["a", None, "éü日本"], pa.string()),
        "ls": pa.array(["a", None, "b"], pa.large_string()),
        "d10": pa.array([D("1.25"), None, D("-3.50")], pa.decimal128(10, 2)),
        "d34": pa.array([D("1.25"), None, D("-3.50")], pa.decimal128(34, 4)),
        "d0": pa.array([D("12"), None, None], pa.decimal128(10, 0)),
        "date": pa.array([datetime.date(2024, 1, 2), None, datetime.date(1, 1, 1)], pa.date32()),
        "ts": stamp,
        "ts_ms": pa.array([datetime.datetime(2024, 1, 2, 3, 4, 5), None, None], pa.timestamp("ms", tz="UTC")),
        "k": [1, 2, 3],
    })
    write_deltalake(path, data, mode="error")


def no_rows_table(path):
    write_deltalake(path, pa.table({"a": pa.array([], pa.int64()), "s": pa.array([], pa.string())}), mode="error")


def all_missing_table(path):
    missing = pa.table({
        "m": pa.array([None, None, None], pa.int64()),
        "s": pa.array([None, None, None], pa.string()),
        "f": pa.array([None, None, None], pa.float64()),
        "ts": pa.array([None, None, None], pa.timestamp("us", tz="UTC")),
    })
    write_deltalake(path, missing, mode="error")


def names_table(path):
    long_name = "n_" + "x" * 250
    columns = {
        long_name: [1],
        "ünïcödé_nâmé": ["é"],
        "日本語の列": ["日本"],
        "a b": ["space"],
        "a;b,c": ["punctuation"],
        "a'b\"c": ["quotes"],
        "a\\b": ["backslash"],
        "a\nb": ["newline"],
        "a\tb": ["tab"],
        "with.dot": ["dot"],
        "123": ["digits"],
    }
    write_deltalake(path, pa.table(columns), mode="error")


def strings_table(path):
    write_deltalake(path, pa.table({
        "s": ["", " ", "a" * 1000, "é", "🎵", "\u0001", "line\nbreak", "quote\"and\\backslash", None],
        "k": list(range(9)),
    }), mode="error")


def mapping_name_table(path):
    write_deltalake(path, pa.table({"a": [1, 2], "b c": ["x", "y"], "k": [1, 2]}),
                    mode="error", partition_by=["b c"],
                    configuration={"delta.columnMapping.mode": "name"})


def mapping_nested_table(path):
    write_deltalake(path, pa.table({"a": [1], "s": pa.array([{"x": 1, "y": "a"}], ST)}),
                    mode="error", configuration={"delta.columnMapping.mode": "name"})


def mapping_id_table(path):
    write_deltalake(path, pa.table({"a": [1, 2], "k": [1, 2]}), mode="error",
                    configuration={"delta.columnMapping.mode": "id"})


def timestamp_ntz_table(path):
    write_deltalake(path, pa.table({"ts": pa.array([datetime.datetime(2024, 1, 2, 3, 4, 5), None], pa.timestamp("us")),
                                    "k": [1, 2]}), mode="error")


def binary_table(path):
    write_deltalake(path, pa.table({"b": pa.array([b"\x00\x01", None, b""], pa.binary()), "k": [1, 2, 3]}), mode="error")


def map_table(path):
    write_deltalake(path, pa.table({"m": pa.array([[("k", 1)], None, []], pa.map_(pa.string(), pa.int64())),
                                    "k": [1, 2, 3]}), mode="error")


def void_table(path):
    write_deltalake(path, pa.table({"v": pa.array([None, None], pa.null()), "k": [1, 2]}), mode="error")


def decimal_38_table(path):
    write_deltalake(path, pa.table({"d": pa.array([decimal.Decimal("1.25"), None], pa.decimal128(38, 4)),
                                    "k": [1, 2]}), mode="error")


def append_only_table(path):
    write_deltalake(path, pa.table({"id": [1, 2]}), mode="error", configuration={"delta.appendOnly": "true"})
    write_deltalake(path, pa.table({"id": [3]}), mode="append")


def cdf_table(path):
    write_deltalake(path, pa.table({"id": [1, 2, 3, 4, 5], "v": [10, 20, 30, 40, 50]}), mode="error",
                    configuration={"delta.enableChangeDataFeed": "true"})
    dt = DeltaTable(path)
    dt.update(updates={"v": "v + 1"}, predicate="id < 3")
    dt.delete("id = 5")


def constraint_table(path):
    write_deltalake(path, pa.table({"id": [1, 2]}), mode="error")
    DeltaTable(path).alter.add_constraint({"id_check": "id > 0"})


def feature(feature_name):
    def build(path):
        write_deltalake(path, pa.table({"id": [1, 2]}), mode="error")
        DeltaTable(path).alter.add_feature(getattr(TableFeatures, feature_name),
                                           allow_protocol_versions_increase=True)
    return build


def dv_predicate_table(path):
    """Twelve rows in two files; a deletion vector built from a predicate
    over the row numbers is appended as a commit, in a file the table holds."""
    write_deltalake(path, pa.table({"id": list(range(6)), "g": ["a"] * 6}), mode="error", configuration=DV_CONFIG)
    write_deltalake(path, pa.table({"id": list(range(6, 12)), "g": ["b"] * 6}), mode="append")


# ---- derived commits ----------------------------------------------------------------------

DELETED = {}  # (table, file path) -> (the first id the file holds, its rows, the positions the vector marks)
ABSOLUTE = "s3://other-bucket/part.parquet"


def append_dv_commit(table, commits, pick, deleted, storage, prefix="", offset=True, first_id=0, rows=40):
    """Append a commit that gives one present file a deletion vector: the
    file's earlier logical file leaves the table and the file joins again
    carrying a descriptor. `pick` names the file — its place among the
    files present, or a function of that list, read when the commit is
    appended. `deleted` is the set of row positions the vector marks; its
    bytes are pyroaring's serialization of that set, framed as the protocol
    defines."""
    from urllib.parse import unquote

    name = os.path.basename(table)
    present = T.own_reading(commits)
    index = pick(present) if callable(pick) else pick
    target = present[index]["path"]
    old = next(a["add"] for actions in reversed(commits) for a in reversed(actions)
               if "add" in a and unquote(a["add"]["path"]) == target)
    old = copy.deepcopy(old)
    payload = T.vector_bytes(sorted(deleted))
    new = copy.deepcopy(old)
    new["modificationTime"] = old["modificationTime"] + 1000
    if storage == "u":
        u = T.stable_uuid(name, "dv%d" % len(DELETED))
        rel = (prefix + "/" if prefix else "") + "deletion_vector_%s.bin" % u
        out = os.path.join(table, rel)
        os.makedirs(os.path.dirname(out), exist_ok=True)
        with open(out, "wb") as fh:
            fh.write(T.vector_record(payload))
        descriptor = {"storageType": "u", "pathOrInlineDv": prefix + T.z85encode(uuid.UUID(u).bytes),
                      "sizeInBytes": len(payload), "cardinality": len(deleted)}
        if offset:
            descriptor["offset"] = 1
    else:
        descriptor = {"storageType": "i", "pathOrInlineDv": T.z85encode(payload),
                      "sizeInBytes": len(payload), "cardinality": len(deleted)}
    new["deletionVector"] = descriptor
    remove = {"path": old["path"], "deletionTimestamp": new["modificationTime"], "dataChange": True,
              "extendedFileMetadata": True, "partitionValues": old["partitionValues"], "size": old["size"]}
    commits.append([{"commitInfo": {"timestamp": new["modificationTime"], "operation": "DELETE"}},
                    {"remove": remove}, {"add": new}])
    T.write_commits(table, commits)
    DELETED[(name, target)] = (first_id, rows, sorted(deleted))


def without_vector(kind=None):
    """A file present, carrying no vector yet — of partition `kind` when
    one is named: the place it has when the commit is appended, since a
    file given a vector moves to the end of the list."""
    def pick(present):
        for index, file in enumerate(present):
            if file["deletion_vector"] is None and (kind is None or dict(file["partition_values"]).get("kind") == kind):
                return index
        raise SystemExit("no file left without a vector")
    return pick


def derive_dv_file(table, commits):
    """A predicate over the row number — every fourth row, and the first."""
    append_dv_commit(table, commits, 0, {i for i in range(40) if i % 4 == 3} | {0}, "u")


def derive_dv_prefixed(table, commits):
    append_dv_commit(table, commits, 0, set(range(0, 40, 2)), "u", prefix="ab")


def derive_dv_inline(table, commits):
    append_dv_commit(table, commits, 0, {3, 4, 7, 11, 18, 29}, "i")  # the protocol's own example


def derive_dv_offset_absent(table, commits):
    append_dv_commit(table, commits, 0, {5}, "u", offset=False)


def derive_dv_two_files(table, commits):
    append_dv_commit(table, commits, 0, {1, 4}, "u", first_id=0, rows=6)
    append_dv_commit(table, commits, without_vector(), {0, 5}, "i", first_id=6, rows=6)


def derive_dv_partitioned(table, commits):
    append_dv_commit(table, commits, without_vector("x"), {2, 3, 6}, "u", first_id=0, rows=7)
    # Two positions, not one: the encoding spells four bytes as five
    # characters, so an inline vector's length has to be a multiple of four.
    append_dv_commit(table, commits, without_vector("y"), {0, 4}, "i", first_id=7, rows=5)


def patch_paths(table, commits, spell):
    for actions in commits:
        for a in actions:
            if "add" in a:
                a["add"]["path"] = spell(a["add"]["path"])
    T.write_commits(table, commits)


def derive_absolute(table, commits):
    patch_paths(table, commits, lambda path: ABSOLUTE)


def derive_parent(table, commits):
    patch_paths(table, commits, lambda path: "../" + path)


def derive_add_files(table, commits):
    commits.append([{"addFiles": [{"path": "part-00000-unbackfilled.parquet", "size": 100}]}])
    T.write_commits(table, commits)


def derive_truncated(table, commits):
    """A log whose first commits a checkpoint took: only the last remains."""
    for v in range(len(commits) - 1):
        os.remove(T.log_path(table, v))


def first(commits, kind):
    return next(a[kind] for a in commits[0] if kind in a)


def derive_csv(table, commits):
    first(commits, "metaData")["format"]["provider"] = "csv"
    T.write_commits(table, commits)


def with_protocol(table, commits, **features):
    proto = first(commits, "protocol")
    proto.update({"minReaderVersion": 3, "minWriterVersion": 7})
    proto.update(features)
    T.write_commits(table, commits)


def derive_vacuum_feature(table, commits):
    with_protocol(table, commits, readerFeatures=["columnMapping", "vacuumProtocolCheck"],
                  writerFeatures=["columnMapping", "vacuumProtocolCheck", "appendOnly", "rowTracking"])


def derive_type_widening(table, commits):
    with_protocol(table, commits, readerFeatures=["typeWidening"], writerFeatures=["typeWidening"])


def derive_unknown_feature(table, commits):
    with_protocol(table, commits, readerFeatures=["someBrandNewFeature"], writerFeatures=["someBrandNewFeature"])


def derive_variant_column(table, commits):
    meta = first(commits, "metaData")
    schema = json.loads(meta["schemaString"])
    schema["fields"].append({"name": "raw", "type": "variant", "nullable": True, "metadata": {}})
    meta["schemaString"] = json.dumps(schema, separators=(",", ":"))
    with_protocol(table, commits, readerFeatures=["variantType"], writerFeatures=["variantType"])


def derive_reader_version(table, commits, version):
    first(commits, "protocol")["minReaderVersion"] = version
    T.write_commits(table, commits)


# ---- the corpus ---------------------------------------------------------------------------

LOGS = os.path.join(HERE, "logs.json")
VECTORS = os.path.join(HERE, "vectors.json")


def line_at(version, line, text):
    return "delta: commit %d, line %d: %s" % (version, line, text)


def feature_refusal(name):
    return lambda table, commits: ("Unsupported", "delta: the table needs the reader feature \"%s\", which this reader does not implement" % name)


def column_refusal(column, kind):
    return lambda table, commits: ("Unsupported", line_at(0, 3, "the column \"%s\" has the type \"%s\", which this reader does not carry" % (column, kind)))


def mapping_nested_refusal(table, commits):
    column = json.loads(first(commits, "metaData")["schemaString"])["fields"][1]
    nested = column["type"]["fields"][0]
    return ("Unsupported", line_at(0, 3, "the column \"s.%s\" has the physical name \"%s\", and the plan carries the physical names of top-level columns only"
                                    % (nested["name"], nested["metadata"]["delta.columnMapping.physicalName"])))


TABLES = [
    # written by the reference writer, and read
    dict(name="one_append", build=rows_table,
         note="one append: two columns, three rows, a missing string"),
    dict(name="several_appends", build=appends_table,
         note="three appends: three files, in the order the log added them"),
    dict(name="overwrite", build=overwrite_table,
         note="an overwrite between appends: the three files it removed are gone, two joined"),
    dict(name="delete_rewrite", build=delete_rewrite_table,
         note="a delete that rewrote the file instead of marking rows: no deletion vector, which is how this reference writes a delete"),
    dict(name="partitioned_string", build=partitioned_string_table,
         note="partitioned by a string column: a null, a blank, a slash, a percent sign, a non-ASCII value, an equals sign"),
    dict(name="partitioned_date", build=partitioned_date_table,
         note="partitioned by a date column: a null, the first and the last dates the format writes"),
    dict(name="partitioned_mixed", build=partitioned_mixed_table,
         note="partitioned by a string and a date column, nulls among them"),
    dict(name="schema_evolution", build=evolution_table,
         note="a column gained between commits: the later metaData replaces the earlier one"),
    dict(name="nested", build=nested_table,
         note="a list, a list of strings, a list of lists, a struct, a struct nesting a struct and a list, a list of structs"),
    dict(name="types", build=types_table,
         note="every type the reader carries: each integer width at its extremes, floats, strings, decimals of 10 and 34 digits, dates, timestamps with a zone"),
    dict(name="no_rows", build=no_rows_table,
         note="columns and no row: no data file"),
    dict(name="all_missing", build=all_missing_table,
         note="columns of nothing but missing values: an integer, a string, a float, a timestamp"),
    dict(name="names", build=names_table,
         note="column names at the limits: 252 characters, non-ASCII, blanks, quotes, a backslash, a newline, a tab, dots, digits"),
    dict(name="strings", build=strings_table,
         note="strings at the limits: empty, a blank, a thousand characters, non-ASCII, an emoji, a control character, a newline, quotes and a backslash"),
    dict(name="mapping_name", build=mapping_name_table,
         note="column mapping by name: every column renamed, the partition values keyed by physical names"),
    dict(name="append_only", build=append_only_table,
         note="the append-only property, a writer's concern"),
    dict(name="cdf", build=cdf_table,
         note="the change data feed: an update and a delete, each leaving cdc actions the reader passes over"),
    dict(name="constraint", build=constraint_table,
         note="a check constraint, a writer's concern"),
    dict(name="feature_row_tracking", build=feature("RowTracking"),
         note="rowTracking listed for writers: a writer's feature, read past"),
    dict(name="feature_append_only", build=feature("AppendOnly"),
         note="appendOnly listed as a writer feature on writer version 7, with reader version 1"),
    dict(name="feature_deletion_vectors", build=feature("DeletionVectors"),
         note="deletionVectors listed as a reader feature, with no vector in the log"),
    dict(name="feature_column_mapping", build=feature("ColumnMapping"),
         note="columnMapping listed as a reader feature with no mapping property: the columns keep their names"),
    # written by the reference writer, and refused
    dict(name="feature_timestamp_ntz", build=feature("TimestampWithoutTimezone"),
         note="timestampNtz listed as a reader feature, with no such column",
         refusal=feature_refusal("timestampNtz")),
    dict(name="feature_v2checkpoint", build=feature("V2Checkpoint"),
         note="v2Checkpoint listed as a reader feature",
         refusal=feature_refusal("v2Checkpoint")),
    dict(name="feature_variant_type", build=feature("VariantType"),
         note="variantType listed as a reader feature",
         refusal=feature_refusal("variantType")),
    dict(name="mapping_id", build=mapping_id_table, note="column mapping by id",
         refusal=lambda table, commits: ("Unsupported", line_at(0, 3, "the table maps its columns by id, which this reader does not read"))),
    dict(name="mapping_nested", build=mapping_nested_table,
         note="column mapping by name over a struct whose own fields carry physical names",
         refusal=mapping_nested_refusal),
    dict(name="timestamp_ntz", build=timestamp_ntz_table,
         note="a timestamp without a zone: the column's type", refusal=column_refusal("ts", "timestamp_ntz")),
    dict(name="binary", build=binary_table, note="a binary column", refusal=column_refusal("b", "binary")),
    dict(name="map", build=map_table, note="a map column", refusal=column_refusal("m", "map")),
    dict(name="void", build=void_table, note="a column of the null type", refusal=column_refusal("v", "void")),
    dict(name="decimal_38", build=decimal_38_table, note="a decimal of 38 digits",
         refusal=lambda table, commits: ("Unsupported", line_at(0, 3, "the column \"d\" is decimal(38,4), whose 38 digits the library's decimal does not hold exactly"))),
    # derived from a table the reference writer wrote, and read
    dict(name="dv_file", build=dv_base_table, derive=derive_dv_file, derived=True,
         note="a deletion vector in a file the table holds: every fourth row and the first — a commit the generator appended"),
    dict(name="dv_prefixed", build=dv_base_table, derive=derive_dv_prefixed, derived=True,
         note="a deletion vector in a file under a random prefix: every other row, a run container"),
    dict(name="dv_inline", build=dv_base_table, derive=derive_dv_inline, derived=True,
         note="an inline deletion vector: the protocol's own example, six rows"),
    dict(name="dv_offset_absent", build=dv_base_table, derive=derive_dv_offset_absent, derived=True,
         note="a deletion vector whose descriptor names no offset"),
    dict(name="dv_two_files", build=dv_predicate_table, derive=derive_dv_two_files, derived=True,
         note="two files, each given a vector: one in a file, one inline"),
    dict(name="dv_partitioned", build=dv_partitioned_table, derive=derive_dv_partitioned, derived=True,
         note="a partitioned table whose two files carry vectors"),
    dict(name="vacuum_protocol_check", build=rows_table, derive=derive_vacuum_feature, derived=True,
         note="vacuumProtocolCheck listed for readers, with writer features beside it: acknowledged, read past"),
    # derived from a table the reference writer wrote, and refused
    dict(name="type_widening", build=rows_table, derive=derive_type_widening, derived=True,
         note="typeWidening listed as a reader feature", refusal=feature_refusal("typeWidening")),
    dict(name="unknown_feature", build=rows_table, derive=derive_unknown_feature, derived=True,
         note="a reader feature never heard of", refusal=feature_refusal("someBrandNewFeature")),
    dict(name="variant_column", build=rows_table, derive=derive_variant_column, derived=True,
         note="a variant column, spelled in the schema of a table that lists the feature", refusal=column_refusal("raw", "variant")),
    dict(name="reader_version_4", build=rows_table, derive=lambda t, c: derive_reader_version(t, c, 4), derived=True,
         note="a reader version past 3",
         refusal=lambda table, commits: ("Unsupported", "delta: the table needs reader version 4, and this reader implements versions 1 to 3")),
    dict(name="absolute_path", build=rows_table, derive=derive_absolute, derived=True,
         note="a data file under an absolute path",
         refusal=lambda table, commits: ("Unsupported", line_at(0, 4, "the path \"%s\" is absolute, and this reader reads table-relative paths only" % ABSOLUTE))),
    dict(name="parent_path", build=rows_table, derive=derive_parent, derived=True,
         note="a data file under a path with a .. segment",
         refusal=lambda table, commits: ("Unsupported", line_at(0, 4, "the path \"%s\" decodes to \"%s\", which has a .. segment and climbs out of the table"
                                               % (first(commits, "add")["path"], first(commits, "add")["path"])))),
    dict(name="add_files", build=rows_table, derive=derive_add_files, derived=True,
         note="an addFiles action: unbackfilled file-system additions",
         refusal=lambda table, commits: ("Unsupported", line_at(1, 1, "the addFiles action stands for files no commit added, and this reader does not replay it"))),
    dict(name="csv_provider", build=rows_table, derive=derive_csv, derived=True,
         note="a table whose data files are csv",
         refusal=lambda table, commits: ("Unsupported", line_at(0, 3, "the table's data files are csv, and this reader reads parquet tables only"))),
    dict(name="log_starts_later", build=overwrite_table, derive=derive_truncated, derived=True,
         note="a log that starts at its last version: the commits a checkpoint carried are gone",
         refusal=lambda table, commits: (
             "Unsupported",
             "delta: the log starts at version %d: this reader reads a log from version 0 and reads no checkpoint"
             % versions_of(table)[-1])),
]


def versions_of(table):
    log = os.path.join(table, "_delta_log")
    return sorted(int(f[:20]) for f in os.listdir(log) if re.fullmatch(r"\d{20}\.json", f))


def expected_vector(dv):
    """A descriptor as the plan spells it: the path a `u` vector's UUID
    names, decoded here from its Z85 text; an inline vector's bytes. An
    offset that is absent — or spelled null, which the format reads the
    same way — is the first record's, after the file's version byte."""
    if dv is None:
        return None
    if dv["storageType"] == "u":
        h = T.z85decode(dv["pathOrInlineDv"][-20:]).hex()
        uuid_text = "-".join([h[0:8], h[8:12], h[12:16], h[16:20], h[20:32]])
        prefix = dv["pathOrInlineDv"][:-20]
        return {"storage_type": "u", "path": (prefix + "/" if prefix else "") + "deletion_vector_%s.bin" % uuid_text,
                "offset": 1 if dv.get("offset") is None else dv["offset"],
                "size_in_bytes": dv["sizeInBytes"], "cardinality": dv["cardinality"]}
    return {"storage_type": "i", "path": "", "inline_hex": T.z85decode(dv["pathOrInlineDv"]).hex(),
            "offset": 0, "size_in_bytes": dv["sizeInBytes"], "cardinality": dv["cardinality"]}


def expected_plan(commits):
    """What the codec is expected to answer for a log, read by this script
    from the commits alone: the fields with their dtypes, the partition
    columns, the physical names and the files."""
    meta = None
    for actions in commits:
        for action in actions:
            if isinstance(action, dict) and "metaData" in action:
                meta = action["metaData"]
    config = meta.get("configuration") or {}
    names = {}
    if config.get("delta.columnMapping.mode") == "name":
        for f in json.loads(meta["schemaString"])["fields"]:
            names[f["name"]] = f["metadata"]["delta.columnMapping.physicalName"]
    files = []
    for f in T.own_reading(commits):
        files.append({"path": f["path"], "size": f["size"], "modification_time": f["modification_time"],
                      "partition_values": f["partition_values"], "deletion_vector": expected_vector(f["deletion_vector"])})
    return {"fields": T.fields_of(meta["schemaString"]), "partition_columns": meta["partitionColumns"],
            "physical_names": [[k, names[k]] for k in [f["name"] for f in json.loads(meta["schemaString"])["fields"]] if k in names],
            "files": files}


def decoded_adds(adds):
    """The reference's active files keyed by their decoded paths: it
    reports the paths as the log spells them, percent-encoded."""
    from urllib.parse import unquote

    return {unquote(a["path"]): a for a in adds}


def rows_left(deleted):
    """The ids a table's rows show once its vectors are applied: the rows
    the predicates leave, each file's positions counted from its first id.
    ``deleted`` is what a sidecar spells under ``deleted``."""
    left = []
    for vector in deleted:
        left += [vector["first_id"] + p for p in range(vector["count"]) if p not in vector["positions"]]
    return sorted(left)


def check_vectors(name, ref, deleted):
    """The reference reader must return exactly the rows the generator's
    predicates leave; answers how many vectors it so confirmed."""
    if deleted:
        got = sorted(json.loads(r)["id"] for r in ref["rows"])
        if got != rows_left(deleted):
            raise SystemExit("%s: the reference reader returns %s where the predicates leave %s"
                             % (name, got, rows_left(deleted)))
    return len(deleted)


def make():
    T.rmdir(FIX)
    os.makedirs(FIX)
    os.makedirs(LOG, exist_ok=True)
    index = []
    confirmed = 0
    for entry in TABLES:
        name = entry["name"]
        table = os.path.join(FIX, name)
        entry["build"](table)
        T.normalise(table, name)
        commits = T.commits_of(table)
        if entry.get("derive"):
            entry["derive"](table, commits)
            commits = T.commits_of(table)
        ref = T.reference(table)
        refusal = entry.get("refusal")
        sidecar = {
            "table": name,
            "origin": "derived from a table deltalake 1.7.0 wrote" if entry.get("derived") else "deltalake 1.7.0",
            "note": entry["note"],
            "codec": "refuses" if refusal else "reads",
            "commits": [{"version": v, "file": T.log_name(v)} for v in versions_of(table)],
            "reference": ref,
        }
        if refusal:
            variant, message = refusal(table, commits)
            sidecar["refusal"] = {"variant": variant, "message": message}
        else:
            if not ref["opens"]:
                raise SystemExit("%s: the reference reader does not open the table: %s" % (name, ref["error"]))
            plan = expected_plan(commits)
            by_path = decoded_adds(ref["adds"])
            mine = {f["path"]: f for f in plan["files"]}
            if set(by_path) != set(mine):
                raise SystemExit("%s: this script's replay and the reference disagree on the files: %s vs %s"
                                 % (name, sorted(mine), sorted(by_path)))
            for path, f in mine.items():
                a = by_path[path]
                if a["size_bytes"] != f["size"] or a["modification_time"] != f["modification_time"]:
                    raise SystemExit("%s: %s: size or time differ: %s vs %s" % (name, path, a, f))
                dv = f["deletion_vector"]
                if dv is not None and (a["deletion_vector.storageType"] != dv["storage_type"]
                                       or a["deletion_vector.sizeInBytes"] != dv["size_in_bytes"]
                                       or a["deletion_vector.cardinality"] != dv["cardinality"]):
                    raise SystemExit("%s: %s: the descriptor differs: %s vs %s" % (name, path, a, dv))
            # what each vector marks, by file, as the predicate spelled it —
            # for verify and for the codec's own test to hold the decoded
            # vector against
            deleted = [{"path": path, "first_id": first_id, "count": count, "positions": positions}
                       for (table, path), (first_id, count, positions) in DELETED.items() if table == name]
            confirmed += check_vectors(name, ref, deleted)
            sidecar.update(plan)
            sidecar["deleted"] = deleted
            sidecar["rows"] = ref["rows"]
        dump(os.path.join(FIX, name + ".json"), sidecar)
        index.append({"table": name, "codec": sidecar["codec"], "origin": sidecar["origin"], "note": entry["note"]})
        log("  %-24s %s" % (name, "the codec refuses it (%s)" % sidecar["refusal"]["variant"] if refusal
                            else "%d commits, %d files" % (len(sidecar["commits"]), len(sidecar["files"]))))

    dump(os.path.join(FIX, "index.json"), index)

    # the log cases, over the base table's commits
    import logcases

    base = T.commits_of(os.path.join(FIX, "several_appends"))
    cases = logcases.cases(base)
    pool = {}  # a commit's whole text, as the codec is handed it -> its number

    def number(text):
        if text not in pool:
            pool[text] = len(pool)
        return pool[text]

    def spell(commit):
        return "".join(json.dumps(action, separators=(",", ":"), ensure_ascii=False) + "\n" for action in commit)

    def lines(text):
        return text.split("\n")[:-1] if text else []

    bases = [(number(spell(commit)), lines(spell(commit))) for commit in base]

    def describe(commit):
        """How a case names one of its commits: a number when its text is
        spelled in the pool, or one of the table's own commits with the
        lines that differ from it — most cases change one line of the
        table's first commit — each as the line's place and its text, or
        with the lines appended after it, in the same spelling."""
        text = spell(commit)
        own = lines(text)
        best = None
        for base_id, base_lines in bases:
            if len(own) == len(base_lines):
                differing = [[i, line] for i, line in enumerate(own) if line != base_lines[i]]
                if differing and (best is None or len(differing) < len(best[1])):
                    best = (base_id, differing)
            elif len(own) > len(base_lines) and own[:len(base_lines)] == base_lines:
                added = [[len(base_lines) + j, line] for j, line in enumerate(own[len(base_lines):])]
                if best is None or len(added) < len(best[1]):
                    best = (base_id, added)
        if best is None:
            return number(text)
        return {"from": best[0], "lines": best[1]}

    for case in cases:
        case.pop("physical_names", None)
        if "text" in case:
            if case["codec"] == "reads":
                commits = [[json.loads(line) for line in text.split("\n") if line.strip()] for text in case["text"]]
            else:
                commits = None
        else:
            commits = case["commits"]
            case["commits"] = [describe(commit) for commit in commits]
        if case["codec"] == "reads":
            try:
                case["plan"] = expected_plan(commits)
            except (KeyError, AssertionError, StopIteration, TypeError) as e:
                raise SystemExit("%s: a reading whose plan this script cannot derive: %r" % (case["name"], e))
    dump_compact(LOGS, {"commits": list(pool), "cases": cases})
    log("log cases: %d over %d distinct commits, of which the codec reads %d and refuses %d" % (
        len(cases), len(pool), sum(1 for c in cases if c["codec"] == "reads"), sum(1 for c in cases if c["codec"] == "refuses")))

    import dvvectors

    vectors = dvvectors.vectors()
    dump_compact(VECTORS, vectors)
    log("deletion-vector vectors: %d, of which %d decode and %d are refused" % (
        len(vectors), sum(1 for v in vectors if v["codec"] == "reads"), sum(1 for v in vectors if v["codec"] == "refuses")))
    log("deletion vectors the reference reader confirmed against their predicates: %d" % confirmed)
    write_sweep()
    return 0


SWEEP_FILE = os.path.join(HERE, "sweep.json")


def write_sweep():
    """Build the malformed-input sweep and write both references' answers
    to it: what the reference reader answers for every mutated log, and
    what the second reference answers for every mutated bitmap."""
    import sweep

    data = sweep.build(os.path.join(FIX, sweep.TABLE))
    dump_compact(SWEEP_FILE, data)
    logs, bitmaps = sweep.counted(data["log"]["answers"]), sweep.counted(data["bitmap"]["answers"])
    log("sweep: %d mutated logs handed to the reference reader: %d read, %d refused" % (
        sum(logs.values()), logs["read"], logs["refused"]))
    log("sweep: %d mutated vectors handed to the second reference: %d decoded, %d refused, %d crashed on, %d no bitmap" % (
        sum(bitmaps.values()), bitmaps["decoded"], bitmaps["refused"], bitmaps["crashed"], bitmaps["no_bitmap"]))
    return 0


def verify():
    """Re-read every table with the reference and compare it with its
    sidecar: what the reference answered, the files with their sizes and
    times, the descriptors, and — for a deletion vector — that the rows the
    reference returns are the rows the predicate leaves."""
    with open(os.path.join(FIX, "index.json"), encoding="utf-8") as fh:
        index = json.load(fh)
    stats = {"tables": 0, "reads": 0, "refuses": 0, "mismatch": 0, "opens": 0, "closed": 0,
             "files": 0, "vectors": 0, "rows": 0, "confirmed": 0}

    def problem(text):
        log("MISMATCH " + text)
        stats["mismatch"] += 1

    for entry in index:
        name = entry["table"]
        table = os.path.join(FIX, name)
        with open(table + ".json", encoding="utf-8") as fh:
            sidecar = json.load(fh)
        stats["tables"] += 1
        stats[sidecar["codec"]] += 1
        now = T.reference(table)
        stats["opens" if now["opens"] else "closed"] += 1
        for key in ("opens", "error"):
            if now[key] != sidecar["reference"][key]:
                problem("%s: the reference's %s changed: %r vs %r" % (name, key, sidecar["reference"][key], now[key]))
        if not now["opens"] or sidecar["codec"] == "refuses":
            continue
        for key in ("version", "min_reader_version", "min_writer_version", "reader_features",
                    "writer_features", "schema", "partition_columns", "configuration"):
            if now[key] != sidecar["reference"][key]:
                problem("%s: the reference's %s changed: %r vs %r" % (name, key, sidecar["reference"][key], now[key]))
        if now["rows"] != sidecar["rows"]:
            problem("%s: the rows the reference returns changed" % name)
        stats["rows"] += len(sidecar["rows"])
        by_path = decoded_adds(now["adds"])
        if set(by_path) != {f["path"] for f in sidecar["files"]}:
            problem("%s: the active files differ: %s vs %s" % (name, sorted(by_path), [f["path"] for f in sidecar["files"]]))
        for f in sidecar["files"]:
            stats["files"] += 1
            a = by_path.get(f["path"])
            if a is None:
                continue
            if a["size_bytes"] != f["size"] or a["modification_time"] != f["modification_time"]:
                problem("%s: %s: size or time differ" % (name, f["path"]))
            dv = f["deletion_vector"]
            if dv is None:
                continue
            stats["vectors"] += 1
            if a["deletion_vector.storageType"] != dv["storage_type"] or a["deletion_vector.sizeInBytes"] != dv["size_in_bytes"]:
                problem("%s: %s: the descriptor differs" % (name, f["path"]))
        try:
            confirmed = check_vectors(name, now, sidecar.get("deleted", []))
        except SystemExit as e:
            problem(str(e))
            confirmed = 0
        stats["confirmed"] += confirmed
    log("reference tables: %(tables)d; the codec reads %(reads)d and refuses %(refuses)d by name; the reference opens %(opens)d and refuses %(closed)d" % stats)
    log("files the sidecars list, compared with the reference for size, time and descriptor: %(files)d; of them with a deletion vector: %(vectors)d; vectors the reference applies as their predicates say: %(confirmed)d; rows the reference returned, compared with the sidecars: %(rows)d" % stats)

    # the sweep again from the beginning: both references must answer what
    # the file records (the codec's own digests are not the references' to say)
    import sweep

    with open(SWEEP_FILE, encoding="utf-8") as fh:
        written = json.load(fh)
    now = sweep.build(os.path.join(FIX, sweep.TABLE))
    for key in ("table", "commits", "seeds"):
        if now[key] != written[key]:
            problem("the sweep's %s changed: %r vs %r" % (key, written[key], now[key]))
    for part in ("log", "bitmap"):
        if now[part] != written[part]:
            problem("the sweep's %s answers changed" % part)
    log("sweep answers replayed through the references and compared with the file: %d logs, %d vectors" % (
        len(written["log"]["answers"]), len(written["bitmap"]["answers"])))
    log("mismatches: %(mismatch)d" % stats)
    return 1 if stats["mismatch"] else 0


if __name__ == "__main__":
    steps = [a for a in sys.argv[1:] if not a.startswith("--")]
    step = steps[0] if steps else "make"
    sys.exit(make() if step == "make" else verify() if step == "verify" else write_sweep())

