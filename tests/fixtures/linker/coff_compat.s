# tests/fixtures/linker/coff_compat.s
# These entry points are inspected by RtlVirtualUnwind with a simulated frame.
# Calling a machine-frame entry as an ordinary C function would supply the wrong stack.
.text
.globl FramePlain
.seh_proc FramePlain
FramePlain:
    .seh_pushframe
    .seh_endprologue
    nop
    nop
    retq
.seh_endproc

.globl FrameError
.seh_proc FrameError
FrameError:
    .seh_pushframe @code
    .seh_endprologue
    nop
    nop
    retq
.seh_endproc

.globl FrameStack
.seh_proc FrameStack
FrameStack:
    .seh_pushframe
    pushq %rbx
    .seh_pushreg %rbx
    subq $32, %rsp
    .seh_stackalloc 32
    .seh_endprologue
    nop
    nop
    addq $32, %rsp
    popq %rbx
    retq
.seh_endproc

.globl FrameStackError
.seh_proc FrameStackError
FrameStackError:
    .seh_pushframe @code
    pushq %rbx
    .seh_pushreg %rbx
    subq $32, %rsp
    .seh_stackalloc 32
    .seh_endprologue
    nop
    nop
    addq $32, %rsp
    popq %rbx
    retq
.seh_endproc

# Different sections keep these fixups unresolved until the linker assigns RVAs.
.globl Address
Address:
    leaq Target(%rip), %rax
    retq
.globl Rel8
Rel8:
    cmpb $7, Target(%rip)
    retq
.globl Rel16
Rel16:
    cmpw $1000, Target(%rip)
    retq
.globl Rel32
Rel32:
    cmpl $70000, Target(%rip)
    retq

.section .rdata,"dr"
.globl Target
Target:
    .long 42
.globl Fields
Fields:
    .quad Target + 1
    .long AbsoluteTarget + 1
    .rva Target + 2
    .secidx Target
    .secrel32 Target + 3

.section .drectve,"yn"
.ascii " /export:FramePlain /export:FrameError /export:FrameStack /export:FrameStackError"
.ascii " /export:Address /export:Rel8 /export:Rel16 /export:Rel32 /export:Fields,data /export:Target,data"
