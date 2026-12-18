#!/usr/bin/env python3
"""Links xemu as a library: the objects of a finished xemu build, with its window, audio output and
offscreen-context files swapped for the ones in embed/. Usage: link_engine.py <out dir> [--harness]"""
import json
import os
import shlex
import shutil
import subprocess
import sys

ROOT = os.path.dirname(os.path.abspath(__file__))
BUILD = os.path.join(ROOT, "xemu", "build")
EMBED = os.path.join(ROOT, "embed")

# object of the xemu link -> nothing: replaced by ours, or not wanted in a library
DROP = {
    "libsystem.a.p/ui_xemu.c.o",                               # embed/xemu_embed.c
    "libsystem.a.p/ui_xemu-settings.cc.o",                     # rebuilt below with another data folder
    "libqemu-i386-softmmu.a.p/hw_xbox_mcpx_apu_monitor.c.o",  # embed/apu_monitor.c
    "qemu-system-i386-unsigned.p/system_main.c.o",             # main()
}
# our source -> (xemu source whose compile command it borrows, extra flags)
OURS = {
    os.path.join(EMBED, "xemu_embed.c"): ("ui/xemu.c", []),
    os.path.join(EMBED, "apu_monitor.c"): ("hw/xbox/mcpx/apu/monitor.c",
                                           ["-I" + os.path.join(ROOT, "xemu/hw/xbox/mcpx/apu")]),
    os.path.join(EMBED, "gl_cgl.c"): ("gloffscreen/sdl.c", []),
    os.path.join(EMBED, "rcu_embed.c"): ("util/rcu.c", []),
    os.path.join(ROOT, "xemu/ui/xemu-settings.cc"): ("ui/xemu-settings.cc",
                                                     ["-DSDL_GetPrefPath=xemu_embed_pref_path"]),
}


def self_contained(library, out):
    """Copies the MacPorts libraries the engine needs beside it and makes every reference relative."""
    ports = os.path.join(ROOT, "xemu/macos-libs/arm64")
    pending, done = [library], set()
    while pending:
        binary = pending.pop()
        listing = subprocess.run(["otool", "-L", binary], check=True, capture_output=True, text=True).stdout
        changes = []
        for line in listing.splitlines()[1:]:
            path = line.split()[0]
            if not path.startswith("/opt/local/"):
                continue
            name = os.path.basename(path)
            changes += ["-change", path, "@loader_path/" + name]
            if name not in done:
                done.add(name)
                copy = os.path.join(out, name)
                shutil.copyfile(os.path.realpath(ports + path), copy)
                subprocess.run(["install_name_tool", "-id", "@rpath/" + name, copy], check=True,
                               stderr=subprocess.DEVNULL)
                pending.append(copy)
        if changes:
            subprocess.run(["install_name_tool", *changes, binary], check=True, stderr=subprocess.DEVNULL)
    for name in [os.path.basename(library), *done]:
        subprocess.run(["codesign", "--force", "--sign", "-", os.path.join(out, name)], check=True,
                       stderr=subprocess.DEVNULL)


def main():
    out = os.path.abspath(sys.argv[1])
    os.makedirs(out, exist_ok=True)
    database = json.load(open(os.path.join(BUILD, "compile_commands.json")))
    objects = []
    for source, (like, extra) in OURS.items():
        entry = next(e for e in database if e["file"].endswith(like))
        command = entry.get("arguments") or shlex.split(entry["command"])
        obj = os.path.join(out, os.path.basename(source) + ".o")
        new, skip = [], False
        for i, arg in enumerate(command):
            if skip:
                skip = False
            elif arg in ("-o", "-MF", "-MQ"):
                skip = True
            elif arg in ("-MD", "-c") or arg == entry["file"]:
                pass
            else:
                new.append(arg)
        subprocess.run(new + extra + ["-I" + EMBED, "-c", source, "-o", obj], cwd=entry["directory"], check=True)
        objects.append(obj)

    ninja = subprocess.run(["ninja", "-t", "commands", "qemu-system-i386"], cwd=BUILD, check=True,
                           capture_output=True, text=True).stdout.splitlines()
    link = shlex.split(next(line for line in ninja if " -o qemu-system-i386-unsigned " in line))
    library = os.path.join(out, "libxemu.dylib")
    new, skip = [], False
    for arg in link:
        if skip:
            skip = False
        elif arg == "-o":
            skip = True
        elif arg in DROP or arg.startswith("-Wl,-rpath,"):
            pass
        else:
            new.append(arg)
    exports = os.path.join(out, "exports.txt")
    open(exports, "w").write("_xemu_embed_*\n")
    subprocess.run(new[:1] + ["-dynamiclib", "-o", library, "-install_name", "@rpath/libxemu.dylib",
                              "-Wl,-exported_symbols_list," + exports]
                   + objects + new[1:], cwd=BUILD, check=True)
    self_contained(library, out)
    print(library)

    if "--harness" in sys.argv:
        harness = os.path.join(out, "embed_test")
        subprocess.run(["clang", "-O2", "-arch", "arm64", "-I" + EMBED, "-o", harness,
                        os.path.join(EMBED, "test/embed_test.c"), "-Wl,-rpath," + out], check=True)
        subprocess.run(["codesign", "-s", "-", "--force", "--entitlements",
                        os.path.join(EMBED, "test/test.entitlements"), harness], check=True)
        print(harness)


if __name__ == "__main__":
    main()
