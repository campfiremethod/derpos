# DerpOS

[![DerpOS](demo.gif)](https://campfiremethod.github.io/derpos/)

https://campfiremethod.github.io/derpos/

A bootable operating system written as one line of [Derplang](https://github.com/jessehorne/derplang),
Jesse Horne's 2013 esoteric language. The line is `derpos.derp`.

## Run it

In a browser: https://campfiremethod.github.io/derpos/ (files you save stay in that browser)

Or in QEMU:

    qemu-system-i386 -drive file=derpos.img,format=raw -drive file=derpos-files.img,format=raw

`derpos.img` is a 3 MB hard disk image for legacy BIOS (not UEFI) x86 machines with 96 MB of
memory or more. It uses an 800x600 true-color screen, which Derp Doom needs. Without one it
falls back to 80x25 text and only the rest works. Press a key to skip the boot sequence.

`derpos-files.img` holds the files you save. Keep it when you replace `derpos.img` with a newer
version. DerpOS only writes to a disk that carries its marker, and runs without one too. To make a blank
one, write the 8 letters `DERPFS01` followed by zeros, 1,081,856 bytes in all, or build with
`--files derpos-files.img`, which never overwrites an existing one.

## Files

`edit NAME`, `save NAME text`, `ls`, `cat NAME`, `rm NAME`. `save NAME` alone keeps the last line
of Derplang you ran. Type a file's name to run it. The up arrow brings back earlier lines. There is room for 63 files of 16 KB.

## Type Derplang

Any line at the prompt that isn't a program name is compiled to machine code and run:

    ou:derp:
    va:x:5:la:top:ou:x:su:x:x:1:gt:x:0:top:end:

Variables last until a reboot. `man` lists the commands and Ctrl+C stops a program.

## Build it

Needs Python 3, NASM and `pip install lz4`.

    python3 derpc.py -o derpos.img --files derpos-files.img derpos.derp jesse/*.derp doom/doom.derp

The first program is the OS. The others are started by typing their file name, so to add a
program, write `foo.derp`, add it to that command, and type `foo` at the prompt.

## What is what

- `derpos.derp`: the OS, on one line. Boot sequence, prompt, commands, editor and games.
- `doom/doom.derp`: Derp Doom, unmodified and on one line. Its art comes from Freedoom, under the
  license in `doom/COPYING.adoc`; the contributors are in `doom/CREDITS`.
- `jesse/`: Jesse's own programs. `99bottles`, `name` and `spam` are from the wiki page (`spam` is
  on three lines there, so it is here too),
  `99bottles2` and `test` from the examples folder of the GitHub repository.
- `derpc.py`: compiles Derplang to x86 assembly, assembles it and builds the image.
- `src/boot.asm`, `src/stage2.asm`: loading. `src/runtime.asm`: screen, keyboard, numbers,
  text, and the compiler for typed lines.
- `tests/test_os.py derpos.img doom`: boots the OS in QEMU and uses every command.
- `tests/test_files.py derpos.img`: saved files, power cuts, history and the editor.
- `tests/test_doom.py derpos.img path/to/derpdoom`: plays the game's recorded win and loss and
  compares every frame with the original interpreter.
- `tests/compare_original.py path/to/derplang`: the same for random programs.

- `index.html`: boots the two images in the browser. To serve it locally: `python3 -m http.server`,
  then http://localhost:8000. Nothing in it needs changing when `derpos.img` is rebuilt.
- `v86/`: the [v86](https://github.com/copy/v86) emulator 0.5.494 (`LICENSE-v86`) and the
  [SeaBIOS](https://www.seabios.org) 1.16.2 images it ships with (`LICENSE-seabios`).

## Keys

- **Prompt:** up and down arrows for history, Ctrl+C to stop a program.
- **Editor:** arrows, Home, End, Ctrl+S to save, Ctrl+Q to quit.
- **Derp Doom:** F or space to start and fire, WASD or arrows to move and turn, Q and E to
  strafe, R to restart, X to quit.

## Commands added to the language

The additions are uppercase, so ordinary words in a program don't run as commands.

| Command | Does |
|---|---|
| `PR:x:` | print without a new line |
| `CL:` | clear the screen |
| `TC:n:` | text colour, 0 to 15 |
| `NU:ok:x:` | ok = 1 if x can be used as a number, else 0 |
| `TI:x:` | x = date and time |
| `WA:n:` | wait n hundredths of a second, or until a key is typed |
| `RU:ok:name:` | run another program; ok = 0 if there is none |
| `DE:ok:text:` | compile and run text as Derplang; ok = 0 if it has no commands in it |
| `KY:n:` | `ip` stops waiting for Enter and gives the held key n times a second; 0 = normal |
| `TR:label:` | where to continue after Ctrl+C or an error |
| `RB:` / `PW:` | reboot / power off |
| `SA:ok:name:text:` / `LO:x:name:` / `ER:ok:name:` | save, load (0 if missing) and erase a file |
| `LI:x:n:` | name of the nth file, 0 past the end |
| `HS:x:` | add x to the up-arrow history |
| `GK:k:` | wait for one key: a character, or a name such as Up, Enter, Save |
| `UT:x:` | seconds since start |
| `MM:x:n:` | n = 0 memory in KB, 1 reserved KB, 2 variables, 3 saved files, 4 files disk present |
| `LE:n:x:` | length of x |
| `CU:y:x:from:len:` | part of x, counting from 1 |
| `FI:n:x:c:` / `FR:n:x:c:` | first / last place character c is in x, 0 if nowhere |
| `CH:x:n:` | the character with code n |
| `WO:w:x:` / `RE:r:x:` | first word of x / everything after it |

Text can't contain a colon, so the compiler prints the ratio sign (∶) as one.

## Differences from the original interpreter

- `gt` and `lt` jump, as the README says. In the original a missing `break` stops them.
- Labels can be used before they are reached. The original ends the program instead.
- `fo` and `ra` don't print their arguments, and `ra` accepts variables.
- Strings hold up to 524,288 characters, and hex numbers are not read as numbers.

As in the original, every token is looked at in turn, so an argument spelled like a command
also runs as one. The compiler warns about it. Unknown tokens are skipped, which is what makes
comments possible.
