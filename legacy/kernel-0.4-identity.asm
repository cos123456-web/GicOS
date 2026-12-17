; ============================================================
;  MyOS 0.4  ——  内存管理内核
;    1. 物理帧分配器：位图管理 4KB 物理页（首次适配 + 连续分配）
;    2. 内核堆：kmalloc/kfree，块分裂 + 邻接合并 + 按需扩容
;    3. 分页：两级页表，4KB 页，身份映射全部可用内存，CR0.PG 打开
;    4. 命令解释器：help / mem / alloc / free / pf / clear / uptime
; ============================================================
BITS 32
ORG 0x10000

; ---------------- 内存布局常量 ----------------
IDT_BASE      equ 0x20000
PMM_BITMAP    equ 0x30000          ; 位图：1 bit = 1 帧(4KB)
MAX_FRAMES    equ 32768            ; 最多管 128MB
E820_BUF      equ 0x5000           ; 引导阶段存的内存地图
E820_CNT      equ 0x4FF0
ARENA_FRAMES  equ 32               ; 每个堆区 32 帧 = 128KB
PAGE_MAP_CAP  equ 0x8000000        ; 分页最多身份映射到 128MB

; ---------------- 屏幕几何 ----------------
WIN_ROW0      equ 3
WIN_ROW1      equ 18
WIN_COL0      equ 12
WIN_COL1      equ 67
TXT_ROW0      equ 8
TXT_ROW1      equ 17
TXT_COL0      equ 14
TXT_COL1      equ 65

kernel_entry:
    cld
    mov esp, 0x90000

    call load_gdt
    call clear_screen
    call draw_window
    call draw_taskbar
    call console_clear
    call setup_idt
    call remap_pic
    call flush_kbd

    call pmm_init                 ; 1. 物理帧
    call paging_init              ; 2. 分页
    call heap_init                ; 3. 内核堆

    call init_pit
    call boot_banner
    call update_cursor
    sti
.idle:
    hlt
    jmp .idle

; ============================================================
;  GDT
; ============================================================
load_gdt:
    lgdt [kgdtr]
    mov ax, 0x10
    mov ds, ax
    mov es, ax
    mov fs, ax
    mov gs, ax
    mov ss, ax
    ret

kgdt:
    dq 0x0000000000000000
    dq 0x00CF9A000000FFFF
    dq 0x00CF92000000FFFF
kgdt_end:
kgdtr:
    dw kgdt_end - kgdt - 1
    dd kgdt

; ============================================================
;  屏幕绘制
; ============================================================
clear_screen:
    mov edi, 0xB8000
    mov ecx, 80*25
    mov ax, 0x1F20                ; 蓝底白字
    rep stosw
    ret

; 在 (row,col) 写以 0 结尾字符串
;   esi = 字符串, edx = (row<<8)|col, ah = 属性
put_str_at:
    push eax
    push ecx
    push edi
    push esi
    mov ecx, edx
    shr ecx, 8
    and edx, 0xFF
    imul ecx, ecx, 80
    add ecx, edx
    lea edi, [0xB8000 + ecx*2]
.l:
    mov al, [esi]
    test al, al
    jz  .d
    mov [edi], al
    mov [edi+1], ah
    add edi, 2
    inc esi
    jmp .l
.d:
    pop esi
    pop edi
    pop ecx
    pop eax
    ret

; 用属性 ah 填空格：ecx = 个数, edi 已指向起点
fill_cells:
    mov al, ' '
.f:
    mov [edi], al
    mov [edi+1], ah
    add edi, 2
    dec ecx
    jnz .f
    ret

draw_window:
    mov ebx, WIN_ROW0
.row:
    mov eax, ebx
    imul eax, eax, 80
    add eax, WIN_COL0
    lea edi, [0xB8000 + eax*2]
    mov ecx, WIN_COL1 - WIN_COL0 + 1
    mov ah, 0x70
    call fill_cells
    inc ebx
    cmp ebx, WIN_ROW1
    jbe .row

    ; 标题栏
    mov eax, WIN_ROW0
    imul eax, eax, 80
    add eax, WIN_COL0
    lea edi, [0xB8000 + eax*2]
    mov ecx, WIN_COL1 - WIN_COL0 + 1
    mov ah, 0x1F
    call fill_cells

    mov esi, s_title
    mov edx, (WIN_ROW0 << 8) | (WIN_COL0 + 2)
    mov ah, 0x1F
    call put_str_at

    mov esi, s_hint1
    mov edx, (5 << 8) | (WIN_COL0 + 2)
    mov ah, 0x70
    call put_str_at

    mov esi, s_hint2
    mov edx, (6 << 8) | (WIN_COL0 + 2)
    mov ah, 0x70
    call put_str_at
    ret

draw_taskbar:
    mov eax, 24
    imul eax, eax, 80
    lea edi, [0xB8000 + eax*2]
    mov ecx, 80
    mov ah, 0x70
    call fill_cells

    mov esi, s_taskbar
    mov edx, (24 << 8) | 2
    mov ah, 0x70
    call put_str_at
    ret

; 任务栏右侧时钟：UP MM:SS
draw_clock:
    push eax
    push ebx
    push edx
    mov eax, [ticks]
    xor edx, edx
    mov ecx, 100
    div ecx                       ; eax = 秒
    xor edx, edx
    mov ecx, 60
    div ecx                       ; eax = 分, edx = 秒
    mov ebx, edx                  ; 秒

    push eax
    mov esi, s_clock
    mov edx, (24 << 8) | 62
    mov ah, 0x70
    call put_str_at
    pop eax
    mov edx, (24 << 8) | 65
    call pdec2                    ; 分

    mov esi, s_colon
    mov edx, (24 << 8) | 67
    mov ah, 0x70
    call put_str_at

    mov eax, ebx
    mov edx, (24 << 8) | 68
    call pdec2                    ; 秒
    pop edx
    pop ebx
    pop eax
    ret

; 两位十进制：eax = 数值(0..99), edx = (row<<8)|col
pdec2:
    push eax
    push ebx
    push ecx
    push edi
    push esi
    mov ecx, edx
    shr ecx, 8
    and edx, 0xFF
    imul ecx, ecx, 80
    add ecx, edx
    lea edi, [0xB8000 + ecx*2]
    xor edx, edx
    mov ecx, 10
    div ecx                       ; eax = 十位, edx = 个位
    add al, '0'
    mov [edi], al
    mov byte [edi+1], 0x70
    add dl, '0'
    mov [edi+2], dl
    mov byte [edi+3], 0x70
    pop esi
    pop edi
    pop ecx
    pop ebx
    pop eax
    ret

; ============================================================
;  IDT + 异常
; ============================================================
setup_idt:
    mov edi, IDT_BASE
    mov ecx, 256
.fill:
    mov eax, irq_stub
    mov word [edi], ax
    mov word [edi+2], 0x08
    mov byte [edi+4], 0
    mov byte [edi+5], 0x8E
    shr eax, 16
    mov word [edi+6], ax
    add edi, 8
    dec ecx
    jnz .fill

    ; 32 个异常
    mov ecx, 32
    mov ebx, exc_vecs
    mov edi, IDT_BASE
.slot:
    mov eax, [ebx]
    mov word [edi], ax
    mov word [edi+2], 0x08
    mov byte [edi+4], 0
    mov byte [edi+5], 0x8E
    shr eax, 16
    mov word [edi+6], ax
    add ebx, 4
    add edi, 8
    dec ecx
    jnz .slot

    ; 定时器 IRQ0 -> 0x20
    mov edi, IDT_BASE + 0x20*8
    mov eax, timer_handler
    mov word [edi], ax
    mov word [edi+2], 0x08
    mov byte [edi+4], 0
    mov byte [edi+5], 0x8E
    shr eax, 16
    mov word [edi+6], ax

    ; 键盘 IRQ1 -> 0x21
    mov edi, IDT_BASE + 0x21*8
    mov eax, keyboard_handler
    mov word [edi], ax
    mov word [edi+2], 0x08
    mov byte [edi+4], 0
    mov byte [edi+5], 0x8E
    shr eax, 16
    mov word [edi+6], ax

    lidt [idt_ptr]
    ret

remap_pic:
    mov al, 0x11
    out 0x20, al
    call io_delay
    out 0xA0, al
    call io_delay
    mov al, 0x20
    out 0x21, al
    call io_delay
    mov al, 0x28
    out 0xA1, al
    call io_delay
    mov al, 0x04
    out 0x21, al
    call io_delay
    mov al, 0x02
    out 0xA1, al
    call io_delay
    mov al, 0x01
    out 0x21, al
    call io_delay
    out 0xA1, al
    call io_delay
    mov al, 0xFF
    out 0x21, al
    out 0xA1, al
    ret

io_delay:
    nop
    nop
    nop
    ret

flush_kbd:
    in al, 0x64
    test al, 1
    jz .done
    in al, 0x60
    jmp flush_kbd
.done:
    ret

init_pit:
    mov al, 0x36
    out 0x43, al
    mov ax, 11932                 ; 1193182 / 11932 ≈ 100Hz
    out 0x40, al
    mov al, ah
    out 0x40, al
    mov al, 0xFC                  ; 放行 IRQ0 + IRQ1
    out 0x21, al
    mov al, 0xFF
    out 0xA1, al
    ret

; ---------------- 异常入口 ----------------
%macro ISR_NOERR 1
isr%1:
    push dword 0
    push dword %1
    jmp isr_common
%endmacro

%macro ISR_ERR 1
isr%1:
    push dword %1
    jmp isr_common
%endmacro

ISR_NOERR 0
ISR_NOERR 1
ISR_NOERR 2
ISR_NOERR 3
ISR_NOERR 4
ISR_NOERR 5
ISR_NOERR 6
ISR_NOERR 7
ISR_ERR   8
ISR_NOERR 9
ISR_ERR   10
ISR_ERR   11
ISR_ERR   12
ISR_ERR   13
ISR_ERR   14
ISR_NOERR 15
ISR_NOERR 16
ISR_ERR   17
ISR_NOERR 18
ISR_NOERR 19
ISR_NOERR 20
ISR_ERR   21
ISR_NOERR 22
ISR_NOERR 23
ISR_NOERR 24
ISR_NOERR 25
ISR_NOERR 26
ISR_NOERR 27
ISR_NOERR 28
ISR_ERR   29
ISR_ERR   30
ISR_NOERR 31

isr_common:
    cli
    mov eax, [esp]                ; 向量号
    mov ebx, [esp+4]              ; 错误码
    mov ecx, [esp+8]              ; EIP
    call panic
.hang:
    hlt
    jmp .hang

; 默认中断出口：只回 EOI，防止没处理的中断把系统卡住
irq_stub:
    pushad
    mov al, 0x20
    out 0xA0, al
    out 0x20, al
    popad
    iret

; ---------------- 红色诊断页 ----------------
; eax = 向量, ebx = 错误码, ecx = EIP
panic:
    push eax
    push ebx
    push ecx

    mov edi, 0xB8000
    mov ecx, 80*25
    mov ax, 0x4F20
    rep stosw

    mov esi, s_panic_title
    mov edx, (1 << 8) | 3
    mov ah, 0x4F
    call put_str_at

    mov esi, s_l_vec
    mov edx, (4 << 8) | 3
    mov ah, 0x4F
    call put_str_at
    mov eax, [esp+8]
    mov edx, (4 << 8) | 13
    call put_hex_at

    mov esi, s_l_err
    mov edx, (5 << 8) | 3
    mov ah, 0x4F
    call put_str_at
    mov eax, [esp+4]
    mov edx, (5 << 8) | 13
    call put_hex_at

    mov esi, s_l_eip
    mov edx, (6 << 8) | 3
    mov ah, 0x4F
    call put_str_at
    mov eax, [esp]
    mov edx, (6 << 8) | 13
    call put_hex_at

    mov esi, s_l_cr2
    mov edx, (7 << 8) | 3
    mov ah, 0x4F
    call put_str_at
    mov eax, cr2
    mov edx, (7 << 8) | 13
    call put_hex_at

    mov esi, s_l_efl
    mov edx, (8 << 8) | 3
    mov ah, 0x4F
    call put_str_at
    pushfd
    pop eax
    mov edx, (8 << 8) | 13
    call put_hex_at

    ; 异常名
    mov eax, [esp+8]
    cmp eax, 31
    ja  .noname
    mov esi, [exc_names + eax*4]
    mov edx, (10 << 8) | 3
    mov ah, 0x4F
    call put_str_at
.noname:

    ; 缺页单独多给一句
    cmp dword [esp+8], 14
    jne .notpf
    mov esi, s_pf_note
    mov edx, (12 << 8) | 3
    mov ah, 0x4F
    call put_str_at
.notpf:

    mov esi, s_panic_hint1
    mov edx, (15 << 8) | 3
    mov ah, 0x4F
    call put_str_at
    mov esi, s_panic_hint2
    mov edx, (16 << 8) | 3
    mov ah, 0x4F
    call put_str_at

    pop ecx
    pop ebx
    pop eax
.hang:
    cli
    hlt
    jmp .hang

; 在 (row,col) 输出 8 位十六进制，eax = 值
put_hex_at:
    pushad
    mov ecx, edx
    shr ecx, 8
    and edx, 0xFF
    imul ecx, ecx, 80
    add ecx, edx
    lea edi, [0xB8000 + ecx*2]
    mov ecx, 8
.d:
    rol eax, 4
    mov ebx, eax
    and ebx, 0xF
    add bl, '0'
    cmp bl, '9'
    jbe .ok
    add bl, 7
.ok:
    mov [edi], bl
    mov byte [edi+1], 0x4F
    add edi, 2
    dec ecx
    jnz .d
    popad
    ret

; ============================================================
;  物理帧分配器（位图）
;  1 bit = 1 帧(4KB)；bit=1 已用，bit=0 空闲
; ============================================================
pmm_init:
    ; 1. 先全部标成已用
    mov edi, PMM_BITMAP
    mov ecx, MAX_FRAMES / 8
    mov al, 0xFF
    rep stosb

    mov dword [pmm_total], 0
    mov dword [pmm_used], 0
    mov dword [pmm_last], 0x100
    mov dword [ram_top], 0

    mov ecx, [E820_CNT]
    test ecx, ecx
    jnz .have_map

    ; 没有地图就假设 1MB..9MB 可用（保底）
    mov dword [ram_top], 0x900000
    mov esi, 0x100
.fb:
    cmp esi, 0x900
    jae .fb_done
    btr dword [PMM_BITMAP], esi
    inc dword [pmm_total]
    inc esi
    jmp .fb
.fb_done:
    ret

.have_map:
    mov esi, E820_BUF
    mov ebp, ecx                  ; 剩余条目
.next:
    test ebp, ebp
    jz  .done
    cmp dword [esi + 16], 1       ; 类型 1 = 可用
    jne .skip
    mov eax, [esi]                ; 基址低 32 位
    mov edx, [esi + 4]            ; 基址高 32 位
    test edx, edx
    jnz .skip                     ; 4GB 以上忽略
    cmp eax, 0x100000
    jb  .skip                     ; 1MB 以下不碰

    mov ebx, [esi + 8]            ; 长度低 32 位
    cmp dword [esi + 12], 0
    je  .len_ok
    mov ebx, 0xFFFFFFFF           ; 长度超 4GB：直接截断
.len_ok:
    add ebx, eax                  ; ebx = 结束地址
    jc  .clamp
    cmp ebx, PAGE_MAP_CAP
    jbe .no_clamp
.clamp:
    mov ebx, PAGE_MAP_CAP
.no_clamp:
    cmp ebx, [ram_top]
    jbe .top_ok
    mov [ram_top], ebx
.top_ok:

    add eax, 0xFFF                ; 起始帧向上取整
    shr eax, 12
    shr ebx, 12
    cmp ebx, MAX_FRAMES
    jbe .frames_ok
    mov ebx, MAX_FRAMES
.frames_ok:
    mov [pmm_tmp], ebx
.loop_frames:
    cmp eax, [pmm_tmp]
    jae .skip
    btr dword [PMM_BITMAP], eax
    inc dword [pmm_total]
    inc eax
    jmp .loop_frames
.skip:
    add esi, 24
    dec ebp
    jmp .next
.done:
    mov dword [pmm_last], 0x100
    ret

; 分配 1 帧：eax = 物理地址（失败 0）
pmm_alloc_frame:
    push ebx
    push ecx
    mov ecx, [pmm_last]
.scan1:
    cmp ecx, MAX_FRAMES
    jae .wrap
    bt  dword [PMM_BITMAP], ecx
    jnc .found
    inc ecx
    jmp .scan1
.wrap:
    xor ecx, ecx
.scan2:
    cmp ecx, [pmm_last]
    jae .fail
    bt  dword [PMM_BITMAP], ecx
    jnc .found
    inc ecx
    jmp .scan2
.found:
    bts dword [PMM_BITMAP], ecx
    inc dword [pmm_used]
    mov [pmm_last], ecx
    inc dword [pmm_last]
    mov eax, ecx
    shl eax, 12
    pop ecx
    pop ebx
    ret
.fail:
    xor eax, eax
    pop ecx
    pop ebx
    ret

; 连续分配 ecx 帧：eax = 起始物理地址（失败 0）
pmm_alloc_contig:
    push ebx
    push edx
    push esi
    push ebp
    mov ebp, ecx
    xor esi, esi
.scan:
    mov eax, MAX_FRAMES
    sub eax, ebp
    cmp esi, eax
    ja  .fail
    xor edx, edx
.chk:
    cmp edx, ebp
    jae .ok
    lea ecx, [esi + edx]
    bt  dword [PMM_BITMAP], ecx
    jc  .bump
    inc edx
    jmp .chk
.bump:
    inc esi
    jmp .scan
.ok:
    mov ecx, esi
    mov edx, ebp
.mark:
    bts dword [PMM_BITMAP], ecx
    inc dword [pmm_used]
    inc ecx
    dec edx
    jnz .mark
    mov eax, esi
    shl eax, 12
    jmp .out
.fail:
    xor eax, eax
.out:
    pop ebp
    pop esi
    pop edx
    pop ebx
    ret

; 释放一帧：eax = 物理地址
pmm_free_frame:
    test eax, eax
    jz  .out
    shr eax, 12
    cmp eax, MAX_FRAMES
    jae .out
    bt  dword [PMM_BITMAP], eax
    jnc .out                     ; 本来就没用，防重复释放
    btr dword [PMM_BITMAP], eax
    dec dword [pmm_used]
.out:
    ret

; ============================================================
;  分页：两级页表，4KB 页，身份映射
; ============================================================
paging_init:
    mov eax, [ram_top]
    cmp eax, PAGE_MAP_CAP
    jbe .cap_ok
    mov eax, PAGE_MAP_CAP
.cap_ok:
    cmp eax, 0x200000
    jae .min_ok
    mov eax, 0x200000
.min_ok:
    add eax, 0xFFF                ; 向上对齐到 4KB
    and eax, 0xFFFFF000
    mov [map_end], eax

    ; 页目录
    mov ecx, 1
    call pmm_alloc_contig
    test eax, eax
    jz  .fail
    mov [pd_addr], eax
    push eax
    mov edi, eax
    xor eax, eax
    mov ecx, 1024
    rep stosd
    pop eax

    xor esi, esi                  ; 当前地址
.map:
    cmp esi, [map_end]
    jae .on

    mov eax, esi
    shr eax, 22                   ; 页目录下标
    mov ebx, [pd_addr]
    lea ebx, [ebx + eax*4]
    cmp dword [ebx], 0
    jne .have_pt

    ; 新建页表
    push ebx
    mov ecx, 1
    call pmm_alloc_contig
    pop ebx
    test eax, eax
    jz  .fail
    or  eax, 3                    ; 存在 + 可写
    mov [ebx], eax
    push eax
    push ebx
    and eax, 0xFFFFF000
    mov edi, eax
    xor eax, eax
    mov ecx, 1024
    rep stosd
    pop ebx
    pop eax
.have_pt:
    mov eax, [ebx]
    and eax, 0xFFFFF000
    mov edx, esi
    shr edx, 12
    and edx, 1023
    lea edi, [eax + edx*4]
    mov eax, esi
    or  eax, 3
    mov [edi], eax
    add esi, 0x1000
    jmp .map

.on:
    mov eax, [pd_addr]
    mov cr3, eax
    mov eax, cr0
    or  eax, 0x80000000           ; CR0.PG = 1
    mov cr0, eax
    mov dword [paging_on], 1
    mov eax, 1
    ret
.fail:
    mov dword [paging_on], 0
    xor eax, eax
    ret

; ============================================================
;  内核堆
;  块头 16 字节：size(总长) / flags(0空闲 1占用) / next / prev
; ============================================================
heap_init:
    mov dword [heap_head], 0
    mov dword [heap_arenas], 0
    call heap_grow
    ret

; 新增一个堆区（32 帧 = 128KB）：eax = 1 成功
heap_grow:
    push ebx
    push ecx
    push edx
    mov ecx, ARENA_FRAMES
    call pmm_alloc_contig
    test eax, eax
    jz  .fail

    mov ebx, eax
    mov dword [ebx + 0], ARENA_FRAMES * 4096
    mov dword [ebx + 4], 0
    mov dword [ebx + 8], 0
    mov dword [ebx + 12], 0

    mov edx, [heap_head]
    test edx, edx
    jz  .first
.walk:
    mov ecx, [edx + 8]
    test ecx, ecx
    jz  .append
    mov edx, ecx
    jmp .walk
.append:
    mov [edx + 8], ebx
    mov [ebx + 12], edx
    jmp .ok
.first:
    mov [heap_head], ebx
.ok:
    inc dword [heap_arenas]
    mov eax, 1
    jmp .out
.fail:
    xor eax, eax
.out:
    pop edx
    pop ecx
    pop ebx
    ret

; kmalloc：ecx = 字节数，eax = 指针（失败 0）
kmalloc:
    push ebx
    push edx
    push esi
    push edi
    mov edx, ecx
    add edx, 7
    and edx, 0xFFFFFFF8           ; 8 字节对齐
    add edx, 16                   ; 加块头
    mov edi, 3                    ; 最多扩容 3 次
.retry:
    mov ebx, [heap_head]
.walk:
    test ebx, ebx
    jz  .grow
    cmp dword [ebx + 4], 0
    jne .next
    cmp [ebx + 0], edx
    jb  .next
    jmp .found
.next:
    mov ebx, [ebx + 8]
    jmp .walk
.grow:
    test edi, edi
    jz  .fail
    dec edi
    call heap_grow
    test eax, eax
    jz  .fail
    jmp .retry
.found:
    mov eax, [ebx + 0]
    sub eax, edx
    cmp eax, 32                   ; 剩余够不够再放一块
    jb  .use

    ; 分裂
    lea esi, [ebx + edx]
    mov [esi + 0], eax
    mov dword [esi + 4], 0
    mov ecx, [ebx + 8]
    mov [esi + 8], ecx
    mov [esi + 12], ebx
    mov [ebx + 8], esi
    test ecx, ecx
    jz  .no_fix
    mov [ecx + 12], esi
.no_fix:
    mov [ebx + 0], edx
.use:
    mov dword [ebx + 4], 1
    lea eax, [ebx + 16]
    jmp .out
.fail:
    xor eax, eax
.out:
    pop edi
    pop esi
    pop edx
    pop ebx
    ret

; kfree：eax = 指针
kfree:
    test eax, eax
    jz  .out
    sub eax, 16
    mov dword [eax + 4], 0

    ; 与后一块合并
    mov ebx, [eax + 8]
    test ebx, ebx
    jz  .prev
    cmp dword [ebx + 4], 0
    jne .prev
    mov ecx, [ebx + 0]
    add [eax + 0], ecx
    mov ecx, [ebx + 8]
    mov [eax + 8], ecx
    test ecx, ecx
    jz  .prev
    mov [ecx + 12], eax

.prev:
    ; 与前一块合并
    mov ebx, [eax + 12]
    test ebx, ebx
    jz  .out
    cmp dword [ebx + 4], 0
    jne .out
    mov ecx, [eax + 0]
    add [ebx + 0], ecx
    mov ecx, [eax + 8]
    mov [ebx + 8], ecx
    test ecx, ecx
    jz  .out
    mov [ecx + 12], ebx
.out:
    ret

; 统计：eax = 已用字节, edx = 空闲字节
heap_stats:
    xor eax, eax
    xor edx, edx
    mov ebx, [heap_head]
.l:
    test ebx, ebx
    jz  .d
    mov ecx, [ebx + 0]
    sub ecx, 16
    cmp dword [ebx + 4], 0
    je  .free
    add eax, ecx
    jmp .n
.free:
    add edx, ecx
.n:
    mov ebx, [ebx + 8]
    jmp .l
.d:
    ret

; ============================================================
;  启动横幅
; ============================================================
boot_banner:
    mov esi, s_b_pmm
    call puts
    mov eax, [pmm_total]
    call putdec
    mov esi, s_b_frames
    call puts
    call console_newline

    mov esi, s_b_pg
    call puts
    cmp dword [paging_on], 0
    je  .off
    mov esi, s_on
    call puts
    mov eax, [map_end]
    call puthex
    jmp .pg_done
.off:
    mov esi, s_off
    call puts
.pg_done:
    call console_newline

    mov esi, s_b_heap
    call puts
    mov eax, [heap_arenas]
    call putdec
    mov esi, s_b_arenas
    call puts
    call console_newline

    mov esi, s_b_tip
    call puts
    call console_newline
    call prompt
    ret

; ============================================================
;  命令解释器
; ============================================================
exec_cmd:
    cmp byte [esi], 0
    je  .ret

    mov esi, cmd_buf
    mov edi, c_help
    call streq
    test eax, eax
    jnz .help

    mov esi, cmd_buf
    mov edi, c_mem
    call streq
    test eax, eax
    jnz .mem

    mov esi, cmd_buf
    mov edi, c_alloc
    call streq
    test eax, eax
    jnz .alloc

    mov esi, cmd_buf
    mov edi, c_free
    call streq
    test eax, eax
    jnz .free

    mov esi, cmd_buf
    mov edi, c_pf
    call streq
    test eax, eax
    jnz .pf

    mov esi, cmd_buf
    mov edi, c_clear
    call streq
    test eax, eax
    jnz .clear

    mov esi, cmd_buf
    mov edi, c_uptime
    call streq
    test eax, eax
    jnz .uptime

    mov esi, s_unknown
    call puts
    call console_newline
    ret

.help:
    call do_help
    ret
.mem:
    call do_mem
    ret
.alloc:
    call do_alloc
    ret
.free:
    call do_free
    ret
.pf:
    call do_pf
    ret
.clear:
    call do_clear
    ret
.uptime:
    call do_uptime
.ret:
    ret

do_help:
    mov esi, s_h1
    call puts
    call console_newline
    mov esi, s_h2
    call puts
    call console_newline
    mov esi, s_h3
    call puts
    call console_newline
    mov esi, s_h4
    call puts
    call console_newline
    mov esi, s_h5
    call puts
    call console_newline
    mov esi, s_h6
    call puts
    call console_newline
    ret

do_mem:
    mov esi, s_m1
    call puts
    mov eax, [ram_top]
    call puthex
    call console_newline

    mov esi, s_m2
    call puts
    mov eax, [pmm_total]
    call putdec
    mov esi, s_m2b
    call puts
    mov eax, [pmm_used]
    call putdec
    mov esi, s_m2c
    call puts
    mov eax, [pmm_total]
    sub eax, [pmm_used]
    call putdec
    mov esi, s_m2d
    call puts
    call console_newline

    mov esi, s_m3
    call puts
    mov eax, [heap_arenas]
    call putdec
    call console_newline

    call heap_stats
    mov [heap_used_bytes], eax
    mov [heap_free_bytes], edx
    mov esi, s_m4
    call puts
    mov eax, [heap_used_bytes]
    call putdec
    call console_newline
    mov esi, s_m5
    call puts
    mov eax, [heap_free_bytes]
    call putdec
    call console_newline
    ret

do_alloc:
    mov ecx, 128
    call kmalloc
    test eax, eax
    jz  .oom
    mov ebx, eax
    mov eax, [alloc_idx]
    and eax, 7
    mov [alloc_slots + eax*4], ebx
    inc dword [alloc_idx]
    mov esi, s_got
    call puts
    mov eax, ebx
    call puthex
    call console_newline
    ret
.oom:
    mov esi, s_oom
    call puts
    call console_newline
    ret

do_free:
    mov eax, [alloc_idx]
    test eax, eax
    jz  .none
    dec eax
    mov [alloc_idx], eax
    and eax, 7
    mov ebx, [alloc_slots + eax*4]
    mov dword [alloc_slots + eax*4], 0
    mov eax, ebx
    call kfree
    mov esi, s_freed
    call puts
    call console_newline
    ret
.none:
    mov esi, s_nofree
    call puts
    call console_newline
    ret

do_pf:
    mov esi, s_pf_warn
    call puts
    call console_newline
    mov eax, [0x80000000]         ; 故意读未映射地址
    ret

do_clear:
    call console_clear
    ret

do_uptime:
    mov esi, s_up
    call puts
    mov eax, [ticks]
    xor edx, edx
    mov ecx, 100
    div ecx
    call putdec
    mov esi, s_sec
    call puts
    call console_newline
    ret

; 字符串比较：esi 输入, edi 字面量 -> eax = 1/0
streq:
.l:
    mov al, [esi]
    mov ah, [edi]
    cmp al, ah
    jne .no
    test al, al
    jz  .yes
    inc esi
    inc edi
    jmp .l
.yes:
    mov eax, 1
    ret
.no:
    xor eax, eax
    ret

; ============================================================
;  终端输出
; ============================================================
puts:
.l:
    mov al, [esi]
    test al, al
    jz  .d
    inc esi
    call console_putc
    jmp .l
.d:
    ret

; eax 的十进制
putdec:
    pushad
    mov ebx, 10
    mov edi, decbuf + 15
    mov byte [edi], 0
.l:
    xor edx, edx
    div ebx
    add dl, '0'
    dec edi
    mov [edi], dl
    test eax, eax
    jnz .l
.p:
    mov al, [edi]
    test al, al
    jz  .d
    inc edi
    call console_putc
    jmp .p
.d:
    popad
    ret

; eax 的 "0x" + 8 位十六进制
puthex:
    pushad
    mov ebx, eax                  ; 先存好数值，别让打前缀把它弄坏
    mov al, '0'
    call console_putc
    mov al, 'x'
    call console_putc
    mov eax, ebx
    mov ecx, 8
.l:
    rol eax, 4
    push eax
    and eax, 0x0F
    add al, '0'
    cmp al, '9'
    jbe .ok
    add al, 7
.ok:
    call console_putc
    pop eax
    dec ecx
    jnz .l
    popad
    ret

putchar:
    call console_putc
    ret

console_putc:
    cmp al, 13
    je  console_newline
    cmp al, 10
    je  console_newline
    push eax
    push ebx
    push edi
    mov ebx, [cur_row]
    imul ebx, ebx, 80
    add ebx, [cur_col]
    lea edi, [0xB8000 + ebx*2]
    mov [edi], al
    mov byte [edi+1], 0x70
    pop edi
    pop ebx
    inc dword [cur_col]
    cmp dword [cur_col], TXT_COL1 + 1
    jbe .done
    call console_newline
.done:
    pop eax
    ret

console_newline:
    push eax
    mov dword [cur_col], TXT_COL0
    inc dword [cur_row]
    cmp dword [cur_row], TXT_ROW1
    jbe .done
    call console_scroll
    mov dword [cur_row], TXT_ROW1
.done:
    pop eax
    ret

console_scroll:
    push eax
    push ebx
    push ecx
    push esi
    push edi
    mov ebx, TXT_ROW0
.row:
    mov eax, ebx
    imul eax, eax, 80
    add eax, TXT_COL0
    lea edi, [0xB8000 + eax*2]
    lea esi, [edi + 160]          ; 下一行同列
    mov ecx, TXT_COL1 - TXT_COL0 + 1
.cp:
    mov ax, [esi]
    mov [edi], ax
    add esi, 2
    add edi, 2
    dec ecx
    jnz .cp
    inc ebx
    cmp ebx, TXT_ROW1
    jb  .row

    ; 最后一行清空
    mov eax, TXT_ROW1
    imul eax, eax, 80
    add eax, TXT_COL0
    lea edi, [0xB8000 + eax*2]
    mov ecx, TXT_COL1 - TXT_COL0 + 1
    mov ah, 0x70
    call fill_cells
    pop edi
    pop esi
    pop ecx
    pop ebx
    pop eax
    ret

console_backspace:
    cmp dword [cur_col], TXT_COL0
    ja  .same_row
    cmp dword [cur_row], TXT_ROW0
    jbe .done
    dec dword [cur_row]
    mov dword [cur_col], TXT_COL1 + 1
.same_row:
    dec dword [cur_col]
.erase:
    mov eax, [cur_row]
    imul eax, eax, 80
    add eax, [cur_col]
    lea edi, [0xB8000 + eax*2]
    mov byte [edi], ' '
    mov byte [edi+1], 0x70
.done:
    ret

console_clear:
    push eax
    push ebx
    push ecx
    push edi
    mov ebx, TXT_ROW0
.row:
    mov eax, ebx
    imul eax, eax, 80
    add eax, TXT_COL0
    lea edi, [0xB8000 + eax*2]
    mov ecx, TXT_COL1 - TXT_COL0 + 1
    mov ah, 0x70
    call fill_cells
    inc ebx
    cmp ebx, TXT_ROW1
    jbe .row
    mov dword [cur_row], TXT_ROW0
    mov dword [cur_col], TXT_COL0
    pop edi
    pop ecx
    pop ebx
    pop eax
    ret

prompt:
    mov al, '>'
    call console_putc
    mov al, ' '
    call console_putc
    ret

update_cursor:
    push eax
    push ebx
    push edx
    mov eax, [cur_row]
    imul eax, eax, 80
    add eax, [cur_col]
    mov ebx, eax
    mov dx, 0x3D4
    mov al, 0x0F
    out dx, al
    inc dx
    mov al, bl
    out dx, al
    dec dx
    mov al, 0x0E
    out dx, al
    inc dx
    mov al, bh
    out dx, al
    pop edx
    pop ebx
    pop eax
    ret

; ============================================================
;  中断处理
; ============================================================
timer_handler:
    pushad
    inc dword [ticks]
    mov eax, [ticks]
    xor edx, edx
    mov ecx, 100
    div ecx
    test edx, edx                 ; 每满 1 秒刷新一次时钟
    jnz .done
    call draw_clock
    call update_cursor
.done:
    mov al, 0x20
    out 0x20, al
    popad
    iret

keyboard_handler:
    pushad
    in al, 0x60

    cmp al, 0x2A
    je  .shift_on
    cmp al, 0x36
    je  .shift_on
    cmp al, 0xAA
    je  .shift_off
    cmp al, 0xB6
    je  .shift_off
    test al, 0x80
    jnz .eoi

    cmp al, 0x3B
    jne .k1
    jmp crash_div0
.k1:
    cmp al, 0x3C
    jne .k2
    jmp crash_ud2
.k2:
    cmp al, 0x3D
    jne .k3
    jmp crash_gp
.k3:

    movzx ecx, al
    mov esi, keymap
    cmp byte [shift_state], 0
    je  .table
    mov esi, keymap_shift
.table:
    mov al, [esi + ecx]
    test al, al
    jz  .eoi
    cmp al, 13
    je  .enter
    cmp al, 8
    je  .bs
    cmp al, 9
    je  .tab

    mov ecx, [cmd_len]
    cmp ecx, 62
    jae .eoi
    mov [cmd_buf + ecx], al
    inc dword [cmd_len]
    call putchar
    call update_cursor
    jmp .eoi

.enter:
    mov ecx, [cmd_len]
    mov byte [cmd_buf + ecx], 0
    mov dword [cmd_len], 0
    call console_newline
    mov esi, cmd_buf
    call exec_cmd
    call prompt
    call update_cursor
    jmp .eoi

.bs:
    mov ecx, [cmd_len]
    test ecx, ecx
    jz  .eoi
    dec dword [cmd_len]
    call console_backspace
    call update_cursor
    jmp .eoi

.tab:
    mov ecx, [cmd_len]
    cmp ecx, 60
    jae .eoi
    mov byte [cmd_buf + ecx], ' '
    mov byte [cmd_buf + ecx + 1], ' '
    add dword [cmd_len], 2
    mov al, ' '
    call putchar
    mov al, ' '
    call putchar
    call update_cursor
    jmp .eoi

.shift_on:
    mov byte [shift_state], 1
    jmp .eoi
.shift_off:
    mov byte [shift_state], 0
    jmp .eoi
.eoi:
    mov al, 0x20
    out 0x20, al
    popad
    iret

crash_div0:
    xor edx, edx
    xor eax, eax
    xor ecx, ecx
    div ecx

crash_ud2:
    ud2

crash_gp:
    mov ax, 0x30
    mov ds, ax

isr_test:
    jmp isr_test

; ============================================================
;  数据
; ============================================================
align 4
ticks           dd 0
cur_row         dd TXT_ROW0
cur_col         dd TXT_COL0
shift_state     db 0
cmd_len         dd 0
cmd_buf         times 68 db 0
pmm_total       dd 0
pmm_used        dd 0
pmm_last        dd 0x100
pmm_tmp         dd 0
ram_top         dd 0
pd_addr         dd 0
map_end         dd 0
paging_on       dd 0
heap_head       dd 0
heap_arenas     dd 0
heap_used_bytes dd 0
heap_free_bytes dd 0
alloc_idx       dd 0
alloc_slots     times 8 dd 0
decbuf          times 16 db 0
idt_ptr         dw 256*8 - 1
                dd IDT_BASE

exc_vecs:
    dd isr0, isr1, isr2, isr3, isr4, isr5, isr6, isr7
    dd isr8, isr9, isr10, isr11, isr12, isr13, isr14, isr15
    dd isr16, isr17, isr18, isr19, isr20, isr21, isr22, isr23
    dd isr24, isr25, isr26, isr27, isr28, isr29, isr30, isr31

exc_names:
    dd e0, e1, e2, e3, e4, e5, e6, e7
    dd e8, e9, e10, e11, e12, e13, e14, e15
    dd e16, e17, e18, e19, e20, e21, e22, e23
    dd e24, e25, e26, e27, e28, e29, e30, e31

e0  db 'DIVIDE ERROR', 0
e1  db 'DEBUG', 0
e2  db 'NMI', 0
e3  db 'BREAKPOINT', 0
e4  db 'OVERFLOW', 0
e5  db 'BOUND RANGE', 0
e6  db 'INVALID OPCODE', 0
e7  db 'DEVICE NOT AVAILABLE', 0
e8  db 'DOUBLE FAULT', 0
e9  db 'COPROCESSOR OVERRUN', 0
e10 db 'INVALID TSS', 0
e11 db 'SEGMENT NOT PRESENT', 0
e12 db 'STACK FAULT', 0
e13 db 'GENERAL PROTECTION FAULT', 0
e14 db 'PAGE FAULT', 0
e15 db 'RESERVED', 0
e16 db 'X87 FP ERROR', 0
e17 db 'ALIGNMENT CHECK', 0
e18 db 'MACHINE CHECK', 0
e19 db 'SIMD FP ERROR', 0
e20 db 'VIRTUALIZATION', 0
e21 db 'CONTROL PROTECTION', 0
e22 db 'RESERVED', 0
e23 db 'RESERVED', 0
e24 db 'RESERVED', 0
e25 db 'RESERVED', 0
e26 db 'RESERVED', 0
e27 db 'RESERVED', 0
e28 db 'HYPERVISOR INJECTION', 0
e29 db 'VMM COMMUNICATION', 0
e30 db 'SECURITY', 0
e31 db 'RESERVED', 0

s_title    db 'MyOS 0.4   memory manager + paging     [X]', 0
s_hint1    db 'help  mem  alloc  free  pf  clear  uptime', 0
s_hint2    db 'F1 div0    F2 bad opcode    F3 #GP', 0
s_taskbar  db 'MyOS 0.4  |  32-bit  |  paging on  |  type help', 0
s_clock    db 'UP ', 0
s_colon    db ':', 0

s_panic_title db 'MyOS KERNEL PANIC', 0
s_l_vec    db 'VECTOR  0x', 0
s_l_err    db 'ERROR   0x', 0
s_l_eip    db 'EIP     0x', 0
s_l_cr2    db 'CR2     0x', 0
s_l_efl    db 'EFLAGS  0x', 0
s_pf_note  db 'PAGE FAULT: CR2 is the unmapped address.', 0
s_panic_hint1 db 'The kernel stopped to protect memory.', 0
s_panic_hint2 db 'Reboot the machine to continue.', 0

s_b_pmm    db 'PMM: usable frames = ', 0
s_b_frames db '  (x4KB)', 0
s_b_pg     db 'PAGING: ', 0
s_on       db 'ON, identity-mapped up to ', 0
s_off      db 'OFF (allocation still works)', 0
s_b_heap   db 'HEAP: arenas = ', 0
s_b_arenas db '  (x128KB)', 0
s_b_tip    db 'Type help for commands.', 0

c_help   db 'help', 0
c_mem    db 'mem', 0
c_alloc  db 'alloc', 0
c_free   db 'free', 0
c_pf     db 'pf', 0
c_clear  db 'clear', 0
c_uptime db 'uptime', 0

s_h1 db 'commands:', 0
s_h2 db '  mem    physical + heap stats', 0
s_h3 db '  alloc  kmalloc(128) -> pointer', 0
s_h4 db '  free   free the last allocation', 0
s_h5 db '  pf     read unmapped 0x80000000', 0
s_h6 db '  clear / uptime / help', 0

s_m1  db 'RAM usable top : ', 0
s_m2  db 'frames         : ', 0
s_m2b db ' total, ', 0
s_m2c db ' used, ', 0
s_m2d db ' free', 0
s_m3  db 'heap arenas    : ', 0
s_m4  db 'heap used bytes: ', 0
s_m5  db 'heap free bytes: ', 0

s_got    db 'alloc ok, ptr = ', 0
s_oom    db 'alloc failed: out of memory', 0
s_freed  db 'freed.', 0
s_nofree db 'nothing to free.', 0
s_pf_warn db 'touching 0x80000000 ...', 0
s_unknown db 'unknown command. try: help', 0
s_up      db 'uptime ', 0
s_sec     db ' s', 0

; ---------------- 键盘表 ----------------
keymap:
    db 0, 0, '1','2','3','4','5','6','7','8','9','0','-','=', 8, 9
    db 'q','w','e','r','t','y','u','i','o','p','[',']', 13, 0
    db 'a','s','d','f','g','h','j','k','l',';', 39,'`', 0
    db '\','z','x','c','v','b','n','m',',','.','/', 0
    db '*', 0, ' ', 0
    times 128 - ($ - keymap) db 0

keymap_shift:
    db 0, 0, '!','@','#','$','%','^','&','*','(',')','_','+', 8, 9
    db 'Q','W','E','R','T','Y','U','I','O','P','{','}', 13, 0
    db 'A','S','D','F','G','H','J','K','L',':','"','~', 0
    db '|','Z','X','C','V','B','N','M','<','>','?', 0
    db '*', 0, ' ', 0
    times 128 - ($ - keymap_shift) db 0
