"""Makes yt-dlp's macOS build smaller without changing what it does. Scripts/fetch-media-tools.sh runs
this with the Python that yt-dlp itself includes, so the versions always match.

yt-dlp is a PyInstaller program: a small launcher followed by an archive of about 1,800 Python modules,
each compressed on its own with zlib. This packs related modules together with zstd instead, which halves
the size, and unpacks a block when something in it is first needed. It also simplifies line numbers, which
only appear in developers' crash traces, to the one where each function starts.

Usage: shrink.py <yt-dlp folder>
"""
import marshal
import sys
import zlib

import _struct as struct
import _zstd

COOKIE = "!8sIIII64s"
MAGIC = b"MEI\014\013\012\013\016"
ENTRY = "!IIIIBc"
# The most a block holds before compression. Larger ones are smaller on disk but slower to start.
BLOCK = 500_000


def read_archive(data):
    """The program's parts, as (raw name, kind, is packed, full size, content), and where they start."""
    at = data.rfind(MAGIC)
    _, length, toc, toc_length, version, library = struct.unpack(COOKIE, data[at:at + 88])
    start = at + 88 - length
    items, cursor, end = [], start + toc, start + toc + toc_length
    while cursor < end:
        size, offset, packed, full, is_packed, kind = struct.unpack(ENTRY, data[cursor:cursor + 18])
        items.append((data[cursor + 18:cursor + size], kind, is_packed, full, data[start + offset:start + offset + packed]))
        cursor += size
    return start, items, version, library


# The usual module only repeats this one, and it's among the few yt-dlp keeps elsewhere.
sys.modules["struct"] = struct


class ModulesInside:
    """Lets this script import standard modules, such as zipfile, that only exist inside yt-dlp."""

    def __init__(self, pyz):
        self.pyz = pyz
        self.toc = dict(marshal.loads(pyz[struct.unpack("!I", pyz[8:12])[0]:]))

    def find_spec(self, name, path=None, target=None):
        if self.toc.get(name, (9, 0, 0))[0] not in (0, 1):
            return None
        return type(sys.__spec__ or __spec__)(name, self, is_package=self.toc[name][0] == 1)

    def create_module(self, spec):
        return None

    def exec_module(self, module):
        _, offset, length = self.toc[module.__name__]
        exec(marshal.loads(zlib.decompress(self.pyz[offset:offset + length])), module.__dict__)


# Runs in place of PyInstaller's archive reader: the original, with a reader for the new format.
READER = '''
exec(ORIGINAL)


def _extract(self, name, raw=False):
    entry = self.toc.get(name)
    if entry is None:
        raise KeyError(f"No entry named {name!r} found in the archive!")
    typecode, offset, length = entry
    if typecode == PYZ_ITEM_NSPKG:
        return None
    blocks = self.__dict__.setdefault("_blocks", {})
    number, offset = offset >> 32, offset & 0xFFFFFFFF
    if number not in blocks:
        import _zstd
        start, size = self.toc["\\0blocks"][number]
        with open(self._filename, "rb") as file:
            file.seek(self._start_offset + start)
            blocks[number] = memoryview(_zstd.ZstdDecompressor().decompress(file.read(size)))
    part = blocks[number][offset:offset + length]
    if typecode in (PYZ_ITEM_MODULE, PYZ_ITEM_PKG) and not raw:
        return marshal.loads(part)
    return bytes(part)


ZlibArchiveReader.extract = _extract
'''

CodeType = type(read_archive.__code__)


def with_first_lines(code):
    """Points everything in a function to its first line. Python can't describe an error, which yt-dlp
    does for every failed download, in a function without any lines."""
    # Each entry covers up to 8 instructions, is of kind 13 (a line without columns), and adds 0 lines.
    full, rest = divmod(len(code.co_code) // 2, 8)
    lines = b"\xef\0" * full + (bytes([0xE8 | rest - 1, 0]) if rest else b"")
    constants = tuple(with_first_lines(c) if isinstance(c, CodeType) else c for c in code.co_consts)
    return code.replace(co_linetable=lines, co_consts=constants)


def compress(data):
    level, window, long_distance = 100, 101, 160
    compressor = _zstd.ZstdCompressor(None, {level: 19, window: 23, long_distance: 1})
    return compressor.compress(data, _zstd.ZstdCompressor.FLUSH_FRAME)


def group(name):
    """Sites are only loaded one at a time, so they're kept apart from the modules every run needs."""
    return name[:16] if name.startswith("yt_dlp.extractor") else name.split(".")[0]


def shrink_modules(pyz):
    assert pyz[:4] == b"PYZ\0"
    toc = dict(marshal.loads(pyz[struct.unpack("!I", pyz[8:12])[0]:]))
    blocks, block, size, last = [], [], 0, None
    entries = []
    for name in sorted(toc):
        kind, offset, length = toc[name]
        data = zlib.decompress(pyz[offset:offset + length]) if length else b""
        if data and kind in (0, 1):
            data = marshal.dumps(with_first_lines(marshal.loads(data)))
        big = "yt_dlp"
        apart = group(name) != last and (size > BLOCK // 4 or big in (group(name)[:6], (last or "")[:6]))
        if block and (size + len(data) > BLOCK or apart):
            blocks.append(compress(b"".join(block)))
            block, size = [], 0
        entries.append((name, (kind, len(blocks) << 32 | size, len(data))))
        block.append(data)
        size += len(data)
        last = group(name)
    blocks.append(compress(b"".join(block)))
    places, position = [], 16
    for packed in blocks:
        places.append((position, len(packed)))
        position += len(packed)
    # A name no module can have, holding where each block starts and its size.
    entries.append(("\0blocks", tuple(places)))
    return pyz[:8] + struct.pack("!I", position) + bytes(4) + b"".join(blocks) + marshal.dumps(entries)


def shrink_reader(data):
    source = f"import marshal as _marshal\nORIGINAL = _marshal.loads({data!r})\n{READER}"
    return marshal.dumps(compile(source, "pyimod01_archive", "exec"))


def rebuild(path, data):
    start, items, version, library = read_archive(data)
    body, table = b"", b""
    for raw_name, kind, is_packed, full, content in items:
        if kind in b"zZ":
            content = shrink_modules(content)
            full = len(content)
        elif raw_name.rstrip(b"\0") == b"pyimod01_archive":
            content = shrink_reader(zlib.decompress(content))
            full, content = len(content), zlib.compress(content, 9)
        table += struct.pack(ENTRY, 18 + len(raw_name), len(body), len(content), full, is_packed, kind) + raw_name
        body += content
    cookie = struct.pack(COOKIE, MAGIC, len(body) + len(table) + 88, len(body), len(table), version, library)
    program = bytearray(data[:start] + body + table + cookie)
    resize_linkedit(program)
    with open(path, "wb") as file:
        file.write(program)


def resize_linkedit(program):
    """The archive sits at the end of the launcher's last segment, whose size has to match for signing."""
    count = struct.unpack("<I", program[16:20])[0]
    cursor = 32
    for _ in range(count):
        command, size = struct.unpack("<II", program[cursor:cursor + 8])
        if command == 0x19 and program[cursor + 8:cursor + 24].rstrip(b"\0") == b"__LINKEDIT":
            offset = struct.unpack("<Q", program[cursor + 40:cursor + 48])[0]
            new = len(program) - offset
            struct.pack_into("<Q", program, cursor + 32, (new + 0x3FFF) & ~0x3FFF)
            struct.pack_into("<Q", program, cursor + 48, new)
        elif command == 0x2:
            strings = struct.unpack("<I", program[cursor + 16:cursor + 20])[0]
            struct.pack_into("<I", program, cursor + 20, len(program) - strings)
        elif command == 0x1D:
            raise SystemExit("remove the signature first")
        cursor += size


def shrink_library(path):
    """Python's own startup modules. They stay in a zip, which the launcher reads by itself."""
    import zipfile
    with zipfile.ZipFile(path) as source:
        items = [(info, source.read(info)) for info in source.infolist()]
    with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED, compresslevel=9) as target:
        for info, content in items:
            if info.filename.endswith(".pyc"):
                content = content[:16] + marshal.dumps(with_first_lines(marshal.loads(content[16:])))
            target.writestr(zipfile.ZipInfo(info.filename, (1980, 1, 1, 0, 0, 0)), content, zipfile.ZIP_DEFLATED)


folder = sys.argv[1]
program = folder + "/yt-dlp_macos"
with open(program, "rb") as file:
    contents = file.read()
sys.meta_path.append(ModulesInside(next(item[4] for item in read_archive(contents)[1] if item[1] in b"zZ")))
rebuild(program, contents)
shrink_library(folder + "/_internal/base_library.zip")
