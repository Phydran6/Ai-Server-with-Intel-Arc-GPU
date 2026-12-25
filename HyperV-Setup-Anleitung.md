# ComfyUI AI Server with Intel Arc GPU in a Hyper-V VM

One command on a Windows 11 PC creates an Ubuntu 24.04 VM, gives it access to the Intel Arc GPU of the PC and installs ComfyUI in it, with a simple page on top: image in, prompt, go. An AI chat (Open WebUI) runs on the card as well. Windows keeps using the GPU as well.

> ⚠️ **Experimental.** Microsoft supports sharing a GPU with a Hyper-V VM only on Windows Server. On Windows 11 Pro it uses the same technique as WSL2, but [without support](https://learn.microsoft.com/en-us/troubleshoot/windows-server/virtualization/troubleshoot-hyper-v-gpu-assignment-partitioning-passthrough-issues). It works with an Arc A770, see [What has been tested](#what-has-been-tested). The way with more experience behind it is [WSL2](WSL2-Setup-Anleitung.md).

## Why Hyper-V?

| Way to run Linux on a Windows 11 PC | Can Linux use the GPU? |
| --- | --- |
| VirtualBox | ❌ No, "3D Acceleration" only helps the VM's display |
| Hyper-V, passing the whole card through (DDA) | ❌ Only on Windows Server |
| Hyper-V, sharing the card (GPU-P) | ✅ This guide |
| WSL2 | ✅ [WSL2 guide](WSL2-Setup-Anleitung.md) |

Compared to WSL2, the VM is a separate server with its own network address that starts together with Windows. It only gets the Arc card, so the integrated GPU does not have to be disabled.

## Requirements

- Windows 11 **Pro**, Enterprise or Education (Windows Home has no Hyper-V)
- Virtualization enabled in the BIOS
- Intel Arc GPU with the current Intel graphics driver
- 32GB RAM recommended, half of it is reserved for the VM while it runs
- 100GB free disk space, more for additional models
- About 52GB of downloads

## Quick Start

### 1. Run the installer

Open PowerShell as **Administrator** (Win+X → Terminal (Administrator)):

```powershell
irm https://raw.githubusercontent.com/Phydran6/Ai-Server-with-Intel-Arc-GPU/main/install.ps1 | iex
```

If Hyper-V was not turned on yet, the script does that and asks you to restart Windows. Then run the same command again.

### 2. Confirm

The script shows which GPU it found and what it is going to create. Press Enter to start, or type another folder for the VM first.

**Write down the password** it shows. You need it to log in at the VM's screen.

### 3. Make images

When the script is done, open **AI Images** on your desktop, or `http://ai-server.mshome.net:8188/simple`:

1. Drop an image on the page, or click to choose one. Leave this out to create a new image.
2. Write what should change, for example "Turn the background into a beach". The prompt can be in German.
3. Press Enter. **Keep editing** uses the result as the next input.

The page uses [FLUX.2 [klein] 4B](https://huggingface.co/black-forest-labs/FLUX.2-klein-4B) (Apache 2.0 license). The first image takes longer, because the model has to be loaded.

**Make a video** below a result turns it into a video of 5 seconds in 720p: write what should move and press Enter. This takes minutes, not seconds. The button is only there for images that were created on the page without a photo. The model is a fast version of [Wan 2.2 5B](https://huggingface.co/Wan-AI/Wan2.2-TI2V-5B) (Apache 2.0 license).

Everything else, such as own workflows, is in ComfyUI itself: `http://ai-server.mshome.net:8188`

### 4. Chat

Open **AI Chat** on your desktop, or `http://ai-server.mshome.net:8080`. It is [Open WebUI](https://github.com/open-webui/open-webui) with the language model Gemma 4 26B (Apache 2.0 license), which also understands pictures. Everything runs on your PC, no account needed.

Chat and images take turns, so that each can use the whole memory of the card. After switching from one to the other, the first answer or image takes longer, because the model has to be loaded again.

The model is chosen for cards with 16GB. With less, part of it runs on the CPU, which is slower.

### Already installed?

Run the same command again. It updates the VM, adds what is missing and keeps your models and images.

## Options

To change something, use this form of the command and add the options at the end:

```powershell
& ([scriptblock]::Create((irm https://raw.githubusercontent.com/Phydran6/Ai-Server-with-Intel-Arc-GPU/main/install.ps1))) -Path 'H:\VMs' -MemoryGB 24
```

| Option | Default | Meaning |
| --- | --- | --- |
| `-Path` | `\AI-Server` on the drive with the most free space | Folder for the VM |
| `-MemoryGB` | half of the RAM | RAM for the VM |
| `-CpuCount` | half of the CPU threads | CPUs for the VM |
| `-DiskGB` | `150` | Upper limit for the VM's disk, the file grows as needed |
| `-VMName` | `ai-server` | Name of the VM |
| `-GpuName` | the Arc card | Part of the GPU's name, if the wrong one is picked |
| `-SwitchName` | Default Switch | Hyper-V network switch, see [below](#access-from-other-devices) |
| `-Yes` | | Start without asking |

## What the script does

On Windows:

- turns on Hyper-V, and installs WSL (without a distribution) if it is missing, because the VM needs its GPU libraries
- downloads Ubuntu 24.04 from Canonical, checks the checksum and creates the VM. Secure Boot is off, because the GPU module is built inside the VM
- copies the Linux files of the Windows GPU driver to a second disk of the VM
- creates an SSH key in `%USERPROFILE%\.ssh\ai-server` and the desktop shortcuts **AI Images** and **AI Chat**

Inside the VM:

- installs Ubuntu's Azure kernel, which is made for Hyper-V, and builds Microsoft's GPU module `dxgkrnl` for it
- adds a 16GB swap file, because preparing a video needs more than 16GB of RAM
- installs Intel's GPU runtime, PyTorch with XPU support and ComfyUI with its Manager
- downloads FLUX.2 [klein] 4B (12.5GB) and adds the page `/simple` to ComfyUI
- downloads the video model Wan 2.2 5B Turbo (18GB)
- installs Open WebUI and [llama.cpp](https://github.com/ggml-org/llama.cpp) in `~/chat` and downloads Gemma 4 26B (14GB). If that fails, the images still work and the installer names the reason
- runs the services `comfyui`, `llama` and `open-webui`, which start by themselves

## Everyday use

In PowerShell as Administrator:

```powershell
Start-VM ai-server    # start
Stop-VM ai-server     # shut down, gives the RAM back to Windows

# terminal in the VM
ssh -i $HOME\.ssh\ai-server ai@ai-server.mshome.net
```

Copy all images made with the simple page to the PC:

```powershell
scp -i $HOME\.ssh\ai-server -r ai@ai-server.mshome.net:ComfyUI/output/simple $HOME\Pictures
```

Update ComfyUI (in the VM):

```bash
cd ~/ComfyUI
git pull
venv/bin/pip install -r requirements.txt -r manager_requirements.txt
sudo systemctl restart comfyui
```

### ⚠️ After every update of the Windows GPU driver

The driver files inside the VM must match the Windows driver. Run the installer again, it refreshes these files and restarts the VM.

## Models

Download them in the VM as described in [step 13 of the WSL2 guide](WSL2-Setup-Anleitung.md#13-download-models), the folders are the same.

If you already have them in WSL2, copy them over with PowerShell instead. This needs enough space on `D:` for a temporary copy:

```powershell
Copy-Item -Recurse \\wsl.localhost\Ubuntu-24.04\home\ai\ComfyUI\models D:\models
scp -i $HOME\.ssh\ai-server -r D:\models ai@ai-server.mshome.net:ComfyUI/
```

The [workflow](WSL2-Setup-Anleitung.md#15-load-ltx-video-workflow) and the [VRAM settings](WSL2-Setup-Anleitung.md#vram-tuning-for-arc-a770-16gb) of the WSL2 guide apply here too.

## Access from other devices

By default only the PC itself can reach the VM. To put the VM into your home network, connect it to the PC's network card (cable recommended). The PC's own connection drops for a moment:

```powershell
# Find the name of the network card
Get-NetAdapter -Physical

New-VMSwitch -Name LAN -NetAdapterName 'Ethernet' -AllowManagementOS $true
Connect-VMNetworkAdapter -VMName ai-server -SwitchName LAN

# After a moment: the new address of the VM
(Get-VMNetworkAdapter -VMName ai-server).IPAddresses
```

⚠️ ComfyUI and Open WebUI have no login. Everyone in that network can use them and read the chats.

## Troubleshooting

### See what the VM is doing

```powershell
# Installation and GPU check
ssh -i $HOME\.ssh\ai-server ai@ai-server.mshome.net sudo journalctl -fu ai-server-setup

# ComfyUI
ssh -i $HOME\.ssh\ai-server ai@ai-server.mshome.net sudo journalctl -fu comfyui

# Language model of the chat
ssh -i $HOME\.ssh\ai-server ai@ai-server.mshome.net sudo journalctl -fu llama

# Open WebUI
ssh -i $HOME\.ssh\ai-server ai@ai-server.mshome.net sudo journalctl -fu open-webui

# The VM's screen
vmconnect.exe localhost ai-server
```

If the name is not found, use the address from `(Get-VMNetworkAdapter -VMName ai-server).IPAddresses`.

### `No Intel GPU matching ... that can be shared with a VM`
Install the current Intel graphics driver and restart Windows. `Get-VMHostPartitionableGpu` lists all GPUs that can be shared.

### `Windows gave this VM no GPU`
Run the installer again. If that does not help, check `Get-VMGpuPartitionAdapter -VMName ai-server`.

### `Intel's runtime cannot use the GPU`
The driver files do not match the Windows driver. Run the installer again.

### `PyTorch cannot use the GPU`
Try the older PyTorch version from the WSL2 guide (in the VM):

```bash
~/ComfyUI/venv/bin/pip install torch==2.7.1+xpu torchvision==0.22.1+xpu torchaudio==2.7.1+xpu --index-url https://download.pytorch.org/whl/xpu
sudo systemctl restart ai-server-setup
```

### `XPU out of memory`
Windows and the VM share the video memory: close games and other GPU programs. See also the [Anti-OOM tips](WSL2-Setup-Anleitung.md#anti-oom-tips).

## Remove everything

In PowerShell as **Administrator**:

```powershell
irm https://raw.githubusercontent.com/Phydran6/Ai-Server-with-Intel-Arc-GPU/main/uninstall.ps1 | iex
```

This deletes the VM **including all models, images and chats**, the SSH key and the desktop shortcuts. It asks before it starts, and then separately:

- **Hyper-V:** whether to turn it off. If there are other VMs, it stays on without asking.
- **WSL:** whether to uninstall it. If there is a Linux installed in it, it stays without asking.

For a VM with another name, download the script and run it with `-VMName`.

## What has been tested

- ✅ Windows 11 Pro with an **Arc A770**: the installer from start to finish, updating the VM to add the simple page, PyTorch calculates correctly on the card inside the VM, ComfyUI starts
- ✅ The simple page with the real model, but on a CPU: creating an image and editing it, with German prompts
- ✅ Windows Server 2025 with real Hyper-V, but a pretended GPU: installing, updating a VM from an older version, uninstalling
- ✅ Windows 11 (an ARM machine): turning off Hyper-V with the uninstaller
- ✅ Simulated runs with stand-ins for the Hyper-V commands, for example for errors and restarts
- ✅ Editing an image (768x1360) on the Arc A770: 28 seconds for the first one including loading the models, 7 of them for the 4 steps
- ✅ The chat with the real model, but on a CPU: questions, a picture, and taking turns with the images
- ✅ Videos with the real model, but on a CPU and smaller
- ❌ Not tested yet: the chat and videos on an Arc card
- ❌ Not tested yet: installing WSL on a PC that lacks it. `wsl --install` failed on a Windows 11 test machine; if that happens to you, [install WSL yourself](https://aka.ms/wslinstall) and run the command again

Please open an issue with your result.

## Resources

- [Microsoft: Hyper-V GPU cmdlets](https://learn.microsoft.com/en-us/powershell/module/hyper-v/add-vmgpupartitionadapter)
- [Microsoft: WSL2 kernel with dxgkrnl](https://github.com/microsoft/WSL2-Linux-Kernel)
- [Intel: Compute Runtime](https://github.com/intel/compute-runtime)
- [ComfyUI](https://github.com/Comfy-Org/ComfyUI)

## License

This documentation is provided as-is. ComfyUI and related tools have their own licenses.
