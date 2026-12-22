#!/usr/bin/env python3
"""Writes our own minimal PS3 executable, used to check the core without a game.

It shows red on top and green below (blue while cross is held) and plays a quiet
375 Hz square wave. usage: mk_test_elf.py out.elf [path/to/llvm-bin]
"""
import hashlib, pathlib, struct, subprocess, sys, tempfile

CODE, DATA = 0x10000, 0x20000
LLVM = pathlib.Path(sys.argv[2] if len(sys.argv) > 2 else "/opt/homebrew/opt/llvm/bin")

def nid(name):
    suffix = bytes.fromhex("6759659904250490566427499489741A")
    return struct.unpack("<I", hashlib.sha1(name.encode() + suffix).digest()[:4])[0]

data = bytearray()
sym = {}

def put(name, blob, align=8):
    data.extend(bytes(-len(data) % align))
    sym[name] = DATA + len(data)
    data.extend(blob)
    return sym[name]

# Variables the program writes
for name, size in (("mem_handle", 4), ("mem_addr", 8), ("ctx", 4), ("dma", 8), ("drv", 8), ("rep", 8),
                   ("port", 4), ("portcfg", 32), ("pad", 132), ("device", 8), ("device2", 8)):
    put(name, bytes(size))
put("audio_param", struct.pack(">QQQfI", 2, 8, 0, 1.0, 0))

# Imports
libs = {"sys_io": ["cellPadInit", "cellPadGetData"],
        "cellAudio": ["cellAudioInit", "cellAudioPortOpen", "cellAudioGetPortConfig", "cellAudioPortStart"]}
entries = []
for lib, funcs in libs.items():
    name = put("name_" + lib, lib.encode() + b"\0")
    nids = put("nids_" + lib, b"".join(struct.pack(">I", nid(f)) for f in funcs))
    addrs = put("addrs_" + lib, bytes(4 * len(funcs)))
    for i, f in enumerate(funcs):
        sym[f] = addrs + 4 * i
    entries.append(struct.pack(">BBHHHHHBB2xIIIIIII", 0x2C, 0, 1, 9, len(funcs), 0, 0, 0, 0,
                               name, nids, addrs, 0, 0, 0, 0))
stubs = put("libstub", b"".join(entries))
stubs_end = stubs + len(b"".join(entries))
put("proc_param", struct.pack(">9I", 0x24, 0x13BCC5F6, 0x00330000, 0x00360001, 1001, 0x100000, 0x100000, 0, 0))
put("prx_param", struct.pack(">8IHHI", 0x40, 0x1B434CEC, 4, 0, stubs_end, stubs_end, stubs, stubs_end, 0x101, 0, 0) + bytes(0x40 - 40))
put("entry", struct.pack(">II", CODE, 0))

def la(reg, name, extra=0):
    value = sym[name] + extra
    return f"lis {reg},{value >> 16}\n ori {reg},{reg},{value & 0xFFFF}"

def call(name):
    return f"{la(12, name)}\n lwz 12,0(12)\n lwz 0,0(12)\n lwz 2,4(12)\n mtctr 0\n bctrl"

def syscall(number):
    return f"li 11,{number}\n sc"

def word(reg, value):
    return f"lis {reg},{(value >> 16) - (0x10000 if value & 0x80000000 else 0)}\n ori {reg},{reg},{value & 0xFFFF}"

def attribute(package, a3, a4_setup, a5_setup):
    return f"""{la(3, 'ctx')}
 lwz 3,0(3)
 li 4,{package}
 li 5,{a3}
 {a4_setup}
 {a5_setup}
 li 8,0
 {syscall(674)}"""

HALF = 1280 * 360
RED, GREEN, BLUE = 0xFFFF0000, 0xFF00FF00, 0xFF0000FF

SECOND = 0x400000  # offset of the second display buffer

def screen(offset, lower):
    return f"""
 {word(4, offset)}
 add 3,20,4
 {word(4, HALF)}
 {word(5, RED)}
 bl fill
 {word(4, offset + HALF * 4)}
 add 3,20,4
 {word(4, HALF)}
 {word(5, lower)}
 bl fill"""

# r20 = screen memory, r25 = offset of the buffer to show, r27 = audio buffer
asm = f"""
 stdu 1,-256(1)
 {la(3, 'mem_handle')}
 {la(4, 'mem_addr')}
 lis 5,0x100
 li 6,0
 li 7,0
 li 8,0
 li 9,0
 {syscall(668)}
 {la(3, 'device')}
 {la(4, 'device2')}
 li 5,8
 {syscall(675)}
 {la(3, 'ctx')}
 {la(4, 'dma')}
 {la(5, 'drv')}
 {la(6, 'rep')}
 {la(7, 'mem_handle')}
 lwz 7,0(7)
 li 8,0
 {syscall(670)}
 {la(3, 'mem_addr')}
 ld 20,0(3)
{screen(0, GREEN)}
{screen(SECOND, BLUE)}
 {attribute(0x104, 0, "li 6,1280" + chr(10) + " sldi 6,6,32" + chr(10) + " ori 6,6,720",
            "li 7,5120" + chr(10) + " sldi 7,7,32")}
 {attribute(0x104, 1, "li 6,1280" + chr(10) + " sldi 6,6,32" + chr(10) + " ori 6,6,720",
            "li 7,5120" + chr(10) + " sldi 7,7,32" + chr(10) + " oris 7,7," + str(SECOND >> 16))}
 li 3,1
 {call('cellPadInit')}
 {call('cellAudioInit')}
 {la(3, 'audio_param')}
 {la(4, 'port')}
 {call('cellAudioPortOpen')}
 {la(3, 'port')}
 lwz 3,0(3)
 {la(4, 'portcfg')}
 {call('cellAudioGetPortConfig')}
 {la(3, 'portcfg', 28)}
 lwz 27,0(3)
 {la(3, 'port')}
 lwz 3,0(3)
 {call('cellAudioPortStart')}
 li 25,0
loop:
 li 3,0
 {la(4, 'pad')}
 {call('cellPadGetData')}
 {la(4, 'pad')}
 lwz 5,0(4)
 cmpwi 5,0
 beq draw
 lhz 6,10(4)
 li 25,0
 andi. 6,6,0x40
 beq draw
 {word(25, SECOND)}
draw:
 addi 3,27,-4
 li 4,4096
 mtctr 4
 li 5,0
 {word(8, 0x3DCCCCCD)}
 {word(9, 0xBDCCCCCD)}
wave:
 mr 7,8
 andi. 6,5,128
 beq store
 mr 7,9
store:
 stwu 7,4(3)
 addi 5,5,1
 bdnz wave
 {attribute(0x102, 0, "mr 6,25", "li 7,0")}
 li 3,16000
 {syscall(141)}
 b loop
fill:
 mtctr 4
 addi 3,3,-4
fill_next:
 stwu 5,4(3)
 bdnz fill_next
 blr
"""

with tempfile.TemporaryDirectory() as tmp:
    src, obj, raw = (pathlib.Path(tmp) / n for n in ("t.s", "t.o", "t.bin"))
    src.write_text(".text\n" + asm)
    subprocess.run([LLVM / "llvm-mc", "-triple=powerpc64-unknown-linux-gnu", "-filetype=obj", "-o", obj, src], check=True)
    relocations = subprocess.run([LLVM / "llvm-readobj", "-r", obj], capture_output=True, text=True, check=True).stdout
    assert "R_PPC" not in relocations, relocations
    subprocess.run([LLVM / "llvm-objcopy", "-O", "binary", "--only-section=.text", obj, raw], check=True)
    code = raw.read_bytes()

def phdr(kind, flags, offset, vaddr, size, memsize, align):
    return struct.pack(">II6Q", kind, flags, offset, vaddr, vaddr, size, memsize, align)

headers = [
    phdr(1, 0x400005, CODE, CODE, len(code), len(code), 0x10000),
    phdr(1, 0x600006, DATA, DATA, len(data), len(data), 0x10000),
    phdr(0x60000001, 0, DATA + sym["proc_param"] - DATA, sym["proc_param"], 0x24, 0x24, 8),
    phdr(0x60000002, 0, DATA + sym["prx_param"] - DATA, sym["prx_param"], 0x40, 0x40, 8),
]
ident = b"\x7fELF" + bytes([2, 2, 1, 0x66]) + bytes(8)
elf = bytearray(ident + struct.pack(">HHIQQQIHHHHHH", 2, 21, 1, sym["entry"], 64, 0, 0, 64, 56, len(headers), 0, 0, 0))
elf += b"".join(headers)
elf += bytes(CODE - len(elf)) + code
elf += bytes(DATA - len(elf)) + data
pathlib.Path(sys.argv[1]).write_bytes(elf)
print(f"{sys.argv[1]}: {len(code)} bytes of code, {len(data)} of data")
