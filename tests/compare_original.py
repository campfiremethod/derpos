"""Random programs, run by the original Lua interpreter and by DerpOS; output must match.
Half are compiled into the image, half are typed at the prompt.

    python3 tests/compare_original.py path/to/derplang [rounds]

Needs lua5.1. The original is patched in a temporary copy: gt and lt get the
'break' that eq has (without it they never jump, contrary to the README), and the
debug prints in fo are removed.
"""
import os, random, shutil, subprocess, sys, tempfile
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = [HERE, os.path.dirname(HERE)]
import derpc
from vm import VM

NUMS = ["0", "1", "-1", "2", "3", "7", "10", "0.1", "2.5", "-0.75", "1e3", "1e15", "123456789", "1e-5", "0.0001",
        "99999999999999", "1e300", "3.14159265358979", "1e14", ".5", "5."]
WORDS = ["cat", "dog", "derp", " 12 ", "4x", "Zed", "1e2", "-"]

def patched(src, dst):
    shutil.copytree(src, dst)
    p = dst + "/lua_derp.lua"
    s = open(p).read()
    for sign in "><":
        old = f'"{sign}")\n'
        assert s.count(old) == 1
        s = s.replace(old, old + "      break\n")
    open(p, "w").write(s)
    p = dst + "/lib/std.lua"
    s = open(p).read()
    old = "  print(x, cmd, var, var2, var3)\n"
    assert old in s
    open(p, "w").write(s.replace(old, ""))

# Typed programs share variables, so only use text that prints the same once it is one.
PLAIN = ["0", "1", "-1", "2", "3", "7", "10", "0.1", "2.5", "-0.75", "123456789", "0.0001"], ["cat", "dog", "derp", "4x", "Zed", "-"]

def generate(r, nums, words):
    t = ["va", "v9", "3"]
    v = [f"v{i}" for i in range(5)]
    s = ["s0", "s1"]
    for x in v:
        t += ["va", x, r.choice(nums)]
    for x in s:
        t += ["va", x, r.choice(words)]
    num = lambda: r.choice(v) if r.random() < .75 else r.choice(nums)
    odd = lambda: r.choice(s) if r.random() < .06 else num()
    for _ in range(r.randint(8, 25)):
        k = r.random()
        if k < .5:
            d = r.choice(v)
            t += [r.choice(["ad", "su", "mu", "di"]), d, odd(), odd(), "ou", d]
        elif k < .62:
            d = r.choice(s)
            t += ["co", d, r.choice(s + v), r.choice(v + words + nums), "ou", d]
        elif k < .7:
            t += ["ou", r.choice(v + s + words + nums)]
        elif k < .75:
            t += ["fo", r.choice("12345"), "ad", "v0", "v0", "1.5", "ou", "v0"]
        else:                               # both branches jump by token number
            a, b = (r.choice(s), r.choice(s)) if r.random() < .3 else (odd(), num())
            n = len(t)
            t += [r.choice(["eq", "gt", "lt"]), a, b, str(n + 6), str(n + 8), "ou", "yes", "ou", "after"]
    t += ["la", "again", "su", "v9", "v9", "1", "ou", "v9", "gt", "v9", "0", "again", "done"]
    return ":".join(t) + ":"

lua, rounds = os.path.abspath(sys.argv[1]), int(sys.argv[2]) if len(sys.argv) > 2 else 4
seed = random.randrange(10**6)
print("seed", seed)
rnd, lines, errors, bad = random.Random(seed), 0, 0, 0
with tempfile.TemporaryDirectory() as tmp:
    patched(lua, tmp + "/lua")
    for batch in range(rounds):
        paths = [os.path.join(os.path.dirname(HERE), "derpos.derp")]
        for i in range(25):
            paths.append(f"{tmp}/t{i}.derp")
            with open(paths[-1], "w") as f:
                f.write(generate(rnd, NUMS, WORDS))
        derpc.build(paths, tmp + "/t.img")
        vm = VM(tmp + "/t.img", memory="128")
        vm.wake()
        typed = []
        while len(typed) < 25:
            t = generate(rnd, *PLAIN)
            if len(t) < 1000:
                typed.append(t)
                paths.append(f"{tmp}/typed{len(typed)}.derp")
                with open(paths[-1], "w") as f:
                    f.write(t)
        for i, p in enumerate(paths[1:]):
            r = subprocess.run(["lua5.1", "lua_derp.lua", p], cwd=tmp + "/lua", capture_output=True, text=True, timeout=20)
            got, _, err = vm.run(f"t{i}" if i < 25 else typed[i - 25]).partition("Error: ")
            lines += r.stdout.count("\n")
            errors += r.returncode != 0
            if got != r.stdout or bool(err) != (r.returncode != 0):
                bad += 1
                print("MISMATCH", open(p).read(), "\noriginal:", r.stdout, r.stderr[:200], "\nderpos:", got, err)
        vm.close()
print(f"{rounds * 50} programs, {lines} lines of output, {errors} ended in an error in both, {bad} mismatches")
sys.exit(bad > 0)
