# 一键构建 MyOS.img（1.44MB 软盘镜像）
$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot

# 找 NASM
$nasm = @(
    "$env:LOCALAPPDATA\bin\NASM\nasm.exe",
    "$env:ProgramFiles\NASM\nasm.exe"
) | Where-Object { Test-Path $_ } | Select-Object -First 1
if (-not $nasm) { throw "找不到 nasm.exe，请先安装 NASM（winget install NASM.NASM）" }

Write-Host "NASM: $nasm"

# 1. 汇编引导扇区 -> 必须是 512 字节
& $nasm -f bin boot.asm -o boot.bin
$bootLen = (Get-Item boot.bin).Length
if ($bootLen -ne 512) { throw "boot.bin 是 $bootLen 字节，必须正好 512" }

# 2. 汇编内核 -> 不超过 64 个扇区（32768 字节）
& $nasm -f bin kernel.asm -o kernel.bin
$kernLen = (Get-Item kernel.bin).Length
if ($kernLen -gt 32768) { throw "kernel.bin 太大：$kernLen 字节（上限 32768）" }

# 3. 拼成软盘镜像：引导扇区放开头，内核紧跟其后
$img = New-Object byte[] 1474560        # 1.44MB
[Array]::Copy([IO.File]::ReadAllBytes("$PWD\boot.bin"),   0, $img, 0,   512)
[Array]::Copy([IO.File]::ReadAllBytes("$PWD\kernel.bin"), 0, $img, 512, $kernLen)
[IO.File]::WriteAllBytes("$PWD\MyOS.img", $img)

Write-Host "构建成功: MyOS.img  (boot $bootLen B, kernel $kernLen B)"
