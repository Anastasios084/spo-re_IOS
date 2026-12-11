// stack_switch.s -- runs fn(arg) on another stack, on the calling thread (arm64, Apple ABI).
// iOS gives the main thread a fixed 1 MiB stack; the translated game code is written for the 8 MiB that macOS
// gives it (and that runtime/core gives guest threads), so ios/app/main.m runs the runtime on a larger stack of its
// own while staying on the main thread, where UIKit and the message pump must run.
//   void sp_ios_call_on_stack(void *stack_top /* 16-byte aligned */, void (*fn)(void *), void *arg);
// The frame chain stays linked (x29 of the first frame on the new stack points back into the old one), so crash
// reports and debuggers walk through it.
    .text
    .globl _sp_ios_call_on_stack
    .p2align 2
_sp_ios_call_on_stack:
    .cfi_startproc
    stp     x29, x30, [sp, #-16]!
    .cfi_def_cfa_offset 16
    .cfi_offset w30, -8
    .cfi_offset w29, -16
    mov     x29, sp
    .cfi_def_cfa w29, 16
    mov     x9, sp
    sub     x0, x0, #16
    mov     sp, x0
    str     x9, [sp]              // the old stack pointer, at the top of the new stack
    mov     x0, x2
    blr     x1
    ldr     x9, [sp]
    mov     sp, x9
    ldp     x29, x30, [sp], #16
    ret
    .cfi_endproc
