; ============================================================
;  MyOS 引导扇区 (Boot Sector)
;  必须正好 512 字节，最后两字节是 0xAA55
;  BIOS 把它加载到 0x7C00 后从这里执行，它负责：
;    1. 打印提示
;    2. 用 E820 向 BIOS 要一份内存地图，存到 0x5000
;    3. 按 LBA 逐扇区把内核读进 0x10000（最多 64 个扇区 = 32KB）
;    4. 建 GDT，切进 32 位保护模式，跳到内核
; ============================================================
BITS 16
ORG 0x7C00

KERNEL_SEG     equ 0x1000     ; 内核装载段地址 -> 物理 0x10000
KERNEL_SECTORS equ 64         ; 最多 64 个扇区 = 32KB

E820_BUF       equ 0x5000     ; 内存地图存放地址（24 字节/项）
E820_CNT       equ 0x4FF0     ; 条目数量存在这里（dword）

start:
    cli
    xor ax, ax
    mov ds, ax
    mov es, ax
    mov ss, ax
    mov sp, 0x7C00
    cld
    sti

    mov [drive], dl
    mov si, msg_loading
    call print

    ; ---- 打开 A20 ----
    in  al, 0x92
    or  al, 0x02
    out 0x92, al

    call get_memory_map       ; 要内存地图

    call load_kernel          ; 读内核（失败会跳 die）

    mov si, msg_ok
    call print

    ; ---- 进入 32 位保护模式 ----
    cli
    lgdt [gdtr]
    mov eax, cr0
    or  eax, 1
    mov cr0, eax
    jmp 0x08:pm_start

; ------------------------------------------------------------
;  INT 15h / EAX=E820：取物理内存地图
;  每一项 24 字节：基址8 长度8 类型4 属性4
;  类型 1 = 可用内存
; ------------------------------------------------------------
get_memory_map:
    mov di, E820_BUF
    xor ebx, ebx              ; 必须为 0 表示"从头开始"
    xor bp, bp                ; 已取到的条目数
.loop:
    mov eax, 0xE820
    mov edx, 0x534D4150       ; 'SMAP'
    mov ecx, 24
    mov dword [di + 20], 1    ; 打开 ACPI 3.0 属性
    int 0x15
    jc  .done                 ; 进位 = 结束或出错
    cmp eax, 0x534D4150
    jne .done
    cmp ecx, 20
    jb  .skip
    inc bp
    add di, 24
.skip:
    test ebx, ebx             ; 0 = 没有下一项了
    jz  .done
    cmp bp, 32
    jb  .loop
.done:
    movzx eax, bp
    mov [E820_CNT], eax
    ret

; ------------------------------------------------------------
;  逐扇区读内核：LBA -> CHS -> int 13h
;  软盘几何 18 扇区/道、2 面
; ------------------------------------------------------------
load_kernel:
    mov ax, KERNEL_SEG
    mov es, ax
    xor bx, bx                ; es:bx 指向 0x10000
    mov word [lba], 1         ; 从 LBA 1 开始（0 是本扇区）
    mov word [left], KERNEL_SECTORS
.read:
    cmp word [left], 0
    je  .done

    mov ax, [lba]
    xor dx, dx
    mov cx, 18
    div cx                    ; ax = lba/18, dx = lba%18
    inc dl
    mov [sector], dl          ; 暂存扇区号(从 1 起)
    xor dx, dx
    mov cx, 2
    div cx                    ; ax = 柱面, dx = 磁头
    mov dh, dl                ; 磁头 -> dh
    mov ch, al                ; 柱面 -> ch（本系统不超过 255 柱面）
    mov cl, [sector]          ; 扇区 -> cl
    mov dl, [drive]
    mov ax, 0x0201            ; AH=02 读, AL=1 个扇区
    int 0x13
    jc  die

    inc word [lba]
    dec word [left]
    add bx, 512
    jmp .read
.done:
    ret


; ------------------------------------------------------------
die:
    mov si, msg_err
    call print
.halt:
    cli
    hlt
    jmp .halt

print:
    mov ah, 0x0E
.next:
    lodsb
    test al, al
    jz   .done
    int  0x10
    jmp  .next
.done:
    ret

; ======================== 32 位部分 =========================
BITS 32
pm_start:
    mov ax, 0x10
    mov ds, ax
    mov es, ax
    mov fs, ax
    mov gs, ax
    mov ss, ax
    mov esp, 0x7C00
    jmp 0x10000

; ======================== 数据区 ============================
BITS 16
align 8
gdt:
    dq 0x0000000000000000
    dq 0x00CF9A000000FFFF
    dq 0x00CF92000000FFFF
gdt_end:
gdtr:
    dw gdt_end - gdt - 1
    dd gdt

drive      db 0
lba        dw 0
sector     db 0
left       dw 0
msg_loading db 'GicOS: reading memory map + kernel...', 13, 10, 0
msg_ok      db 'OK. Entering 32-bit protected mode.', 13, 10, 0
msg_err     db 'Disk read error!', 0

times 510 - ($ - $$) db 0
dw 0xAA55
