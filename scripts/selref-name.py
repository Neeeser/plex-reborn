# Print the selector name stored at each selector-reference address in an arm64 binary.
# Usage: uv run --with lief python -I scripts/selref-name.py <binary> <address>...  (hex, from a disassembled objc_msgSend stub)
import sys, struct, lief
b = lief.parse(sys.argv[1]); BASE = 0x100000000
data = open(sys.argv[1], 'rb').read()
def off(va):
    for s in b.segments:
        if s.virtual_address <= va < s.virtual_address + s.file_size: return s.file_offset + va - s.virtual_address
for a in sys.argv[2:]:
    va = int(a, 16); raw = struct.unpack_from('<Q', data, off(va))[0] & 0xFFFFFFFFF
    t = raw + BASE if raw < BASE else raw; o = off(t)
    print(a, data[o:data.index(b'\0', o)].decode())
