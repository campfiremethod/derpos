; Still in 16-bit mode, at 1000:0000. Loads the compiled programs above 1 MB, sets up
; the screen, then switches to 32-bit mode.
%define A(x) (x - 0x10000)          ; offset within segment 0x1000
BOOTVARS equ 0x7c3e                 ; drive, lba, sectors per track, heads
bits 16
    jmp short stage2
align 4
; derpc.py fills these in
hdr_lba   dd 0                      ; first sector of the compressed programs
hdr_count dd 0                      ; sectors
hdr_size  dd 0                      ; compressed bytes
hdr_need  dd 0                      ; megabytes of memory needed
mem_low   dw 0                      ; KB from 1 to 16 MB
mem_high  dw 0                      ; 64 KB blocks above that

stage2:
    mov ax, cs
    mov ds, ax
    xor ax, ax
    mov fs, ax
    mov si, A(m_load)
    call print
    ; enough memory?
    mov ax, 0xe801
    xor bx, bx
    xor cx, cx
    xor dx, dx
    int 0x15
    jc .memok                       ; can't tell: try anyway
    test dx, dx
    jnz .cxdx
    mov cx, ax
    mov dx, bx
.cxdx:
    mov [A(mem_low)], cx
    mov [A(mem_high)], dx
    movzx eax, dx                   ; 64 KB blocks above 16 MB
    shr eax, 4
    add eax, 16
    cmp eax, [A(hdr_need)]
    mov si, A(m_mem)
    jb fail
.memok:
    mov ax, 0x2401                  ; A20 on, three ways
    int 0x15
    in al, 0x92
    test al, 2
    jnz .a20
    or al, 2
    and al, 0xfe
    out 0x92, al
.a20:
.chunk:
    mov eax, [A(hdr_count)]
    sub eax, [A(done)]
    jz .loaded
    mov ecx, 1
    cmp byte [fs:BOOTVARS+1], 0
    je .size
    mov ecx, 64
    cmp ecx, eax
    jbe .size
    mov ecx, eax
.size:
    mov [A(dap.n)], cx
    mov eax, [A(hdr_lba)]
    add eax, [A(done)]
    mov [A(dap.lba)], eax
    mov byte [A(tries2)], 4
.retry:
    call read
    jnc .got
    xor ah, ah
    mov dl, [fs:BOOTVARS]
    int 0x13
    dec byte [A(tries2)]
    jnz .retry
    mov si, A(m_disk)
    jmp fail
.got:
    mov eax, [A(done)]              ; destination = 1 MB + done * 512
    shl eax, 9
    add eax, 0x100000
    mov [A(mv_dst)], ax
    shr eax, 16
    mov [A(mv_dst)+2], al
    mov [A(mv_dst)+5], ah
    mov ax, cs
    mov es, ax
    mov si, A(mv_gdt)
    movzx cx, byte [A(dap.n)]
    shl cx, 8                       ; words
    mov ah, 0x87                    ; the BIOS copies it above 1 MB for us
    int 0x15
    mov si, A(m_mem)
    jc fail
    movzx eax, word [A(dap.n)]
    add [A(done)], eax
    test byte [A(done)], 0xff
    jnz .chunk
    mov si, A(m_dot)
    call print
    jmp .chunk
.loaded:
    call video
    cli
    lgdt [A(gdtr)]
    mov eax, cr0
    or al, 1
    mov cr0, eax
    jmp dword 8:entry

read:                               ; dap.n sectors from dap.lba to 4000:0
    mov dl, [fs:BOOTVARS]
    cmp byte [fs:BOOTVARS+1], 0
    je .chs
    mov si, A(dap)
    mov ah, 0x42
    int 0x13
    ret
.chs:
    mov eax, [A(dap.lba)]
    xor edx, edx
    movzx ecx, byte [fs:BOOTVARS+2]
    div ecx
    inc dx
    push dx
    xor edx, edx
    movzx ecx, byte [fs:BOOTVARS+3]
    div ecx
    pop cx                          ; cl = sector
    mov dh, dl
    mov ch, al
    shl ah, 6
    or cl, ah
    mov dl, [fs:BOOTVARS]
    mov ax, 0x4000
    mov es, ax
    xor bx, bx
    mov ax, 0x0201
    int 0x13
    ret

; Look for an 800x600 true-colour mode with a flat framebuffer. Without one the
; screen stays in 80x25 text mode.
video:
    push ds
    mov ax, 0x1130                  ; copy the BIOS 8x16 font
    mov bh, 6
    int 0x10
    push es
    pop ds
    mov si, bp
    mov ax, font >> 4
    mov es, ax
    xor di, di
    mov cx, 2048
    cld
    rep movsw
    pop ds
    mov ax, 0x4000
    mov es, ax
    xor di, di
    mov dword [es:di], 'VBE2'
    mov ax, 0x4f00
    int 0x10
    cmp ax, 0x004f
    jne .none
    lgs si, [es:14]                 ; mode list
    mov dword [A(best)], 0
.next:
    mov cx, [gs:si]
    add si, 2
    cmp cx, 0xffff
    je .end
    mov di, 1024
    mov ax, 0x4f01
    push cx
    push si
    push gs
    int 0x10
    pop gs
    pop si
    pop cx
    cmp ax, 0x004f
    jne .next
    mov al, [es:di]
    and al, 0x91                    ; supported, graphics, flat framebuffer
    cmp al, 0x91
    jne .next
    cmp byte [es:di+27], 6          ; direct colour
    jne .next
    cmp word [es:di+18], 800
    jne .next
    cmp word [es:di+20], 600
    jne .next
    movzx ax, byte [es:di+25]
    cmp al, 24
    jb .next
    cmp al, [A(best)]               ; prefer 32 bits over 24
    jbe .next
    mov [A(best)], al
    mov [A(mode)], cx
    shr al, 3
    mov [A(vid_bytes)], al
    movzx eax, word [es:di+16]
    mov [A(vid_pitch)], eax
    mov eax, [es:di+40]
    mov [A(vid_lfb)], eax
    jmp .next
.end:
    cmp byte [A(best)], 0
    je .none
    mov bx, [A(mode)]
    or bx, 0x4000
    mov ax, 0x4f02
    int 0x10
    cmp ax, 0x004f
    je .done
.none:
    mov dword [A(vid_lfb)], 0
    mov ax, 3
    int 0x10
.done:
    ret

fail:
    call print
    cli
    hlt
    jmp $-1

print:                              ; ds:si
    lodsb
    test al, al
    jz .out
    mov ah, 0x0e
    mov bx, 7
    int 0x10
    jmp print
.out:
    ret

m_load db "Loading DerpOS", 0
m_dot  db ".", 0
m_disk db 13, 10, "Disk error.", 0
m_mem  db 13, 10, "Not enough memory.", 0
tries2 db 0
align 4
done   dd 0
best   dd 0
mode   dw 0
align 4
dap:   db 16, 0
.n     dw 0, 0, 0x4000
.lba   dq 0
mv_gdt:                             ; for int 15h ah=87h
       dq 0, 0
       dw 0xffff, 0
       db 4, 0x93, 0, 0             ; from 0x40000
       dw 0xffff
mv_dst dw 0
       db 0, 0x93, 0, 0
       dq 0, 0
gdt:   dq 0, 0x00cf9a000000ffff, 0x00cf92000000ffff
gdtr:  dw 23
       dd gdt
bits 32
align 4
vid_lfb   dd 0
vid_pitch dd 0
vid_bytes dd 0
