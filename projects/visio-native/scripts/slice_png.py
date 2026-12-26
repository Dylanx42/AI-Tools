#!/usr/bin/env python3
"""按 VSDX 形状或重叠网格规划 PNG 切片，实际裁剪使用 macOS 原生 sips。"""
import argparse
from contextlib import contextmanager, ExitStack
import json
import math
import os
from pathlib import Path
import posixpath
import re
import secrets
import shutil
import stat
import struct
import subprocess
import sys
import unicodedata
import xml.etree.ElementTree as ET
import zipfile

V = '{http://schemas.microsoft.com/office/visio/2012/main}'
R = '{http://schemas.openxmlformats.org/officeDocument/2006/relationships}'
PNG_MAGIC = b'\x89PNG\r\n\x1a\n'


def emit(value):
    print(json.dumps(value, ensure_ascii=True, separators=(',', ':')))


def _verify_input(current, expected, label='PNG', *, handle=False):
    # Windows 下同一对象的路径与句柄可能返回不同 ctime。保留路径间复核，
    # 句柄仍须逐项比对设备、文件号、大小、修改时间与链接数。
    compare_ctime = not (handle and sys.platform == 'win32')
    if (not current or not stat.S_ISREG(current.st_mode) or current.st_nlink != 1
            or not os.path.samestat(current, expected) or current.st_size != expected.st_size
            or current.st_mtime_ns != expected.st_mtime_ns
            or (compare_ctime and current.st_ctime_ns != expected.st_ctime_ns)):
        raise ValueError(f'{label} 身份变化、内容变化或存在链接，停止操作')


@contextmanager
def _open_source(path, expected, label='PNG'):
    flags = os.O_RDONLY | getattr(os, 'O_BINARY', 0) | getattr(os, 'O_NONBLOCK', 0)
    flags |= getattr(os, 'O_NOFOLLOW_ANY', getattr(os, 'O_NOFOLLOW', 0))
    with os.fdopen(os.open(path, flags), 'rb') as source:
        _verify_input(os.fstat(source.fileno()), expected, label, handle=True)
        yield source
        _verify_input(os.fstat(source.fileno()), expected, label, handle=True)
        _verify_input(_check_source(path), expected, label)


def png_dimensions(png_path: Path, expected=None):
    with _open_source(png_path, expected or _check_source(png_path)) as fh:
        return _png_dimensions(fh.read(24), png_path)


def _png_dimensions(header, png_path):
    if len(header) < 24 or header[:8] != PNG_MAGIC or header[12:16] != b'IHDR':
        raise ValueError(f'无效的 PNG 文件：{png_path}')
    width, height = struct.unpack('>II', header[16:24])
    if width <= 0 or height <= 0:
        raise ValueError(f'PNG 尺寸无效：{png_path}（{width}×{height}）')
    return width, height


def cell_value(shape_el: ET.Element, cell_name: str, ns: str = V) -> str | None:
    """读取 Visio <Cell> 值：优先返回非空 V，否则回退到有效公式 F（忽略占位符）。"""
    for cell in shape_el.findall(ns + 'Cell'):
        if cell.get('N') != cell_name:
            continue
        val = cell.get('V')
        if val not in (None, ''):
            return val
        formula = cell.get('F')
        if formula not in (None, '', 'No Formula', 'Inh'):
            return formula
    return None


def is_one_d_connector(shape_el: ET.Element, ns: str = V) -> bool:
    """识别 Visio 1-D 连接线：优先检查 BeginX/EndX 单元格，并兼容 OneD 与 ObjType 属性。"""
    if cell_value(shape_el, 'BeginX', ns) is not None and cell_value(shape_el, 'EndX', ns) is not None:
        return True
    if shape_el.get('OneD') == '1' or cell_value(shape_el, 'OneD', ns) == '1':
        return True
    return cell_value(shape_el, 'ObjType', ns) == '2'


def _safe_filename(name: str) -> str:
    cleaned = re.sub(r'[<>:"/\\|?*\s]+', '_', name.strip())
    return cleaned.strip('_') or 'slice'


def _filename_key(name: str) -> str:
    return unicodedata.normalize('NFC', name.casefold())


def _page_shapes(root):
    """只返回页面直属形状。子形状的局部坐标不能直接用于裁剪。"""
    for shape in root.findall(f'{V}Shapes/{V}Shape'):
        ident = shape.get('ID', '')
        group = shape.find(f'{V}Shapes/{V}Shape') is not None
        if group:
            print(f'警告：组 ID={ident} 的局部坐标变换暂不支持，已跳过组内形状。', file=sys.stderr)
        try:
            x, y, w, h = (float(cell_value(shape, k)) for k in ('PinX', 'PinY', 'Width', 'Height'))
            if any(float(cell_value(shape, k) or 0) for k in ('Angle', 'FlipX', 'FlipY')):
                raise ValueError
            left = x - float(cell_value(shape, 'LocPinX') or w / 2)
            bottom = y - float(cell_value(shape, 'LocPinY') or h / 2)
            if not all(map(math.isfinite, (left, bottom, w, h))):
                raise ValueError
        except (TypeError, ValueError):
            print(f'警告：形状 ID={ident} 坐标缺失或变换不支持，已跳过。', file=sys.stderr)
            continue
        t = shape.find(V + 'Text')
        yield {
            'id': ident, 'group': group,
            'name': shape.get('NameU') or shape.get('Name') or '',
            'text': ''.join(t.itertext()).strip() if t is not None else '',
            'left': left, 'bottom': bottom, 'width': w, 'height': h,
        }


def load_vsdx_page(vsdx_path: Path, page_name: str, expected=None):
    identity = expected or _check_source(vsdx_path)
    with _open_source(vsdx_path, identity, 'VSDX') as stream, zipfile.ZipFile(stream) as zf:
        rels = ET.fromstring(zf.read('visio/pages/_rels/pages.xml.rels'))
        targets = {}
        for r in rels:
            raw_t = r.get('Target') or ''
            if raw_t.startswith('/'):
                targets[r.get('Id')] = posixpath.normpath(raw_t.lstrip('/'))
            else:
                targets[r.get('Id')] = posixpath.normpath(posixpath.join('visio/pages', raw_t))
        target_page = None
        for p in ET.fromstring(zf.read('visio/pages/pages.xml')):
            if p.tag != V + 'Page':
                continue
            if p.get('Name') == page_name or p.get('NameU') == page_name:
                target_page = p
                break
        if target_page is None:
            raise ValueError(f'Page not found in VSDX: {page_name}')

        ps = target_page.find(V + 'PageSheet')
        raw_w = cell_value(ps, 'PageWidth', V) if ps is not None else None
        raw_h = cell_value(ps, 'PageHeight', V) if ps is not None else None
        try:
            if raw_w is None or raw_h is None:
                raise ValueError('missing PageWidth/PageHeight')
            page_w = float(raw_w)
            page_h = float(raw_h)
        except ValueError as exc:
            raise ValueError(f'PageSheet missing valid PageWidth/PageHeight for {page_name}') from exc
        if not math.isfinite(page_w) or not math.isfinite(page_h):
            raise ValueError('PageWidth/PageHeight 必须是有限数值')
        if page_w <= 0 or page_h <= 0:
            raise ValueError(f'Non-positive page dimensions for {page_name}: {page_w}x{page_h}')

        rid = target_page.find(V + 'Rel').get(R + 'id')
        root = ET.fromstring(zf.read(targets[rid]))
        return page_w, page_h, list(_page_shapes(root))


def _run_sips(png: Path, work: Path, name: str, options, label, original: Path):
    try:
        subprocess.run(
            ['/usr/bin/sips', *options, str(png.absolute()), '--out', name],
            cwd=work, env={**os.environ, 'TMPDIR': str(work)},
            check=True, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
            text=True, errors='replace',
        )
    except subprocess.CalledProcessError as exc:
        detail = (exc.stderr or '')[:1024]
        if isinstance(detail, bytes):
            detail = detail.decode('utf-8', errors='replace')
        for path in (png.absolute(), original.absolute(), work):
            detail = detail.replace(str(path), '<路径>')
        detail = ''.join(c if c.isprintable() else ' ' for c in detail)
        detail = ' '.join(detail.split())[:240]
        raise ValueError(f'{label} 处理失败（sips {exc.returncode}）：{detail}') from exc


def _entry(path, directory=None):
    """保留失效链接，只有确实不存在才按空位处理。"""
    try:
        return os.stat(path, dir_fd=directory, follow_symlinks=False)
    except FileNotFoundError:
        return None


def _check_path(path: Path):
    if '..' in path.parts or any(part.casefold() == '.git' for part in path.absolute().parts):
        raise ValueError(f'路径不能包含 .. 或 .git：{path}')
    path = path.absolute()
    for part in (*reversed(path.parents), path):
        info = _entry(part)
        if info is None:
            break
        if (stat.S_ISLNK(info.st_mode) or
                getattr(info, 'st_file_attributes', 0) & stat.FILE_ATTRIBUTE_REPARSE_POINT):
            raise ValueError(f'路径不能经过链接或联接点：{part}')
        if part != path and not stat.S_ISDIR(info.st_mode):
            raise ValueError(f'路径经过非目录：{part}')
    return info


def _check_source(path: Path):
    info = _check_path(path)
    if not info or not stat.S_ISREG(info.st_mode):
        raise ValueError(f'输入必须是已存在的普通文件：{path}')
    return info


def _check_output_dir(out: Path, sources=()):
    info = _check_path(out)
    resolved = out.resolve()
    home = Path.home().resolve()
    if (resolved == resolved.parent or resolved == home
            or (info and home.exists() and os.path.samestat(info, home.stat()))
            or (info and (not stat.S_ISDIR(info.st_mode) or _entry(out / '.git')))):
        raise ValueError(f'请使用独立的切片输出目录：{out}')
    for source in sources:
        src = source.resolve(strict=True)
        if (resolved == src or resolved in src.parents or src in resolved.parents
                or (info and any(os.path.samestat(info, parent.stat()) for parent in src.parents))):
            raise ValueError(f'切片输出目录与输入文件路径重叠：{out}')
    return info


@contextmanager
def _output_fd(out: Path, expected):
    """逐级打开或新建目录，父目录改名后仍只在原目录描述符下操作。"""
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    path = out.absolute()
    fd = os.open(path.anchor, flags)
    try:
        for part in path.parts[1:]:
            try:
                child = os.open(part, flags, dir_fd=fd)
            except FileNotFoundError:
                os.mkdir(part, 0o700, dir_fd=fd)
                child = os.open(part, flags, dir_fd=fd)
            os.close(fd)
            fd = child
        if expected and not os.path.samestat(expected, os.fstat(fd)):
            raise ValueError('切片输出目录已被替换')
        yield fd
    finally:
        os.close(fd)


def _verify_entry(directory, name, expected):
    current = _entry(name, directory)
    if not current or not os.path.samestat(current, expected):
        raise ValueError(f'对象身份变化，停止操作：{name}')


@contextmanager
def _crop_directory(out, directory):
    # Darwin 的 _CS_DARWIN_USER_TEMP_DIR。禁止回退到环境变量、共享目录或输出目录。
    raw = os.confstr(65537)
    if not raw or not os.path.isabs(raw):
        raise ValueError('无法确定系统私有临时目录')
    work = Path(raw)
    if work.is_relative_to('/var'):
        work = Path('/private') / work.relative_to('/')
    info = _check_path(work)
    if (not info or not stat.S_ISDIR(info.st_mode) or info.st_uid != os.geteuid()
            or info.st_mode & 0o077 or work.is_relative_to(out.absolute())
            or os.path.samestat(info, os.fstat(directory))):
        raise ValueError('需要独立的系统私有临时目录')
    fd = os.open(work, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        _verify_entry(fd, '.', info)
        yield work, fd
    finally:
        os.close(fd)


def _check_open_dir(out, directory):
    current = _check_path(out)
    if not current or not os.path.samestat(current, os.fstat(directory)) or _entry('.git', directory):
        raise ValueError('切片输出目录已变化或含 .git')


@contextmanager
def _png_snapshot(work_fd, path, expected):
    """只复制预检时的字节数，源文件持续增长时也能及时停止。"""
    name = '.slice-source-' + secrets.token_hex(16) + '.png'
    flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW
    fd = os.open(name, flags, 0o600, dir_fd=work_fd)
    with os.fdopen(fd, 'wb') as snapshot:
        identity = os.fstat(fd)
        try:
            _verify_input(_entry(name, work_fd), identity)
            with _open_source(path, expected) as source:
                remaining = expected.st_size
                while remaining:
                    block = source.read(min(remaining, 1024 * 1024))
                    if not block:
                        raise ValueError('PNG 复制期间大小变化')
                    snapshot.write(block)
                    remaining -= len(block)
                snapshot.flush()
            copied = os.fstat(fd)
            if copied.st_size != expected.st_size:
                raise ValueError('PNG 副本大小不符')
            _verify_input(_entry(name, work_fd), copied)
            yield name, copied
        finally:
            _verify_entry(work_fd, name, identity)
            os.unlink(name, dir_fd=work_fd)


@contextmanager
def _sips_file(work, work_fd, original, png, png_info, label, width, height, offset=None):
    options = ['--padToHeightWidth' if offset is None else '--cropToHeightWidth', str(height), str(width)]
    if offset is not None:
        options.extend(['--cropOffset', str(offset[1]), str(offset[0])])
    name = '.slice-' + secrets.token_hex(16) + '.png'
    _verify_entry(None, work, os.fstat(work_fd))
    if _entry(name, work_fd):
        raise FileExistsError('临时文件名已被占用')
    # sips 会替换预建文件。调用失败或首次校验失败时不能认领、删除同名对象。
    _verify_input(_entry(png, work_fd), png_info)
    _run_sips(work / png, work, name, options, label, original)
    _verify_input(_entry(png, work_fd), png_info)
    fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=work_fd)
    with os.fdopen(fd, 'rb') as cropped:
        identity = os.fstat(fd)
        if not stat.S_ISREG(identity.st_mode) or identity.st_nlink != 1 or identity.st_uid != os.geteuid():
            raise ValueError(f'{label} 临时文件异常')
        _verify_entry(work_fd, name, identity)
        size = _png_dimensions(cropped.read(24), label)
        cropped.seek(-12, os.SEEK_END)
        if size != (width, height) or cropped.read(12) != b'\0\0\0\0IEND\xaeB\x60\x82':
            raise ValueError(f'{label} 尺寸不符或文件不完整')
        cropped.seek(0)
        try:
            yield name, cropped, identity
        finally:
            _verify_entry(work_fd, name, identity)
            os.unlink(name, dir_fd=work_fd)


def _publish_slice(cropped, source_info, out, directory, target):
    # sips 工作区可能在另一卷。仅在输出目录内建立硬链接，正式名从不用于写入。
    name = '.slice-' + secrets.token_hex(16) + '.tmp'
    flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW
    fd = os.open(name, flags, 0o600, dir_fd=directory)
    with os.fdopen(fd, 'wb') as dest:
        identity = os.fstat(fd)
        cleanup_error = None
        try:
            _verify_entry(directory, name, identity)
            if not stat.S_ISREG(identity.st_mode) or identity.st_nlink != 1:
                raise ValueError(f'切片临时文件异常：{name}')
            shutil.copyfileobj(cropped, dest)
            dest.flush()
            os.fsync(fd)
            _check_open_dir(out, directory)
            written = os.fstat(fd)
            if written.st_size != source_info.st_size or written.st_nlink != 1:
                raise ValueError(f'切片大小或链接数异常：{target}')
            _verify_entry(directory, name, identity)
            try:
                os.link(name, target, src_dir_fd=directory, dst_dir_fd=directory, follow_symlinks=False)
            except FileExistsError as exc:
                raise FileExistsError(f'切片目标已存在，拒绝覆盖：{target}') from exc
            except (OSError, NotImplementedError) as exc:
                raise OSError(f'无法通过硬链接原子发布切片 {target}，已停止：{exc}') from exc
        finally:
            # 描述符仍打开，防止 inode 被复用。只清理本次创建的临时名。
            try:
                _verify_entry(directory, name, identity)
                os.unlink(name, dir_fd=directory)
            except (OSError, ValueError) as exc:
                # 保留原始发布异常。链接成功时，即使清理失败也要同步目录。
                cleanup_error = exc
        os.fsync(directory)
        _verify_entry(directory, target, identity)
        if cleanup_error is not None:
            raise cleanup_error


def _write_slices(args, slices, image_size):
    """整批预检，裁剪后只新建文件，避免覆盖原图或并发生成的切片。"""
    sources = [args.png, args.vsdx] if hasattr(args, 'vsdx') else [args.png]
    if hasattr(args, 'vsdx_info'):
        _verify_input(_check_source(args.vsdx), args.vsdx_info, 'VSDX')
    expected = _check_output_dir(args.out, sources)
    for item in slices:
        if Path(item['file']).parent != args.out:
            raise ValueError('切片目标必须位于指定输出目录内')
        if expected and _entry(item['file']):
            raise FileExistsError(f'切片目标已存在，拒绝覆盖：{item["file"]}')
    if args.dry_run or not slices:
        _verify_input(_check_source(args.png), args.png_info)
        return
    if sys.platform != 'darwin':
        raise ValueError('实际裁剪仅支持 macOS 原生 sips，其他平台请使用 --dry-run')
    with _output_fd(args.out, expected) as directory:
        _check_open_dir(args.out, directory)
        for item in slices:
            if _entry(Path(item['file']).name, directory):
                raise FileExistsError(f'切片目标已存在，拒绝覆盖：{item["file"]}')
        with _crop_directory(args.out, directory) as (work, work_fd), ExitStack() as stack:
            png, png_info = stack.enter_context(_png_snapshot(work_fd, args.png, args.png_info))
            width, height = image_size
            # sips 在 (0, 0) 会居中，某些左边界偏移还会原样返回整图。
            # 需要裁左边界时整批只扩边一次，使两个偏移均为正。
            pad = int(any(s['x'] == 0 and (s['width'], s['height']) != (width, height) for s in slices))
            if pad:
                png, _, png_info = stack.enter_context(
                    _sips_file(work, work_fd, args.png, png, png_info, '切片扩边', width + 2, height + 2))
            for item in slices:
                _check_open_dir(args.out, directory)
                target = Path(item['file']).name
                offset = item['x'] + pad, item['y'] + pad
                with _sips_file(work, work_fd, args.png, png, png_info, f'切片 {target}',
                                item['width'], item['height'], offset) as (name, cropped, info):
                    _check_open_dir(args.out, directory)
                    _verify_entry(work_fd, name, info)
                    _publish_slice(cropped, info, args.out, directory, target)
                    _check_open_dir(args.out, directory)


def _snap_px(px):
    nearest = round(px)
    return nearest if abs(px - nearest) < 1e-8 else px


def _pixel_span(start, length, pad, page, pixels):
    def scale(value):
        return _snap_px(min(page, max(0, value)) / page * pixels)

    low = scale(start - pad)
    high = scale(start + length + pad)
    if high <= low:
        return None
    low = math.floor(low)
    return low, math.ceil(high) - low


def crop_shapes(args):
    if not math.isfinite(args.pad_inches) or args.pad_inches < 0:
        raise ValueError('--pad-inches 必须是有限非负数')
    if args.limit < 0:
        raise ValueError('--limit 不能为负数')
    img_w, img_h = png_dimensions(args.png, args.png_info)
    page_w, page_h, shapes = load_vsdx_page(args.vsdx, args.page, args.vsdx_info)
    pattern = re.compile(args.match, re.IGNORECASE) if args.match else None

    selected = []
    for item in shapes:
        if pattern is not None:
            if not (pattern.search(item['name']) or pattern.search(item['text'])):
                continue
        elif not (item['name'] or item['text'] or item['group']):
            continue
        # 在选取前 N 个对象前裁去页外范围，避免虚假的一像素边条占用名额。
        top_in = page_h - item['bottom'] - item['height']
        horizontal = _pixel_span(item['left'], item['width'], args.pad_inches, page_w, img_w)
        vertical = _pixel_span(top_in, item['height'], args.pad_inches, page_h, img_h)
        if horizontal is None or vertical is None:
            print(f"警告：形状 ID={item['id']} 扩边后仍在页面外，已跳过。", file=sys.stderr)
            continue
        selected.append((item, horizontal, vertical))

    results = []
    used_names = set()
    for item, (left, crop_w), (top, crop_h) in selected[:args.limit]:
        stem = _safe_filename(item['name'] or item['text'] or f'shape_{item["id"]}')
        candidate = stem
        idx = 1
        while _filename_key(candidate) in used_names:
            idx += 1
            candidate = f'{stem}_{idx}'
        used_names.add(_filename_key(candidate))
        out_file = args.out / f'{candidate}.png'
        results.append({
            'id': item['id'],
            'name': item['name'],
            'text': item['text'][:120],
            'x': left,
            'y': top,
            'width': crop_w,
            'height': crop_h,
            'file': str(out_file),
        })

    _write_slices(args, results, (img_w, img_h))
    emit({
        'mode': 'shapes',
        'dry_run': args.dry_run,
        'image_size': [img_w, img_h],
        'page_size_in': [page_w, page_h],
        'matched': len(selected),
        'slices': results,
    })
    return 0


def crop_grid(args):
    if args.cols < 1 or args.rows < 1:
        raise ValueError('--cols and --rows must be >= 1')
    if not (0.0 <= args.overlap < 0.5):
        raise ValueError('--overlap must be in [0.0, 0.5)')

    img_w, img_h = png_dimensions(args.png, args.png_info)
    base_w = img_w / args.cols
    base_h = img_h / args.rows
    pad_x = base_w * args.overlap
    pad_y = base_h * args.overlap

    tiles = []
    for r in range(args.rows):
        for c in range(args.cols):
            left = max(0, math.floor(_snap_px(c * base_w - pad_x)))
            right = min(img_w, math.ceil(_snap_px((c + 1) * base_w + pad_x)))
            top = max(0, math.floor(_snap_px(r * base_h - pad_y)))
            bottom = min(img_h, math.ceil(_snap_px((r + 1) * base_h + pad_y)))
            crop_w = max(1, right - left)
            crop_h = max(1, bottom - top)
            out_file = args.out / f'r{r + 1}_c{c + 1}.png'
            tiles.append({
                'row': r + 1,
                'col': c + 1,
                'x': left,
                'y': top,
                'width': crop_w,
                'height': crop_h,
                'file': str(out_file),
            })

    _write_slices(args, tiles, (img_w, img_h))
    emit({
        'mode': 'grid',
        'dry_run': args.dry_run,
        'image_size': [img_w, img_h],
        'cols': args.cols,
        'rows': args.rows,
        'overlap': args.overlap,
        'slices': tiles,
    })
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest='command', required=True)

    p_shapes = sub.add_parser('shapes', help='Crop PNG regions around matched VSDX shapes')
    p_shapes.add_argument('--vsdx', type=Path, required=True)
    p_shapes.add_argument('--page', required=True)
    p_shapes.add_argument('--png', type=Path, required=True)
    p_shapes.add_argument('--out', type=Path, required=True)
    p_shapes.add_argument('--match')
    p_shapes.add_argument('--pad-inches', type=float, default=0.8)
    p_shapes.add_argument('--limit', type=int, default=20)
    p_shapes.add_argument('--dry-run', action='store_true')

    p_grid = sub.add_parser('grid', help='Split PNG into an overlapping grid of tiles')
    p_grid.add_argument('--png', type=Path, required=True)
    p_grid.add_argument('--out', type=Path, required=True)
    p_grid.add_argument('--cols', type=int, default=3)
    p_grid.add_argument('--rows', type=int, default=2)
    p_grid.add_argument('--overlap', type=float, default=0.15)
    p_grid.add_argument('--dry-run', action='store_true')

    args = parser.parse_args()
    args.png_info = _check_source(args.png)
    if args.command == 'shapes':
        args.vsdx_info = _check_source(args.vsdx)
        return crop_shapes(args)
    return crop_grid(args)


if __name__ == '__main__':
    try:
        raise SystemExit(main())
    except (OSError, ValueError, KeyError, zipfile.BadZipFile, ET.ParseError, subprocess.SubprocessError) as exc:
        print(str(exc), file=sys.stderr)
        raise SystemExit(1)
