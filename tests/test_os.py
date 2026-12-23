"""Boots DerpOS and uses every program.  python3 tests/test_os.py derpos.img"""
import os, re, sys, time
from vm import VM, PROMPT

img = sys.argv[1]
with open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "derpos.derp"), "rb") as f:
    assert b"\n" not in f.read(), "the OS source must stay one line"
DOOM = "doom" in sys.argv[2:]          # the image includes Derp Doom
done = 0
def check(name, ok, info=""):
    global done
    if not ok:
        sys.exit(f"FAIL {name}: {info!r}")
    done += 1
    print("ok  ", name)

vm = VM(img, "disk" if DOOM else "floppy")
out = vm.wait_screen(PROMPT.strip())
if DOOM:
    vm.type("doom\n"); vm.wait_screen("PRESS F")
    vm.monitor("sendkey spc"); vm.wait_screen("Clear the floor")
    vm.monitor("sendkey x"); vm.wait_screen(PROMPT.strip())
    check("doom starts, plays and quits from the keyboard", True)
vm.wake()
if not DOOM:
    check("doom missing from this image", "Not found: doom" in vm.run("doom"))
check("boots to a prompt", "Type help" in out, out)
out = vm.run("help")
listed = re.findall(r"^  (\w+) ", out, re.M)
check("help lists 23 programs", len(listed) == 23, out)
check("empty line", vm.run("") == "")
out = vm.run("nope")
check("unknown program", out == "Not found: nope\n", out)
check("the OS inside the OS refused", "Not found" in vm.run("derpos"))
check("test", vm.run("test") == "Hello World!\n")
vm.send("name\n"); vm.until("What's your name?\n")
check("name", vm.run("Bennyy\x7f") .endswith("Benny\n"))
vm.send("echo\n"); vm.until("something> ")
check("echo", vm.run("it's: a colon!") == "it's: a colon!\n")
out = vm.run("99bottles").split("\n")
check("99bottles", out[0] == "99" and out[-3] == "0" and len(out) == 201, out[-5:])
vm.send("99bottles2\n"); vm.until("wall?\n")
out = vm.run("3")
check("99bottles2", out == "".join(f"{n}\n bottles of beer on the wall.\n" for n in (2, 1, 0, -1)) + "0 bottles of beer!\n", out)
out = vm.run("clock")
check("clock", re.fullmatch(r"20\d\d-\d\d-\d\d \d\d:\d\d:\d\d\n", out) and
      out[:10] in (time.strftime("%Y-%m-%d", time.gmtime()), time.strftime("%Y-%m-%d", time.gmtime(time.time()-60))), out)
def calc(a, op, b):
    vm.send("calc\n"); vm.until("number> "); vm.send(a + "\n"); vm.until("/> ")
    vm.send(op + "\n"); vm.until("number> ")
    return vm.run(b)
for a, op, b, want in [("2", "+", "3", "= 5\n"), ("1", "-", "2.5", "= -1.5\n"), ("0.1", "+", "0.2", "= 0.3\n"),
                       ("1e200", "*", "1e200", "= inf\n"), ("10", "/", "4", "= 2.5\n"), ("1", "/", "3", "= 0.33333333333333\n"),
                       ("1", "/", "0", "= inf\n"), ("1", "%", "2", "Invalid input.\n"),
                       ("1", "+", "x", "Invalid input.\n")]:
    got = calc(a, op, b)
    check(f"calc {a} {op} {b}", got == want, got)
secrets = set()
for _ in range(4):
    vm.send("guess\n"); vm.until("guess> ")
    vm.send("derp\n"); assert "not a number" in vm.until("guess> ")
    lo, hi = 1, 100
    for n in range(1, 9):
        mid = (lo + hi) // 2
        vm.send(f"{mid}\n")
        time.sleep(0.05)
        end = time.time() + 5
        while not (vm.buf.endswith("guess> ") or vm.buf.endswith(PROMPT)):
            assert time.time() < end, vm.buf
            vm.s.settimeout(5); vm.buf += vm.s.recv(9999).decode().replace("\r", "")
        out, vm.buf = vm.buf, ""
        if "low" in out: lo = mid + 1
        elif "high" in out: hi = mid - 1
        else: break
    secrets.add(mid)
    check(f"guess solved in {n}", f"Tries: {n}\n" in out, out)
check("secrets vary", len(secrets) > 1, secrets)
for line, want in [
        ("ou:derp:", "derp\n"), ("va:x:5:", ""), ("ou:x:", "5\n"), ("va:x:5:ad:x:x:2:ou:x:", "7\n"),
        ("va:x:3:la:top:ou:x:su:x:x:1:gt:x:0:top:end:", "3\n2\n1\n"), ("co:a:one:two:co:a:a:a:ou:a:", "onetwoonetwo\n"),
        ("ou:1:go:7:ou:2:ou:3:", "1\n3\n"), ("fo:3:ou:hey:", "hey\n" * 3), ("ou:hi", "hi\n"), ("KY:15:", ""), ("ou:up:ou:me:ou:of:ou:no:", "up\nme\nof\nno\n"),
        ("a:b:c:", "Not found: a:b:c:\n"), ("RU:z:test:", "Hello World!\n"),
        ("ad:q:cat:1:", "Error: cat is not a number.\n"),
        ("ou:x:eq:x", "0\nError: A command ran out of arguments.\n")]:
    got = vm.run(line)
    check(f"typed {line}", got == want, got)
vm.send("ou:What is your name?:ip:n:va:x:5:la:top:co:g:derp :n:ou:g:su:x:x:1:eq:x:0:done:top:\n")
vm.until("name?\n")
check("typed name loop", vm.run("Ben") == "derp Ben\n" * 5)
check("man", "ou:hello:" in vm.run("man"))
vm.send("sticks\n"); vm.until("take> ")
vm.send("4\n"); check("sticks rejects 4", "Take 1, 2 or 3" in vm.until("take> "))
for n in (1, 2, 3, 1):
    vm.send(f"{n}\n"); check(f"sticks answers {n} with {4-n}", f"I take {4-n}\n" in vm.until("take> "))
check("sticks ends", "You lose." in vm.run("3"))
vm.send("spam\n"); vm.until("spam!\nspam!\n"); vm.send("\x03"); vm.until("^C\n"); vm.until()
check("Ctrl+C over serial", vm.run("test") == "Hello World!\n")
check("about", "Jesse Horne" in vm.run("about"))
check("clear", vm.run("clear") == "" and vm.screen().strip() == PROMPT.strip())
vm.type("tesr\bt\n"); out = vm.until()
check("keyboard with backspace", "Hello World!\n" in out, out)
vm.send("echo\n"); vm.until("something> "); vm.send("\x03"); vm.until("^C\n")
check("Ctrl+C at an input keeps the banner away", vm.until() == "")
vm.type("echo\n"); vm.until("something> "); vm.type("Hi, Derp!\n".replace(",", "")); out = vm.until()
check("keyboard shift", out.endswith("\nHi Derp!\n"), out)
vm.type("spam\n"); vm.until("spam!\nspam!\n"); vm.monitor("sendkey ctrl-c"); vm.until("^C\n"); vm.until()
check("Ctrl+C on keyboard", vm.run("test") == "Hello World!\n")
vm.send("reboot\n"); vm.wake(); check("reboot", vm.run("test") == "Hello World!\n")
vm.send("off\n")
check("off", vm.p.wait(10) == 0)
vm = VM(img, "disk")
check("boots as a hard disk", "Type help" in vm.wait_screen(PROMPT.strip()) and not vm.wake() and vm.run("test") == "Hello World!\n")
vm.close()
print(done, "checks passed")
