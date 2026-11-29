"""The pieces the fixture generator shares: reading and writing a table's
commit files, re-spelling a table's random identifiers and clock stamps so a
corpus generated again is the same bytes, building deletion vectors with the
second reference (pyroaring) in the layout the protocol defines, and asking
the first reference (deltalake) what it reads.
"""
import datetime
import decimal
import hashlib
import json
import os
import re
import shutil
import struct
import uuid
import zlib
from urllib.parse import unquote

import pyarrow as pa
from pyroaring import BitMap

MAGIC = 1681511377
Z85 = "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ.-:+=^!/*?&<>()[]{}@%$#"
assert len(Z85) == 85 and len(set(Z85)) == 85
UUID_PATTERN = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}")
BASE_TIME = 1700000000000  # the fixed clock's origin, in milliseconds


def log_name(version):
    return "%020d.json" % version


def log_path(table, version):
    return os.path.join(table, "_delta_log", log_name(version))


def commits_of(table):
    """The table's commit files, each as the list of actions its lines spell,
    in version order."""
    log = os.path.join(table, "_delta_log")
    out = []
    for name in sorted(os.listdir(log)):
        if re.fullmatch(r"\d{20}\.json", name):
            with open(os.path.join(log, name), "rb") as fh:
                text = fh.read().decode("utf-8")
            out.append([json.loads(line) for line in text.split("\n") if line.strip()])
    return out


def write_commits(table, commits):
    """Write the commits back, each action one line, the way the reference
    writer spells them."""
    for version, actions in enumerate(commits):
        with open(log_path(table, version), "w", encoding="utf-8", newline="\n") as fh:
            for action in actions:
                fh.write(json.dumps(action, separators=(",", ":"), ensure_ascii=False) + "\n")


def stable_uuid(name, purpose):
    return str(uuid.uuid5(uuid.NAMESPACE_URL, "mf-delta/" + name + "/" + purpose))


def blanked(value):
    """A JSON value as text that stays the same when the identifiers in it
    change: every identifier is blanked, every object is spelled as its
    pairs sorted by the blanked name and then by the value — so an order
    the writer chose by its random names leaves no trace — and a string
    that holds JSON is read as what it holds."""
    if isinstance(value, dict):
        pairs = sorted((blanked(member), blanked(item)) for member, item in value.items())
        return "{" + ",".join("%s:%s" % pair for pair in pairs) + "}"
    if isinstance(value, list):
        return "[" + ",".join(blanked(item) for item in value) + "]"
    if isinstance(value, str):
        text = UUID_PATTERN.sub("-", value)
        if text[:1] in ("{", "["):
            try:
                return blanked(json.loads(text))
            except ValueError:
                pass
        return json.dumps(text, ensure_ascii=False)
    return json.dumps(value)


def canonical(value):
    """A JSON value with every object's members sorted by name, and every
    string that holds JSON re-spelled the same way: the reference writer
    spells members in a hash order that changes from one run to the next."""
    if isinstance(value, dict):
        return {key: canonical(value[key]) for key in sorted(value)}
    if isinstance(value, list):
        return [canonical(item) for item in value]
    if isinstance(value, str) and value[:1] in ("{", "["):
        try:
            return json.dumps(canonical(json.loads(value)), separators=(",", ":"), ensure_ascii=False)
        except ValueError:
            return value
    return value


HASHED_FOLDER = re.compile(r"^[0-9a-f]{2}/")
FILE_ACTIONS = ("add", "remove", "cdc")


def normalise(table, name):
    """Re-spell what the reference writer chose at random, so the table is
    the same bytes every time it is generated. The writer spells object
    members in a hash order that changes from run to run: they are sorted
    by name, inside the strings that hold JSON too, and so are the feature
    lists of the protocol. Its clock stamps jitter: each takes a fixed
    place, by the commit's version and the member's name. Its identifiers
    are random. A data file's becomes a deterministic function of what the
    log says about the file with the random parts blanked — its partition
    values, its size, its statistics — of its bytes when that tells two
    files of one commit apart, and of the folder it lies in. Every other
    identifier takes a deterministic one by its order of first appearance
    in the re-spelled text. Under the name mapping the writer drops a data
    file into a two-hex-digit folder derived from its random name: the
    folder becomes the first two digits of the identifier the file takes.
    Files are moved and renamed accordingly."""
    log = os.path.join(table, "_delta_log")
    files = sorted(f for f in os.listdir(log) if re.fullmatch(r"\d{20}\.json", f))
    commits = []
    for f in files:
        with open(os.path.join(log, f), "rb") as fh:
            commits.append([json.loads(line) for line in fh.read().decode("utf-8").split("\n") if line.strip()])
    commits = [[canonical(action) for action in actions] for actions in commits]
    ids = {}  # an identifier the writer chose -> the one it takes
    taken = set()

    def take(old, new):
        if old not in ids:
            if new in taken:
                raise SystemExit("%s: two files the log tells apart by nothing" % name)
            ids[old] = new
            taken.add(new)
        return ids[old]

    # what tells a file's action apart once its random parts are blanked.
    # The statistics are left out: for a struct column under the name
    # mapping the writer records different ones from one write to the next.
    def telling(action, kind):
        body = json.loads(json.dumps(action[kind]))
        for key in ("modificationTime", "deletionTimestamp", "stats"):
            body.pop(key, None)
        if "path" in body:
            body["path"] = HASHED_FOLDER.sub("./", unquote(body["path"]))
        return blanked(body)

    # the order of a commit's lines is the writer's to choose and changes
    # from run to run: they are put in the order the writer usually spells
    # — the provenance, the protocol, the metadata, then the files — with
    # the file actions told apart by what the log says of them
    rank = {"commitInfo": 0, "protocol": 1, "metaData": 2, "txn": 3, "setTransaction": 3,
            "domainMetadata": 4, "cdc": 5, "remove": 6, "add": 7}

    def order(action):
        kind = next(iter(action))
        if kind in FILE_ACTIONS and "path" in action[kind]:
            return (rank[kind], telling(action, kind))
        return (rank.get(kind, 5), kind)

    for actions in commits:
        actions.sort(key=order)

    mentions = [(action, kind) for actions in commits for action in actions
                for kind in FILE_ACTIONS if kind in action and "path" in action[kind]]
    alike = {}
    for action, kind in mentions:
        alike[telling(action, kind)] = alike.get(telling(action, kind), 0) + 1
    for action, kind in mentions:
        path = action[kind]["path"]
        decoded = unquote(path)
        local = os.path.join(table, decoded)
        key = telling(action, kind)
        if alike[key] > 1:
            if not os.path.isfile(local):
                continue  # not on disk: its identifier is taken by first appearance
            with open(local, "rb") as fh:
                key += "-" + hashlib.sha256(fh.read()).hexdigest()
        masked = HASHED_FOLDER.sub("./", decoded)
        folder = masked.rsplit("/", 1)[0] if "/" in masked else ""
        chosen = stable_uuid(name, "file-%s-%s" % (folder, hashlib.sha256(key.encode()).hexdigest()))
        for old in UUID_PATTERN.findall(path):
            take(old, chosen)

    def rest(text):
        return UUID_PATTERN.sub(lambda m: take(m.group(0), stable_uuid(name, "id-%d" % len(ids))), text)

    moves = []  # (where a file lies, where it is to lie)

    def dump(action):
        return json.dumps(action, separators=(",", ":"), ensure_ascii=False, sort_keys=True)

    # the clock, the metrics and the feature lists, by version and member
    for version, actions in enumerate(commits):
        adds = 0
        for action in actions:
            if "commitInfo" in action:
                info = action["commitInfo"]
                if "timestamp" in info:
                    info["timestamp"] = BASE_TIME + 10000 * version
                for key in ("execution_time_ms", "scan_time_ms", "rewrite_time_ms"):
                    if key in info.get("operationMetrics", {}):
                        info["operationMetrics"][key] = 7
            if "protocol" in action:
                for key in ("readerFeatures", "writerFeatures"):
                    if isinstance(action["protocol"].get(key), list):
                        action["protocol"][key] = sorted(action["protocol"][key])
            if "metaData" in action and "createdTime" in action["metaData"]:
                action["metaData"]["createdTime"] = BASE_TIME
            if "add" in action:
                action["add"]["modificationTime"] = BASE_TIME + 10000 * version + 1000 + 1000 * adds
                adds += 1
            if "remove" in action and "deletionTimestamp" in action["remove"]:
                action["remove"]["deletionTimestamp"] = BASE_TIME + 10000 * version + 500
            for kind in ("txn", "setTransaction"):
                if "lastUpdated" in action.get(kind, {}):
                    action[kind]["lastUpdated"] = BASE_TIME + 10000 * version

    # each line is re-spelled once: its identifiers, then the folder a data
    # file lies in, by the identifier the file took; and its members are
    # sorted again, since under the name mapping the order they were sorted
    # in — by the writer's physical names — was itself random
    for version, actions in enumerate(commits):
        with open(log_path(table, version), "w", encoding="utf-8", newline="\n") as fh:
            for action in actions:
                originals = {kind: action[kind]["path"] for kind in FILE_ACTIONS
                             if kind in action and "path" in action[kind]}
                action = json.loads(rest(dump(action)))
                for kind, original in originals.items():
                    new = action[kind]["path"]
                    if HASHED_FOLDER.match(original):
                        first = UUID_PATTERN.search(original)
                        if first is not None and first.group(0) in ids:
                            new = ids[first.group(0)][:2] + new[2:]
                    action[kind]["path"] = new
                    if unquote(new) != unquote(original):
                        moves.append((os.path.join(table, unquote(original)), os.path.join(table, unquote(new))))
                fh.write(dump(canonical(action)) + "\n")
    # a file an add and a later remove both name is moved once
    for old, new in sorted(set(moves)):
        os.makedirs(os.path.dirname(new), exist_ok=True)
        os.rename(old, new)


# ---- deletion vectors -----------------------------------------------------------------


def z85encode(data):
    assert len(data) % 4 == 0
    out = []
    for i in range(0, len(data), 4):
        value = int.from_bytes(data[i:i + 4], "big")
        chunk = [""] * 5
        for k in range(4, -1, -1):
            chunk[k] = Z85[value % 85]
            value //= 85
        out.append("".join(chunk))
    return "".join(out)


def z85decode(text):
    """The bytes a Z85 text spells: every five characters one 32-bit number."""
    assert len(text) % 5 == 0
    out = bytearray()
    for i in range(0, len(text), 5):
        value = 0
        for c in text[i:i + 5]:
            value = value * 85 + Z85.index(c)
        assert value < 2 ** 32, text[i:i + 5]
        out += value.to_bytes(4, "big")
    return bytes(out)


def treemap(positions):
    """The portable 64-bit layout over pyroaring's 32-bit serializations."""
    buckets = {}
    for p in positions:
        buckets.setdefault(p // 2 ** 32, []).append(p % 2 ** 32)
    out = struct.pack("<Q", len(buckets))
    for key in sorted(buckets):
        out += struct.pack("<I", key) + BitMap(buckets[key]).serialize()
    return out


def vector_bytes(positions):
    """A deletion vector's data: the magic number, then the 64-bit bitmap."""
    return struct.pack("<I", MAGIC) + treemap(positions)


def vector_record(payload, version=1):
    """A vector's record in a file: the version, the data's size big-endian,
    the data, and its CRC-32 big-endian."""
    return struct.pack(">B", version) + struct.pack(">I", len(payload)) + payload + struct.pack(">I", zlib.crc32(payload))


def describe32(bitmap32):
    """(cookie, count, kinds) of a serialized 32-bit bitmap, by the layout: array,
    bitset or run for each of its containers."""
    cookie = struct.unpack("<I", bitmap32[:4])[0]
    if cookie == 12346:
        count = struct.unpack("<I", bitmap32[4:8])[0]
        marks = None
        desc_at = 8
    else:
        assert cookie & 0xFFFF == 12347, cookie
        count = (cookie >> 16) + 1
        marks = bitmap32[4:4 + (count + 7) // 8]
        desc_at = 4 + (count + 7) // 8
    run_flags = [bool(marks[i // 8] >> (i % 8) & 1) for i in range(count)] if marks is not None else [False] * count
    at = desc_at + 4 * count + (4 * count if (marks is None or count >= 4) else 0)
    kinds = []
    for i in range(count):
        card = struct.unpack("<H", bitmap32[desc_at + 4 * i + 2:desc_at + 4 * i + 4])[0] + 1
        if run_flags[i]:
            n = struct.unpack("<H", bitmap32[at:at + 2])[0]
            at += 2 + 4 * n
            kinds.append("run")
        elif card <= 4096:
            at += 2 * card
            kinds.append("array")
        else:
            at += 8192
            kinds.append("bitset")
    assert at == len(bitmap32), (at, len(bitmap32))
    return cookie, count, kinds


# ---- what the reference answers ------------------------------------------------------


def typed(value):
    """A cell as JSON, with a tag for what JSON has no literal for."""
    if isinstance(value, dict):
        return {k: typed(v) for k, v in value.items()}
    if isinstance(value, (list, tuple)):
        return [typed(v) for v in value]
    if isinstance(value, bool) or value is None or isinstance(value, (int, str)):
        return value
    if isinstance(value, float):
        if value != value or value in (float("inf"), float("-inf")):
            return {"$float": repr(value)}
        return value
    if isinstance(value, datetime.datetime):
        zone = value.tzinfo
        text = value.isoformat()
        return {"$timestamp": text if zone is not None else text}
    if isinstance(value, datetime.date):
        return {"$date": value.isoformat()}
    if isinstance(value, decimal.Decimal):
        return {"$decimal": str(value)}
    if isinstance(value, (bytes, bytearray)):
        return {"$bytes": bytes(value).hex()}
    raise TypeError(type(value))


def canonical_rows(rows):
    return sorted(json.dumps(typed(r), sort_keys=True, ensure_ascii=False) for r in rows)


def own_reading(commits):
    """This script's own replay of the log, written from the protocol: the
    files present, in the order the log added them, a file added again while
    present keeping its place, and each with its partition values as the log
    spells them, in the table's partition-column order — a partition value
    being keyed by its column's physical name under the name mapping."""
    from urllib.parse import unquote

    slots = []
    places = {}
    partition = []
    keyed = {}
    for actions in commits:
        for a in actions:
            if "metaData" in a:
                meta = a["metaData"]
                partition = meta["partitionColumns"]
                keyed = {}
                config = meta.get("configuration") or {}
                if config.get("delta.columnMapping.mode") == "name":
                    for f in json.loads(meta["schemaString"])["fields"]:
                        metadata = f.get("metadata") or {}
                        keyed[f["name"]] = metadata.get("delta.columnMapping.physicalName", f["name"])
        for a in actions:
            if "remove" in a and a["remove"]["path"] in places:
                slots[places.pop(a["remove"]["path"])] = None
        for a in actions:
            if "add" not in a:
                continue
            add = a["add"]
            spelled = add["path"]
            if spelled in places:
                slots[places[spelled]] = add
            else:
                places[spelled] = len(slots)
                slots.append(add)
    out = []
    for add in slots:
        if add is None:
            continue
        values = {k: ("__HIVE_DEFAULT_PARTITION__" if v is None else v)
                  for k, v in add["partitionValues"].items()}
        ordered = [[c, values[keyed.get(c, c)]] for c in partition if keyed.get(c, c) in values]
        named = {keyed.get(c, c) for c in partition}
        ordered += [[k, v] for k, v in values.items() if k not in named]
        out.append({
            "path": unquote(add["path"]),
            "size": add["size"],
            "modification_time": add["modificationTime"],
            "partition_values": ordered,
            "deletion_vector": add.get("deletionVector"),
        })
    return out


def dtype_of(delta_type):
    """The library dtype a Delta type reads as, spelled the way the library
    spells it — this script's own reading of the task's mapping."""
    if isinstance(delta_type, str):
        name = delta_type
        if name.startswith("decimal"):
            return "Decimal"
        return {
            "boolean": "Bool", "byte": "Int", "short": "Int", "integer": "Int", "long": "Int",
            "float": "Float", "double": "Float", "string": "String", "date": "Date",
            "timestamp": "Timestamp",
        }[name]
    kind = delta_type["type"]
    if kind == "array":
        return "List(%s)" % dtype_of(delta_type["elementType"])
    assert kind == "struct", kind
    return "Struct(%s)" % ", ".join("%s: %s" % (f["name"], dtype_of(f["type"])) for f in delta_type["fields"])


def fields_of(schema_json):
    schema = json.loads(schema_json)
    return [{"name": f["name"], "dtype": dtype_of(f["type"]), "nullable": f["nullable"]} for f in schema["fields"]]


def reference(table):
    """What the reference reader answers for a table, or why it refuses it."""
    from deltalake import DeltaTable

    try:
        dt = DeltaTable(table)
        protocol = dt.protocol()
        metadata = dt.metadata()
        adds = pa.table(dt.get_add_actions(flatten=True)).to_pylist()
        try:
            rows = dt.to_pyarrow_table(engine="datafusion").to_pylist()
        except BaseException as e:  # noqa - the reference panics on some input
            rows = "panic: %s" % str(e)[:200]
        return {
            "opens": True,
            "error": None,
            "version": dt.version(),
            "min_reader_version": protocol.min_reader_version,
            "min_writer_version": protocol.min_writer_version,
            "reader_features": protocol.reader_features,
            "writer_features": protocol.writer_features,
            # the schema as JSON, not as the text the reference prints: it
            # spells the members of a column's metadata in no fixed order
            "schema": json.loads(dt.schema().to_json()),
            "partition_columns": list(metadata.partition_columns),
            "configuration": dict(metadata.configuration),
            "adds": sorted(
                (typed({k: v for k, v in a.items() if not k.startswith(("min", "max", "null_count"))})
                 for a in adds),
                key=lambda a: a["path"]),
            "rows": canonical_rows(rows) if isinstance(rows, list) else rows,
            "rows_read": isinstance(rows, list),
        }
    except BaseException as e:  # noqa - the reference panics on some input
        return {"opens": False, "error": "%s: %s" % (type(e).__name__, str(e)[:300])}


def rmdir(path):
    shutil.rmtree(path, ignore_errors=True)


def fresh(path):
    rmdir(path)
    os.makedirs(path)
    return path
