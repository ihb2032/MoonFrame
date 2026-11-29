"""Write and verify the Lance fixture corpus under
``.github/fixtures/lance/reference``.

    uv run --no-project --with pylance==14.0.3 --with pandas --with pyarrow python -I -X utf8 .github/fixtures/lance/gen_fixtures.py make
    uv run --no-project --with pylance==14.0.3 --with pandas --with pyarrow python -I -X utf8 .github/fixtures/lance/gen_fixtures.py verify

`make` writes one directory per dataset, a JSON sidecar beside each, and
index.json. The reference writer stamps random transaction ids and data file
names; every dataset is normalized after the write so the same table gives the
same bytes on every run: data files are renamed by the hash of their own bytes,
deletion ids by the hash of theirs, transaction uuids by their position, and
the manifest is re-serialized with the patched names. The sidecars hold what
the reference reader got, converted to the MoonFrame dtype each column maps to.

`verify` regenerates into a temporary directory, compares every byte of the
tree, and re-reads each dataset with the reference.
"""
from __future__ import annotations

import hashlib
import json
import math
import os
import random
import re
import shutil
import struct
import sys
import tempfile
from datetime import date, datetime, timedelta, timezone
from decimal import Decimal as D
from pathlib import Path

import lance
import pyarrow as pa

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent.parent
FIXTURES = HERE / "reference"

VERSION = "14.0.3"

# ── protobuf wire helpers ───────────────────────────────────────────
# The manifest and its nested messages are read as lists of
# (number, wire type, payload) so a field can be replaced without losing the
# fields this script does not know.


def varint(value: int) -> bytes:
    out = bytearray()
    while True:
        byte = value & 0x7F
        value >>= 7
        if value:
            out.append(byte | 0x80)
        else:
            out.append(byte)
            return bytes(out)


def read_varint(data: bytes, at: int) -> tuple[int, int]:
    value = 0
    shift = 0
    while True:
        byte = data[at]
        at += 1
        value |= (byte & 0x7F) << shift
        if not byte & 0x80:
            return value, at
        shift += 7


class Field:
    __slots__ = ("num", "wire", "value")

    def __init__(self, num: int, wire: int, value):
        self.num = num
        self.wire = wire
        self.value = value

    def encode(self) -> bytes:
        if self.wire == 0:
            return varint(self.num << 3) + varint(self.value)
        if self.wire == 1:
            return varint(self.num << 3 | 1) + self.value
        if self.wire == 2:
            return varint(self.num << 3 | 2) + varint(len(self.value)) + self.value
        if self.wire == 5:
            return varint(self.num << 3 | 5) + self.value
        raise ValueError(f"wire type {self.wire}")


def parse_pb(data: bytes) -> list[Field]:
    fields: list[Field] = []
    at = 0
    while at < len(data):
        tag, at = read_varint(data, at)
        num, wire = tag >> 3, tag & 7
        if wire == 0:
            value, at = read_varint(data, at)
        elif wire == 1:
            value, at = data[at:at + 8], at + 8
        elif wire == 2:
            length, at = read_varint(data, at)
            value, at = data[at:at + length], at + length
        elif wire == 5:
            value, at = data[at:at + 4], at + 4
        else:
            raise ValueError(f"wire type {wire}")
        fields.append(Field(num, wire, value))
    return fields


def encode_pb(fields: list[Field]) -> bytes:
    return b"".join(field.encode() for field in fields)


def bytes_field(num: int, payload: bytes) -> Field:
    return Field(num, 2, payload)


def varint_field(num: int, value: int) -> Field:
    return Field(num, 0, value)


def text_of(fields: list[Field], num: int) -> str | None:
    for field in fields:
        if field.num == num and field.wire == 2:
            return field.value.decode("utf-8")
    return None


def varint_of(fields: list[Field], num: int) -> int | None:
    for field in fields:
        if field.num == num and field.wire == 0:
            return field.value
    return None


def set_text(fields: list[Field], num: int, text: str) -> None:
    payload = text.encode("utf-8")
    for field in fields:
        if field.num == num:
            field.wire = 2
            field.value = payload
            return
    fields.append(bytes_field(num, payload))


def set_varint(fields: list[Field], num: int, value: int) -> None:
    for field in fields:
        if field.num == num:
            field.wire = 0
            field.value = value
            return
    fields.append(varint_field(num, value))


def remove_field(fields: list[Field], num: int) -> None:
    fields[:] = [field for field in fields if field.num != num]


def sub_messages(fields: list[Field], num: int) -> list[list[Field]]:
    return [parse_pb(field.value) for field in fields
            if field.num == num and field.wire == 2]


def replace_subs(fields: list[Field], num: int,
                 messages: list[list[Field]]) -> None:
    """The repeated message field `num`, replaced in place."""
    at = next((i for i, field in enumerate(fields) if field.num == num), None)
    kept = [field for field in fields if field.num != num]
    if at is None:
        at = len(kept)
    for message in reversed(messages):
        kept.insert(at, bytes_field(num, encode_pb(message)))
    fields[:] = kept


def first_sub(fields: list[Field], num: int) -> list[Field] | None:
    for field in fields:
        if field.num == num and field.wire == 2:
            return parse_pb(field.value)
    return None


def set_sub(fields: list[Field], num: int, message: list[Field]) -> None:
    payload = encode_pb(message)
    for field in fields:
        if field.num == num:
            field.wire = 2
            field.value = payload
            return
    fields.append(bytes_field(num, payload))


# ── the manifest file ───────────────────────────────────────────────

MAGIC = b"LANC"


def read_manifest_file(data: bytes) -> tuple[bytes, list[Field], int, int]:
    """The prefix before the manifest message, the manifest fields, and the
    file's major and minor format numbers."""
    manifest_pos = struct.unpack_from("<q", data, len(data) - 16)[0]
    major, minor = struct.unpack_from("<HH", data, len(data) - 8)
    declared = struct.unpack_from("<I", data, manifest_pos)[0]
    body = data[manifest_pos + 4:manifest_pos + 4 + declared]
    prefix = data[:manifest_pos]
    return prefix, parse_pb(body), major, minor


def write_manifest_file(prefix: bytes, manifest: list[Field], major: int,
                        minor: int) -> bytes:
    body = encode_pb(manifest)
    return (prefix + struct.pack("<I", len(body)) + body +
            struct.pack("<qHH", len(prefix), major, minor) + MAGIC)


UUID_RE = re.compile(rb"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}")


def deterministic_uuid(at: int) -> bytes:
    return f"{at:08x}-4000-4000-8000-{at:012x}".encode()


def normalize_prefix(prefix: bytes) -> bytes:
    """A uuid in a transaction or index section is a writer's stamp; its
    position replaces it, so two writes agree."""
    def replace(match: re.Match) -> bytes:
        return deterministic_uuid(match.start())
    return UUID_RE.sub(replace, prefix)


def patch_manifest(data: bytes, patch, keep_sections: bool = False) -> bytes:
    """The manifest file with `patch` applied to its fields, re-serialized.
    The transaction and index sections before the message are dropped: they
    repeat the data file names (and a transaction uuid) that normalization
    rewrites, and reading a snapshot needs neither."""
    prefix, manifest, major, minor = read_manifest_file(data)
    patch(manifest)
    if not keep_sections:
        remove_field(manifest, 6)
        remove_field(manifest, 23)
        # The manifest message starts behind its four-byte length; a reader
        # checks that position, so the file keeps four bytes before it.
        prefix = b"\x00\x00\x00\x00"
    else:
        prefix = normalize_prefix(prefix)
    return write_manifest_file(prefix, manifest, major, minor)


def normalize_dataset(root: Path) -> None:
    """Rename the writer's randomly named files to names derived from their
    contents, and the uuids in every manifest to fixed ones."""
    # The data files: a name from the bytes they hold.
    data_paths = {}
    data_dir = root / "data"
    if data_dir.is_dir():
        for path in sorted(data_dir.iterdir()):
            if not path.is_file():
                continue
            digest = hashlib.sha1(path.read_bytes()).hexdigest()
            data_paths[path.name] = digest + ".lance"
    # The deletion files: a deterministic id, with the manifest's own id
    # patched to it. The name is `{fragment}-{read_version}-{id}.{ext}`.
    deletion_dir = root / "_deletions"
    deletion_by_old = {}
    if deletion_dir.is_dir():
        for path in sorted(deletion_dir.iterdir()):
            if not path.is_file():
                continue
            stem = path.name.rsplit(".", 1)[0]
            extension = path.name.rsplit(".", 1)[1]
            parts = stem.split("-")
            if len(parts) != 3:
                continue
            old_id = parts[2]
            digest = int.from_bytes(hashlib.sha1(path.read_bytes()).digest()[:8], "little")
            new_id = str(digest & 0x7FFFFFFFFFFFFFFF)
            deletion_by_old[old_id] = (new_id, extension, path)
    # Rename the files.
    for old, new in data_paths.items():
        if old != new:
            (data_dir / old).rename(data_dir / new)
    for old_id, (new_id, extension, path) in deletion_by_old.items():
        stem = path.name.rsplit(".", 1)[0]
        parts = stem.split("-")
        new_name = f"{parts[0]}-{parts[1]}-{new_id}.{extension}"
        if new_name != path.name:
            path.rename(deletion_dir / new_name)

    def patch(manifest: list[Field]) -> None:
        set_text(manifest, 12, "")
        # The version's creation timestamp is the writer's clock.
        stamp = first_sub(manifest, 7)
        if stamp is not None:
            set_varint(stamp, 1, 0)
            set_varint(stamp, 2, 0)
            set_sub(manifest, 7, stamp)
        fields = sub_messages(manifest, 1)
        for field in fields:
            # Nothing in a field message is a writer's stamp.
            pass
        replace_subs(manifest, 1, fields)
        fragments = sub_messages(manifest, 2)
        for fragment in fragments:
            files = sub_messages(fragment, 2)
            for data_file in files:
                old = text_of(data_file, 1)
                if old in data_paths:
                    set_text(data_file, 1, data_paths[old])
            replace_subs(fragment, 2, files)
            deletion = first_sub(fragment, 3)
            if deletion is not None:
                old_id = str(varint_of(deletion, 3) or 0)
                if old_id in deletion_by_old:
                    set_varint(deletion, 3, int(deletion_by_old[old_id][0]))
                set_sub(fragment, 3, deletion)
        replace_subs(manifest, 2, fragments)

    for path in sorted((root / "_versions").glob("*.manifest")):
        path.write_bytes(patch_manifest(path.read_bytes(), patch))
    # The transaction files are not needed to read the snapshot.
    if (root / "_transactions").is_dir():
        shutil.rmtree(root / "_transactions")

# ── the sidecar: the reference reader's answer, in MoonFrame's shape ──


def dtype_text(ty: pa.DataType) -> str:
    if pa.types.is_null(ty):
        return "String"
    if pa.types.is_boolean(ty):
        return "Bool"
    if pa.types.is_integer(ty):
        return "Int"
    if (pa.types.is_floating(ty)):
        return "Float"
    if (pa.types.is_string(ty) or pa.types.is_large_string(ty)
            or pa.types.is_string_view(ty) or pa.types.is_binary(ty)
            or pa.types.is_large_binary(ty) or pa.types.is_binary_view(ty)
            or pa.types.is_fixed_size_binary(ty)):
        return "String"
    if pa.types.is_date32(ty):
        return "Date"
    if pa.types.is_date64(ty):
        return "Timestamp"
    if pa.types.is_timestamp(ty):
        return "Timestamp"
    if pa.types.is_duration(ty):
        return "Duration"
    if pa.types.is_decimal(ty):
        return "Decimal"
    if pa.types.is_list(ty) or pa.types.is_large_list(ty) or pa.types.is_fixed_size_list(ty):
        return f"List({dtype_text(ty.value_type)})"
    if pa.types.is_dictionary(ty):
        return dtype_text(ty.value_type)
    if pa.types.is_struct(ty):
        inner = ", ".join(
            f"{json.dumps(field.name, ensure_ascii=False)}: {dtype_text(field.type)}"
            for field in ty)
        return f"Struct({{{inner}}})"
    if pa.types.is_map(ty):
        return ("List(Struct({\"key\": " + dtype_text(ty.key_type) +
                ", \"value\": " + dtype_text(ty.item_type) + "}))")
    raise ValueError(f"no dtype for {ty}")


def double_bits(value: float) -> str:
    return "%016x" % struct.unpack(">Q", struct.pack(">d", value))[0]


def micros(value: int, unit: str) -> int:
    if unit == "s":
        return value * 1_000_000
    if unit == "ms":
        return value * 1_000
    if unit == "us":
        return value
    if value % 1_000:
        raise ValueError(f"{value} {unit} is not a whole microsecond")
    return value // 1_000


EPOCH = datetime(1970, 1, 1)


def datetime_micros(value) -> int:
    """A Python date or datetime as microseconds since the epoch, exactly."""
    if isinstance(value, datetime):
        if value.tzinfo is not None:
            value = value.astimezone(timezone.utc).replace(tzinfo=None)
        delta = value - EPOCH
        return (delta.days * 86_400 + delta.seconds) * 1_000_000 + delta.microseconds
    if isinstance(value, date):
        return (value - EPOCH.date()).days * 86_400_000_000
    raise TypeError(f"not a date: {value!r}")


def timedelta_micros(value: timedelta) -> int:
    return ((value.days * 86_400 + value.seconds) * 1_000_000 +
            value.microseconds)


def cell_text(value, ty: pa.DataType) -> str:
    if value is None:
        return "Null"
    if pa.types.is_null(ty):
        return "Null"
    if pa.types.is_boolean(ty):
        return "Bool true" if value else "Bool false"
    if pa.types.is_integer(ty):
        return f"Int {value}"
    if pa.types.is_floating(ty):
        number = float(value)
        if math.isnan(number):
            return "FloatNaN"
        return f"Float {double_bits(number)}"
    if (pa.types.is_string(ty) or pa.types.is_large_string(ty)
            or pa.types.is_string_view(ty)):
        return f"String {json.dumps(value, ensure_ascii=False)}"
    if (pa.types.is_binary(ty) or pa.types.is_large_binary(ty)
            or pa.types.is_binary_view(ty) or pa.types.is_fixed_size_binary(ty)):
        text = bytes(value).decode("utf-8")
        return f"String {json.dumps(text, ensure_ascii=False)}"
    if pa.types.is_date32(ty):
        return f"Date {datetime_micros(value) // 86_400_000_000}"
    if pa.types.is_date64(ty):
        return f"Timestamp {datetime_micros(value)}"
    if pa.types.is_timestamp(ty):
        return f"Timestamp {datetime_micros(value)}"
    if pa.types.is_duration(ty):
        return f"Duration {timedelta_micros(value)}"
    if pa.types.is_decimal(ty):
        return f"Decimal {format(value, 'f')}"
    if pa.types.is_dictionary(ty):
        return cell_text(value, ty.value_type)
    if pa.types.is_list(ty) or pa.types.is_large_list(ty) or pa.types.is_fixed_size_list(ty):
        items = ", ".join(cell_text(item, ty.value_type) for item in value)
        return f"List [{items}]"
    if pa.types.is_struct(ty):
        inner = ", ".join(
            f"{json.dumps(field.name, ensure_ascii=False)}: {cell_text(value.get(field.name), field.type)}"
            for field in ty)
        return f"Struct {{{inner}}}"
    if pa.types.is_map(ty):
        pairs = ", ".join(
            "Struct {" + json.dumps("key", ensure_ascii=False) + ": " +
            cell_text(key, ty.key_type) + ", " +
            json.dumps("value", ensure_ascii=False) + ": " +
            cell_text(item, ty.item_type) + "}"
            for key, item in value)
        return f"List [{pairs}]"
    raise ValueError(f"no cell for {ty}")


def sidecar_reads(root: Path, name: str) -> dict:
    dataset = lance.dataset(str(root))
    table = dataset.to_table()
    columns = []
    for field in table.schema:
        cells = [cell_text(value, field.type) for value in table.column(field.name).to_pylist()]
        columns.append({
            "name": field.name,
            "arrow": str(field.type),
            "dtype": dtype_text(field.type),
            "cells": cells,
        })
    return {
        "dir": name,
        "codec": "reads",
        "reference": "reads",
        "rows": table.num_rows,
        "columns": columns,
    }


def sidecar_refusal(name: str, variant: str, message: str,
                    reference: str = "reads") -> dict:
    return {
        "dir": name,
        "codec": "refuses",
        "variant": variant,
        "message": message,
        "reference": reference,
    }


def reference_outcome(root: Path) -> tuple[str, str | None]:
    try:
        table = lance.dataset(str(root)).to_table()
        return "reads", f"{table.num_rows} rows"
    except BaseException as error:  # noqa: BLE001 - the reference may panic
        return "fails", f"{type(error).__name__}: {str(error)[:200]}"


def write_text_lf(path: Path, text: str) -> None:
    with open(path, "w", encoding="utf-8", newline="\n") as handle:
        handle.write(text)


def write_sidecar(name: str, sidecar: dict) -> None:
    write_text_lf(
        FIXTURES / f"{name}.json",
        json.dumps(sidecar, ensure_ascii=False, indent=1) + "\n",
    )


# ── the datasets ────────────────────────────────────────────────────

SEED = 20261129


def table_basic() -> pa.Table:
    return pa.table({
        "name": pa.array(["alpha", None, "北京 Å", ""], type=pa.string()),
        "count": pa.array([1, None, -3, 4], type=pa.int64()),
    })


def table_append(start: int) -> pa.Table:
    return pa.table({
        "name": [f"n{start + i}" for i in range(3)],
        "count": list(range(start, start + 3)),
    })


def table_types() -> pa.Table:
    return pa.table({
        "bool": pa.array([True, None, False, True], type=pa.bool_()),
        "i8": pa.array([-1, None, 127, -128], type=pa.int8()),
        "u8": pa.array([1, None, 255, 0], type=pa.uint8()),
        "i16": pa.array([-1, None, 32767, -32768], type=pa.int16()),
        "u16": pa.array([1, None, 65535, 0], type=pa.uint16()),
        "i32": pa.array([-1, None, 2147483647, -2147483648], type=pa.int32()),
        "u32": pa.array([1, None, 4294967295, 0], type=pa.uint32()),
        "i64": pa.array([-1, None, 9223372036854775807, -9223372036854775808], type=pa.int64()),
        "u64": pa.array([1, None, 9223372036854775807, 5], type=pa.uint64()),
        "f16": pa.array([1.5, None, float("nan"), float("inf")], type=pa.float16()),
        "f32": pa.array([1.5, None, float("nan"), -float("inf")], type=pa.float32()),
        "f64": pa.array([1.5, None, float("-inf"), -0.0], type=pa.float64()),
        "str": pa.array(["alpha", None, "北京 Å", ""], type=pa.string()),
        "lstr": pa.array(["alpha", None, "🙂𝄞", ""], type=pa.large_string()),
        "strview": pa.array(["alpha", None, "é", ""], type=pa.string_view()),
        "bin": pa.array([b"\x00\x01", None, b"xy", b""], type=pa.binary()),
        "lbin": pa.array([b"ab", None, b"cd", b""], type=pa.large_binary()),
        "binview": pa.array([b"a\x00b", None, b"\xef\xbb\xbf", b""], type=pa.binary_view()),
        "fbin": pa.array([b"abc", None, b"xyz", b"\x00\x01\x02"], type=pa.binary(3)),
        "date32": pa.array([0, None, -1, 19000], type=pa.date32()),
        "date64": pa.array([0, None, -86400000, 19000 * 86400000], type=pa.date64()),
        "ts_s": pa.array([0, None, -1, 1900830925], type=pa.timestamp("s")),
        "ts_ms": pa.array([0, None, -1, 1900830925000], type=pa.timestamp("ms")),
        "ts_us": pa.array([0, None, -1, 1900830925000000], type=pa.timestamp("us")),
        "ts_ns": pa.array([0, None, -1000, 1900830925000000000], type=pa.timestamp("ns")),
        "ts_utc": pa.array([0, None, -1, 1900830925], type=pa.timestamp("s", "UTC")),
        "ts_tz": pa.array([0, None, -1, 1900830925], type=pa.timestamp("s", "America/New_York")),
        "dur_s": pa.array([0, None, -1, 5], type=pa.duration("s")),
        "dur_ms": pa.array([0, None, -1, 5], type=pa.duration("ms")),
        "dur_us": pa.array([0, None, -1, 5], type=pa.duration("us")),
        "dur_ns": pa.array([0, None, -1000, 5000], type=pa.duration("ns")),
        "dec9_2": pa.array([D("1.25"), None, D("-999.99"), D("0.05")], type=pa.decimal128(9, 2)),
        "dec38_0": pa.array([D("1234567890123456789012345678901234"), None, D("-1"), D("0")], type=pa.decimal128(38, 0)),
        "dec40_5": pa.array([D("1.25"), None, D("-1.00005"), D("0.05")], type=pa.decimal256(40, 5)),
        "decneg": pa.array([D("1200"), None, D("-3400"), D("500")], type=pa.decimal128(6, -2)),
        "nullcol": pa.array([None, None, None, None], type=pa.null()),
        "list_i32": pa.array([[1, None], None, [], [3]], type=pa.list_(pa.int32())),
        "llist_i32": pa.array([[1, None], None, [], [3]], type=pa.large_list(pa.int32())),
        "list_list": pa.array([[[1], []], None, [[None]], []], type=pa.list_(pa.list_(pa.int32()))),
        "fsl_f32": pa.array([[1, 2, 3], None, [None, 5, 6], [7, 8, 9]], type=pa.list_(pa.float32(), 3)),
        "fsl_struct": pa.array(
            [[{"x": 1.0, "y": 2.0}], None, [{"x": None, "y": 3.0}], [{"x": 4.0, "y": 5.0}]],
            type=pa.list_(pa.struct([("x", pa.float64()), ("y", pa.float64())]), 1)),
        "struct": pa.array(
            [{"a": 1, "b": "x"}, None, {"a": None, "b": None}, {"a": 4, "b": "z"}],
            type=pa.struct([("a", pa.int32()), ("b", pa.string())])),
        "struct_nested": pa.array(
            [{"a": {"c": 1}, "b": [1, 2]}, None, {"a": None, "b": []}, {"a": {"c": None}, "b": [None]}],
            type=pa.struct([("a", pa.struct([("c", pa.int64())])), ("b", pa.list_(pa.int16()))])),
        "map": pa.array(
            [[("k", 1)], None, [], [("k", None), ("j", 2)]],
            type=pa.map_(pa.string(), pa.int32())),
    })


def table_dicts() -> pa.Table:
    def dictionary(keys, values, key_type):
        return pa.DictionaryArray.from_arrays(pa.array(keys, type=key_type), pa.array(values))

    return pa.table({
        "d8": dictionary([0, 1, None, 0], ["a", "b"], pa.int8()),
        "d16": dictionary([0, 1, None, 2], ["a", "b", "c"], pa.int16()),
        "d32": dictionary([0, 1, None, 2], ["a", "b", "c"], pa.int32()),
        "d64": dictionary([0, 1, None, 2], ["a", "b", "c"], pa.int64()),
        "ds": dictionary([0, 1, None, 0], ["a", "北京"], pa.int32()),
        "dint": dictionary([2, 0, None, 1], [10, 20, 30], pa.int32()),
        "dfloat": dictionary([1, 0, None, 1], [1.5, -2.5], pa.int32()),
        "dbool": dictionary([1, 0, None, 1], [True, False], pa.int8()),
    })


def table_nested() -> pa.Table:
    i32 = pa.int32()
    return pa.table({
        "map_null_first": pa.array(
            [None, [("k", [1, 2])], [], [("j", [3])]],
            type=pa.map_(pa.string(), pa.list_(i32))),
        "list_list_empty_first": pa.array(
            [[[], [1]], None, [[], []], [[2, 3], []]], type=pa.list_(pa.list_(i32))),
        "struct_list_nested": pa.array(
            [{"a": {"b": {"c": [1, None]}}}, None, {"a": None}, {"a": {"b": None}}],
            type=pa.struct([("a", pa.struct([("b", pa.struct([("c", pa.list_(pa.int64()))]))]))])),
    })


def table_nested2() -> pa.Table:
    i32 = pa.int32()
    return pa.table({
        "list_deep": pa.array(
            [
                [[[[1]]]],
                None,
                [[[[2]]]],
                [],
            ],
            type=pa.list_(pa.list_(pa.list_(pa.list_(i32))))),
        "fsl_bool": pa.array([[True, False], None, [None, True], [False, False]], type=pa.list_(pa.bool_(), 2)),
        "fsl_dec": pa.array([[D("1.5"), D("2.5")], [None, D("3.5")], [D("-1"), D("0")], None],
                            type=pa.list_(pa.decimal128(5, 2), 2)),
    })


def table_nested3() -> pa.Table:
    i32 = pa.int32()
    return pa.table({
        "list_of_struct_list": pa.array(
            [[{"a": [1]}, {"a": []}], None, [{"a": None}], []],
            type=pa.list_(pa.struct([("a", pa.list_(pa.int16()))]))),
        "map_of_list": pa.array(
            [[("k", [1, 2])], None, [], [("j", None)]],
            type=pa.map_(pa.string(), pa.list_(i32))),
        "list_i32": pa.array([[None, 1], [], [2], None], type=pa.list_(i32)),
        "struct_nonnull": pa.array(
            [{"a": 1}, {"a": 2}, {"a": 3}, {"a": 4}],
            type=pa.struct([pa.field("a", pa.int32(), nullable=False)])),
    })


def table_fsl3() -> pa.Table:
    return pa.table({
        "c": pa.array(
            [[{"x": 1.0}, None, {"x": 3.0}], None, [None, None, None],
             [{"x": 4.0}, {"x": 5.0}, {"x": 6.0}]],
            type=pa.list_(pa.struct([("x", pa.float64())]), 3)),
    })


def table_shape(rows: int = 1200) -> pa.Table:
    rng = random.Random(SEED)
    long_strings = ["".join(rng.choice("abcdefghij") for _ in range(40)) for _ in range(64)]
    vocab = [f"cat_{i:02d}" for i in range(50)]
    return pa.table({
        "seq_i32": pa.array(range(rows), type=pa.int32()),
        "same_i32": pa.array([7] * rows, type=pa.int32()),
        "runs_i32": pa.array([i // 100 for i in range(rows)], type=pa.int32()),
        "rand_i64": pa.array([rng.getrandbits(63) for _ in range(rows)], type=pa.int64()),
        "f32": pa.array([rng.uniform(-1, 1) for _ in range(rows)], type=pa.float32()),
        "b": pa.array([i % 2 == 0 for i in range(rows)], type=pa.bool_()),
        "s_long": pa.array([long_strings[i % 64] for i in range(rows)], type=pa.string()),
        "s_rep": pa.array([vocab[rng.randrange(50)] for i in range(rows)], type=pa.string()),
        "s_null_half": pa.array([None if i % 2 else f"v{i}" for i in range(rows)], type=pa.string()),
        "list_i32": pa.array(
            [None if i % 7 == 0 else ([] if i % 5 == 0 else [i, None, i + 1][: i % 4]) for i in range(rows)],
            type=pa.list_(pa.int32())),
        "vec": pa.array([[float(i), 1.0, 2.0, 3.0] for i in range(rows)], type=pa.list_(pa.float32(), 4)),
    })


def table_pages(rows: int = 1100) -> pa.Table:
    return pa.table({
        "seq_i32": pa.array(range(rows), type=pa.int32()),
        "s_seq": pa.array([f"item_{i:06d}" for i in range(rows)], type=pa.string()),
        "f64": pa.array([(i % 97) / 97.0 for i in range(rows)], type=pa.float64()),
    })


def table_wide(rows: int = 40) -> pa.Table:
    rng = random.Random(SEED + 1)
    return pa.table({
        "bin400": pa.array([bytes(rng.getrandbits(8) & 0x7F for _ in range(400)) for _ in range(rows)], type=pa.binary()),
        "str400": pa.array(["".join(rng.choice("xyz") for _ in range(400)) for _ in range(rows)], type=pa.string()),
        "vec128": pa.array([[rng.random() for _ in range(128)] for _ in range(rows)], type=pa.list_(pa.float32(), 128)),
        "dec38": pa.array([None if i % 10 == 0 else D(i) / 1000 for i in range(rows)], type=pa.decimal128(38, 3)),
    })


def table_opt(rows: int = 60) -> pa.Table:
    rng = random.Random(SEED + 2)
    base = pa.table({
        "seq_i32": pa.array(range(rows), type=pa.int32()),
        "f64": pa.array([(i % 89) / 89.0 for i in range(rows)], type=pa.float64()),
        "f32": pa.array([rng.uniform(-1, 1) for _ in range(rows)], type=pa.float32()),
        "s_seq": pa.array([f"item_{i:06d}" for i in range(rows)], type=pa.string()),
    })
    return base.append_column(
        "pt",
        pa.array([{"x": i, "y": float(i)} for i in range(rows)],
                 type=pa.struct([("x", pa.int32()), ("y", pa.float64())])),
    )


def with_meta(table: pa.Table, meta: dict) -> pa.Table:
    fields = [pa.field(f.name, f.type, f.nullable, metadata=meta) for f in table.schema]
    return pa.table(table.columns, schema=pa.schema(fields, metadata=table.schema.metadata))


def table_nested_fullzip(rows: int = 40) -> pa.Table:
    nested = pa.table({
        "l": pa.array([[1, None], None, [], [3, 4, 5]] * (rows // 4), type=pa.list_(pa.int32())),
        "s": pa.array([{"a": 1, "b": "x"}, None, {"a": None, "b": None}, {"a": 4, "b": "zz"}] * (rows // 4)),
        "m": pa.array([[("k", 1)], None, [], [("k", None), ("j", 2)]] * (rows // 4),
                      type=pa.map_(pa.string(), pa.int32())),
        "t": pa.array(["short", None, "a bit longer string here to pass two hundred bytes? " * 4, "x"] * (rows // 4)),
    })
    return with_meta(nested, {"lance-encoding:structural-encoding": "fullzip"})


# ── writing the corpus ──────────────────────────────────────────────


def dataset_files(root: Path) -> dict[str, bytes]:
    return {
        path.relative_to(root).as_posix(): path.read_bytes()
        for path in sorted(root.rglob("*"))
        if path.is_file()
    }


def first_data_path(root: Path) -> str:
    """The path of the first data file the current manifest names."""
    for path in sorted((root / "_versions").glob("*.manifest"), reverse=True):
        prefix, manifest, major, minor = read_manifest_file(path.read_bytes())
        for fragment in sub_messages(manifest, 2):
            for data_file in sub_messages(fragment, 2):
                return "data/" + (text_of(data_file, 1) or "")
    return "data/?"


def manifest_version(path: Path) -> int:
    digits = path.name[:path.name.index(".")]
    return (1 << 64) - 1 - int(digits) if len(digits) == 20 else int(digits)


def latest_manifest(root: Path) -> Path:
    """The manifest file with the greatest version under the second scheme."""
    return max((path for path in (root / "_versions").glob("*.manifest")
                if not path.name.startswith("d")), key=manifest_version)


def patch_latest(root: Path, patch) -> None:
    path = latest_manifest(root)
    path.write_bytes(patch_manifest(path.read_bytes(), patch))


def patch_data_file(root: Path, patch) -> None:
    """`patch(data_file, fragment)` applied to the first data file."""
    path = latest_manifest(root)
    prefix, manifest, major, minor = read_manifest_file(path.read_bytes())
    done = False
    fragments = sub_messages(manifest, 2)
    for fragment in fragments:
        files = sub_messages(fragment, 2)
        for data_file in files:
            if not done:
                patch(data_file, fragment)
                done = True
        replace_subs(fragment, 2, files)
    replace_subs(manifest, 2, fragments)
    path.write_bytes(write_manifest_file(prefix, manifest, major, minor))


def set_logical(root: Path, name: str, logical: str) -> None:
    def patch(manifest: list[Field]) -> None:
        messages = sub_messages(manifest, 1)
        for message in messages:
            if text_of(message, 2) == name:
                set_text(message, 5, logical)
        replace_subs(manifest, 1, messages)
    patch_latest(root, patch)


def refusal(variant: str, message: str) -> dict:
    return {"variant": variant, "message": message}


def exact(variant: str, message: str) -> dict:
    return refusal(variant, message)


def make_corpus(only: set[str] | None = None) -> list[dict]:
    entries: list[dict] = []

    def record(name: str, root: Path, expected: dict | None) -> None:
        status, detail = reference_outcome(root)
        if expected is None:
            sidecar = sidecar_reads(root, name)
        else:
            sidecar = {
                "dir": name,
                "codec": "refuses",
                "variant": expected["variant"],
                "message": expected["message"],
                "reference": status,
            }
            if status == "fails":
                sidecar["reference_error"] = detail
        write_sidecar(name, sidecar)
        entries.append({
            "name": name,
            "kind": "data" if expected is None else "refused",
        })
        print(("data      " if expected is None else "refused   ") + name)

    def build(name: str, action, expected=None) -> Path | None:
        if only is not None and name not in only:
            return None
        root = FIXTURES / name
        try:
            action(root)
        except BaseException as error:  # noqa: BLE001 - the writer may panic
            shutil.rmtree(root, ignore_errors=True)
            print(f"SKIP {name}: {type(error).__name__}: {str(error)[:200]}")
            return None
        normalize_dataset(root)
        if callable(expected):
            expected = expected(root)
        record(name, root, expected)
        return root

    def simple(name: str, table: pa.Table, expected=None, **options) -> Path | None:
        return build(name, lambda root: lance.write_dataset(table, str(root), **options),
                     expected)

    # The basic snapshots.
    simple("one", table_basic())

    def append(root: Path) -> None:
        lance.write_dataset(table_basic(), str(root))
        lance.write_dataset(table_append(10), str(root), mode="append")
        lance.write_dataset(table_append(20), str(root), mode="append")

    build("append", append)

    def overwrite(root: Path) -> None:
        lance.write_dataset(table_basic(), str(root))
        lance.write_dataset(table_append(100), str(root), mode="overwrite")

    build("overwrite", overwrite)

    def delete(root: Path) -> None:
        table = pa.table({"name": [f"n{i}" for i in range(10)], "count": list(range(10))})
        lance.write_dataset(table, str(root))
        lance.dataset(str(root)).delete("count in (2, 5, 7)")

    build("delete", delete)

    def bitmap(root: Path) -> None:
        table = pa.table({"count": pa.array(range(5005), type=pa.int32())})
        lance.write_dataset(table, str(root))
        lance.dataset(str(root)).delete("count < 5000")

    build("delbitmap", bitmap)

    def update(root: Path) -> None:
        lance.write_dataset(table_basic(), str(root))
        lance.dataset(str(root)).update({"count": "count + 100"}, where="count >= 2")

    build("update", update)

    simple("empty_typed", pa.table({
        "name": pa.array([], type=pa.string()),
        "count": pa.array([], type=pa.int64()),
    }))
    simple("empty_null", pa.table({"c": pa.array([], type=pa.null())}))

    def no_columns(root: Path) -> None:
        lance.write_dataset(pa.table({}), str(root))

    build("no_columns", no_columns)

    def v1names(root: Path) -> None:
        lance.write_dataset(table_basic(), str(root), enable_v2_manifest_paths=False)
        lance.write_dataset(table_append(10), str(root), mode="append",
                            enable_v2_manifest_paths=False)

    build("v1names", v1names)

    # The directory variants a reader must see through.
    def hint_junk(root: Path) -> None:
        lance.write_dataset(table_basic(), str(root))
        (root / "_versions" / "latest_version_hint.json").write_text("not json")

    build("hint_junk", hint_junk)

    def hint_low(root: Path) -> None:
        lance.write_dataset(table_basic(), str(root))
        (root / "_versions" / "latest_version_hint.json").write_text('{"version":0}')

    build("hint_low", hint_low)

    def detached(root: Path) -> None:
        lance.write_dataset(table_basic(), str(root))
        lance.write_dataset(table_append(10), str(root), mode="append")
        latest = latest_manifest(root)
        shutil.copy(latest, root / "_versions" / "d9223372036854775808.manifest")

    build("detached", detached)

    # The types.
    simple("types", table_types())
    simple("dicts", table_dicts())
    simple("nested", table_nested())
    simple("nested2", table_nested2())
    simple("nested3", table_nested3())
    simple("fsl3", table_fsl3())
    simple("shape", table_shape())
    simple("pages", table_pages(), max_page_bytes=2048)
    simple("wide", table_wide())
    simple("fz", table_nested_fullzip())
    simple("odd_names", pa.table({
        "with space": [1, 2],
        "ünïcode_列": [1.5, None],
        "123": [True, False],
    }))

    def many_fragments(root: Path) -> None:
        table = pa.table({"a": list(range(500)), "b": [f"s{i}" for i in range(500)]})
        lance.write_dataset(table, str(root), max_rows_per_file=100)

    build("fragments", many_fragments)

    def evolve(root: Path) -> None:
        uri = str(root.resolve())
        lance.write_dataset(pa.table({"a": [1, 2], "b": ["x", "y"]}), uri)
        lance.write_dataset(pa.table({"a": [3], "b": ["z"]}), uri, mode="append")
        dataset = lance.dataset(uri)
        dataset.add_columns({"c": "a + 1"})
        dataset = lance.dataset(uri)
        dataset.drop_columns(["a"])
        dataset = lance.dataset(uri)
        dataset.add_columns({"d": "c + 1"})

    build("evolve", evolve)

    def two_files(root: Path) -> None:
        uri = str(root.resolve())
        lance.write_dataset(pa.table({"a": [1, 2, 3]}), uri)
        lance.dataset(uri).add_columns({"extra": "a * 2"})
        lance.dataset(uri).delete("a = 2")

    build("twofiles", two_files)

    def indexed(root: Path) -> None:
        uri = str(root.resolve())
        lance.write_dataset(pa.table({"a": list(range(100)), "b": [f"v{i}" for i in range(100)]}), uri)
        lance.dataset(uri).create_scalar_index("a", "BTREE")

    build("indexed", indexed)

    # The writer's options: general compression, byte stream split, run
    # length coding, the full zip layout and packed structs.
    simple("opt_lz4", with_meta(table_opt(), {"lance-encoding:compression": "lz4"}))
    simple("opt_zstd", with_meta(table_opt(), {"lance-encoding:compression": "zstd"}))
    simple("opt_bss", with_meta(table_opt(), {"lance-encoding:compression": "zstd",
                                              "lance-encoding:bss": "on"}))
    simple("opt_rle", with_meta(table_opt(), {"lance-encoding:rle-threshold": "0.0"}))
    simple("opt_fullzip", with_meta(table_opt(), {"lance-encoding:structural-encoding": "fullzip"}))
    simple("opt_packed", with_meta(table_opt(), {"lance-encoding:packed": "1"}), exact(
        "Unsupported",
        "lance: column \"pt\": a struct packed into one column, which this reader does not carry"))

    simple("ver21", table_basic(), data_storage_version="2.1")
    simple("ver20", table_basic(), data_storage_version="2.0", expected=lambda root: exact(
        "Unsupported",
        f"lance: the data file \"{first_data_path(root)}\" of 2.0, where this reader reads 2.1 and 2.2"))
    simple("ver23", table_basic(), data_storage_version="2.3", expected=lambda root: exact(
        "Unsupported",
        f"lance: the data file \"{first_data_path(root)}\" of 2.3, where this reader reads 2.1 and 2.2"))

    # The datasets this reader refuses, each written whole by the writer.
    refused_tables = {
        "time32s": pa.array([0, None, 86399, 1], type=pa.time32("s")),
        "time64us": pa.array([0, None, 86399999999, 1], type=pa.time64("us")),
        "time64ns": pa.array([0, None, 86399999999999, 1], type=pa.time64("ns")),
        "u64big": pa.array([1, None, 18446744073709551615, 5], type=pa.uint64()),
        "dec38big": pa.array([D("12345678901234567890123456789012345"), None, D("-1"), D("0")], type=pa.decimal128(38, 0)),
        "dec256big": pa.array([D("12345678901234567890123456789012345.12"), None, D("-1.5"), D("0")], type=pa.decimal256(76, 2)),
        "binnonutf": pa.array([b"\xff", None, b"\xfe", b"a"], type=pa.binary()),
        "tsnsbad": pa.array([1, None, 2, 3], type=pa.timestamp("ns")),
        "durnsbad": pa.array([1, None, 2, 3], type=pa.duration("ns")),
        "tsoverflow": pa.array([9223372036854775807, None, 0, 1], type=pa.timestamp("s")),
    }
    for name, array in refused_tables.items():
        if name in ("time32s", "time64us", "time64ns"):
            unit = {"time32s": "time32:s", "time64us": "time64:us",
                    "time64ns": "time64:ns"}[name]
            expected = exact("Unsupported", f"lance: column \"c\": a {unit} column, a time of day")
        elif name == "u64big":
            expected = exact("Unsupported", "lance: column \"c\": a UInt64 cell past Int64's range")
        elif name in ("dec38big", "dec256big"):
            expected = exact(
                "Unsupported",
                "lance: column \"c\": a decimal cell with more than 34 significant digits, "
                "past the 34 a decimal holds")
        elif name == "binnonutf":
            expected = exact(
                "ParseError",
                "lance: column \"c\": a cell that is not UTF-8; a binary column reads only "
                "when its bytes are text")
        elif name in ("tsnsbad", "durnsbad"):
            expected = exact(
                "Unsupported",
                "lance: column \"c\": a nanosecond count that is not a whole microsecond")
        else:
            expected = exact(
                "Unsupported",
                "lance: column \"c\": a timestamp or a span past the range a microsecond "
                "count reaches")
        simple(name, pa.table({"c": array}), expected)

    blob_table = pa.table(
        {"b": pa.array([bytes([i % 256] * 3000) for i in range(20)], type=pa.binary())},
        schema=pa.schema([pa.field("b", pa.binary(), metadata={"lance-encoding:blob": "true"})]))
    simple("blob", blob_table, exact(
        "Unsupported",
        "lance: column \"b\": a struct packed into one column, which this reader does not carry"))
    return entries


# ── make and verify ─────────────────────────────────────────────────

INDEX_NAME = "index.json"


def build_into(directory: Path, only: set[str] | None) -> list[dict]:
    global FIXTURES
    FIXTURES = directory
    if directory.exists():
        shutil.rmtree(directory)
    directory.mkdir(parents=True)
    entries = make_corpus(only)
    write_text_lf(
        directory / INDEX_NAME,
        json.dumps({"version": 1, "datasets": entries}, ensure_ascii=False, indent=1) + "\n",
    )
    return entries


def corpus_stats(directory: Path) -> tuple[int, int, int]:
    files = [path for path in directory.rglob("*") if path.is_file()]
    total = sum(path.stat().st_size for path in files)
    longest = max((len(str(path.relative_to(ROOT)).replace(os.sep, "/"))
                   for path in files), default=0)
    return total, len(files), longest


def make(only: set[str] | None) -> int:
    entries = build_into(FIXTURES, only)
    total, files, longest = corpus_stats(FIXTURES)
    print(f"datasets: {len(entries)}; files: {files}; bytes: {total}; "
          f"longest path from the workspace: {longest}")
    if total > 1_500_000:
        print("the corpus is past 1.5 MB")
        return 1
    if longest >= 200:
        print("a corpus path reaches 200 characters")
        return 1
    return 0


def compare_trees(left: Path, right: Path) -> list[str]:
    a = dataset_files(left)
    b = dataset_files(right)
    problems = []
    for name in sorted(set(a) | set(b)):
        if name not in a:
            problems.append(f"{name}: only in the second tree")
        elif name not in b:
            problems.append(f"{name}: only in the first tree")
        elif a[name] != b[name]:
            x, y = a[name], b[name]
            at = next((i for i, (p, q) in enumerate(zip(x, y)) if p != q),
                      min(len(x), len(y)))
            problems.append(f"{name}: differs at byte {at} ({len(x)} vs {len(y)} bytes)")
    return problems


def verify() -> int:
    with tempfile.TemporaryDirectory(prefix="lance-fixtures-") as temporary:
        regenerated = Path(temporary) / "reference"
        entries = build_into(regenerated, None)
        problems = compare_trees(FIXTURES, regenerated)
        if problems:
            for problem in problems:
                print("MISMATCH " + problem)
            print(f"verify: {len(problems)} differences between the corpus and a fresh run")
            return 1
        print(f"verify: {len(entries)} datasets are byte for byte the same on a fresh run")
        by_name = {entry["name"]: entry for entry in entries}
        checked = 0
        for name, entry in sorted(by_name.items()):
            root = regenerated / name
            sidecar = json.loads((regenerated / f"{name}.json").read_text(encoding="utf-8"))
            status, detail = reference_outcome(root)
            if status != sidecar.get("reference"):
                print(f"MISMATCH {name}: the reference {status}, the sidecar says "
                      f"{sidecar.get('reference')} ({detail})")
                return 1
            if sidecar["codec"] == "reads":
                fresh = sidecar_reads(root, name)
                if fresh["rows"] != sidecar["rows"] or fresh["columns"] != sidecar["columns"]:
                    print(f"MISMATCH {name}: the reference cells differ from the sidecar")
                    return 1
                checked += 1
            print(f"verify {name}: {status}")
        print(f"verify: {checked} datasets re-read cell for cell; all refusals confirmed")
    return 0


def main(argv: list[str]) -> int:
    command = argv[1] if len(argv) > 1 else ""
    only: set[str] | None = None
    if "--only" in argv:
        at = argv.index("--only")
        only = set(argv[at + 1].split(","))
    if command == "make":
        return make(only)
    if command == "verify":
        return verify()
    print(__doc__)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
