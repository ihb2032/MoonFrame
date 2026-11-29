"""An independent reading of an HDF5 file's layout, as far as the generator
needs it to locate the bytes it patches: the superblock, version 1 object
headers and their messages, attribute messages, the old-style group
storage, the chunked layout message and the compound datatype message.
Written from the format's specification; it reads, it never writes.
"""
import struct

SIG = b"\x89HDF\r\n\x1a\n"


def up8(n):
    return (n + 7) // 8 * 8


class Layout:
    """A mutable copy of a file's bytes with the addresses its layout names."""

    def __init__(self, data):
        self.b = bytearray(data)
        self.base = 0
        while self.base + 8 <= len(self.b) and bytes(self.b[self.base:self.base + 8]) != SIG:
            self.base = 512 if self.base == 0 else self.base * 2
        if self.base + 8 > len(self.b):
            raise ValueError("no signature")
        self.version = self.b[self.base + 8]
        if self.version <= 1:
            self.off_at = self.base + 13
            self.len_at = self.base + 14
            self.off = self.b[self.off_at]
            self.len = self.b[self.len_at]
            self.eof_at = self.base + 24 + 2 * self.off
            self.root_at = self.base + 24 + 5 * self.off
        else:
            self.off_at = self.base + 9
            self.len_at = self.base + 10
            self.off = self.b[self.off_at]
            self.len = self.b[self.len_at]
            self.eof_at = self.base + 12 + 2 * self.off
            self.root_at = self.base + 12 + 3 * self.off
        self.eof = self.u(self.eof_at, self.off)
        self.root = self.base + self.u(self.root_at, self.off)
        self._ends = {}

    def u(self, at, n):
        return int.from_bytes(self.b[at:at + n], "little")

    def set(self, at, n, value):
        self.b[at:at + n] = int(value).to_bytes(n, "little")

    def cstr(self, at):
        end = self.b.index(0, at)
        return bytes(self.b[at:end]).decode("utf-8")

    def find(self, sig, start=0):
        at = self.b.find(sig, start)
        if at < 0:
            raise ValueError("no %r" % sig)
        return at

    # ── object headers ──────────────────────────────────────────────

    def header(self, addr):
        """The messages of the object header at `addr`, of either version,
        its continuation blocks included: kind, flags, the message's byte
        and its data's byte."""
        out = []
        if bytes(self.b[addr:addr + 4]) == b"OHDR":
            self.block2(addr, out)
        elif self.b[addr] == 1:
            self.block(addr + 16, self.u(addr + 8, 4), out)
        else:
            raise ValueError("no object header at %d" % addr)
        i = 0
        while i < len(out):
            m = out[i]
            if m["kind"] == 0x10:
                offset = self.base + self.u(m["data"], self.off)
                length = self.u(m["data"] + self.off, self.len)
                if bytes(self.b[offset:offset + 4]) == b"OCHK":
                    self._ends[offset] = offset + length - 4
                    self.block2(offset, out)
                else:
                    self.block(offset, length, out)
            i += 1
        return out

    def block(self, start, size, out):
        p = start
        while p + 8 <= start + size:
            msize = self.u(p + 2, 2)
            out.append({"kind": self.u(p, 2), "flags": self.b[p + 4], "at": p, "data": p + 8, "size": msize})
            p += 8 + msize

    def block2(self, addr, out):
        """The messages of a version 2 header's first chunk — after the
        `OHDR` signature, the fields its flags name and its size — or of a
        continuation block, after its `OCHK` signature; a chunk ends in a
        four-byte checksum."""
        if bytes(self.b[addr:addr + 4]) == b"OHDR":
            start = addr + 6 + self._prefix(addr)
            p = start + (1 << (self.b[addr + 5] & 3))
            end = start + self._first_size(addr) - 4
        else:
            p = addr + 4
            end = self._ends[addr]
        while end - p >= 4:
            msize = self.u(p + 1, 2)
            out.append({"kind": self.b[p], "flags": self.b[p + 3], "at": p, "data": p + 4, "size": msize})
            p += 4 + msize

    def _prefix(self, addr):
        """The bytes of the optional fields a version 2 header's flags
        name: the attribute phase change and the four times."""
        flags = self.b[addr + 5]
        return (2 if flags & 16 else 0) + (16 if flags & 32 else 0)

    def _first_size(self, addr):
        flags = self.b[addr + 5]
        return self.u(addr + 6 + self._prefix(addr), 1 << (flags & 3))

    def message(self, addr, kind):
        for m in self.header(addr):
            if m["kind"] == kind:
                return m
        raise ValueError("no message of kind %d at %d" % (kind, addr))

    def header2(self, addr):
        """The version 2 messages of the object header at `addr`: kind,
        flags, the message's byte and its data's byte."""
        if bytes(self.b[addr:addr + 4]) != b"OHDR":
            raise ValueError("no OHDR at %d" % addr)
        flags = self.b[addr + 5]
        p = addr + 6
        if flags & 16:
            p += 4  # the attribute phase change thresholds, two sixteen-bit counts
        if flags & 32:
            p += 16
        size = self.u(p, 1 << (flags & 3))
        p += 1 << (flags & 3)
        out = []
        # The size counts the messages alone; the checksum follows them.
        end = p + size
        while end - p >= 4:
            msize = self.u(p + 1, 2)
            order = 2 if flags & 4 else 0  # the creation order a tracked message carries
            out.append({"kind": self.b[p], "flags": self.b[p + 3], "at": p, "data": p + 4 + order, "size": msize})
            p += 4 + order + msize
        return out

    def message2(self, addr, kind):
        for m in self.header2(addr):
            if m["kind"] == kind:
                return m
        raise ValueError("no message of kind %d at %d" % (kind, addr))

    def links2(self, addr):
        """The links of a new-style group storing them compactly: name ->
        the object header's byte."""
        out = {}
        for m in self.header2(addr):
            if m["kind"] != 0x06:
                continue
            p = m["data"]
            flags = self.b[p + 1]
            p += 2 + (1 if flags & 8 else 0) + (8 if flags & 4 else 0) + (1 if flags & 16 else 0)
            length = self.u(p, 1 << (flags & 3))
            p += 1 << (flags & 3)
            name = bytes(self.b[p:p + length]).decode("utf-8")
            p += length
            kind = None
            if flags & 8:
                kind = self.b[m["data"] + 2]
            out[name] = {"kind": kind, "addr": self.base + self.u(p, self.off)}
        return out

    # ── groups ──────────────────────────────────────────────────────

    def symbol_table(self, addr):
        m = self.message(addr, 0x11)
        return self.base + self.u(m["data"], self.off), self.base + self.u(m["data"] + self.off, self.off)

    def links(self, addr):
        """The links of an old-style group: name -> the object header's
        byte, with the symbol table node and the entry's byte."""
        btree, heap = self.symbol_table(addr)
        heap_data = self.base + self.u(heap + 8 + 2 * self.len, self.off)
        out = {}
        self.walk(btree, heap_data, out)
        return out

    def walk(self, node, heap_data, out):
        if bytes(self.b[node:node + 4]) != b"TREE":
            raise ValueError("no TREE at %d" % node)
        level = self.b[node + 5]
        p = node + 8 + 2 * self.off
        for _ in range(self.u(node + 6, 2)):
            p += self.len
            child = self.base + self.u(p, self.off)
            p += self.off
            if level == 0:
                self.snod(child, heap_data, out)
            else:
                self.walk(child, heap_data, out)

    def snod(self, node, heap_data, out):
        if bytes(self.b[node:node + 4]) != b"SNOD":
            raise ValueError("no SNOD at %d" % node)
        p = node + 8
        for _ in range(self.u(node + 6, 2)):
            at = p
            name = self.cstr(heap_data + self.u(p, self.len))
            p += self.len
            out[name] = {"addr": self.base + self.u(p, self.off), "node": node, "entry": at}
            p += self.off + 24

    def path(self, path):
        addr = self.root
        for part in [p for p in path.split("/") if p]:
            addr = self.links(addr)[part]["addr"]
        return addr

    # ── attributes ──────────────────────────────────────────────────

    def attributes(self, addr):
        """The version 1 attribute messages of the object: name -> the
        byte the value starts at, its length, and the datatype's byte."""
        out = {}
        for m in self.header(addr):
            if m["kind"] != 0x0C:
                continue
            p = m["data"]
            version = self.b[p]
            name_size, dt_size, ds_size = self.u(p + 2, 2), self.u(p + 4, 2), self.u(p + 6, 2)
            name = self.cstr(p + 8)
            # Version 1 pads each field to eight bytes and version 3 adds
            # the name's character set.
            pad = up8 if version == 1 else (lambda n: n)
            dt_at = p + 8 + pad(name_size) + (1 if version == 3 else 0)
            ds_at = dt_at + pad(dt_size)
            rank = self.b[ds_at + 1]
            dims_at = ds_at + (8 if self.b[ds_at] == 1 else 4)
            elements = 1
            for d in range(rank):
                elements *= self.u(dims_at + d * self.len, self.len)
            out[name] = {"at": p, "dt": dt_at, "data": ds_at + pad(ds_size),
                         "length": elements * self.u(dt_at + 4, 4), "version": version}
        return out

    # ── datasets ────────────────────────────────────────────────────

    def layout(self, addr):
        """The layout message: version, class, the chunk index's byte
        (-1 when none), the chunk dimensions and the element size."""
        m = self.message(addr, 0x08)
        p = m["data"]
        version, rank = self.b[p], self.b[p + 1]
        cls = self.b[p + 2] if version <= 2 else self.b[p + 1]
        out = {"at": p, "version": version, "class": cls, "dims": [], "index": -1}
        if version <= 2:
            if cls != 0:
                out["index"] = self.base + self.u(p + 8, self.off)
                out["address_at"] = p + 8
            q = p + 8 + (self.off if cls != 0 else 0)
            out["dims"] = [self.u(q + 4 * i, 4) for i in range(rank)]
        elif version == 3:
            if cls == 0:
                out["size"] = self.u(p + 2, 2)
                out["data"] = p + 4
            elif cls == 1:
                out["index"] = self.base + self.u(p + 2, self.off)
                out["size"] = self.u(p + 2 + self.off, self.len)
            else:
                out["index"] = self.base + self.u(p + 3, self.off)
                out["address_at"] = p + 3
                out["dims"] = [self.u(p + 3 + self.off + 4 * i, 4) for i in range(rank)]
        else:
            cls = self.b[p + 1]
            out["class"] = cls
            if cls == 2:
                flags = self.b[p + 2]
                rank, width = self.b[p + 3], self.b[p + 4]
                q = p + 5
                out["dims"] = [self.u(q + width * i, width) for i in range(rank)]
                q += width * rank
                out["index_type"] = self.b[q]
                q += 1
                if out["index_type"] == 1 and flags & 2:
                    out["filtered_size"] = self.u(q, self.len)
                    q += self.len + 4
                elif out["index_type"] == 3:
                    q += 1  # the fixed array's page bit
                elif out["index_type"] == 4:
                    q += 5  # the extensible array's three sizes
                elif out["index_type"] == 5 and flags & 1:
                    q += 4  # the B-tree's node size
                out["index"] = self.base + self.u(q, self.off)
                out["address_at"] = q
            elif cls == 0:
                out["size"] = self.u(p + 2, 2)
                out["data"] = p + 4
        return out

    def chunks(self, addr, rank=1):
        """The allocated chunks of a dataset indexed by a version 1
            B-tree: each the key's byte, its size in the file, its filter
            mask, its offset and its byte."""
        node = self.layout(addr)["index"]
        out = []
        self.chunk_walk(node, rank, out)
        return out

    def chunk_walk(self, node, rank, out):
        if bytes(self.b[node:node + 4]) != b"TREE":
            raise ValueError("no TREE at %d" % node)
        level = self.b[node + 5]
        p = node + 8 + 2 * self.off
        for _ in range(self.u(node + 6, 2)):
            at = p
            size, mask = self.u(p, 4), self.u(p + 4, 4)
            offset = self.u(p + 8, 8)
            p += 8 + 8 * (rank + 1)
            address = self.u(p, self.off)
            p += self.off
            if level == 0:
                out.append({"key": at, "size": size, "mask": mask, "offset": offset,
                            "addr": self.base + address if address != 2 ** (8 * self.off) - 1 else -1})
            else:
                self.chunk_walk(self.base + address, rank, out)

    # ── datatypes ───────────────────────────────────────────────────

    def type_length(self, at):
        """The bytes the datatype message at `at` occupies."""
        head = self.b[at]
        version, cls = head >> 4, head & 15
        size = self.u(at + 4, 4)
        p = at + 8
        # An integer's and a bit field's bit offset and bit precision are
        # two bytes each, as the library spells them; a time's precision.
        if cls in (0, 4):
            return 8 + 4
        if cls == 2:
            return 8 + 2
        if cls == 1:
            return 8 + 12
        if cls == 3 or cls == 7:
            return 8
        if cls == 5:
            # An opaque type carries a tag, NUL-padded to eight bytes.
            return 8 + up8(self.b[at + 1])
        if cls == 6:
            n = self.u(at + 1, 2)
            width = 4 if version <= 2 else (1 if size < 256 else 2 if size < 65536 else 4 if size < 2 ** 32 else 8)
            for _ in range(n):
                name_len = len(self.cstr(p)) + 1
                q = p + (up8(name_len) if version <= 2 else name_len) + width
                q += self.type_length(q)
                p = q
            return p - at
        if cls == 8:
            n = self.u(at + 1, 2)
            base = self.type_length(p)
            q = p + base
            for _ in range(n):
                name_len = len(self.cstr(q)) + 1
                q += name_len if version >= 3 else up8(name_len)
            return q - at + n * self.u(p + 4, 4)
        if cls == 9:
            return 8 + self.type_length(p)
        if cls == 10:
            rank = self.b[p]
            if version == 2:
                return 8 + 4 + 8 * rank + self.type_length(p + 4 + 8 * rank)
            return 8 + 1 + 4 * rank + self.type_length(p + 1 + 4 * rank)
        raise ValueError("datatype of class %d at %d" % (cls, at))

    def compound(self, addr):
        """The table's compound datatype: its message's byte, its size,
        and each member's name, offset, the byte and width of the offset
        field, and the member type's byte."""
        m = self.message(addr, 0x03)
        at = m["data"]
        version, cls = self.b[at] >> 4, self.b[at] & 15
        if cls != 6:
            raise ValueError("the datatype at %d is of class %d" % (at, cls))
        size = self.u(at + 4, 4)
        n = self.u(at + 1, 2)
        width = 4 if version <= 2 else (1 if size < 256 else 2 if size < 65536 else 4 if size < 2 ** 32 else 8)
        p = at + 8
        members = []
        for _ in range(n):
            end = self.b.index(0, p)
            name = bytes(self.b[p:end]).decode("utf-8")
            name_len = end - p + 1
            off_at = p + (up8(name_len) if version <= 2 else name_len)
            type_at = off_at + width
            members.append({"name": name, "offset": self.u(off_at, width), "off_at": off_at,
                            "off_width": width, "type": type_at})
            p = type_at + self.type_length(type_at)
        # The member count is the first sixteen bits of the class bit
        # field, which follows the class-and-version byte.
        return {"at": at, "version": version, "size": size, "count_at": at + 1, "members": members}

    def bytes(self):
        return bytes(self.b)
