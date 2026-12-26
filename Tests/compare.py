#!/usr/bin/env python3
"""Compares GSPDFIcons renders with pdftocairo's.

compare.py RENDERS PDFDIR [--report DIR]

RENDERS holds what gspdficon-render wrote: <name>.rgba with premultiplied
RGBA. For each, pdftocairo renders PDFDIR/<name>.pdf at the same size, and
the two are compared on premultiplied values:

  mean   mean absolute difference of all channels, 0..255
  bad    share of pixels where a channel differs by more than 64

A file fails when mean > 2 or bad > 1%. Antialiasing differences stay far
below at 2x. pdftocairo can't read some damaged files; for those it renders
a copy whose cross references are rebuilt. With --report, DIR gets
ours | pdftocairo | difference as a PNG for every file that fails.
"""
import os
import re
import struct
import subprocess
import sys
import tempfile
import zlib


def read_png(path):
    data = open(path, 'rb').read()
    assert data[:8] == b'\x89PNG\r\n\x1a\n', path
    pos, idat, width = 8, b'', 0
    while pos < len(data):
        length, kind = struct.unpack('>I4s', data[pos:pos + 8])
        body = data[pos + 8:pos + 8 + length]
        pos += 12 + length
        if kind == b'IHDR':
            width, height, depth, color = struct.unpack('>IIBB', body[:10])
            assert depth == 8 and color in (2, 6), (path, depth, color)
            channels = 4 if color == 6 else 3
        elif kind == b'IDAT':
            idat += body
    raw = zlib.decompress(idat)
    stride = width * channels
    out = bytearray(width * height * 4)
    prev = bytearray(stride)
    for y in range(height):
        f = raw[y * (stride + 1)]
        line = bytearray(raw[y * (stride + 1) + 1:(y + 1) * (stride + 1)])
        for i in range(stride):
            a = line[i - channels] if i >= channels else 0
            b = prev[i]
            c = prev[i - channels] if i >= channels else 0
            if f == 1:
                line[i] = (line[i] + a) & 255
            elif f == 2:
                line[i] = (line[i] + b) & 255
            elif f == 3:
                line[i] = (line[i] + (a + b) // 2) & 255
            elif f == 4:
                p = a + b - c
                pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                line[i] = (line[i] + (a if pa <= pb and pa <= pc else b if pb <= pc else c)) & 255
        prev = line
        for x in range(width):
            r, g, bl = line[x * channels:x * channels + 3]
            al = line[x * channels + 3] if channels == 4 else 255
            o = (y * width + x) * 4
            # premultiply
            out[o] = (r * al + 127) // 255
            out[o + 1] = (g * al + 127) // 255
            out[o + 2] = (bl * al + 127) // 255
            out[o + 3] = al
    return width, height, out


def balanced(data, i):
    """The end of the << >> dictionary that starts at i."""
    depth, j = 0, i
    while j < len(data):
        if data[j:j + 2] == b'<<':
            depth += 1
            j += 2
        elif data[j:j + 2] == b'>>':
            depth -= 1
            j += 2
            if depth == 0:
                return j
        else:
            j += 1
    return j


def repair(data):
    """Rebuilds a damaged PDF's cross references and trailer, so that
    pdftocairo reads it: the objects as they are, a catalog that sits in
    the trailer made an object of its own."""
    objects = {}
    for m in re.finditer(rb'(?<![0-9])(\d+)\s+(\d+)\s+obj\b', data):
        start = m.start()
        end = data.find(b'endobj', m.end())
        stream = data.find(b'stream', m.end(), end if end >= 0 else len(data))
        if stream >= 0:
            end = data.find(b'endobj', data.find(b'endstream', stream))
        if end < 0:
            continue
        objects[int(m.group(1))] = data[m.end():end].strip()
    # Pages written inside a /Kids array become objects of their own.
    for number in list(objects):
        body = objects[number]
        k = body.find(b'/Kids')
        if k < 0:
            continue
        start = body.find(b'[', k)
        end, depth = start, 0
        while end < len(body):
            depth += {ord('['): 1, ord(']'): -1}.get(body[end], 0)
            if depth == 0:
                break
            end += 1
        kids = body[start + 1:end]
        if b'<<' not in kids:
            continue
        refs = []
        i = 0
        while i < len(kids):
            if kids[i:i + 2] == b'<<':
                j = balanced(kids, i)
                new = max(objects) + 1
                objects[new] = kids[i:j]
                refs.append(b'%d 0 R' % new)
                i = j
            elif kids[i:i + 1].isdigit():
                m = re.match(rb'(\d+\s+\d+\s+R)', kids[i:])
                refs.append(m.group(1))
                i += len(m.group(1))
            else:
                i += 1
        objects[number] = body[:start + 1] + b' '.join(refs) + body[end:]
    trailer = data[data.rfind(b'trailer'):]
    root = re.search(rb'/Root\s*(\d+\s+\d+\s+R)', trailer)
    if root:
        root = root.group(1)
    else:
        i = trailer.find(b'<<', trailer.find(b'/Root'))
        j = balanced(trailer, i)
        number = max(objects) + 1
        objects[number] = trailer[i:j]
        root = b'%d 0 R' % number
    out = bytearray(b'%PDF-1.4\n')
    offsets = {}
    for number in sorted(objects):
        offsets[number] = len(out)
        out += b'%d 0 obj\n' % number + objects[number] + b'\nendobj\n'
    size = max(objects) + 1
    xref = len(out)
    out += b'xref\n0 %d\n0000000000 65535 f \n' % size
    for number in range(1, size):
        if number in offsets:
            out += b'%010d 00000 n \n' % offsets[number]
        else:
            out += b'0000000000 65535 f \n'
    out += b'trailer\n<< /Size %d /Root ' % size + root + b' >>\nstartxref\n%d\n%%%%EOF\n' % xref
    return bytes(out)


def read_rgba(path):
    data = open(path, 'rb').read()
    width, height = struct.unpack('<II', data[:8])
    return width, height, bytearray(data[8:8 + width * height * 4])


def write_png(path, width, height, rgba):
    def chunk(kind, body):
        return struct.pack('>I', len(body)) + kind + body + struct.pack('>I', zlib.crc32(kind + body) & 0xffffffff)
    raw = b''.join(b'\x00' + bytes(rgba[y * width * 4:(y + 1) * width * 4]) for y in range(height))
    png = b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('>IIBBBBB', width, height, 8, 6, 0, 0, 0))
    png += chunk(b'IDAT', zlib.compress(raw, 9)) + chunk(b'IEND', b'')
    open(path, 'wb').write(png)


def unpremultiply_over_white(rgba):
    out = bytearray(len(rgba))
    for i in range(0, len(rgba), 4):
        a = rgba[i + 3]
        for k in range(3):
            out[i + k] = min(255, rgba[i + k] + 255 - a)
        out[i + 3] = 255
    return out


def main():
    args = sys.argv[1:]
    report = None
    if '--report' in args:
        i = args.index('--report')
        report = args[i + 1]
        del args[i:i + 2]
    renders, pdfdir = args
    names = sorted(n[:-5] for n in os.listdir(renders) if n.endswith('.rgba'))
    failures = []
    results = []
    with tempfile.TemporaryDirectory() as tmp:
        for name in names:
            w, h, ours = read_rgba(os.path.join(renders, name + '.rgba'))
            pdf = os.path.join(pdfdir, name + '.pdf')
            prefix = os.path.join(tmp, 'ref')
            reference = 'pdftocairo'
            done = subprocess.run(['pdftocairo', '-png', '-transp', '-singlefile',
                                   '-scale-to-x', str(w), '-scale-to-y', str(h),
                                   pdf, prefix],
                                  stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            if done.returncode != 0:
                # Poppler refuses some damaged files: render a repaired copy.
                reference = 'pdftocairo, repaired'
                fixed = os.path.join(tmp, 'fixed.pdf')
                open(fixed, 'wb').write(repair(open(pdf, 'rb').read()))
                subprocess.run(['pdftocairo', '-png', '-transp', '-singlefile',
                                '-scale-to-x', str(w), '-scale-to-y', str(h),
                                fixed, prefix],
                               check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            rw, rh, ref = read_png(prefix + '.png')
            if (rw, rh) != (w, h):
                results.append((name, 255.0, 1.0, 'size %dx%d vs %dx%d' % (w, h, rw, rh)))
                failures.append(name)
                continue
            total, bad = 0, 0
            diff = bytearray(len(ours))
            for p in range(0, len(ours), 4):
                worst = 0
                for k in range(4):
                    d = abs(ours[p + k] - ref[p + k])
                    total += d
                    worst = max(worst, d)
                if worst > 64:
                    bad += 1
                diff[p] = diff[p + 1] = diff[p + 2] = 255 - min(255, worst * 4)
                diff[p + 3] = 255
            mean = total / len(ours)
            share = bad / (w * h)
            failed = mean > 2 or share > 0.01
            results.append((name, mean, share, ('FAIL' if failed else 'ok') + ' ' + reference))
            if failed:
                failures.append(name)
                if report:
                    os.makedirs(report, exist_ok=True)
                    a = unpremultiply_over_white(ours)
                    b = unpremultiply_over_white(ref)
                    side = bytearray()
                    for y in range(h):
                        for part in (a, b, diff):
                            side += part[y * w * 4:(y + 1) * w * 4]
                    write_png(os.path.join(report, name + '.png'), 3 * w, h, side)
    for name, mean, share, status in sorted(results, key=lambda r: -r[1]):
        print('%-48s mean %6.2f  bad %6.2f%%  %s' % (name, mean, share * 100, status))
    print('%d files, %d failed' % (len(results), len(failures)))
    return 1 if failures else 0


if __name__ == '__main__':
    sys.exit(main())
