#!/usr/bin/env python3
"""derpc: compiles Derplang programs to x86 machine code and builds a bootable image.

    python3 derpc.py -o derpos.img derpos.derp jesse/*.derp

Every token position in a program gets its own code label, because the original
interpreter walks token by token and lets you jump to a token number.
"""
import argparse, os, re, struct, subprocess, sys, tempfile
import lz4.block                    # pip install lz4

HERE = os.path.dirname(os.path.abspath(__file__))
SRC = os.path.join(HERE, "src")
FLOPPY, MB = 1474560, 1 << 20
STRMAX = 0x80000                    # must match runtime.asm
JIT = 0x100000 + 32 * STRMAX        # room for programs typed at the prompt

# command: (argument count, index of the argument it writes or None, writes a string)
OPS = {
    "va": (2, 0, False), "ou": (1, None, False), "co": (3, 0, True),
    "ad": (3, 0, False), "su": (3, 0, False), "mu": (3, 0, False), "di": (3, 0, False),
    "ip": (1, 0, True), "ra": (3, 0, False), "la": (1, None, False),
    "go": (1, None, False), "eq": (4, None, False), "gt": (4, None, False),
    "lt": (4, None, False), "fo": (2, None, False),
    # DerpOS extensions: uppercase, so that ordinary words don't run as commands
    "PR": (1, None, False), "CL": (0, None, False), "TC": (1, None, False),
    "NU": (2, 0, False), "TI": (1, 0, True), "RU": (2, 0, False),
    "RB": (0, None, False), "PW": (0, None, False), "TR": (1, None, False), "KY": (1, None, False),
    "DE": (2, 0, False), "WA": (1, None, False), "UT": (1, 0, False), "MM": (2, 0, False),
    "LE": (2, 0, False), "CH": (2, 0, True), "CU": (4, 0, True), "FI": (3, 0, False), "FR": (3, 0, False),
    "WO": (2, 0, True), "RE": (2, 0, True), "GK": (1, 0, True), "HS": (1, None, False),
    "SA": (3, 0, False), "LO": (2, 0, True), "ER": (2, 0, False), "LI": (2, 0, True),
}
COMPARE = ("eq", "gt", "lt")
CONTROL = COMPARE + ("la", "go", "fo", "TR")
NUMBER = re.compile(r"[ \t]*[+-]?(\d+\.?\d*|\.\d+)([eE][+-]?\d+)?[ \t]*\Z", re.A)


def op_table():
    """What the compiler inside DerpOS needs to know about each command."""
    kinds = {"la": 2, "go": 3, "eq": 4, "gt": 4, "lt": 4, "fo": 5}
    out = ["optable:"]
    for op, (arity, dst, is_str) in OPS.items():
        kind = kinds.get(op, 0 if dst is not None else 1) | (16 if is_str else 0)
        out += [f"db '{op}', {arity}, {kind}", "dd " + ("0" if op == "fo" else f"op_{op.lower()}")]
    return out + ["dd 0, 0"]


def encode(text):
    """Text as screen characters. The ratio sign (U+2236) prints as a colon, because a
    real colon always splits Derplang text."""
    return text.encode("latin-1", "ignore") if text.isascii() else text.replace("\u2236", "\xa0").encode("cp437")


def tonumber(text):
    return float(text) if NUMBER.match(text) else None


def tokenize(source):
    """Split like the original: on colons, dropping empty fields, then newlines."""
    return [t.replace("\n", "") for t in source.replace("\r", "").split(":") if t]


class Program:
    def __init__(self, name, source, warn):
        self.name, self.t = name, tokenize(source)
        self.warn = lambda msg: warn(f"{name}: {msg}")
        self.slots, self.out = {}, []
        self.labels, self.assigned, self.strings = {}, set(), set()
        self.scan()

    def args(self, i, n):
        a = self.t[i + 1:i + 1 + n]
        return a if len(a) == n else None

    def scan(self):
        for i, tok in enumerate(self.t):
            if tok not in OPS:
                continue
            arity, dst, is_str = OPS[tok]
            a = self.args(i, arity)
            if a is None:
                self.warn(f"token {i+1} '{tok}' is missing arguments")
                continue
            if tok == "la":
                self.labels.setdefault(a[0], []).append(i + 1)
            if tok == "co":
                self.assigned.update(a)     # joining also defines unset operands
            elif dst is not None:
                self.assigned.add(a[dst])
            if is_str:
                self.strings.add(a[dst])
            if tok != "fo":
                for x in a:
                    if x in OPS:
                        self.warn(f"'{x}' is an argument of '{tok}' (token {i+1}) but will also run as a command")

    def slot(self, name):
        return f"{self.sym}_v{self.slots.setdefault(name, len(self.slots))}"

    def emit(self, *lines):
        self.out += ["    " + l for l in lines]

    def jump(self, target, ins="jmp"):
        """Jump to a label or token number. Unknown targets end the program."""
        n = tonumber(target)
        if n is not None:
            ok = n == int(n) and 1 <= n <= len(self.t)
            if not ok:
                self.warn(f"jump to token {target}, which does not exist")
            self.emit(f"{ins} {self.sym}_t{int(n)}" if ok else f"{ins} rt_exit")
        elif target in self.assigned or len(self.labels.get(target, ())) > 1:
            if ins == "jmp":
                self.emit(f"mov ebx, {self.slot(target)}", "jmp op_go")
            else:
                self.emit("jnc $+12", f"mov ebx, {self.slot(target)}", "jmp near op_go")
        elif target in self.labels:
            self.emit(f"{ins} {self.sym}_t{self.labels[target][0]}")
        else:
            self.emit(f"{ins} rt_exit")

    def operation(self, op, a):
        regs = ("eax", "ebx", "ecx", "edx") if OPS[op][1] is not None else ("ebx", "ecx")
        for r, x in zip(regs, a):
            self.emit(f"mov {r}, {self.slot(x)}")
        self.emit(f"call op_{op.lower()}")

    def compile(self, sym):
        self.sym = sym
        for i, tok in enumerate(self.t):
            self.out.append(f"{sym}_t{i+1}:")
            if tok not in OPS:
                continue
            a = self.args(i, OPS[tok][0])
            if a is None:
                self.emit("mov esi, e_args", "jmp rt_error")
            elif tok == "la":
                self.emit(f"mov eax, {self.slot(a[0])}", f"mov ecx, {i+1}", "call op_la")
            elif tok == "go":
                self.emit("call rt_tick")
                self.jump(a[0])
            elif tok == "TR":
                if a[0] not in self.labels:
                    sys.exit(f"derpc: {self.name}: TR needs a label, and '{a[0]}' is not one")
                self.emit(f"mov dword [trap], {sym}_t{self.labels[a[0]][0]}")
            elif tok in COMPARE:
                for x in a[:2]:
                    if tonumber(x) is None and x not in self.assigned and x not in self.labels:
                        self.warn(f"'{x}' (token {i+1}) is compared but never set; text needs a variable, e.g. va:{x}:{x}:")
                self.emit("call rt_tick")
                self.operation(tok, a[:2])
                self.jump(a[2], "jc near")
                self.jump(a[3])
            elif tok == "fo":
                self.loop(i, a)
            else:
                self.operation(tok, a)
        self.emit("jmp rt_exit")

    def loop(self, i, a):
        """fo runs its command n-1 times; the walk then reaches that command and
        runs it once more, which is how the original adds up to n."""
        cmd = a[1]
        inner = self.args(i + 2, OPS[cmd][0]) if cmd in OPS and cmd not in CONTROL else None
        if inner is None:
            sys.exit(f"derpc: {self.name}: fo (token {i+1}) can't repeat '{cmd}'")
        l = f"{self.sym}_f{i+1}"
        self.emit(f"mov ebx, {self.slot(a[0])}", "call to_int")
        self.out.append(l + ":")
        self.emit("dec eax", f"jle near {l}e", "push eax", "call rt_tick")
        self.operation(cmd, inner)
        self.emit("pop eax", f"jmp {l}")
        self.out.append(l + "e:")

    def data(self, buffers, text):
        s, out = self.sym, ["align 8", f"{self.sym}_slots:"]
        for name, idx in self.slots.items():
            num, raw = tonumber(name), encode(name)
            label = self.labels.get(name, [0])[0]
            flags = (num is not None) | (bool(label) << 1)
            buf = 0
            if name in self.strings:
                buffers.append(name)            # buffer 0 is the runtime's scratch space
                buf = f"strbufs+{STRMAX * len(buffers)}"
            lo, hi = struct.unpack("<II", struct.pack("<d", num or 0.0))
            out.append(f"{s}_v{idx}: dd 0,{flags},0,0,0,0,text+{len(text)},{len(raw)},{lo},{hi},{buf},{label}")
            text += raw
        out.append(f"{s}_jump:")
        for i in range(0, len(self.t), 16):
            out.append("dd " + ",".join(f"{s}_t{k+1}" for k in range(i, min(i + 16, len(self.t)))))
        return out


def unfold(source):
    """The same program with a line break before each command. The language ignores
    line breaks, so this compiles to the same thing."""
    out, toks, i = [], [t for t in source.split(":") if t], 0
    while i < len(toks):
        n = OPS.get(toks[i].replace("\n", ""), (0,))[0]
        out.append(":".join(toks[i:i + n + 1]) + ":")
        i += n + 1
    return "\n".join(out)


FILES, FILE_SECTORS = 64, 33        # must match runtime.asm


def make_files_disk(path):
    """A blank disk for saved files. Never touches one that exists."""
    with open(path, "xb") as f:
        f.write(b"DERPFS01".ljust((1 + FILES * FILE_SECTORS) * 512, b"\0"))


def build(paths, out, keep_asm=None):
    def warn(msg):
        print("derpc: warning:", msg, file=sys.stderr)
    # The runtime is loaded low; everything compiled goes above 1 MB, in section high.
    asm = [f'%include "{SRC}/runtime.asm"', f"section high align=512 vstart={MB}", "db 'DERPHIGH'"]
    table, buffers, text = ["align 4", "programs:"], [], bytearray()
    for k, path in enumerate(paths):
        name = os.path.splitext(os.path.basename(path))[0]
        with open(path, encoding="utf-8", newline="") as f:
            p = Program(name, f.read(), warn)
        p.compile(f"p{k}")
        asm += [f"; ==== {name}.derp"] + p.out + p.data(buffers, text)
        table.append(f"    dd text+{len(text)},{len(name)},p{k}_t1,p{k}_slots,{len(p.slots)},p{k}_jump,{len(p.t)},0")
        text += name.encode("cp437")
    with tempfile.TemporaryDirectory() as tmp:
        k_asm, k_txt, k_bin, b_bin = (os.path.join(tmp, f) for f in ("k.asm", "text", "k.bin", "b.bin"))
        asm += table + ["    dd 0"] + op_table() + [f'text: incbin "{k_txt}"', "align 4096", "strbufs:", "tmpbuf equ strbufs",
                f"jit_base equ strbufs+{STRMAX * (len(buffers) + 1)}"]
        for path in filter(None, (k_asm, keep_asm)):
            with open(path, "w") as f:
                f.write("\n".join(asm) + "\n")
        with open(k_txt, "wb") as f:
            f.write(text)
        subprocess.run(["nasm", "-f", "bin", "-I", SRC + "/", "-w-reloc-abs-dword", k_asm, "-o", k_bin], check=True)
        with open(k_bin, "rb") as f:
            kernel = f.read()
        split = kernel.index(b"DERPHIGH")
        low, high = bytearray(kernel[:split]), kernel[split:]
        if len(low) > 0x10000:
            sys.exit("derpc: the runtime is too big")
        packed = lz4.block.compress(high, mode="high_compression", compression=12, store_size=False)
        if len(packed) > 14 * MB:
            sys.exit("derpc: too much program for the loader")
        low += bytes(-len(low) % 512)
        sectors, count = len(low) // 512, (len(packed) + 511) // 512
        need = 1 + (len(high) + max(len(packed), STRMAX * (len(buffers) + 1) + JIT) + MB - 1) // MB
        struct.pack_into("<IIII", low, 4, 1 + sectors, count, len(packed), need)
        subprocess.run(["nasm", "-f", "bin", f"-DKSECT={sectors}", f"{SRC}/boot.asm", "-o", b_bin], check=True)
        with open(b_bin, "rb") as f:
            image = f.read() + low + packed
    size = FLOPPY if len(image) <= FLOPPY else -(-len(image) // MB) * MB
    with open(out, "wb") as f:
        f.write(image.ljust(size, b"\0"))
    print(f"{out}: {len(paths)} programs, {len(image):,} bytes used of {size:,}, needs {need} MB of memory")


if __name__ == "__main__":
    ap = argparse.ArgumentParser(description="Compile Derplang programs into a bootable DerpOS image.")
    ap.add_argument("programs", nargs="+", help=".derp files; the first one is the OS, the rest are run by name")
    ap.add_argument("-o", "--output", default="derpos.img")
    ap.add_argument("-S", "--asm", help="also write the generated assembly here")
    ap.add_argument("--files", metavar="FILES.IMG", help="also create a blank disk for saved files, unless it exists")
    ap.add_argument("--unfold", action="store_true", help="print the first program one command per line, and stop")
    a = ap.parse_args()
    if a.unfold:
        with open(a.programs[0], encoding="utf-8") as f:
            print(unfold(f.read()))
    else:
        build(a.programs, a.output, a.asm)
        if a.files and not os.path.exists(a.files):
            make_files_disk(a.files)
