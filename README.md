# DerpOS

A bootable operating system written as one line of [Derplang](https://github.com/jessehorne/derplang),
Jesse Horne's 2013 esoteric language. The line is `derpos.derp`.

## Run it

In a browser: https://campfiremethod.github.io/derpos/

Or in QEMU:

    qemu-system-i386 -drive file=derpos.img,format=raw

`derpos.img` is a 3 MB hard disk image for legacy BIOS (not UEFI) x86 machines with 64 MB of
memory or more. It uses an 800x600 true-color screen, which Derp Doom needs. Without one it
falls back to 80x25 text and only the rest works. Press a key to skip the boot sequence.

## Type Derplang

Any line at the prompt that isn't a program name is compiled to machine code and run:

    ou:derp:
    va:x:5:la:top:ou:x:su:x:x:1:gt:x:0:top:end:

Variables last until a reboot. `man` lists the commands and Ctrl+C stops a program.

## Build it

Needs Python 3, NASM and `pip install lz4`.

    python3 derpc.py -o derpos.img derpos.derp jesse/*.derp doom/doom.derp

The first program is the OS. The others are started by typing their file name, so to add a
program, write `foo.derp`, add it to that command, and type `foo` at the prompt.

## What is what

- `derpos.derp`: the OS. Boot sequence, banner, prompt, commands and games.
- `doom/doom.derp`: Derp Doom, unmodified. Its art comes from Freedoom, under the
  license in `doom/COPYING.adoc`; the contributors are in `doom/CREDITS`.
- `jesse/`: Jesse's own programs. `99bottles`, `name` and `spam` are from the wiki page,
  `99bottles2` and `test` from the examples folder of the GitHub repository.
- `derpc.py`: compiles Derplang to x86 assembly, assembles it and builds the image.
- `src/boot.asm`, `src/stage2.asm`: loading. `src/runtime.asm`: screen, keyboard, numbers,
  text, and the compiler for typed lines.
- `tests/test_os.py derpos.img doom`: boots the OS in QEMU and uses every command.
- `tests/test_doom.py derpos.img path/to/derpdoom`: plays the game's recorded win and loss and
  compares every frame with the original interpreter.
- `tests/compare_original.py path/to/derplang`: the same for random programs.

- `index.html`: boots `derpos.img` in the browser. To serve it locally: `python3 -m http.server`,
  then http://localhost:8000. Nothing else needs changing when the image is rebuilt.
- `v86/`: the [v86](https://github.com/copy/v86) emulator 0.5.494 (`LICENSE-v86`) and the
  [SeaBIOS](https://www.seabios.org) 1.16.2 images it ships with (`LICENSE-seabios`).

## Commands added to the language

| Command | Does |
|---|---|
| `pr:x:` | print without a new line |
| `cl:` | clear the screen |
| `tc:n:` | text colour, 0 to 15 |
| `nu:ok:x:` | ok = 1 if x can be used as a number, else 0 |
| `ti:x:` | x = date and time |
| `wa:n:` | wait n hundredths of a second, or until a key is typed |
| `ru:ok:name:` | run another program; ok = 0 if there is none |
| `de:ok:text:` | compile and run text as Derplang; ok = 0 if it has no commands in it |
| `ky:n:` | `ip` stops waiting for Enter and gives the held key n times a second; 0 = normal |
| `tr:label:` | where to continue after Ctrl+C or an error |
| `rb:` / `of:` | reboot / power off |

Text can't contain a colon, so the compiler prints the ratio sign (∶) as one.

## Differences from the original interpreter

- `gt` and `lt` jump, as the README says. In the original a missing `break` stops them.
- Labels can be used before they are reached. The original ends the program instead.
- `fo` and `ra` don't print their arguments, and `ra` accepts variables.
- Strings hold up to 524,288 characters, and hex numbers are not read as numbers.

As in the original, every token is looked at in turn, so an argument spelled like a command
also runs as one. The compiler warns about it. Unknown tokens are skipped, which is what makes
comments possible.
