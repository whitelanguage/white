.weak optional
.weak present
.globl _start
.type _start,%function
.text
_start:
    adrp x1, checks
    add x1, x1, :lo12:checks
    ldp w2, w3, [x1]
    cbnz w2, bad
    cmp w3, #7
    b.ne bad
    ldr w2, [x1, #8]
    cmn w2, #4
    b.ne bad

    // The defined weak symbol still resolves to its real address.
    ldrsw x2, [x1, #12]
    add x2, x1, x2
    add x2, x2, #12
    adrp x3, present
    add x3, x3, :lo12:present
    cmp x2, x3
    b.ne bad

    // An absolute reference to the missing symbol remains zero.
    ldr x2, [x1, #16]
    cbnz x2, bad
    mov x0, #42
    b exit
bad:
    mov x0, #1
exit:
    mov x8, #93
    svc #0

.section .rodata,"a",%progbits
.p2align 3
checks:
    .word optional - .
    .word optional - . + 7
    .word optional - . - 4
    .word present - .
    .quad optional

.data
.p2align 2
.type present,%object
present:
    .word 42
.size present, 4
