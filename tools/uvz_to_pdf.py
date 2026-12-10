#!/usr/bin/env python3
"""将本地 UVZ 扫描书批量转成图片型 PDF。

依赖 Python 3.10+、Pillow、pypdf，以及本机 C 编译器。
用法：python3 tools/uvz_to_pdf.py <文件或目录> [-o 输出目录] [--overwrite]
"""

import argparse
import ctypes
import hashlib
import io
import os
import re
import struct
import subprocess
import sys
import tempfile
import zipfile
import zlib
from dataclasses import dataclass
from pathlib import Path

from PIL import Image, ImageOps
from pypdf import PdfWriter
from pypdf.generic import (
    ArrayObject,
    DecodedStreamObject,
    DictionaryObject,
    NameObject,
    NumberObject,
    StreamObject,
)

PAGE_NAME = re.compile(r"(cov|bok|leg|fow|!)?([0-9]+)", re.IGNORECASE)
PAGE_GROUP = {"cov": 0, "bok": 1, "leg": 2, "fow": 3, "!": 4, "": 5}
PAGE_SUFFIXES = {".pdg", ".jpg", ".jpeg", ".png"}
PDG_HEADER_SIZE = 0x8C
PDF_PAGE_WIDTH = 432


@dataclass
class PageImage:
    width: int
    height: int
    color_space: str
    bits: int
    encoding: str
    data: bytes


Overlay = tuple[PageImage, int, int, int, int]


class PdgDecoder:
    def __init__(self, build_dir: Path):
        source = Path(__file__).with_name("uvz_pdg_decode.c")
        library = build_dir / "uvz_pdg_decode.so"
        try:
            subprocess.run(
                ["cc", "-std=c99", "-O3", "-shared", "-fPIC", str(source),
                 "-o", str(library)],
                check=True, capture_output=True, text=True,
            )
        except FileNotFoundError as error:
            raise ValueError("找不到 C 编译器。macOS 可用 xcode-select --install 安装。") from error
        except subprocess.CalledProcessError as error:
            raise ValueError(f"无法编译 PDG 解码器\n{error.stderr.strip()}") from error

        self.library = ctypes.CDLL(str(library))
        self.library.pdg_init.argtypes = []
        self.library.pdg_init.restype = None
        self.library.pdg_init()
        self.bitmap = self.library.pdg_bitmap
        self.bitmap.argtypes = (
            ctypes.c_char_p, ctypes.c_size_t, ctypes.c_int, ctypes.c_int, ctypes.c_void_p
        )
        self.bitmap.restype = ctypes.c_int

    def decode(self, data: bytes) -> tuple[PageImage, list[Overlay]]:
        if not data.startswith(b"HH"):
            return ordinary_image(data), []
        if len(data) < PDG_HEADER_SIZE or data[2] != 2:
            raise ValueError("不支持的 PDG 文件头")

        variant = data[15]
        width, height, layout, offset, size = struct.unpack_from("<HHIII", data, 16)
        if not (1 <= width <= 20000 and 1 <= height <= 20000):
            raise ValueError(f"无效的 PDG 尺寸 {width}×{height}")
        if not size or offset < PDG_HEADER_SIZE or offset + size > len(data):
            raise ValueError("PDG 主图超出数据范围")

        payload = data[offset:offset + size]
        if variant in (0x02, 0x04):
            key = hashlib.md5(data[0x40:0x70], usedforsecurity=False).digest()
            if variant == 0x04:
                key = bytes(a ^ b for a, b in zip(key, b"SSREADER")) + key[8:]
            payload = decode_tea(payload, key)
        elif variant == 0x11:
            payload = decode_11h(payload, data)
        elif variant != 0x00:
            raise ValueError(f"不支持的 PDG 格式 0x{variant:02X}")

        if variant == 0x04 or payload.startswith((b"\xff\xd8", b"\x89PNG\r\n\x1a\n")):
            return ordinary_image(payload), []
        if layout & 0xFF != 1:
            raise ValueError(f"不支持的 PDG 色深 {layout & 0xFF}")

        packed = ctypes.create_string_buffer(((width + 7) // 8) * height)
        status = self.bitmap(payload, len(payload), width, height, packed)
        if status < 0:
            raise ValueError("无法分配 PDG 图像内存")
        if status:
            raise ValueError(f"PDG 黑白数据在图像第 {status} 行解码失败")
        base = PageImage(width, height, "/DeviceGray", 1, "/FlateDecode",
                         zlib.compress(packed.raw, level=3))
        overlays = []
        for index in range((layout >> 8) & 0xFF):
            table_offset = PDG_HEADER_SIZE + 20 * index
            if table_offset + 20 > offset:
                raise ValueError("PDG 插图索引超出数据范围")
            kind, left, top, right, bottom, start, length = struct.unpack_from(
                "<IHHHHII", data, table_offset
            )
            if (
                kind != 1 or not (left < right <= width and top < bottom <= height)
                or start < offset + size or not length or start + length > len(data)
            ):
                raise ValueError(f"第 {index + 1} 幅 PDG 插图的位置或数据无效")
            picture = ordinary_image(data[start:start + length])
            overlays.append((picture, left, top, right, bottom))
        return base, overlays


def decode_tea(payload: bytes, key: bytes) -> bytes:
    # 02H/04H 使用 PDG 特有的 16 字节、16 轮 TEA 变体。
    # 参考 https://blog.linshuang.info/posts/pdg-file-format-spec/
    a, b, c, d = struct.unpack("<4I", key)
    data = bytearray(payload)
    mask = 0xFFFFFFFF
    for offset in range(0, len(data) - 15, 16):
        v0, v1, v2, v3 = struct.unpack_from("<4I", data, offset)
        total = 0xE3779B90
        for _ in range(16):
            v3 = (v3 - (((v0 << 4) + c) ^ (total + v0) ^ ((v0 >> 5) + b))) & mask
            v2 = (v2 - (((v3 << 4) + a) ^ (total + v3) ^ ((v3 >> 5) + d))) & mask
            v1 = (v1 - (((v2 << 4) + c) ^ (total + v2) ^ ((v2 >> 5) + d))) & mask
            v0 = (v0 - (((v1 << 4) + a) ^ (total + v1) ^ ((v1 >> 5) + b))) & mask
            total = (total + 0x61C88647) & mask
        struct.pack_into("<4I", data, offset, v0, v1, v2, v3)
    return bytes(data)


def decode_11h(payload: bytes, header: bytes) -> bytes:
    # 11H 只交换并扰动两个字节。两个索引和异或位置来自文件头。
    width_low, height_low = header[16], header[18]
    size_low, size_high = header[28:30]
    product = (width_low * height_low) & 0xFF
    seed = (width_low * width_low * height_low + header[0x5E]) & 0xFF
    combined = width_low | height_low
    diff = ((width_low - height_low) & 0xFF) * (
        (width_low + height_low + size_low) & 0xFF
    )
    high_product = (width_low * size_high) & 0xFF
    first = (-diff + high_product * size_high + product * combined + seed + 250) & 511
    second = (product * diff + combined * combined - high_product * seed + 250) & 511
    # 当 17 字节的间隔会读到另一个变动位置时，用 19 字节的间隔。
    step = 19 if abs(first - second) == 17 else 17
    if max(first, second) + step >= len(payload):
        raise ValueError("11H 数据过短")
    data = bytearray(payload)
    data[first] = payload[second] ^ payload[second + step]
    data[second] = payload[first] ^ payload[first + step]
    return bytes(data)


def ordinary_image(data: bytes) -> PageImage:
    with Image.open(io.BytesIO(data)) as image:
        if image.format not in ("JPEG", "PNG"):
            raise ValueError(f"不支持的页面图像 {image.format}")
        # 解码一次以检查文件完整性。对常见 JPEG 直接嵌入原始数据。
        image.load()
        if image.format == "JPEG" and image.mode in ("L", "RGB") and image.getexif().get(274, 1) == 1:
            space = "/DeviceGray" if image.mode == "L" else "/DeviceRGB"
            return PageImage(*image.size, space, 8, "/DCTDecode", data)

        image = ImageOps.exif_transpose(image)
        if "A" in image.getbands() or "transparency" in image.info:
            rgba = image.convert("RGBA")
            background = Image.new("RGB", image.size, "white")
            background.paste(rgba, mask=rgba.getchannel("A"))
            image = background
        image = image.convert("L" if image.mode in ("1", "L") else "RGB")
        space = "/DeviceGray" if image.mode == "L" else "/DeviceRGB"
        return PageImage(*image.size, space, 8, "/FlateDecode",
                         zlib.compress(image.tobytes(), level=3))


def page_order(entry: zipfile.ZipInfo) -> tuple[int, int]:
    stem = Path(entry.filename.replace("\\", "/")).stem
    match = PAGE_NAME.fullmatch(stem)
    if not match:
        raise ValueError(f"无法判断页面顺序：{stem}")
    prefix = (match[1] or "").lower()
    number = int(match[2])
    # cov001 是封面，其余 cov 页是封底。
    return (6 if prefix == "cov" and number > 1 else PAGE_GROUP[prefix], number)


def add_pdf_page(writer: PdfWriter, base: PageImage, overlays: list[Overlay]) -> None:
    scale = PDF_PAGE_WIDTH / base.width
    page = writer.add_blank_page(PDF_PAGE_WIDTH, base.height * scale)
    xobjects = DictionaryObject()
    commands = []
    layers = [(base, 0, 0, base.width, base.height), *overlays]
    for index, (image, left, top, right, bottom) in enumerate(layers):
        image_dict = {
            NameObject("/Type"): NameObject("/XObject"),
            NameObject("/Subtype"): NameObject("/Image"),
            NameObject("/Width"): NumberObject(image.width),
            NameObject("/Height"): NumberObject(image.height),
            NameObject("/ColorSpace"): NameObject(image.color_space),
            NameObject("/BitsPerComponent"): NumberObject(image.bits),
            NameObject("/Filter"): NameObject(image.encoding),
            "__streamdata__": image.data,
        }
        if image.bits == 1:
            image_dict[NameObject("/Decode")] = ArrayObject([NumberObject(1), NumberObject(0)])
        stream = StreamObject.initialize_from_dictionary(image_dict)
        name = NameObject(f"/Im{index}")
        xobjects[name] = writer._add_object(stream)
        commands.append(
            f"q {(right - left) * scale:.6f} 0 0 {(bottom - top) * scale:.6f} "
            f"{left * scale:.6f} {(base.height - bottom) * scale:.6f} cm {name} Do Q"
        )

    resources = page["/Resources"]
    resources[NameObject("/XObject")] = xobjects
    contents = DecodedStreamObject()
    contents.set_data("\n".join(commands).encode("ascii"))
    page[NameObject("/Contents")] = writer._add_object(contents)


def convert_book(source: Path, output: Path, decoder: PdgDecoder, overwrite: bool) -> int:
    writer = PdfWriter()
    writer.add_metadata({"/Title": source.stem})
    with zipfile.ZipFile(source) as archive:
        entries = [
            entry for entry in archive.infolist()
            if not entry.is_dir()
            and not Path(entry.filename).name.startswith("._")
            and Path(entry.filename).suffix.lower() in PAGE_SUFFIXES
        ]
        ordered = sorted(entries, key=page_order)
        if not ordered:
            raise ValueError("包内没有 PDG、JPEG 或 PNG 页面")
        if len({page_order(entry) for entry in ordered}) != len(ordered):
            raise ValueError("包内出现重复的页码")
        for entry in ordered:
            try:
                base, overlays = decoder.decode(archive.read(entry))
                add_pdf_page(writer, base, overlays)
            except (OSError, ValueError, RuntimeError, zipfile.BadZipFile) as error:
                raise ValueError(f"{Path(entry.filename).name} → {error}") from error

    # 整本成功后才发布文件，转换失败时不会留下半本 PDF。
    with tempfile.NamedTemporaryFile(dir=output.parent, prefix=".uvz-", delete=False) as file:
        temporary = Path(file.name)
        try:
            writer.write(file)
            file.close()
            if overwrite:
                temporary.replace(output)
            else:
                os.link(temporary, output)
        finally:
            temporary.unlink(missing_ok=True)
    return len(ordered)


def main() -> int:
    parser = argparse.ArgumentParser(description="按原扫描顺序将每个 UVZ 转成一份 PDF")
    parser.add_argument("input", type=Path, help="包含 UVZ 的目录，或单个 UVZ 文件")
    parser.add_argument("-o", "--output", type=Path, help="输出目录，默认为源目录下的 PDF")
    parser.add_argument("--overwrite", action="store_true", help="重新生成已有同名 PDF")
    options = parser.parse_args()
    source = options.input.expanduser()
    if source.is_dir():
        books = sorted(p for p in source.iterdir() if p.is_file() and p.suffix.lower() == ".uvz")
        source_dir = source
    elif source.is_file() and source.suffix.lower() == ".uvz":
        books = [source]
        source_dir = source.parent
    else:
        parser.error(f"找不到 UVZ 文件或目录：{source}")
    if not books:
        parser.error(f"目录内没有 UVZ 文件：{source}")

    output_dir = options.output.expanduser() if options.output else source_dir / "PDF"
    completed = skipped = failed = 0
    try:
        output_dir.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(prefix="uvz-pdg-") as build_dir:
            decoder = PdgDecoder(Path(build_dir))
            for book in books:
                output = output_dir / (book.stem + ".pdf")
                if output.exists() and not options.overwrite:
                    skipped += 1
                    print(f"已有 PDF，跳过 {book.name}", flush=True)
                    continue
                try:
                    count = convert_book(book, output, decoder, options.overwrite)
                except FileExistsError:
                    skipped += 1
                    print(f"已有 PDF，跳过 {book.name}", flush=True)
                except (OSError, ValueError, RuntimeError, zipfile.BadZipFile) as error:
                    failed += 1
                    print(f"转换失败 {book.name} → {error}", file=sys.stderr, flush=True)
                else:
                    completed += 1
                    print(f"已转换 {count:4d} 页  {output.name}", flush=True)
    except (OSError, ValueError) as error:
        parser.exit(1, f"{error}\n")

    print(f"完成 {completed} 本，跳过 {skipped} 本，失败 {failed} 本。输出目录 {output_dir}")
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(main())
