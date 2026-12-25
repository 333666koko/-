#!/usr/bin/env python3
"""Assemble an unsigned, arm64-only Pocket APK from prebuilt local inputs."""

import argparse
from functools import partial
from io import BytesIO
import os
from pathlib import Path
import re
import shutil
import stat
import struct
import tempfile
import zipfile
import zlib


MANIFEST = "AndroidManifest.xml"
ARSC = "resources.arsc"
LIB = "lib/arm64-v8a/"
AOT = LIB + "libapp.so"
ENGINE = LIB + "libflutter.so"
RUST = LIB + "librust_lib_luna.so"
ASSETS = "assets/flutter_assets/"
DEX_LIKE = re.compile(r"classes[0-9]*\.dex\Z")
APK_SIG_MAGIC = b"APK Sig Block 42"
RUST_CAPABILITY = b"cap=pocket-role-atomic-v1"
STORED, DEFLATED = zipfile.ZIP_STORED, zipfile.ZIP_DEFLATED


def require(condition, message):
    if not condition:
        raise ValueError(message)


def jar_signature(name):
    parent, _, leaf = name.upper().rpartition("/")
    return parent == "META-INF" and (
        leaf == "MANIFEST.MF" or leaf.startswith("SIG-")
        or leaf.endswith((".SF", ".RSA", ".DSA", ".EC"))
    )


def resource(name):
    return name in (MANIFEST, ARSC) or name.startswith("res/")


def native_library(name):
    return re.fullmatch(r"lib/[^/]+/[^/]+\.so", name) is not None


def alignment(info):
    return 16384 if native_library(info.filename) else 4


def local_record(archive, info, boundary):
    """Return payload offset and verify agreement with the central entry."""
    name = info.filename
    stream = archive.fp
    stream.seek(info.header_offset)
    header = stream.read(30)
    require(len(header) == 30, f"truncated local ZIP header: {name}")
    magic, _, flags, method, _, _, crc, packed, size, n, extra = struct.unpack(
        "<4s5H3I2H", header
    )
    require(magic == b"PK\x03\x04" and flags == info.flag_bits
            and method == info.compress_type, f"local/central ZIP mismatch: {name}")
    encoding = "utf-8" if flags & 0x800 else "cp437"
    require(stream.read(n) == name.encode(encoding), f"local/central ZIP name mismatch: {name}")
    offset = info.header_offset + 30 + n + extra
    end = offset + info.compress_size
    require(end <= boundary, f"overlapping or truncated ZIP members: {name}")
    values = (info.CRC, info.compress_size, info.file_size)
    if flags & 8:
        # A data descriptor may have an optional four-byte signature.
        stream.seek(end)
        descriptor = stream.read(min(16, boundary - end))
        tail = struct.pack("<3I", *values)
        require(descriptor.startswith(tail) or descriptor.startswith(b"PK\x07\x08" + tail),
                f"ZIP data descriptor mismatch: {name}")
    else:
        require((crc, packed, size) == values, f"local/central ZIP size or CRC mismatch: {name}")
    return offset


def zip_entries(archive, *, aligned=False, expect_unsigned=False, expect_signed=False):
    """Reject ambiguous ZIP layouts before copying or checking the payload."""
    stream = archive.fp
    eocd = stream.seek(-22 - len(archive.comment), os.SEEK_END)
    magic, disk, cd_disk, disk_count, count, cd_size, cd_start, comment_size = struct.unpack(
        "<4s4H2IH", stream.read(22)
    )
    require(magic == b"PK\x05\x06" and disk == cd_disk == 0 and disk_count == count
            and count < 65535 and count == len(archive.infolist())
            and cd_start == archive.start_dir and cd_start + cd_size == eocd
            and comment_size == len(archive.comment), "invalid, multipart, or ZIP64 APK ZIP directory")
    data_end = cd_start
    signing_block = False
    if cd_start >= 24:
        stream.seek(cd_start - 24)
        block_size, magic = struct.unpack("<Q16s", stream.read(24))
        if magic == APK_SIG_MAGIC:
            signing_block = True
            require(not expect_unsigned, "APK Signing Block present in explicitly unsigned APK")
            require(24 <= block_size <= cd_start - 8, "invalid APK Signing Block size")
            data_end = cd_start - block_size - 8
            stream.seek(data_end)
            require(struct.unpack("<Q", stream.read(8))[0] == block_size,
                    "inconsistent APK Signing Block size")

    entries = {}
    by_offset = sorted(archive.infolist(), key=lambda i: i.header_offset)
    require(by_offset and by_offset[0].header_offset == 0, "empty ZIP or unexpected ZIP prefix")
    for i, info in enumerate(by_offset):
        name = info.filename
        require(info.orig_filename == name and "\\" not in name and ":" not in name
                and not any(ord(c) < 32 or ord(c) == 127 for c in name)
                and all(part not in ("", ".", "..") for part in name.removesuffix("/").split("/")),
                f"unsafe ZIP name: {info.orig_filename!r}")
        require(name not in entries, f"duplicate ZIP name: {name}")
        mode = stat.S_IFMT(info.external_attr >> 16) if info.create_system == 3 else 0
        require(mode in (0, stat.S_IFDIR if info.is_dir() else stat.S_IFREG), f"unsupported ZIP entry type: {name}")
        require(not (info.flag_bits & ~0x080e) and info.compress_type in (STORED, DEFLATED),
                f"unsupported ZIP flags or compression: {name}")
        require(info.compress_type != STORED or info.file_size == info.compress_size,
                f"inconsistent stored ZIP entry size: {name}")
        require(not info.is_dir() or info.file_size == 0, f"nonempty ZIP directory entry: {name}")
        lower = name.lower()
        require(not lower.endswith((".pk8", ".pem", ".p12", ".pfx", ".jks", ".keystore"))
                and lower.rsplit("/", 1)[-1] != "key.properties", f"unexpected key/config entry: {name}")
        require(not expect_unsigned or not jar_signature(name), f"JAR signature entry in unsigned APK: {name}")
        boundary = by_offset[i + 1].header_offset if i + 1 < len(by_offset) else data_end
        offset = local_record(archive, info, boundary)
        if name == ARSC:
            require(info.compress_type == STORED, f"{ARSC} must be ZIP_STORED")
            require(offset % 4 == 0, f"{ARSC} data offset {offset} is not 4-byte aligned")
        if aligned and info.compress_type == STORED and not info.is_dir():
            align = alignment(info)
            require(offset % align == 0, f"{name} data offset {offset} is not {align}-byte aligned")
        entries[name] = info
    require(not expect_signed or signing_block or any(jar_signature(name) for name in entries),
            "baseline is missing signing metadata; supply the known installable signed APK")
    return entries


def check_resources(archive, entries):
    for name, kind, header_size in ((MANIFEST, 3, 8), (ARSC, 2, 12)):
        require(name in entries, f"missing {name}")
        with archive.open(entries[name]) as stream:
            header = stream.read(8)
        require(len(header) == 8, f"truncated binary {name}")
        actual_kind, header_bytes, size = struct.unpack("<HHI", header)
        require(actual_kind == kind and header_bytes == header_size
                and size > header_size and size % 4 == 0 and size == entries[name].file_size,
                f"{name} is not a complete Android binary resource chunk (use aapt2 link output)")


def dex_names(count):
    return ["classes.dex" if i == 1 else f"classes{i}.dex" for i in range(1, count + 1)]


def check_dex(header, label):
    require(re.fullmatch(rb"dex\n[0-9]{3}\x00", header[:8]) and len(header) >= 112,
            f"not an Android DEX: {label}")
    require(header[40:44] == b"\x78\x56\x34\x12", f"DEX endianness mismatch: {label}")


def check_elf(header, label):
    require(len(header) >= 64 and header[:7] == b"\x7fELF\x02\x01\x01"
            and struct.unpack_from("<HH", header, 16) == (3, 183),
            f"not a little-endian arm64 ELF shared object: {label}")


def check_rust_elf(blob, label, *, new_build=False):
    """Read public dynamic definitions and enforce the new-build load contract."""
    check_elf(blob, label)
    ph_off, sh_off = struct.unpack_from("<QQ", blob, 32)
    eh_size, ph_size, ph_count, sh_size, sh_count = struct.unpack_from("<5H", blob, 52)
    require(eh_size == 64 and ph_size == 56 and 0 < ph_count < 65535
            and ph_off >= eh_size and ph_off + ph_size * ph_count <= len(blob)
            and sh_size == 64 and sh_count > 0 and sh_off >= eh_size
            and sh_off + sh_size * sh_count <= len(blob), f"invalid ELF tables: {label}")
    if new_build:
        loads = []
        for index in range(ph_count):
            kind, flags, offset, address, _, file_size, mem_size, align = struct.unpack_from(
                "<II6Q", blob, ph_off + index * ph_size
            )
            if kind != 1:  # PT_LOAD
                continue
            require(file_size <= mem_size and offset + file_size <= len(blob)
                    and align >= 16384 and not (align & (align - 1))
                    and offset % align == address % align, f"invalid or non-16-KiB ELF PT_LOAD: {label}")
            loads.append((offset, offset + file_size, flags))
        require(loads and any(flags & 1 for _, _, flags in loads), f"missing executable ELF PT_LOAD: {label}")
        require(any(flags & 4 and blob.find(RUST_CAPABILITY, start, end) >= 0
                    for start, end, flags in loads), f"missing loaded Rust capability {RUST_CAPABILITY.decode()}: {label}")

    sections = [struct.unpack_from("<II4QII2Q", blob, sh_off + index * sh_size)
                for index in range(sh_count)]
    dyn_tables = [section for section in sections if section[1] == 11]  # SHT_DYNSYM
    require(len(dyn_tables) == 1, f"missing or ambiguous ELF dynamic symbol table: {label}")
    _, _, _, _, sym_off, sym_size, str_index, _, _, ent_size = dyn_tables[0]
    require(ent_size == 24 and sym_size > 0 and sym_size % ent_size == 0
            and sym_off + sym_size <= len(blob) and 0 < str_index < sh_count,
            f"invalid ELF dynamic symbols: {label}")
    _, str_type, _, _, str_off, str_size, _, _, _, _ = sections[str_index]
    str_end = str_off + str_size
    require(str_type == 3 and str_size > 0 and str_end <= len(blob),
            f"invalid ELF dynamic strings: {label}")
    symbols = set()
    for pos in range(sym_off, sym_off + sym_size, ent_size):
        name, info, other, sh_index, _, _ = struct.unpack_from("<IBBHQQ", blob, pos)
        # An imported symbol (SHN_UNDEF) is not an export. Ignore locals and
        # hidden/internal definitions; include weak and protected exports.
        if not name or not sh_index or info >> 4 not in (1, 2, 10) or other & 3 not in (0, 3):
            continue
        end = blob.find(b"\0", str_off + name, str_end)
        require(name < str_size and end != -1, f"invalid exported symbol name: {label}")
        symbols.add(blob[str_off + name:end])
    require(any(name.startswith(b"Java_com_luna_luna_") for name in symbols)
            and b"frb_get_rust_content_hash" in symbols, f"missing Pocket FRB/JNI exports: {label}")
    return symbols


def check_payload(archive, entries):
    check_resources(archive, entries)
    dex = {name for name in entries if DEX_LIKE.fullmatch(name)}
    require(dex and dex == set(dex_names(len(dex))), "missing or nonconsecutive classes*.dex")
    for name in sorted(dex):
        with archive.open(entries[name]) as stream:
            check_dex(stream.read(112), name)
    for name in (AOT, ENGINE, RUST):
        require(name in entries, f"missing Pocket arm64 library: {name}")
        with archive.open(entries[name]) as stream:
            check_elf(stream.read(64), name)
    require(not any(native_library(n) and not n.startswith(LIB) for n in entries),
            "the Pocket assembler/structural gate is arm64-only")
    require(any(n.startswith(ASSETS) and not i.is_dir() for n, i in entries.items()),
            "missing Flutter assets")


def check_apk(archive, *, expect_unsigned=False, expect_signed=False, output_layout=True):
    entries = zip_entries(archive, aligned=output_layout,
                          expect_unsigned=expect_unsigned, expect_signed=expect_signed)
    check_payload(archive, entries)
    bad = archive.testzip()
    require(bad is None, f"corrupt APK ZIP member: {bad}")
    return entries


def write_entry(archive, name, method, open_source):
    info = zipfile.ZipInfo(name)  # fixed DOS epoch, no inherited ZIP extras or metadata
    info.compress_type = method
    if info.is_dir():
        info.external_attr = (0o40755 << 16) | 0x10
    else:
        info.external_attr = 0o100644 << 16
    if method == STORED and not info.is_dir():
        # The Android alignment extra field carries its alignment as uint16.
        name_size = len(name.encode("ascii" if name.isascii() else "utf-8"))
        align = alignment(info)
        pad = (-(archive.fp.tell() + 30 + name_size)) % align
        if pad:
            while pad < 6:
                pad += align
            info.extra = struct.pack("<HHH", 0xD935, pad - 4, align) + b"\0" * (pad - 6)
    with open_source() as source, archive.open(info, "w") as target:
        shutil.copyfileobj(source, target, length=1024 * 1024)


def assemble(args):
    require(not os.path.lexists(args.output), f"output already exists: {args.output}")
    with zipfile.ZipFile(args.base) as base, zipfile.ZipFile(args.resources) as res:
        base_entries = check_apk(base, expect_signed=True, output_layout=False)
        res_entries = zip_entries(res, expect_unsigned=True)
        check_resources(res, res_entries)
        require(all(resource(n) for n in res_entries),
                "resources APK must contain only AndroidManifest.xml, resources.arsc and res/ entries")

        entries = {
            name: (info.compress_type, partial(base.open, info))
            for name, info in base_entries.items()
            if not resource(name) and not DEX_LIKE.fullmatch(name) and not jar_signature(name)
        }
        entries.update({
            name: (info.compress_type, partial(res.open, info)) for name, info in res_entries.items()
        })
        for name, path in zip(dex_names(len(args.dex)), args.dex):
            with path.open("rb") as stream:
                check_dex(stream.read(112), path)
            template = base_entries.get(name, base_entries["classes.dex"])
            entries[name] = (template.compress_type, partial(path.open, "rb"))

        aot = args.app_so.read_bytes()
        check_elf(aot, args.app_so)
        require(all(marker in aot for marker in (b"_kDartSnapshotText", b"_kDartSnapshotData",
                                                 b"_kDartSnapshotBuildId",
                                                 b"arm64 android compressed-pointers")),
                "AOT is missing the expected Pocket arm64 Android Flutter snapshot markers")
        entries[AOT] = (base_entries[AOT].compress_type, partial(BytesIO, aot))
        if args.flutter_so is not None:
            require(args.flutter_so.read_bytes() == base.read(base_entries[ENGINE]),
                    f"{ENGINE} must be byte-identical to the known-good baseline")
        # Matching exports and capability is not a runtime FRB/JNI ABI proof.
        if args.rust_so is not None or args.require_rust_symbol:
            old_rust = base.read(base_entries[RUST])
            rust = args.rust_so.read_bytes() if args.rust_so is not None else old_rust
            old_symbols = check_rust_elf(old_rust, "base librust_lib_luna.so")
            new_symbols = check_rust_elf(rust, args.rust_so or RUST, new_build=rust != old_rust)
            required = old_symbols | {name.encode("utf-8") for name in args.require_rust_symbol}
            missing = sorted(required - new_symbols)
            require(not missing, f"Rust ELF lost or lacks required dynamic exports: {missing!r}")
            entries[RUST] = (base_entries[RUST].compress_type, partial(BytesIO, rust))

        # Publish only a fully written and checked file, atomically and without
        # overwriting a path that may have appeared after the initial check.
        with tempfile.NamedTemporaryFile(dir=args.output.parent, prefix=".pocket-apk-") as temp:
            with zipfile.ZipFile(temp, "w", allowZip64=False) as output:
                for name, (method, open_source) in sorted(entries.items()):
                    write_entry(output, name, method, open_source)
            temp.flush()
            with zipfile.ZipFile(temp, "r") as output:
                check_apk(output, expect_unsigned=True)
            os.fsync(temp.fileno())
            os.link(temp.name, args.output)


def main():
    parser = argparse.ArgumentParser(
        description=__doc__, allow_abbrev=False,
        epilog="Pass the result to verify-pocket-apk.sh --unsigned before owner signing. "
               "Use verify-pocket-apk.sh --base after signing. Neither check proves runtime compatibility. "
               "This tool does not build resources, change versions, sign, or install.",
    )
    parser.add_argument("--base", metavar="APK", type=Path, help="known installable signed arm64 Pocket APK")
    parser.add_argument("--resources", metavar="APK", type=Path,
                        help="aapt2 linked APK with binary manifest and stored, 4-byte-aligned resources.arsc")
    parser.add_argument("--dex", metavar="FILE", type=Path, action="append",
                        help="new DEX; repeat in order for classes2.dex, classes3.dex, etc.")
    parser.add_argument("--app-so", metavar="FILE", type=Path,
                        help="new Pocket Android arm64 AOT from the baseline Flutter engine and bridge")
    parser.add_argument("--flutter-so", metavar="FILE", type=Path,
                        help="optional engine assertion; bytes must equal the known-good base libflutter.so")
    parser.add_argument("--rust-so", metavar="FILE", type=Path,
                        help="explicit arm64 Rust replacement; preserves baseline exports and loaded capability; "
                             "omitted: preserve baseline Rust bytes")
    parser.add_argument("--require-rust-symbol", metavar="NAME", action="append", default=[],
                        help="require an additional public Rust export (repeatable); static gate only")
    parser.add_argument("--output", metavar="APK", type=Path, help="new unsigned APK; never overwrites")
    parser.add_argument("--check-zip", metavar="APK", type=Path, help="run structural ZIP/payload checks without assembly")
    parser.add_argument("--expect-unsigned", action="store_true", help="with --check-zip, reject APK/JAR signature markers")
    args = parser.parse_args()
    required = (args.base, args.resources, args.dex, args.app_so, args.output)
    try:
        if args.check_zip is not None:
            if any(required) or args.flutter_so is not None or args.rust_so is not None or args.require_rust_symbol:
                parser.error("--check-zip cannot be combined with assembly arguments")
            with zipfile.ZipFile(args.check_zip) as archive:
                check_apk(archive, expect_unsigned=args.expect_unsigned)
            print("Pocket ZIP structure, resource compression/alignment, and arm64 payload OK")
        else:
            if args.expect_unsigned or not all(required):
                parser.error("assembly requires --base, --resources, --dex, --app-so, and --output")
            assemble(args)
            print(f"Unsigned Pocket APK: {args.output}")
    except (OSError, ValueError, RuntimeError, struct.error, zlib.error,
            zipfile.BadZipFile, zipfile.LargeZipFile) as exc:
        parser.exit(1, f"{parser.prog}: {exc}\n")


if __name__ == "__main__":
    main()
