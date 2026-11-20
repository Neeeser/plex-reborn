# Name the Objective-C methods in a stripped arm64 binary, such as PlexMobile.
# Usage: uv run --with lief python -I scripts/objc-methods.py <binary> <offset>...   (crash report offsets, hex)
#        uv run --with lief python -I scripts/objc-methods.py <binary> --dump <Class>...
# An offset maps to the nearest method that starts before it, so an offset far
# from its method may belong to a block or C function in between.
import sys, struct, bisect, lief
b = lief.parse(sys.argv[1]); BASE = 0x100000000
segs = [(s.virtual_address, s.virtual_size, s.file_offset, s.file_size) for s in b.segments]
data = open(sys.argv[1], 'rb').read()
def off(va):
    for v, vs, fo, fs in segs:
        if v <= va < v + fs: return fo + va - v
    return None
def ptr(va):
    o = off(va); raw = struct.unpack_from('<Q', data, o)[0]
    if raw >> 63: return None  # bind to another library
    t = raw & 0xFFFFFFFFF
    return t + BASE if t < BASE else t
def u32(va): return struct.unpack_from('<I', data, off(va))[0]
def i32(va): return struct.unpack_from('<i', data, off(va))[0]
def cstr(va):
    o = off(va); return data[o:data.index(b'\0', o)].decode(errors='replace')
rows = []
def methods(ml, cname, kind):
    if not ml: return
    ml &= ~3; ef = u32(ml); n = u32(ml + 4); es = ef & 0xFFFC
    for i in range(n):
        e = ml + 8 + i * es
        if ef & 0x80000000:
            selref = e + i32(e); name = cstr(ptr(selref)) if (ef & 0x40000000) == 0 else cstr(selref)
            imp = e + 8 + i32(e + 8)
        else:
            name = cstr(ptr(e)); imp = ptr(e + 16)
        if imp: rows.append((imp, f"{kind}[{cname} {name}]", cstr(e + 4 + i32(e + 4)) if ef & 0x80000000 else cstr(ptr(e + 8))))
def cls(c, kind):
    ro = ptr(c + 32)
    if not ro: return None
    ro &= ~7
    name = cstr(ptr(ro + 24)); methods(ptr(ro + 32), name, kind); return name
bad = 0
sec = b.get_section('__objc_classlist')
for i in range(sec.size // 8):
    c = ptr(sec.virtual_address + i * 8)
    if not c: continue
    try:
        cls(c, '-'); meta = ptr(c)
        if meta: cls(meta, '+')
    except (TypeError, ValueError, struct.error): bad += 1
cat = b.get_section('__objc_catlist')
if cat:
    for i in range(cat.size // 8):
        try:
            c = ptr(cat.virtual_address + i * 8); name = cstr(ptr(c))
            methods(ptr(c + 16), name + '(cat)', '-'); methods(ptr(c + 24), name + '(cat)', '+')
        except (TypeError, ValueError, struct.error): bad += 1
rows.sort(); addrs = [r[0] for r in rows]
if len(sys.argv) > 2 and sys.argv[2] == '--dump':
    want = sys.argv[3:]
    for a, n, t in rows:
        if a >= BASE and n.isprintable() and any(n[2:].startswith(w + ' ') or n[2:].startswith(w + '(') for w in want): print(hex(a - BASE), n, t)
    sys.exit()
print(len(rows), 'methods,', bad, 'classes skipped', file=sys.stderr)
for o in sys.argv[2:]:
    a = BASE + int(o, 16); i = bisect.bisect_right(addrs, a) - 1
    print(o, rows[i][1], '+' + hex(a - rows[i][0]))
