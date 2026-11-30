"""Generate the reference corpus of HDF5 table-format files under
``fixtures/reference`` and the JSON sidecar beside each, then verify both.

``make`` writes the corpus. A sidecar holds what the reference reader got
from its file — for every table, the columns' dtypes and every cell, as
the codec's stated rule spells a cell — and, where the codec refuses, the
variant and the exact text of its refusal. A cell is spelled ``<kind>
<payload>``: ``Null``, ``Float <16 hex digits of the IEEE bits>``,
``Int <decimal>``, ``Bool true``, ``String <JSON string>``,
``Timestamp <microseconds since 1970-01-01>``,
``Duration <microseconds>``. Four families:

- ``py_*`` — the reference writer's own files: ``to_hdf(format="table")``
  and the store's ``put``, with the options a caller can pass;
- ``h5_*`` — the second writer's: a reference file's attributes and
  layout transplanted through h5py into a file of another spelling —
  another filter, a big-endian member, a variable-length string, the
  newer format versions, a user block, a contiguous or compact layout,
  soft links, no row —, plain datasets that hold no table, and a link,
  a storage or an attribute spelling this reader refuses by name;
- ``bad_*`` — files broken in one place each: a byte patched in a valid
  file's superblock, headers, B-trees, datatype, chunk or zlib stream, a
  table-format attribute made to contradict its dataset, or a dataset
  under a frame's attributes that is no table;
- ``x_*`` — the reference writer's files the codec refuses by name: the
  fixed format, a series table, a multi-level index, a categorical, a
  period, a time zone, a complex number, another encoding, tuple labels.

``verify`` re-reads every file the reference reader opened at make time
and compares every cell with the sidecar; it exits non-zero on a mismatch.
The second writer is taken at the build that carries the reference
reader's own format library, so that the reference reader opens what it
wrote — the newest build writes spellings that library refuses.

    uv run --no-project --with pandas --with tables --with "h5py<3.16" python -I -X utf8 tools/gen_fixtures.py make
    uv run --no-project --with pandas --with tables --with "h5py<3.16" python -I -X utf8 tools/gen_fixtures.py verify
"""
import io
import json
import math
import os
import pickle
import struct
import sys
import warnings

import numpy as np
import pandas as pd
import h5py

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import h5layout as L  # noqa: E402

ROOT = os.path.dirname(HERE)
FIX = os.path.join(ROOT, "fixtures", "reference")
LOG = os.path.join(HERE, "logs")
INDEX = []
warnings.simplefilter("ignore")

DTYPES = {"f": "Float", "i": "Int", "u": "Int", "b": "Bool", "M": "Timestamp", "m": "Duration"}
SCALE = {"s": 10 ** 6, "ms": 10 ** 3, "us": 1}
ZLIB = dict(complevel=5, complib="zlib")


def log(text):
    print(text, flush=True)


# ── the cell spelling ────────────────────────────────────────────────

def bits(value):
    return struct.unpack("<Q", struct.pack("<d", value))[0]


def unit_of(dtype):
    name = np.dtype(dtype).name
    return name[name.index("[") + 1:-1] if "[" in name else "ns"


def micros(ticks, unit):
    """The microseconds a tick count names; None for a nanosecond count
    that is not a whole microsecond — which the codec refuses."""
    if unit == "ns":
        return None if ticks % 1000 else ticks // 1000
    return ticks * SCALE[unit]


def column_cells(col):
    """The cells of one column of a frame, spelled by the codec's rule."""
    arr = col.to_numpy()
    kind = arr.dtype.kind
    cells = []
    if kind == "f":
        for x in arr:
            cells.append("Null" if np.isnan(x) else "Float %016x" % bits(float(x)))
    elif kind in "iu":
        cells = ["Int %d" % int(x) for x in arr]
    elif kind == "b":
        cells = ["Bool %s" % ("true" if x else "false") for x in arr]
    elif kind in "Mm":
        unit = unit_of(arr.dtype)
        for x in arr.view("i8"):
            value = micros(int(x), unit)
            if int(x) == np.iinfo("i8").min:
                cells.append("Null")
            elif value is None:
                raise ValueError("a %s cell is not a whole microsecond" % np.dtype(arr.dtype).name)
            else:
                cells.append("%s %d" % (DTYPES[kind], value))
    else:
        for x in arr.tolist():
            if x is None or (isinstance(x, float) and math.isnan(x)):
                cells.append("Null")
            else:
                cells.append("String " + json.dumps(str(x), ensure_ascii=False))
    return cells


def columns_of(frame):
    out = []
    # By place, not by label: a frame may hold two columns of one name.
    for i, name in enumerate(frame.columns):
        col = frame.iloc[:, i]
        out.append({"name": str(name), "dtype": DTYPES.get(col.to_numpy().dtype.kind, "String"),
                    "cells": column_cells(col)})
    return out


def table_of(frame, key, source):
    return {"key": key, "rows": int(len(frame)), "source": source, "columns": columns_of(frame)}


# ── the sidecar ──────────────────────────────────────────────────────

def dumps(value, level=0):
    """JSON with twelve cells a line, so that a file of many rows stays a
    text a person can scan without the corpus growing by its whitespace."""
    pad = " " * level
    if isinstance(value, dict):
        items = [" " * (level + 1) + json.dumps(k, ensure_ascii=False) + ": " + dumps(v, level + 1)
                 for k, v in value.items()]
        return "{\n" + ",\n".join(items) + "\n" + pad + "}"
    if isinstance(value, list):
        plain = all(x is None or isinstance(x, (str, int, float, bool)) for x in value)
        if plain and len(json.dumps(value, ensure_ascii=False)) < 200:
            return json.dumps(value, ensure_ascii=False)
        if plain:
            lines = [", ".join(json.dumps(x, ensure_ascii=False) for x in value[i:i + 12])
                     for i in range(0, len(value), 12)]
            return "[\n" + ",\n".join(" " * (level + 1) + line for line in lines) + "\n" + pad + "]"
        items = [" " * (level + 1) + dumps(x, level + 1) for x in value]
        return "[\n" + ",\n".join(items) + "\n" + pad + "]"
    return json.dumps(value, ensure_ascii=False)


def refusal(variant, message, key="/df", call=None):
    """One refusal the codec answers: for the keys (``call``), for the
    default read (``key`` None), or for the key named."""
    entry = {"variant": variant, "message": "hdf: " + message}
    if call:
        entry["call"] = call
    else:
        entry["key"] = key
    return entry


def both(variant, message, keys):
    """A refusal of the default read and of every key named."""
    return [refusal(variant, message, key=None)] + [refusal(variant, message, key=k) for k in keys]


def put(name, data, origin, note, keys, tables=None, refusals=None, extra=None):
    """Write a file and its sidecar, and list it in the index. A name
    written twice would leave the first file's expectations orphaned, so
    the second write fails the step."""
    if any(entry["file"] == name for entry in INDEX):
        raise SystemExit("%s is written twice: the corpus holds one file per name" % name)
    with open(os.path.join(FIX, name), "wb") as f:
        f.write(data)
    side = {"file": name, "origin": origin, "note": note, "bytes": len(data), "keys": keys,
            "tables": tables or [], "refusals": refusals or []}
    if extra:
        side.update(extra)
    with open(os.path.join(FIX, name + ".json"), "w", encoding="utf-8", newline="\n") as f:
        f.write(dumps(side) + "\n")
    # The index lists the files and their counts; the sidecar holds the note.
    INDEX.append({"file": name, "origin": origin, "bytes": len(data),
                  "keys": keys, "tables": len(tables or []), "refusals": len(refusals or [])})
    log("  %-16s %7d bytes  %s" % (name, len(data), note))


# ── the reference reader ─────────────────────────────────────────────

def reference_keys(path):
    """The keys the reference's store lists for frame tables, in its order."""
    keys = []
    with pd.HDFStore(path, "r") as store:
        for key in store.keys():
            if store.get_storer(key).pandas_type == "frame_table":
                keys.append(key)
    return keys


def reference_tables(path, keys):
    """What the reference reader returns for each key, or the error it
    refused with."""
    try:
        return [table_of(pd.read_hdf(path, key=key), key, "reference") for key in keys], None
    except Exception as e:  # noqa
        return None, "%s: %s" % (type(e).__name__, str(e)[:160])


# ── the reference writer ─────────────────────────────────────────────

def write_pandas(name, frame, key="df", store_kw=None, put_kw=None):
    """Write `frame` with the reference writer, as `to_hdf` does — through
    the store's `put` in the table format — under `key`; the store's
    constructor options and `put`'s keyword arguments are the caller's.
    Answers the file's bytes."""
    path = os.path.join(FIX, name)
    options = dict(format="table", **(put_kw or {}))
    if store_kw:
        store = pd.HDFStore(path, mode="w", track_times=False, **store_kw)
        try:
            store.put(key, frame, **options)
        finally:
            store.close()
    else:
        frame.to_hdf(path, key=key, mode="w", **options)
    return open(path, "rb").read()


def pandas_file(name, frame, note, put_kw=None, store_kw=None, refusals=None):
    """A reference writer's file the codec reads: its tables from the
    reference reader — or, where that refuses the file it wrote (a frame
    of duplicate column names), from the frame itself."""
    data = write_pandas(name, frame, "df", store_kw, put_kw)
    path = os.path.join(FIX, name)
    held = reference_keys(path)
    tables, error = reference_tables(path, held)
    extra = {"reference_opens": tables is not None}
    if error:
        extra["reference_error"] = error
        tables = [table_of(frame, key, "generator") for key in held]
    put(name, data, "pandas", note, held, tables, refusals, extra)


# ── the second writer: a transplant through h5py ─────────────────────

def compound_like(dtype, big=False, vlen=False, enum=False):
    """The table's compound datatype in another spelling: numeric members
    big-endian, string members variable-length, a boolean member an enum."""
    fields = []
    for name in dtype.names:
        base, shape = dtype[name].base, dtype[name].shape
        if vlen and base.kind == "S":
            base = h5py.string_dtype(encoding="utf-8")
        elif enum and base.kind == "b":
            base = h5py.enum_dtype({"FALSE": 0, "TRUE": 1}, basetype="i1")
        elif big and base.kind in "iuf":
            base = base.newbyteorder(">")
        fields.append((name, base, shape) if shape else (name, base))
    return np.dtype(fields)


def convert(raw, old, new):
    if new.kind == "O":
        return np.array([x.decode("utf-8") if isinstance(x, bytes) else x for x in raw.ravel().tolist()],
                        dtype=object).reshape(raw.shape)
    if new.kind == "i" and old.kind == "b":
        return raw.astype("i1")
    if new.kind == "S":
        return raw
    return raw.astype(new.base if new.shape else new)


def put_string(obj, name, text):
    """Write a text attribute as the reference spells a Python string: a
    fixed-length UTF-8 string of exactly the text's length, which the
    reference's store reads back as text — an ASCII byte string of the
    same bytes it reads as bytes, and the object is then no table."""
    encoded = text.encode("utf-8")
    kind = h5py.h5t.C_S1.copy()
    kind.set_size(max(len(encoded), 1))
    kind.set_strpad(h5py.h5t.STR_NULLTERM)
    kind.set_cset(h5py.h5t.CSET_UTF8)
    attr = h5py.h5a.create(obj.id, name.encode("utf-8"), kind, h5py.h5s.create(h5py.h5s.SCALAR))
    # The memory type carries the same character set: the library converts
    # between character sets of one spelling only when they match.
    attr.write(np.array(encoded, dtype="S%d" % max(len(encoded), 1)), mtype=kind)


def copy_attrs(obj, values, override=None, drop=()):
    """Copy the attributes as the second writer spells a scalar: a pickled
    value stays a fixed-length ASCII byte string, a text value a fixed-length
    UTF-8 string, an integer keeps its width, a boolean becomes an enum;
    `override` replaces or adds a value, `drop` removes one — carried by
    `values` or already on the object."""
    merged = dict(values)
    if override:
        merged.update(override)
    for name in drop:
        if name != "TITLE" and name in obj.attrs:
            del obj.attrs[name]
    for name, entry in merged.items():
        if name in drop or name == "TITLE":
            continue
        # An attribute read off a file carries whether its string is text.
        value, as_text = (entry if isinstance(entry, tuple) else (entry, False))
        if name in obj.attrs:
            del obj.attrs[name]
        if as_text:
            if isinstance(value, bytes):
                value = value.decode("utf-8")
            put_string(obj, name, value)
            continue
        if isinstance(value, (bytes, np.bytes_)):
            value = bytes(value)
            obj.attrs.create(name, np.bytes_(value), dtype="S%d" % max(len(value), 1))
        elif isinstance(value, str):
            put_string(obj, name, value)
        elif isinstance(value, (bool, np.bool_)):
            obj.attrs.create(name, bool(value))
        else:
            obj.attrs.create(name, value)


def read_attrs(obj):
    """The attributes of a file's object: name -> the value and whether its
    string is text — a UTF-8 one, which the reference's store reads back as
    text — or a byte string, a pickle's or a number's."""
    out = {}
    for name in obj.attrs:
        kind = obj.attrs.get_id(name).get_type()
        as_text = kind.get_class() == h5py.h5t.STRING and kind.get_cset() == h5py.h5t.CSET_UTF8
        out[name] = (obj.attrs[name], as_text)
    return out


def rebuild(name, source, build, libver=None, userblock=0, soft=None):
    """Write through the second writer a file with a reference file's group
    attributes: `build` creates the dataset under the group — the table, or
    what stands in its place — from the compound datatype and the rows, and
    answers it; the table's attributes are copied onto it. Answers the
    file's bytes."""
    path = os.path.join(FIX, name)
    with h5py.File(io.BytesIO(source), "r") as src, \
            h5py.File(path, "w", libver=libver, userblock_size=userblock or None) as out:
        group = out.create_group("df")
        copy_attrs(group, read_attrs(src["df"]))
        table = build(group, src["/df/table"].dtype, src["/df/table"][()])
        if table is not None:
            copy_attrs(table, read_attrs(src["/df/table"]))
        for link, target in (soft or {}).items():
            out[link] = h5py.SoftLink(target)
    return open(path, "rb").read()


def transplant(name, source, frame, big=False, vlen=False, enum=False, libver=None, userblock=0,
               rows=None, layout="chunked", chunks=(2,), filters=None, fill=None, override=None,
               drop=(), soft=None, fresh=False, own_attrs=False):
    """A reference file's table in another spelling — the options name the
    members, the format versions, a user block, the layout, the chunk
    shape, the filters, the fill value, the attributes replaced or dropped
    and the soft links. Answers the file's bytes.

    With `libver` and no `fresh`, the table alone takes the newer spelling:
    the reference file is opened again with the format bounds raised and
    its table replaced in place, so the group keeps the attributes the
    reference writer gave it while the dataset takes the newer object
    header and layout message; with `own_attrs` the new table carries the
    format's own attributes alone. With `fresh`, a new file is written from
    the group's attributes up, so a group of twelve attributes stores
    them densely — which the reference reader does not open."""
    with h5py.File(io.BytesIO(source), "r") as src:
        dtype, data = src["/df/table"].dtype, src["/df/table"][()]
    new_dtype = compound_like(dtype, big, vlen, enum)
    new = np.zeros(len(data) if rows is None else rows, dtype=new_dtype)
    for member in dtype.names:
        new[member] = convert(data[member] if rows is None else data[member][:rows], dtype[member],
                              new_dtype[member])
    with h5py.File(io.BytesIO(source), "r") as src:
        gattrs, tattrs = read_attrs(src["df"]), read_attrs(src["/df/table"])
    if own_attrs:
        # Only the attributes the table format names a block by: a table of
        # the newest format that carries every attribute the reference
        # writer puts on it stores them densely, past the eight the compact
        # storage holds.
        tattrs = {k: v for k, v in tattrs.items() if k.startswith("values_block_")}
    # A replaced or dropped value belongs to the object that carries the
    # attribute: the table's own attributes by name, every other one the
    # group's.
    on_table = set(tattrs)

    def split(values):
        return ({k: v for k, v in (values or {}).items() if k not in on_table},
                {k: v for k, v in (values or {}).items() if k in on_table})

    group_override, table_override = split(override)
    group_drop = tuple(k for k in drop if k not in on_table)
    table_drop = tuple(k for k in drop if k in on_table)

    def build(group, _, __, keep=False):
        group.attrs  # the attributes are written by the caller
        target = group
        holder = {"g": gattrs, "t": tattrs}
        if keep:
            # The group keeps what the reference writer wrote; only a value
            # replaced or dropped is touched.
            if group_override or group_drop:
                copy_attrs(group, {}, group_override, group_drop)
        else:
            copy_attrs(group, holder["g"], group_override, group_drop)
        if layout == "empty":
            # No row: the extent is unlimited, as a chunked dataset with
            # no row must be, and nothing is written.
            dcpl = h5py.h5p.create(h5py.h5p.DATASET_CREATE)
            dcpl.set_chunk((1,))
            space = h5py.h5s.create_simple((0,), (h5py.h5s.UNLIMITED,))
            table = h5py.Dataset(h5py.h5d.create(group.id, b"table", h5py.h5t.py_create(new_dtype), space, dcpl=dcpl))
        elif layout in ("early", "extensible"):
            # Allocated when created, so a fixed extent stores its chunks
            # in a row; or of an unlimited extent, which an extensible
            # array indexes.
            dcpl = h5py.h5p.create(h5py.h5p.DATASET_CREATE)
            dcpl.set_chunk(chunks)
            if layout == "early":
                dcpl.set_alloc_time(1)  # H5D_ALLOC_TIME_EARLY
                space = h5py.h5s.create_simple(new.shape)
            else:
                space = h5py.h5s.create_simple(new.shape, (h5py.h5s.UNLIMITED,))
            dset = h5py.h5d.create(group.id, b"table", h5py.h5t.py_create(new_dtype), space, dcpl=dcpl)
            dset.write(h5py.h5s.ALL, h5py.h5s.ALL, new)
            table = h5py.Dataset(dset)
        elif layout == "chunked":
            table = group.create_dataset("table", data=new, dtype=new_dtype, chunks=chunks,
                                         fillvalue=fill, **(filters or {}))
        elif layout == "contiguous":
            table = group.create_dataset("table", data=new, dtype=new_dtype)
        else:
            dcpl = h5py.h5p.create(h5py.h5p.DATASET_CREATE)
            dcpl.set_layout(h5py.h5d.COMPACT)
            space = h5py.h5s.create_simple(new.shape)
            dset = h5py.h5d.create(group.id, b"table", h5py.h5t.py_create(new_dtype), space, dcpl=dcpl)
            dset.write(h5py.h5s.ALL, h5py.h5s.ALL, new)
            table = h5py.Dataset(dset)
        copy_attrs(table, holder["t"], table_override, table_drop)
        return None

    if libver and not fresh:
        # The table alone in the newer spelling: the reference file is
        # opened again with the format bounds raised, its table deleted
        # and built again under its group.
        buf = io.BytesIO(source)
        with h5py.File(buf, "r+", libver=libver) as out:
            del out["df/table"]
            build(out["df"], None, None, True)
        data = buf.getvalue()
        with open(os.path.join(FIX, name), "wb") as f:
            f.write(data)
        return data
    return rebuild(name, source, build, libver, userblock, soft)


def second(name, data, note, frame, keys=None, table_keys=None, refusals=None, read=True, **extra):
    """List a second writer's file: its tables from the reference reader
    when that opens it, else from the frame that was written. A file the
    codec refuses holds no table in its sidecar, whatever the reference
    reader gets from it."""
    keys = ["/df"] if keys is None else keys
    reads = keys if table_keys is None else table_keys
    tables, error = reference_tables(os.path.join(FIX, name), reads) if reads else (None, None)
    more = {"reference_opens": tables is not None}
    if error:
        more["reference_error"] = error
    if tables is None and reads:
        tables = [table_of(frame, key, "generator") for key in reads]
    if not read:
        tables = None
    more.update(extra)
    put(name, data, "h5py", note, keys, tables, refusals, more)


# ── the frames ───────────────────────────────────────────────────────

def stamps(values):
    """Instants from ISO 8601 text of mixed lengths."""
    return pd.to_datetime(values, format="ISO8601")


def frame_base():
    return pd.DataFrame({
        "i": [1, 2, 3],
        "s": ["a", "bc", None],
        "b": [True, False, True],
        "d": stamps(["2020-01-01 12:34:56.789", None, "1969-12-31 23:59:59.999999"]),
        "t": pd.to_timedelta([1, None, 3], unit="s"),
        "f": [1.5, None, 2.25],
    })


def frame_mixed():
    return pd.DataFrame({
        "fa": [0.0, -0.0, 1.5, float("inf")],
        "fb": [None, 2.5, -float("inf"), 5e-324],
        "fc": [1.0, 1e300, None, 3.0],
        "ia": [-(2 ** 63), 2 ** 63 - 1, 0, -1],
        "ib": [10, 20, 30, 40],
        "sa": ["a", "  padded  ", None, "日本語テキスト"],
        "sb": ["nan", "x" * 40, "_nan_", ""],
        "ba": [True, False, True, False],
        "da": stamps(["2020-01-01", None, "2262-04-11 23:47:16.854775", "1677-09-21 00:12:43.145225"]),
    })


def frame_pair():
    """Two float columns — one block, three attributes on the table — so
    that the newest format keeps the table's attributes compact."""
    return pd.DataFrame({"a": [1.5, None, 2.5], "b": [2.5, 3.5, 4.5]})


def frame_ints():
    return pd.DataFrame({
        0: np.array([-128, 127, 0], "int8"),
        1: np.array([-32768, 32767, 1], "int16"),
        2: np.array([-(2 ** 31), 2 ** 31 - 1, 2], "int32"),
        3: np.array([-(2 ** 63), 2 ** 63 - 1, 3], "int64"),
        4: np.array([0, 255, 4], "uint8"),
        5: np.array([0, 65535, 5], "uint16"),
        6: np.array([0, 2 ** 32 - 1, 6], "uint32"),
        7: np.array([0, 2 ** 63 - 1, 7], "uint64"),
        8: np.array([1.5, 3.25, -0.0], "float32"),
    })


def frame_time():
    moments = stamps(["2020-01-01 12:34:56", None, "1970-01-01"])
    spans = pd.to_timedelta([1, None, 3], unit="s")
    return pd.DataFrame({
        "ds": moments.astype("datetime64[s]"),
        "dms": moments.astype("datetime64[ms]"),
        "dus": moments.astype("datetime64[us]"),
        "dns": moments.astype("datetime64[ns]"),
        "ts": spans.astype("timedelta64[s]"),
        "tms": spans.astype("timedelta64[ms]"),
        "tus": spans.astype("timedelta64[us]"),
        "tns": spans.astype("timedelta64[ns]"),
    })


def frame_wide():
    """Four hundred rows over two chunks: a block of four floats and a
    block of three wide text columns with missing values. The rows are
    made wide by the text so that the writer's 64 KB chunk holds few."""
    n = 400
    frame = {("c%02d" % i): [1.0 * (i + 1) + (r % 7) * 0.5 for r in range(n)] for i in range(4)}
    frame.update({"sa": ["row %04d " % r + "a" * 40 for r in range(n)],
                  "sb": ["日本 %d " % (r % 97) + "文" * 15 for r in range(n)],
                  "sc": [None if r % 13 == 5 else "" if r % 17 == 3 else "x" * (r % 23) + "y" * 30 for r in range(n)]})
    return pd.DataFrame(frame)


def frame_nulls():
    return pd.DataFrame({"f": [np.nan, np.nan, np.nan], "s": [None, None, None], "k": [1, 2, 3]})


def frame_dupcols():
    return pd.DataFrame([[1.0, 2.0, "x"], [3.0, 4.0, "y"], [5.0, 6.0, "x"]], columns=["a", "a", "s"])


def frame_stored():
    return pd.DataFrame({"a\\b": [1.0], "line\nbreak": [2.0], "é": [3.0], "日本": [4.0], 'q"uote': [5.0]})


# ── patched files ────────────────────────────────────────────────────

def fletcher32(data):
    sum1 = sum2 = 0
    i = 0
    while i < len(data):
        word = ((data[i] << 8) | data[i + 1]) if i + 1 < len(data) else data[i] << 8
        sum1 = (sum1 + word) % 65535
        sum2 = (sum2 + sum1) % 65535
        i += 2
    return (sum2 << 16) | sum1


def patched(name, base, edit, message, variant="ParseError", keys=None, note=""):
    """A valid file with one place patched. `edit` receives the layout and
    patches its bytes; `message` spells the refusal from the layout and
    from what `edit` noted under `facts`. When `keys` is None the keys
    themselves refuse; else the keys answer and the default read — and the
    read of every key — refuses."""
    lay = L.Layout(base)
    facts = {}
    edit(lay, facts)
    text = message(lay, facts)
    refusals = [refusal(variant, text, call="keys")] if keys is None else both(variant, text, keys)
    put(name, lay.bytes(), "synthetic", note or name[4:], keys, None, refusals)


def table_at(lay):
    """The table dataset's byte in a version 1 or a version 2 file."""
    if lay.version >= 2:
        return lay.links2(lay.links2(lay.root)["df"]["addr"])["table"]["addr"]
    return lay.path("/df/table")


def message_byte(lay, group, kind):
    """The byte the data of the message of that kind starts at, in the
    group's header — a version 2 one when the file is of the newer format.
    The codec names this byte when it refuses a message."""
    if lay.version >= 2 or bytes(lay.b[group:group + 4]) == b"OHDR":
        return lay.message2(group, kind)["data"]
    return lay.message(group, kind)["data"]


def index_byte(data, table):
    """The byte the index type of a version 4 layout is spelled at. The
    codec names this byte when it refuses the index."""
    m = L.Layout(data).message(table, 0x08)
    p = m["data"]
    rank, width = data[p + 3], data[p + 4]
    return p + 5 + width * rank


def filter_byte(lay, table):
    """The byte the first filter of a table's pipeline starts at."""
    pipeline = lay.message(table, 0x0B)
    return pipeline["data"] + (8 if lay.b[pipeline["data"]] == 1 else 2)


def first_chunk(lay):
    return lay.chunks(table_at(lay))[0]


def root_tree(lay):
    return lay.symbol_table(lay.root)[0]


# ── make ─────────────────────────────────────────────────────────────

def make():
    os.makedirs(FIX, exist_ok=True)
    os.makedirs(LOG, exist_ok=True)
    for name in os.listdir(FIX):
        os.remove(os.path.join(FIX, name))
    log("pandas %s, h5py %s (HDF5 %s), numpy %s" %
        (pd.__version__, h5py.__version__, h5py.version.hdf5_version, np.__version__))

    # ── the reference writer's files, read ──
    log("files the reference writer wrote:")
    pandas_file("py_default.h5", frame_base(),
                "to_hdf(format='table') with every default: the query index, no filter")
    pandas_file("py_mixed.h5", frame_mixed(),
                "complevel=5, complib='zlib': a block of three floats, one of two ints, "
                "two text columns beside a literal nan, the number extremes",
                dict(index=False, **ZLIB))
    pandas_file("py_zlib.h5", frame_base(),
                "complevel=5, complib='zlib': shuffle then deflate; int, float, text, bool, datetime, timedelta",
                dict(index=False, **ZLIB))
    base = open(os.path.join(FIX, "py_zlib.h5"), "rb").read()
    pandas_file("py_flet.h5", frame_base(),
                "the store with complevel=1, complib='zlib', fletcher32=True: shuffle, deflate, fletcher32",
                dict(index=False), dict(complevel=1, complib="zlib", fletcher32=True))
    with pd.HDFStore(os.path.join(FIX, "py_keys.h5"), mode="w", track_times=False, **ZLIB) as store:
        store.put("a", pd.DataFrame({"x": [1, 2]}), format="table", index=False)
        store.put("b", pd.DataFrame({"y": ["p", "q"]}), format="table", index=False)
        store.put("g/c", pd.DataFrame({"z": [1.5, None]}), format="table", index=False)
        store.put("s", pd.Series([1, 2, 3], name="v"), format="table", index=False)
        # An old-style group without a link, which the walk meets and lists
        # no key for.
        store._handle.create_group("/", "empty")
    path = os.path.join(FIX, "py_keys.h5")
    held = reference_keys(path)
    put("py_keys.h5", open(path, "rb").read(), "pandas",
        "three frame tables under /a, /b and /g/c beside a series table under /s and an empty group", held,
        reference_tables(path, held)[0],
        [refusal("InvalidOperation", "the file holds no table under \"/nope\"; its keys: /a, /b, /g/c", key="/nope"),
         refusal("Unsupported", "\"/s\" holds an object of pandas_type \"series_table\", which this reader does not read", key="/s"),
         refusal("InvalidOperation", "the file holds no table under \"/\"; its keys: /a, /b, /g/c", key="/")],
        {"reference_opens": True})
    simple = [
        ("py_ints.h5", frame_ints(), "every integer width, signed and not, and a 32-bit float, under integer column labels", True),
        ("py_time.h5", frame_time(), "datetimes and timedeltas in every unit: seconds, milliseconds, microseconds, nanoseconds", True),
        ("py_single.h5", pd.DataFrame({"a": [1.5], "s": ["only"]}), "one row", True),
        ("py_pair.h5", frame_pair(), "two float columns in one block, one missing value, three rows", True),
        ("py_wide.h5", frame_wide(), "400 rows over two chunks: a block of four floats, a block of three wide text columns with missing values", True),
        ("py_nulls.h5", frame_nulls(), "a float column of nothing but NaN, a text column of nothing but missing values", True),
        ("py_dupcols.h5", frame_dupcols(), "two columns of one name in one block", True),
        ("py_nanlit.h5", pd.DataFrame({"s": ["nan", "abc"]}), "the literal text nan with no missing value: kept as it is", True),
        ("py_stored.h5", frame_stored(), "column names that need the text escapes: a backslash, a line feed, non-ASCII, a quote", True),
    ]
    for name, frame, note, no_index in simple:
        pandas_file(name, frame, note, dict(ZLIB, index=not no_index))
    lay = L.Layout(open(os.path.join(FIX, "py_wide.h5"), "rb").read())
    wide_chunks = len(lay.chunks(table_at(lay)))
    log("  py_wide.h5: %d chunks" % wide_chunks)
    if wide_chunks != 2:
        raise SystemExit("py_wide.h5 holds %d chunks, where two were planned" % wide_chunks)
    pandas_file("py_datacols.h5", pd.DataFrame({"a": [1.5, 2.5], "b": [3.5, 4.5], "s": ["x", "y"]}),
                "data_columns=['a', 's']: two scalar members beside the blocks",
                dict(index=False, **ZLIB, data_columns=["a", "s"]))
    pandas_file("py_nanrep.h5", pd.DataFrame({"s": ["a", None]}),
                "nan_rep='NULL': the group's sentinel, the marker unset",
                dict(index=False, **ZLIB, nan_rep="NULL"))

    # ── the reference writer's files the codec refuses by name ──
    log("files the reference writer wrote and the codec refuses:")
    fixed = " holds a frame in the fixed format, whose values are pickled Python object arrays this reader does not decode"
    frame_base()[["i", "f"]].to_hdf(os.path.join(FIX, "x_fixed.h5"), key="df", format="fixed", mode="w")
    put("x_fixed.h5", open(os.path.join(FIX, "x_fixed.h5"), "rb").read(), "pandas",
        "to_hdf(format='fixed'): pickled object arrays", [], None,
        both("Unsupported", '"/df"' + fixed, ["/df"]), {"reference_opens": True})
    refused = [
        ("x_series.h5", "a series table: not a frame", "series", [],
         "\"/s\" holds an object of pandas_type \"series_table\", which this reader does not read"),
        ("x_multi.h5", "a MultiIndex frame", "multi", ["/mi"],
         "\"/mi\" is a frame table with a multi-level index (table_type appendable_multiframe), whose index levels this reader does not carry"),
        ("x_cat.h5", "a categorical column", "cat", ["/df"],
         "column \"c\" is a categorical column, whose codes and categories this reader does not carry"),
        ("x_period.h5", "a period column", "period", ["/df"],
         "column \"p\" has the dtype \"period[M]\", which this reader does not carry"),
        ("x_tz.h5", "a datetime column with a time zone", "tz", ["/df"],
         "column \"tz\" of the group \"/df\" is a datetime with a time zone, which this reader does not carry"),
        ("x_complex.h5", "a complex column", "complex", ["/df"],
         "column \"c\" has the dtype \"complex128\", which this reader does not carry"),
        ("x_enc.h5", "encoding='latin-1'", "enc", ["/df"],
         "the encoding \"latin-1\" named by the group \"/df\", which this reader does not decode"),
        ("x_tuplecols.h5", "columns that are a MultiIndex: tuple labels", "tuplecols", ["/df"],
         "the attribute \"non_index_axes\" of the group \"/df\" names a column with a label that is neither text nor an integer, which this reader does not carry"),
    ]
    for name, note, kind, keys, message in refused:
        path = os.path.join(FIX, name)
        if kind == "series":
            pd.Series([1, 2, 3], name="v").to_hdf(path, key="s", format="table", mode="w", index=False, **ZLIB)
        elif kind == "multi":
            pd.DataFrame({"a": [1.5, 2.5]},
                          index=pd.MultiIndex.from_tuples([("x", 1), ("y", 2)], names=["lv", "num"])) \
                .to_hdf(path, key="mi", format="table", mode="w", index=False, **ZLIB)
        else:
            frame = {"cat": pd.DataFrame({"c": pd.Categorical(["x", "y", None])}),
                     "period": pd.DataFrame({"p": pd.period_range("2020-01", periods=2, freq="M")}),
                     "tz": pd.DataFrame({"tz": stamps(["2020-01-01 12:34:56", None]).tz_localize("Asia/Tokyo")}),
                     "complex": pd.DataFrame({"c": np.array([1 + 2j, 3 + 4j])}),
                     "enc": pd.DataFrame({"s": ["a", "é"]}),
                     "tuplecols": pd.DataFrame(np.ones((2, 2)), columns=pd.MultiIndex.from_tuples([("x", "a"), ("x", "b")]))}[kind]
            options = dict(index=False, **ZLIB)
            if kind == "enc":
                options["encoding"] = "latin-1"
            frame.to_hdf(path, key="df", format="table", mode="w", **options)
        data = open(path, "rb").read()
        put(name, data, "pandas", note, keys, None, both("Unsupported", message, keys),
            {"reference_opens": True})
    path = os.path.join(FIX, "x_nsfrac.h5")
    pd.DataFrame({"d": stamps(["2020-01-01 12:34:56.789123456", None])}) \
        .to_hdf(path, key="df", format="table", mode="w", index=False, **ZLIB)
    put("x_nsfrac.h5", open(path, "rb").read(), "pandas",
        "a datetime64[ns] cell that is not a whole microsecond", ["/df"], None,
        both("InvalidOperation",
             "row 1, column \"d\": a nanosecond tick that is not a whole number of microseconds, which this reader does not carry",
             ["/df"]), {"reference_opens": True})

    # ── the second writer's files ──
    log("files the second writer wrote:")
    plain = transplant("h5_plain.h5", base, frame_base())
    second("h5_plain.h5", plain, "a reference file's table transplanted: chunked without a filter, two chunks", frame_base())
    frame = frame_base()
    second("h5_deflate.h5", transplant("h5_deflate.h5", base, frame, chunks=(2,), filters=dict(compression="gzip", compression_opts=5)),
           "deflate alone", frame)
    second("h5_shuffle.h5", transplant("h5_shuffle.h5", base, frame, chunks=(2,), filters=dict(shuffle=True)),
           "shuffle alone", frame)
    second("h5_flet.h5", transplant("h5_flet.h5", base, frame, chunks=(2,), filters=dict(fletcher32=True)),
           "fletcher32 alone", frame)
    second("h5_all.h5", transplant("h5_all.h5", base, frame, chunks=(2,),
                                   filters=dict(shuffle=True, fletcher32=True, compression="gzip")),
           "shuffle, fletcher32 and deflate in one pipeline", frame)
    second("h5_bigend.h5", transplant("h5_bigend.h5", base, frame, chunks=(2,), big=True),
           "every numeric member big-endian", frame)
    # The variable-length table is built on the one-row file, so that the
    # heap collection it needs is the corpus's only one of its size.
    single = open(os.path.join(FIX, "py_single.h5"), "rb").read()
    single_frame = pd.DataFrame({"a": [1.5], "s": ["only"]})
    second("h5_vlen.h5", transplant("h5_vlen.h5", single, single_frame, chunks=(1,), vlen=True),
           "the text member a variable-length string", single_frame)
    second("h5_enum.h5", transplant("h5_enum.h5", base, frame, chunks=(2,), enum=True),
           "the boolean member an enum over a one-byte integer", frame)
    # the table alone in the newer spelling: the reference file is opened
    # again with the format bounds raised and its table replaced in place,
    # carrying the format's own attributes alone — a table of this format
    # with every attribute the reference writer puts on it stores them
    # densely, which the codec refuses by name
    pair = open(os.path.join(FIX, "py_pair.h5"), "rb").read()
    pair_frame = frame_pair()
    second("h5_v4.h5", transplant("h5_v4.h5", pair, pair_frame, chunks=(3,), libver="latest", own_attrs=True),
           "a two-column table replaced under libver='latest': a version 2 object header, a version 4 layout, one chunk",
           pair_frame)
    second("h5_v4_filt.h5", transplant("h5_v4_filt.h5", pair, pair_frame, chunks=(3,), libver="latest", own_attrs=True,
                                       filters=dict(compression="gzip")),
           "a two-column table replaced under libver='latest': one filtered chunk, its size and filter mask in the layout",
           pair_frame)
    second("h5_v4_impl.h5", transplant("h5_v4_impl.h5", pair, pair_frame, chunks=(2,), libver="latest", own_attrs=True,
                                       layout="early"),
           "a two-column table replaced under libver='latest': a fixed extent allocated when created, two chunks in a row",
           pair_frame)
    refused_index = [
        ("h5_v4_fa.h5", "two chunks of a fixed extent: a fixed array", {}, "a fixed array"),
        ("h5_v4_ea.h5", "an unlimited extent: an extensible array", dict(layout="extensible"), "an extensible array"),
    ]
    for name, note, options, named in refused_index:
        data = transplant(name, pair, pair_frame, chunks=(2,), libver="latest", own_attrs=True, **options)
        second(name, data, "a two-column table replaced under libver='latest': " + note, pair_frame, read=False,
               refusals=both("Unsupported", "byte %d: a dataset indexed by %s, which this reader does not read"
                            % (index_byte(data, table_at(L.Layout(data))), named), ["/df"]))
    # A one-dimensional table never receives a version 2 B-tree index from
    # either library — the other index types always apply — so a single
    # chunk's index type is patched to name it, without the six bytes of
    # index information that type carries; and a fixed array's type is
    # patched to a type the format does not define.
    for name, note, source, value in (
            ("bad_v4bt.h5", "a version 4 layout's index type patched to a version 2 B-tree, without the index information its type carries", "h5_v4.h5", 5),
            ("bad_v4idx.h5", "a version 4 layout's index type patched to 6", "h5_v4_fa.h5", 6)):
        def retype(lay, facts, value=value):
            facts["type"] = index_byte(lay.b, table_at(lay))
            message = lay.message(table_at(lay), 0x08)
            facts["end"] = message["data"] + message["size"]
            lay.b[facts["type"]] = value

        patched(name, open(os.path.join(FIX, source), "rb").read(), retype,
                lambda l, f: "byte %d: a chunk index of type %d" % (f["type"], value) if value == 6 else
                "byte %d: the data ends at byte %d, 8 bytes being needed" % (f["type"] + 7, f["end"]),
                "ParseError", keys=["/df"], note=note)
    second("h5_userb.h5", transplant("h5_userb.h5", base, frame, chunks=(2,), userblock=512),
           "a 512-byte user block before the superblock", frame)
    second("h5_contig.h5", transplant("h5_contig.h5", base, frame, layout="contiguous"),
           "a contiguous layout", frame)
    second("h5_compact.h5", transplant("h5_compact.h5", base, frame, layout="compact"),
           "a compact layout: the data in the layout message", frame)
    second("h5_norows.h5", transplant("h5_norows.h5", base, frame, rows=0, layout="empty"),
           "no row, the columns kept", frame.iloc[:0])
    second("h5_soft.h5", transplant("h5_soft.h5", base, frame, chunks=(2,), soft={"alias": "/df", "rel": "df"}),
           "soft links /alias (absolute) and /rel (relative) to the table's group, read through; no keys of their own",
           frame, table_keys=["/df", "/alias", "/rel"])
    looped = transplant("h5_softloop.h5", base, frame, chunks=(2,), soft={"loop": "/loop"})
    second("h5_softloop.h5", looped, "a soft link /loop naming itself: sixty-four hops, then a refusal", frame,
           refusals=[refusal("ParseError", "byte %d: soft links nested more than 64 deep" % L.Layout(looped).root, key="/loop")])
    # The table's own link a soft link: to the table under another name,
    # read through; to a path the file does not hold, refused.
    def relinked(name, target, note, read=True, refusals=None):
        data = transplant(name, base, frame, chunks=(2,))
        path = os.path.join(FIX, name)
        with h5py.File(path, "r+") as out:
            out["df"].move("table", "data")
            out["df"]["table"] = h5py.SoftLink(target)
        second(name, open(path, "rb").read(), note, frame, read=read, refusals=refusals)

    relinked("h5_softtable.h5", "/df/data", "the table's link /df/table a soft link to /df/data, read through")
    relinked("h5_softmiss.h5", "/df/nowhere", "the table's link /df/table a soft link to a path the file does not hold",
             read=False, refusals=both("ParseError", 'the group "/df": its "table" link names a path the file does not hold', ["/df"]))
    # the sentinel spelled as a pickled text, with the marker gone: the text
    # stays a cell, since the bytes were written with the default sentinel
    second("h5_nanpick.h5", transplant("h5_nanpick.h5", base, frame, chunks=(2,), override={"nan_rep": pickle.dumps("NULL", 0)},
                                       drop=("data_col_nan_rep",)),
           "nan_rep spelled as a pickled text, the marker unset: the literal nan stays a cell", frame.assign(s=["a", "bc", "nan"]))
    second("h5_noinfo.h5", transplant("h5_noinfo.h5", base, frame, chunks=(2,), drop=("info",)),
           "no info attribute", frame)
    for name, expect in (("h5_v4.h5", 1), ("h5_v4_filt.h5", 1), ("h5_v4_impl.h5", 2),
                         ("h5_v4_fa.h5", 3), ("h5_v4_ea.h5", 4)):
        lay = L.Layout(open(os.path.join(FIX, name), "rb").read())
        kind = lay.layout(table_at(lay))["index_type"]
        if kind != expect:
            raise SystemExit("%s: the chunk index is of type %r, where %d was planned" % (name, kind, expect))

    # no table, or a spelling refused by name
    path = os.path.join(FIX, "h5_plain_ds.h5")
    with h5py.File(path, "w") as out:
        out["numbers"] = np.arange(5, dtype="int64")
        out.create_group("grp")
        # A committed datatype: an object that is neither a group nor a dataset.
        out["typed"] = np.dtype("int32")
    put("h5_plain_ds.h5", open(path, "rb").read(), "h5py", "plain datasets and an empty group: no table", [], None,
        [refusal("Unsupported", "the file holds no frame in the table format", key=None),
         refusal("InvalidOperation", "the file holds no table under \"/numbers\"; its keys: none", key="/numbers")])
    dense_links = "byte %d: a group storing its links densely (a fractal heap with a version 2 B-tree), which this reader does not read"
    dense_attrs = "byte %d: an object storing its attributes densely (a fractal heap with a version 2 B-tree), which this reader does not read"
    refused_by_name = [
        ("h5_dense.h5", "a group storing its links densely: a fractal heap with a version 2 B-tree",
         "latest", "dense", 0x02, dense_links),
        ("h5_dattr.h5", "an object storing its attributes densely", "latest", "dattr", 0x15, dense_attrs),
        ("h5_v3.h5", "a frame's group written from scratch under libver='latest': superblock 3, version 2 object "
         "headers, twelve attributes stored densely", "latest", "v3", 0x15, dense_attrs),
        ("h5_phase.h5", "a root header storing the attribute phase change thresholds, a group storing its links densely",
         None, "phase", 0x02, dense_links),
        ("h5_ext.h5", "an external link", None, "ext", 0x06, "byte %d: the external link \"ext\", which this reader does not follow"),
    ]
    for name, note, libver, kind, message_kind, message in refused_by_name:
        path = os.path.join(FIX, name)
        if kind == "v3":
            data = transplant(name, base, frame, chunks=(3,), libver="latest", fresh=True)
        else:
            if kind == "phase":
                # The creation properties carry the thresholds that move an
                # object's attributes into a dense storage; the root header
                # then stores them.
                fcpl = h5py.h5p.create(h5py.h5p.FILE_CREATE)
                fcpl.set_attr_phase_change(64, 60)
                fapl = h5py.h5p.create(h5py.h5p.FILE_ACCESS)
                fapl.set_libver_bounds(h5py.h5f.LIBVER_LATEST, h5py.h5f.LIBVER_LATEST)
                out = h5py.File(h5py.h5f.create(path.encode(), h5py.h5f.ACC_TRUNC, fcpl=fcpl, fapl=fapl))
            else:
                out = h5py.File(path, "w", libver=libver)
            with out:
                if kind in ("dense", "phase"):
                    group = out.create_group("dense")
                    for i in range(12):
                        group["leaf_%02d" % i] = [i]
                elif kind == "dattr":
                    group = out.create_group("df")
                    for i in range(12):
                        group.attrs["a%02d" % i] = i
                else:
                    out["ext"] = h5py.ExternalLink("elsewhere.h5", "/df")
            data = open(path, "rb").read()
        lay = L.Layout(data)
        if kind == "ext":
            # An external link in the compact storage is a link message.
            at = message_byte(lay, lay.root, 0x06)
        else:
            owner = lay.links2(lay.root)[{"dense": "dense", "dattr": "df", "v3": "df", "phase": "dense"}[kind]]["addr"]
            at = message_byte(lay, owner, message_kind)
        put(name, data, "h5py", note, None, None, [refusal("Unsupported", message % at, call="keys")])

    # a filter on a table's pipeline, declared by the low-level property list
    # as optional — the library creates a dataset under a filter whose
    # encoder it lacks only when the filter is optional; no chunk is written
    for name, ident, named in (("h5_blosc.h5", 32001, "blosc"), ("h5_szip.h5", 4, "szip"), ("h5_lzo.h5", 307, "lzo"),
                               ("h5_nbit.h5", 5, "nbit"), ("h5_scale.h5", 6, "scale-offset"), ("h5_lz4.h5", 32004, "lz4"),
                               ("h5_bitsh.h5", 32008, "bitshuffle"), ("h5_zstd.h5", 32015, "zstd"), ("h5_unreg.h5", 32000, "unnamed")):
        def build(group, dtype, data, ident=ident):
            dcpl = h5py.h5p.create(h5py.h5p.DATASET_CREATE)
            dcpl.set_chunk((2,))
            dcpl.set_filter(ident, h5py.h5z.FLAG_OPTIONAL, (1,))
            if ident == 6:
                # The scale-offset filter is registered and refuses a
                # compound datatype at creation: a plain integer dataset.
                dtype, data = np.dtype("int64"), np.arange(3, dtype="int64")
            space = h5py.h5s.create_simple(data.shape)
            return h5py.Dataset(h5py.h5d.create(group.id, b"table", h5py.h5t.py_create(dtype), space, dcpl=dcpl))
        data = rebuild(name, base, build)
        pipeline = filter_byte(L.Layout(data), table_at(L.Layout(data)))
        put(name, data, "h5py", "a table whose pipeline holds the %s filter; no chunk written" % named, ["/df"], None,
            both("Unsupported", "byte %d: the filter %s (identification %d), which this reader does not read"
                 % (pipeline, named, ident), ["/df"]))
    fill = np.zeros(1, dtype=compound_like(h5py.File(io.BytesIO(base), "r")["/df/table"].dtype))[0]
    fill[fill.dtype.names[0]] = 5
    data = transplant("h5_fill.h5", base, frame, chunks=(2,), fill=fill)
    message_at = message_byte(L.Layout(data), table_at(L.Layout(data)), 0x05)
    put("h5_fill.h5", data, "h5py", "a table with a fill value other than zero", ["/df"], None,
        both("Unsupported", "byte %d: a dataset with a fill value other than zero, which this reader does not read" % message_at, ["/df"]))
    data = transplant("h5_vlenattr.h5", base, frame, chunks=(2,))
    path = os.path.join(FIX, "h5_vlenattr.h5")
    with h5py.File(path, "r+") as out:
        del out["df"].attrs["pandas_type"]
        out["df"].attrs["pandas_type"] = "frame_table"
    put("h5_vlenattr.h5", open(path, "rb").read(), "h5py", "the pandas_type attribute a variable-length string", None, None,
        [refusal("Unsupported", "the attribute \"pandas_type\" is a variable-length string, which this reader does not read", call="keys")])

    # ── table-format attributes made to contradict their dataset ──
    log("files broken in one place:")
    pick = pickle.dumps
    table_place = 'the dataset "/df/table"'
    group_place = 'the group "/df"'
    contradictions = [
        ("bad_kindcnt.h5", "a kind attribute naming two columns for a one-value member",
         {"values_block_0_kind": pick(["i", "j"], 0)}, "ParseError",
         table_place + ': the member "values_block_0" holds 1 values a row where its kind attribute names 2 columns'),
        ("bad_extracol.h5", "a block naming a column the axis attribute does not",
         {"values_block_1_kind": pick(["zz"], 0)}, "ParseError",
         group_place + ': the block "values_block_1" names the column "zz", which the attribute "non_index_axes" does not name, or names once too often'),
        ("bad_noblock.h5", "a column no block names", {"values_cols": pick(["values_block_0"], 0)}, "ParseError",
         group_place + ': the column "s" is named by no block'),
        ("bad_noenc.h5", "no encoding attribute", None, "ParseError", group_place + ' carries no attribute "encoding"'),
        ("bad_enc.h5", "a latin-1 encoding", {"encoding": "latin-1"}, "Unsupported",
         'the encoding "latin-1" named by ' + group_place + ', which this reader does not decode'),
        ("bad_tposed.h5", "a table stored transposed", {"non_index_axes": pick([(0, ["i"])], 0)}, "Unsupported",
         group_place + ": a table stored transposed, its columns on axis 0, which this reader does not read"),
        ("bad_lablst.h5", "a column label that is a list", {"non_index_axes": pick([(1, [["i"]])], 0)}, "Unsupported",
         'the attribute "non_index_axes" of ' + group_place + ' names a column with a label that is neither text nor an integer, which this reader does not carry'),
        ("bad_noaxes.h5", "an axis attribute that is not a list of pairs", {"non_index_axes": pick([["i"]], 0)}, "ParseError",
         'the attribute "non_index_axes" of ' + group_place + ' does not spell an axis and its column labels'),
        ("bad_tabtype.h5", "a table_type this reader does not read", {"table_type": "worm"}, "Unsupported",
         '"/df" is a frame table of table_type "worm", which this reader does not read'),
        ("bad_ptype.h5", "a pandas_type this reader does not read: no key", {"pandas_type": "sparse"}, "Unsupported",
         '"/df" holds an object of pandas_type "sparse", which this reader does not read', []),
        ("bad_nanrep.h5", "a nan_rep attribute that is an integer", {"nan_rep": b"I5\n.", "data_col_nan_rep": False}, "ParseError",
         'the attribute "nan_rep" of ' + group_place + ' is neither text nor None'),
        ("bad_unit.h5", "a datetime unit this reader does not carry", {"values_block_4_dtype": "datetime64[D]"}, "Unsupported",
         'column "t" has the dtype "datetime64[D]", a unit this reader does not carry'),
        ("bad_dtype.h5", "a dtype attribute spelled over a member of another datatype", {"values_block_1_dtype": "int64"}, "ParseError",
         'column "s": the dtype "int64" is spelled over a member of another datatype'),
        ("bad_kind2.h5", "a kind attribute whose entry is None", {"values_block_0_kind": b"(lp0\nNa."}, "ParseError",
         table_place + ': the attribute "values_block_0_kind" is not a list of column names'),
        ("bad_stack.h5", "a kind attribute whose pickle sets an item off an empty stack", {"values_block_0_kind": b"(lp0\nNas."}, "ParseError",
         'byte %d: the attribute "values_block_0_kind" of ' + table_place + ' is a pickle stream that takes a value off an empty stack', None, b"s"),
        ("bad_proto.h5", "an attribute carrying a binary pickle", {"values_cols": b"\x80\x02]q\x00."}, "Unsupported",
         'byte %d: the attribute "values_cols" of ' + group_place + ' is a pickle stream carrying the opcode PROTO, which this reader does not read', None, b"\x80"),
        ("bad_glob.h5", "an attribute carrying a GLOBAL", {"values_cols": b"cfoo\nbar\n."}, "Unsupported",
         'byte %d: the attribute "values_cols" of ' + group_place + ' is a pickle stream carrying the opcode GLOBAL, which this reader does not read', None, b"c"),
        ("bad_red.h5", "an attribute carrying a REDUCE", {"values_cols": b"R."}, "Unsupported",
         'byte %d: the attribute "values_cols" of ' + group_place + ' is a pickle stream carrying the opcode REDUCE, which this reader does not read', None, b"R"),
        ("bad_binuni.h5", "an attribute carrying a BINUNICODE", {"values_cols": b"X\x01\x00\x00\x00a."}, "Unsupported",
         'byte %d: the attribute "values_cols" of ' + group_place + ' is a pickle stream carrying the opcode BINUNICODE, which this reader does not read', None, b"X"),
        ("bad_binput.h5", "an attribute carrying a BINPUT", {"values_cols": b"(lp0\nq\x00."}, "Unsupported",
         'byte %d: the attribute "values_cols" of ' + group_place + ' is a pickle stream carrying the opcode of number 113, which this reader does not read', None, b"q"),
        ("bad_ptrail.h5", "a pickle with bytes after its stop", {"values_cols": b"(lp0\n. junk"}, "ParseError",
         'byte %d: the attribute "values_cols" of ' + group_place + ' is a pickle stream with 5 bytes after its stop', None, b"."),
        ("bad_axeslist.h5", "an axis attribute that is None", {"non_index_axes": b"N."}, "ParseError",
         'the attribute "non_index_axes" of ' + group_place + ' is not a list'),
        ("bad_axes2.h5", "an axis attribute naming two axes", {"non_index_axes": pick([(1, ["i"]), (0, ["x"])], 0)}, "ParseError",
         'the attribute "non_index_axes" of ' + group_place + ' names 2 axes, not one'),
        ("bad_axeslen.h5", "an axis spelled as three values", {"non_index_axes": pick([(1, ["i"], 0)], 0)}, "ParseError",
         'the attribute "non_index_axes" of ' + group_place + ' does not spell an axis and its column labels'),
        ("bad_axesnum.h5", "an axis named by text", {"non_index_axes": pick([("x", ["i"])], 0)}, "ParseError",
         'the attribute "non_index_axes" of ' + group_place + ' does not spell an axis and its column labels'),
        ("bad_axeslab.h5", "column labels spelled as text", {"non_index_axes": pick([(1, "abc")], 0)}, "ParseError",
         'the attribute "non_index_axes" of ' + group_place + ' does not spell an axis and its column labels'),
        ("bad_collist.h5", "a values_cols attribute that is None", {"values_cols": b"N."}, "ParseError",
         group_place + ': the attribute "values_cols" is not a list'),
        ("bad_colname.h5", "a block named by an integer", {"values_cols": pick([1], 0)}, "ParseError",
         group_place + ': the attribute "values_cols" names a block that is not a string'),
        ("bad_colmem.h5", "a block the table does not hold", {"values_cols": pick(["values_block_9"], 0)}, "ParseError",
         'the dataset "/df/table": the block "values_block_9" names no member of the table dataset'),
        ("bad_kindexpr.h5", "a kind attribute that is None", {"values_block_0_kind": b"N."}, "ParseError",
         table_place + ': the attribute "values_block_0_kind" is not a list of column names'),
        ("bad_kindnone.h5", "a kind attribute naming no column", {"values_block_0_kind": pick([], 0)}, "ParseError",
         table_place + ': the attribute "values_block_0_kind" names no column'),
        ("bad_meta.h5", "a metadata kind this reader does not carry", {"values_block_1_meta": "complex"}, "Unsupported",
         'column "s" is stored with the metadata kind "complex", which this reader does not carry'),
        ("bad_spellcat.h5", "a dtype attribute spelling a category over a text member", {"values_block_1_dtype": "category"}, "Unsupported",
         'column "s" is a categorical column, whose codes and categories this reader does not carry'),
        ("bad_info.h5", "an info attribute that is None", {"info": b"N."}, "ParseError",
         'the attribute "info" of ' + group_place + ' is not a dict'),
        ("bad_infoval.h5", "an info entry that is not a dict", {"info": pick({"values_block_3": 5}, 0)}, "ParseError",
         'the attribute "info" of ' + group_place + ' gives "values_block_3" something that is not a dict'),
        ("bad_infocol.h5", "an info entry giving a column a time zone", {"info": pick({"d": {"tz": "Asia/Tokyo", "index": [0]}}, 0)}, "Unsupported",
         'column "d" of ' + group_place + ' is a datetime with a time zone, which this reader does not carry'),
    ]
    # (name, note, the attributes replaced, the variant, the refusal, [the keys], [the opcode the byte of names])
    for entry in contradictions:
        name, note, override, variant, message = entry[:5]
        keys = entry[5] if len(entry) > 5 and entry[5] is not None else ["/df"]
        opcode = entry[6] if len(entry) > 6 else None
        data = transplant(name, plain, frame, chunks=(2,), override=override,
                          drop=("encoding",) if name == "bad_noenc.h5" else ())
        text = message
        if "%d" in text:
            # The opcode's byte: the attribute's data, on the group or on
            # the table, and the opcode's place in the stream — or, for
            # bytes left after the stop, the first of them.
            attribute = list(override)[0]
            lay = L.Layout(data)
            at = None
            for owner in ("/df", "/df/table"):
                found = lay.attributes(lay.path(owner)).get(attribute)
                if found:
                    at = found["data"]
            if opcode is None:
                spot = at
            else:
                spot = at + override[attribute].index(opcode) + (1 if name == "bad_ptrail.h5" else 0)
            text = text % spot
        put(name, data, "synthetic", note, keys, None, both(variant, text, ["/df"]), {"reference_opens": False})

    # structural: a byte patched in a valid file
    patched("bad_sig.h5", plain, lambda l, f: l.b.__setitem__(0, 0x88),
            lambda l, f: "byte 0: the file signature is not an HDF5 file's", "Unsupported", note="the first signature byte cleared")
    patched("bad_sbver.h5", plain, lambda l, f: l.set(8, 1, 9),
            lambda l, f: "byte 8: superblock version 9, which this reader does not read", "Unsupported", note="superblock version 9")
    patched("bad_offsz.h5", plain, lambda l, f: l.set(l.off_at, 1, 16),
            lambda l, f: "byte %d: addresses of 16 bytes, which this reader does not read" % l.off_at, "Unsupported",
            note="an address width of 16 bytes")
    patched("bad_lensz.h5", plain, lambda l, f: l.set(l.len_at, 1, 3),
            lambda l, f: "byte %d: lengths of 3 bytes, which this reader does not read" % l.len_at, "Unsupported",
            note="a length width of 3 bytes")
    patched("bad_eof.h5", plain, lambda l, f: l.set(l.eof_at, l.off, l.eof + 8),
            lambda l, f: "byte %d: the file ends at byte %d before the end-of-file address %d it names" % (l.eof_at, len(l.b), l.eof + 8),
            note="an end-of-file address past the file")
    patched("bad_root.h5", plain, lambda l, f: l.set(l.root_at, l.off, 0x7FFFFFFFFFFF),
            lambda l, f: "byte %d: the root group's address %d leaves the file, which ends at byte %d" % (l.root_at, 0x7FFFFFFFFFFF, len(l.b)),
            note="the root group's address past the file")
    patched("bad_undef.h5", plain, lambda l, f: l.set(l.root_at, l.off, 2 ** 64 - 1),
            lambda l, f: "byte %d: the root group's symbol table entry names the undefined address" % l.root_at,
            note="the root group's address undefined")
    def ohdr(lay, facts):
        facts["at"] = lay.path("/df")
        lay.set(facts["at"], 1, 7)

    patched("bad_ohdr.h5", plain, ohdr,
            lambda l, f: "byte %d: object header version 7, which this reader does not read" % f["at"], "Unsupported",
            note="an object header of version 7")

    def snod(lay, facts):
        facts["at"] = lay.links(lay.root)["df"]["node"]
        lay.b[facts["at"]] = ord("X")

    patched("bad_snod.h5", plain, snod,
            lambda l, f: "byte %d: the symbol table node does not start with the signature SNOD" % f["at"],
            note="a symbol table node's signature broken")
    patched("bad_ttype.h5", plain, lambda l, f: l.set(root_tree(l) + 4, 1, 5),
            lambda l, f: "byte %d: a version 1 B-tree of type 5 where a group's is type 0" % (root_tree(l) + 4),
            note="a group's B-tree of another type")
    patched("bad_gloop.h5", plain, lambda l, f: l.set(root_tree(l) + 8 + 2 * l.off + l.len, l.off, root_tree(l) - l.base),
            lambda l, f: "byte %d: a version 1 B-tree node that is its own descendant" % root_tree(l),
            note="a group's B-tree node its own child")

    def loop_chunk(lay, facts):
        node = lay.layout(table_at(lay))["index"]
        facts["node"] = node
        lay.set(node + 8 + 2 * lay.off + 24, lay.off, node - lay.base)

    patched("bad_cloop.h5", plain, loop_chunk,
            lambda l, f: "byte %d: a version 1 B-tree node that is its own descendant" % f["node"], keys=["/df"],
            note="a chunk index node its own child")

    def swell(lay, facts):
        chunk = first_chunk(lay)
        facts.update(chunk)
        lay.set(chunk["key"], 4, len(lay.b) * 4)

    patched("bad_cksize.h5", plain, swell,
            lambda l, f: "byte %d: a chunk of %d bytes at byte %d that leaves the file" % (f["key"], len(l.b) * 4, f["addr"]),
            keys=["/df"], note="a chunk size past the file")

    def overlap(lay, facts):
        member = lay.compound(table_at(lay))["members"][1]
        facts["at"], facts["name"] = member["off_at"], member["name"]
        lay.set(member["off_at"], member["off_width"], 0)

    patched("bad_overlap.h5", plain, overlap,
            lambda l, f: 'byte %d: the compound member "%s" overlaps the member "index"' % (f["at"], f["name"]), keys=["/df"],
            note="two compound members at one offset")

    def beyond(lay, facts):
        member = lay.compound(table_at(lay))["members"][1]
        width = lay.u(member["type"] + 4, 4)
        size = lay.compound(table_at(lay))["size"]
        # The member's offset is moved to the compound's last byte, so the
        # member ends past it.
        lay.set(member["off_at"], member["off_width"], size - 1)
        facts.update(at=member["off_at"], name=member["name"], end=size - 1 + width, size=size)

    patched("bad_mend.h5", plain, beyond,
            lambda l, f: 'byte %d: the compound member "%s" ends at byte %d of a compound of %d bytes' % (f["at"], f["name"], f["end"], f["size"]),
            keys=["/df"], note="a compound member ending past its compound")

    def count(lay, facts):
        comp = lay.compound(table_at(lay))
        facts.update(at=comp["at"], room=lay.message(table_at(lay), 0x03)["size"] - 8)
        lay.set(comp["count_at"], 2, 0xFFFF)

    patched("bad_count.h5", plain, count,
            lambda l, f: "byte %d: a compound datatype of 65535 members, more than its %d bytes can spell" % (f["at"], f["room"]), keys=["/df"],
            note="a compound datatype claiming 65535 members")
    patched("bad_trunc.h5", plain, lambda l, f: l.b.__delitem__(slice(len(l.b) - 300, None)),
            lambda l, f: "byte %d: the file ends at byte %d before the end-of-file address %d it names" % (l.eof_at, len(l.b), l.eof),
            note="cut 300 bytes short")
    allbytes = open(os.path.join(FIX, "h5_all.h5"), "rb").read()

    def flip_checksum(lay, facts):
        chunk = first_chunk(lay)
        facts["addr"] = chunk["addr"]
        lay.b[chunk["addr"] + chunk["size"] - 1] ^= 0xFF
        facts["stored"] = lay.u(chunk["addr"] + chunk["size"] - 4, 4)
        facts["given"] = fletcher32(lay.b[chunk["addr"]:chunk["addr"] + chunk["size"] - 4])

    patched("bad_cksum.h5", allbytes, flip_checksum,
            lambda l, f: "byte %d: a chunk whose fletcher32 checksum is %08x where its bytes give %08x" % (f["addr"], f["stored"], f["given"]),
            keys=["/df"], note="a chunk's fletcher32 checksum flipped")
    deflated = open(os.path.join(FIX, "h5_deflate.h5"), "rb").read()

    def zhead(lay, facts):
        facts["addr"] = first_chunk(lay)["addr"]
        lay.b[facts["addr"]] = 0x79

    patched("bad_zhead.h5", deflated, zhead, lambda l, f: "byte %d: a zlib stream that is not a zlib stream" % f["addr"], keys=["/df"],
            note="a chunk's zlib header broken")

    def zadler(lay, facts):
        chunk = first_chunk(lay)
        facts["addr"] = chunk["addr"]
        lay.b[chunk["addr"] + chunk["size"] - 1] ^= 0xFF

    patched("bad_zadler.h5", deflated, zadler, lambda l, f: "byte %d: a zlib stream that fails its Adler-32 checksum" % f["addr"], keys=["/df"],
            note="a chunk's Adler-32 trailer flipped")

    def zcut(lay, facts):
        chunk = first_chunk(lay)
        facts["addr"] = chunk["addr"]
        lay.set(chunk["key"], 4, chunk["size"] - 4)

    patched("bad_zcut.h5", deflated, zcut, lambda l, f: "byte %d: a zlib stream that ends before its trailer" % f["addr"], keys=["/df"],
            note="a chunk's zlib stream cut four bytes short")
    patched("bad_heap.h5", plain, lambda l, f: l.set(l.symbol_table(l.root)[1] + 8 + 2 * l.len, l.off, 0x7FFFFFFFFFFF),
            lambda l, f: "byte %d: the address %d leaves the file, which ends at byte %d" % (l.symbol_table(l.root)[1] + 8 + 2 * l.len, 0x7FFFFFFFFFFF, len(l.b)),
            note="a local heap's data segment past the file")
    patched("bad_lrank.h5", plain, lambda l, f: l.set(l.message(table_at(l), 0x08)["data"] + 2, 1, 40),
            lambda l, f: "byte %d: a layout of rank 40 that its message cannot hold" % (l.message(table_at(l), 0x08)["data"] + 2),
            keys=["/df"], note="a version 3 layout claiming forty dimensions")

    def rows(lay, facts):
        # The dataspace's first dimension: eight bytes after its header.
        facts["rows"] = 2 ** 31
        lay.set(lay.message(table_at(lay), 0x01)["data"] + 8, 8, facts["rows"])

    patched("bad_rows.h5", plain, rows,
            lambda l, f: 'the dataset "/df/table": %d rows, past a frame\'s own height' % f["rows"],
            keys=["/df"], note="a table claiming more rows than a frame holds")

    def arrver(lay, facts):
        # The first array member's type message: its version and class byte.
        at = lay.message(table_at(lay), 0x03)["data"]
        facts["at"] = lay.b.index(b"\x4a\x00\x00\x00", at)
        lay.b[facts["at"]] = 0x5A

    patched("bad_arrver.h5", open(os.path.join(FIX, "h5_v4.h5"), "rb").read(), arrver,
            lambda l, f: "byte %d: array datatype version 5" % f["at"], keys=["/df"], note="an array datatype of version 5")

    # the variable-length member's place in the data, and the collection it names
    vlen = open(os.path.join(FIX, "h5_vlen.h5"), "rb").read()
    text_member = next(m for m in L.Layout(vlen).compound(table_at(L.Layout(vlen)))["members"]
                       if m["name"] == "values_block_1")

    def vlen_place(lay):
        """The first row's variable-length value in the first chunk: the
        bytes of its length, of its collection's address and of its index,
        and the collection's address."""
        at = first_chunk(lay)["addr"] + text_member["offset"]
        return at, at + 4, at + 4 + lay.off, lay.u(at + 4, lay.off)

    def vlen_edit(where, width, value):
        def edit(lay, facts):
            length, address, index, collection = vlen_place(lay)
            # The length the bytes spell is the size of the heap object they
            # name: a string's bytes, its closing NUL excluded.
            facts.update(length=length, held=lay.u(length, 4), address=address, index=index, collection=collection)
            spot = {"length": length, "address": address, "index": index}[where]
            facts["spot"] = spot
            lay.set(spot, width, value)
        return edit

    patched("bad_vlenlen.h5", vlen, vlen_edit("length", 4, 2),
            lambda l, f: 'row 1, column "s": a variable-length value of 2 bytes whose object in the global heap holds %d' % f["held"],
            keys=["/df"], note="a variable-length value's length past its heap object")
    patched("bad_vlenaddr.h5", vlen, vlen_edit("address", 8, 0x7FFFFFFFFFFF),
            lambda l, f: 'row 1, column "s": a global heap identifier whose collection\'s address %d leaves the file' % 0x7FFFFFFFFFFF,
            keys=["/df"], note="a variable-length value's collection past the file")

    def undefined(lay, facts):
        facts["at"], facts["address"], _, _ = vlen_place(lay)
        facts["held"] = lay.u(facts["at"], 4)
        for i in range(lay.off):
            lay.b[facts["address"] + i] = 0xFF

    patched("bad_vlenundef.h5", vlen, undefined,
            lambda l, f: 'row 1, column "s": a variable-length value of %d bytes whose collection is the undefined address' % f["held"],
            keys=["/df"], note="a variable-length value of a byte naming the undefined collection")
    patched("bad_vlenidx.h5", vlen, vlen_edit("index", 4, 99),
            lambda l, f: 'row 1, column "s": a global heap identifier whose index 99 its collection does not hold',
            keys=["/df"], note="a variable-length value's index absent from its collection")

    def gcol(lay, facts, offset, width, value):
        facts["collection"] = vlen_place(lay)[3]
        lay.set(facts["collection"] + offset, width, value)

    patched("bad_gcolsig.h5", vlen, lambda l, f: l.b.__setitem__(vlen_place(l)[3], ord("X")),
            lambda l, f: "byte %d: the global heap collection does not start with the signature GCOL" % vlen_place(l)[3],
            keys=["/df"], note="a global heap collection's signature broken")
    patched("bad_gcolver.h5", vlen, lambda l, f: gcol(l, f, 4, 1, 2),
            lambda l, f: "byte %d: global heap collection version 2" % (f["collection"] + 4),
            keys=["/df"], note="a global heap collection of version 2")
    patched("bad_gcolsz.h5", vlen, lambda l, f: gcol(l, f, 8, l.len, len(l.b) * 4),
            lambda l, f: "byte %d: a global heap collection of %d bytes that leaves the file" % (f["collection"] + 8, len(l.b) * 4),
            keys=["/df"], note="a global heap collection's size past the file")
    patched("bad_gcolobj.h5", vlen, lambda l, f: gcol(l, f, 24, l.len, 4096),
            lambda l, f: "byte %d: a global heap object of 4096 bytes that leaves its collection" % (f["collection"] + 16),
            keys=["/df"], note="a global heap object's size past its collection")

    # datasets under a frame's attributes that are no table
    shapes = [
        ("bad_rank.h5", "a table dataset of rank 2",
         lambda g, dt, d: g.create_dataset("table", data=d.reshape(3, 1), dtype=dt, chunks=(2, 1)),
         'the dataset "/df/table": a table dataset of rank 2'),
        ("bad_nocomp.h5", "a table dataset whose datatype is not a compound",
         lambda g, dt, d: g.create_dataset("table", data=np.arange(3, dtype="int64"), chunks=(2,)),
         'the dataset "/df/table": a table dataset whose datatype is not a compound'),
        ("bad_notable.h5", "a frame group without its table dataset",
         lambda g, dt, d: g.create_dataset("data", data=d, dtype=dt, chunks=(2,)),
         'the group "/df" holds no "table" dataset'),
        ("bad_tabgrp.h5", "a frame group whose table is a group",
         lambda g, dt, d: g.create_group("table"), None),
    ]
    for name, note, build, message in shapes:
        data = rebuild(name, plain, build)
        text = message
        if text is None:
            text = 'byte %d: the "table" of the group "/df" is not a dataset' % L.Layout(data).links(L.Layout(data).path("/df"))["table"]["addr"]
        put(name, data, "synthetic", note, ["/df"], None, both("ParseError", text, ["/df"]), {"reference_opens": False})

    with open(os.path.join(FIX, "index.json"), "w", encoding="utf-8", newline="\n") as f:
        f.write("[\n" + ",\n".join(json.dumps(entry, ensure_ascii=False) for entry in INDEX) + "\n]\n")
    cells = 0
    for entry in INDEX:
        with open(os.path.join(FIX, entry["file"] + ".json"), encoding="utf-8") as f:
            side = json.load(f)
        cells += sum(len(c["cells"]) for t in side["tables"] for c in t["columns"])
    total = sum(os.path.getsize(os.path.join(FIX, n)) for n in os.listdir(FIX))
    longest = max(len(os.path.join("fixtures", "reference", n)) for n in os.listdir(FIX))
    if longest >= 200:
        raise SystemExit("a path under fixtures/reference is %d characters" % longest)
    if total >= 1500 * 1000:
        raise SystemExit("the corpus is %d bytes, past 1.5 MB" % total)
    log("the corpus: %d files, %d cells, %d refusals, %d bytes with the sidecars; the longest path under fixtures/reference is %d characters"
        % (len(INDEX), cells, sum(e["refusals"] for e in INDEX), total, longest))
    return 0


# ── verify ───────────────────────────────────────────────────────────

def verify():
    """Re-read every file the reference reader opened at make time and
    compare every cell with the sidecar; a cell that differs, or a reader
    that now refuses a file it opened, fails the step."""
    with open(os.path.join(FIX, "index.json"), encoding="utf-8") as f:
        index = json.load(f)
    stats = {"files": 0, "opens": 0, "closed": 0, "cells": 0, "agreed": 0, "mismatch": 0, "generator": 0}
    problems = []
    for entry in index:
        name = entry["file"]
        path = os.path.join(FIX, name)
        with open(path + ".json", encoding="utf-8") as f:
            side = json.load(f)
        stats["files"] += 1
        wanted = [t for t in side["tables"] if t["source"] == "reference"]
        stats["generator"] += len(side["tables"]) - len(wanted)
        if not wanted:
            continue
        tables, error = reference_tables(path, [t["key"] for t in wanted])
        if tables is None:
            problems.append("%s: the reference reader opened it at make time and refuses it now: %s" % (name, error))
            stats["mismatch"] += 1
            continue
        stats["opens"] += 1
        for mine_table, theirs_table in zip(wanted, tables):
            for mine, theirs in zip(mine_table["columns"], theirs_table["columns"]):
                for row, (a, b) in enumerate(zip(mine["cells"], theirs["cells"])):
                    stats["cells"] += 1
                    if a == b:
                        stats["agreed"] += 1
                    else:
                        problems.append("%s %s column %s row %d: sidecar %s, reader %s" % (name, mine_table["key"], mine["name"], row, a, b))
                        stats["mismatch"] += 1
    for text in problems[:40]:
        log("MISMATCH " + text)
    for name in sorted(os.listdir(FIX)):
        if not name.endswith(".h5.json"):
            continue
        with open(os.path.join(FIX, name), encoding="utf-8") as f:
            side = json.load(f)
        if side["origin"] == "h5py" and side["tables"]:
            log("  %-16s the reference reader opens it: %s %s" % (side["file"], side.get("reference_opens"), (side.get("reference_error") or "")[:140]))
    log("reference files: %(files)d; files the reference reader opens: %(opens)d; tables whose cells are the generator's own: %(generator)d" % stats)
    log("cells the reference reader returned, compared with the sidecars: %(cells)d; agreed: %(agreed)d; mismatches: %(mismatch)d" % stats)
    with open(os.path.join(LOG, "verify_summary.json"), "w", encoding="utf-8") as f:
        json.dump(stats, f, indent=1)
    return 1 if stats["mismatch"] else 0


if __name__ == "__main__":
    steps = [a for a in sys.argv[1:] if not a.startswith("--")]
    sys.exit(make() if not steps or steps[0] == "make" else verify())
