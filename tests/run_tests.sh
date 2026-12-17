#!/usr/bin/env bash
# tests/run_tests.sh - functional + security test suite for rastertolxz33.
#
# Golden hashes pin the exact printer-protocol output for a fixed input
# raster; if you intentionally change the band encoding, regenerate the
# expected hashes with:
#     sha256sum < out
# and update GOLDEN_* below.
set -euo pipefail
export LC_ALL=C

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d /tmp/lxz33-tests.XXXXXX)"
trap 'rm -rf "$TMP"' EXIT

PASS=0; FAIL=0
ok()  { echo "PASS: $*"; PASS=$((PASS+1)); }
bad() { echo "FAIL: $*"; FAIL=$((FAIL+1)); }

FILTER="$ROOT/src/rastertolxz33-test"

# Golden hash of the printer stream produced for tools/mkraster's
# synthetic page (600 dpi, A4, 1 bpp K, black bar + dashes + 50% band).
GOLDEN_PATTERN=d21d2123f045d4725030432c19af2fd4f636fed694d517c80a05a4f9b1c702ef

# ---------------------------------------------------------------- build ----
echo "== build =="
if make -C "$ROOT" >/dev/null 2>&1; then ok "build filter"; else bad "build filter"; exit 1; fi

if gcc -O1 -g -fsanitize=address,undefined -fno-omit-frame-pointer \
       -DZ33_PREAMBLE_FILENAME="\"$ROOT/src/z33-preamble.bin\"" \
       -o "$TMP/rasterto-asan" "$ROOT/src/rastertolxz33.c" \
       -lcupsimage -lcups 2>/dev/null; then
    ok "build ASan+UBSan variant"
else
    bad "build ASan+UBSan variant"; exit 1
fi

# ------------------------------------------------------------ static QA ----
echo "== static checks =="
if command -v cupstestppd >/dev/null && cupstestppd -q "$ROOT/src/lxz33.ppd" 2>/dev/null; then
    ok "PPD validates (cupstestppd)"
elif command -v cupstestppd >/dev/null; then
    bad "PPD validates (cupstestppd)"
else
    echo "SKIP: cupstestppd not installed"
fi
bash -n "$ROOT/install.sh" && bash -n "$ROOT/uninstall.sh" && ok "shell scripts parse"

# Queue-name extraction self-test (ships inside install.sh itself).
if "$ROOT/install.sh" --selftest-queue-name > "$TMP/selftest.out" 2>&1; then
    ok "install.sh queue-name extraction ($(grep -c '^PASS' "$TMP/selftest.out") fixtures)"
else
    bad "install.sh queue-name extraction"; sed 's/^/    /' "$TMP/selftest.out"
fi

# --------------------------------------------------------- golden tests ----
echo "== golden output tests =="
"$ROOT/tools/mkraster" > "$TMP/pattern-v3.ras"
"$FILTER" t 1 u t 1 "" < "$TMP/pattern-v3.ras" > "$TMP/out-v3.z33" 2>/dev/null

H3="$(sha256sum < "$TMP/out-v3.z33" | cut -d' ' -f1)"
if [ "$H3" = "$GOLDEN_PATTERN" ]; then
    ok "pattern page output matches golden hash"
else
    bad "pattern page golden hash mismatch (got $H3)"
fi

# The stream must open with the Z33 preamble and be non-trivial.
if [ "$(head -c 4 "$TMP/out-v3.z33" | od -An -tx1 | tr -d ' \n')" = "1b2f8100" ]; then
    ok "output starts with Z33 preamble"
else
    bad "output preamble missing"
fi
if [ "$(wc -c < "$TMP/out-v3.z33")" -gt 70000 ]; then
    ok "output size plausible"
else
    bad "output suspiciously small"
fi

# ---------------------------------------------------- format equivalence ----
echo "== v1/v2/v3 equivalence =="
python3 "$ROOT/tests/convert_raster.py" v1 < "$TMP/pattern-v3.ras" > "$TMP/pattern-v1.ras"
python3 "$ROOT/tests/convert_raster.py" v2 < "$TMP/pattern-v3.ras" > "$TMP/pattern-v2.ras"
"$FILTER" t 1 u t 1 "" < "$TMP/pattern-v1.ras" > "$TMP/out-v1.z33" 2>/dev/null
"$FILTER" t 1 u t 1 "" < "$TMP/pattern-v2.ras" > "$TMP/out-v2.z33" 2>/dev/null
if cmp -s "$TMP/out-v1.z33" "$TMP/out-v3.z33" && cmp -s "$TMP/out-v2.z33" "$TMP/out-v3.z33"; then
    ok "v1, v2 and v3 inputs produce byte-identical printer output"
else
    bad "raster version outputs differ"
fi

# ---------------------------------------------------------- multi-page ----
echo "== multi-page streams =="
# libcupsimage writes the sync word once per stream; pages 2..n are a bare
# header + pixels. That is exactly what gstoraster feeds the filter, and it
# used to kill every job after its first side ("Unknown CUPS raster sync word
# 0x00000000" - those zeros are the next header's MediaClass bytes).
"$ROOT/tools/mkraster" 3 > "$TMP/pattern-3p.ras"
syncs=$(python3 -c 'import sys;print(open(sys.argv[1],"rb").read().count(b"3SaR"))' "$TMP/pattern-3p.ras")
if [ "$syncs" = 1 ]; then
    ok "fixture: 3-page stream carries exactly one sync word (libcupsimage framing)"
else
    bad "fixture: 3-page stream has $syncs sync words (expected 1)"
fi
rc=0; "$FILTER" t 1 u t 1 "" < "$TMP/pattern-3p.ras" > "$TMP/out-3p.z33" 2> "$TMP/err-3p.txt" || rc=$?
sides=$(grep -c 'Starting page at raster byte' "$TMP/err-3p.txt" || true)
if [ "$rc" -eq 0 ] && ! grep -q '^ERROR' "$TMP/err-3p.txt" && [ "$sides" = 3 ]; then
    ok "3-page stream: all 3 sides converted, no errors"
else
    bad "3-page stream: rc=$rc, sides started=$sides"
    grep ERROR "$TMP/err-3p.txt" | sed 's/^/    /' || true
fi
# Side 1 must be encoded exactly as in the single-page job.
if cmp -s -n "$(wc -c < "$TMP/out-v3.z33")" "$TMP/out-v3.z33" "$TMP/out-3p.z33"; then
    ok "3-page stream: side 1 byte-identical to the single-page job"
else
    bad "3-page stream: side 1 differs from the single-page job"
fi
# Every side gets its own page-init / page-end pair.
PAGEINIT_HEX=1b630000c801729e1b300c13184b92441b80010002a400271b80020002a400281b80030002a400291b800400030c0093
PAGEEND_HEX=1b228062840000881b330000000000331b2a8200000000ac
hexcount() { python3 -c 'import sys;d=open(sys.argv[1],"rb").read();print(d.count(bytes.fromhex(sys.argv[2])))' "$1" "$2"; }
inits=$(hexcount "$TMP/out-3p.z33" "$PAGEINIT_HEX")
ends=$(hexcount "$TMP/out-3p.z33" "$PAGEEND_HEX")
if [ "$inits" = 3 ] && [ "$ends" = 3 ]; then
    ok "3-page stream: one page-init/page-end pair per side"
else
    bad "3-page stream: page-init x$inits, page-end x$ends (expected 3 each)"
fi
# Same stream as v1 and v2, and with a producer that (needlessly) repeats the
# sync word in front of every page: all must give the same printer output.
python3 - "$TMP/pattern-3p.ras" > "$TMP/pattern-3p-resync.ras" <<'EOF'
import sys
d = open(sys.argv[1], "rb").read()
page = 1796 + 7017 * 620
out = d[:4 + page]
for n in range(1, 3):
    out += b"3SaR" + d[4 + n * page:4 + (n + 1) * page]
sys.stdout.buffer.write(out)
EOF
python3 "$ROOT/tests/convert_raster.py" v1 < "$TMP/pattern-3p.ras" > "$TMP/pattern-3p-v1.ras"
python3 "$ROOT/tests/convert_raster.py" v2 < "$TMP/pattern-3p.ras" > "$TMP/pattern-3p-v2.ras"
for v in v1 v2 resync; do
    rc=0; "$FILTER" t 1 u t 1 "" < "$TMP/pattern-3p-$v.ras" > "$TMP/out-3p-$v.z33" 2>/dev/null || rc=$?
    if [ "$rc" -eq 0 ] && cmp -s "$TMP/out-3p.z33" "$TMP/out-3p-$v.z33"; then
        ok "3-page $v stream: same output as v3"
    else
        bad "3-page $v stream: rc=$rc, output differs from v3"
    fi
done
# And the multi-page path must be memory-clean too.
rc=0; "$TMP/rasterto-asan" t 1 u t 1 "" < "$TMP/pattern-3p.ras" > "$TMP/out-3p-asan.z33" 2> "$TMP/err-3p-asan.txt" || rc=$?
if [ "$rc" -eq 0 ] && ! grep -qE 'AddressSanitizer|UBSan|runtime error|LeakSanitizer' "$TMP/err-3p-asan.txt" \
   && cmp -s "$TMP/out-3p.z33" "$TMP/out-3p-asan.z33"; then
    ok "3-page stream: sanitizer-clean, output identical to the normal build"
else
    bad "3-page stream under sanitizers: rc=$rc"
    grep -E 'AddressSanitizer|UBSan|runtime error|LeakSanitizer' "$TMP/err-3p-asan.txt" | head -3 | sed 's/^/    /' || true
fi

# -------------------------------------------------------- hostile corpus ----
echo "== hostile input corpus (sanitizers + validation) =="
python3 "$ROOT/tools/gen-hostile-raster.py" "$TMP/hostile" >/dev/null

# Cases that must be rejected by the header validator (rc != 0, no output).
MUST_REJECT="02_trunc_hdr 03_bad_sync 04_attack_wide 05_width0 06_bpl_mismatch \
07_res0 08_k_bpp8 09_cmyk_bpp1 11_width_over 13_v1_attack 14_huge_height 17_compressed"
# Cases that must be rejected only after a valid first side (rc != 0, output of
# side 1 allowed): pages 2..n arrive without a sync word in a real stream.
MUST_FAIL_LATE="15_page2_attack 16_page2_trunc_hdr"
# Cases that must process without a memory-safety finding.
MUST_ACCEPT="01_valid_blank 10_trunc_pixels 12_cmyk_valid"

list_has() { case " $1 " in *" $2 "*) return 0 ;; *) return 1 ;; esac; }

for name in $MUST_REJECT $MUST_FAIL_LATE $MUST_ACCEPT; do
    f="$TMP/hostile/$name.ras"
    rc=0; "$TMP/rasterto-asan" t 1 u t 1 "" < "$f" > "$TMP/h-out.bin" 2> "$TMP/h-err.txt" || rc=$?
    if grep -qE 'AddressSanitizer|UBSan|runtime error|LeakSanitizer' "$TMP/h-err.txt"; then
        bad "$name: sanitizer finding"
        grep -E 'AddressSanitizer|UBSan|runtime error|LeakSanitizer' "$TMP/h-err.txt" | head -3 | sed 's/^/    /'
        continue
    fi
    if list_has "$MUST_REJECT" "$name"; then
        # expect rejection: non-zero exit and no printer output
        if [ "$rc" -ne 0 ] && [ ! -s "$TMP/h-out.bin" ]; then
            ok "$name: rejected cleanly"
        else
            bad "$name: not rejected (rc=$rc, out=$(wc -c < "$TMP/h-out.bin"))"
        fi
    elif list_has "$MUST_FAIL_LATE" "$name"; then
        if [ "$rc" -ne 0 ]; then
            ok "$name: rejected after the valid first side"
        else
            bad "$name: not rejected (rc=0)"
        fi
    else
        ok "$name: processed without sanitizer findings"
    fi
done

# ------------------------------------------------------------------ end ----
echo
echo "Passed: $PASS  Failed: $FAIL"
[ "$FAIL" -eq 0 ]
