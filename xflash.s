# XFLASH.COM - IBM PC110 BIOS flash writer (E28F002BX-T, 256KB)
#
#   XFLASH file
#
# Writes every 256KB-image block that differs from the flash, boot block
# included.  Output is "OK" or an error code "En" only (see README.md).
# The PC110 must be booted from a diskette whose boot sector has 79h at
# offset 0Ah, otherwise POST sets the write lock (port 98h bit0/1) -> E5.
#
# Procedure taken from IBM XPATCH.EXE (see ../XPATCH_ANALYSIS.md).
# Build: sh build.sh  (GNU as/ld/objcopy)

        .intel_syntax noprefix
        .code16
        .text
        .globl  start

        .equ    ERASE_TO, 0x145855      # erase timeout  (x ~30us = ~40s)
        .equ    PROG_TO,  0x208d5       # program timeout (x ~30us = ~4s)
        .equ    VPP_WAIT, 0x1a0a        # VPP rise wait  (x ~30us = ~200ms)
        .equ    RETRIES,  10

        .macro  STAGE ch
        .ifdef  DEBUG
        push    ax
        mov     al, \ch
        call    vmark
        pop     ax
        .endif
        .endm

start:
        cld
        mov     sp, offset stack_top
        mov     bx, offset prog_end + 15
        shr     bx, 4
        mov     ah, 0x4a
        int     0x21
        jc      1f
        mov     bx, 0x4000
        mov     ah, 0x48
        int     0x21                    # AX = segment: keep it intact
        jnc     2f
1:      mov     al, '3'
        jmp     dos_err
2:      mov     [bufseg], ax
        call    screen_pos              # VRAM address of the cursor
        STAGE   'a'

        call    parse_args
        mov     al, '1'
        jc      dos_err
        call    load_file               # exits with E1/E2
        call    motor_off               # timer IRQ won't run from here on
        STAGE   'j'

        call    compare_all             # -> [dirty]
        STAGE   'o'
        cmp     byte ptr [dirty], 0
        jne     write
        mov     dx, offset m_ok
        mov     ah, 9
        int     0x21
        mov     ax, 0x4c00
        int     0x21

# DOS-side error: al = code char
dos_err:
        mov     [m_err+1], al
        mov     ah, 0x4c
        sub     al, '0'
        cmp     al, 9
        jbe     1f
        sub     al, 7
1:      push    ax
        mov     dx, offset m_err
        mov     ah, 9
        int     0x21
        pop     ax
        int     0x21

#---------------------------------------------------------------- write
write:
        call    clear_screen            # BIOS still usable here
        STAGE   'p'
        call    chipset_prep            # cli from here on
        mov     al, '4'
        jc      dos_err
        STAGE   'q'
        in      al, 0x98
        test    al, 3                   # write lock set by POST (38B39h)
        mov     al, '5'
        jnz     early_fail
        call    vpp_on
        STAGE   'r'
        call    check_id                # no erase unless ID reads 89/7C
        STAGE   's'
        mov     al, '6'
        jnc     blocks
early_fail:                             # nothing written -> back to DOS
        push    ax
        call    vpp_off
        call    chipset_restore_full
        pop     ax
        jmp     dos_err

blocks:
        xor     bp, bp                  # bp = block number 0..4
blk_loop:
        mov     al, 1
        mov     cx, bp
        shl     al, cl
        test    [dirty], al
        jz      blk_next
blk_retry:
        mov     ax, bp
        add     al, '0'
        mov     [v_blk], al
        mov     si, offset v_blk        # progress: block number
        call    vshow
        call    erase_block
        jc      blk_fail
        call    program_block
        jc      blk_fail
        call    verify_block
        jc      blk_fail
blk_next:
        inc     bp
        cmp     bp, 5
        jb      blk_loop

        call    vpp_off
        call    chipset_restore         # no INT 15h: BIOS image changed
        cli
        mov     si, offset v_ok
        call    vshow
halt:   cli
        hlt
        jmp     halt

blk_fail:                               # al = code char
        mov     [v_err+1], al
        mov     si, offset v_err
        call    vshow
        call    getkey_kbc              # R = retry this block
        cmp     al, 0x13
        je      blk_retry
        call    vpp_off
        jmp     halt

#================================================================ helpers

# first word on the command line -> fname (asciz).  CF=1 if none
parse_args:
        mov     si, 0x81
        mov     bl, [0x80]
        xor     bh, bh
        mov     byte ptr [bx+0x81], 0
1:      lodsb
        or      al, al
        jz      3f
        cmp     al, ' '
        jbe     1b
        dec     si
        mov     [fname], si
2:      lodsb
        cmp     al, ' '
        ja      2b
        mov     byte ptr [si-1], 0
        clc
        ret
3:      stc
        ret

# load 256KB file into buffer (exits on error)
load_file:
        mov     dx, [fname]
        mov     ax, 0x3d00
        int     0x21
        jc      lf_err
        mov     bx, ax
        # DOS reads into a 4KB bounce buffer in our own block and the CPU
        # copies it to the 256KB buffer.  Needed: letting DOS read straight
        # into the big buffer hangs when it reaches 30000h (seen in 86Box;
        # 30000h-3FFFFh is SMRAM while the BIOS is in SMM).
        mov     ax, cs
        shl     ax, 4                   # low 16 bits of cs*16
        mov     dx, offset bounce_area
        add     ax, dx
        neg     ax
        and     ax, 0x0fff
        add     dx, ax
        mov     [bounce], dx
        mov     bp, [bufseg]
        mov     word ptr [lf_left], 64  # 64 x 4KB
1:
        .ifdef  DEBUG
        mov     ax, [lf_left]
        test    al, 7
        jnz     2f
        neg     ax
        shr     ax, 3
        add     ax, 'b' + 8             # 'b'..'i' per 32KB
        call    vmark
2:
        .endif
        mov     dx, [bounce]
        mov     cx, 0x1000
        mov     ah, 0x3f
        int     0x21
        jc      lf_err
        cmp     ax, 0x1000
        jne     lf_size
        push    es
        mov     es, bp
        xor     di, di
        mov     si, [bounce]
        mov     cx, 0x400
        .byte   0xf3, 0x66, 0xa5        # rep movsd
        pop     es
        add     bp, 0x100
        dec     word ptr [lf_left]
        jnz     1b
        STAGE   'X'                     # all 256KB read
        mov     dx, offset tmpbyte
        mov     cx, 1
        mov     ah, 0x3f
        int     0x21
        jc      lf_err
        or      ax, ax
        jnz     lf_size
        mov     ah, 0x3e
        int     0x21
        STAGE   'Y'                     # file closed
        ret
lf_size:
        mov     al, '2'
        jmp     dos_err
lf_err: mov     al, '1'
        jmp     dos_err

# stop the diskette motor now, as the BIOS does (3401Eh): later the
# interrupts are disabled until power-off, so INT 08h would never do it
motor_off:
        push    es
        mov     ax, 0x40
        mov     es, ax
        cli
        and     byte ptr es:[0x3f], 0xf0        # motor status: all off
        mov     byte ptr es:[0x40], 0           # motor timeout count
        mov     dx, 0x3f2
        mov     al, 0x0c                        # DOR: no reset, DMA/IRQ on, motors off
        out     dx, al
        sti
        pop     es
        ret

# clear the screen and home the cursor without changing the video mode,
# then take the new VRAM position
clear_screen:
        push    es
        mov     ax, 0x40
        mov     es, ax
        mov     dh, es:[0x84]           # rows - 1 (EGA/VGA BIOS)
        or      dh, dh
        jnz     1f
        mov     dh, 24
1:      mov     dl, es:[0x4a]           # columns
        dec     dl
        pop     es
        xor     cx, cx
        mov     bh, 0x07
        mov     ax, 0x0600              # scroll up all = clear
        int     0x10
        mov     ah, 0x02                # cursor to 0,0 on page 0
        xor     bh, bh
        xor     dx, dx
        int     0x10
        .ifdef  DEBUG
        mov     word ptr [vcol], 0
        .endif
        jmp     screen_pos

# cursor position of page 0 -> [vseg]:[voff] (current mode kept)
screen_pos:
        push    es
        mov     ax, 0x40
        mov     es, ax
        mov     word ptr [vseg], 0xb800
        cmp     byte ptr es:[0x49], 7
        jne     1f
        mov     word ptr [vseg], 0xb000
1:      mov     al, es:[0x51]           # row
        mov     bl, es:[0x4a]           # columns
        mul     bl
        xor     bh, bh
        mov     bl, es:[0x50]           # column
        add     ax, bx
        shl     ax, 1
        add     ax, es:[0x4e]           # page start
        mov     [voff], ax
        pop     es
        ret

# compare buffer with flash for all 5 blocks -> [dirty] bitmask
compare_all:
        STAGE   'k'
        call    chipset_prep
        mov     al, '4'
        jc      dos_err
        STAGE   'l'
        mov     byte ptr [dirty], 0
        xor     bp, bp
2:      call    compare_block
        jnc     3f
        mov     al, 1
        mov     cx, bp
        shl     al, cl
        or      [dirty], al
3:      inc     bp
        cmp     bp, 5
        jb      2b
        STAGE   'm'
        call    chipset_restore
        STAGE   'n'
        mov     ax, 0x5380
        mov     bx, 0x8000
        int     0x15
        ret

# --- chipset / VPP (sequence identical to XPATCH 0x0071 / 0x015A) ---
chipset_prep:
        mov     ax, 0x5380
        mov     bx, 0x8001
        int     0x15
        jnc     1f
        ret                             # CF=1
1:      mov     al, 0x8e                # NMI off
        out     0x70, al
        jmp     .+2
        in      al, 0x71
        cli
        call    cfg_unlock
        mov     al, 0xfe
        out     0x24, al
        jmp     .+2
        in      al, 0x25
        mov     [sv_fe], al
        and     al, 0xfe
        mov     ah, al
        mov     al, 0xfe
        out     0x24, al
        jmp     .+2
        mov     al, ah
        out     0x25, al
        jmp     .+2
        call    cfg_close
        mov     bx, 0
2:      mov     al, [ec_idx+bx]
        out     0xec, al
        jmp     .+2
        in      al, 0xed
        mov     [ec_save+bx], al
        and     al, [ec_and+bx]
        or      al, [ec_or+bx]
        mov     ah, al
        mov     al, [ec_idx+bx]
        out     0xec, al
        jmp     .+2
        mov     al, ah
        out     0xed, al
        jmp     .+2
        inc     bx
        cmp     bx, 5
        jb      2b
        out     0xf9, al
        mov     eax, cr0
        mov     [sv_cr0], eax
        or      eax, 0x60000000         # CD|NW: cache off
        mov     cr0, eax
        invd
        clc
        ret

chipset_restore:
        cli
        mov     al, 0
        call    select                  # A17 back to normal (upper half)
        mov     al, 0x0e                # NMI on
        out     0x70, al
        jmp     .+2
        in      al, 0x71
        call    cfg_unlock
        mov     al, 0xfe
        out     0x24, al
        jmp     .+2
        mov     al, [sv_fe]
        out     0x25, al
        jmp     .+2
        call    cfg_close
        mov     bx, 0
1:      mov     al, [ec_idx+bx]
        out     0xec, al
        jmp     .+2
        mov     al, [ec_save+bx]
        out     0xed, al
        jmp     .+2
        inc     bx
        cmp     bx, 5
        jb      1b
        out     0xf9, al
        invd
        mov     eax, [sv_cr0]
        mov     cr0, eax
        sti
        ret

# restore + INT 15h AX=5380h BX=8000h (BIOS's own counterpart of 8001h,
# see 3DEB3h).  Only while flash is unchanged: it runs BIOS code.
chipset_restore_full:
        call    chipset_restore
        mov     ax, 0x5380
        mov     bx, 0x8000
        int     0x15
        ret

cfg_unlock:
        mov     dx, 0xfc23
        in      al, dx
        mov     dx, 0xf023
        in      al, dx
        mov     dx, 0xc023
        in      al, dx
        mov     dx, 0x0023
        in      al, dx
        jmp     .+2
        ret
cfg_close:
        mov     al, 0xfa
        out     0x24, al
        jmp     .+2
        mov     al, 1
        out     0x25, al
        jmp     .+2
        out     0xfb, al
        ret

# al = 1: flash 00000-1FFFF in E0000-FFFFF, 0: 20000-3FFFF (port 98h bit2)
select:
        push    ax
        mov     ah, al
        in      al, 0x98
        and     al, 0xfb
        or      ah, ah
        jz      1f
        or      al, 4
1:      out     0x98, al
        pop     ax
        ret

vpp_on:
        in      al, 0x98
        or      al, 8
        out     0x98, al
        mov     cx, VPP_WAIT
1:      call    tick
        loop    1b
        ret
vpp_off:
        in      al, 0x98
        and     al, 0xf7
        out     0x98, al
        ret

# ~30us delay: two toggles of refresh bit (port 61h bit4), as XPATCH
tick:
        push    ax
        push    cx
        mov     cx, 2
        in      al, 0x61
        and     al, 0x10
        mov     ah, al
1:      in      al, 0x61
        and     al, 0x10
        cmp     al, ah
        je      1b
        mov     ah, al
        loop    1b
        pop     cx
        pop     ax
        ret

# read intelligent identifier at device address 0/1, CF=1 if not 89h/7Ch
check_id:
        push    es
        mov     al, 1
        call    select
        mov     ax, 0xe000
        mov     es, ax
        mov     byte ptr es:[0], 0x90
        mov     al, es:[0]
        mov     ah, es:[1]
        mov     byte ptr es:[0], 0xff
        mov     bx, ax
        mov     al, 0
        call    select
        pop     es
        cmp     bx, 0x7c89
        je      1f
        stc
        ret
1:      clc
        ret

# poll status at es:di; ecx = timeout. CF=1 on timeout or error bits.
# always returns the chip to read-array mode.
poll:
        push    ecx
1:      mov     al, es:[di]
        test    al, 0x80
        jz      2f
        test    al, 0x38
        jnz     3f
        clc
        jmp     4f
2:      call    tick
        dec     ecx
        jnz     1b
3:      stc
4:      mov     byte ptr es:[di], 0xff
        pop     ecx
        ret

# ---- chunk table helpers.  bx = offset of chunk entry (10 bytes) ----
# +0 sel  +1 block  +2 wseg  +4 woff  +6 dwords  +8 buffer paragraph
compare_chunk:                          # CF=1 if different
        push    cx
        push    ds
        push    es
        mov     al, [chunks+bx]
        call    select
        mov     cx, [chunks+bx+6]
        mov     di, [chunks+bx+4]
        mov     ax, [chunks+bx+2]
        mov     es, ax
        mov     ax, [bufseg]
        add     ax, [chunks+bx+8]
        xor     si, si
        mov     ds, ax
        .byte   0xf3, 0x66, 0xa7        # repe cmpsd
        pop     es
        pop     ds
        pop     cx
        je      1f
        stc
        ret
1:      clc
        ret

blank_chunk:                            # CF=1 if not all FF
        push    cx
        push    es
        mov     al, [chunks+bx]
        call    select
        mov     cx, [chunks+bx+6]
        mov     di, [chunks+bx+4]
        mov     ax, [chunks+bx+2]
        mov     es, ax
        mov     eax, 0xffffffff
        .byte   0xf3, 0x66, 0xaf        # repe scasd
        pop     es
        pop     cx
        je      1f
        stc
        ret
1:      clc
        ret

program_chunk:                          # CF=1 on error, al = code char
        push    ds
        push    es
        mov     al, [chunks+bx]
        call    select
        mov     cx, [chunks+bx+6]
        shl     cx, 2                   # bytes (0 = 65536)
        mov     di, [chunks+bx+4]
        mov     ax, [chunks+bx+2]
        mov     es, ax
        mov     ax, [bufseg]
        add     ax, [chunks+bx+8]
        xor     si, si
        mov     ds, ax
pc_byte:
        mov     dl, [si]
        cmp     dl, 0xff
        je      pc_next                 # erased already
        mov     dh, RETRIES
pc_try: mov     byte ptr es:[di], 0x40
        mov     es:[di], dl
        push    ecx
        mov     ecx, PROG_TO
        call    poll
        pop     ecx
        mov     al, '9'
        jc      pc_err
        cmp     es:[di], dl
        je      pc_next
        dec     dh
        jnz     pc_try
        mov     al, 'A'
        jmp     pc_err
pc_next:
        inc     si
        inc     di
        loop    pc_byte
        pop     es
        pop     ds
        clc
        ret
pc_err: pop     es
        pop     ds
        stc
        ret

# ---- block level.  bp = block 0..4 ----
blk_first:                              # -> bx = first chunk entry, cx = count
        mov     si, bp
        shl     si, 1
        mov     bx, [blk_chunk+si]
        mov     cx, [blk_count+si]
        ret

compare_block:                          # CF=1 if any chunk differs
        call    blk_first
1:      call    compare_chunk
        jc      2f
        add     bx, 10
        loop    1b
        clc
2:      ret

verify_block:
        call    blk_first
1:      call    compare_chunk
        mov     al, 'B'
        jc      2f
        add     bx, 10
        loop    1b
        clc
2:      ret

program_block:
        call    blk_first
1:      push    cx
        call    program_chunk
        pop     cx
        jc      2f
        add     bx, 10
        loop    1b
        clc
2:      ret

erase_block:
        call    blk_first
        push    cx
        push    bx
        push    es
        mov     al, [chunks+bx]
        call    select
        mov     di, [chunks+bx+4]
        mov     ax, [chunks+bx+2]
        mov     es, ax
        mov     byte ptr es:[di], 0x50  # clear status register
        mov     byte ptr es:[di], 0x20  # erase setup
        mov     byte ptr es:[di], 0xd0  # erase confirm
        mov     ecx, ERASE_TO
        call    poll
        pop     es
        pop     bx
        pop     cx
        mov     al, '7'
        jc      2f
1:      call    blank_chunk
        mov     al, '8'
        jc      2f
        add     bx, 10
        loop    1b
        clc
2:      ret

# ---- screen: write asciz si at the saved cursor position, characters
# only (attributes and video mode are left as they are) ----
vshow:
        push    es
        push    di
        push    ax
        mov     es, [vseg]
        mov     di, [voff]
1:      lodsb
        or      al, al
        jz      2f
        stosb
        inc     di
        jmp     1b
2:      pop     ax
        pop     di
        pop     es
        ret

.ifdef DEBUG
# append character al to the trail on the cursor line (col 40+)
vmark:                                  # preserves all flags
        pushf
        push    es
        push    di
        mov     es, [vseg]
        mov     di, [voff]
        add     di, [vcol]
        mov     es:[di+80], al
        add     word ptr [vcol], 2
        pop     di
        pop     es
        popf
        ret
vcol:   .word 0
.endif

# wait for a key press via the 8042 directly (BIOS may be unusable)
getkey_kbc:
1:      in      al, 0x64
        test    al, 1
        jz      1b
        in      al, 0x60
        test    al, 0x80                # ignore break codes
        jnz     1b
        ret

#================================================================ data
chunks:
        .byte 1,0
        .word 0xe000, 0x0000, 0x4000, 0x0000    # 00000-0FFFF
        .byte 1,0
        .word 0xf000, 0x0000, 0x4000, 0x1000    # 10000-1FFFF
        .byte 0,1
        .word 0xe000, 0x0000, 0x4000, 0x2000    # 20000-2FFFF
        .byte 0,1
        .word 0xf000, 0x0000, 0x2000, 0x3000    # 30000-37FFF
        .byte 0,2
        .word 0xf000, 0x8000, 0x0800, 0x3800    # 38000-39FFF
        .byte 0,3
        .word 0xf000, 0xa000, 0x0800, 0x3a00    # 3A000-3BFFF
        .byte 0,4
        .word 0xf000, 0xc000, 0x1000, 0x3c00    # 3C000-3FFFF boot
blk_chunk:  .word 0, 20, 40, 50, 60
blk_count:  .word 2, 2, 1, 1, 1

ec_idx:     .byte 0x11, 0x12, 0x17, 0x18, 0x0c
ec_and:     .byte 0x00, 0x00, 0x00, 0x00, 0x8f
ec_or:      .byte 0x00, 0x00, 0x55, 0x55, 0x00
ec_save:    .byte 0, 0, 0, 0, 0
sv_fe:      .byte 0
sv_cr0:     .long 0
bufseg:     .word 0
fname:      .word 0
vseg:       .word 0xb800
voff:       .word 0
dirty:      .byte 0
tmpbyte:    .byte 0
bounce:     .word 0
lf_left:    .word 0

m_ok:       .ascii "OK\r\n$"
m_err:      .ascii "E?\r\n$"
v_blk:      .asciz "0 "
v_ok:       .asciz "OK"
v_err:      .asciz "E?"

# Work areas live past the end of the file: DOS gives a COM program the
# whole 64KB segment, so they need no bytes in XFLASH.COM.  Nothing here
# relies on initial contents.
            .balign 16, 0
file_end:
            .equ    bounce_area, file_end           # 8KB, 4KB-aligned 4KB window inside
            .equ    stack_top, bounce_area + 8192 + 4096
            .equ    prog_end, stack_top
