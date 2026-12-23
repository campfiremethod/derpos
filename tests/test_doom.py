"""Plays Derp Doom's recorded games in DerpOS and in the original interpreter; every
byte of every frame must match.  python3 tests/test_doom.py derpos.img path/to/derpdoom [win] [lose]"""
import subprocess, sys, time
from vm import VM

img, doom = sys.argv[1:3]
games = {"win": "FLOOR CLEARED", "lose": "YOU DERPED"}
for game in sys.argv[3:] or games:
    ending = games[game]
    keys = open(f"{doom}/tests/{game}.keys").read().split("\n")[:-1]
    want = subprocess.run(["lua5.1", "lua_derp.lua", "doom.derp"], cwd=doom, capture_output=True,
                          input="".join(k + "\n" for k in keys).encode()).stdout.decode()
    assert ending in want
    want = want.split("\n")
    vm = VM(img, "disk", memory="128")
    vm.wake()
    vm.send("KY:100:RU:z:doom:\n")
    vm.until("\n")
    start = time.time()
    vm.send("".join(k or "\n" for k in keys))       # one key per frame, newline = none
    # The original stops at the end of the input; DerpOS keeps drawing.
    n = len(keys)
    got = [vm.until("\n", 60) for _ in range(n)]
    for i, (a, b) in enumerate(zip(got, want)):
        assert a == b, f"{game}: frame {i} differs"
    print(f"{game}: {n} frames identical, {n / (time.time() - start):.0f} frames a second over serial")
    vm.close()
