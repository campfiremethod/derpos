"""Saved files, the editor, history, mem and uptime.  python3 tests/test_files.py derpos.img"""
import os, sys, tempfile, time
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = [HERE, os.path.dirname(HERE)]
import derpc
from vm import VM, PROMPT

img, done = sys.argv[1], 0
def check(name, got, want):
    global done
    if got != want:
        sys.exit(f"FAIL {name}: {got!r}, expected {want!r}")
    done += 1
    print("ok  ", name)

tmp = tempfile.mkdtemp()
disk = tmp + "/files.img"
derpc.make_files_disk(disk)
drive = "disk" if os.path.getsize(img) > 1474560 else "floppy"
def boot(files=disk):
    vm = VM(img, drive, files=files)
    vm.wait_screen(PROMPT.strip())
    vm.wake()
    return vm
def cut_power(vm):
    vm.p.kill(); vm.p.wait()

vm = boot()
check("no files yet", vm.run("ls"), "")
check("save text", vm.run("save hi ou:hello there:"), "Saved hi\n")
check("run it", vm.run("hi"), "hello there\n")
check("run a line", vm.run("va:x:3:ou:x:"), "3\n")
check("save the last line", vm.run("save three"), "Saved three\n")
check("cat", vm.run("cat three"), "va:x:3:ou:x:\n")
check("ls", vm.run("ls"), "  hi, 15 bytes\n  three, 12 bytes\n")
check("replace a file", vm.run("save hi ou:changed:"), "Saved hi\n")
check("cat nothing", vm.run("cat nope"), "Not found: nope\n")
check("save without a name", vm.run("save"), "Add a file name.\n")
check("long name refused", vm.run("save " + "n" * 32 + " x"), "Not saved. Names can have 31 characters and files 16384.\n")
check("text file isn't run", vm.run("save note just text") + vm.run("note"), "Saved note\nThat file has no Derplang in it.\n")
check("rm", vm.run("rm three") + vm.run("cat three"), "Not found: three\n")
cut_power(vm)
vm = boot()
check("files survive a power cut", sorted(vm.run("ls").split("\n")), ["", "  hi, 11 bytes", "  note, 9 bytes"])
check("the new version survived", vm.run("hi"), "changed\n")
check("mem", vm.run("mem").split("\n")[0].split(": ")[0], "Memory")
check("mem total", 124 <= float(vm.run("mem").split("\n")[0].split()[1]) <= 128, True)
secs = lambda u: int(u[0]) * 3600 + int(u[2]) * 60 + int(u[4])
first = secs(vm.run("uptime").split())
time.sleep(3)
up = secs(vm.run("uptime").split()) - first
check("uptime keeps time", up in (3, 4), True)
# fill the disk
for i in range(61):
    assert vm.run(f"save f{i} {i}") == f"Saved f{i}\n", i
check("full disk", vm.run("save toomany x")[:9], "Not saved")
check("a full disk can still replace a file", vm.run("save f3 3"), "Saved f3\n")
check("rm makes room", vm.run("rm f7") + vm.run("save toomany x"), "Saved toomany\n")
for i in range(61):
    if i != 7:
        assert vm.run(f"cat f{i}") == f"{i}\n", i
    vm.run(f"rm f{i}")
vm.run("rm toomany")
cut_power(vm)

if sys.argv[2:] == ["files"]:
    sys.exit(print(done, "checks passed"))
# the keyboard: history and the editor
vm = VM(img, drive, files=disk)
vm.wait_screen(PROMPT.strip())
key = lambda k, n=1: [vm.monitor("sendkey " + k + " 15") for _ in range(n)]
vm.type("ou:first:\nou:second:\n"); vm.wait_screen("\nsecond")
vm.type("clear\n"); time.sleep(.3)
key("up", 3); time.sleep(.2)
check("up arrow", vm.screen().split("\n")[0], "derp> ou:first:")
key("down"); time.sleep(.2)
check("down arrow", vm.screen().split("\n")[0], "derp> ou:second:")
key("down", 3); vm.type("edit count\n"); s = vm.wait_screen("Ctrl+S save")
check("editor opens a new file", "New file" in s, True)
vm.type("va:x:3:\nla:top:\nou:x:\nsu:x:x:1:\ngt:x:0:top:end:"); time.sleep(.3)
lines = lambda: [l for l in vm.screen().split("\n")[2:] if l]
check("typing", lines(), ["va:x:3:", "la:top:", "ou:x:", "su:x:x:1:", "gt:x:0:top:end:"])
# change ou:x: to ou:hx:, delete, split and join lines, go everywhere
key("up", 2); key("end"); key("left", 2); vm.type("h"); time.sleep(.2)
check("insert in the middle", lines()[2], "ou:hx:")
vm.type("\b"); key("home"); key("delete"); vm.type("o"); time.sleep(.2)
check("backspace, home and delete", lines()[2], "ou:x:")
vm.type("\n"); time.sleep(.2)
check("split a line", lines()[2:4], ["o", "u:x:"])
vm.type("\b"); key("down", 9); key("end"); key("right", 3); vm.type("\nou:bye:"); time.sleep(.2)
check("join and go to the end", lines(), ["va:x:3:", "la:top:", "ou:x:", "su:x:x:1:", "gt:x:0:top:end:", "ou:bye:"])
key("ctrl-s"); s = vm.wait_screen("Saved")
key("ctrl-q"); vm.wait_screen(PROMPT.strip())
vm.type("count\n"); time.sleep(.3)
check("run what was written", vm.screen().split("\n")[1:5], ["3", "2", "1", PROMPT.strip()])
vm.type("edit count\n"); vm.wait_screen("Ctrl+S save"); vm.type("zzz"); key("ctrl-q"); vm.wait_screen("Save changes?")
vm.type("n"); vm.wait_screen(PROMPT.strip()); vm.type("cat count\n"); time.sleep(.3)
check("quit without saving", "zzz" in vm.screen(), False)
vm.type("edit count\n"); vm.wait_screen("Ctrl+S save"); vm.type("ou:hey:"); key("ctrl-q"); vm.wait_screen("Save changes?")
vm.type("y"); vm.wait_screen(PROMPT.strip()); vm.type("cat count\n"); vm.wait_screen("ou:hey:va:x:3:")
check("save on the way out", True, True)
vm.type("edit long\n"); vm.wait_screen("Ctrl+S save")
vm.type("abcdefghij" * 12); time.sleep(.3)
check("long lines scroll right", lines()[0].endswith("hij") and len(lines()[0]) < 100, True)
for i in range(40): vm.type(f"\nline {i}")
time.sleep(.4)
check("long files scroll down", lines()[-1], "line 39")
key("up", 30); time.sleep(.3)
check("and back up", "line 9" in lines() and vm.screen().split("\n")[0].startswith("long"), True)
key("ctrl-s"); vm.wait_screen("Saved"); key("ctrl-q"); vm.wait_screen(PROMPT.strip()); time.sleep(.3)
cut_power(vm)
vm = boot()
want = "abcdefghij" * 12 + "".join(f"\nline {i}" for i in range(40)) + "\n"
check("the edited file survives too", vm.run("cat long"), want)
cut_power(vm)
vm = boot(files=None)
check("without a files disk", vm.run("save a b") + vm.run("ls"), "No files disk. Start DerpOS with one to save files.\n" * 2)
other = tmp + "/other.img"
data = os.urandom(1 << 20)
open(other, "wb").write(data)
cut_power(vm)
vm = boot(files=other)
check("somebody else's disk is refused", vm.run("save a b")[:13], "No files disk")
cut_power(vm)
check("and not changed", open(other, "rb").read() == data, True)
print(done, "checks passed")
