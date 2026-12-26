#!/usr/bin/env python3
"""Writes the sample PDFs in this folder: icons drawn for these tests, with
the structures and features of the icons GSPDFIcons was written for.

  template.pdf  a gray icon in the layout of a common icon template, which
                is not valid PDF: the page is written inside /Kids, the
                catalog inside the trailer, and /Size is one short. poppler
                refuses it; Ghostscript and GSPDFIcons read it.
  cmyk.pdf      DeviceCMYK fills and strokes, a Separation colour with a
                PostScript calculator tint transform, axial and radial
                shadings with and without Extend, and constant alpha.
  images.pdf    PDF 1.5 with an object stream and a cross-reference stream:
                an ICCBased (matrix/TRC) RGB image with a PNG predictor and a
                soft mask, a stencil mask, an inline image, a luminosity soft
                mask and a transparency group.

Run it with python3 -I from anywhere; it only needs zlib.
"""
import math
import os
import struct
import zlib

HERE = os.path.dirname(os.path.abspath(__file__))
K = 0.5523  # control point distance of a quarter circle


def circle(x, y, r):
    k = r * K
    return ('%g %g m %g %g %g %g %g %g c %g %g %g %g %g %g c '
            '%g %g %g %g %g %g c %g %g %g %g %g %g c h\n') % (
        x + r, y,
        x + r, y + k, x + k, y + r, x, y + r,
        x - k, y + r, x - r, y + k, x - r, y,
        x - r, y - k, x - k, y - r, x, y - r,
        x + k, y - r, x + r, y - k, x + r, y)


def rounded(x, y, w, h, r):
    k = r * K
    return ('%g %g m %g %g l %g %g %g %g %g %g c %g %g l %g %g %g %g %g %g c '
            '%g %g l %g %g %g %g %g %g c %g %g l %g %g %g %g %g %g c h\n') % (
        x + r, y, x + w - r, y,
        x + w - r + k, y, x + w, y + r - k, x + w, y + r,
        x + w, y + h - r,
        x + w, y + h - r + k, x + w - r + k, y + h, x + w - r, y + h,
        x + r, y + h,
        x + r - k, y + h, x, y + h - r + k, x, y + h - r,
        x, y + r,
        x, y + r - k, x + r - k, y, x + r, y)


def stream(dictionary, data, compress=True):
    """An indirect stream object's body."""
    if compress:
        data = zlib.compress(data, 9)
        dictionary = dictionary + b' /Filter /FlateDecode'
    return b'<<' + dictionary + b' /Length %d>>\nstream\n' % len(data) + data + b'\nendstream'


def write_classic(path, objects, root):
    """objects: {number: body}; a valid file with a classic xref table."""
    out = bytearray(b'%PDF-1.4\n%\xe2\xe3\xcf\xd3\n')
    offsets = {}
    for number in sorted(objects):
        offsets[number] = len(out)
        out += b'%d 0 obj\n' % number + objects[number] + b'\nendobj\n'
    size = max(objects) + 1
    xref = len(out)
    out += b'xref\n0 %d\n0000000000 65535 f \n' % size
    for number in range(1, size):
        out += b'%010d 00000 n \n' % offsets[number]
    out += b'trailer\n<</Size %d /Root %d 0 R>>\nstartxref\n%d\n%%%%EOF\n' % (size, root, xref)
    open(path, 'wb').write(out)


def write_compressed(path, objects, streams, root):
    """PDF 1.5: the dictionaries in objects go into an object stream, the
    streams stay top level, and a cross-reference stream indexes them."""
    numbers = sorted(objects)
    objstm = max(list(objects) + list(streams)) + 1
    xrefnum = objstm + 1
    header = b''
    body = b''
    for number in numbers:
        header += b'%d %d ' % (number, len(body))
        body += objects[number] + b'\n'
    data = header + body
    out = bytearray(b'%PDF-1.5\n%\xe2\xe3\xcf\xd3\n')
    offsets = {}
    for number in sorted(streams):
        offsets[number] = len(out)
        out += b'%d 0 obj\n' % number + streams[number] + b'\nendobj\n'
    offsets[objstm] = len(out)
    out += b'%d 0 obj\n' % objstm + stream(
        b'/Type /ObjStm /N %d /First %d' % (len(numbers), len(header)), data) + b'\nendobj\n'
    offsets[xrefnum] = len(out)
    rows = b''
    for number in range(xrefnum + 1):
        if number == 0:
            rows += struct.pack('>BIH', 0, 0, 65535)
        elif number in objects:
            rows += struct.pack('>BIH', 2, objstm, numbers.index(number))
        else:
            rows += struct.pack('>BIH', 1, offsets[number], 0)
    out += b'%d 0 obj\n' % xrefnum + stream(
        b'/Type /XRef /Size %d /W [1 4 2] /Root %d 0 R' % (xrefnum + 1, root), rows) + b'\nendobj\n'
    out += b'startxref\n%d\n%%%%EOF\n' % offsets[xrefnum]
    open(path, 'wb').write(out)


def template():
    """A cloud with a check mark, in the broken template's layout."""
    content = ('q 1 0 0 1 0 0 cm 0 g\n'
               # the cloud: three circles and a base, filled together
               + circle(5, 6, 3) + circle(9, 8.5, 4) + circle(12.5, 6, 2.5)
               + '4.5 3 m 12.5 3 l 12.5 6 l 4.5 6 l h f\n'
               # a white check mark on it
               + '1 G 0.9 w 1 J 1 j 6 6 m 8 4.2 l 11.5 8.2 l S\n'
               # a ring beside it, even-odd
               + '0 g ' + circle(3, 12.5, 2) + circle(3, 12.5, 1.1) + 'f*\n'
               # three rays, clipped to the top right
               + 'q 9 11 6 5 re W n 0 G 0.6 w 0 J '
               + '10 13 m 15 15.5 l 11 12 m 15.5 12.5 l S Q\n'
               + 'Q\n').encode()
    data = zlib.compress(content, 9)
    page = b'<</Type/Page/MediaBox [0 0 16 16] /Parent 1 0 R /Resources<</ProcSet[/PDF]>>/Contents 2 0 R>>'
    out = bytearray(b'%PDF-1.4\n1 0 obj\n<< /Type /Pages /Kids [' + page + b'] /Count 1>>\nendobj\n')
    second = len(out)
    out += b'2 0 obj\n<</Length %d /Filter /FlateDecode>>\nstream\n' % len(data) + data
    out += b'\nendstream\nendobj\n'
    xref = len(out)
    out += b'xref\n0 3\n0000000000 65535 f \n0000000009 00000 n \n%010d 00000 n \n' % second
    out += b'trailer\n<< /Size 2 /Root <</Type /Catalog /Pages 1 0 R>>>>\nstartxref\n%d\n%%%%EOF\n' % xref
    open(os.path.join(HERE, 'template.pdf'), 'wb').write(out)


def cmyk():
    """A paint bucket and swatches in CMYK and a spot colour."""
    content = (
        'q\n'
        # background swatch: radial shading pattern, not extended
        '/Pattern cs /P0 scn ' + rounded(1, 1, 30, 30, 5) + 'f\n'
        # three overlapping process circles at half alpha
        '/GS0 gs 0.9 0 0.1 0 k ' + circle(11, 20, 7) + 'f '
        '0 0.85 0.1 0 k ' + circle(21, 20, 7) + 'f '
        '0 0.1 0.9 0 k ' + circle(16, 11, 7) + 'f\n'
        'Q q\n'
        # a spot colour bar with an axial shading, extended, clipped
        + rounded(4, 26, 24, 3, 1.5) + 'W n /Sh0 sh Q q\n'
        # spot colour fill at a tint, and a CMYK outline with bevel joins
        '/CS0 cs 0.6 scn 3 3 6 6 re f '
        '0 0 0 1 K 1.2 w 2 j ' + rounded(2.5, 2.5, 27, 27, 4.5) + 'S\n'
        'Q\n').encode()
    tint = b'{ dup 0.1 mul exch dup 0.8 mul exch dup 0 mul exch 0.2 mul }'
    objects = {
        1: b'<</Type /Catalog /Pages 2 0 R>>',
        2: b'<</Type /Pages /Kids [3 0 R] /Count 1>>',
        3: b'<</Type /Page /Parent 2 0 R /MediaBox [0 0 32 32] /Contents 4 0 R /Resources '
           b'<</ColorSpace <</CS0 5 0 R>> /Pattern <</P0 7 0 R>> /Shading <</Sh0 8 0 R>> '
           b'/ExtGState <</GS0 <</Type /ExtGState /ca 0.5 /CA 0.5>>>>>>>>',
        4: stream(b'', content),
        5: b'[/Separation /Berry /DeviceCMYK 6 0 R]',
        6: stream(b'/FunctionType 4 /Domain [0 1] /Range [0 1 0 1 0 1 0 1]', tint, compress=False),
        7: b'<</PatternType 2 /Shading <</ShadingType 3 /ColorSpace /DeviceCMYK '
           b'/Coords [16 16 2 16 16 18] /Extend [false false] /Function '
           b'<</FunctionType 2 /Domain [0 1] /C0 [0 0 0.2 0] /C1 [0.3 0.05 0 0.1] /N 1>>>>>>',
        8: b'<</ShadingType 2 /ColorSpace 5 0 R /Coords [6 0 26 0] /Extend [true true] '
           b'/Function <</FunctionType 2 /Domain [0 1] /C0 [0.15] /C1 [1] /N 1.5>>>>',
    }
    write_classic(os.path.join(HERE, 'cmyk.pdf'), objects, 1)


def icc_profile():
    """A matrix/TRC RGB display profile: Adobe RGB (1998) primaries adapted
    to D50, and a gamma of 2.2."""
    def xyz(x, y, z):
        return b'XYZ \0\0\0\0' + struct.pack('>iii', *(round(v * 65536) for v in (x, y, z)))
    desc_text = b'GSPDFIcons test RGB\0'
    desc = b'desc\0\0\0\0' + struct.pack('>I', len(desc_text)) + desc_text
    desc += b'\0' * 8 + b'\0\0' + b'\0' + b'\0' * 67
    tags = [
        (b'desc', desc),
        (b'cprt', b'text\0\0\0\0Public domain\0'),
        (b'wtpt', xyz(0.9642, 1.0, 0.8249)),
        (b'rXYZ', xyz(0.6097, 0.3111, 0.0195)),
        (b'gXYZ', xyz(0.2053, 0.6257, 0.0609)),
        (b'bXYZ', xyz(0.1492, 0.0632, 0.7446)),
        (b'rTRC', b'curv\0\0\0\0' + struct.pack('>IH', 1, 563) + b'\0\0'),
    ]
    table = b''
    data = b''
    offset = 128 + 4 + 12 * (len(tags) + 2)
    entries = []
    for sig, body in tags:
        while len(body) % 4:
            body += b'\0'
        entries.append((sig, offset + len(data), len(body)))
        data += body
    trc = entries[-1]
    entries += [(b'gTRC', trc[1], trc[2]), (b'bTRC', trc[1], trc[2])]
    table = struct.pack('>I', len(entries)) + b''.join(struct.pack('>4sII', *e) for e in entries)
    size = 128 + len(table) + len(data)
    header = struct.pack('>I4sI4s4s4s', size, b'none', 0x02100000, b'mntr', b'RGB ', b'XYZ ')
    header += struct.pack('>6H', 2026, 1, 1, 0, 0, 0) + b'acsp' + b'\0' * 4 + b'\0' * 4
    header += b'\0' * 8 + b'\0' * 8 + struct.pack('>I', 0)
    header += struct.pack('>iii', round(0.9642 * 65536), 65536, round(0.8249 * 65536))
    header += b'\0' * 4
    header += b'\0' * (128 - len(header))
    return header + table + data


def png_predicted(rows, bpp):
    """PNG filtered rows: each row with the filter that suits it best."""
    out = b''
    prev = bytes(len(rows[0]))
    for i, row in enumerate(rows):
        f = i % 5
        line = bytearray()
        for j, v in enumerate(row):
            a = row[j - bpp] if j >= bpp else 0
            b = prev[j]
            c = prev[j - bpp] if j >= bpp else 0
            if f == 0:
                p = 0
            elif f == 1:
                p = a
            elif f == 2:
                p = b
            elif f == 3:
                p = (a + b) // 2
            else:
                q = a + b - c
                pa, pb, pc = abs(q - a), abs(q - b), abs(q - c)
                p = a if pa <= pb and pa <= pc else b if pb <= pc else c
            line.append((v - p) & 255)
        out += bytes([f]) + bytes(line)
        prev = row
    return out


def images():
    """A photo-like badge with a soft edge, a stencil star, an inline image,
    and a luminosity-masked bar."""
    n = 24
    rgb_rows, alpha = [], bytearray()
    for y in range(n):
        row = bytearray()
        for x in range(n):
            angle = math.atan2(y - n / 2 + 0.5, x - n / 2 + 0.5)
            r = math.hypot(y - n / 2 + 0.5, x - n / 2 + 0.5) / (n / 2)
            for shift in (0, 2.1, 4.2):
                row.append(int(127.5 + 127.5 * math.cos(angle + shift) * min(1, r * 1.2)))
            alpha.append(max(0, min(255, int((1.05 - r) * 4 * 255))))
        rgb_rows.append(bytes(row))
    star = bytearray()
    for y in range(16):
        bits = 0
        for x in range(16):
            a = math.atan2(y - 7.5, x - 7.5)
            r = math.hypot(y - 7.5, x - 7.5)
            inside = r < 4 + 3.5 * (0.5 + 0.5 * math.cos(5 * a))
            bits = (bits << 1) | (0 if inside else 1)
        star += struct.pack('>H', bits)
    inline = bytes([0, 85, 170, 255, 85, 170, 255, 170, 170, 255, 170, 85, 255, 170, 85, 0])
    content = (
        b'q 20 0 0 20 1 11 cm /Im0 Do Q\n'
        b'q 0.8 0.2 0.1 rg 10 0 0 10 21 21 cm /Im1 Do Q\n'
        b'q 8 0 0 8 23 2 cm BI /W 4 /H 4 /CS /G /BPC 8 ID\n' + inline + b'\nEI Q\n'
        b'q /GS0 gs 0.1 0.3 0.8 rg 2 2 19 6 re f Q\n'
        b'q /GS1 gs /Fm0 Do Q\n')
    mask_group = b'0 0 0 rg 0 0 32 32 re f /Sh0 sh'
    group = b'0.95 0.6 0.1 rg ' + circle(26, 10, 5).encode() + b'f 0.1 0.6 0.3 rg ' + circle(29, 13, 3).encode() + b'f'
    streams = {
        4: stream(b'', content),
        5: stream(b'/N 3 /Alternate /DeviceRGB', icc_profile()),
        6: stream(b'/Type /XObject /Subtype /Image /Width %d /Height %d /ColorSpace [/ICCBased 5 0 R] '
                  b'/BitsPerComponent 8 /SMask 7 0 R /Interpolate true '
                  b'/DecodeParms <</Predictor 15 /Colors 3 /Columns %d>>' % (n, n, n),
                  png_predicted(rgb_rows, 3)),
        7: stream(b'/Type /XObject /Subtype /Image /Width %d /Height %d /ColorSpace /DeviceGray '
                  b'/BitsPerComponent 8' % (n, n), bytes(alpha)),
        8: stream(b'/Type /XObject /Subtype /Image /Width 16 /Height 16 /ImageMask true '
                  b'/Decode [0 1]', bytes(star)),
        9: stream(b'/Type /XObject /Subtype /Form /BBox [0 0 32 32] /Group '
                  b'<</S /Transparency /CS /DeviceGray>> /Resources <</Shading <</Sh0 '
                  b'<</ShadingType 2 /ColorSpace /DeviceGray /Coords [2 0 21 0] /Function '
                  b'<</FunctionType 2 /Domain [0 1] /C0 [0] /C1 [1] /N 1>>>>>>>>', mask_group),
        10: stream(b'/Type /XObject /Subtype /Form /BBox [20 4 32 18] /Group '
                   b'<</S /Transparency /I true /K false>> /Resources <<>>', group),
    }
    objects = {
        1: b'<</Type /Catalog /Pages 2 0 R>>',
        2: b'<</Type /Pages /Kids [3 0 R] /Count 1>>',
        3: b'<</Type /Page /Parent 2 0 R /MediaBox [0 0 32 32] /Contents 4 0 R /Resources '
           b'<</XObject <</Im0 6 0 R /Im1 8 0 R /Fm0 10 0 R>> /ExtGState <</GS0 11 0 R /GS1 12 0 R>>>>>>',
        11: b'<</Type /ExtGState /SMask <</Type /Mask /S /Luminosity /G 9 0 R>>>>',
        12: b'<</Type /ExtGState /ca 0.7>>',
    }
    write_compressed(os.path.join(HERE, 'images.pdf'), objects, streams, 1)


if __name__ == '__main__':
    template()
    cmyk()
    images()
