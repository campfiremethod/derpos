; DerpOS runtime: screen, keyboard, serial, numbers and strings for compiled
; Derplang. This part lives at 0x10000; the compiled programs are at 1 MB. Compiled programs call the op_* routines with
;   eax = destination slot, ebx = first operand slot, ecx = second operand slot.
bits 32
org 0x10000

%include "stage2.asm"

; ---- variable slot layout (must match derpc.py) ----
TAG   equ 0                         ; 0 unset, 1 number, 2 string
FLAGS equ 4                         ; 1 = the name itself is a number, 2 = label
NUM   equ 8                         ; double
SPTR   equ 16
LEN   equ 20
NAME  equ 24
NLEN  equ 28
NNUM  equ 32                        ; the name as a double
BUF   equ 40                        ; string storage, if anything writes strings here
LBL   equ 44                        ; label's token number
SLOT  equ 48
STRMAX equ 0x80000                  ; longest string
HIGH   equ 0x100000                 ; compiled programs, then string buffers

entry:
    mov ax, 16
    mov ds, ax
    mov es, ax
    mov fs, ax
    mov gs, ax
    mov ss, ax
    mov esp, 0x90000
    cld
    mov edi, bss_start
    mov ecx, bss_end
    sub ecx, edi
    xor eax, eax
    rep stosb
    mov eax, cr0
    and eax, ~0xc                   ; no FPU emulation or task-switch traps
    or eax, 2
    mov cr0, eax
    fninit
    fldcw [cw53]
    call unpack_programs
    call init_screen
    call init_interrupts
    call init_serial
    call mount
    rdtsc
    or eax, 1
    mov [seed], eax
.os:                                ; the first program in the image is the OS
    mov esi, [programs]
    mov ecx, [programs+4]
    call run_program
    jmp .os

; The disk loader left the programs at 1 MB, LZ4-compressed. Move them past the end
; of where they unpack to, then unpack.
unpack_programs:
    mov esi, HIGH
    mov edi, strbufs
    mov ecx, [hdr_size]
    lea ebp, [edi+ecx]              ; end of input
    push edi
    lea esi, [esi+ecx-1]
    lea edi, [edi+ecx-1]
    std
    rep movsb
    cld
    pop esi
    mov edi, HIGH
.token:
    movzx eax, byte [esi]
    inc esi
    mov edx, eax
    shr eax, 4
    call .length
    mov ecx, eax
    rep movsb                       ; literals
    cmp esi, ebp
    jae .out
    movzx ebx, word [esi]           ; distance back
    add esi, 2
    mov eax, edx
    and eax, 15
    call .length
    lea ecx, [eax+4]
    push esi
    mov esi, edi
    sub esi, ebx
    rep movsb
    pop esi
    jmp .token
.length:
    cmp eax, 15
    jne .out
.more:
    movzx ecx, byte [esi]
    inc esi
    add eax, ecx
    cmp ecx, 255
    je .more
.out:
    ret

; ---------------------------------------------------------------- interrupts
init_interrupts:
    mov edi, idt
    xor ecx, ecx
.fill:
    mov eax, isr_fault
    cmp ecx, 32
    jb .set
    mov eax, isr_irq
    cmp ecx, 32
    jne .set
    mov eax, isr_timer
.set:
    mov [edi], ax
    mov word [edi+2], 8
    mov word [edi+4], 0x8e00
    shr eax, 16
    mov [edi+6], ax
    add edi, 8
    inc ecx
    cmp ecx, 256
    jb .fill
    lidt [idtr]
    mov al, 0x11                    ; remap the PICs to 0x20 and 0x28
    out 0x20, al
    out 0xa0, al
    mov al, 0x20
    out 0x21, al
    mov al, 0x28
    out 0xa1, al
    mov al, 4
    out 0x21, al
    mov al, 2
    out 0xa1, al
    mov al, 1
    out 0x21, al
    out 0xa1, al
    mov al, 0xfc                    ; timer and keyboard only; they just wake hlt
    out 0x21, al
    mov al, 0xff
    out 0xa1, al
    mov al, 0x34                    ; 100 Hz
    out 0x43, al
    mov al, 11932 & 255
    out 0x40, al
    mov al, 11932 >> 8
    out 0x40, al
    sti
    ret

isr_timer:
    inc dword [jiffies]
isr_irq:
    push eax
    mov al, 0x20
    out 0x20, al
    pop eax
    iret

isr_fault:                          ; kill the program, keep the OS
    mov esi, e_fault
    jmp rt_error

; -------------------------------------------------------------------- serial
init_serial:
    mov dx, 0x3ff                   ; scratch register tells us if a UART exists
    mov al, 0x5a
    out dx, al
    in al, dx
    cmp al, 0x5a
    jne .none
    mov dx, 0x3f9
    xor al, al
    out dx, al
    mov dx, 0x3fb
    mov al, 0x80
    out dx, al
    mov dx, 0x3f8
    mov al, 1                       ; 115200 8N1
    out dx, al
    inc dx
    xor al, al
    out dx, al
    mov dx, 0x3fb
    mov al, 3
    out dx, al
    mov dx, 0x3fa
    mov al, 0xc7
    out dx, al
    mov dx, 0x3fc
    mov al, 3
    out dx, al
    mov byte [has_serial], 1
.none:
    ret

serial_put:                         ; al; quiet until something talks to us
    cmp byte [serial_on], 0
    je .out
    push eax
    push ecx
    push edx
    mov ah, al
    mov ecx, 100000000              ; a slow listener must not lose text
    mov dx, 0x3fd
.wait:
    in al, dx
    test al, 0x20
    jnz .send
    loop .wait
    jmp .done
.send:
    mov dx, 0x3f8
    mov al, ah
    out dx, al
.done:
    pop edx
    pop ecx
    pop eax
.out:
    ret

; -------------------------------------------------------------------- screen
; Text goes into a grid of cells (character and colours); flush paints the cells that
; changed. Understands the ANSI terminal codes that programs commonly print.
STRIDE equ 100                      ; cells per grid row
CELLS  equ STRIDE*37

init_screen:
    mov dword [cols], 80
    mov dword [rows], 25
    cmp dword [vid_lfb], 0
    je .set
    mov dword [cols], 100
    mov dword [rows], 37
.set:
    mov byte [cursor_on], 1
    mov dword [old_cursor], -1
    call plain
    mov edi, shown                  ; nothing painted yet
    mov ecx, CELLS*2
    mov eax, 0xffffffff
    rep stosd
    ; fall through
clear:
    pushad
    xor eax, eax
    mov [cur_x], eax
    mov [cur_y], eax
    mov edi, grid
    mov ecx, CELLS
    call blank
    popad
    ret

plain:                              ; default colours
    mov dword [fg], 0xaaaaaa
    mov dword [bg], 0
    ret

blank:                              ; ecx cells at edi
    jecxz .out
    mov eax, [fg]
    and eax, 0xffffff
    or eax, ' ' << 24
    mov [edi], eax
    mov eax, [bg]
    mov [edi+4], eax
    add edi, 8
    dec ecx
    jmp blank
.out:
    ret

cell_at:                            ; -> edi = cell under the cursor
    imul edi, [cur_y], STRIDE
    add edi, [cur_x]
    lea edi, [grid+edi*8]
    ret

putc:                               ; al
    pushad
    cmp al, 0xff                    ; stands for a colon, which Derplang text can't hold
    jne .start
    mov al, ':'
.start:
    cmp al, 10
    jne .notnl
    mov al, 13
    call serial_put
    mov al, 10
.notnl:
    call serial_put
    cmp byte [esc], 0
    jne .escape
    cmp al, ' '
    jb .control
    mov edx, [cur_x]                ; past the last column: wrap now
    cmp edx, [cols]
    jb .fits
    call newline
.fits:
    call cell_at
    shl eax, 24
    or eax, [fg]
    mov [edi], eax
    mov eax, [bg]
    mov [edi+4], eax
    inc dword [cur_x]
    popad
    ret
.control:
    cmp al, 27
    je .esc
    cmp al, 10
    je .nl
    cmp al, 8
    je .bs
    cmp al, 13
    jne .done
    mov dword [cur_x], 0
.done:
    popad
    ret
.nl:
    call newline
    popad
    ret
.bs:
    dec dword [cur_x]
    jns .done
    mov dword [cur_x], 0
    cmp dword [cur_y], 0
    je .done
    dec dword [cur_y]
    mov eax, [cols]
    dec eax
    mov [cur_x], eax
    jmp .done
.esc:
    mov byte [esc], 1
    jmp .done
.escape:
    cmp byte [esc], 2
    je .csi
    mov byte [esc], 0
    cmp al, '['
    jne .done
    mov byte [esc], 2
    mov byte [private], 0
    mov dword [nparam], 0
    mov dword [param], 0
    jmp .done
.csi:
    movzx eax, al
    cmp al, '?'
    jne .digit
    mov byte [private], 1
    jmp .done
.digit:
    mov edx, [nparam]
    lea ecx, [eax-'0']
    cmp ecx, 9
    ja .sep
    imul ebx, [param+edx*4], 10
    add ebx, ecx
    mov [param+edx*4], ebx
    jmp .done
.sep:
    cmp al, ';'
    jne .final
    cmp edx, 15
    jae .done
    inc edx
    mov [nparam], edx
    mov dword [param+edx*4], 0
    jmp .done
.final:
    mov byte [esc], 0
    call ansi
    jmp .done

newline:
    push eax
    mov dword [cur_x], 0
    mov eax, [cur_y]
    inc eax
    cmp eax, [rows]
    jb .ok
    push ecx
    push esi
    push edi
    mov edi, grid
    mov esi, grid+STRIDE*8
    mov ecx, [rows]
    dec ecx
    imul ecx, STRIDE*2
    rep movsd
    mov ecx, STRIDE
    call blank
    pop edi
    pop esi
    pop ecx
    mov eax, [rows]
    dec eax
.ok:
    mov [cur_y], eax
    pop eax
    ret

ansi:                               ; al = final letter of ESC [ ...
    cmp al, 'm'
    je .sgr
    mov ecx, [param]
    cmp al, 'h'
    je .set
    cmp al, 'l'
    je .set
    cmp al, 'H'
    je .goto
    cmp al, 'J'
    je .clear
    cmp al, 'K'
    je .line
    test ecx, ecx
    jnz .n
    inc ecx
.n:
    mov edx, [cur_y]
    mov ebx, [cur_x]
    cmp al, 'A'
    jne .b
    sub edx, ecx
.b:
    cmp al, 'B'
    jne .c
    add edx, ecx
.c:
    cmp al, 'C'
    jne .d
    add ebx, ecx
.d:
    cmp al, 'D'
    jne .place
    sub ebx, ecx
.place:                             ; ebx, edx = column, row; kept on the screen
    test edx, edx
    jns .p1
    xor edx, edx
.p1:
    cmp edx, [rows]
    jl .p2
    mov edx, [rows]
    dec edx
.p2:
    test ebx, ebx
    jns .p3
    xor ebx, ebx
.p3:
    cmp ebx, [cols]
    jle .p4
    mov ebx, [cols]
.p4:
    mov [cur_y], edx
    mov [cur_x], ebx
    ret
.goto:
    lea edx, [ecx-1]
    xor ebx, ebx
    cmp dword [nparam], 0
    je .place
    mov ebx, [param+4]
    dec ebx
    jmp .place
.set:
    cmp byte [private], 0
    je .out
    cmp al, 'h'
    sete al
    cmp ecx, 25
    jne .sync
    mov [cursor_on], al
    ret
.sync:
    cmp ecx, 2026                   ; hold painting until a whole frame is printed
    jne .out
    mov [hold], al
    ret
.clear:
    cmp ecx, 2
    jne .out
    mov edi, grid
    mov ecx, CELLS
    jmp blank
.line:
    test ecx, ecx
    jnz .out
    call cell_at
    mov ecx, [cols]
    sub ecx, [cur_x]
    jmp blank
.sgr:
    xor esi, esi
.code:
    cmp esi, [nparam]
    ja .out
    mov eax, [param+esi*4]
    inc esi
    test eax, eax
    jnz .c1
    call plain
    jmp .code
.c1:
    mov edi, fg
    mov ecx, eax
    sub ecx, 30
    jb .code
    cmp ecx, 8
    jb .basic
    je .rgb
    cmp ecx, 9
    je .default
    sub ecx, 60-8                   ; 90-97: bright
    cmp ecx, 8
    jb .bg
    cmp ecx, 16
    jb .basic
.bg:
    mov edi, bg
    mov ecx, eax
    sub ecx, 40
    jb .code
    cmp ecx, 8
    jb .basic
    je .rgb
    cmp ecx, 9
    je .default
    sub ecx, 60-8
    cmp ecx, 8
    jb .code
    cmp ecx, 16
    jae .code
.basic:
    movzx ecx, byte [ansi_order+ecx]
    mov eax, [palette+ecx*4]
    mov [edi], eax
    jmp .code
.default:
    xor eax, eax
    cmp edi, bg
    je .store
    mov eax, 0xaaaaaa
.store:
    mov [edi], eax
    jmp .code
.rgb:
    cmp dword [param+esi*4], 2
    jne .out
    movzx eax, byte [param+esi*4+4]
    shl eax, 8
    mov al, [param+esi*4+8]
    shl eax, 8
    mov al, [param+esi*4+12]
    add esi, 4
    jmp .store
.out:
    ret

flush_soon:                         ; after each print: at most 50 paints a second
    push eax
    mov eax, [jiffies]
    sub eax, [painted]
    cmp eax, 2
    pop eax
    jb flush.skip
flush:
    cmp byte [hold], 0
    jne .skip
    pushad
    mov eax, [jiffies]
    mov [painted], eax
    mov edx, -1                     ; cell showing the cursor
    cmp byte [cursor_on], 0
    je .nocur
    mov eax, [cur_x]
    cmp eax, [cols]
    jae .nocur
    imul edx, [cur_y], STRIDE
    add edx, eax
.nocur:
    mov eax, [old_cursor]
    cmp eax, edx
    je .same
    mov [old_cursor], edx
    cmp eax, -1
    je .same
    not dword [shown+eax*8]
.same:
    xor ebx, ebx
.cell:
    mov eax, [grid+ebx*8]
    mov ecx, [grid+ebx*8+4]
    cmp eax, [shown+ebx*8]
    jne .paint
    cmp ecx, [shown+ebx*8+4]
    je .next
.paint:
    mov [shown+ebx*8], eax
    mov [shown+ebx*8+4], ecx
    cmp dword [vid_lfb], 0
    je .text
    call paint_cell
    jmp .next
.text:
    call paint_text
.next:
    inc ebx
    cmp ebx, CELLS
    jb .cell
    call paint_cursor
    popad
.skip:
    ret

cell_address:                       ; ebx = cell -> edi = its first pixel
    push eax
    push edx
    push ecx
    mov eax, ebx
    xor edx, edx
    mov ecx, STRIDE
    div ecx
    shl eax, 4
    add eax, 4                      ; 37 rows of 16 leave 4 lines above and below
    imul eax, [vid_pitch]
    shl edx, 3
    imul edx, [vid_bytes]
    lea edi, [eax+edx]
    add edi, [vid_lfb]
    pop ecx
    pop edx
    pop eax
    ret

paint_cell:                         ; ebx = cell, eax = character and colour, ecx = background
    pushad
    call cell_address
    mov esi, eax
    shr esi, 24
    shl esi, 4
    add esi, font
    and eax, 0xffffff
    mov ebp, 16
    cmp dword [vid_bytes], 4
    jne .slow
.row4:
    mov dl, [esi]
    inc esi
    push edi
    push ecx
    cmp dl, 0xff                    ; whole lines are common in pictures
    je .full
    test dl, dl
    jnz .mixed
    mov eax, ecx
    call .fill
    mov eax, [esp+8+28]             ; the saved eax
    and eax, 0xffffff
    jmp .end4
.full:
    call .fill
    jmp .end4
.mixed:
    mov dh, 8
.bit4:
    mov ebx, eax
    shl dl, 1
    jc .on4
    mov ebx, ecx
.on4:
    mov [edi], ebx
    add edi, 4
    dec dh
    jnz .bit4
.end4:
    pop ecx
    pop edi
    add edi, [vid_pitch]
    dec ebp
    jnz .row4
    popad
    ret
.fill:
    mov ecx, 8
    rep stosd
    ret
.slow:                              ; 24-bit pixels
    mov dl, [esi]
    inc esi
    push edi
    mov dh, 8
.bit3:
    mov ebx, eax
    shl dl, 1
    jc .on3
    mov ebx, ecx
.on3:
    mov [edi], bx
    shr ebx, 16
    mov [edi+2], bl
    add edi, 3
    dec dh
    jnz .bit3
    pop edi
    add edi, [vid_pitch]
    dec ebp
    jnz .slow
    popad
    ret

paint_text:                         ; the same for 80x25 text mode, nearest of 16 colours
    pushad
    mov esi, eax
    call .nearest
    mov dh, al
    mov eax, ecx
    call .nearest
    shl al, 4
    and al, 0x70
    or dh, al
    mov eax, ebx
    push edx
    xor edx, edx
    mov ecx, STRIDE
    div ecx
    imul eax, 80
    cmp edx, 80
    jae .off
    add eax, edx
    cmp eax, 80*25
    jae .off
    pop edx
    shr esi, 24
    mov ecx, esi
    mov dl, cl
    mov [0xb8000+eax*2], dx
    popad
    ret
.off:
    pop edx
    popad
    ret
.nearest:                           ; eax = rgb -> al
    push ecx
    xor ecx, ecx
    bt eax, 23
    adc ecx, ecx
    bt eax, 15
    adc ecx, ecx
    bt eax, 7
    adc ecx, ecx
    and eax, 0x404040               ; 0x55 and 0xff have this bit, 0 and 0xaa don't
    jz .dim
    or cl, 8
.dim:
    mov eax, ecx
    pop ecx
    ret

paint_cursor:
    mov ebx, [old_cursor]
    cmp ebx, -1
    je .none
    cmp dword [vid_lfb], 0
    je .text
    call cell_address
    mov eax, [vid_pitch]
    imul eax, 13
    add edi, eax
    mov edx, 2
.line:
    push edi
    mov ecx, [vid_bytes]
    shl ecx, 3
    mov al, 0xaa
    rep stosb
    pop edi
    add edi, [vid_pitch]
    dec edx
    jnz .line
    ret
.text:
    imul ebx, [cur_y], 80
    add ebx, [cur_x]
    jmp .move
.none:
    cmp dword [vid_lfb], 0
    jne .out
    mov ebx, 80*25
.move:
    mov dx, 0x3d4
    mov al, 14
    mov ah, bh
    out dx, ax
    mov al, 15
    mov ah, bl
    out dx, ax
.out:
    ret

puts:                               ; esi, ecx
    test ecx, ecx
    jz .out
    cmp byte [serial_on], 0
    jne .plain
.next:                              ; shortcuts for the common cases; putc does the rest
    movzx eax, byte [esi]
    cmp byte [esc], 2
    je .code
    cmp byte [esc], 0
    jne .slow
    cmp al, ' '
    jb .slow
    cmp al, 0xff
    je .slow
    mov edx, [cur_x]
    cmp edx, [cols]
    jae .slow
    imul edi, [cur_y], STRIDE
    add edi, edx
    inc edx
    mov [cur_x], edx
    shl eax, 24
    or eax, [fg]
    mov edx, [bg]
    mov [grid+edi*8], eax
    mov [grid+edi*8+4], edx
    jmp .done
.code:                              ; numbers inside an ANSI code
    lea edx, [eax-'0']
    cmp edx, 9
    ja .slow
    mov edi, [nparam]
    mov eax, [param+edi*4]
    lea eax, [eax+eax*4]
    lea eax, [edx+eax*2]
    mov [param+edi*4], eax
    jmp .done
.slow:
    call putc
.done:
    inc esi
    dec ecx
    jnz .next
.out:
    ret
.plain:
    lodsb
    call putc
    dec ecx
    jnz .plain
    ret

putz:                               ; esi, zero-terminated
    lodsb
    test al, al
    jz .out
    call putc
    jmp putz
.out:
    ret

; --------------------------------------------------------------------- input
key_push:                           ; al -> ring buffer
    cmp al, 3
    jne .store
    mov byte [brk], 1
    ret
.store:
    movzx edx, byte [ring_w]
    mov ecx, edx
    inc cl
    cmp cl, [ring_r]
    je .full
    mov [ring+edx], al
    mov [ring_w], cl
.full:
    ret

ring_full:                          ; ZF set if full
    mov cl, [ring_w]
    inc cl
    cmp cl, [ring_r]
    ret

poll_input:
    pushad
.kbd:
    in al, 0x64
    cmp al, 0xff                    ; no controller at all
    je .serial
    test al, 1
    jz .serial
    mov ah, al
    in al, 0x60
    test ah, 0x20                   ; mouse byte
    jnz .kbd
    call scancode
    jmp .kbd
.serial:
    cmp byte [has_serial], 0
    je .out
    mov dx, 0x3fd
    in al, dx
    test al, 1
    jz .out
    call ring_full                  ; leave the rest with the sender
    je .out
    mov dx, 0x3f8
    in al, dx
    mov byte [serial_on], 1
    cmp al, 13
    jne .s1
    mov al, 10
.s1:
    cmp al, 127
    jne .s2
    mov al, 8
.s2:
    call key_push
    jmp .serial
.out:
    popad
    ret

scancode:                           ; al, set 1
    cmp al, 0xe0
    jne .n0
    mov byte [ext], 1
    ret
.n0:
    movzx edx, al                   ; remember what is held down, for live keys
    and dl, 0x7f
    test al, 0x80
    jnz .released
    mov byte [keys+edx], 3          ; bit 0 = held, bit 1 = pressed since last asked
    jmp .noted
.released:
    and byte [keys+edx], 2
.noted:
    mov ah, [ext]
    mov byte [ext], 0
    mov dl, al
    and dl, 0x7f
    cmp dl, 0x1d                    ; either ctrl
    jne .n1
    test al, 0x80
    setz [ctrl]
    ret
.n1:
    test ah, ah
    jz .plain
    mov edi, special_keys           ; arrows and friends
    mov ecx, SPECIALS
    repne scasb
    jne .n2
    cmp dword [live], 0
    jne .n2
    mov al, [edi-special_keys-1+special_codes]
    jmp key_push
.n2:
    cmp al, 0x1c                    ; keypad enter
    je .plain
    cmp al, 0x35                    ; keypad slash
    je .slash
    ret
.slash:
    mov al, '/'
    jmp key_push
.plain:
    cmp dl, 0x2a
    je .shift
    cmp dl, 0x36
    je .shift
    test al, 0x80
    jnz .out
    cmp al, 0x3a
    jne .key
    xor byte [caps], 1
.out:
    ret
.shift:
    test al, 0x80
    setz [shift]
    ret
.key:
    cmp al, KEYS
    jae .out
    movzx edx, al
    mov al, [keymap+edx]
    cmp byte [shift], 0
    je .low
    mov al, [keymap_shift+edx]
.low:
    test al, al
    jz .out
    mov ah, al
    or ah, 0x20
    cmp ah, 'a'
    jb .send
    cmp ah, 'z'
    ja .send
    cmp byte [ctrl], 0
    jne .ctrlkey
    cmp byte [caps], 0
    je .send
    xor al, 0x20
.send:
    cmp byte [ctrl], 0
    jne .out
    cmp dword [live], 0             ; live keys are read from the table instead
    jne .out
    jmp key_push
.ctrlkey:
    and al, 0x1f
    cmp al, 3
    je key_push
    cmp dword [live], 0
    jne .out
    cmp al, 17                      ; Ctrl+Q, S and X are for editors
    je key_push
    cmp al, 19
    je key_push
    cmp al, 24
    je key_push
    ret

getc:                               ; -> al, sleeps until a key arrives
    call poll_input
    cmp byte [brk], 0
    jne do_break
    movzx edx, byte [ring_r]
    cmp dl, [ring_w]
    jne .got
    call flush
    hlt
    jmp getc
.got:
    mov al, [ring+edx]
    inc byte [ring_r]
    push eax
    rdtsc                           ; keystroke timing feeds the random numbers
    xor eax, [seed]
    rol eax, 5
    or eax, 1
    mov [seed], eax
    pop eax
    ret

do_break:
    mov byte [brk], 0
    mov byte [ring_r], 0
    mov byte [ring_w], 0
    mov esi, s_break
    call putz
    jmp rt_abort

; Live keys (KY): ip doesn't wait for Enter. It waits for the next tick, then gives the
; key being held, or an empty line. Several held keys take turns. Arrows count as WASD.
live_key:                           ; -> al = key, 0 = none
    call flush
.wait:
    call poll_input
    cmp byte [brk], 0
    jne do_break
    mov eax, [jiffies]              ; time in units of 1/(100*rate) seconds
    imul eax, [live]
    cmp eax, [due]
    jns .go
    hlt
    jmp .wait
.go:
    mov ecx, [due]
    add ecx, 100
    mov edx, eax
    sub edx, ecx                    ; running late: don't try to catch up
    js .ontime
    mov ecx, eax
.ontime:
    mov [due], ecx
    movzx edx, byte [ring_r]        ; typed over serial: one key per tick
    cmp dl, [ring_w]
    je .held
    inc byte [ring_r]
    mov al, [ring+edx]
    cmp al, 10
    jne .out
    xor al, al
.out:
    ret
.held:
    mov ecx, KEYS
    mov edx, [last_key]
.scan:
    inc edx
    cmp edx, KEYS
    jb .in
    xor edx, edx
.in:
    cmp byte [keys+edx], 0
    je .no
    and byte [keys+edx], 1
    mov al, [keymap+edx]
    cmp al, 27
    je .no
    cmp edx, 0x48
    jb .char
    mov al, [arrows+edx-0x48]
.char:
    cmp al, ' '
    jae .found
.no:
    loop .scan
    xor al, al
    ret
.found:
    mov [last_key], edx
    ret

op_ky:                              ; ebx = ticks per second, 0 = back to normal typing
    call to_int
    cmp eax, [live]                 ; no change: keep what was typed ahead
    je live_set.out
live_set:
    mov [live], eax
    imul eax, [jiffies]
    mov [due], eax
    mov byte [ring_r], 0
    mov byte [ring_w], 0
    mov edi, keys
    mov ecx, 128
    xor eax, eax
    rep stosb
.out:
    ret

rt_tick:                            ; called before every jump: lets Ctrl+C stop loops
    push eax
    mov eax, [jiffies]              ; once per clock tick is plenty
    cmp eax, [ticks]
    mov [ticks], eax
    pop eax
    je .out
    call poll_input
    cmp byte [brk], 0
    jne do_break
.out:
    ret

; ---------------------------------------------------------- running programs
; program table entry: name, name length, entry, slots, slot count, jump table,
; token count, running
run_program:                        ; esi, ecx = name; CF set if there is none
    mov edx, programs
.find:
    cmp dword [edx], 0
    je .no
    cmp ecx, [edx+4]
    jne .next
    pushad
    mov edi, [edx]
    repe cmpsb
    popad
    je .found
.next:
    add edx, 32
    jmp .find
.no:
    stc
    ret
.found:
    cmp dword [edx+28], 0
    jne .no
start_program:                      ; edx = program table entry
    push dword [cur]
    push dword [frame]
    push dword [trap]
    mov dword [trap], 0
    mov dword [edx+28], 1
    mov [cur], edx
    mov ebx, [edx+12]
    mov ecx, [edx+16]
.init:
    test ecx, ecx
    jz .start
    mov dword [ebx+TAG], 0
    test dword [ebx+FLAGS], 2
    jz .n
    mov dword [ebx+TAG], 1
    fild dword [ebx+LBL]
    fstp qword [ebx+NUM]
.n:
    add ebx, SLOT
    dec ecx
    jmp .init
.start:
    mov [frame], esp
    jmp [edx+8]

rt_exit:                            ; the running program ends here
    mov esp, [frame]
    mov edx, [cur]
    mov dword [edx+28], 0
    pop dword [trap]
    pop dword [frame]
    pop dword [cur]
    fninit
    fldcw [cw53]
    call plain
    mov byte [hold], 0
    mov byte [esc], 0
    mov byte [cursor_on], 1
    sti
    clc
    ret

rt_abort:                           ; Ctrl+C or an error: go to the TR label, if any
    cmp dword [trap], 0
    je rt_exit
    mov esp, [frame]
    fninit
    fldcw [cw53]
    call plain
    mov byte [hold], 0
    mov byte [esc], 0
    mov byte [cursor_on], 1
    xor eax, eax
    call live_set
    sti
    jmp [trap]

rt_error:                           ; esi = message
    sti
    cld
    push esi
    mov dword [fg], 0xff5555
    mov esi, s_derp
    call putz
    pop esi
    call putz
    mov al, 10
    call putc
    jmp rt_abort

err_nan:                            ; ebx = slot that is not a number
    push ebx
    mov dword [fg], 0xff5555
    mov esi, s_derp
    call putz
    pop ebx
    mov esi, [ebx+NAME]
    mov ecx, [ebx+NLEN]
    call puts
    mov esi, e_nan
    call putz
    jmp rt_abort

; ------------------------------------------------------------------- numbers
pow10:                              ; eax = n >= 0 -> st0 = 10^n
    fld dword [ten]
    fld1                            ; st0 result, st1 base
.loop:
    test eax, eax
    jz .done
    shr eax, 1
    jnc .sq
    fmul st0, st1
.sq:
    fxch
    fmul st0, st0
    fxch
    jmp .loop
.done:
    fstp st1
    ret

scale10:                            ; st0 *= 10^eax (signed)
    test eax, eax
    js .neg
    call pow10
    fmulp
    ret
.neg:
    neg eax
    call pow10
    fdivp
    ret

; Text to number, the way Lua's tonumber reads decimals.
parse_num:                          ; esi, ecx -> CF clear and [numres]
    pushad
    fldcw [cw64]
    fldz
    lea ebp, [esi+ecx]              ; end
    xor ebx, ebx                    ; decimal exponent
    xor edx, edx                    ; digit count
    mov byte [negative], 0
    mov byte [dot], 0
.ws:
    cmp esi, ebp
    je .bad
    lodsb
    cmp al, ' '
    je .ws
    cmp al, 9
    je .ws
    cmp al, '-'
    jne .plus
    mov byte [negative], 1
    jmp .next
.plus:
    cmp al, '+'
    jne .char
.next:
    cmp esi, ebp
    je .finish
    lodsb
.char:
    cmp al, '.'
    jne .digit
    cmp byte [dot], 0
    jne .bad
    mov byte [dot], 1
    jmp .next
.digit:
    mov ah, al
    sub ah, '0'
    cmp ah, 9
    ja .tail
    movzx eax, ah
    mov [tmpd], eax
    fmul dword [ten]
    fiadd dword [tmpd]
    inc edx
    cmp byte [dot], 0
    je .next
    dec ebx
    jmp .next
.tail:
    test edx, edx
    jz .bad
    or al, 0x20
    cmp al, 'e'
    jne .trail0
    xor edi, edi
    xor edx, edx
    xor ecx, ecx                    ; exponent sign
    cmp esi, ebp
    je .bad
    cmp byte [esi], '-'
    jne .eplus
    inc ecx
    inc esi
    jmp .edig
.eplus:
    cmp byte [esi], '+'
    jne .edig
    inc esi
.edig:
    cmp esi, ebp
    je .eend
    movzx eax, byte [esi]
    sub al, '0'
    cmp al, 9
    ja .eend
    inc esi
    inc edx
    cmp edi, 5000
    jae .edig
    imul edi, 10
    add edi, eax
    jmp .edig
.eend:
    test edx, edx
    jz .bad
    test ecx, ecx
    jz .epos
    neg edi
.epos:
    add ebx, edi
    jmp .trail
.trail0:
    dec esi
.trail:
    cmp esi, ebp
    je .finish2
    lodsb
    cmp al, ' '
    je .trail
    cmp al, 9
    je .trail
.bad:
    fstp st0
    fldcw [cw53]
    popad
    stc
    ret
.finish:
    test edx, edx
    jz .bad
.finish2:
    ftst                            ; 0e999 is still 0
    fnstsw ax
    sahf
    jz .signed
    mov eax, ebx
    call scale10
.signed:
    cmp byte [negative], 0
    je .store
    fchs
.store:
    fstp qword [numres]
    fldcw [cw53]
    popad
    clc
    ret

; Number to text, the way Lua 5.1 prints them (C's %.14g).
fmt_num:                            ; qword [fmtin] -> esi, ecx
    push eax
    push ebx
    push edx
    push edi
    push ebp
    mov edi, numbuf
    mov eax, [fmtin+4]
    test eax, eax
    jns .pos
    mov byte [edi], '-'
    inc edi
.pos:
    and eax, 0x7fffffff
    mov [fmtin+4], eax
    mov edx, eax
    and edx, 0x7ff00000
    cmp edx, 0x7ff00000
    jne .finite
    and eax, 0x000fffff
    or eax, [fmtin]
    mov eax, 'inf'
    jz .inf
    mov eax, 'nan'
.inf:
    stosd
    dec edi
    jmp .done
.finite:
    or eax, [fmtin]
    jnz .nonzero
    mov al, '0'
    stosb
    jmp .done
.nonzero:
    fldcw [cw64down]
    fldlg2
    fld qword [fmtin]
    fyl2x
    fistp dword [exp10]
    fldcw [cw64]
.rescale:                           ; want 14 digits: 1e13 <= m < 1e14
    fld qword [fmtin]
    mov eax, 13
    sub eax, [exp10]
    call scale10
    frndint
    fcom qword [e14]
    fnstsw ax
    sahf
    jb .notbig
    inc dword [exp10]
    fstp st0
    jmp .rescale
.notbig:
    fcom qword [e13]
    fnstsw ax
    sahf
    jae .sized
    dec dword [exp10]
    fstp st0
    jmp .rescale
.sized:
    fbstp [bcd]
    fldcw [cw53]
    mov ecx, 14                     ; unpack digits, most significant first
    mov ebx, digits
    mov esi, bcd+6
.unpack:
    mov al, [esi]
    dec esi
    mov ah, al
    shr al, 4
    and ah, 15
    add ax, '00'
    mov [ebx], ax
    add ebx, 2
    sub ecx, 2
    jnz .unpack
    mov ecx, 14
.strip:
    cmp byte [digits+ecx-1], '0'
    jne .stripped
    dec ecx
    jmp .strip
.stripped:                          ; ecx = significant digits
    mov ebp, [exp10]
    mov esi, digits
    cmp ebp, -4
    jl .sci
    cmp ebp, 14
    jge .sci
    test ebp, ebp
    js .small
    inc ebp                         ; digits before the point
.int:
    test ecx, ecx
    jz .pad
    movsb
    dec ecx
    jmp .intn
.pad:
    mov al, '0'
    stosb
.intn:
    dec ebp
    jnz .int
    test ecx, ecx
    jz .done
    mov al, '.'
    stosb
    rep movsb
    jmp .done
.small:
    mov ax, '0.'
    stosw
    mov al, '0'
.zeros:
    inc ebp
    jz .rest
    stosb
    jmp .zeros
.rest:
    rep movsb
    jmp .done
.sci:
    movsb
    dec ecx
    jz .e
    mov al, '.'
    stosb
    rep movsb
.e:
    mov al, 'e'
    stosb
    mov al, '+'
    test ebp, ebp
    jns .esign
    neg ebp
    mov al, '-'
.esign:
    stosb
    mov eax, ebp
    mov cl, 100
    div cl
    test al, al
    jz .two
    add al, '0'
    stosb
.two:
    movzx eax, ah
    mov cl, 10
    div cl
    add ax, '00'
    stosw
.done:
    mov esi, numbuf
    mov ecx, edi
    sub ecx, esi
    pop ebp
    pop edi
    pop edx
    pop ebx
    pop eax
    ret

; --------------------------------------------------------------- slot helpers
to_num:                             ; ebx slot -> st0
    cmp dword [ebx+TAG], 1
    je .num
    ja .str
    test dword [ebx+FLAGS], 1
    jz err_nan
    fld qword [ebx+NNUM]            ; using a literal number defines it, as in Lua
    fst qword [ebx+NUM]
    mov dword [ebx+TAG], 1
    ret
.num:
    fld qword [ebx+NUM]
    ret
.str:
    push esi
    push ecx
    mov esi, [ebx+SPTR]
    mov ecx, [ebx+LEN]
    call parse_num
    pop ecx
    pop esi
    jc err_nan
    fld qword [numres]
    ret

to_int:                             ; ebx slot -> eax
    call to_num
    fistp dword [tmpd]
    mov eax, [tmpd]
    ret

to_str:                             ; ebx slot -> esi, ecx
    cmp dword [ebx+TAG], 1
    je .num
    ja .str
    mov esi, [ebx+NAME]
    mov ecx, [ebx+NLEN]
    ret
.str:
    mov esi, [ebx+SPTR]
    mov ecx, [ebx+LEN]
    ret
.num:
    fld qword [ebx+NUM]
    fstp qword [fmtin]
    jmp fmt_num

store_num:                          ; st0 -> eax slot
    fstp qword [eax+NUM]
    mov dword [eax+TAG], 1
    ret

store_tmp:                          ; tmpbuf, edi = end -> eax slot
    mov esi, tmpbuf
    mov ecx, edi
    sub ecx, esi
    mov edi, [eax+BUF]
    mov [eax+SPTR], edi
    mov [eax+LEN], ecx
    mov dword [eax+TAG], 2
copy:                               ; ecx bytes from esi to edi
    mov edx, ecx
    shr ecx, 2
    rep movsd
    mov ecx, edx
    and ecx, 3
    rep movsb
    ret

; ---------------------------------------------------------- Derplang commands
op_va:                              ; eax = the literal text (or number) of ebx
    test dword [ebx+FLAGS], 1
    jz .str
    fld qword [ebx+NNUM]
    jmp store_num
.str:
    mov ecx, [ebx+NAME]
    mov [eax+SPTR], ecx
    mov ecx, [ebx+NLEN]
    mov [eax+LEN], ecx
    mov dword [eax+TAG], 2
    ret

op_la:                              ; eax = label slot, ecx = token number
    mov [tmpd], ecx
    fild dword [tmpd]
    jmp store_num

op_ou:
    call op_pr
    mov al, 10
    call putc
    jmp flush_soon

op_pr:
    call to_str
    call puts
    jmp flush_soon

op_co:
    push ecx
    call .touch
    call to_str
    cmp eax, ebx                    ; adding to the end of itself: no need to copy it
    jne .copy
    cmp esi, [eax+BUF]
    jne .copy
    pop ebx
    call .touch
    call to_str
    mov edi, [eax+LEN]
    lea edx, [edi+ecx]
    cmp edx, STRMAX
    ja .long
    add edi, [eax+BUF]
    mov [eax+LEN], edx
    jmp copy
.copy:
    mov edi, tmpbuf
    call copy
    pop ebx
    push edi
    call .touch
    call to_str
    pop edi
    lea edx, [edi+ecx]
    cmp edx, tmpbuf+STRMAX
    ja .long
    call copy
    jmp store_tmp
.long:
    mov esi, e_long
    jmp rt_error
.touch:                             ; joining an unset name defines it as itself
    cmp dword [ebx+TAG], 0
    jne .set
    mov edx, [ebx+NAME]
    mov [ebx+SPTR], edx
    mov edx, [ebx+NLEN]
    mov [ebx+LEN], edx
    mov dword [ebx+TAG], 2
.set:
    ret

%macro arith 2
%1: call to_num
    mov ebx, ecx
    call to_num
    %2
    jmp store_num
%endmacro
    arith op_ad, faddp
    arith op_su, fsubp
    arith op_mu, fmulp
    arith op_di, fdivp

op_ip:
    push eax
    mov edi, tmpbuf
    mov dword [hist_at], 0
    cmp dword [live], 0
    je .key
    call live_key
    test al, al
    jz .none
    mov [tmpbuf], al
    inc edi
.none:
    pop eax
    jmp store_tmp
.key:
    push edi
    call getc
    pop edi
    cmp al, 10
    je .enter
    cmp al, 8
    je .bs
    mov edx, 1
    cmp al, 1                       ; up: an older line
    je .history
    neg edx
    cmp al, 2                       ; down: a newer one
    je .history
    cmp al, ' '
    jb .key
    cmp edi, tmpbuf+1000
    jae .key
    stosb
    call putc
    jmp .key
.bs:
    cmp edi, tmpbuf
    je .key
    call .rubout
    jmp .key
.rubout:
    dec edi
    mov al, 8
    call putc
    mov al, ' '
    call putc
    mov al, 8
    jmp putc
.history:
    add edx, [hist_at]
    js .key
    cmp edx, [hist_n]
    ja .key
    cmp edx, HISTORY
    ja .key
    mov [hist_at], edx
.erase:
    cmp edi, tmpbuf
    je .erased
    call .rubout
    jmp .erase
.erased:
    test edx, edx                   ; back past the newest: an empty line
    jz .key
    mov esi, [hist_n]
    sub esi, edx
    and esi, HISTORY-1
    shl esi, 10
    add esi, history
    mov ecx, [esi]
    add esi, 4
    test ecx, ecx
    jz .key
.recall:
    lodsb
    stosb
    call putc
    loop .recall
    jmp .key
.enter:
    call putc
    pop eax
    jmp store_tmp

op_ra:                              ; whole number from ebx to ecx
    call to_num
    mov ebx, ecx
    call to_num                     ; st0 = high, st1 = low
    fcom st1
    push eax
    fnstsw ax
    sahf
    pop eax
    jb .bad
    fsub st0, st1
    fld1
    faddp
    mov edx, [seed]                 ; xorshift32
    mov ecx, edx
    shl ecx, 13
    xor edx, ecx
    mov ecx, edx
    shr ecx, 17
    xor edx, ecx
    mov ecx, edx
    shl ecx, 5
    xor edx, ecx
    mov [seed], edx
    mov [tmpq], edx
    mov dword [tmpq+4], 0
    fild qword [tmpq]
    fmulp
    fmul dword [two_m32]
    fldcw [cw64down]
    frndint
    fldcw [cw53]
    faddp
    jmp store_num
.bad:
    mov esi, e_range
    jmp rt_error

cmp_prep:                           ; numeric names always mean the number here
    test dword [ebx+FLAGS], 1
    jz .out
    fld qword [ebx+NNUM]
    fstp qword [ebx+NUM]
    mov dword [ebx+TAG], 1
.out:
    ret

op_eq:                              ; CF = equal
    call cmp_prep
    xchg ebx, ecx
    call cmp_prep
    mov eax, [ebx+TAG]
    cmp eax, [ecx+TAG]
    jne .no
    cmp eax, 1
    jb .yes
    ja .str
    fld qword [ebx+NUM]
    fld qword [ecx+NUM]
    fcompp
    fnstsw ax
    sahf
    jp .no
    jne .no
.yes:
    stc
    ret
.str:
    mov esi, [ebx+SPTR]
    mov edi, [ecx+SPTR]
    mov eax, [ebx+LEN]
    cmp eax, [ecx+LEN]
    jne .no
    mov ecx, eax
    cmp eax, eax
    repe cmpsb
    je .yes
.no:
    clc
    ret

op_gt:
    xchg ebx, ecx
op_lt:                              ; CF = [ebx] < [ecx]
    call cmp_prep
    xchg ebx, ecx
    call cmp_prep                   ; now ecx = left, ebx = right
    mov eax, [ebx+TAG]
    cmp eax, [ecx+TAG]
    jne .bad
    cmp eax, 1
    jb .bad
    ja .str
    fld qword [ebx+NUM]
    fld qword [ecx+NUM]
    fcompp
    fnstsw ax
    sahf
    jp .no
    ret                             ; CF already means left < right
.str:
    mov esi, [ecx+SPTR]
    mov edi, [ebx+SPTR]
    mov eax, [ecx+LEN]
    mov edx, [ebx+LEN]
    mov ecx, eax
    cmp ecx, edx
    jbe .min
    mov ecx, edx
.min:
    cmp eax, eax
    repe cmpsb
    jne .diff
    cmp eax, edx
.diff:
    ret                             ; CF from the unsigned compare
.no:
    clc
    ret
.bad:
    mov esi, e_cmp
    jmp rt_error

op_go:                              ; ebx = variable holding a token number
    cmp dword [ebx+TAG], 1
    jne rt_exit                     ; jumping nowhere ends the program
    call to_int
    mov edx, [cur]
    dec eax
    cmp eax, [edx+24]
    jae rt_exit
    mov edx, [edx+20]
    jmp [edx+eax*4]

; ---------------------------------------------------------- DerpOS extensions
op_cl equ clear

op_tc:
    call to_int
    and eax, 15
    mov eax, [palette+eax*4]
    mov [fg], eax
    ret

op_nu:                              ; eax = 1 if ebx could be used as a number
    mov edx, [ebx+TAG]
    cmp edx, 1
    je .yes
    ja .str
    test dword [ebx+FLAGS], 1
    jnz .yes
.no:
    fldz
    jmp store_num
.str:
    mov esi, [ebx+SPTR]
    mov ecx, [ebx+LEN]
    call parse_num
    jc .no
.yes:
    fld1
    jmp store_num

op_ru:                              ; run program named by ebx; eax = 1, or 0 if none
    push eax
    call to_str
    call run_program
    pop eax
    jc op_nu.no
    jmp op_nu.yes

; ---------------------------------------------- compiling typed Derplang
; The same job derpc.py does, done here for a line of text. Slots are kept from line
; to line, so variables last until a reboot.
JTOKENS equ 4096
JSLOTS  equ 8192
JTEXT   equ 0x20000
JBUFS   equ 32
jslots  equ jit_base
jtext   equ jslots + JSLOTS*SLOT
jcode   equ jtext + JTEXT
jptr    equ jcode + 0x40000
jlen    equ jptr + JTOKENS*4
jtable  equ jlen + JTOKENS*4
jsource equ jtable + JTOKENS*4      ; the line being compiled, without line breaks
history equ jsource + 0x4000        ; HISTORY lines of 1 KB: length, text
HISTORY equ 32
jbufs   equ jit_base + 0x100000

op_de:                              ; compile and run ebx; eax = 1, or 0 if it isn't Derplang
    push eax
    cmp dword [jprog+28], 0
    jne .no
    call to_str
    call jit_compile
    jc .no
    mov edx, jprog
    call start_program
    pop eax
    jmp op_nu.yes
.no:
    pop eax
    jmp op_nu.no

op_wa:                              ; wait ebx hundredths of a second; typing skips it
    call to_int
    add eax, [jiffies]
    call flush
.more:
    call poll_input
    cmp byte [brk], 0
    jne do_break
    mov dl, [ring_r]
    cmp dl, [ring_w]
    jne .out
    cmp [jiffies], eax
    jns .out
    hlt
    jmp .more
.out:
    ret

op_tr:                              ; ebx = label (only used by typed programs)
    call to_int
    mov edx, [cur]
    dec eax
    cmp eax, [edx+24]
    jae .out
    mov edx, [edx+20]
    mov eax, [edx+eax*4]
    mov [trap], eax
.out:
    ret

jit_compile:                        ; esi, ecx = text; CF set if it holds no command
    pushad
    cmp dword [jnslots], JSLOTS-JTOKENS ; running out of room: forget the variables
    ja .forget
    cmp dword [jntext], JTEXT-0x4000
    jb .room
.forget:
    mov dword [jnslots], 0
    mov dword [jntext], 0
    mov dword [jnbufs], 0
.room:
    cmp ecx, 0x4000
    ja .long
    xor ebx, ebx
    mov edi, jsource
    lea ebp, [esi+ecx]
.colon:
    cmp esi, ebp
    jae .split
    lodsb
    cmp al, ':'
    je .colon
    cmp ebx, JTOKENS
    jae .long
    mov [jptr+ebx*4], edi
.letter:
    cmp al, 10
    je .skip
    stosb
.skip:
    cmp esi, ebp
    jae .ended
    lodsb
    cmp al, ':'
    jne .letter
.ended:
    mov eax, edi
    sub eax, [jptr+ebx*4]
    mov [jlen+ebx*4], eax
    inc ebx
    jmp .colon
.long:
    popad
    mov esi, e_long
    jmp rt_error
.split:
    mov [jcount], ebx
    xor ecx, ecx                    ; commands seen
.labels:                            ; labels are variables holding their token number
    dec ebx
    js .labelled
    call jit_op
    jz .labels
    inc ecx
    cmp byte [ebp+3], 2
    jne .labels
    call jit_args
    jc .labels
    lea eax, [ebx+1]
    call jit_slot
    mov dword [eax+TAG], 1
    lea edx, [ebx+1]
    mov [tmpd], edx
    fild dword [tmpd]
    fstp qword [eax+NUM]
    jmp .labels
.labelled:
    test ecx, ecx
    jz .none
    mov edi, jcode
    xor ebx, ebx
.emit:
    mov [jtable+ebx*4], edi
    call jit_op
    jz .next
    call jit_args
    jc .short
    call jit_command
    jmp .next
.short:
    mov al, 0xbe
    mov edx, e_args
    call jit_mov
    mov edx, rt_error
    call jit_jmp
.next:
    inc ebx
    cmp ebx, [jcount]
    jb .emit
    mov edx, rt_exit
    call jit_jmp
    mov dword [jprog+8], jcode
    mov dword [jprog+16], 0         ; keep the slots as they are
    mov dword [jprog+20], jtable
    mov [jprog+24], ebx
    popad
    clc
    ret
.none:
    popad
    stc
    ret

jit_op:                             ; ebx = token -> ebp = its optable entry, ZF set if none
    push eax
    mov ebp, zero_word
    cmp dword [jlen+ebx*4], 2
    jne .end
    mov eax, [jptr+ebx*4]
    mov ax, [eax]
    mov ebp, optable-8
.look:
    add ebp, 8
    cmp word [ebp], 0
    je .end
    cmp [ebp], ax
    jne .look
.end:
    cmp word [ebp], 0
    pop eax
    ret

jit_args:                           ; CF set if the command runs off the end
    movzx eax, byte [ebp+2]
    add eax, ebx
    cmp eax, [jcount]
    cmc
    ret

jit_slot:                           ; eax = token -> eax = slot, made if new
    push ecx
    push edx
    push esi
    push edi
    mov esi, [jptr+eax*4]
    mov ecx, [jlen+eax*4]
    mov eax, jslots
    mov edx, [jnslots]
.find:
    test edx, edx
    jz .new
    cmp [eax+NLEN], ecx
    jne .other
    push esi
    push ecx
    mov edi, [eax+NAME]
    repe cmpsb
    pop ecx
    pop esi
    je .end
.other:
    add eax, SLOT
    dec edx
    jmp .find
.new:
    push ecx
    mov edi, eax
    push eax
    xor eax, eax
    mov ecx, SLOT/4
    rep stosd
    pop eax
    pop ecx
    call parse_num
    jc .word
    mov dword [eax+FLAGS], 1
    fld qword [numres]
    fstp qword [eax+NNUM]
.word:
    mov edi, [jntext]
    add [jntext], ecx
    add edi, jtext
    mov [eax+NAME], edi
    mov [eax+NLEN], ecx
    rep movsb
    inc dword [jnslots]
.end:
    pop edi
    pop esi
    pop edx
    pop ecx
    ret

jit_load:                           ; al = mov opcode, edx = token whose slot to load
    push eax
    mov eax, edx
    call jit_slot
    mov edx, eax
    pop eax
jit_mov:                            ; al = mov opcode, edx = value
    stosb
    mov [edi], edx
    add edi, 4
    ret

jit_jmp:                            ; edx = target
    mov al, 0xe9
    jmp jit_rel
jit_call:
    mov al, 0xe8
jit_rel:
    stosb
    sub edx, edi
    sub edx, 4
    mov [edi], edx
    add edi, 4
    ret

jit_goto:                           ; eax = token naming the target
    call jit_slot
    test dword [eax+FLAGS], 1
    jnz .number
    mov edx, eax
    mov al, 0xbb
    call jit_mov
    mov edx, op_go
    jmp jit_jmp
.number:
    fld qword [eax+NNUM]
    fistp dword [tmpd]
    fild dword [tmpd]
    fcomp qword [eax+NNUM]
    fnstsw ax
    sahf
    jne .nowhere
    mov edx, [tmpd]
    dec edx
    cmp edx, [jcount]
    jae .nowhere
    mov word [edi], 0x25ff          ; jmp [table entry]
    lea edx, [jtable+edx*4]
    mov [edi+2], edx
    add edi, 6
    ret
.nowhere:
    mov edx, rt_exit
    jmp jit_jmp

jit_command:                        ; ebx = token, ebp = its optable entry
    movzx eax, byte [ebp+3]
    and al, 15
    cmp al, 2
    je .la
    cmp al, 3
    je .go
    cmp al, 4
    je .compare
    cmp al, 5
    je jit_loop
.plain:                             ; kind 0 writes its first argument, kind 1 doesn't
    test byte [ebp+3], 16           ; writes text: needs a buffer
    jz .nobuf
    lea eax, [ebx+1]
    call jit_slot
    cmp dword [eax+BUF], 0
    jne .nobuf
    mov edx, [jnbufs]
    cmp edx, JBUFS
    jae .many
    inc dword [jnbufs]
    imul edx, STRMAX
    add edx, jbufs
    mov [eax+BUF], edx
.nobuf:
    movzx ecx, byte [ebp+2]
    mov esi, .regs
    test byte [ebp+3], 15
    jz .arg0
    inc esi
.arg0:
    lea edx, [ebx+1]
.arg:
    jecxz .call
    push edx
    lodsb
    call jit_load
    pop edx
    inc edx
    dec ecx
    jmp .arg
.call:
    mov edx, [ebp+4]
    jmp jit_call
.regs db 0xb8, 0xbb, 0xb9, 0xba
.la:
    mov al, 0xb8
    lea edx, [ebx+1]
    call jit_load
    mov al, 0xb9
    lea edx, [ebx+1]
    call jit_mov
    jmp .call
.go:
    mov edx, rt_tick
    call jit_call
    lea eax, [ebx+1]
    jmp jit_goto
.compare:
    mov edx, rt_tick
    call jit_call
    mov al, 0xbb
    lea edx, [ebx+1]
    call jit_load
    mov al, 0xb9
    lea edx, [ebx+2]
    call jit_load
    call .call
    mov word [edi], 0x0073          ; jnc past the first jump
    add edi, 2
    push edi
    lea eax, [ebx+3]
    call jit_goto
    pop edx
    mov eax, edi
    sub eax, edx
    mov [edx-1], al
    lea eax, [ebx+4]
    jmp jit_goto
.many:
    mov esi, e_many
    jmp rt_error

jit_loop:                           ; fo: repeat the command that follows n-1 times
    mov al, 0xbb
    lea edx, [ebx+1]
    call jit_load
    mov edx, to_int
    call jit_call
    push edi
    mov dword [edi], 0x8e0f48       ; dec eax; jle end
    add edi, 3
    push edi
    add edi, 4
    mov al, 0x50                    ; push eax
    stosb
    mov edx, rt_tick
    call jit_call
    push ebx
    push ebp
    add ebx, 2
    call jit_op
    jz .cant
    test byte [ebp+3], 14           ; only plain commands
    jnz .cant
    call jit_args
    jc .cant
    call jit_command.plain
    pop ebp
    pop ebx
    mov al, 0x58                    ; pop eax
    stosb
    pop ecx
    pop edx
    call jit_jmp
    mov eax, edi
    sub eax, ecx
    sub eax, 4
    mov [ecx], eax
    ret
.cant:
    mov esi, e_loop
    jmp rt_error

cmos:                               ; al = register -> al
    out 0x70, al
    in al, 0x71
    ret

op_ti:                              ; eax = "YYYY-MM-DD HH:MM:SS"
    push eax
.stable:                            ; read until two passes agree
    mov edi, rtc
    call .read
    mov edi, rtc2
    call .read
    mov esi, rtc
    mov edi, rtc2
    mov ecx, 6
    repe cmpsb
    jne .stable
    mov al, 0x0b
    call cmos
    mov bl, al
    test bl, 2                      ; 12-hour clock?
    jnz .h24
    mov al, [rtc+3]
    mov ah, al
    and al, 0x7f
    test bl, 4
    jnz .bin
    call .unbcd
.bin:
    cmp al, 12
    jne .n12
    xor al, al
.n12:
    test ah, 0x80
    jz .am
    add al, 12
.am:
    test bl, 4
    jnz .h
    aam
    shl ah, 4
    or al, ah
.h:
    mov [rtc+3], al
.h24:
    mov edi, tmpbuf
    mov ax, '20'
    stosw
    mov esi, rtc
    mov edx, s_seps
.field:
    lodsb
    test bl, 4
    jnz .b
    call .unbcd
.b:
    aam
    xchg al, ah
    add ax, '00'
    stosw
    mov al, [edx]
    inc edx
    test al, al
    jz .end
    stosb
    jmp .field
.end:
    pop eax
    jmp store_tmp
.unbcd:                             ; al, keeps ah
    push ecx
    movzx ecx, al
    shr ecx, 4
    and al, 15
    imul ecx, 10
    add al, cl
    pop ecx
    ret
.read:
    mov al, 0x0a
    call cmos
    test al, 0x80
    jnz .read
    mov esi, rtc_regs
    mov ecx, 6
.r:
    lodsb
    call cmos
    stosb
    loop .r
    ret

; ---------------------------------------------------------------- text tools
op_le:                              ; eax = length of ebx
    push eax
    call to_str
    pop eax
    mov [tmpd], ecx
    fild dword [tmpd]
    jmp store_num

op_ch:                              ; eax = the character numbered ebx
    push eax
    call to_int
    mov [tmpbuf], al
    pop eax
    mov edi, tmpbuf+1
    jmp store_tmp

op_cu:                              ; eax = part of ebx: from character ecx, edx long
    push eax
    push ebx
    mov ebx, ecx
    call to_int
    push eax
    mov ebx, edx
    call to_int
    mov edx, eax                    ; length
    pop edi                         ; start, from 1
    pop ebx
    call to_str
    dec edi
    jns .s
    add edx, edi                    ; starts before the text
    xor edi, edi
.s:
    sub ecx, edi                    ; what is left after the start
    jle .empty
    cmp edx, ecx
    jl .l
    mov edx, ecx
.l:
    test edx, edx
    jle .empty
    add esi, edi
    mov ecx, edx
    mov edi, tmpbuf
    call copy
    pop eax
    jmp store_tmp
.empty:
    pop eax
    mov edi, tmpbuf
    jmp store_tmp

op_fi:                              ; eax = where character ecx first is in ebx, 0 = nowhere
    call find_args
    mov edx, ecx
    jecxz find_none
    repne scasb
    jne find_none
    sub edx, ecx
find_store:
    pop eax
    mov [tmpd], edx
    fild dword [tmpd]
    jmp store_num
find_none:
    xor edx, edx
    jmp find_store

op_fr:                              ; the same, but the last one
    call find_args
    jecxz find_none
    lea edi, [edi+ecx-1]
    std
    repne scasb
    cld
    jne find_none
    lea edx, [ecx+1]
    jmp find_store

find_args:                          ; -> edi, ecx = text, al = character; saves eax for later
    pop edx
    push eax
    push edx
    push ebx
    mov ebx, ecx
    call to_str
    mov al, 0
    jecxz .none
    mov al, [esi]
.none:
    pop ebx
    push eax
    call to_str
    pop eax
    mov edi, esi
    ret

op_wo:                              ; eax = first word of ebx
    push eax
    call to_str
    mov edi, tmpbuf
.next:
    jecxz .end
    lodsb
    dec ecx
    cmp al, ' '
    je .end
    stosb
    jmp .next
.end:
    pop eax
    jmp store_tmp

op_re:                              ; eax = the rest, after the first word
    push eax
    call to_str
.skip:
    jecxz .copy
    lodsb
    dec ecx
    cmp al, ' '
    jne .skip
.copy:
    mov edi, tmpbuf
    call copy
    pop eax
    jmp store_tmp

op_gk:                              ; eax = one key: a character, or a name such as Up
    push eax
    call getc
    mov edi, tmpbuf
    cmp al, ' '
    jae .char
    mov [last_code], al
    mov esi, key_names
.look:
    cmp byte [esi], 0
    je .unknown
    cmp [esi], al
    lea esi, [esi+1]
    je .name
.past:
    lodsb
    test al, al
    jnz .past
    pop eax
    push eax
    mov al, [last_code]
    jmp .look
.unknown:
    pop eax
    jmp op_gk
.name:
    lodsb
    test al, al
    jz .done
    stosb
    jmp .name
.char:
    stosb
.done:
    pop eax
    jmp store_tmp

op_hs:                              ; remember ebx for the up arrow
    call to_str
    jecxz .out
    cmp ecx, 1000
    ja .out
    mov edi, [hist_n]
    inc dword [hist_n]
    and edi, HISTORY-1
    shl edi, 10
    add edi, history
    mov [edi], ecx
    add edi, 4
    call copy
.out:
    ret

op_ut:                              ; eax = seconds since boot
    push eax
    mov eax, [jiffies]
    xor edx, edx
    mov ecx, 100
    div ecx
    mov [tmpd], eax
    pop eax
    fild dword [tmpd]
    jmp store_num

op_mm:                              ; eax = fact number ebx about the machine
    push eax
    call to_int
    cmp eax, 1
    jb .total
    je .used
    cmp eax, 3
    jb .variables
    je .files
    xor eax, eax                    ; 4: is there a disk to save on?
    cmp dword [disk], 0
    setne al
    jmp .store
.total:                             ; 0: memory in KB
    movzx eax, word [mem_low]
    movzx edx, word [mem_high]
    shl edx, 6
    lea eax, [eax+edx+1024]
    jmp .store
.used:                              ; 1: KB set aside by DerpOS
    mov eax, jbufs + JBUFS*STRMAX
    shr eax, 10
    jmp .store
.variables:                         ; 2: variables made by typed Derplang
    mov eax, [jnslots]
    jmp .store
.files:                             ; 3: saved files
    xor eax, eax
    mov edx, files
.count:
    cmp dword [edx], 1
    sbb eax, -1
    add edx, 64
    cmp edx, files + FILES*64
    jb .count
.store:
    mov [tmpd], eax
    pop eax
    fild dword [tmpd]
    jmp store_num

; ------------------------------------------------------------------- saved files
; They live on a disk of their own, so replacing the DerpOS image leaves them alone. Its
; first sector starts with DERPFS01, then come FILES slots of 33 sectors: a header (DERP,
; length, name) and 16 KB of text. The headers are kept in memory too. A changed file
; goes to a free slot before the old one is let go, so losing power never loses both.
FILES    equ 64
FILEMAX  equ 16384
NAMEMAX  equ 31
iobuf    equ 0x40000

; Look for that disk. Only one that already carries the marker is ever written to.
mount:
    mov esi, .places
.next:
    movzx edx, word [esi]
    test edx, edx
    jz .none
    movzx eax, byte [esi+2]
    add esi, 3
    mov [disk], edx
    mov [disk_unit], eax
    push esi
    xor eax, eax
    call disk_read
    jc .no
    cmp dword [iobuf], 'DERP'
    jne .no
    cmp dword [iobuf+4], 'FS01'
    jne .no
    pop esi
    xor ebx, ebx
.header:
    call file_sector
    call disk_read
    jc .bad
    mov edi, ebx
    shl edi, 6
    add edi, files
    mov esi, iobuf
    mov ecx, 16
    cmp dword [esi], 'DERP'
    jne .bad
    cmp dword [esi+4], FILEMAX
    ja .bad
    rep movsd
    mov byte [edi-64+8+NAMEMAX], 0
.bad:
    inc ebx
    cmp ebx, FILES
    jb .header
    ret
.no:
    pop esi
    jmp .next
.none:
    mov dword [disk], 0
    ret
.places dw 0x1f0
    db 0xe0
    dw 0x1f0
    db 0xf0
    dw 0x170
    db 0xe0
    dw 0x170
    db 0xf0
    dw 0

file_sector:                        ; ebx = slot -> eax = its header's sector
    imul eax, ebx, 33
    inc eax
    ret

disk_start:                         ; eax = sector, cl = command; CF set on failure
    push eax
    push ecx
    mov edx, [disk]
    add edx, 0x206                  ; no interrupts, we poll
    mov al, 2
    out dx, al
    mov ecx, [disk_unit]
    mov edx, [disk]
    add edx, 6
    mov eax, [esp+4]
    shr eax, 24
    or al, cl
    out dx, al
    mov ecx, 15                     ; let the drive notice it was picked
    add edx, 0x200
.settle:
    in al, dx
    loop .settle
    call disk_wait
    jc .fail
    mov edx, [disk]
    add edx, 2
    mov al, 1
    out dx, al
    mov eax, [esp+4]
    inc edx
    out dx, al
    shr eax, 8
    inc edx
    out dx, al
    shr eax, 8
    inc edx
    out dx, al
    add edx, 2
    mov eax, [esp]
    out dx, al
    call disk_wait
.fail:
    pop ecx
    pop eax
    ret

disk_wait:                          ; until not busy; CF set on error, timeout or no drive
    mov edx, [disk]
    add edx, 7
    mov ecx, 5000000
.poll:
    in al, dx
    cmp al, 0xff
    je .bad
    test al, 0x80
    jz .ready
    loop .poll
.bad:
    stc
    ret
.ready:
    test al, 0x21
    jnz .bad
    test al, 0x48                   ; ready, or wanting data
    jz .bad
    clc
    ret

disk_read:                          ; eax = sector -> iobuf; keeps eax and ebx
    pushad
    mov cl, 0x20
    call disk_start
    jc .out
    mov edx, [disk]
    mov edi, iobuf
    mov ecx, 256
    cld
    rep insw
    clc
.out:
    popad
    ret

disk_write:                         ; eax = sector, esi = 512 bytes; moves both on
    push ebx
    push ecx
    push eax
    mov cl, 0x30
    call disk_start
    jc .out
    mov edx, [disk]
    mov ecx, 256
.word:
    outsw
    loop .word
    call disk_wait
    jc .out
    mov edx, [disk]                 ; make the drive really store it
    add edx, 7
    mov al, 0xe7
    out dx, al
    call disk_wait
.out:
    pop eax
    pop ecx
    pop ebx
    inc eax                         ; leaves CF alone
    ret

find_file:                          ; esi, ecx = name -> ebx = slot; CF set if none
    xor ebx, ebx
    cmp ecx, NAMEMAX
    ja .none
    jecxz .none
.next:
    mov edx, ebx
    shl edx, 6
    cmp dword [files+edx], 0
    je .no
    lea edi, [files+edx+8]
    cmp byte [edi+ecx], 0
    jne .no
    push esi
    push ecx
    repe cmpsb
    pop ecx
    pop esi
    je .found
.no:
    inc ebx
    cmp ebx, FILES
    jb .next
.none:
    stc
    ret
.found:
    clc
    ret

drop_file:                          ; ebx = slot
    pushad
    mov edi, ebx
    shl edi, 6
    mov dword [files+edi], 0
    mov edi, iobuf
    xor eax, eax
    mov ecx, 128
    rep stosd
    call file_sector
    mov esi, iobuf
    call disk_write
    popad
    ret

op_er:                              ; erase file ebx; eax = 1 if there was one
    push eax
    call to_str
    call find_file
    pop eax
    jc op_nu.no
    call drop_file
    jc op_nu.no
    jmp op_nu.yes

op_sa:                              ; save text ecx as file ebx; eax = 1 if it worked
    push eax
    push ecx
    cmp dword [disk], 0
    je .fail2
    call to_str
    dec ecx
    cmp ecx, NAMEMAX-1              ; 1 to 31 characters
    ja .fail2
    inc ecx
    mov edi, filename               ; also the header being built
    push ecx
    mov ecx, 16
    xor eax, eax
    rep stosd
    pop ecx
    mov edi, filename+8
    rep movsb
    pop ebx
    call to_str
    cmp ecx, FILEMAX
    ja .fail
    mov dword [filename], 'DERP'
    mov [filename+4], ecx
    push ecx
    mov edi, iobuf
    push edi
    push esi
    push ecx
    mov ecx, FILEMAX/4
    xor eax, eax
    rep stosd
    pop ecx
    pop esi
    pop edi
    rep movsb
    pop ebp                         ; length
    xor ebx, ebx
.free:
    mov edx, ebx
    shl edx, 6
    cmp dword [files+edx], 0
    je .slot
    inc ebx
    cmp ebx, FILES
    jb .free
    jmp .fail
.slot:
    mov edx, ebx                    ; the last free slot is only for replacing a file
.spare:
    inc edx
    cmp edx, FILES
    jae .last
    mov eax, edx
    shl eax, 6
    cmp dword [files+eax], 0
    jne .spare
    jmp .write
.last:
    push ebx
    call .name
    call find_file
    pop ebx
    jc .fail
.write:
    call file_sector
    inc eax
    mov esi, iobuf
    add ebp, iobuf
.data:
    cmp esi, ebp
    jae .header
    call disk_write
    jc .fail
    jmp .data
.header:
    mov edi, iobuf
    push edi
    xor eax, eax
    mov ecx, 128
    rep stosd
    pop edi
    mov esi, filename
    mov ecx, 16
    rep movsd
    call file_sector
    mov esi, iobuf
    call disk_write
    jc .fail
    push ebx                        ; the old version, if any, can go now
    call .name
    call find_file
    jc .new
    call drop_file
.new:
    pop edi
    shl edi, 6
    add edi, files
    mov esi, filename
    mov ecx, 16
    rep movsd
    pop eax
    jmp op_nu.yes
.fail2:
    pop ecx
.fail:
    pop eax
    jmp op_nu.no
.name:                              ; -> esi, ecx
    mov esi, filename+8
    mov edi, esi
    xor eax, eax
    mov ecx, 32
    repne scasb
    mov ecx, edi
    sub ecx, esi
    dec ecx
    ret

op_lo:                              ; eax = text of file ebx, or the number 0 if none
    push eax
    call to_str
    call find_file
    jc .none
    mov edx, ebx
    shl edx, 6
    mov ebp, [files+edx+4]
    call file_sector
    mov edi, tmpbuf
.next:
    cmp ebp, 0
    jle .done
    inc eax
    call disk_read
    jc .none
    mov esi, iobuf
    mov ecx, 128
    rep movsd
    sub ebp, 512
    jmp .next
.done:
    add edi, ebp                    ; step back over the padding
    pop eax
    jmp store_tmp
.none:
    pop eax
    jmp op_nu.no

op_li:                              ; eax = name of saved file number ebx, or 0 past the end
    push eax
    call to_int
    mov ecx, eax
    pop eax
    mov edx, files-64
.next:
    add edx, 64
    cmp edx, files + FILES*64
    jae op_nu.no
    cmp dword [edx], 0
    je .next
    dec ecx
    jnz .next
    lea esi, [edx+8]
    mov edi, tmpbuf
    push eax
.copy:
    lodsb
    test al, al
    jz .end
    stosb
    jmp .copy
.end:
    pop eax
    jmp store_tmp

op_rb:
    cli
    mov ecx, 0x10000
.wait:
    in al, 0x64
    test al, 2
    jz .pulse
    loop .wait
.pulse:
    mov al, 0xfe
    out 0x64, al
    mov ecx, 0x1000000
.spin:
    loop .spin
    lidt [zero_idt]                 ; triple fault if the controller ignored us
    int3

op_pw:
    mov dx, 0x604                   ; QEMU
    mov ax, 0x2000
    out dx, ax
    mov dx, 0xb004                  ; Bochs, old QEMU
    out dx, ax
    mov dx, 0x4004                  ; VirtualBox
    mov ax, 0x3400
    out dx, ax
    mov esi, s_off
    call putz
    call flush
    cli
    hlt
    jmp $-1

; ---------------------------------------------------------------------- data
s_derp   db "Error: ", 0
s_break  db "^C", 10, 0
s_off    db "It is now safe to turn off your computer.", 10, 0
s_seps   db "-- ::", 0
rtc_regs db 9, 8, 7, 4, 2, 0
e_nan    db " is not a number.", 10, 0
e_cmp    db "Can't compare a number with text.", 0
e_long   db "Text is too long.", 0
e_range  db "Random range is backwards.", 0
e_fault  db "The program crashed.", 0
e_many   db "Too many text variables. Reboot to forget them.", 0
e_loop   db "fo can't repeat that.", 0
zero_word dw 0
e_args   db "A command ran out of arguments.", 0
special_keys  db 0x48, 0x50, 0x4b, 0x4d, 0x47, 0x4f, 0x53
SPECIALS equ $-special_keys
special_codes db 1, 2, 4, 5, 6, 7, 11
key_names:                          ; what GK calls each code
    db 1, "Up", 0, 2, "Down", 0, 4, "Left", 0, 5, "Right", 0, 6, "Home", 0, 7, "End", 0
    db 8, "Back", 0, 9, "Tab", 0, 10, "Enter", 0, 11, "Del", 0
    db 17, "Quit", 0, 24, "Quit", 0, 19, "Save", 0, 27, "Esc", 0, 0
arrows   db "w", 0, "-a", 0, "d+", 0, "s", 0, 0, 0 ; scan codes 0x48 to 0x53
align 4
palette  dd 0x000000, 0x0000aa, 0x00aa00, 0x00aaaa, 0xaa0000, 0xaa00aa, 0xaa5500, 0xaaaaaa
         dd 0x555555, 0x5555ff, 0x55ff55, 0x55ffff, 0xff5555, 0xff55ff, 0xffff55, 0xffffff
ansi_order db 0, 4, 2, 6, 1, 5, 3, 7, 8, 12, 10, 14, 9, 13, 11, 15
align 4
cw53     dw 0x027f                  ; double precision, like the Lua original
cw64     dw 0x037f
cw64down dw 0x077f
align 4
ten      dd 10.0
two_m32  dd 2.3283064365386963e-10
e13      dq 1.0e13
e14      dq 1.0e14
zero_idt dw 0
         dd 0
idtr     dw 2047
         dd idt
keymap:
    db 0, 27, "1234567890-=", 8, 9, "qwertyuiop[]", 10, 0, "asdfghjkl;'`", 0
    db "\zxcvbnm,./", 0, "*", 0, " "
    times 0x47-($-keymap) db 0
    db "789-456+1230."
KEYS equ $-keymap
keymap_shift:
    db 0, 27, "!@#$%^&*()_+", 8, 9, "QWERTYUIOP{}", 10, 0, 'ASDFGHJKL:"~', 0
    db "|ZXCVBNM<>?", 0, "*", 0, " "
    times 0x47-($-keymap_shift) db 0
    db "789-456+1230."

; Working memory: 0x20000 to 0x3ffff.
absolute 0x20000
font     resb 4096                  ; filled by stage2, so not cleared
bss_start:
grid     resd CELLS*2
shown    resd CELLS*2
idt      resb 2048
keys     resb 128
jprog    resd 8                     ; program table entry for typed Derplang
jcount   resd 1
jnslots  resd 1
hist_n   resd 1
hist_at  resd 1
disk     resd 1                     ; its first port, 0 = nowhere to save
disk_unit resd 1
files    resb FILES*64
filename resb 64
last_code resb 4
jntext   resd 1
jnbufs   resd 1
ring     resb 256
param    resd 20
nparam   resd 1
cur_x    resd 1
cur_y    resd 1
cols     resd 1
rows     resd 1
fg       resd 1
bg       resd 1
old_cursor resd 1
jiffies  resd 1
painted  resd 1
live     resd 1
due      resd 1
last_key resd 1
cur      resd 1
frame    resd 1
trap     resd 1
seed     resd 1
ticks    resd 1
tmpd     resd 1
tmpq     resq 1
numres   resq 1
fmtin    resq 1
exp10    resd 1
bcd      resb 12
digits   resb 16
numbuf   resb 40
rtc      resb 6
rtc2     resb 6
has_serial resb 1
serial_on resb 1
esc      resb 1
private  resb 1
hold     resb 1
cursor_on resb 1
ring_r   resb 1
ring_w   resb 1
brk      resb 1
ext      resb 1
ctrl     resb 1
shift    resb 1
caps     resb 1
negative resb 1
dot      resb 1
bss_end:
section .text
