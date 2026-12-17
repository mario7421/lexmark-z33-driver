#!/usr/bin/env python3
"""Convert a v3 CUPS raster stream (as produced by tools/mkraster on
current CUPS) into the equivalent v1 or v2 stream: same header values,
same pixel data, a different sync word and header struct size.

The framing follows libcupsimage (cups/raster-stream.c), which writes the
4-byte sync word ONCE, at the start of the stream, and then for EVERY page
(the first included) a bare header struct followed by the pixels:

    v1: 'tSaR' (little-endian 'RaSt') + 420-byte cups_page_header_t
    v2: '2SaR' (little-endian 'RaS2') + 1796-byte cups_page_header2_t
    v3: '3SaR' (little-endian 'RaS3') + 1796-byte cups_page_header2_t

Usage: convert_raster.py v1|v2 < in.ras > out.ras
"""
import struct, sys

version = sys.argv[1]
assert version in ("v1", "v2"), "usage: convert_raster.py v1|v2"

data = sys.stdin.buffer.read()
assert data[:4] == b"3SaR", "input is not a little-endian v3 raster"

# offsets inside the 1796-byte cups_page_header2_t (CUPS 2.x layout)
CUPS_HEIGHT, CUPS_BPL, CUPS_COMPRESSION = 376, 392, 404

def u32(off):
    return struct.unpack_from("<I", data, off)[0]

out = bytearray(b"tSaR" if version == "v1" else b"2SaR")
pos = 4
while pos < len(data):
    struct_end = pos + 1796
    assert struct_end <= len(data), "truncated page header at %d" % pos
    assert u32(pos + CUPS_COMPRESSION) == 0, "compressed raster is not supported"
    pixels_end = struct_end + u32(pos + CUPS_HEIGHT) * u32(pos + CUPS_BPL)
    assert pixels_end <= len(data), "truncated pixel data"
    hdr = data[pos:struct_end]
    out += hdr[:420] if version == "v1" else hdr
    out += data[struct_end:pixels_end]
    pos = pixels_end

sys.stdout.buffer.write(bytes(out))
