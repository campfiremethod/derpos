; DerpOS boot sector: loads the kernel to 0x10000 and jumps to it (stage2.asm).
; Built with -DKSECT=<kernel sectors>.
bits 16
org 0x7c00
    jmp short start
    nop
    times 62-($-$$) db 0            ; room some BIOSes scribble on (BPB)
; stage2.asm reads these at 0x7c3e
drive db 0
lba   db 0
spt   db 18
heads db 2
start:
    cli
    xor ax, ax
    mov ds, ax
    mov es, ax
    mov ss, ax
    mov sp, 0x7c00
    jmp 0:.cs
.cs:
    sti
    cld
    mov [drive], dl
    mov ax, 3                       ; 80x25 colour text
    int 0x10
    mov ah, 0x41                    ; LBA reads available?
    mov bx, 0x55aa
    mov dl, [drive]
    int 0x13
    jc .chs
    cmp bx, 0xaa55
    jne .chs
    test cl, 1
    jz .chs
    mov byte [lba], 1
    jmp .load
.chs:
    mov ah, 8                       ; ask for geometry; keep 1.44M defaults on error
    mov dl, [drive]
    xor di, di
    int 0x13
    push ds
    pop es
    jc .load
    and cl, 63
    jz .load
    mov [spt], cl
    inc dh
    mov [heads], dh
.load:
    mov byte [tries], 4
.retry:
    cmp byte [lba], 0
    je .bychs
    mov si, dap
    mov ah, 0x42
    jmp .go
.bychs:
    mov ax, [dap.lba]
    xor dx, dx
    movzx cx, byte [spt]
    div cx
    inc dx
    mov cl, dl                      ; sector
    xor dx, dx
    movzx bx, byte [heads]
    div bx
    mov dh, dl                      ; head
    mov ch, al                      ; cylinder
    shl ah, 6
    or cl, ah
    mov es, [dap.seg]
    xor bx, bx
    mov ax, 0x0201
.go:
    mov dl, [drive]
    int 0x13
    jnc .ok
    xor ah, ah
    mov dl, [drive]
    int 0x13
    dec byte [tries]
    jnz .retry
    mov si, msg
.err:
    lodsb
    test al, al
    jz $
    mov ah, 0x0e
    mov bx, 7
    int 0x10
    jmp .err
.ok:
    add word [dap.seg], 0x20
    inc word [dap.lba]
    cmp word [dap.lba], KSECT
    jbe .load
    jmp 0x1000:0

msg   db "Disk error.", 0
tries db 0
align 4
dap:  db 16, 0
      dw 1, 0
.seg  dw 0x1000
.lba  dq 1
    times 510-($-$$) db 0
    dw 0xaa55
