#!/usr/bin/env python3
"""将稻壳 xdf1/EBT 文档转为保留字形轮廓的 PDF。

用法：python3 tools/xdf_to_pdf.py 文件1.xdf [文件2.xdf ...] [-o 输出目录]
默认在源文件旁生成同名 PDF，已有文件须加 --overwrite 才会替换。

依赖 Python 3.10+、Java 17+、CairoSVG、pypdf 和 Cairo 动态库。
Python 依赖可安装到本项目的 .build/xdf-to-pdf/python 目录：
    python3 -m pip install --target .build/xdf-to-pdf/python CairoSVG pypdf
macOS 的 Cairo 动态库可通过 brew install cairo 安装。
首次使用会从官方 GitHub 下载固定版本 FFDec 并校验 SHA-256，后续离线使用。
可用 --ffdec-jar 指定已安装的 FFDec，需保留其配套 lib 目录。

转换流程为本地 XDF -> EBT/SWF -> SVG 字形轮廓 -> PDF。
FFDec 文档 https://github.com/jindrapetrik/jpexs-decompiler/wiki/Commandline-arguments
"""

import argparse
import hashlib
import io
import lzma
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import urllib.request
import xml.etree.ElementTree as ET
import zipfile
import zlib
from collections import defaultdict
from dataclasses import dataclass
from pathlib import Path

BUILD_DIR = Path(__file__).resolve().parent.parent / ".build" / "xdf-to-pdf"
FFDEC_VERSION = "26.6.0"
FFDEC_SHA256 = "91ca988d223ba111e0c73b70b2c4929e1d042083cae9c5be13bf605c5f5c2615"
FFDEC_URL = (
    "https://github.com/jindrapetrik/jpexs-decompiler/releases/download/"
    f"version{FFDEC_VERSION}/ffdec_{FFDEC_VERSION}.zip"
)
MAX_MEMBER_SIZE = 128 * 1024 * 1024
SHOW_FRAME = b"\x40\x00"
END_TAG = b"\x00\x00"


@dataclass(frozen=True)
class Page:
    number: int
    group: int
    width: int
    height: int
    fragment: str


def load_dependencies():
    local_packages = BUILD_DIR / "python"
    if local_packages.is_dir():
        sys.path.insert(0, str(local_packages))
    if sys.platform == "darwin":
        paths = ["/opt/homebrew/lib", "/usr/local/lib"]
        existing = os.environ.get("DYLD_FALLBACK_LIBRARY_PATH")
        if existing:
            paths.append(existing)
        os.environ["DYLD_FALLBACK_LIBRARY_PATH"] = os.pathsep.join(paths)
    try:
        import cairosvg
        from pypdf import PdfReader, PdfWriter
    except (ImportError, OSError) as error:
        raise ValueError(
            "缺少 PDF 转换依赖，请按脚本开头的说明安装 CairoSVG、pypdf 和 Cairo。"
            f"\n{error}"
        ) from error
    return cairosvg, PdfReader, PdfWriter


def get_ffdec(supplied: Path | None) -> Path:
    if supplied:
        jar = supplied.expanduser().resolve()
        if not jar.is_file():
            raise ValueError(f"找不到 FFDec：{jar}")
        return jar
    destination = BUILD_DIR / f"ffdec-{FFDEC_VERSION}"
    jar = destination / "ffdec.jar"
    if jar.is_file():
        return jar
    BUILD_DIR.mkdir(parents=True, exist_ok=True)
    print(f"正在下载 FFDec {FFDEC_VERSION}，之后可以离线运行。", flush=True)
    with tempfile.TemporaryDirectory(prefix="ffdec-", dir=BUILD_DIR) as work:
        archive = Path(work) / "ffdec.zip"
        checksum = hashlib.sha256()
        request = urllib.request.Request(FFDEC_URL, headers={"User-Agent": "MuTian-XDF/1.0"})
        with urllib.request.urlopen(request, timeout=60) as response, archive.open("wb") as file:
            while chunk := response.read(1024 * 1024):
                checksum.update(chunk)
                file.write(chunk)
        if checksum.hexdigest() != FFDEC_SHA256:
            raise ValueError("FFDec 下载文件的 SHA-256 校验失败")
        extracted = Path(work) / "runtime"
        with zipfile.ZipFile(archive) as bundle:
            bundle.extractall(extracted)
        if not (extracted / "ffdec.jar").is_file():
            raise ValueError("FFDec 安装包缺少 ffdec.jar")
        try:
            extracted.rename(destination)
        except OSError:
            if not jar.is_file():
                raise
    return jar


def read_archive(path: Path) -> dict[str, bytes]:
    data = path.read_bytes()
    if len(data) < 61 or data[:4] != b"xdf1" or data[8] != 1:
        raise ValueError("仅支持包含 EBT 页面的稻壳 xdf1 文档")
    count = struct.unpack_from("<I", data, 4)[0]
    offset = 57
    entries = []
    for _ in range(count):
        if offset + 24 > len(data):
            raise ValueError("XDF 文件索引被截断")
        length, packed_size, size, crc, _, _ = struct.unpack_from("<6I", data, offset)
        if length < 25 or offset + length > len(data) or size > MAX_MEMBER_SIZE:
            raise ValueError("XDF 文件索引长度无效")
        name_bytes = data[offset + 24:offset + length].rstrip(b"\0")
        try:
            name = name_bytes.decode("utf-8")
        except UnicodeDecodeError:
            name = name_bytes.decode("gb18030")
        entries.append((name.replace("\\", "/"), packed_size, size, crc))
        offset += length
    if offset + 4 > len(data):
        raise ValueError("XDF 缺少索引校验码")
    expected_crc = struct.unpack_from("<I", data, offset)[0]
    if zlib.crc32(data[:offset]) != expected_crc:
        raise ValueError("XDF 索引 CRC 校验失败")
    offset += 4
    members = {}
    for name, packed_size, size, expected_crc in entries:
        if not packed_size or offset + packed_size > len(data) or name in members:
            raise ValueError(f"XDF 成员重复或数据被截断：{name}")
        payload = data[offset:offset + packed_size]
        offset += packed_size
        if payload[0] == 0xFF:
            decoded = payload[1:]
        elif payload[0] == 1 and len(payload) >= 6:
            # XDF 存放 5 字节 LZMA 属性，再接原始 LZMA1 数据。
            props = payload[1]
            filters = [{
                "id": lzma.FILTER_LZMA1,
                "dict_size": int.from_bytes(payload[2:6], "little"),
                "lc": props % 9, "lp": props // 9 % 5, "pb": props // 45,
            }]
            decoder = lzma.LZMADecompressor(format=lzma.FORMAT_RAW, filters=filters)
            decoded = decoder.decompress(payload[6:], max_length=size + 1)
            if not decoder.eof or decoder.unused_data:
                raise ValueError(f"XDF LZMA 数据不完整：{name}")
        else:
            raise ValueError(f"不支持的 XDF 成员压缩方式：{name}")
        if len(decoded) != size or zlib.crc32(decoded) != expected_crc:
            raise ValueError(f"XDF 成员长度或 CRC 校验失败：{name}")
        members[name] = decoded
    if offset != len(data):
        raise ValueError("XDF 尾部存在无法识别的数据")
    return members


def document_pages(members: dict[str, bytes]) -> list[Page]:
    metadata = [data for name, data in members.items() if name.endswith("/docSrc.xml")]
    if len(metadata) != 1 or b"<!DOCTYPE" in metadata[0]:
        raise ValueError("缺少唯一的文档页码元数据")
    document = ET.fromstring(metadata[0])
    count = int(document.findtext("p_pagecount", "0"))
    pages = []
    for item in document.findall("./p_struct/p"):
        number = int(item.attrib["n"])
        group = int(item.findtext("e", "0"))
        fragment = f"{group}/{number}.ebt"
        if fragment not in members or len(members[fragment]) != int(item.findtext("l", "0")):
            raise ValueError(f"第 {number} 页 EBT 数据缺失或长度不符")
        pages.append(Page(number, group, int(item.findtext("w", "0")),
                          int(item.findtext("h", "0")), fragment))
    pages.sort(key=lambda page: page.number)
    if not count or [page.number for page in pages] != list(range(1, count + 1)):
        raise ValueError("XDF 实际页码与声明页数不一致")
    if any(page.width <= 0 or page.height <= 0 for page in pages):
        raise ValueError("XDF 页面尺寸无效")
    return pages


def unpack_ebt(data: bytes, header: bool = False) -> bytes:
    offset = 40 if header else 32
    if len(data) <= offset or (header and not data.startswith(b"YBD")):
        raise ValueError("无效的 EBT 文件头")
    decoder = zlib.decompressobj()
    result = decoder.decompress(data[offset:], MAX_MEMBER_SIZE + 1)
    if not decoder.eof or decoder.unused_data or len(result) > MAX_MEMBER_SIZE:
        raise ValueError("EBT 压缩数据不完整或超出大小限制")
    return result


def swf_tags(data: bytes):
    offset = 0
    while offset < len(data):
        if offset + 2 > len(data):
            raise ValueError("SWF 标签被截断")
        tag = struct.unpack_from("<H", data, offset)[0]
        offset += 2
        code, size = tag >> 6, tag & 63
        if size == 63:
            if offset + 4 > len(data):
                raise ValueError("SWF 标签长度被截断")
            size = struct.unpack_from("<I", data, offset)[0]
            offset += 4
        if offset + size > len(data):
            raise ValueError("SWF 标签数据被截断")
        yield code, data[offset:offset + size]
        offset += size


def swf_tag(code: int, payload: bytes) -> bytes:
    return struct.pack("<HI", (code << 6) | 63, len(payload)) + payload


def normalize_timeline(data: bytes) -> tuple[bytes, int]:
    # EBT 静态 sprite 的帧数为零，且常省略 ShowFrame。补齐后交给标准 SWF 渲染器。
    output = bytearray()
    frames = 0
    for code, payload in swf_tags(data):
        if code == 0:
            continue
        if code == 39:
            if len(payload) < 4:
                raise ValueError("SWF sprite 头被截断")
            nested, count = normalize_timeline(payload[4:])
            payload = payload[:2] + struct.pack("<H", count) + nested + END_TAG
        if code == 1:
            frames += 1
        output += swf_tag(code, payload)
    if not frames:
        output += SHOW_FRAME
        frames = 1
    return bytes(output), frames


def make_swf(members: dict[str, bytes], pages: list[Page]) -> bytes:
    header = unpack_ebt(members[f"{pages[0].group}/h.ebt"], header=True)
    if not header.startswith(b"FWS") or len(header) < 12:
        raise ValueError("EBT 公共资源不是未压缩 SWF")
    rect_size = (5 + 4 * (header[8] >> 3) + 7) // 8
    frame_count_offset = 8 + rect_size + 2
    if frame_count_offset + 2 > len(header):
        raise ValueError("SWF 页面头被截断")
    output = bytearray(header[:frame_count_offset] + struct.pack("<H", len(pages)))
    output += b"".join(swf_tag(code, payload)
                       for code, payload in swf_tags(header[frame_count_offset + 2:])
                       if code != 0)
    for page in pages:
        if (page.width, page.height) != (pages[0].width, pages[0].height):
            raise ValueError("同一 EBT 分组内页面尺寸不同，暂不支持")
        timeline, frames = normalize_timeline(unpack_ebt(members[page.fragment]))
        if frames != 1:
            raise ValueError(f"第 {page.number} 页包含多帧动画，暂不支持")
        output += timeline
        # 每页可能使用不同的主时间轴深度，须逐一清掉本页放置的对象。
        for code, payload in swf_tags(timeline):
            if code == 26:
                output += swf_tag(28, payload[1:3])
    output += END_TAG
    struct.pack_into("<I", output, 4, len(output))
    return bytes(output)


def convert(source: Path, output: Path, jar: Path, dependencies, overwrite: bool) -> int:
    cairosvg, PdfReader, PdfWriter = dependencies
    members = read_archive(source)
    pages = document_pages(members)
    groups = defaultdict(list)
    for page in pages:
        groups[page.group].append(page)
    writer = PdfWriter()
    converted = {}
    with tempfile.TemporaryDirectory(prefix="xdf-to-pdf-") as work:
        work = Path(work)
        for group, group_pages in groups.items():
            swf = work / f"group-{group}.swf"
            swf.write_bytes(make_swf(members, group_pages))
            svg_dir = work / f"svg-{group}"
            command = [
                "java", "-Djava.awt.headless=true", f"-Duser.home={work / 'java-home'}",
                "-jar", str(jar), "-onerror", "abort", "-format", "frame:svg",
                "-export", "frame", str(svg_dir), str(swf),
            ]
            result = subprocess.run(command, capture_output=True, text=True, timeout=300)
            if result.returncode or len(list(svg_dir.glob("*.svg"))) != len(group_pages):
                raise ValueError(f"FFDec 页面导出失败\n{result.stdout}\n{result.stderr}")
            for index, page in enumerate(group_pages, start=1):
                svg = svg_dir / f"{index}.svg"
                data = cairosvg.svg2pdf(url=str(svg), dpi=72)
                reader = PdfReader(io.BytesIO(data), strict=True)
                if len(reader.pages) != 1:
                    raise ValueError(f"第 {page.number} 页转换后页数无效")
                converted[page.number] = reader.pages[0]
                print(f"  {source.name}  {page.number}/{len(pages)} 页", flush=True)
        for page in pages:
            converted_page = converted[page.number]
            if (abs(float(converted_page.mediabox.width) - page.width) > 0.1
                    or abs(float(converted_page.mediabox.height) - page.height) > 0.1):
                raise ValueError(f"第 {page.number} 页的 PDF 尺寸与元数据不符")
            writer.add_page(converted_page)
        writer.add_metadata({"/Title": source.stem, "/Creator": "MuTian XDF to PDF"})
        output.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.NamedTemporaryFile(dir=output.parent, prefix=".xdf-", delete=False) as file:
            candidate = Path(file.name)
            try:
                writer.write(file)
                file.close()
                if overwrite:
                    candidate.replace(output)
                else:
                    os.link(candidate, output)
            finally:
                candidate.unlink(missing_ok=True)
    return len(pages)


def main() -> int:
    parser = argparse.ArgumentParser(description="将稻壳 XDF 转为保留字形轮廓的 PDF")
    parser.add_argument("inputs", nargs="+", type=Path, help="一个或多个 .xdf 文件")
    parser.add_argument("-o", "--output-dir", type=Path, help="输出目录，默认为源文件所在目录")
    parser.add_argument("--ffdec-jar", type=Path, help="已安装的 ffdec.jar 路径")
    parser.add_argument("--overwrite", action="store_true", help="替换已有同名 PDF")
    options = parser.parse_args()
    failed = 0
    try:
        dependencies = load_dependencies()
        if not shutil.which("java"):
            raise ValueError("找不到 Java，请先安装 Java 17 或更高版本")
        jar = get_ffdec(options.ffdec_jar)
        for source in options.inputs:
            source = source.expanduser().resolve()
            output = source.with_suffix(".pdf")
            if options.output_dir:
                output = options.output_dir.expanduser().resolve() / output.name
            try:
                if source.suffix.lower() != ".xdf" or not source.is_file():
                    raise ValueError(f"找不到 XDF 文件：{source}")
                if output.exists() and not options.overwrite:
                    raise ValueError(f"PDF 已存在，请用 --overwrite 重新生成：{output}")
                count = convert(source, output, jar, dependencies, options.overwrite)
                print(f"已完成 {count} 页 → {output}", flush=True)
            except (OSError, ValueError, KeyError, ET.ParseError, lzma.LZMAError,
                    zlib.error, subprocess.SubprocessError) as error:
                failed += 1
                print(f"转换失败 {source.name} → {error}", file=sys.stderr, flush=True)
    except (OSError, ValueError) as error:
        parser.exit(1, f"{error}\n")
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(main())
