# 一键运行 MyOS：优先用 QEMU，没有就用 VirtualBox（你电脑上已装）
$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot

$img = "$PWD\MyOS.img"
if (-not (Test-Path $img)) { throw "没有 MyOS.img，请先运行 .\build.ps1" }

# ---------- 方案 1：QEMU（有就用，最省事）----------
$qemu = @(
    "C:\Program Files\qemu\qemu-system-i386.exe",
    "$env:LOCALAPPDATA\Programs\qemu\qemu-system-i386.exe"
) | Where-Object { Test-Path $_ } | Select-Object -First 1

if ($qemu) {
    Write-Host "用 QEMU 启动 MyOS ... 关掉窗口即退出"
    & $qemu -fda $img -boot a -m 32
    return
}

# ---------- 方案 2：VirtualBox ----------
$vb = @(
    "C:\Program Files\Oracle\VirtualBox\VBoxManage.exe",
    "C:\Program Files (x86)\Oracle\VirtualBox\VBoxManage.exe"
) | Where-Object { Test-Path $_ } | Select-Object -First 1

if (-not $vb) {
    throw "没找到 QEMU 也没找到 VirtualBox。装一个：winget install SoftwareFreedomConservancy.QEMU"
}

$vmName = "MyOS"
$exists = & $vb list vms | Select-String -SimpleMatch "`"$vmName`""

if (-not $exists) {
    Write-Host "第一次运行，创建虚拟机 $vmName ..."
    & $vb createvm --name $vmName --ostype Other --register | Out-Null
    & $vb modifyvm $vmName --memory 32 --boot1 floppy --boot2 none --boot3 none --boot4 none `
        --nic1 none --audio-enabled off --graphicscontroller vboxvga --vram 16 | Out-Null
    & $vb storagectl $vmName --name Floppy --add floppy | Out-Null
}

# 确保软盘挂的是最新的镜像
# 注意：VirtualBox 会缓存软盘内容，同名文件改了代码也可能读到旧的，
# 所以每次运行都复制成一个新文件名（带时间戳）再挂载，保证跑的是最新代码。
$state = (& $vb showvminfo $vmName --machinereadable | Select-String '^VMState=') -replace 'VMState=',''
if ($state -ne '"poweroff"') {
    Write-Host "虚拟机正在运行，先关机 ..."
    & $vb controlvm $vmName poweroff | Out-Null
    Start-Sleep -Seconds 3
}

$fresh = "$PWD\boot-" + (Get-Date -Format "yyyyMMdd-HHmmss") + ".img"
Copy-Item $img $fresh -Force
& $vb storageattach $vmName --storagectl Floppy --device 0 --type fdd --medium $fresh --mtype readonly 2>&1 | Out-Null

# 清理旧镜像：绝对不要删虚拟机当前正挂着的那一张，
# 否则下次开机会报 DvdOrFloppyImageInaccessible（黑屏 + 无盘可启动）。
# 注意：VBoxManage 输出的路径里反斜杠是双写的（C:\\Users\\...），
# 必须先还原成单反斜杠，否则比较永远不相等，连正在用的镜像都会被删掉。
$attachedRaw = (& $vb showvminfo $vmName --machinereadable |
    Select-String '^"Floppy-0-0"="(.+)"$').Matches.Groups[1].Value
$attached = $attachedRaw -replace '\\\\', '\'
Get-ChildItem "$PWD\boot-*.img","$PWD\MyOS-*.img" -ErrorAction SilentlyContinue |
    Where-Object { $_.FullName -ne $attached -and $_.Name -ne 'MyOS.img' } |
    Where-Object { $_.LastWriteTime -lt (Get-Date).AddMinutes(-10) } |
    Remove-Item -Force -ErrorAction SilentlyContinue

Write-Host "用 VirtualBox 启动 MyOS ... 关掉虚拟机窗口即退出"
& $vb startvm $vmName
