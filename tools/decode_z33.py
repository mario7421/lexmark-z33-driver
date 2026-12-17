"""
decode_z33.py - decode Z33 printer data back into dots and compare them
with the raster they were made from.

What it does
  Reads the printer data written by rastertolxz33 the way the printer
  would: parses the escape commands, checks every checksum and byte
  count, follows the paper feed between bands and the print-direction
  flag, and unpacks the compressed ink lines into nozzle dots. Then it
  compares the result band by band with the black pixels of the CUPS
  raster the data was produced from: every black pixel must come back
  as exactly one dot at the same place, and nothing else.

Usage
  python3 decode_z33.py NAME [NAME ...]
  Three files per NAME are expected in the directory hard-coded as T:
    NAME.ras  the CUPS raster (v3 stream, 1 bit/pixel, black) that was
              given to the filter
    NAME.z33  the printer data the filter wrote for it
    NAME.err  stderr of a filter build with a debug() call added in
              print_bands() before write_inklines(), printing
              "BAND y=%d x1=%d x2=%d type=%d dots=%d ltr=%d nbytes=%d"
  Prints one line per page, one per band that does not match, and a
  summary.

Limitations
  - Band positions come from the debug lines in NAME.err, not from the
    printer data: the stream does not say where the first band of a
    page starts.
  - It shares the driver's model of the printer (208 black nozzles,
    odd-nozzle offset 16, x offset 876, y offset 13, RTL adjust 4), so
    it cannot show that the model itself is wrong.
  - Paths and geometry are hard-coded (the preamble file, the working
    directory, 600 dpi, black only); adapt them before use.
  - Pure Python: a few seconds per printed side.

Status
  Draft. Not reviewed and not used in the driver tests at the moment;
  it may be in the future.
"""

import re, struct, sys
T = '/tmp/z33q.pf6Bl1/'
PRE = open('/home/mario/lexmark-z33-driver/src/z33-preamble.bin', 'rb').read()
NB, XOFF, ODD, YOFF = 26, 876, 16, 13
NOZ = [[None] * 256 for _ in range(NB)]
for n in range(NB):
    for b in range(256):
        NOZ[n][b] = [8 * n + kk for kk in range(8) if (b >> (7 - kk)) & 1]
POPC = [bin(b).count('1') for b in range(256)]

def u32(b, o): return struct.unpack_from('<I', b, o)[0]
def be16(b, o): return (b[o] << 8) | b[o + 1]
def be24(b, o): return (b[o] << 16) | (b[o + 1] << 8) | b[o + 2]
def bits_ascending(v):
    out = []
    while v:
        b = v & -v
        out.append(25 - (b.bit_length() - 1))
        v ^= b
    out.reverse()
    return out

def run(name):
    d = open(T + name + '.z33', 'rb').read()
    r = open(T + name + '.ras', 'rb').read()
    bands = []
    for line in open(T + name + '.err'):
        m = re.search(r'BAND y=(-?[0-9]+) x1=(-?[0-9]+) x2=(-?[0-9]+) type=([0-9]+) dots=([0-9]+) ltr=([0-9]+) nbytes=([0-9]+)', line)
        if m: bands.append(tuple(int(v) for v in m.groups()))
    pages = []; pos = 4
    while pos < len(r):
        pages.append((u32(r, pos + 372), u32(r, pos + 376), u32(r, pos + 392), pos + 1796))
        pos += 1796 + pages[-1][1] * pages[-1][2]
    PAGEINIT = bytes([0x1b, 0x63, 0, 0, 0xc8, 1, 0x72, 0x9e])
    assert d.startswith(PRE) and d[len(PRE):len(PRE) + 8] == PAGEINIT
    bi = 0; p = len(PRE); ok = 0; hist = [0] * 6
    duty = [0, 0, 0, 0, 0]   # ink lines firing: 1-7, 8-63, 64-199, 200-207, all 208 nozzles
    print('== %s: %d pages, %d bands, %d bytes of printer data' % (name, len(pages), len(bands), len(d)))
    for page, (w, h, bpl, rpos) in enumerate(pages):
        if page:
            assert d[p:p + len(PRE)] == PRE, 'no preamble before page'
            p += len(PRE)
        assert d[p:p + 8] == PAGEINIT, ('no pageinit', page)
        p += 40
        first = None; n_b = 0; prev_y = prev_down = None; init = False; dirs = []
        while True:
            c = d[p:p + 8]
            assert c[0] == 0x1b, (hex(c[0]), p)
            assert (sum(c[1:7]) & 0xff) == c[7], ('checksum', p, c.hex())
            if c[1] == 0x22:
                p += 24; break
            p += 8
            if c[1] == 0x80:
                dots_cmd = (c[3] << 24) | (c[4] << 16) | (c[5] << 8) | c[6]; continue
            if c[1] in (0x21, 0x23):
                init = True; continue
            if c[1] == 0x40:
                flags, width = c[2], be16(c, 3); continue
            if c[1] == 0x42:
                down = be16(c, 5); continue
            nbytes, xpos = be24(c, 2), be16(c, 5)
            data = d[p:p + nbytes]; p += nbytes
            y, x1, x2, typ, dots, ltr, nb = bands[bi]; bi += 1; n_b += 1
            assert nb == nbytes and (xpos - 9597) % 4 == 0 and (xpos - 9597) // 4 == (x1 if ltr else x2 + 4), ('band fields', nb, nbytes, xpos, x1, x2, ltr)
            assert width == x2 - x1 + 1 and dots_cmd == dots and (flags & 1) == ltr, ('band fields 2', width, x1, x2, dots_cmd, dots, flags, ltr)
            if first is None: first = (y, x1, x2, ltr, init)
            if prev_y is not None: assert y - prev_y == prev_down // 2, ('feed', prev_y, y, prev_down)
            prev_y = y; prev_down = down; dirs.append('L' if ltr else 'R')
            r0 = max(y + YOFF, 0); r1 = min(y + YOFF + 208, h)
            S = set()
            for row in range(r0, r1):
                v = int.from_bytes(r[rpos + row * bpl:rpos + (row + 1) * bpl], 'big')
                while v:
                    lb = v & -v
                    v ^= lb
                    x = 8 * bpl - lb.bit_length()
                    if x < w: S.add(row * 8192 + x)
            D = set(); q = 0; nd = 0
            base = (y + YOFF) * 8192 - XOFF
            for i in range(width):
                t = data[q]
                dirb = (((~t) & 3) << 24) | ((~be24(data, q + 1)) & 0xffffff)
                k = bin(dirb).count('1')
                vals = data[q + 4:q + 4 + k]; q += 4 + k
                x = (x1 + i) if ltr else (x2 - i)
                nd0 = nd
                if t & 0x40:
                    runs = list(zip(bits_ascending(dirb), vals)) + [(NB, 0)]
                    for s in range(len(runs) - 1):
                        n0, val = runs[s]; n1 = runs[s + 1][0]
                        if val:
                            nz = NOZ[0][val]
                            for n in range(n0, n1):
                                b8 = base + 8192 * 8 * n + x
                                for j in nz:
                                    D.add(b8 + 8192 * j + ODD * (j & 1))
                            nd += POPC[val] * (n1 - n0)
                else:
                    for n, val in zip(bits_ascending(dirb), vals):
                        if val:
                            b8 = base + 8192 * 8 * n + x
                            for j in NOZ[0][val]:
                                D.add(b8 + 8192 * j + ODD * (j & 1))
                        nd += POPC[val]
                lc = nd - nd0
                hist[0 if lc == 0 else 1 if lc < 8 else 2 if lc < 64 else 3 if lc < 192 else 4 if lc < 208 else 5] += 1
            assert q == nbytes, ('ink line parsing consumed', q, nbytes)
            assert nd == dots, ('decoded dots', nd, dots)
            if S != D:
                miss = len(S - D); extra = len(D - S)
                print('  page %d band y=%d x=[%d,%d] %s: raster black pixels=%d decoded dots=%d MISSING=%d EXTRA=%d' % (page, y, x1, x2, 'LTR' if ltr else 'RTL', len(S), nd, miss, extra))
                for key in sorted(S - D)[:5]: print('    missing pixel row=%d x=%d' % (key // 8192, key % 8192))
                for key in sorted(D - S)[:5]: print('    extra dot    row=%d x=%d' % (key // 8192, key % 8192))
            else:
                ok += 1
        if first is None:
            print('  page %d: blank (no bands)' % page)
        else:
            print('  page %d: %d bands, first band y=%d x=[%d,%d] %s init=%s, directions %s' % (page, n_b, first[0], first[1], first[2], 'LTR' if first[3] else 'RTL', first[4], ''.join(dirs)))
    assert bi == len(bands) and p == len(d), (bi, len(bands), p, len(d))
    print('  bands where decoded dots == raster black pixels exactly: %d of %d' % (ok, len(bands)))
    print('  ink lines by nozzles fired at once: 0=%d 1-7=%d 8-63=%d 64-191=%d 192-207=%d 208(all)=%d' % tuple(hist))

for name in sys.argv[1:]:
    run(name)
