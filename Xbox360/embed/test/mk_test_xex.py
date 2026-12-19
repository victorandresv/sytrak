#!/usr/bin/env python3
"""Writes a tiny Xbox 360 executable of our own, to test the core without a game.

It imports a few kernel functions, starts a quiet tone, waits until a button of
controller 1 is down, then paints a 1280x720 frame (red on top; below, the
buttons as a colour: green for A), hands it to the GPU through a ring buffer
and spins. Black until a button is pressed.

    python3 mk_test_xex.py test.xex
    python3 mk_test_xex.py test.iso    (a disc with it as default.xex)
    python3 mk_test_xex.py test.xex --now    (paint at once, for no controller)
"""
import struct
import sys

BASE = 0x82000000
HEADER, IMAGE = 0x1000, 0x10000
CODE, SLOTS = 0x1000, 0x800
CALLBACK = 0x2000  # the audio callback, in the code page
# (library, ordinal): MmAllocatePhysicalMemoryEx, VdInitializeRingBuffer,
# XAudioRegisterRenderDriverClient, XAudioSubmitRenderDriverFrame, XamInputGetState
IMPORTS = (("xboxkrnl.exe", 0x0BA), ("xboxkrnl.exe", 0x1C3),
           ("xboxkrnl.exe", 0x1F3), ("xboxkrnl.exe", 0x1F5), ("xam.xex", 0x191))
THUNKS = [BASE + SLOTS + 0x100 + 16 * i for i in range(len(IMPORTS))]
THUNK_ALLOC, THUNK_RING, THUNK_REGISTER, THUNK_SUBMIT, THUNK_INPUT = THUNKS

def be(*words):
    return struct.pack(">%dI" % len(words), *(w & 0xFFFFFFFF for w in words))


# ---- PowerPC ----
def li(d, v): return 0x38000000 | d << 21 | v & 0xFFFF
def lis(d, v): return 0x3C000000 | d << 21 | v & 0xFFFF
def addi(d, a, v): return 0x38000000 | d << 21 | a << 16 | v & 0xFFFF
def addis(d, a, v): return 0x3C000000 | d << 21 | a << 16 | v & 0xFFFF
def ori(a, s, v): return 0x60000000 | s << 21 | a << 16 | v & 0xFFFF
def stw(s, off, a): return 0x90000000 | s << 21 | a << 16 | off & 0xFFFF
def stwu(s, off, a): return 0x94000000 | s << 21 | a << 16 | off & 0xFFFF
def lwz(d, off, a): return 0x80000000 | d << 21 | a << 16 | off & 0xFFFF
def lhz(d, off, a): return 0xA0000000 | d << 21 | a << 16 | off & 0xFFFF
def cmpwi(a, v): return 0x2C000000 | a << 16 | v & 0xFFFF
def beq(at, target): return 0x41820000 | (target - at) & 0xFFFC
def slwi(a, s, n): return 0x54000000 | s << 21 | a << 16 | n << 11 | (31 - n) << 1
def or_(a, s, b): return 0x7C000378 | s << 21 | a << 16 | b << 11
def mr(a, s): return 0x7C000378 | s << 21 | a << 16 | s << 11
def low29(a, s): return 0x54000000 | s << 21 | a << 16 | 3 << 6 | 31 << 1
def mtctr(s): return 0x7C0903A6 | s << 21
SYNC = 0x7C0004AC
MFLR_R12, MTLR_R12, BLR = 0x7D8802A6, 0x7D8803A6, 0x4E800020


def bl(at, target):
    return 0x48000001 | (target - at) & 0x03FFFFFC


def callback():
    """Called for each audio frame wanted; r3 points at the block's address."""
    code = [MFLR_R12, stw(12, -8, 1), 0x94210000 | -0x60 & 0xFFFF,
            lwz(5, 0, 3), lwz(3, 0x4008, 5), addis(4, 5, 1)]
    code.append(bl(BASE + CALLBACK + 4 * len(code), THUNK_SUBMIT))
    code += [addi(1, 1, 0x60), lwz(12, -8, 1), MTLR_R12, BLR]
    return be(*code)


def program():
    code = []
    emit = code.extend

    def call(target):
        emit([bl(BASE + CODE + 4 * len(code), target)])

    def load(reg, value):
        emit([lis(reg, value >> 16), ori(reg, reg, value)])

    # r3 = MmAllocatePhysicalMemoryEx(0, 8 MB, RW | 64K pages, 0, ~0, 64K)
    emit([li(3, 0), lis(4, 0x80)])
    load(5, 0x20000004)
    emit([li(6, 0), li(7, -1), lis(8, 1)])
    call(THUNK_ALLOC)
    emit([mr(31, 3), low29(30, 3)])  # r31 virtual, r30 physical (the ring)
    # VdInitializeRingBuffer(physical, 11) -> 16 KB
    emit([mr(3, 30), li(4, 11)])
    call(THUNK_RING)
    # audio: 6 channels of 256 floats, a 375 Hz square wave, 64 KB into the block
    emit([addis(9, 31, 1), addi(9, 9, -4)])
    for half in range(6 * 256 // 64):
        load(10, 0x3DCCCCCD if half % 2 == 0 else 0xBDCCCCCD)  # +-0.1
        emit([li(11, 64), mtctr(11), stwu(10, 4, 9), 0x4200FFFC])
    # XAudioRegisterRenderDriverClient({callback, block}, &handle)
    load(10, BASE + CALLBACK)
    emit([stw(10, 0x4000, 31), stw(31, 0x4004, 31)])
    emit([addi(3, 31, 0x4000), addi(4, 31, 0x4008)])
    call(THUNK_REGISTER)
    # do { XamInputGetState(0, gamepad, &state); } while (!state.buttons);
    wait = 4 * len(code)
    emit([li(3, 0), li(4, 1), addi(5, 31, 0x4010)])
    call(THUNK_INPUT)
    emit([lhz(26, 0x4014, 31), cmpwi(26, 0)])
    emit([beq(4 * len(code), wait)])
    if "--now" in sys.argv:
        code[wait // 4:] = [li(26, 0x1000)]  # as if A were down
    # the frame, 1 MB into the block
    emit([addis(9, 31, 0x10), addi(9, 9, -4)])
    for colour in (0xFF0000C0, None):  # R is the low byte: red, then the buttons
        if colour is None:
            emit([slwi(26, 26, 3), lis(10, 0xFF00), or_(10, 10, 26)])
        else:
            load(10, colour)
        load(11, 1280 * 360)
        emit([mtctr(11), stwu(10, 4, 9), 0x4200FFFC])  # loop: stwu; bdnz loop
    emit([addis(29, 30, 0x10)])  # r29 = frame, physical

    ring = []

    def put(value=None, reg=None):
        offset = 4 * len(ring)
        ring.append(0)
        if reg is None:
            load(10, value)
            reg = 10
        emit([stw(reg, offset, 31)])

    put(0x00054800)  # write 6 registers: texture fetch constant 0
    put(2 | (1280 // 32) << 22)  # texture, linear, pitch
    emit([ori(28, 29, 6 | 2 << 6)])  # 8_8_8_8, swapped 8-in-32
    put(reg=28)
    put(1279 | 719 << 13)
    put(0x688 << 1)  # identity swizzle
    put(0)
    put(1 << 9)  # 2D
    put(0xC0036400)  # PM4_XE_SWAP, 4 words
    put(0x53574150)  # 'SWAP'
    put(reg=29)
    put(1280)
    put(720)
    # CP_RB_WPTR
    emit([SYNC, lis(12, 0x7FC8), li(11, len(ring)), stw(11, 0x714, 12)])
    emit([0x48000000])  # b .
    return be(*code)


def image():
    data = bytearray(IMAGE)

    def at(offset, blob):
        data[offset:offset + len(blob)] = blob

    at(0, b"MZ")
    at(0x3C, struct.pack("<I", 0x80))
    at(0x80, b"PE\0\0" + struct.pack("<HHIIIHH", 0x01F2, 0, 0, 0, 0, 0xE0, 0x0102))
    optional = bytearray(0xE0)
    struct.pack_into("<H", optional, 0, 0x10B)
    struct.pack_into("<I", optional, 28, BASE)
    struct.pack_into("<I", optional, 56, IMAGE)
    struct.pack_into("<H", optional, 68, 14)  # subsystem: Xbox
    struct.pack_into("<I", optional, 92, 16)
    at(0x98, optional)
    # import records: a slot (type 0) and a thunk (type 1) per function
    for i, (thunk, (name, ordinal)) in enumerate(zip(THUNKS, IMPORTS)):
        library = 0 if name == "xboxkrnl.exe" else 1
        at(SLOTS + 4 * i, be(library << 16 | ordinal))
        at(thunk - BASE, be(0x01000000 | library << 16 | ordinal))
    at(CODE, program())
    at(CALLBACK, callback())
    return bytes(data)


def header():
    data = bytearray(HEADER)

    def at(offset, blob):
        data[offset:offset + len(blob)] = blob

    names = [b"xboxkrnl.exe".ljust(16, b"\0"), b"xam.xex".ljust(8, b"\0")]
    libraries = b""
    for index, name in enumerate(("xboxkrnl.exe", "xam.xex")):
        records = []
        for i, thunk in enumerate(THUNKS):
            if IMPORTS[i][0] == name:
                records += [BASE + SLOTS + 4 * i, thunk]
        libraries += be(0x28 + 4 * len(records)) + bytes(20) + be(0, 0, 0)
        libraries += struct.pack(">HH", index, len(records)) + be(*records)
    table = b"".join(names)
    imports = be(12 + len(table) + len(libraries), len(table), len(names)) + table + libraries

    security, format_info, import_info, execution = 0x200, 0x500, 0x600, 0x700
    options = [
        (0x000003FF, format_info),
        (0x00010100, BASE + CODE),
        (0x00010201, BASE),
        (0x000103FF, import_info),
        (0x00020200, 0x10000),
        (0x00040006, execution),
    ]
    at(0, b"XEX2" + be(1, HEADER, 0, security, len(options)))
    at(0x18, b"".join(be(*pair) for pair in options))
    at(security, be(0x19C, IMAGE))
    at(security + 0x110, be(BASE))
    at(security + 0x178, be(0xFFFFFFFF, 0xFFFFFFFF, 1, 1 << 4 | 1))  # one code page
    at(format_info, be(8, 0))  # not encrypted, not compressed
    at(import_info, imports)
    at(execution, be(0, 0, 0, 0x4F454343, 0, 0))  # title id 'OECC'
    return bytes(data)


def disc(xex):
    """An Xbox 360 game partition holding xex as default.xex."""
    data = bytearray(34 * 2048)
    data[32 * 2048:32 * 2048 + 28] = b"MICROSOFT*XBOX*MEDIA" + struct.pack("<II", 33, 2048)
    name = b"default.xex"
    entry = struct.pack("<HHIIBB", 0, 0, 34, len(xex), 0x80, len(name)) + name
    data[33 * 2048:34 * 2048] = entry.ljust(2048, b"\xff")
    return bytes(data) + xex + bytes(-len(xex) % 2048)


if __name__ == "__main__":
    xex = header() + image()
    with open(sys.argv[1], "wb") as out:
        out.write(disc(xex) if sys.argv[1].endswith(".iso") else xex)
