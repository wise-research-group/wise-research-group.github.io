#!/bin/sh
# ============================================================================
# clean.sh  --  remove metadata from (almost) everything in a folder
# ============================================================================
# Usage:
#   sh clean.sh                 clean EVERYTHING in the folder this script sits
#                               in, including all folders inside it (any depth)
#   sh clean.sh --flat          same, but do not go into sub-folders
#   sh clean.sh file1 dir2 ...  clean only the files / folders you name
#   sh clean.sh -n              dry run: show what WOULD be removed, change nothing
#   sh clean.sh --check         report what is LEFT in each file, change nothing:
#                               searches the raw bytes, every file inside zips and
#                               Office files, and decompressed PDF streams
#   sh clean.sh --check --words "Aly,LSU"   also report these words wherever found
#   sh clean.sh --programs      also blank program names in Office files
#                               (LibreOffice theme name, Mac Chinese font names)
#   sh clean.sh -h              this help
#
# File names are matched without regard to case (.jpg = .JPG = .Jpg).
#
# IMPORTANT: files are cleaned IN PLACE (originals overwritten). Use COPIES.
# A file is only overwritten after its cleaned version has been built and
# checked; if anything goes wrong the original is left untouched.
#
# Handled:
#   .jpg .jpeg .jpe .jfif    EXIF (GPS, camera, dates), XMP, IPTC/Photoshop,
#                            comments, maker data, embedded thumbnail, and any
#                            data hidden after the picture (HDR gain map,
#                            motion-photo video). Lossless; rotation is kept.
#   .png .apng               text, time, EXIF and all other non-image chunks
#   .gif                     comments, XMP and private blocks (animation kept)
#   .webp                    EXIF and XMP (lossless, animation kept)
#   .tif .tiff               all tags except the picture itself (re-saved
#                            losslessly, every page kept, pixels verified)
#   .heic .heif .hif .avif   EXIF and XMP blanked inside the file
#   .mp4 .m4v .mov .m4a      tags, GPS location, device, creation dates
#   .3gp .3g2 .qt            (blanked in place; audio/video is not touched)
#   .mp3                     ID3v1, ID3v2, APE and Lyrics3 tags
#   .flac                    tags, cover art, application blocks
#   .wav                     INFO list, ID3, broadcast (bext), iXML, XMP
#   .pdf                     docinfo, XMP everywhere, /ID, attachments, page
#                            thumbnails, private app data, annotation authors
#                            and dates, EXIF inside embedded JPEGs
#   .docx .docm .dotx .dotm  author, company, last-saved-by, dates, revision,
#   .xlsx .xlsm .xltx .xltm  custom properties, rsids, preview thumbnail,
#   .pptx .pptm .potx .ppsx  comment / tracked-change author names, template
#                            path, saved folder path, internal timestamps, and
#                            EXIF inside pictures placed in the document
#   .odt .ods .odp .odg      the same for OpenDocument (LibreOffice) files
#   .svg                     <metadata>, editor comments, export file paths
#   .zip                     every file inside cleaned as above (zips inside
#                            zips too), fixed dates, no owner ids or comments,
#                            Mac/Windows extras dropped (__MACOSX, .DS_Store,
#                            ._ files, Thumbs.db, desktop.ini)
#   every file               download-origin attributes (macOS "where from",
#                            Linux user.* attributes)
#
#   .doc .dot .xls .xlt      (old Office) author, company, dates, title, user
#   .ppt .pps .pot           name, Word's last-saved-by history and template
#                            path, comment/revision author names, and leftover
#                            deleted data. Blanked in place.
#   .mkv .mka .webm          title, date, tags, track names, writing app
#   .avi                     INFO tags, recording date, camera maker data
#   .dng .cr2 .nef .nrw      (camera RAW) GPS, dates, owner, serial numbers,
#   .arw .sr2 .pef .srw      XMP/IPTC. Camera make/model and the maker's own
#   .orf .rw2                notes are KEPT: the file needs them to open.
#   .psd .psb                EXIF, XMP, IPTC, URL, print info
#   .cr3 .raf                (Canon / Fuji RAW) the same, blanked in place
#   .ogg .oga .ogv .opus     tags and cover art
#   .wma .wmv .asf           title, author, tags, creation date
#   .epub                    author, publisher, dates, tags, store purchase
#                            info, EXIF in pictures (title is kept)
#   .rtf                     author, company, dates, custom properties,
#                            template path, revision ids and author names
#   .dxf                     saved-by name, dates, drawing IDs, title/author
#                            and custom properties (text DXF only)
#
# NOT handled:
#   .dwg                     its data sits in compressed, checksummed sections
#                            only a CAD program can rewrite. In the CAD app use
#                            Save As > DXF, then clean the .dxf.
#                            Renaming .dwg to .dxf does NOT work: they are
#                            different formats inside.
#   .pages .numbers .key     iWork; export to Office/PDF and clean that.
#   password-protected files remove the password first, then clean.
#
# A script cannot change: file names, the visible content itself (a name typed
# in the document, a face in a photo), or the dates your disk keeps for a file.
# ============================================================================

VENV="$HOME/.pdfclean-venv"

if [ -x "$VENV/bin/python3" ]; then
  PYBIN="$VENV/bin/python3"
elif command -v python3 >/dev/null 2>&1; then
  PYBIN="python3"
else
  echo "Python 3 was not found."
  echo "Run the one-time installer first:   sh install.sh"
  exit 1
fi

CLEAN_ROOT=$(cd "$(dirname "$0")" 2>/dev/null && pwd)
export CLEAN_ROOT

"$PYBIN" - "$@" <<'PY'
import sys, os, io, re, zipfile, zlib, struct, subprocess, warnings, tempfile, shutil

warnings.simplefilter("ignore")
MAX_BYTES = 1 << 30            # files read into memory: skip above 1 GB
PROGRAMS = [False]             # --programs: also blank program names in Office files

class Skip(Exception):
    pass

def u16(b, i): return struct.unpack_from('>H', b, i)[0]
def u32(b, i): return struct.unpack_from('>I', b, i)[0]
def u64(b, i): return struct.unpack_from('>Q', b, i)[0]

# ------------------------------------------------------- tiny EXIF helpers ---
def exif_peek(tiff):
    """Return (orientation or None, has_gps) from a raw TIFF/EXIF block."""
    try:
        if tiff[:2] == b'II': e = '<'
        elif tiff[:2] == b'MM': e = '>'
        else: return None, False
        off = struct.unpack_from(e + 'I', tiff, 4)[0]
        n = struct.unpack_from(e + 'H', tiff, off)[0]
        orient, gps = None, False
        for k in range(n):
            p = off + 2 + 12 * k
            tag, typ = struct.unpack_from(e + 'HH', tiff, p)
            if tag == 0x0112 and typ == 3:
                orient = struct.unpack_from(e + 'H', tiff, p + 8)[0]
            elif tag == 0x8825:
                gps = True
        return orient, gps
    except Exception:
        return None, False

def exif_orientation_only(orient):
    """A minimal EXIF block that carries nothing but the rotation flag."""
    return (b'MM\x00\x2a\x00\x00\x00\x08' + b'\x00\x01' +
            b'\x01\x12\x00\x03\x00\x00\x00\x01' + struct.pack('>H', orient) +
            b'\x00\x00' + b'\x00\x00\x00\x00')

def keep_orient(orient):
    return orient is not None and 2 <= orient <= 8

# ---------------------------------------------------------------- JPEG --------
SCAN_END = re.compile(rb'\xff[^\x00\xd0-\xd7\xff]')

def strip_jpeg(data, keep_rotation=True):
    if data[:2] != b'\xff\xd8':
        raise ValueError("not a JPEG")
    n = len(data); i = 2
    head = []; body = []; notes = []; orient = None; seen_other = False
    def note(s):
        if s not in notes: notes.append(s)
    while i < n:
        if data[i] != 0xFF or i + 1 >= n:
            body.append(data[i:]); i = n; break       # odd structure: keep as is
        while i + 1 < n and data[i + 1] == 0xFF:
            i += 1
        m = data[i + 1]
        if m == 0xD9:
            body.append(b'\xff\xd9'); i += 2
            break
        if m == 0x01 or 0xD0 <= m <= 0xD7:
            body.append(data[i:i + 2]); i += 2; continue
        if i + 4 > n:
            body.append(data[i:]); i = n; break
        L = (data[i + 2] << 8) + data[i + 3]
        seg = data[i:i + 2 + L]; payload = seg[4:]
        if m == 0xDA:                                  # start of scan
            mm = SCAN_END.search(data, i + 2 + L)
            end = mm.start() if mm else n
            body.append(data[i:end]); i = end; seen_other = True
            continue
        keep = True
        if 0xE0 <= m <= 0xEF:
            keep = False
            if m == 0xE0 and payload[:5] == b'JFIF\x00':
                keep = True
            elif m == 0xE0:
                note("thumbnail")
            elif m == 0xE2 and payload[:12] == b'ICC_PROFILE\x00':
                keep = True
            elif m == 0xEE and payload[:5] == b'Adobe':
                keep = True
            elif m == 0xE1 and payload[:6] == b'Exif\x00\x00':
                o, gps = exif_peek(payload[6:])
                if orient is None: orient = o
                note("EXIF")
                if gps: note("GPS location")
            elif m == 0xE1:
                note("XMP")
            elif m == 0xED:
                note("IPTC/Photoshop")
            elif m == 0xEB and b'c2pa' in payload[:200]:
                note("Content Credentials (C2PA)")
            elif m == 0xE2 and payload[:4] == b'MPF\x00':
                note("multi-picture index")
            else:
                note("app data")
        elif m == 0xFE:
            keep = False; note("comment")
        if keep:
            if m == 0xE0 and not seen_other:
                head.append(seg)
            else:
                body.append(seg); seen_other = True
        i += 2 + L
    if i < n:
        note("hidden data after the image (%d KB)" % ((n - i + 1023) // 1024))
    out = [b'\xff\xd8'] + head
    if keep_rotation and keep_orient(orient):
        ex = b'Exif\x00\x00' + exif_orientation_only(orient)
        out.append(b'\xff\xe1' + struct.pack('>H', len(ex) + 2) + ex)
    out += body
    return b''.join(out), notes

# ---------------------------------------------------------------- PNG ---------
PNG_KEEP = {b'IHDR', b'PLTE', b'IDAT', b'IEND', b'tRNS', b'gAMA', b'cHRM',
            b'sRGB', b'iCCP', b'sBIT', b'bKGD', b'pHYs', b'hIST', b'sPLT',
            b'acTL', b'fcTL', b'fdAT', b'cICP', b'mDCv', b'cLLi'}

def png_chunk(ctype, payload):
    return (struct.pack('>I', len(payload)) + ctype + payload +
            struct.pack('>I', zlib.crc32(ctype + payload) & 0xffffffff))

def strip_png(data, keep_rotation=True):
    sig = b'\x89PNG\r\n\x1a\n'
    if data[:8] != sig:
        raise ValueError("not a PNG")
    out = [sig]; i = 8; n = len(data); removed = 0; notes = []; ended = False
    while i + 12 <= n:
        length = u32(data, i); ctype = data[i + 4:i + 8]; end = i + 12 + length
        if end > n:
            out.append(data[i:]); i = n; break
        if ctype in PNG_KEEP:
            out.append(data[i:end])
        elif ctype == b'eXIf':
            o, gps = exif_peek(data[i + 8:i + 8 + length])
            if keep_rotation and keep_orient(o):
                out.append(png_chunk(b'eXIf', exif_orientation_only(o)))
            if "EXIF" not in notes: notes.append("EXIF")
            if gps: notes.append("GPS location")
        else:
            removed += 1
        i = end
        if ctype == b'IEND':
            ended = True; break
    if removed:
        notes.append("%d text/time/private chunk(s)" % removed)
    if ended and i < n:
        notes.append("hidden data after the image")
    elif not ended and i < n:
        out.append(data[i:])
    return b''.join(out), notes

# ---------------------------------------------------------------- GIF ---------
def strip_gif(data):
    if data[:6] not in (b'GIF87a', b'GIF89a'):
        raise ValueError("not a GIF")
    n = len(data)
    def subblocks(i):
        while True:
            sz = data[i]; i += 1
            if sz == 0: return i
            i += sz
            if i >= n: raise ValueError("damaged GIF")
    try:
        i = 13
        if data[10] & 0x80: i += 3 * (2 << (data[10] & 7))
        out = [data[:i]]; notes = []; ended = False
        while i < n:
            b = data[i]
            if b == 0x3B:
                out.append(b';'); i += 1; ended = True; break
            elif b == 0x2C:
                s = i; f = data[i + 9]; i += 10
                if f & 0x80: i += 3 * (2 << (f & 7))
                i = subblocks(i + 1); out.append(data[s:i])
            elif b == 0x21:
                s = i; label = data[i + 1]
                app = data[i + 3:i + 14] if label == 0xFF else b''
                i = subblocks(i + 2)
                if label in (0xF9, 0x01) or app in (b'NETSCAPE2.0', b'ANIMEXTS1.0', b'ICCRGBG1012'):
                    out.append(data[s:i])
                elif label == 0xFE:
                    if "comment" not in notes: notes.append("comment")
                elif app[:8] == b'XMP Data':
                    notes.append("XMP")
                else:
                    if "private data" not in notes: notes.append("private data")
            else:
                raise ValueError("damaged GIF")
    except IndexError:
        raise ValueError("damaged GIF")
    if ended and i < n:
        notes.append("hidden data after the image")
    return b''.join(out), notes

# ---------------------------------------------------------------- WebP --------
def strip_webp(data, keep_rotation=True):
    if data[:4] != b'RIFF' or data[8:12] != b'WEBP':
        raise ValueError("not a WebP")
    n = min(len(data), 8 + struct.unpack_from('<I', data, 4)[0]); i = 12
    chunks = []; notes = []; has_exif = False
    while i + 8 <= n:
        cc = data[i:i + 4]; sz = struct.unpack_from('<I', data, i + 4)[0]
        payload = data[i + 8:i + 8 + sz]; i += 8 + sz + (sz & 1)
        if cc in (b'VP8 ', b'VP8L', b'VP8X', b'ALPH', b'ANIM', b'ANMF', b'ICCP'):
            chunks.append([cc, payload])
        elif cc == b'EXIF':
            t = payload[6:] if payload[:6] == b'Exif\x00\x00' else payload
            o, gps = exif_peek(t)
            notes.append("EXIF")
            if gps: notes.append("GPS location")
            if keep_rotation and keep_orient(o):
                chunks.append([cc, exif_orientation_only(o)]); has_exif = True
        elif cc == b'XMP ':
            notes.append("XMP")
        else:
            if "private data" not in notes: notes.append("private data")
    if len(data) > n + (n & 1):
        notes.append("hidden data after the image")
    for c in chunks:
        if c[0] == b'VP8X' and len(c[1]) >= 1:
            flags = c[1][0] & ~0x04
            flags = (flags | 0x08) if has_exif else (flags & ~0x08)
            c[1] = bytes([flags]) + c[1][1:]
    body = b'WEBP' + b''.join(cc + struct.pack('<I', len(p)) + p + (b'\x00' if len(p) & 1 else b'')
                              for cc, p in chunks)
    return b'RIFF' + struct.pack('<I', len(body)) + body, notes

# ---------------------------------------------------------------- TIFF --------
def strip_tiff(data):
    try:
        from PIL import Image
    except ImportError:
        raise Skip("needs Pillow -- run:  sh install.sh")
    im = Image.open(io.BytesIO(data))
    if im.format != 'TIFF':
        raise ValueError("not a TIFF")
    nframes = getattr(im, 'n_frames', 1)
    frames = []; extra = {}
    for k in range(nframes):
        im.seek(k); im.load()
        fr = im.copy()
        fr.info = dict((a, b) for a, b in im.info.items() if a in ('icc_profile', 'dpi'))
        frames.append(fr)
        if k == 0:
            comp = im.info.get('compression', 'raw')
            if comp in ('jpeg', 'tiff_jpeg', 'webp', 'jpeg2000'):
                comp = 'tiff_adobe_deflate'            # stay lossless
            extra['compression'] = comp
            try:
                o = im.tag_v2.get(274)
                if keep_orient(o): extra['tiffinfo'] = {274: o}
            except Exception:
                pass
            for a in ('icc_profile', 'dpi'):
                if a in im.info: extra[a] = im.info[a]
    buf = io.BytesIO()
    try:
        frames[0].save(buf, format='TIFF', save_all=True, append_images=frames[1:], **extra)
    except Exception:
        buf = io.BytesIO(); extra['compression'] = 'tiff_adobe_deflate'
        frames[0].save(buf, format='TIFF', save_all=True, append_images=frames[1:], **extra)
    new = buf.getvalue()
    chk = Image.open(io.BytesIO(new))
    if getattr(chk, 'n_frames', 1) != nframes:
        raise ValueError("page count would change -- left untouched")
    for k in range(nframes):
        chk.seek(k); chk.load()
        if chk.size != frames[k].size or chk.mode != frames[k].mode or chk.tobytes() != frames[k].tobytes():
            raise ValueError("pixels would change -- left untouched")
    return new, ["all tags (re-saved, pixels verified)"]

# ------------------------------------------------- HEIC / HEIF / AVIF --------
def iso_boxes(b, start, end):
    i = start
    while i + 8 <= end:
        size = u32(b, i); typ = bytes(b[i + 4:i + 8]); hdr = 8
        if size == 1:
            if i + 16 > end: return
            size = u64(b, i + 8); hdr = 16
        elif size == 0:
            size = end - i
        if size < hdr or i + size > end: return
        yield typ, i, hdr, size
        i += size

def cstr(b, i):
    j = b.index(b'\x00', i)
    return bytes(b[i:j]), j + 1

def strip_heif(data):
    if data[4:8] != b'ftyp':
        raise ValueError("not a HEIF/AVIF file")
    b = bytearray(data); n = len(b)
    meta = None
    for typ, p, h, s in iso_boxes(b, 0, n):
        if typ == b'meta': meta = (p, h, s); break
    if meta is None:
        return data, []
    kids = {}
    for typ, p, h, s in iso_boxes(b, meta[0] + meta[1] + 4, meta[0] + meta[2]):
        kids.setdefault(typ, (p, h, s))
    if b'iinf' not in kids or b'iloc' not in kids:
        return data, []
    items = {}
    p, h, s = kids[b'iinf']; ver = b[p + h]; q = p + h + 4 + (2 if ver == 0 else 4)
    for typ, bp, bh, bs in iso_boxes(b, q, p + s):
        if typ != b'infe': continue
        v = b[bp + bh]; r = bp + bh + 4
        if v < 2: continue
        if v == 2: iid = u16(b, r); r += 2
        else: iid = u32(b, r); r += 4
        r += 2; itype = bytes(b[r:r + 4]); r += 4
        ctype = b''
        try:
            _, r = cstr(b, r)
            if itype == b'mime': ctype, r = cstr(b, r)
        except ValueError:
            pass
        items[iid] = (itype, ctype)
    p, h, s = kids[b'iloc']; ver = b[p + h]; r = p + h + 4
    osz = b[r] >> 4; lsz = b[r] & 15; bsz = b[r + 1] >> 4; isz = (b[r + 1] & 15) if ver in (1, 2) else 0
    r += 2
    def rd(size):
        nonlocal r
        v = int.from_bytes(b[r:r + size], 'big') if size else 0
        r += size; return v
    count = rd(2) if ver < 2 else rd(4)
    idat = kids.get(b'idat')
    notes = []
    for _ in range(count):
        iid = rd(2) if ver < 2 else rd(4)
        cm = (rd(2) & 15) if ver in (1, 2) else 0
        rd(2); base = rd(bsz); ecount = rd(2)
        extents = []
        for _ in range(ecount):
            if isz: rd(isz)
            eo = rd(osz); el = rd(lsz); extents.append((eo, el))
        itype, ctype = items.get(iid, (b'', b''))
        is_exif = itype == b'Exif'
        is_xmp = itype == b'mime' and (b'xml' in ctype.lower() or b'xmp' in ctype.lower())
        if not (is_exif or is_xmp): continue
        first = True
        for eo, el in extents:
            if cm == 0: pos = base + eo
            elif cm == 1 and idat: pos = idat[0] + idat[1] + base + eo
            else: continue
            if el <= 0 or pos + el > n: continue
            if is_exif:
                tpl = (b'\x00\x00\x00\x00MM\x00\x2a\x00\x00\x00\x08\x00\x00\x00\x00\x00\x00' if first else b'')
                fill = tpl[:el].ljust(el, b'\x00')
            else:
                fill = b' ' * el
            first = False
            if bytes(b[pos:pos + el]) != fill:
                b[pos:pos + el] = fill
                tag = "EXIF (GPS, camera, dates)" if is_exif else "XMP"
                if tag not in notes: notes.append(tag)
    return bytes(b), notes

# ------------------------------------------------- MP4 / MOV / M4A -----------
XMP_UUID = bytes.fromhex('be7acfcb97a942e89c71999491e3afac')
HEIF_BRANDS = (b'heic', b'heix', b'hevc', b'mif1', b'msf1', b'avif', b'avis')

def clean_mp4(path, dry):
    """Blank tag boxes and creation dates in place. Returns notes."""
    edits = []; notes = []
    def note(s):
        if s not in notes: notes.append(s)
    def blank(pos, hdr, size, what):
        edits.append((pos + 4, b'free'))
        edits.append((pos + hdr, size - hdr))           # int = that many zero bytes
        note(what)
    def times(box, base, p, h):
        ver = box[p + h]; ln = 8 if ver == 0 else 16
        if box[p + h + 4:p + h + 4 + ln] != b'\x00' * ln:
            edits.append((base + p + h + 4, ln)); note("creation dates")
    fsize = os.path.getsize(path)
    with open(path, 'rb') as f:
        head = f.read(16)
        if head[4:8] not in (b'ftyp', b'moov', b'mdat', b'wide', b'free', b'skip'):
            raise ValueError("not an MP4/MOV file")
        if head[4:8] == b'ftyp' and head[8:12] in HEIF_BRANDS:
            raise ValueError("this is really a HEIF image; rename it to .heic")
        pos = 0
        while pos + 8 <= fsize:
            f.seek(pos); hd = f.read(16)
            size = u32(hd, 0); typ = hd[4:8]; hdr = 8
            if size == 1: size = u64(hd, 8); hdr = 16
            elif size == 0: size = fsize - pos
            if size < hdr or pos + size > fsize: break
            if typ == b'moov' and size <= (1 << 29):
                f.seek(pos); moov = f.read(size)
                for t, p, h, s in iso_boxes(moov, hdr, size):
                    if t == b'mvhd': times(moov, pos, p, h)
                    elif t in (b'udta', b'meta'): blank(pos + p, h, s, "tags/location/device")
                    elif t == b'trak':
                        for t2, p2, h2, s2 in iso_boxes(moov, p + h, p + s):
                            if t2 == b'tkhd': times(moov, pos, p2, h2)
                            elif t2 in (b'udta', b'meta'): blank(pos + p2, h2, s2, "tags/location/device")
                            elif t2 == b'mdia':
                                for t3, p3, h3, s3 in iso_boxes(moov, p2 + h2, p2 + s2):
                                    if t3 == b'mdhd': times(moov, pos, p3, h3)
            elif typ in (b'udta', b'meta'):
                blank(pos, hdr, size, "tags/location/device")
            elif typ == b'uuid':
                f.seek(pos + hdr)
                if f.read(16) == XMP_UUID: blank(pos, hdr, size, "XMP")
            pos += size
    if edits and not dry:
        apply_edits(path, edits)
    return notes

# ---------------------------------------------------------------- audio ------
def strip_mp3(data):
    n = len(data); i = 0; notes = []
    while data[i:i + 3] == b'ID3' and i + 10 <= n:
        sz = ((data[i + 6] & 127) << 21) | ((data[i + 7] & 127) << 14) | ((data[i + 8] & 127) << 7) | (data[i + 9] & 127)
        i += 10 + sz + (10 if data[i + 5] & 0x10 else 0)
        if "ID3v2 tags" not in notes: notes.append("ID3v2 tags")
    end = n
    for _ in range(8):
        before = end
        if end - i >= 128 and data[end - 128:end - 125] == b'TAG':
            end -= 128; notes.append("ID3v1 tag")
            if end - i >= 227 and data[end - 227:end - 223] == b'TAG+': end -= 227
        if end - i >= 32 and data[end - 32:end - 24] == b'APETAGEX':
            sz = struct.unpack_from('<I', data, end - 20)[0]
            fl = struct.unpack_from('<I', data, end - 12)[0]
            tot = sz + (32 if fl & 0x80000000 else 0)
            if 32 <= tot <= end - i: end -= tot; notes.append("APE tag")
        if end - i >= 15 and data[end - 9:end] == b'LYRICS200':
            try:
                sz = int(data[end - 15:end - 9]);
                if sz + 15 <= end - i: end -= sz + 15; notes.append("lyrics tag")
            except ValueError:
                pass
        if end == before: break
    if i >= end:
        raise ValueError("no audio found -- left untouched")
    return data[i:end], notes

def strip_flac(data):
    i = 0; notes = []
    while data[i:i + 3] == b'ID3' and i + 10 <= len(data):
        sz = ((data[i + 6] & 127) << 21) | ((data[i + 7] & 127) << 14) | ((data[i + 8] & 127) << 7) | (data[i + 9] & 127)
        i += 10 + sz; notes.append("ID3 tag")
    if data[i:i + 4] != b'fLaC':
        raise ValueError("not a FLAC file")
    i += 4; kept = []; names = {1: None, 2: "application data", 4: "tags", 5: "cue sheet", 6: "cover art"}
    while True:
        if i + 4 > len(data): raise ValueError("damaged FLAC")
        hb = data[i]; btype = hb & 127; ln = int.from_bytes(data[i + 1:i + 4], 'big')
        blk = data[i + 4:i + 4 + ln]; i += 4 + ln
        if btype in (0, 3):
            kept.append((btype, blk))
        else:
            nm = names.get(btype, "other data")
            if nm and nm not in notes: notes.append(nm)
        if hb & 0x80: break
    if not kept or kept[0][0] != 0:
        raise ValueError("damaged FLAC")
    out = [b'fLaC']
    for k, (btype, blk) in enumerate(kept):
        out.append(bytes([btype | (0x80 if k == len(kept) - 1 else 0)]) + len(blk).to_bytes(3, 'big') + blk)
    out.append(data[i:])
    new = b''.join(out)
    return new, (notes if len(new) != len(data) or notes else [])

WAV_KEEP = {b'fmt ', b'data', b'fact', b'cue ', b'smpl', b'inst', b'PEAK', b'wavl'}

def strip_wav(data):
    if data[:4] == b'RF64':
        raise Skip("RF64 (very large WAV) is not supported")
    if data[:4] != b'RIFF' or data[8:12] != b'WAVE':
        raise ValueError("not a WAV file")
    n = len(data); i = 12; out = []; notes = []
    names = {b'LIST': "INFO list", b'bext': "broadcast info", b'iXML': "iXML", b'_PMX': "XMP",
             b'id3 ': "ID3 tag", b'ID3 ': "ID3 tag", b'axml': "axml", b'cart': "cart info"}
    while i + 8 <= n:
        cc = data[i:i + 4]; sz = struct.unpack_from('<I', data, i + 4)[0]
        end = min(n, i + 8 + sz)
        if cc in WAV_KEEP:
            p = data[i + 8:end]
            out.append(cc + struct.pack('<I', len(p)) + p + (b'\x00' if len(p) & 1 else b''))
        else:
            nm = names.get(cc)
            if nm and nm not in notes: notes.append(nm)
            elif not nm and cc not in (b'JUNK', b'PAD ', b'FLLR') and "other data" not in notes:
                notes.append("other data")
        i = end + (sz & 1)
    body = b'WAVE' + b''.join(out)
    return b'RIFF' + struct.pack('<I', len(body)) + body, notes

# ---------------------------------------------------------------- SVG ---------
def strip_svg(data):
    notes = []
    new = re.sub(rb'<metadata\b.*?</metadata\s*>', b'', data, flags=re.S | re.I)
    if new != data: notes.append("<metadata>")
    m = re.search(rb'<svg\b', new)
    if m:
        headp = re.sub(rb'<!--.*?-->\s*', b'', new[:m.start()], flags=re.S)
        if headp != new[:m.start()]: notes.append("editor comments")
        new = headp + new[m.start():]
    n2 = re.sub(rb'\s(?:sodipodi:docname|sodipodi:absref|inkscape:export-filename|inkscape:export-xdpi|inkscape:export-ydpi)="[^"]*"', b'', new)
    if n2 != new: notes.append("file paths")
    return n2, notes

# ------------------------------------------- zip-based documents -------------
def clean_media(name, raw):
    low = name.lower()
    try:
        if low.endswith(('.jpg', '.jpeg', '.jpe', '.jfif')): new, notes = strip_jpeg(raw)
        elif low.endswith('.png'): new, notes = strip_png(raw)
        elif low.endswith('.gif'): new, notes = strip_gif(raw)
        else: return raw, False
        return new, new != raw
    except Exception:
        return raw, False

def rebuild_zip(zin, transform):
    """transform(name, raw) -> new bytes, or None to drop the member."""
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, 'w', zipfile.ZIP_DEFLATED) as zout:
        for item in zin.infolist():
            raw = b'' if item.is_dir() else zin.read(item.filename)
            new = transform(item.filename, raw)
            if new is None: continue
            zi = zipfile.ZipInfo(item.filename, (1980, 1, 1, 0, 0, 0))
            zi.compress_type = item.compress_type
            zi.create_system = 0
            zi.external_attr = 0x10 if item.is_dir() else 0
            zout.writestr(zi, new)
    return buf.getvalue()

CORE = (b'<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\r\n'
        b'<cp:coreProperties '
        b'xmlns:cp="http://schemas.openxmlformats.org/package/2006/metadata/core-properties" '
        b'xmlns:dc="http://purl.org/dc/elements/1.1/" '
        b'xmlns:dcterms="http://purl.org/dc/terms/" '
        b'xmlns:dcmitype="http://purl.org/dc/dcmitype/" '
        b'xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"></cp:coreProperties>')
APP = (b'<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\r\n'
       b'<Properties '
       b'xmlns="http://schemas.openxmlformats.org/officeDocument/2006/extended-properties" '
       b'xmlns:vt="http://schemas.openxmlformats.org/officeDocument/2006/docPropsVTypes">'
       b'</Properties>')
CUSTOM = (b'<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\r\n'
          b'<Properties '
          b'xmlns="http://schemas.openxmlformats.org/officeDocument/2006/custom-properties" '
          b'xmlns:vt="http://schemas.openxmlformats.org/officeDocument/2006/docPropsVTypes">'
          b'</Properties>')
BLANK = {'docProps/core.xml': CORE, 'docProps/app.xml': APP, 'docProps/custom.xml': CUSTOM}

RSID = re.compile(rb'\s+w:rsid[A-Za-z]*="[0-9A-Fa-f]*"')
RSIDS_BLOCK = re.compile(rb'<w:rsids>.*?</w:rsids>', re.S)
W_AUTHOR = re.compile(rb'(\sw:author=")[^"]*(")')
W_INITIALS = re.compile(rb'(\sw:initials=")[^"]*(")')
W_DATE = re.compile(rb'\sw:date(?:Utc)?="[^"]*"')
W_PERSON = re.compile(rb'<w15:person\b.*?</w15:person>', re.S)
ABSPATH = re.compile(rb'<mc:AlternateContent\b(?:(?!</mc:AlternateContent>).)*?<x15ac:absPath\b.*?</mc:AlternateContent>', re.S)
REL = re.compile(rb'<Relationship\b[^>]*>')

# --programs: names that only reveal which program saved an Office file
PROG_SUB = {b'<a:clrScheme name="LibreOffice"': b'<a:clrScheme name="Office"',
            b'"Songti SC"': b'"SimSun"', b'"PingFang SC"': b'"SimSun"',
            b'"Hiragino Sans GB"': b'"SimSun"'}
PROG_RE = re.compile(b'|'.join(re.escape(k) for k in PROG_SUB))

def strip_ooxml(data):
    try:
        zin = zipfile.ZipFile(io.BytesIO(data))
    except zipfile.BadZipFile:
        raise Skip("not a readable Office file (password-protected? remove the password first)")
    names = zin.namelist()
    if '[Content_Types].xml' not in names:
        raise ValueError("not an Office file")
    T = set()
    def tr(name, raw):
        low = name.lower()
        if low.startswith('docprops/thumbnail'):
            T.add("preview thumbnail"); return None
        if name in BLANK:
            if raw != BLANK[name]: T.add("author/company/dates/revision")
            return BLANK[name]
        if name == '_rels/.rels':
            return re.sub(rb'<Relationship\b[^>]*docProps/thumbnail[^>]*/>', b'', raw)
        new = raw
        if low.startswith('word/') and low.endswith('.xml'):
            new = RSID.sub(b'', RSIDS_BLOCK.sub(b'', new))
            if new != raw: T.add("revision-save-ids")
            n2 = W_DATE.sub(b'', W_INITIALS.sub(rb'\1A\2', W_AUTHOR.sub(rb'\1Author\2', new)))
            n2 = W_PERSON.sub(b'', n2)
            if n2 != new: T.add("comment/change author names")
            new = n2
            n3 = re.sub(rb'<w1[45]:docId\b[^>]*/>', b'', new)
            if n3 != new: T.add("document ID"); new = n3
        elif low == 'word/_rels/settings.xml.rels':
            def fix(m):
                r = m.group(0)
                if b'attachedTemplate' in r:
                    r2 = re.sub(rb'Target="[^"]*"', b'Target="Normal.dotm"', r)
                    if r2 != r: T.add("template path")
                    return r2
                return r
            new = REL.sub(fix, new)
        elif low == 'xl/workbook.xml':
            new = ABSPATH.sub(b'', new)
            if new != raw: T.add("saved folder path")
        elif low.startswith('xl/comments') and low.endswith('.xml'):
            new = re.sub(rb'<author>[^<]*</author>', b'<author>Author</author>', new)
            if new != raw: T.add("comment/change author names")
        elif (low.startswith('xl/persons/') or low in ('ppt/commentauthors.xml', 'ppt/authors.xml')) and low.endswith('.xml'):
            new = re.sub(rb'(\s(?:displayName|name)=")[^"]*(")', rb'\1Author\2', new)
            new = re.sub(rb'(\sinitials=")[^"]*(")', rb'\1A\2', new)
            new = re.sub(rb'(\suserId=")[^"]*(")', rb'\1\2', new)
            new = re.sub(rb'(\sproviderId=")[^"]*(")', rb'\1None\2', new)
            if new != raw: T.add("comment/change author names")
        elif '/media/' in low:
            new, ch = clean_media(name, raw)
            if ch: T.add("EXIF in embedded pictures")
        if PROGRAMS[0] and low.endswith('.xml'):
            n4 = PROG_RE.sub(lambda m: PROG_SUB[m.group(0)], new)
            if n4 != new: T.add("program names"); new = n4
        return new
    for item in zin.infolist():
        if item.date_time != (1980, 1, 1, 0, 0, 0):
            T.add("internal timestamps"); break
    new = rebuild_zip(zin, tr); zin.close()
    zipfile.ZipFile(io.BytesIO(new)).testzip()
    order = ["author/company/dates/revision", "revision-save-ids", "comment/change author names",
             "template path", "saved folder path", "document ID", "preview thumbnail",
             "EXIF in embedded pictures", "program names", "internal timestamps"]
    return new, [o for o in order if o in T]

def strip_odf(data):
    try:
        zin = zipfile.ZipFile(io.BytesIO(data))
    except zipfile.BadZipFile:
        raise ValueError("not a valid OpenDocument file")
    names = zin.namelist()
    if 'mimetype' not in names:
        raise ValueError("not an OpenDocument file")
    if 'META-INF/manifest.xml' in names and b'encryption-data' in zin.read('META-INF/manifest.xml'):
        raise Skip("password-protected -- remove the password first")
    T = set()
    def tr(name, raw):
        low = name.lower()
        if low.startswith('thumbnails/'):
            T.add("preview thumbnail"); return None
        new = raw
        if name == 'meta.xml':
            new = re.sub(rb'<office:meta\s*/>|<office:meta\b[^>]*>.*?</office:meta>', b'<office:meta/>', raw, flags=re.S)
            if new != raw: T.add("author/dates/statistics")
        elif name == 'META-INF/manifest.xml':
            new = re.sub(rb'<manifest:file-entry\b[^>]*"Thumbnails/[^>]*/>\s*', b'', raw)
        elif name in ('content.xml', 'styles.xml'):
            new = re.sub(rb'<dc:creator>[^<]*</dc:creator>', b'<dc:creator>Author</dc:creator>', new)
            new = re.sub(rb'<meta:creator-initials>[^<]*</meta:creator-initials>', b'<meta:creator-initials>A</meta:creator-initials>', new)
            new = re.sub(rb'<dc:date>[^<]*</dc:date>', b'<dc:date>2000-01-01T00:00:00</dc:date>', new)
            if new != raw: T.add("comment/change author names")
        elif low.startswith(('pictures/', 'media/')):
            new, ch = clean_media(name, raw)
            if ch: T.add("EXIF in embedded pictures")
        return new
    for item in zin.infolist():
        if item.date_time != (1980, 1, 1, 0, 0, 0):
            T.add("internal timestamps"); break
    new = rebuild_zip(zin, tr); zin.close()
    zipfile.ZipFile(io.BytesIO(new)).testzip()
    order = ["author/dates/statistics", "comment/change author names", "preview thumbnail",
             "EXIF in embedded pictures", "internal timestamps"]
    return new, [o for o in order if o in T]

# ---------------------------------------------------------------- PDF ---------
def strip_pdf(data):
    try:
        import pikepdf
    except ImportError:
        raise Skip("needs pikepdf -- run:  sh install.sh")
    from pikepdf import Name
    try:
        pdf = pikepdf.open(io.BytesIO(data))
    except pikepdf.PasswordError:
        raise Skip("password-protected -- remove the password first")
    if pdf.is_encrypted:
        pdf.close()
        raise Skip("password-protected -- remove the password first")
    T = []
    def note(s):
        if s not in T: T.append(s)
    pages_before = len(pdf.pages)
    signed = False
    try:
        signed = int(pdf.Root.AcroForm.get('/SigFlags', 0)) & 1 == 1
    except Exception:
        pass
    try:
        if len(pdf.docinfo.keys()): note("document info")
    except Exception:
        pass
    try: del pdf.docinfo
    except Exception: pass
    if Name.Info in pdf.trailer:
        try: del pdf.trailer[Name.Info]
        except Exception: pass
    names = pdf.Root.get(Name.Names, None)
    if names is not None and Name.EmbeddedFiles in names:
        del names[Name.EmbeddedFiles]; note("attachments")
    if Name.AF in pdf.Root:
        del pdf.Root[Name.AF]
    for page in pdf.pages:
        if '/Thumb' in page:
            del page['/Thumb']; note("page thumbnails")
        annots = page.get(Name.Annots, None)
        if annots is None: continue
        for a in annots:
            try:
                if a.get('/Subtype') == Name.Widget: continue     # form fields: /T is the field name
                for k in ('/T', '/M', '/CreationDate'):
                    if k in a:
                        del a[k]; note("annotation authors/dates")
            except Exception:
                pass
    for obj in pdf.objects:
        try:
            if not isinstance(obj, (pikepdf.Dictionary, pikepdf.Stream)): continue
            if '/Metadata' in obj: del obj['/Metadata']; note("XMP")
            if '/PieceInfo' in obj: del obj['/PieceInfo']; note("private app data")
            if '/LastModified' in obj: del obj['/LastModified']
            for k in [k for k in obj.keys() if k.startswith('/PTEX.')]:
                del obj[k]; note("included-figure info (PTEX)")
            if isinstance(obj, pikepdf.Stream) and obj.get('/Subtype') == Name.Image:
                filt = obj.get('/Filter')
                if isinstance(filt, pikepdf.Array) and len(filt) == 1: filt = filt[0]
                if filt == Name.DCTDecode:
                    raw = obj.read_raw_bytes()
                    new, _ = strip_jpeg(raw, keep_rotation=False)
                    if new != raw:
                        dp = obj.get('/DecodeParms')
                        obj.write(new, filter=Name.DCTDecode, decode_parms=dp)
                        note("EXIF in embedded pictures")
        except Exception:
            pass
    if Name.ID in pdf.trailer:
        del pdf.trailer[Name.ID]
    buf = io.BytesIO()
    pdf.save(buf, deterministic_id=True)
    pdf.close()
    new = buf.getvalue()
    chk = pikepdf.open(io.BytesIO(new)); pages_after = len(chk.pages); chk.close()
    if pages_after != pages_before:
        raise ValueError("page count would change -- left untouched")
    note("file ID")
    if signed: T.append("NOTE: its digital signature will no longer validate")
    return new, T

# ------------------------------------------- shared in-place editing ---------
def apply_edits(path, edits):
    """edits: (offset, bytes) or (offset, n) meaning n zero bytes."""
    with open(path, 'r+b') as f:
        for off, what in edits:
            f.seek(off)
            if isinstance(what, int):
                left = what
                while left > 0:
                    k = min(left, 1 << 20); f.write(b'\x00' * k); left -= k
            else:
                f.write(what)

# ---------------------------------------------------------------- AVI ---------
def clean_avi(path, dry):
    edits = []; notes = []
    fsize = os.path.getsize(path)
    with open(path, 'rb') as f:
        head = f.read(12)
        if head[:4] != b'RIFF' or head[8:12] != b'AVI ':
            raise ValueError("not an AVI file")
        def junk(pos, sz, what):
            edits.append((pos, b'JUNK')); edits.append((pos + 8, sz))
            if what not in notes: notes.append(what)
        def walk(pos, end, depth):
            while pos + 8 <= end:
                f.seek(pos); h = f.read(12)
                cc = h[:4]; sz = struct.unpack_from('<I', h, 4)[0]
                if pos + 8 + sz > fsize: break
                if cc == b'LIST':
                    lt = h[8:12]
                    if lt == b'INFO': junk(pos, sz, "INFO tags")
                    elif lt in (b'hdrl', b'strl') and depth < 4: walk(pos + 12, pos + 8 + sz, depth + 1)
                    elif depth == 0 and lt not in (b'movi', b'rec '): junk(pos, sz, "camera maker data")
                elif cc == b'IDIT': junk(pos, sz, "recording date")
                elif cc == b'strn': junk(pos, sz, "stream names")
                elif cc in (b'_PMX', b'ISMP', b'IDVX', b'JUNQ'): junk(pos, sz, "other tags")
                elif cc == b'strd' and depth >= 2: junk(pos, sz, "camera maker data")
                elif depth == 0 and cc not in (b'idx1', b'JUNK', b'indx'): junk(pos, sz, "other tags")
                pos += 8 + sz + (sz & 1)
        walk(12, min(fsize, 8 + struct.unpack_from('<I', head, 4)[0]), 0)
    if edits and not dry:
        apply_edits(path, edits)
    return notes

# ------------------------------------------------- Matroska / WebM -----------
def ebml_head(b, i):
    """Parse an element header in buffer b at i -> (id, header_len, size or None)."""
    first = b[i]; n = 1
    while n <= 4 and not (first & (0x80 >> (n - 1))): n += 1
    if n > 4: raise ValueError("damaged Matroska file")
    eid = bytes(b[i:i + n]); s0 = b[i + n]; L = 1
    while L <= 8 and not (s0 & (0x80 >> (L - 1))): L += 1
    if L > 8: raise ValueError("damaged Matroska file")
    val = s0 & (0xFF >> L); allones = val == (0xFF >> L)
    for k in range(1, L):
        c = b[i + n + k]; val = (val << 8) | c
        if c != 0xFF: allones = False
    return eid, n + L, (None if allones else val)

def ebml_void(pos, total, edits):
    if total < 2: return
    if total >= 9: hdr = b'\xec\x01' + (total - 9).to_bytes(7, 'big')
    else: hdr = bytes([0xEC, 0x80 | (total - 2)])
    edits.append((pos, hdr)); edits.append((pos + len(hdr), total - len(hdr)))

def ebml_children(buf, start, end):
    i = start
    while i + 2 <= end:
        eid, h, size = ebml_head(buf, i)
        if size is None or i + h + size > end: return
        yield eid, i, h, size
        i += h + size

def clean_mkv(path, dry):
    edits = []; notes = []
    def note(s):
        if s not in notes: notes.append(s)
    fsize = os.path.getsize(path)
    with open(path, 'rb') as f:
        def head_at(pos):
            f.seek(pos); return ebml_head(f.read(16), 0)
        if f.read(4) != b'\x1a\x45\xdf\xa3':
            raise ValueError("not a Matroska/WebM file")
        eid, h, size = head_at(0)
        pos = h + (size or 0)
        eid, h, size = head_at(pos)
        if eid != b'\x18\x53\x80\x67':
            raise ValueError("not a Matroska/WebM file")
        pos += h; seg_end = fsize if size is None else min(fsize, pos + size)
        while pos + 2 <= seg_end:
            try: eid, h, size = head_at(pos)
            except (ValueError, IndexError): break
            if size is None or pos + h + size > fsize: break
            cs = pos + h
            if eid in (b'\x15\x49\xa9\x66', b'\x16\x54\xae\x6b') and size <= (1 << 24):
                f.seek(cs); buf = f.read(size); local = []
                def scan(start, end, depth):
                    crcs = []; touched = False
                    for cid, p, ch, csz in ebml_children(buf, start, end):
                        if cid == b'\xbf': crcs.append((p, ch + csz))
                        elif cid in (b'\x7b\xa9', b'\x44\x61', b'\x73\xa4', b'\x73\x84', b'\x3c\x83\xab',
                                     b'\x3e\x83\xbb', b'\x3c\xb9\x23', b'\x3e\xb9\x23'):
                            ebml_void(cs + p, ch + csz, local); touched = True
                            note("title/date/file IDs")
                        elif cid in (b'\x4d\x80', b'\x57\x41'):
                            if buf[p + ch:p + ch + csz].strip(b'\x00'):
                                local.append((cs + p + ch, csz)); touched = True; note("writing app")
                        elif cid == b'\x53\x6e':
                            ebml_void(cs + p, ch + csz, local); touched = True; note("track names")
                        elif cid == b'\xae' and depth < 2:
                            if scan(p + ch, p + ch + csz, depth + 1): touched = True
                    if touched:
                        for p, t in crcs: ebml_void(cs + p, t, local)
                    return touched
                scan(0, size, 0)
                edits.extend(local)
            elif eid == b'\x12\x54\xc3\x67' and size >= 2:
                f.seek(cs); first = f.read(16)
                try:
                    vid, vh, vs = ebml_head(first, 0)
                    blank = vid == b'\xec' and vs is not None and vh + vs == size
                except (ValueError, IndexError):
                    blank = False
                if not blank:
                    ebml_void(cs, size, edits); note("tags")
            pos = cs + size
    if edits and not dry:
        apply_edits(path, edits)
    return notes

# ------------------------------------------- legacy Office (OLE2) ------------
OLE_END = 0xFFFFFFFA
def le16(b, i): return struct.unpack_from('<H', b, i)[0]
def le32(b, i): return struct.unpack_from('<I', b, i)[0]

class CFB:
    def __init__(self, data):
        if data[:8] != b'\xd0\xcf\x11\xe0\xa1\xb1\x1a\xe1':
            raise ValueError("not a legacy Office file")
        b = self.b = bytearray(data)
        self.ss = 1 << le16(b, 30); self.mss = 1 << le16(b, 32)
        if self.ss not in (512, 4096) or self.mss != 64:
            raise ValueError("unusual Office file layout")
        per = self.ss // 4
        self.cutoff = le32(b, 56)
        difat = list(struct.unpack_from('<109I', b, 76))
        s = le32(b, 68); guard = 0
        while s < OLE_END and guard < 100000 and self.off(s) + self.ss <= len(b):
            vals = struct.unpack_from('<%dI' % per, b, self.off(s))
            difat += vals[:-1]; s = vals[-1]; guard += 1
        self.fat = []
        for s in difat:
            if s < OLE_END and self.off(s) + self.ss <= len(b):
                self.fat += struct.unpack_from('<%dI' % per, b, self.off(s))
        self.entries = []
        for sec in self.chain(le32(b, 48)):
            for k in range(self.ss // 128):
                eo = self.off(sec) + k * 128
                nl = le16(b, eo + 64); typ = b[eo + 66]
                if typ not in (1, 2, 5) or nl < 2 or nl > 64: continue
                name = bytes(b[eo:eo + nl - 2]).decode('utf-16-le', 'replace')
                self.entries.append((name, typ, le32(b, eo + 116), le32(b, eo + 120)))
        roots = [e for e in self.entries if e[1] == 5]
        self.root_chain = self.chain(roots[0][2]) if roots else []
        self.minifat = []
        for sec in self.chain(le32(b, 60)):
            self.minifat += struct.unpack_from('<%dI' % per, b, self.off(sec))
    def off(self, s): return (s + 1) * self.ss
    def chain(self, s):
        out = []
        while s < OLE_END and s < len(self.fat) and len(out) <= len(self.fat):
            if self.off(s) + self.ss > len(self.b): break
            out.append(s); s = self.fat[s]
        return out
    def extents(self, e):
        name, typ, start, size = e; ext = []; left = size
        if typ == 2 and size < self.cutoff:
            s = start; n = 0
            while s < OLE_END and s < len(self.minifat) and left > 0 and n <= len(self.minifat):
                pos = s * self.mss
                if pos // self.ss >= len(self.root_chain): break
                ext.append((self.off(self.root_chain[pos // self.ss]) + pos % self.ss, min(left, self.mss)))
                left -= self.mss; s = self.minifat[s]; n += 1
        else:
            for s in self.chain(start):
                if left <= 0: break
                ext.append((self.off(s), min(left, self.ss))); left -= self.ss
        if left > 0: raise ValueError("damaged Office file")
        return ext
    def find(self, name):
        return [e for e in self.entries if e[1] == 2 and e[0] == name]
    def read(self, e):
        return b''.join(bytes(self.b[o:o + n]) for o, n in self.extents(e))
    def write(self, e, data):
        p = 0
        for o, n in self.extents(e):
            self.b[o:o + n] = data[p:p + n]; p += n
    def wipe_free(self):
        changed = False; zs = b'\x00' * self.ss
        for i, v in enumerate(self.fat):
            o = self.off(i)
            if v == 0xFFFFFFFF and o + self.ss <= len(self.b) and self.b[o:o + self.ss] != zs:
                self.b[o:o + self.ss] = zs; changed = True
        zm = b'\x00' * self.mss
        for i, v in enumerate(self.minifat):
            pos = i * self.mss
            if v == 0xFFFFFFFF and pos // self.ss < len(self.root_chain):
                o = self.off(self.root_chain[pos // self.ss]) + pos % self.ss
                if self.b[o:o + self.mss] != zm:
                    self.b[o:o + self.mss] = zm; changed = True
        return changed

FMT_SUMMARY = bytes.fromhex('e0859ff2f94f6810ab9108002b27b3d9')
FMT_DOCSUMMARY = bytes.fromhex('02d5cdd59c2e1b10939708002b2cf9ae')

def empty_propset(fmtid, size):
    ps = (b'\xfe\xff\x00\x00\x06\x00\x02\x00' + b'\x00' * 16 + struct.pack('<I', 1) + fmtid +
          struct.pack('<I', 48) + struct.pack('<IIII', 24, 1, 1, 16) + struct.pack('<IHH', 2, 1252, 0))
    return ps.ljust(size, b'\x00') if size >= len(ps) else b'\x00' * size

def fill_utf16(buf, p, cch, word):
    s = (word + ' ' * cch)[:cch]
    buf[p:p + 2 * cch] = s.encode('utf-16-le')

def strip_ole(data):
    c = CFB(data); notes = []
    def note(s):
        if s not in notes: notes.append(s)
    names = set(e[0] for e in c.entries)
    if 'EncryptedPackage' in names or 'EncryptionInfo' in names:
        raise Skip("password-protected -- remove the password first")
    for nm, fmt in (('\x05SummaryInformation', FMT_SUMMARY), ('\x05DocumentSummaryInformation', FMT_DOCSUMMARY)):
        for e in c.find(nm):
            old = c.read(e); new = empty_propset(fmt, len(old))
            if old != new:
                c.write(e, new); note("author/company/dates/title")
    # ---- Word
    for e in c.find('WordDocument'):
        wd = bytearray(c.read(e))
        if len(wd) < 160 or le16(wd, 0) != 0xA5EC: continue
        flags = le16(wd, 10)
        if flags & 0x0100:
            raise Skip("password-protected -- remove the password first")
        tabs = c.find('1Table' if flags & 0x0200 else '0Table')
        if not tabs: continue
        te = tabs[0]; t = bytearray(c.read(te)); t0 = bytes(t); w0 = bytes(wd)
        cb = le16(wd, 152)
        def fclcb(i):
            if i >= cb or 162 + 8 * i > len(wd): return 0, 0
            fc = le32(wd, 154 + 8 * i); lcb = le32(wd, 158 + 8 * i)
            if fc + lcb > len(t): return 0, 0
            return fc, lcb
        fc, lcb = fclcb(71)                                   # last-saved-by list (names + paths)
        if lcb:
            t[fc:fc + lcb] = b'\x00' * lcb
            struct.pack_into('<I', wd, 158 + 8 * 71, 0); note("last-saved-by history")
        for idx, word, which in ((32, '', range(1, 9)), (51, 'Author', None)):
            fc, lcb = fclcb(idx)                              # doc properties / revision authors
            if lcb >= 6 and le16(t, fc) == 0xFFFF:
                n = le16(t, fc + 2); extra = le16(t, fc + 4); p = fc + 6
                for k in range(n):
                    if p + 2 > fc + lcb: break
                    cch = le16(t, p); p += 2
                    if p + 2 * cch > fc + lcb: break
                    if cch and (which is None or k in which):
                        fill_utf16(t, p, cch, word)
                    p += 2 * cch + extra
        fc, lcb = fclcb(31)                                   # document dates / edit time
        if lcb >= 38:
            t[fc + 20:fc + 38] = b'\x00' * 18
        if cb > 87 and 154 + 8 * 88 <= len(wd):
            wd[154 + 8 * 87:154 + 8 * 88] = b'\x00' * 8
        fc, lcb = fclcb(36)                                   # comment authors
        p = fc
        while lcb and p + 2 <= fc + lcb:
            cch = le16(t, p); p += 2
            if p + 2 * cch > fc + lcb: break
            fill_utf16(t, p, cch, 'Author'); p += 2 * cch
        if bytes(t) != t0 or bytes(wd) != w0:
            c.write(te, bytes(t)); c.write(e, bytes(wd)); note("author names/dates/template path")
    # ---- Excel
    for e in c.find('Workbook') + c.find('Book'):
        wb = bytearray(c.read(e)); w0 = bytes(wb); p = 0
        biff8 = len(wb) >= 8 and le16(wb, 4) == 0x0600
        while p + 4 <= len(wb):
            rid = le16(wb, p); ln = le16(wb, p + 2)
            if rid == 0x002F:
                raise Skip("password-protected -- remove the password first")
            if rid == 0x005C and ln >= 4 and p + 4 + ln <= len(wb):
                new = (b'\x01\x00\x00 ' if biff8 else b'\x01 ') + b' ' * ln
                wb[p + 4:p + 4 + ln] = new[:ln]
            if rid == 0x000A: break
            p += 4 + ln
        if bytes(wb) != w0:
            c.write(e, bytes(wb)); note("user name")
    # ---- PowerPoint
    for e in c.find('Current User'):
        cu = bytearray(c.read(e)); c0 = bytes(cu)
        if len(cu) >= 28:
            ln = le16(cu, 20)
            if 28 + ln <= len(cu):
                cu[28:28 + ln] = (b'User' + b' ' * ln)[:ln]
                q = 28 + ln + 4
                if q + 2 * ln <= len(cu):
                    fill_utf16(cu, q, ln, 'User')
        if bytes(cu) != c0:
            c.write(e, bytes(cu)); note("user name")
    if c.wipe_free(): note("leftover deleted data")
    return bytes(c.b), notes

# ------------------------------------------------- camera RAW (TIFF) ---------
TIFF_SIZE = {1: 1, 2: 1, 3: 2, 4: 4, 5: 8, 6: 1, 7: 1, 8: 2, 9: 4, 10: 8, 11: 4, 12: 8, 13: 4, 16: 8, 17: 8, 18: 8}
RAW_ID = {0x010E: "description", 0x0132: "dates", 0x013B: "owner/artist", 0x013C: "computer name",
          0x8298: "copyright", 0x02BC: "XMP", 0x83BB: "IPTC", 0x8649: "Photoshop data",
          0x8825: "GPS location", 0xC62F: "serial numbers", 0xC68B: "original file name",
          0xC71B: "dates", 0x9003: "dates", 0x9004: "dates", 0x9010: "dates", 0x9011: "dates",
          0x9012: "dates", 0x9290: "dates", 0x9291: "dates", 0x9292: "dates", 0x9286: "comment",
          0xA430: "owner/artist", 0xA431: "serial numbers", 0xA435: "serial numbers", 0xA420: "image ID"}

def raw_clean_tiff(b, base, limit, notes, depth=0, mode='std'):
    """Remove identifying tags from the TIFF structure at b[base:limit], in place."""
    if b[base:base + 2] == b'II': e = '<'
    elif b[base:base + 2] == b'MM': e = '>'
    else: return False
    if struct.unpack_from(e + 'H', b, base + 2)[0] not in (42, 0x4F52, 0x5352, 0x55):
        return False
    n = limit - base; seen = set(); make = [b'']
    def note(s):
        if s not in notes: notes.append(s)
    def zero(off, ln):
        if 8 <= off and off + ln <= n: b[base + off:base + off + ln] = b'\x00' * ln
    def read_ifd(off):
        if off < 8 or off + 2 > n: return None
        cnt = struct.unpack_from(e + 'H', b, base + off)[0]
        if cnt == 0 or cnt > 1000 or off + 2 + 12 * cnt + 4 > n: return None
        return cnt
    def wipe_ifd(off):                                  # GPS: blank values and the table
        cnt = read_ifd(off)
        if cnt is None: return
        for k in range(cnt):
            p = base + off + 2 + 12 * k
            tag, typ, c = struct.unpack_from(e + 'HHI', b, p)
            size = TIFF_SIZE.get(typ, 1) * c
            if size > 4: zero(struct.unpack_from(e + 'I', b, p + 8)[0], size)
        zero(off, 2 + 12 * cnt + 4)
    def canon_blank(off):                               # Canon: owner name + body serial numbers
        mc = read_ifd(off)
        for k2 in range(mc or 0):
            p2 = base + off + 2 + 12 * k2
            t2, ty2, c2 = struct.unpack_from(e + 'HHI', b, p2)
            if t2 not in (0x0009, 0x000C, 0x0096): continue
            sz2 = TIFF_SIZE.get(ty2, 1) * c2
            if sz2 > 4:
                v2 = struct.unpack_from(e + 'I', b, p2 + 8)[0]
                if 8 <= v2 and v2 + sz2 <= n and bytes(b[base + v2:base + v2 + sz2]).strip(b'\x00'):
                    zero(v2, sz2); note("owner/serial in maker notes")
            elif bytes(b[p2 + 8:p2 + 12]) != b'\x00' * 4:
                b[p2 + 8:p2 + 12] = b'\x00' * 4; note("owner/serial in maker notes")
    def fuji_blank(mn):                                 # Fuji: internal serial number
        if bytes(b[mn:mn + 8]) != b'FUJIFILM' or mn + 12 > limit: return
        io_ = struct.unpack_from('<I', b, mn + 8)[0]
        if mn + io_ + 2 > limit: return
        cnt = struct.unpack_from('<H', b, mn + io_)[0]
        for k2 in range(min(cnt, 500)):
            p2 = mn + io_ + 2 + 12 * k2
            if p2 + 12 > limit: break
            t2, ty2, c2, v2 = struct.unpack_from('<HHII', b, p2)
            if t2 == 0x0010 and c2 > 4 and mn + v2 + c2 <= limit and bytes(b[mn + v2:mn + v2 + c2]).strip(b'\x00'):
                b[mn + v2:mn + v2 + c2] = b'\x00' * c2; note("owner/serial in maker notes")
    if mode == 'canon':
        canon_blank(struct.unpack_from(e + 'I', b, base + 4)[0]); return True
    def clean_ifd(off):
        if off in seen: return 0
        seen.add(off)
        cnt = read_ifd(off)
        if cnt is None: return 0
        keep = []
        for k in range(cnt):
            p = base + off + 2 + 12 * k
            ent = bytes(b[p:p + 12])
            tag, typ, c = struct.unpack_from(e + 'HHI', ent, 0)
            val = struct.unpack_from(e + 'I', ent, 8)[0]
            if tag in RAW_ID or (mode == 'gps' and tag != 0):
                if mode == 'gps': tag = 0x8825
                elif tag == 0x8825: wipe_ifd(val)
                if tag != 0x8825 or mode == 'gps':
                    size = TIFF_SIZE.get(typ, 1) * c
                    if size > 4: zero(val, size)
                note(RAW_ID[tag])
            else:
                keep.append(ent)
                if tag == 0x010F and typ == 2 and 8 <= val and val + c <= n:
                    make[0] = bytes(b[base + val:base + val + c])
                elif tag == 0x927C and make[0][:5] == b'Canon':
                    canon_blank(val)
                elif tag == 0x927C and make[0][:8] == b'FUJIFILM':
                    fuji_blank(base + val)
                if tag == 0x8769: clean_ifd(val)
                elif tag == 0x002E and typ == 7 and depth == 0 and 8 <= val and val + c <= n:
                    # Panasonic RW2: a preview JPEG that carries its own EXIF
                    j0 = base + val; i = j0 + 2; jend = j0 + c
                    if bytes(b[j0:j0 + 2]) == b'\xff\xd8':
                        while i + 4 <= jend and b[i] == 0xFF and b[i + 1] != 0xDA:
                            L = (b[i + 2] << 8) + b[i + 3]
                            if b[i + 1] == 0xE1 and bytes(b[i + 4:i + 10]) == b'Exif\x00\x00':
                                raw_clean_tiff(b, i + 10, min(jend, i + 2 + L), notes, 1)
                            i += 2 + L
        q = base + off + 2 + 12 * cnt
        nxt = bytes(b[q:q + 4])
        if len(keep) < cnt:
            blob = struct.pack(e + 'H', len(keep)) + b''.join(keep) + nxt
            b[base + off:q + 4] = blob.ljust(6 + 12 * cnt, b'\x00')
        return struct.unpack_from(e + 'I', nxt, 0)[0]
    off = struct.unpack_from(e + 'I', b, base + 4)[0]; hops = 0
    while off and hops < 16:
        off = clean_ifd(off); hops += 1
    return True

def strip_raw(data):
    b = bytearray(data); notes = []
    if not raw_clean_tiff(b, 0, len(b), notes):
        raise ValueError("not a TIFF-based RAW file")
    if notes:
        notes.append("(camera model and other maker notes are kept: the file needs them to open)")
    return bytes(b), notes

# ---------------------------------------------------------------- PSD ---------
PSD_DROP = {1028: "IPTC", 1058: "EXIF", 1059: "EXIF", 1060: "XMP", 1035: "URL",
            1034: "copyright flag", 1061: "caption digest", 1085: "print info",
            1082: "print info", 1071: "print info"}

def strip_psd(data):
    if data[:4] != b'8BPS':
        raise ValueError("not a Photoshop file")
    p = 26; p += 4 + u32(data, p)
    rl = u32(data, p); rs = p + 4; rend = rs + rl
    if rend > len(data): raise ValueError("damaged Photoshop file")
    q = rs; out = []; notes = []
    while q + 12 <= rend:
        rid = u16(data, q + 4); nt = 1 + data[q + 6]; nt += nt & 1
        so = q + 6 + nt; sz = u32(data, so); end = so + 4 + sz + (sz & 1)
        if end > rend + 1: raise ValueError("damaged Photoshop file")
        end = min(end, rend)
        if rid in PSD_DROP:
            if PSD_DROP[rid] not in notes: notes.append(PSD_DROP[rid])
        else:
            out.append(data[q:end])
        q = end
    if q != rend: raise ValueError("damaged Photoshop file")
    res = b''.join(out)
    return data[:p] + struct.pack('>I', len(res)) + res + data[rend:], notes

# ---------------------------------------------------------------- DXF ---------
DXF_VARS = {b'$LASTSAVEDBY': b'', b'$PROJECTNAME': b'', b'$HYPERLINKBASE': b'',
            b'$TDCREATE': b'2451544.5', b'$TDUCREATE': b'2451544.5',
            b'$TDUPDATE': b'2451544.5', b'$TDUUPDATE': b'2451544.5',
            b'$TDINDWG': b'0.0', b'$TDUSRTIMER': b'0.0',
            b'$FINGERPRINTGUID': b'{00000000-0000-0000-0000-000000000000}',
            b'$VERSIONGUID': b'{00000000-0000-0000-0000-000000000000}'}

def strip_dxf(data):
    if data[:18] == b'AutoCAD Binary DXF':
        raise Skip("binary DXF is not supported; save as text (ASCII) DXF")
    lines = data.splitlines(True)
    if len(lines) < 4 or lines[0].strip() != b'0' or lines[1].strip() != b'SECTION':
        raise ValueError("not a text DXF file")
    notes = []
    def setval(i, new):
        old = lines[i]; body = old.rstrip(b'\r\n'); eol = old[len(body):]
        if body.strip() != new:
            lines[i] = new + eol; return True
        return False
    var = None; handle = None; npairs = len(lines) // 2
    for k in range(npairs):
        code = lines[2 * k].strip(); val = lines[2 * k + 1].strip()
        if code == b'9': var = val
        elif code == b'0': var = None
        elif var in DXF_VARS:
            if setval(2 * k + 1, DXF_VARS[var]) and "saved-by/dates/IDs" not in notes:
                notes.append("saved-by/dates/IDs")
        if code == b'3' and val == b'DWGPROPS' and k + 1 < npairs and lines[2 * k + 2].strip() == b'350':
            handle = lines[2 * k + 3].strip()
    if handle:
        k = 0
        while k < npairs:
            if lines[2 * k].strip() == b'0' and lines[2 * k + 1].strip() == b'XRECORD':
                j = k + 1; mine = False; body = []
                while j < npairs and lines[2 * j].strip() != b'0':
                    if lines[2 * j].strip() == b'5' and lines[2 * j + 1].strip() == handle: mine = True
                    body.append(j); j += 1
                if mine:
                    for j2 in body:
                        try: code = int(lines[2 * j2].strip())
                        except ValueError: continue
                        new = None
                        if 2 <= code <= 9 or 300 <= code <= 309: new = b''
                        elif code in (40, 41, 42): new = b'0.0'
                        if new is not None and setval(2 * j2 + 1, new) and "title/author/custom properties" not in notes:
                            notes.append("title/author/custom properties")
                k = j
            else:
                k += 1
    return b''.join(lines), notes

# ------------------------------------------- Canon CR3 / Fuji RAF ------------
CR3_UUID = bytes.fromhex('85c0b687820f11e08111f4ce462b6a48')

def iso_zero_times(b, start, end, notes, depth=0):
    for t, p, h, s in iso_boxes(b, start, end):
        if t in (b'mvhd', b'tkhd', b'mdhd'):
            ln = 8 if b[p + h] == 0 else 16
            if bytes(b[p + h + 4:p + h + 4 + ln]) != b'\x00' * ln:
                b[p + h + 4:p + h + 4 + ln] = b'\x00' * ln
                if "dates" not in notes: notes.append("dates")
        elif t in (b'trak', b'mdia') and depth < 3:
            iso_zero_times(b, p + h, p + s, notes, depth + 1)

def strip_cr3(data):
    if data[4:8] != b'ftyp' or data[8:11] != b'crx':
        raise ValueError("not a Canon CR3 file")
    b = bytearray(data); notes = []
    for typ, p, h, s in iso_boxes(b, 0, len(b)):
        if typ == b'moov':
            iso_zero_times(b, p + h, p + s, notes)
            for t2, p2, h2, s2 in iso_boxes(b, p + h, p + s):
                if t2 == b'uuid' and bytes(b[p2 + h2:p2 + h2 + 16]) == CR3_UUID:
                    for t3, p3, h3, s3 in iso_boxes(b, p2 + h2 + 16, p2 + s2):
                        mode = {b'CMT1': 'std', b'CMT2': 'std', b'CMT3': 'canon', b'CMT4': 'gps'}.get(t3)
                        if mode: raw_clean_tiff(b, p3 + h3, p3 + s3, notes, 0, mode)
        elif typ == b'uuid' and bytes(b[p + h:p + h + 16]) == XMP_UUID:
            a, z = p + h + 16, p + s
            if bytes(b[a:z]).strip(b' \x00'):
                b[a:z] = b' ' * (z - a); notes.append("XMP")
    if notes:
        notes.append("(camera model and other maker notes are kept: the file needs them to open)")
    return bytes(b), notes

def strip_raf(data):
    if data[:15] != b'FUJIFILMCCD-RAW':
        raise ValueError("not a Fuji RAF file")
    b = bytearray(data); notes = []
    j0 = u32(b, 84); jend = min(len(b), j0 + u32(b, 88)); i = j0 + 2
    if bytes(b[j0:j0 + 2]) == b'\xff\xd8':
        while i + 4 <= jend and b[i] == 0xFF and b[i + 1] != 0xDA:
            L = (b[i + 2] << 8) + b[i + 3]
            if b[i + 1] == 0xE1 and bytes(b[i + 4:i + 10]) == b'Exif\x00\x00':
                raw_clean_tiff(b, i + 10, min(jend, i + 2 + L), notes, 1)
            elif b[i + 1] in (0xE1, 0xED, 0xFE) and bytes(b[i + 4:i + 2 + L]).strip(b'\x00'):
                b[i + 4:i + 2 + L] = b'\x00' * (L - 2)
                if "XMP/IPTC" not in notes: notes.append("XMP/IPTC")
            i += 2 + L
    if notes:
        notes.append("(camera model and other maker notes are kept: the file needs them to open)")
    return bytes(b), notes

# ------------------------------------------- Ogg (Vorbis / Opus / Theora) ----
_OGG_CRC = []
def ogg_crc(page):
    if not _OGG_CRC:
        for i in range(256):
            r = i << 24
            for _ in range(8):
                r = ((r << 1) ^ 0x04C11DB7) if r & 0x80000000 else (r << 1)
            _OGG_CRC.append(r & 0xFFFFFFFF)
    crc = 0; T = _OGG_CRC
    for c in page:
        crc = ((crc << 8) & 0xFFFFFFFF) ^ T[(crc >> 24) ^ c]
    return crc

def clean_ogg(path, dry):
    notes = []; edits = []
    fsize = os.path.getsize(path)
    with open(path, 'rb') as f:
        if f.read(4) != b'OggS':
            raise ValueError("not an Ogg file")
        streams = {}        # serial -> dict(done packets, current extents, pages)
        pos = 0; pages = 0; pending = 1; fix = {}
        while pos + 27 <= fsize and pages < 20000 and pending:
            f.seek(pos); hd = f.read(27)
            if hd[:4] != b'OggS': break
            nseg = hd[26]; lac = f.read(nseg)
            if len(lac) < nseg: break
            serial = hd[14:18]; body = pos + 27 + nseg; plen = 27 + nseg + sum(lac)
            st = streams.setdefault(serial, {'n': 0, 'ext': [], 'pg': [], 'fin': False})
            pending = sum(1 for s in streams.values() if not s['fin'])
            o = body
            for v in lac:
                if st['fin']: break
                if st['n'] == 1:
                    st['ext'].append((o, v))
                    if (pos, plen) not in st['pg']: st['pg'].append((pos, plen))
                o += v
                if v < 255:
                    if st['n'] == 1:
                        total = sum(n for _, n in st['ext'])
                        old = b''
                        for eo, en in st['ext']:
                            f.seek(eo); old += f.read(en)
                        for magic, framing in ((b'\x03vorbis', b'\x01'), (b'OpusTags', b''), (b'\x81theora', b'')):
                            if old.startswith(magic) and total >= len(magic) + 8:
                                vl = struct.unpack_from('<I', old, len(magic))[0]
                                if len(magic) + 4 + vl + 4 + len(framing) > total: break
                                new = (old[:len(magic) + 4 + vl] + b'\x00\x00\x00\x00' + framing).ljust(total, b'\x00')
                                if new != old:
                                    q = 0
                                    for eo, en in st['ext']:
                                        edits.append((eo, new[q:q + en])); q += en
                                    for pg in st['pg']: fix[pg[0]] = pg[1]
                                    if "tags/cover art" not in notes: notes.append("tags/cover art")
                                break
                        st['fin'] = True
                    st['n'] += 1
            pending = sum(1 for s in streams.values() if not s['fin'])
            pos += plen; pages += 1
    if edits and not dry:
        apply_edits(path, [e for e in edits if e[1]])
        with open(path, 'r+b') as f:
            for ppos, plen in sorted(fix.items()):
                f.seek(ppos); page = bytearray(f.read(plen))
                page[22:26] = b'\x00\x00\x00\x00'
                f.seek(ppos + 22); f.write(struct.pack('<I', ogg_crc(page)))
    return notes

# ------------------------------------------- WMA / WMV (ASF) -----------------
ASF_HEADER = bytes.fromhex('3026b2758e66cf11a6d900aa0062ce6c')
ASF_PADDING = bytes.fromhex('74d40618dfca0945a4ba9aabcb96aae8')
ASF_FILEPROPS = bytes.fromhex('a1dcab8c47a9cf118ee400c00c205365')
ASF_HEADER_EXT = bytes.fromhex('b503bf5f2ea9cf118ee300c00c205365')
ASF_TAGS = {bytes.fromhex('3326b2758e66cf11a6d900aa0062ce6c'): "title/author",
            bytes.fromhex('40a4d0d207e3d21197f000a0c95ea850'): "tags",
            bytes.fromhex('941c23449894d149a1411d134e457054'): "tags",
            bytes.fromhex('fab3112223bdd211b4b700a0c955fc6e'): "branding"}

def clean_asf(path, dry):
    edits = []; notes = []
    def note(s):
        if s not in notes: notes.append(s)
    with open(path, 'rb') as f:
        hd = f.read(30)
        if hd[:16] != ASF_HEADER:
            raise ValueError("not a WMA/WMV file")
        hsize = struct.unpack_from('<Q', hd, 16)[0]
        if hsize > (1 << 28): raise ValueError("unusual WMA/WMV header")
        f.seek(0); H = f.read(hsize)
    def walk(start, end, depth):
        p = start
        while p + 24 <= end:
            g = H[p:p + 16]; sz = struct.unpack_from('<Q', H, p + 16)[0]
            if sz < 24 or p + sz > end: break
            if g in ASF_TAGS:
                edits.append((p, ASF_PADDING)); edits.append((p + 24, sz - 24)); note(ASF_TAGS[g])
            elif g == ASF_FILEPROPS and sz >= 56:
                if H[p + 48:p + 56] != b'\x00' * 8:
                    edits.append((p + 48, 8)); note("creation date")
            elif g == ASF_HEADER_EXT and depth == 0 and sz >= 46:
                walk(p + 46, p + sz, 1)
            p += sz
    walk(30, len(H), 0)
    if edits and not dry:
        apply_edits(path, edits)
    return notes

# ---------------------------------------------------------------- EPUB --------
DC_DROP = rb'creator|contributor|publisher|date|description|rights|subject|source|relation|coverage|type|format'

def strip_epub(data):
    try:
        zin = zipfile.ZipFile(io.BytesIO(data))
    except zipfile.BadZipFile:
        raise ValueError("not a valid EPUB file")
    names = zin.namelist()
    if 'mimetype' not in names or b'epub' not in zin.read('mimetype'):
        raise ValueError("not an EPUB file")
    T = set()
    def meta_fix(m):
        tag = m.group(0); head = tag.split(b'>', 1)[0]
        if re.search(rb'name\s*=\s*"cover"', head) or re.search(rb'property\s*=\s*"(?:rendition:|schema:|ibooks:specified-fonts)', head):
            return tag
        if re.search(rb'property\s*=\s*"dcterms:modified"', head):
            return re.sub(rb'>[^<]*<', b'>2000-01-01T00:00:00Z<', tag, 1)
        return b''
    def tr(name, raw):
        low = name.lower(); base = low.rsplit('/', 1)[-1]
        if base in ('itunesmetadata.plist', 'itunesartwork', 'calibre_bookmarks.txt', '.ds_store') or low.startswith('__macosx/'):
            T.add("purchase/reader info"); return None
        new = raw
        if low.endswith('.opf'):
            m = re.search(rb'(<(?:opf:)?metadata\b[^>]*>)(.*?)(</(?:opf:)?metadata\s*>)', raw, re.S)
            if m:
                body = re.sub(rb'<dc:(' + DC_DROP + rb')\b[^>]*?(?:/>|>.*?</dc:\1\s*>)[ \t]*\r?\n?', b'', m.group(2), flags=re.S)
                body = re.sub(rb'<(?:opf:)?meta\b[^>]*?(?:/>|>[^<]*</(?:opf:)?meta\s*>)[ \t]*\r?\n?', meta_fix, body, flags=re.S)
                new = raw[:m.start(2)] + body + raw[m.end(2):]
            if new != raw: T.add("author/publisher/dates/tags")
        elif low.endswith('.ncx'):
            new = re.sub(rb'<docAuthor>.*?</docAuthor>\s*', b'', raw, flags=re.S)
            if new != raw: T.add("author/publisher/dates/tags")
        else:
            new, ch = clean_media(name, raw)
            if ch: T.add("EXIF in embedded pictures")
        return new
    for item in zin.infolist():
        if item.date_time != (1980, 1, 1, 0, 0, 0):
            T.add("internal timestamps"); break
    new = rebuild_zip(zin, tr); zin.close()
    zipfile.ZipFile(io.BytesIO(new)).testzip()
    order = ["author/publisher/dates/tags", "purchase/reader info", "EXIF in embedded pictures", "internal timestamps"]
    return new, [o for o in order if o in T]

# ---------------------------------------------------------------- RTF ---------
def rtf_group_end(data, i):
    """i is at '{'; return index just past the matching '}'."""
    depth = 0; n = len(data)
    while i < n:
        c = data[i]
        if c == 0x5C: i += 2; continue
        if c == 0x7B: depth += 1
        elif c == 0x7D:
            depth -= 1
            if depth == 0: return i + 1
        i += 1
    raise ValueError("damaged RTF file")

def strip_rtf(data):
    if data[:5] != b'{\\rtf':
        raise ValueError("not an RTF file")
    notes = []
    for word, label in ((b'{\\info', "author/company/dates"), (b'{\\*\\userprops', "custom properties"),
                        (b'{\\*\\rsidtbl', "revision-save-ids"), (b'{\\*\\template', "template path"),
                        (b'{\\*\\passwordhash', None)):
        if label is None: continue
        start = 0
        while True:
            i = data.find(word, start)
            if i < 0: break
            nxt = data[i + len(word):i + len(word) + 1]
            if nxt.isalpha():
                start = i + len(word); continue
            j = rtf_group_end(data, i)
            data = data[:i] + data[j:]
            if label not in notes: notes.append(label)
            start = i
    i = data.find(b'{\\*\\revtbl')
    if i >= 0:
        j = rtf_group_end(data, i)
        grp = re.sub(rb'\{[^{}\\]*;\}', b'{Author;}', data[i:j])
        if grp != data[i:j]:
            data = data[:i] + grp + data[j:]; notes.append("revision author names")
    return data, notes

# ------------------------------------------- file-system attributes ----------
def strip_xattrs(path, dry):
    removed = 0
    try:
        if sys.platform == 'darwin':
            r = subprocess.run(['/usr/bin/xattr', path], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
            for a in r.stdout.decode('utf-8', 'replace').splitlines():
                a = a.strip()
                if not a or a in ('com.apple.quarantine', 'com.apple.macl', 'com.apple.provenance'):
                    continue
                if dry: removed += 1; continue
                d = subprocess.run(['/usr/bin/xattr', '-d', a, path], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                if d.returncode == 0: removed += 1
        elif hasattr(os, 'listxattr'):
            for a in os.listxattr(path):
                if a.startswith('user.'):
                    if not dry: os.removexattr(path, a)
                    removed += 1
    except Exception:
        pass
    return removed

# ---------------------------------------------------------------- ZIP ---------
ZIP_EXTRAS = ('.ds_store', 'thumbs.db', 'desktop.ini')
ZIP_DEPTH = [0]

def zip_extra(name):
    """Mac/Windows clutter that should not travel inside a zip."""
    low = name.lower().replace('\\', '/')
    base = low.rstrip('/').rsplit('/', 1)[-1]
    return (low.startswith('__macosx/') or '/__macosx/' in low
            or base in ZIP_EXTRAS or base.startswith('._'))

def strip_zip(data):
    try:
        zin = zipfile.ZipFile(io.BytesIO(data))
        infos = zin.infolist()
    except (zipfile.BadZipFile, zipfile.LargeZipFile):
        raise ValueError("not a readable zip file")
    if any(i.flag_bits & 1 for i in infos):
        raise Skip("password-protected zip -- unzip it, clean the files, zip them again")
    if sum(i.file_size for i in infos) > MAX_BYTES:
        raise Skip("too large inside (over 1 GB)")
    if ZIP_DEPTH[0] >= 5:
        raise Skip("zips nested more than 5 deep")
    stamps = bool(zin.comment) or any(i.date_time != (1980, 1, 1, 0, 0, 0) or i.extra or i.comment
                                      for i in infos)
    inner = []; cleaned = 0; extras = 0; extra_files = 0; failed = []; nested = []
    tmpdir = tempfile.mkdtemp(prefix='clean_zip_')
    ZIP_DEPTH[0] += 1
    try:
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, 'w') as zout:
            for k, item in enumerate(infos):
                if zip_extra(item.filename):
                    extras += 1; extra_files += 0 if item.is_dir() else 1; continue
                raw = b'' if item.is_dir() else zin.read(item.filename)
                ext = os.path.splitext(item.filename.rstrip('/'))[1].lower()
                if not item.is_dir() and ext in SUPPORTED:
                    tmp = os.path.join(tmpdir, 'part%d%s' % (k, ext))
                    with open(tmp, 'wb') as f:
                        f.write(raw)
                    status, msg = process(tmp, False)
                    if status == 'OK' and msg.startswith('removed: '):
                        with open(tmp, 'rb') as f:
                            raw = f.read()
                        cleaned += 1
                        if ext == '.zip':
                            nested.append(item.filename); continue_parts = False
                        else:
                            continue_parts = True
                        for part in (msg[len('removed: '):].split(', ') if continue_parts else []):
                            if part != 'download-origin attributes' and part not in inner:
                                inner.append(part)
                    elif status == 'FAIL':
                        failed.append(item.filename)
                    for left in (tmp, tmp + '.cleaning'):
                        if os.path.exists(left): os.remove(left)
                zi = zipfile.ZipInfo(item.filename, (1980, 1, 1, 0, 0, 0))
                zi.create_system = 3
                mode = (item.external_attr >> 16) & 0o777 if item.create_system == 3 else 0
                if item.is_dir():
                    zi.compress_type = zipfile.ZIP_STORED
                    zi.external_attr = ((0o040000 | (mode or 0o755)) << 16) | 0x10
                else:
                    zi.compress_type = (item.compress_type if item.compress_type in
                                        (zipfile.ZIP_STORED, zipfile.ZIP_DEFLATED) else zipfile.ZIP_DEFLATED)
                    zi.external_attr = (0o100000 | (mode or 0o644)) << 16
                zout.writestr(zi, raw)
    finally:
        ZIP_DEPTH[0] -= 1
        shutil.rmtree(tmpdir, ignore_errors=True)
        zin.close()
    new = buf.getvalue()
    chk = zipfile.ZipFile(io.BytesIO(new))
    if chk.testzip() is not None or len(chk.infolist()) != len(infos) - extras:
        raise ValueError("rebuilt zip did not check out -- left untouched")
    notes = []
    if cleaned: notes.append("%d file(s) inside%s%s" % (cleaned, (": " + ", ".join(inner)) if inner else "",
                                                       ("; zip(s) inside cleaned too: " + ", ".join(nested)) if nested else ""))
    if extras: notes.append("%d Mac/Windows extra file(s)%s" % (extra_files, " and their folders" if extras > extra_files else ""))
    if stamps: notes.append("zip dates/owner ids/comments")
    if failed: notes.append("NOT cleaned inside (kept as they were): " + ", ".join(failed))
    if not notes:
        return data, []                  # nothing to remove: leave the zip byte for byte as it was
    return new, notes

# ------------------------------------------------------ --check (read only) ---
ROT_EXIF = (b'Exif\x00\x00MM\x00\x2a\x00\x00\x00\x08\x00\x01\x01\x12\x00\x03\x00\x00\x00\x01').lower()
PDF_FIELDS = re.compile(rb'/(?:author|creator|producer|title|subject|keywords)\s*(?:\((?!\))|<(?!>))')
OFFICE_PROPS = re.compile(rb'<(?:dc:creator|cp:lastmodifiedby|dc:description|dc:title|dc:subject|cp:keywords|'
                          rb'cp:category|dcterms:created|dcterms:modified|cp:revision|application|company|'
                          rb'manager|template|totaltime|meta:generator|meta:initial-creator|meta:creation-date|'
                          rb'meta:editing-cycles|meta:editing-duration)\b[^>/]*>(?!author<)[^<\s][^<]*<')
PROPS_PARTS = ('docprops/core.xml', 'docprops/app.xml', 'docprops/custom.xml', 'meta.xml')

def c2pa_hit(low):
    return b'c2pa' in low and (b'jumb' in low or b'jumd' in low)

# (test, label, soft): soft findings are notes, not leftovers (unless --programs for program names)
MARKERS = [
    (c2pa_hit, "Content Credentials (C2PA)", False),
    (lambda l: b'x:xmpmeta' in l, "XMP", False),
    (lambda l: b'exif\x00\x00' in l, "EXIF", False),
    (lambda l: b'/ptex.' in l, "included-figure info (PTEX)", False),
    (lambda l: b'w14:docid' in l or b'w15:docid' in l, "Word document ID", False),
    (lambda l: b'8bim' in l, "Photoshop/IPTC data", False),
    (lambda l: PDF_FIELDS.search(l) is not None, "PDF author/creator/producer/title", False),
    (lambda l: b'__macosx/' in l or b'.ds_store' in l, "Mac extras", False),
    (lambda l: any(p in l for p in (b'libreoffice', b'openoffice', b'songti', b'pingfang', b'hiragino')),
     "program names", True),
]

def check_blobs(data, label, depth=0):
    """Yield (where, bytes) for the file itself, every file inside a zip, and a decompressed PDF."""
    yield label, data
    if depth >= 5:
        return
    if data[:4] == b'PK\x03\x04':
        try:
            z = zipfile.ZipFile(io.BytesIO(data)); items = z.infolist()
        except Exception:
            yield (label + " [zip could not be opened (damaged?), files inside not checked]").strip(), b''
            return
        yield (label + " file list" if label else "file list"), "\n".join(i.filename for i in items).encode('utf-8', 'replace')
        for i in items:
            if i.is_dir():
                continue
            here = (label + "/" if label else "") + i.filename
            if i.flag_bits & 1:
                yield here + " [password-protected, not checked]", b''
                continue
            try:
                raw = z.read(i.filename)
            except Exception:
                yield here + " [could not be read, not checked]", b''
                continue
            yield from check_blobs(raw, here, depth + 1)
    elif data[:5] == b'%PDF-':
        try:
            import pikepdf
        except ImportError:
            yield (label + " [PDF streams not checked: needs pikepdf, run sh install.sh]").strip(), b''
            return
        try:
            pdf = pikepdf.open(io.BytesIO(data)); buf = io.BytesIO()
            pdf.save(buf, compress_streams=False, stream_decode_level=pikepdf.StreamDecodeLevel.generalized,
                     object_stream_mode=pikepdf.ObjectStreamMode.disable)
            pdf.close()
            yield (label + " PDF streams" if label else "PDF streams"), buf.getvalue()
        except Exception:
            yield (label + " [PDF could not be opened: password or damage, streams not checked]").strip(), b''

def check_file(path, words, programs):
    """Returns (status, message): LEFT / NOTE / CLEAN / SKIP."""
    try:
        if os.path.getsize(path) > MAX_BYTES:
            return "SKIP", "too large to check (over 1 GB)"
        with open(path, 'rb') as f:
            data = f.read()
    except Exception as e:
        return "SKIP", "could not be read (%s)" % e
    found = {}; unchecked = []
    def add(label, soft, where):
        places = found.setdefault((label, soft), [])
        if where not in places: places.append(where)
    for where, blob in check_blobs(data, ""):
        where = where or "the file"
        if not blob:
            if '[' in where: unchecked.append(where)
            continue
        low = blob.lower()
        for test, label, soft in MARKERS:
            if test(low):
                if label == "EXIF" and low.count(b'exif\x00\x00') == low.count(ROT_EXIF):
                    add("EXIF (rotation only, kept on purpose)", True, where); continue
                add(label, soft and not (programs and label == "program names"), where)
        if where.lower().endswith(PROPS_PARTS) and OFFICE_PROPS.search(low):
            add("document properties (author/dates/program/revision)", False, where)
        for w in words:
            if w.lower() in low:
                add("word '%s'" % w.decode('utf-8', 'replace'), False, where)
    hard = [(l, p) for (l, s), p in found.items() if not s]
    soft = [(l, p) for (l, s), p in found.items() if s]
    def show(items):
        return "; ".join("%s [%s%s]" % (l, ", ".join(p[:2]), ", ..." if len(p) > 2 else "") for l, p in items)
    extra = ("; not checked: " + ", ".join(unchecked)) if unchecked else ""
    if hard:
        return "LEFT", show(hard) + (("; notes: " + show(soft)) if soft else "") + extra
    if soft or unchecked:
        return "NOTE", (show(soft) if soft else "nothing found in what could be read") + extra
    return "CLEAN", "nothing left"

# --------------------------------------------------------------- dispatch ----
def pixels_same(old, new, animated_ok=False):
    """True/False, or None when it cannot be checked."""
    try:
        from PIL import Image
    except ImportError:
        return None
    try:
        a = Image.open(io.BytesIO(old)); a.load()
    except Exception:
        return None
    try:
        b = Image.open(io.BytesIO(new)); b.load()
        if a.format not in ('MPO', 'JPEG') and getattr(a, 'n_frames', 1) != getattr(b, 'n_frames', 1):
            return False                 # (extra pictures hidden after a JPEG are dropped on purpose)
        return a.size == b.size and a.mode == b.mode and a.tobytes() == b.tobytes()
    except Exception:
        return False

IMAGE = {'.jpg': strip_jpeg, '.jpeg': strip_jpeg, '.jpe': strip_jpeg, '.jfif': strip_jpeg,
         '.png': strip_png, '.apng': strip_png, '.gif': strip_gif, '.webp': strip_webp}
MEMORY = {'.tif': strip_tiff, '.tiff': strip_tiff,
          '.heic': strip_heif, '.heif': strip_heif, '.hif': strip_heif, '.avif': strip_heif,
          '.mp3': strip_mp3, '.flac': strip_flac, '.wav': strip_wav, '.svg': strip_svg,
          '.pdf': strip_pdf,
          '.odt': strip_odf, '.ods': strip_odf, '.odp': strip_odf, '.odg': strip_odf,
          '.ott': strip_odf, '.ots': strip_odf, '.otp': strip_odf}
for _e in ('.docx', '.docm', '.dotx', '.dotm', '.xlsx', '.xlsm', '.xltx', '.xltm',
           '.pptx', '.pptm', '.potx', '.potm', '.ppsx', '.ppsm'):
    MEMORY[_e] = strip_ooxml
for _e in ('.doc', '.dot', '.xls', '.xlt', '.ppt', '.pps', '.pot'):
    MEMORY[_e] = strip_ole
for _e in ('.dng', '.cr2', '.nef', '.nrw', '.arw', '.sr2', '.pef', '.srw', '.orf', '.rw2'):
    MEMORY[_e] = strip_raw
MEMORY['.psd'] = MEMORY['.psb'] = strip_psd
MEMORY['.dxf'] = strip_dxf
MEMORY['.cr3'] = strip_cr3
MEMORY['.raf'] = strip_raf
MEMORY['.epub'] = strip_epub
MEMORY['.rtf'] = strip_rtf
MEMORY['.zip'] = strip_zip
VIDEO = {}
for _e in ('.mp4', '.m4v', '.mov', '.m4a', '.m4b', '.3gp', '.3g2', '.qt'):
    VIDEO[_e] = clean_mp4
for _e in ('.mkv', '.mka', '.mks', '.webm'):
    VIDEO[_e] = clean_mkv
VIDEO['.avi'] = clean_avi
for _e in ('.ogg', '.oga', '.ogv', '.opus'):
    VIDEO[_e] = clean_ogg
for _e in ('.wma', '.wmv', '.asf'):
    VIDEO[_e] = clean_asf
KNOWN_UNSUPPORTED = {
    '.dwg': "DWG cannot be cleaned by a script (renaming does not help); in the CAD app use Save As > DXF, then clean the .dxf",
    '.pages': "iWork not supported; export to .docx/.pdf and clean that",
    '.numbers': "iWork not supported; export to .xlsx and clean that",
    '.key': "iWork not supported; export to .pptx/.pdf and clean that",
    '.ai': "Illustrator files not supported",
}
SUPPORTED = set(IMAGE) | set(MEMORY) | set(VIDEO)

def process(path, dry):
    """Returns (status, message). status: OK / SKIP / FAIL."""
    ext = os.path.splitext(path)[1].lower()
    if ext in KNOWN_UNSUPPORTED:
        return "SKIP", KNOWN_UNSUPPORTED[ext]
    if ext not in SUPPORTED:
        return "SKIP", "unsupported type"
    if not dry and not os.access(path, os.W_OK):
        try:
            os.chmod(path, os.stat(path).st_mode | 0o200)       # clear read-only
        except Exception:
            pass
        if not os.access(path, os.W_OK):
            return "FAIL", "file is read-only and could not be unlocked"
    try:
        if ext in VIDEO:
            notes = VIDEO[ext](path, dry)
        else:
            if os.path.getsize(path) > MAX_BYTES:
                return "SKIP", "too large (over 1 GB)"
            with open(path, 'rb') as f:
                data = f.read()
            fn = IMAGE.get(ext) or MEMORY[ext]
            new, notes = fn(data)
            if new != data:
                if not new:
                    return "FAIL", "cleaning produced an empty file -- left untouched"
                if (ext in IMAGE or ext in ('.psd', '.psb')) and pixels_same(data, new) is False:
                    return "FAIL", "picture would change -- left untouched"
                if fn in (strip_heif, strip_raw, strip_ole, strip_cr3, strip_raf) and len(new) != len(data):
                    return "FAIL", "size would change -- left untouched"
                if not dry:
                    tmp = path + '.cleaning'
                    with open(tmp, 'wb') as f:
                        f.write(new)
                    try: os.chmod(tmp, os.stat(path).st_mode & 0o7777)
                    except Exception: pass
                    os.replace(tmp, path)
            else:
                notes = []
    except Skip as e:
        return "SKIP", str(e)
    except MemoryError:
        return "FAIL", "not enough memory -- left untouched"
    except Exception as e:
        return "FAIL", "%s -- left untouched" % (str(e) or e.__class__.__name__)
    if strip_xattrs(path, dry):
        notes.append("download-origin attributes")
    if not notes:
        return "OK", "already clean (nothing to remove)"
    return "OK", ("would remove: " if dry else "removed: ") + ", ".join(notes)

SKIP_DIRS = ('.app', '.photoslibrary', '.framework', '.bundle', '.xcodeproj', '.imovielibrary', '.fcpbundle')

def gather(root, recursive, explicit, all_types=False):
    found = []
    if recursive:
        for d, dirs, files in os.walk(root):
            dirs[:] = sorted(x for x in dirs if not x.startswith('.') and not x.lower().endswith(SKIP_DIRS)
                             and x != 'node_modules' and not os.path.exists(os.path.join(d, x, 'pyvenv.cfg')))
            for fn in sorted(files):
                found.append(os.path.join(d, fn))
    else:
        for fn in sorted(os.listdir(root)):
            found.append(os.path.join(root, fn))
    out = []
    for p in found:
        base = os.path.basename(p)
        if base.startswith('.') or os.path.islink(p) or not os.path.isfile(p):
            continue
        ext = os.path.splitext(base)[1].lower()
        if all_types or ext in SUPPORTED or ext in KNOWN_UNSUPPORTED:
            out.append(os.path.normpath(p))
    return out

def main(argv):
    recursive = True; dry = force = check = False; targets = []; opts = True; words = []
    k = 0
    while k < len(argv):
        a = argv[k]; k += 1
        if opts and a == '--': opts = False
        elif opts and a in ('-r', '-R', '--recursive'): recursive = True
        elif opts and a in ('-n', '--dry-run'): dry = True
        elif opts and a in ('-1', '--flat'): recursive = False
        elif opts and a == '--force': force = True
        elif opts and a in ('-rn', '-nr'): recursive = dry = True
        elif opts and a in ('-c', '--check'): check = True
        elif opts and a == '--programs': PROGRAMS[0] = True
        elif opts and (a == '--words' or a.startswith('--words=')):
            if a == '--words':
                if k >= len(argv):
                    print("--words needs a list, e.g.  --words \"Aly,LSU\""); return 2
                val = argv[k]; k += 1
            else:
                val = a.split('=', 1)[1]
            words += [w.strip().encode('utf-8') for w in val.split(',') if w.strip()]
        elif opts and a in ('-h', '--help'):
            print("Usage:  sh clean.sh [-n] [--flat] [--programs] [file-or-folder ...]\n"
                  "        sh clean.sh --check [--words \"a,b\"] [--programs] [file-or-folder ...]\n"
                  "  (nothing)   clean everything in the folder clean.sh sits in,\n"
                  "              including all folders inside it\n"
                  "  --flat      do not go into sub-folders\n"
                  "  -n          dry run: report what would be removed, change nothing\n"
                  "  --programs  also blank program names in Office files (LibreOffice\n"
                  "              theme name; Mac Chinese font names, which only matter\n"
                  "              if the document contains Chinese text)\n"
                  "  --check     change nothing: report what is LEFT in each file, looking\n"
                  "              inside zips, Office files and decompressed PDF streams\n"
                  "  --words     with --check: also report these words wherever they occur\n"
                  "              (text drawn on PDF pages is often encoded and may not match)\n"
                  "Files are cleaned IN PLACE -- work on copies.")
            return 0
        elif opts and a.startswith('-') and len(a) > 1 and not os.path.exists(a):
            print("Unknown option: %s   (try: sh clean.sh -h)" % a); return 2
        else:
            targets.append(a)
    files = []
    print("clean.sh v6")
    if not targets:
        root = os.environ.get('CLEAN_ROOT') or os.getcwd()
        real = os.path.realpath(root); home = os.path.realpath(os.path.expanduser('~'))
        risky = [home, os.path.dirname(home), os.sep] + [os.path.join(home, d) for d in
                 ('Desktop', 'Documents', 'Downloads', 'Pictures', 'Movies', 'Music', 'Library')]
        if real in [os.path.realpath(r) for r in risky] and not force and not check:
            print("clean.sh is sitting directly in  %s\n"
                  "Running it here would rewrite EVERY file in that whole folder.\n"
                  "Move clean.sh into the folder you want cleaned and run it there\n"
                  "(or add --force if you really mean it)." % real)
            return 2
        os.chdir(root)
        print("%s everything in: %s%s" % ("Checking" if check else "Cleaning", real,
                                         "  (and all folders inside it)" if recursive else ""))
        files = gather('.', recursive, False, all_types=check)
        if check:
            files = [f for f in files if os.path.basename(f) not in ('clean.sh', 'install.sh')]
        if not files:
            print("No %sfiles found here." % ("" if check else "supported "))
            return 1
    else:
        for t in targets:
            if os.path.isdir(t):
                files += gather(t, recursive, False, all_types=check)
            elif os.path.isfile(t):
                files.append(t)
            else:
                print("  SKIP %-30s not found" % t)
    width = min(40, max([len(f) for f in files] + [12]))
    if check:
        print("CHECK ONLY -- nothing will be changed.")
        counts = {"LEFT": 0, "NOTE": 0, "CLEAN": 0, "SKIP": 0}
        for p in files:
            status, msg = check_file(p, words, PROGRAMS[0])
            counts[status] += 1
            print("  %-5s %-*s  %s" % (status, width, p, msg))
            sys.stdout.flush()
        print("Done. %d clean, %d with leftovers, %d with notes only%s." % (
            counts["CLEAN"], counts["LEFT"], counts["NOTE"],
            (", %d skipped" % counts["SKIP"]) if counts["SKIP"] else ""))
        return 1 if counts["LEFT"] else 0
    if dry:
        print("DRY RUN -- nothing will be changed.")
    counts = {"OK": 0, "SKIP": 0, "FAIL": 0}; already = 0
    for p in files:
        status, msg = process(p, dry)
        counts[status] += 1
        if status == "OK" and msg.startswith("already"): already += 1
        print("  %-4s %-*s  %s" % (status, width, p, msg))
        sys.stdout.flush()
    bits = "%d %s" % (counts["OK"] - already, "would be cleaned" if dry else "cleaned")
    if already: bits += ", %d already clean" % already
    if counts["SKIP"]: bits += ", %d skipped" % counts["SKIP"]
    if counts["FAIL"]: bits += ", %d failed" % counts["FAIL"]
    print("Done. " + bits + ".")
    return 1 if counts["FAIL"] else 0

sys.exit(main(sys.argv[1:]))
PY
