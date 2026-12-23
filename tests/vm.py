"""Boot an image in QEMU and talk to it over the serial port or the keyboard."""
import atexit, os, socket, subprocess, tempfile, time

PROMPT = "derp> "
KEYS = {" ": "spc", "\n": "ret", "\b": "backspace", ".": "dot", "-": "minus", "/": "slash",
        "*": "shift-8", "+": "shift-equal", "'": "apostrophe", "!": "shift-1", "?": "shift-slash", ":": "shift-semicolon", ",": "comma", "=": "equal", "<": "shift-comma"}


class VM:
    def __init__(self, image, drive="floppy", extra=(), memory="128", files=None):
        if files:
            extra = [*extra, "-drive", f"file={files},format=raw,if=ide,index=1"]
        self.dir = tempfile.mkdtemp()
        s, m = self.dir + "/s", self.dir + "/m"
        d = f"file={image},format=raw,snapshot=on,if=" + ("floppy" if drive == "floppy" else "ide")
        self.image = image
        self.p = subprocess.Popen(
            ["qemu-system-i386", "-display", "none", "-m", memory, "-net", "none", "-drive", d,
             "-boot", "a" if drive == "floppy" else "c",
             "-serial", f"unix:{s},server=on,wait=on", "-monitor", f"unix:{m},server=on,wait=off", *extra])
        atexit.register(self.p.kill)
        self.s, self.m = self.connect(s), self.connect(m)
        self.buf = ""

    def wake(self, timeout=60):
        """The serial port is silent until it hears something; talk until the prompt answers."""
        end = time.time() + timeout
        while True:
            self.send("\n")
            try:
                self.until(timeout=0.5)
                break
            except AssertionError:
                assert time.time() < end, "no prompt"
        time.sleep(0.5)                     # let the answers to extra newlines arrive
        self.s.settimeout(0.1)
        try:
            while self.s.recv(65536):
                pass
        except TimeoutError:
            pass
        self.buf = ""

    def screen(self, colours=False):
        """The text on the screen, read from the kernel's cell grid at 0x21000."""
        path = self.dir + "/grid"
        if os.path.exists(path):
            os.remove(path)
        self.monitor(f"pmemsave 0x21000 {100*37*8} \"{path}\"")
        for _ in range(100):
            if os.path.exists(path) and os.path.getsize(path) == 100 * 37 * 8:
                break
            time.sleep(0.02)
        d = open(path, "rb").read()
        if colours:
            return d
        return "\n".join(d[r*800+3:r*800+800:8].decode("cp437").rstrip() for r in range(37))

    def wait_screen(self, text, timeout=60):
        end = time.time() + timeout
        while text not in (s := self.screen()):
            assert time.time() < end, f"{text!r} never appeared on:\n{s}"
            time.sleep(0.05)
        return s

    def connect(self, path):
        for _ in range(100):
            try:
                c = socket.socket(socket.AF_UNIX)
                c.connect(path)
                return c
            except OSError:
                time.sleep(0.05)
        raise RuntimeError("QEMU did not start")

    def until(self, text=PROMPT, timeout=20):
        end = time.time() + timeout
        while text not in self.buf:
            self.s.settimeout(max(0.01, end - time.time()))
            try:
                d = self.s.recv(65536)
            except TimeoutError:
                raise AssertionError(f"timed out waiting for {text!r}; got {self.buf[-400:]!r}") from None
            if not d:
                raise EOFError(self.buf)
            self.buf += d.decode("cp437").replace("\r", "")
        out, self.buf = self.buf.split(text, 1)
        return out

    def send(self, text):
        self.s.sendall(text.encode())

    def monitor(self, cmd):
        self.m.sendall((cmd + "\n").encode())
        time.sleep(0.05)

    def type(self, text):
        for c in text:
            self.monitor("sendkey " + KEYS.get(c, "shift-" + c.lower() if c.isupper() else c) + " 20")

    def run(self, line, prompt=PROMPT):
        """Type a line, return what is printed before the next prompt."""
        self.send(line + "\n")
        return self.until(prompt).split("\n", 1)[1]

    def close(self):
        self.p.kill()
        self.p.wait()
