# Builds an Ubuntu 24.04 AI server (ComfyUI + PyTorch XPU) in a Hyper-V VM that uses the Intel Arc GPU of this PC.
# Run in PowerShell as Administrator:
#
#   irm https://raw.githubusercontent.com/Phydran6/Ai-Server-with-Intel-Arc-GPU/main/install.ps1 | iex
#
# Run it again after a Windows GPU driver update: it then refreshes the driver files inside the VM.
# Guide and options: HyperV-Setup-Anleitung.md
#
# Keep this file pure ASCII: Windows PowerShell 5.1 misreads anything else when the file is run from disk.
param(
    [string] $VMName = 'ai-server',
    [string] $Path,                          # folder for the VM files (default: \AI-Server on the drive with the most free space)
    [int]    $MemoryGB,                      # default: half of the PC's RAM
    [int]    $CpuCount,                      # default: half of the logical processors
    [int]    $DiskGB = 150,                  # upper limit, the disk file grows as needed
    [string] $GpuName,                       # part of the GPU name, only needed if the wrong GPU is picked
    [string] $SwitchName,                    # Hyper-V switch (default: the "Default Switch", reachable from this PC only)
    [switch] $Yes                            # start without asking
)

# ---------------------------------------------------------------------------------------------------------------------
# Ubuntu part. Runs inside the VM on every boot as ai-server-setup.service: installs what is missing, checks the GPU
# and reports its progress in /run/ai-server/status.
# ---------------------------------------------------------------------------------------------------------------------
function Get-GuestSetupScript {
    @'
#!/bin/bash
set -Eeuo pipefail
export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_SUSPEND=1    # otherwise a libc update could restart this very service halfway through

APP_USER=ai
COMFYUI=/home/$APP_USER/ComfyUI
TORCH="torch==2.16.0+xpu torchvision==0.29.2+xpu torchaudio==2.11.1+xpu"
DXG_VERSION=6.18.68.2           # tag linux-msft-wsl-6.18.68.2 of microsoft/WSL2-Linux-Kernel
DXG_COMMIT=973583ffa754d182305783311dfd0635c68f53a5
DONE=/var/lib/ai-server
mkdir -p "$DONE" /run/ai-server

status() { echo "$*" | tee /run/ai-server/status; }
fail() { trap - ERR; status "FAILED: $*"; exit 1; }
unexpected() { fail "line $1: ${2%%$'\n'*} (details: journalctl -u ai-server-setup)"; }
trap 'unexpected "$LINENO" "$BASH_COMMAND"' ERR
apt_get() { apt-get -y -o DPkg::Lock::Timeout=600 -o Acquire::Retries=5 "$@"; }

# dxgkrnl is Microsoft's guest driver for a shared GPU. Ubuntu does not ship it, so DKMS builds it for every kernel.
install_dxgkrnl() {
    local kernel=$1 src=/usr/src/dxgkrnl-$DXG_VERSION file
    local url=https://raw.githubusercontent.com/microsoft/WSL2-Linux-Kernel/$DXG_COMMIT
    mkdir -p "$src/include/uapi/misc"
    for file in dxgadapter.c dxgkrnl.h dxgmodule.c dxgprocess.c dxgsyncfile.c dxgsyncfile.h dxgvmbus.c dxgvmbus.h \
                hmgr.c hmgr.h ioctl.c misc.c misc.h; do
        curl -fsSL --retry 5 -o "$src/$file" "$url/drivers/hv/dxgkrnl/$file"
    done
    curl -fsSL --retry 5 -o "$src/include/uapi/misc/d3dkmthk.h" "$url/include/uapi/misc/d3dkmthk.h"

    cat > "$src/Makefile" <<'EOF'
obj-m := dxgkrnl.o
dxgkrnl-y := dxgmodule.o hmgr.o misc.o dxgadapter.o ioctl.o dxgvmbus.o dxgprocess.o dxgsyncfile.o
ccflags-y := -I$(src)/include -include $(src)/compat.h
EOF
    # What the driver expects from Microsoft's own kernel: two device IDs, and two functions that changed after 6.8.
    cat > "$src/compat.h" <<'EOF'
#include <linux/version.h>
#include <linux/sched.h>
#include <linux/dma-fence.h>
#include <linux/hyperv.h>

#ifndef HV_GPUP_DXGK_GLOBAL_GUID
#define HV_GPUP_DXGK_GLOBAL_GUID .guid = GUID_INIT(0xdde9cbc0, 0x5060, 0x4436, \
	0x94, 0x48, 0xea, 0x12, 0x54, 0xa5, 0xd1, 0x77)
#define HV_GPUP_DXGK_VGPU_GUID .guid = GUID_INIT(0x6e382d18, 0x3336, 0x4f4b, \
	0xac, 0xc4, 0x2b, 0x77, 0x03, 0xd4, 0xdf, 0x4a)
#endif

#if LINUX_VERSION_CODE < KERNEL_VERSION(6, 13, 0)
#undef get_task_comm
#define get_task_comm(buf, tsk) __get_task_comm(buf, sizeof(buf), tsk)
#endif

#if LINUX_VERSION_CODE < KERNEL_VERSION(6, 17, 0)
#define __dma_fence_is_later(fence, f1, f2) __dma_fence_is_later(f1, f2, (fence)->ops)
#endif
EOF
    cat > "$src/dkms.conf" <<EOF
PACKAGE_NAME="dxgkrnl"
PACKAGE_VERSION="$DXG_VERSION"
BUILT_MODULE_NAME[0]="dxgkrnl"
DEST_MODULE_LOCATION[0]="/updates/dkms"
AUTOINSTALL="yes"
EOF
    dkms install "dxgkrnl/$DXG_VERSION" -k "$kernel"
}

# The stock cloud image kernel lacks pci-hyperv, without which the GPU never shows up. The Azure kernel has it built in.
install_kernel() {
    [[ $(uname -r) == *-azure ]] && modinfo dxgkrnl >/dev/null 2>&1 && return
    [ ! -e "$DONE/kernel" ] || fail "The VM did not start the Azure kernel with the GPU module (running: $(uname -r))"

    status "1/4 Installing the Hyper-V kernel and the GPU module"
    # Right after the first boot the network or the package lists can still be busy.
    for _ in 1 2 3 4 5 6; do
        if apt_get update -o APT::Update::Error-Mode=any; then break; fi
        sleep 20
    done
    apt_get install linux-azure-lts-24.04 dkms gcc make
    install_dxgkrnl "$(linux-version list | grep -- '-azure$' | linux-version sort | tail -n 1)"
    touch "$DONE/kernel"
    status "1/4 Restarting the VM with the new kernel"
    systemctl reboot
    exit 0
}

install_gpu_runtime() {
    status "2/4 Checking the GPU"
    modprobe dxgkrnl
    # /dev/dxg also exists without a GPU, so look for the virtual GPU itself: Microsoft (1414), device 008e.
    [ -n "$(lspci -n -d 1414:008e)" ] ||
        fail "Windows gave this VM no GPU. Check on the PC: Get-VMGpuPartitionAdapter -VMName $(hostname)"

    # The disk with the Windows driver files must sit exactly where WSL has them: Intel's runtime hard-codes the path.
    mkdir -p /usr/lib/wsl
    grep -q LABEL=WSLGPU /etc/fstab || echo 'LABEL=WSLGPU /usr/lib/wsl vfat ro,nofail,umask=022 0 0' >> /etc/fstab
    mountpoint -q /usr/lib/wsl || mount /usr/lib/wsl
    echo /usr/lib/wsl/lib > /etc/ld.so.conf.d/ld.wsl.conf
    ldconfig

    if [ ! -e "$DONE/gpu-runtime" ]; then
        status "2/4 Installing Intel's GPU runtime"
        add-apt-repository -y ppa:kobuk-team/intel-graphics
        apt_get install libze-intel-gpu1 intel-opencl-icd clinfo
        touch "$DONE/gpu-runtime"
    fi
    [[ $(clinfo -l) == *'Device #0'* ]] ||
        fail "Intel's runtime cannot use the GPU. Run the installer on the PC again to refresh the driver files."
}

install_comfyui() {
    [ ! -e "$DONE/comfyui" ] || return 0
    status "3/4 Installing PyTorch and ComfyUI (large download)"
    apt_get install python3-venv git
    runuser -u "$APP_USER" -- env HOME="/home/$APP_USER" TORCH="$TORCH" bash -euo pipefail <<'EOF' ||
export PIP_DISABLE_PIP_VERSION_CHECK=1 PIP_NO_CACHE_DIR=1 PIP_PROGRESS_BAR=off PIP_RETRIES=10
cd ~
if [ ! -d ComfyUI ]; then
    rm -rf ComfyUI.part
    git clone https://github.com/Comfy-Org/ComfyUI.git ComfyUI.part
    mv ComfyUI.part ComfyUI
fi
cd ComfyUI
python3 -m venv venv
venv/bin/pip install $TORCH --index-url https://download.pytorch.org/whl/xpu
venv/bin/pip install -r requirements.txt -r manager_requirements.txt
EOF
        fail "PyTorch or ComfyUI could not be installed (details: journalctl -u ai-server-setup)"
    cat > /etc/systemd/system/comfyui.service <<EOF
[Unit]
Description=ComfyUI
After=network-online.target
Wants=network-online.target

[Service]
User=$APP_USER
WorkingDirectory=$COMFYUI
ExecStart=$COMFYUI/venv/bin/python main.py --listen 0.0.0.0 --lowvram --enable-manager
Restart=on-failure
RestartSec=10
EOF
    systemctl daemon-reload
    touch "$DONE/comfyui"
}

start_comfyui() {
    local gpu
    status "4/4 Testing PyTorch on the GPU"
    gpu=$(runuser -u "$APP_USER" -- "$COMFYUI/venv/bin/python" - <<'EOF'
import torch
assert torch.xpu.is_available(), "PyTorch does not see the GPU"
a = torch.randn(512, 512)
g = a.to("xpu")
assert torch.allclose((g @ g).cpu(), a @ a, atol=0.01), "The GPU returns wrong results"
print(torch.xpu.get_device_name(0))
EOF
    ) || fail "PyTorch cannot use the GPU (details: journalctl -u ai-server-setup)"
    systemctl start comfyui     # not enabled on its own: at boot it has to wait for the checks above
    for _ in $(seq 120); do
        curl -fsS -o /dev/null http://127.0.0.1:8188/ 2>/dev/null && break
        sleep 2
    done
    curl -fsS -o /dev/null http://127.0.0.1:8188/ || fail "ComfyUI does not start (details: journalctl -u comfyui)"
    status "READY: $gpu"
}

# Finish a package installation that was cut off, for example because the PC was switched off. Another one may be running.
for _ in $(seq 30); do
    dpkg --configure -a && break
    sleep 10
done
install_kernel
install_gpu_runtime
install_comfyui
start_comfyui
'@
}

# ---------------------------------------------------------------------------------------------------------------------
# Windows part
# ---------------------------------------------------------------------------------------------------------------------
function Write-Step([string] $Text) { Write-Host "==> $Text" -ForegroundColor Cyan }

function Assert-Windows {
    $user = New-Object Security.Principal.WindowsPrincipal ([Security.Principal.WindowsIdentity]::GetCurrent())
    if (-not $user.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'Please run this in PowerShell as Administrator (Win+X, then "Terminal (Administrator)").'
    }
    $os = Get-CimInstance Win32_OperatingSystem
    if ([int] $os.BuildNumber -lt 22000) {
        throw "Windows 11 is required, this is $($os.Caption). Older versions cannot give a chosen GPU to a VM."
    }
    if (-not (Get-Command ssh-keygen.exe -ErrorAction SilentlyContinue)) {
        throw 'The OpenSSH client is missing. Add it in Settings > System > Optional features, then run this again.'
    }
}

# Returns $false if Windows has to be restarted first.
function Enable-HyperV {
    if (-not (Get-Service vmms -ErrorAction SilentlyContinue) -or -not (Get-Command Get-VM -ErrorAction SilentlyContinue)) {
        $features = @(dism.exe /Online /Get-Features) -match ': Microsoft-Hyper-V' -replace '^.*: ', '/FeatureName:'
        if (-not $features) {
            throw 'This Windows edition has no Hyper-V, that takes Windows 11 Pro. Use WSL2-Setup-Anleitung.md from this repository instead.'
        }
        Write-Step 'Turning on Hyper-V'
        dism.exe /Online /Enable-Feature /All /NoRestart $features | Out-Host
        if ($LASTEXITCODE -eq 3010) { return $false }
        if ($LASTEXITCODE) { throw "Hyper-V could not be turned on (dism error $LASTEXITCODE)." }
    }
    if (-not (Get-CimInstance Win32_ComputerSystem).HypervisorPresent) {
        throw 'Hyper-V is installed but not running. Turn on virtualization (Intel VT-x / AMD SVM) in the BIOS, run "bcdedit /set hypervisorlaunchtype auto" and restart Windows.'
    }
    return $true
}

function Find-ArcGpu([string] $Name) {
    $cards = @(Get-CimInstance Win32_VideoController)
    $gpus = @(foreach ($gpu in Get-VMHostPartitionableGpu) {
        # \\?\PCI#VEN_8086&DEV_56A0&...#6&1a2b&0&0008#{...}\GPUPARAV is the card PCI\VEN_8086&DEV_56A0&...\6&1a2b&0&0008
        $id = ($gpu.Name -replace '^\\\\\?\\').Split('#')[0..2] -join '\'
        $card = $cards | Where-Object { $_.PNPDeviceID -eq $id } | Select-Object -First 1
        if (-not $card) { continue }
        $folder = if ("$($card.InstalledDisplayDrivers)" -match '([^,]+\\FileRepository\\[^\\,]+)\\') { $Matches[1] }
        [pscustomobject]@{ Name = $card.Name; DriverVersion = $card.DriverVersion; DriverFolder = $folder; Partition = $gpu }
    })
    $wanted = if ($Name) { "*$Name*" } else { '*Arc*' }
    # Processor graphics can be called "Arc" as well, the cards have a model number such as A770 or B580.
    $found = $gpus | Where-Object { $_.Partition.Name -like '*VEN_8086*' -and $_.Name -like $wanted } |
        Sort-Object { $_.Name -notmatch '\b[AB]\d{2,3}\b' } | Select-Object -First 1
    if (-not $found) {
        throw "No Intel GPU matching '$wanted' that can be shared with a VM. Shareable GPUs: $(($gpus.Name -join ', ') -replace '^$', 'none')"
    }
    if (-not $found.DriverFolder) { throw "No driver found for $($found.Name). Install the current Intel graphics driver first." }
    return $found
}

# Microsoft's GPU libraries for Linux. WSL uses the same two folders, and like there the second one wins.
function Get-WslLibFolder {
    $folders = "$env:SystemRoot\System32\lxss\lib", "$env:ProgramFiles\WSL\lib"
    if (-not (Test-Path "$($folders[0])\libdxcore.so") -and -not (Test-Path "$($folders[1])\libdxcore.so")) {
        Write-Step 'Installing WSL, the VM needs its GPU libraries'
        wsl.exe --install --no-distribution | Out-Host
        if (-not (Test-Path "$($folders[1])\libdxcore.so")) {
            throw 'WSL is not ready yet. Restart Windows and run this again. If this message comes back, install WSL yourself: https://aka.ms/wslinstall'
        }
    }
    return $folders | Where-Object { Test-Path $_ }
}

# Runs $Action with the root folder of a FAT32 data disk, which is created if it does not exist. The VM must be off.
function Use-DataDisk([string] $File, [string] $Label, [scriptblock] $Action) {
    $isNew = -not (Test-Path $File)
    if ($isNew) { New-VHD -Path $File -SizeBytes 8GB -Dynamic | Out-Null }
    Mount-VHD -Path $File
    try {
        $number = (Get-VHD -Path $File).DiskNumber
        if ($isNew) {
            # The disk commands come from a script module, which does not see our $ErrorActionPreference.
            Initialize-Disk -Number $number -PartitionStyle MBR -ErrorAction Stop
            # Format before assigning a drive letter, otherwise Explorer pops up and offers to format the disk.
            New-Partition -DiskNumber $number -UseMaximumSize -ErrorAction Stop |
                Format-Volume -FileSystem FAT32 -NewFileSystemLabel $Label -Confirm:$false -ErrorAction Stop | Out-Null
        }
        # An existing disk usually gets its drive letter from Windows, but sometimes a moment later or not at all.
        for ($try = 0; -not (Get-Partition -DiskNumber $number -ErrorAction SilentlyContinue).DriveLetter; $try++) {
            if ($try -eq 10) { throw "Windows does not assign a drive letter to $File." }
            Start-Sleep -Seconds 1
            Get-Partition -DiskNumber $number -ErrorAction SilentlyContinue |
                Add-PartitionAccessPath -AssignDriveLetter -ErrorAction SilentlyContinue
        }
        Get-PSDrive | Out-Null      # without this, PowerShell sometimes does not see the new drive
        & $Action "$((Get-Partition -DiskNumber $number).DriveLetter):\"
    } finally {
        Dismount-VHD -Path $File
    }
}

# The Linux half of the GPU driver comes from Windows and has to match the Windows driver exactly.
function Update-DriverDisk([string] $File, $Gpu) {
    Write-Step "Copying the GPU driver files for the VM ($($Gpu.DriverVersion))"
    $libs = Get-WslLibFolder
    Use-DataDisk $File 'WSLGPU' {
        param($root)
        Get-ChildItem $root | Remove-Item -Recurse -Force
        New-Item -ItemType Directory "${root}lib", "${root}drivers" | Out-Null
        foreach ($folder in $libs) { Copy-Item "$folder\*" "${root}lib" -Recurse -Force }
        Copy-Item $Gpu.DriverFolder "${root}drivers" -Recurse
    }
}

function Set-GpuPartition([string] $VMName, $Gpu) {
    Get-VMGpuPartitionAdapter -VMName $VMName | Remove-VMGpuPartitionAdapter
    $limits = @{}
    foreach ($kind in 'VRAM', 'Encode', 'Decode', 'Compute') {
        $max = $Gpu.Partition."MaxPartition$kind"
        foreach ($limit in 'Min', 'Max', 'Optimal') { $limits["${limit}Partition$kind"] = $max }
    }
    Add-VMGpuPartitionAdapter -VMName $VMName -InstancePath $Gpu.Partition.Name @limits
}

# Unpacks Ubuntu's qcow2 image into a fixed VHD (the plain disk plus a 512 byte footer), which Hyper-V can convert.
function Convert-Qcow2ToVhd([string] $Source, [string] $Target) {
    if (-not ('Qcow2Image' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.IO.Compression;

public static class Qcow2Image {
    static byte[] Read(Stream file, long offset, int count) {
        var data = new byte[count];
        file.Position = offset;
        for (int done = 0, n; done < count; done += n)
            if ((n = file.Read(data, done, count - done)) == 0) throw new EndOfStreamException("The image is incomplete.");
        return data;
    }

    static ulong Number(byte[] data, int offset, int bytes) {
        ulong value = 0;
        for (int i = 0; i < bytes; i++) value = value << 8 | data[offset + i];
        return value;
    }

    static void Put(byte[] data, int offset, int bytes, ulong value) {
        for (int i = bytes - 1; i >= 0; i--, value >>= 8) data[offset + i] = (byte)value;
    }

    public static void ToVhd(string source, string target) {
        const ulong OffsetMask = 0x00fffffffffffe00;
        using (var image = File.OpenRead(source))
        using (var disk = new FileStream(target, FileMode.Create, FileAccess.ReadWrite)) {
            byte[] header = Read(image, 0, 104);
            ulong version = Number(header, 4, 4);
            if (Number(header, 0, 4) != 0x514649fb || version < 2 || version > 3) throw new InvalidDataException("Not a qcow2 image.");
            // No backing file, no encryption, no incompatible features (such as zstd compression).
            if (Number(header, 8, 8) != 0 || Number(header, 32, 4) != 0 || version == 3 && Number(header, 72, 8) != 0)
                throw new NotSupportedException("This kind of qcow2 image is not supported.");

            int clusterBits = (int)Number(header, 20, 4), clusterSize = 1 << clusterBits, entries = clusterSize / 8;
            long size = (long)Number(header, 24, 8);
            byte[] l1 = Read(image, (long)Number(header, 40, 8), (int)Number(header, 36, 4) * 8);
            disk.SetLength(size);

            for (long cluster = 0, count = (size + clusterSize - 1) / clusterSize; cluster < count; cluster += entries) {
                ulong l2Offset = Number(l1, (int)(cluster / entries) * 8, 8) & OffsetMask;
                if (l2Offset == 0) continue;
                byte[] l2 = Read(image, (long)l2Offset, clusterSize);
                for (int i = 0; i < entries && cluster + i < count; i++) {
                    ulong entry = Number(l2, i * 8, 8);
                    byte[] data;
                    if ((entry >> 62 & 1) != 0) {
                        int offsetBits = 62 - (clusterBits - 8);
                        long offset = (long)(entry & (1UL << offsetBits) - 1);
                        long sectors = (long)(entry >> offsetBits & (1UL << clusterBits - 8) - 1) + 1;
                        int packed = (int)Math.Min(sectors * 512 - offset % 512, image.Length - offset);
                        using (var inflated = new DeflateStream(new MemoryStream(Read(image, offset, packed)), CompressionMode.Decompress)) {
                            data = new byte[clusterSize];
                            for (int done = 0, n; done < clusterSize; done += n)
                                if ((n = inflated.Read(data, done, clusterSize - done)) == 0) throw new InvalidDataException("The image is damaged.");
                        }
                    } else {
                        if ((entry & 1) != 0 || (entry & OffsetMask) == 0) continue;
                        data = Read(image, (long)(entry & OffsetMask), clusterSize);
                    }
                    long position = (cluster + i) * clusterSize;
                    disk.Position = position;
                    disk.Write(data, 0, (int)Math.Min(clusterSize, size - position));
                }
            }

            var footer = new byte[512];
            System.Text.Encoding.ASCII.GetBytes("conectix").CopyTo(footer, 0);
            Put(footer, 8, 4, 2);                        // features: reserved bit
            Put(footer, 12, 4, 0x00010000);              // format version
            Put(footer, 16, 8, ulong.MaxValue);          // no further headers: fixed disk
            Put(footer, 24, 4, (ulong)(DateTime.UtcNow - new DateTime(2000, 1, 1)).TotalSeconds);
            System.Text.Encoding.ASCII.GetBytes("win ").CopyTo(footer, 28);
            Put(footer, 32, 4, 0x000a0000);
            System.Text.Encoding.ASCII.GetBytes("Wi2k").CopyTo(footer, 36);
            Put(footer, 40, 8, (ulong)size);
            Put(footer, 48, 8, (ulong)size);
            Put(footer, 56, 2, (ulong)Math.Min(size / 512 / (16 * 63), 65535));
            footer[58] = 16;
            footer[59] = 63;
            Put(footer, 60, 4, 2);                       // type: fixed
            Guid.NewGuid().ToByteArray().CopyTo(footer, 68);
            uint sum = 0;
            foreach (byte b in footer) sum += b;
            Put(footer, 64, 4, ~sum);
            disk.Position = size;
            disk.Write(footer, 0, footer.Length);
        }
    }
}
'@
    }
    [Qcow2Image]::ToVhd($Source, $Target)
}

function New-UbuntuDisk([string] $File, [int] $SizeGB) {
    $url = 'https://cloud-images.ubuntu.com/releases/noble/release'
    $name = 'ubuntu-24.04-server-cloudimg-amd64.img'
    $image = "$File.img"
    $vhd = [IO.Path]::ChangeExtension($File, 'vhd')
    try {
        Write-Step 'Downloading Ubuntu 24.04 (about 600 MB)'
        $line = curl.exe -fsSL --retry 5 "$url/SHA256SUMS" | Where-Object { $_ -like "* ?$name" }
        curl.exe -fL --retry 5 -o $image "$url/$name"
        if ($LASTEXITCODE -or -not $line) { throw 'The Ubuntu download failed. Check the internet connection and run this again.' }
        if ((Get-FileHash $image -Algorithm SHA256).Hash -ne $line.Split(' ')[0]) { throw 'The Ubuntu download is damaged. Run this again.' }

        Write-Step 'Creating the VM disk'
        Convert-Qcow2ToVhd $image $vhd
        Convert-VHD -Path $vhd -DestinationPath $File -VHDType Dynamic -BlockSizeBytes 1MB
        Resize-VHD -Path $File -SizeBytes ($SizeGB * 1GB)
    } finally {
        Remove-Item $image, $vhd -ErrorAction SilentlyContinue
    }
}

function New-SshKey([string] $File) {
    if (Test-Path $File) { return }
    New-Item -ItemType Directory -Force (Split-Path $File) | Out-Null
    # As one string, because Windows PowerShell drops the empty passphrase from an argument list.
    Start-Process ssh-keygen.exe "-q -t ed25519 -N `"`" -C ai-server -f `"$File`"" -NoNewWindow -Wait
    if (-not (Test-Path "$File.pub")) { throw "Could not create the SSH key $File." }
}

# The first-boot settings for cloud-init. JSON is valid YAML, which saves us from any quoting trouble.
function Get-UserData([string] $HostName, [string] $PublicKey, [string] $Password) {
    $service = "[Unit]`nDescription=AI server setup`nAfter=network-online.target`nWants=network-online.target`n`n" +
        "[Service]`nExecStart=/usr/local/sbin/ai-server-setup`n`n[Install]`nWantedBy=multi-user.target`n"
    $script = (Get-GuestSetupScript) -replace "`r" -replace '\s*$', "`n"
    $config = [ordered]@{
        hostname    = $HostName
        users       = @(@{
            name = 'ai'; groups = 'sudo,render,video'; shell = '/bin/bash'; sudo = 'ALL=(ALL) NOPASSWD:ALL'
            lock_passwd = $false; ssh_authorized_keys = @($PublicKey)
        })
        chpasswd    = @{ expire = $false; users = @(@{ name = 'ai'; password = $Password; type = 'text' }) }
        ssh_pwauth  = $true
        write_files = @(
            @{ path = '/usr/local/sbin/ai-server-setup'; permissions = '0755'; encoding = 'b64'
               content = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($script)) }
            @{ path = '/etc/systemd/system/ai-server-setup.service'; content = $service }
        )
        runcmd      = @('systemctl daemon-reload', 'systemctl enable --now --no-block ai-server-setup')
    }
    return "#cloud-config`n" + ($config | ConvertTo-Json -Depth 5)
}

function New-Password {
    # 32 characters that look and type the same on a German and a US keyboard.
    $characters = 'abcdefghijkmnpqrstuvwx23456789AB'
    $bytes = New-Object byte[] 16
    [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
    return -join ($bytes | ForEach-Object { $characters[$_ % 32] })
}

function New-AiServerVM([string] $Folder, [string] $KeyFile, [string] $Password, $Gpu) {
    $disk = "$Folder\ubuntu.vhdx"
    $driverDisk = "$Folder\gpu-driver.vhdx"
    $seedDisk = "$Folder\seed.vhdx"
    if (Test-Path $disk) { throw "$disk already exists. Delete it if you no longer need it, or choose another folder." }
    New-Item -ItemType Directory -Force $Folder | Out-Null
    try {
        Get-WslLibFolder | Out-Null     # before the download, because it may ask for a restart
        New-UbuntuDisk $disk $DiskGB
        Update-DriverDisk $driverDisk $Gpu
        # Not Get-Content: Windows PowerShell attaches extra properties to its strings, which would end up in the JSON.
        $userData = Get-UserData $VMName ([IO.File]::ReadAllText("$KeyFile.pub").Trim()) $Password
        Use-DataDisk $seedDisk 'CIDATA' {
            param($root)
            $utf8 = New-Object Text.UTF8Encoding $false
            [IO.File]::WriteAllText("${root}user-data", $userData, $utf8)
            [IO.File]::WriteAllText("${root}meta-data", "instance-id: $([guid]::NewGuid())`nlocal-hostname: $VMName`n", $utf8)
        }

        Write-Step "Creating the VM '$VMName'"
        New-VM -Name $VMName -Generation 2 -MemoryStartupBytes ($MemoryGB * 1GB) -VHDPath $disk -BootDevice VHD `
            -SwitchName $SwitchName -Path (Split-Path $Folder) | Out-Null
        # A shared GPU needs fixed memory, no checkpoints and enough address space for the video memory.
        Set-VM -Name $VMName -ProcessorCount $CpuCount -StaticMemory -CheckpointType Disabled `
            -AutomaticStartAction StartIfRunning -AutomaticStopAction ShutDown `
            -GuestControlledCacheTypes $true -LowMemoryMappedIoSpace 1GB -HighMemoryMappedIoSpace 32GB
        # The GPU module is built inside the VM and therefore not signed by Microsoft.
        Set-VMFirmware -VMName $VMName -EnableSecureBoot Off
        Add-VMHardDiskDrive -VMName $VMName -Path $driverDisk
        Add-VMHardDiskDrive -VMName $VMName -Path $seedDisk
        Set-GpuPartition $VMName $Gpu
    } catch {
        # Leave nothing half-finished behind, so that the next run starts from scratch.
        Get-VM -Name $VMName -ErrorAction SilentlyContinue | Remove-VM -Force
        Remove-Item $disk, $driverDisk, $seedDisk -ErrorAction SilentlyContinue
        throw
    }
}

function Get-VMAddress([string] $VMName) {
    $adapter = Get-VMNetworkAdapter -VMName $VMName | Select-Object -First 1
    $address = $adapter.IPAddresses | Where-Object { $_ -match '^\d+\.\d+\.\d+\.\d+$' } | Select-Object -First 1
    if ($address) { return $address }
    # The VM only reports its address once the new kernel is running. Until then its MAC address leads to it.
    $mac = $adapter.MacAddress -replace '(..)(?=.)', '$1-'
    Get-NetNeighbor -AddressFamily IPv4 -LinkLayerAddress $mac -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty IPAddress
}

# On the Default Switch the VM has a name, which stays the same while its address changes with every Windows restart.
function Get-ServerName([string] $VMName, [string] $Address) {
    $name = "$VMName.mshome.net"
    try { if ([Net.Dns]::GetHostAddresses($name).IPAddressToString -contains $Address) { return $name } } catch { }
    return $Address
}

function Get-SetupStatus([string] $Address, [string] $KeyFile) {
    $ErrorActionPreference = 'SilentlyContinue'     # Windows PowerShell treats any message from ssh as an error
    ssh.exe -i $KeyFile -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=no -o UserKnownHostsFile=NUL -o LogLevel=ERROR `
        "ai@$Address" cat /run/ai-server/status 2>$null | Select-Object -First 1
}

# Shows the progress inside the VM until it is ready and returns its address and the last status.
function Wait-AiServer([string] $VMName, [string] $KeyFile) {
    Write-Step 'Setting up Ubuntu in the VM. This takes a while; Ctrl+C is safe, the VM carries on by itself.'
    Write-Host "    To see its screen: vmconnect.exe localhost $VMName"
    $shown = ''
    $deadline = (Get-Date).AddHours(2)
    while ((Get-Date) -lt $deadline) {
        $address = Get-VMAddress $VMName
        $status = if ($address) { Get-SetupStatus $address $KeyFile }
        if ($status -and $status -ne $shown) {
            Write-Host "    $(Get-Date -Format HH:mm)  $status"
            $shown = $status
        }
        if ($status -like 'READY*' -or $status -like 'FAILED*') { return [pscustomobject]@{ Address = $address; Status = $status } }
        Start-Sleep -Seconds 5
    }
    throw "The VM did not finish within two hours. Look at its screen: vmconnect.exe localhost $VMName"
}

function Install-AiServer {
    $ErrorActionPreference = 'Stop'
    try {
        Assert-Windows
        if (-not (Enable-HyperV)) {
            Write-Host 'Hyper-V is now turned on. Restart Windows and run the same command again.' -ForegroundColor Yellow
            return
        }
        $gpu = Find-ArcGpu $GpuName
        $keyFile = Join-Path $HOME ".ssh\$VMName"
        $password = $null

        if (Get-VM -Name $VMName -ErrorAction SilentlyContinue) {
            $disks = @(Get-VMHardDiskDrive -VMName $VMName)
            $driverDisk = ($disks | Where-Object { $_.Path -like '*\gpu-driver.vhdx' }).Path
            if (-not $driverDisk) { throw "There is already a VM called '$VMName' that was not created by this script. Choose another -VMName." }
            Write-Host "The VM '$VMName' already exists. It will be restarted with the current driver of the $($gpu.Name)."
            if (-not $Yes) { Read-Host 'Press Enter to continue, Ctrl+C to cancel' | Out-Null }
            Stop-VM -Name $VMName -Force
            Update-DriverDisk $driverDisk $gpu
            Set-GpuPartition $VMName $gpu
        } else {
            $computer = Get-CimInstance Win32_ComputerSystem
            if (-not $MemoryGB) { $MemoryGB = [math]::Max(8, [math]::Round($computer.TotalPhysicalMemory / 2GB)) }
            if (-not $CpuCount) { $CpuCount = [math]::Max(2, [math]::Floor($computer.NumberOfLogicalProcessors / 2)) }
            if (-not $Path) {
                $drive = Get-Volume | Where-Object { $_.DriveLetter -and $_.DriveType -eq 'Fixed' -and $_.FileSystemType -in 'NTFS', 'ReFS' } |
                    Sort-Object SizeRemaining -Descending | Select-Object -First 1
                $Path = "$($drive.DriveLetter):\AI-Server"
            }
            # The Default Switch has the same ID on every PC, but its name can be translated.
            $network = Get-VMSwitch | Where-Object {
                if ($SwitchName) { $_.Name -eq $SwitchName } else { $_.Id -eq 'c08cb7b8-9b3c-408e-8e30-5e16a3aeb444' }
            }
            if (-not $network) { throw "Hyper-V switch not found. Choose one with -SwitchName: $((Get-VMSwitch).Name -join ', ')" }
            $SwitchName = $network.Name
            Write-Host ''
            Write-Host "  GPU      $($gpu.Name), driver $($gpu.DriverVersion) (Windows keeps using it as well)"
            Write-Host "  VM       $VMName with Ubuntu 24.04, $CpuCount CPUs, $MemoryGB GB RAM, network '$SwitchName'"
            Write-Host "  Folder   $Path (needs about 25 GB, grows up to $DiskGB GB)"
            Write-Host ''
            if (-not $Yes) {
                $answer = Read-Host 'Press Enter to start, type another folder to use that one, or press Ctrl+C to cancel'
                if ($answer) { $Path = $answer }
            }
            # .NET and PowerShell resolve relative paths differently, so use the full one from here on.
            $Path = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
            New-SshKey $keyFile
            $password = New-Password
            New-AiServerVM (Join-Path $Path $VMName) $keyFile $password $gpu
            Write-Host "    Login for the VM: user ai, password $password" -ForegroundColor Yellow
        }

        Start-VM -Name $VMName
        $result = Wait-AiServer $VMName $keyFile

        # The first-boot settings contain the password and are no longer needed.
        $seed = Get-VMHardDiskDrive -VMName $VMName | Where-Object { $_.Path -like '*\seed.vhdx' }
        if ($seed) {
            $seedFile = $seed.Path      # Hyper-V empties $seed when the disk is removed
            $seed | Remove-VMHardDiskDrive -ErrorAction Continue
            Remove-Item $seedFile -ErrorAction Continue
        }

        $server = Get-ServerName $VMName $result.Address
        Write-Host ''
        if ($result.Status -like 'READY*') {
            Write-Host "Done, ComfyUI is running on the $($result.Status -replace '^READY: ')" -ForegroundColor Green
            Write-Host "  Browser    http://${server}:8188"
        } else {
            Write-Host 'The VM is running, but the setup inside stopped (see the FAILED line above).' -ForegroundColor Red
            Write-Host '  After fixing the cause, run the same command again. It continues where it stopped.'
        }
        Write-Host "  Terminal   ssh -i `"$keyFile`" ai@$server"
        if ($password) { Write-Host "  Password   $password (user ai; write it down, it is not stored anywhere)" }
    } catch {
        Write-Host "ERROR: $_" -ForegroundColor Red
        Write-Host $_.ScriptStackTrace -ForegroundColor DarkGray
    }
}

Install-AiServer
