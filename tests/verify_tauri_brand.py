"""Check the real committed ICO frames used by the EXE, tray and installer."""
import struct
from pathlib import Path

root = Path(__file__).resolve().parent.parent
icon = (root / "src-tauri" / "icons" / "icon.ico").read_bytes()
assert struct.unpack_from("<3H", icon) == (0, 1, 9)
expected = [16, 20, 24, 32, 40, 48, 64, 128, 256]
for i, size in enumerate(expected):
    width, height, colors, reserved, planes, bpp, length, offset = struct.unpack_from("<4B2H2I", icon, 6 + i * 16)
    assert (width or 256, height or 256, colors, reserved, planes, bpp) == (size, size, 0, 0, 1, 32)
    assert 6 + len(expected)*16 <= offset < offset + length <= len(icon)
    if size <= 64:
        assert struct.unpack_from("<3I2H", icon, offset) == (40, size, 2 * size, 1, 32)
        for x,y in [(0,0),(size-1,0),(0,size-1),(size-1,size-1)]:
            assert icon[offset+40+4*(size*y+x)+3] == 0
    else:
        assert icon[offset:offset+8] == b"\x89PNG\r\n\x1a\n"
        assert struct.unpack_from(">II",icon,offset+16) == (size,size)
print("PASS: Windows brand resource dimensions 16/20/24/32/40/48/64/128/256")
