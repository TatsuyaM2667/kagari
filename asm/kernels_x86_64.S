# kagari / saguri 共用カーネル (x86-64 SSE2, System V ABI)
#
# SSE2 は x86-64 の必須機能なので、CPU 判定なしでどの機種でも動く。
# 同じ仕様の移植版が search/saguri/kernels.odin と browser/src/kernels.zig にあり、
# x86-64 以外ではそちらが使われる。tests/ で両者の一致を確認している。

    .intel_syntax noprefix
    .text

# ---------------------------------------------------------------------------
# void kgr_lower(u8 *dst, const u8 *src, usize n)
#   ASCII の A-Z だけを小文字化してコピーする。0x80 以上は触らないので UTF-8 でも安全。
# ---------------------------------------------------------------------------
    .globl kgr_lower
    .hidden kgr_lower
    .type kgr_lower, @function
    .p2align 4
kgr_lower:
    xor     eax, eax
    cmp     rdx, 16
    jb      2f
    movdqa  xmm3, [rip + .Lbias]        # 'A'..'Z' を符号付き最小値側へ寄せる
    movdqa  xmm4, [rip + .Llimit]
    movdqa  xmm5, [rip + .Lcase]
    lea     r8, [rdx - 16]
1:
    movdqu  xmm0, [rsi + rax]
    movdqa  xmm1, xmm0
    paddb   xmm1, xmm3
    movdqa  xmm2, xmm4
    pcmpgtb xmm2, xmm1                  # biased < limit なら大文字
    pand    xmm2, xmm5
    por     xmm0, xmm2
    movdqu  [rdi + rax], xmm0
    add     rax, 16
    cmp     rax, r8
    jbe     1b
2:
    cmp     rax, rdx
    jae     4f
3:
    movzx   ecx, byte ptr [rsi + rax]
    lea     r9d, [rcx - 'A']
    lea     r10d, [rcx + 32]
    cmp     r9d, 26
    cmovb   ecx, r10d
    mov     [rdi + rax], cl
    inc     rax
    cmp     rax, rdx
    jb      3b
4:
    ret
    .size kgr_lower, . - kgr_lower

# ---------------------------------------------------------------------------
# isize kgr_find(const u8 *hay, usize hay_len, const u8 *needle, usize needle_len)
#   部分文字列検索。先頭と末尾のバイトを 16 個同時に比べ、候補だけ全体を照合する。
#   見つからなければ -1、needle が空なら 0。
# ---------------------------------------------------------------------------
    .globl kgr_find
    .hidden kgr_find
    .type kgr_find, @function
    .p2align 4
kgr_find:
    test    rcx, rcx
    jz      .Lfind_zero
    cmp     rsi, rcx
    jb      .Lfind_none
    push    rbx
    push    r12
    sub     rsi, rcx                    # rsi = 最後に試せる開始位置
    xor     r8d, r8d                    # r8  = 現在位置
    lea     r9, [rdi + rcx - 1]         # r9  = 末尾バイト側の基準
    movzx   eax, byte ptr [rdx]
    movd    xmm0, eax
    punpcklbw xmm0, xmm0
    pshuflw xmm0, xmm0, 0
    punpcklqdq xmm0, xmm0
    movzx   eax, byte ptr [rdx + rcx - 1]
    movd    xmm1, eax
    punpcklbw xmm1, xmm1
    pshuflw xmm1, xmm1, 0
    punpcklqdq xmm1, xmm1
.Lfind_block:
    lea     rax, [r8 + 15]
    cmp     rax, rsi
    ja      .Lfind_tail                 # 16 個の開始位置がすべて有効な間だけ SIMD
    movdqu  xmm2, [rdi + r8]
    movdqu  xmm3, [r9 + r8]
    pcmpeqb xmm2, xmm0
    pcmpeqb xmm3, xmm1
    pand    xmm2, xmm3
    pmovmskb ebx, xmm2
.Lfind_bits:
    test    ebx, ebx
    jz      .Lfind_next
    bsf     eax, ebx
    lea     r10, [r8 + rax]
    lea     r11, [rdi + r10]
    xor     r12d, r12d
5:
    mov     al, [r11 + r12]
    cmp     al, [rdx + r12]
    jne     6f
    inc     r12
    cmp     r12, rcx
    jb      5b
    mov     rax, r10
    jmp     .Lfind_ret
6:
    lea     eax, [rbx - 1]
    and     ebx, eax
    jmp     .Lfind_bits
.Lfind_next:
    add     r8, 16
    jmp     .Lfind_block
.Lfind_tail:
    cmp     r8, rsi
    ja      .Lfind_miss
    lea     r11, [rdi + r8]
    xor     r12d, r12d
7:
    mov     al, [r11 + r12]
    cmp     al, [rdx + r12]
    jne     8f
    inc     r12
    cmp     r12, rcx
    jb      7b
    mov     rax, r8
    jmp     .Lfind_ret
8:
    inc     r8
    jmp     .Lfind_tail
.Lfind_miss:
    mov     rax, -1
.Lfind_ret:
    pop     r12
    pop     rbx
    ret
.Lfind_none:
    mov     rax, -1
    ret
.Lfind_zero:
    xor     eax, eax
    ret
    .size kgr_find, . - kgr_find

# ---------------------------------------------------------------------------
# void kgr_bm25(f32 *scores, f32 *cover, const u32 *docs, const u32 *tfs,
#               const f32 *norms, usize n, f32 idf, f32 k1p1)
#   scores[docs[i]] += idf * k1p1 * tf / (tf + norms[docs[i]])
#   cover [docs[i]] += idf
#   1 つの語のポスティング列には同じ文書が 2 度現れない (呼び出し側の保証)。
# ---------------------------------------------------------------------------
    .globl kgr_bm25
    .hidden kgr_bm25
    .type kgr_bm25, @function
    .p2align 4
kgr_bm25:
    push    rbx
    push    r12
    movaps  xmm6, xmm0                  # xmm6 = idf
    mulss   xmm1, xmm0
    movaps  xmm7, xmm1                  # xmm7 = idf * k1p1
    movaps  xmm5, xmm7
    shufps  xmm5, xmm5, 0
    xor     eax, eax
    mov     r12, r9
    and     r12, -4
    jz      2f
1:
    mov     r10d, [rdx + rax*4]
    mov     r11d, [rdx + rax*4 + 4]
    movss   xmm2, [r8 + r10*4]
    movss   xmm3, [r8 + r11*4]
    unpcklps xmm2, xmm3
    mov     r10d, [rdx + rax*4 + 8]
    mov     r11d, [rdx + rax*4 + 12]
    movss   xmm3, [r8 + r10*4]
    movss   xmm4, [r8 + r11*4]
    unpcklps xmm3, xmm4
    movlhps xmm2, xmm3                  # norms x4
    movdqu  xmm0, [rcx + rax*4]
    cvtdq2ps xmm0, xmm0                 # tf x4
    addps   xmm2, xmm0
    mulps   xmm0, xmm5
    divps   xmm0, xmm2
    .irp lane, 0, 1, 2, 3
    mov     r10d, [rdx + rax*4 + \lane*4]
    movss   xmm1, [rdi + r10*4]
    addss   xmm1, xmm0
    movss   [rdi + r10*4], xmm1
    movss   xmm1, [rsi + r10*4]
    addss   xmm1, xmm6
    movss   [rsi + r10*4], xmm1
    .if \lane < 3
    shufps  xmm0, xmm0, 0x39            # 次のレーンを先頭へ
    .endif
    .endr
    add     rax, 4
    cmp     rax, r12
    jb      1b
2:
    cmp     rax, r9
    jae     4f
3:
    mov     r10d, [rdx + rax*4]
    cvtsi2ss xmm0, dword ptr [rcx + rax*4]
    movss   xmm2, [r8 + r10*4]
    addss   xmm2, xmm0
    mulss   xmm0, xmm7
    divss   xmm0, xmm2
    addss   xmm0, [rdi + r10*4]
    movss   [rdi + r10*4], xmm0
    movss   xmm1, [rsi + r10*4]
    addss   xmm1, xmm6
    movss   [rsi + r10*4], xmm1
    inc     rax
    cmp     rax, r9
    jb      3b
4:
    pop     r12
    pop     rbx
    ret
    .size kgr_bm25, . - kgr_bm25

    .section .rodata
    .p2align 4
.Lbias:  .fill 16, 1, 0x3f              # 0x80 - 'A'
.Llimit: .fill 16, 1, 0x9a              # 0x80 + 26
.Lcase:  .fill 16, 1, 0x20

    .section .note.GNU-stack, "", @progbits
