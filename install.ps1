# Builds an Ubuntu 24.04 AI server (ComfyUI + PyTorch XPU) in a Hyper-V VM that uses the Intel Arc GPU of this PC.
# Run in PowerShell as Administrator:
#
#   irm https://raw.githubusercontent.com/Phydran6/Ai-Server-with-Intel-Arc-GPU/main/install.ps1 | iex
#
# Run it again after a Windows GPU driver update or to get the current version of this script into the VM.
# To remove everything: uninstall.ps1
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
CHAT=/home/$APP_USER/chat
CHAT_MODEL="Gemma 4 26B"
LLAMA_VERSION=b13710
LLAMA_SHA256=af328d0bb2baa1625e6bceab1ef7e49f10c57953f8759adb8c931f95f7922894
WEBUI_VERSION=0.14.3
DONE=/var/lib/ai-server
mkdir -p "$DONE" /run/ai-server

status() { echo "$*" | tee /run/ai-server/status; }
fail() { trap - ERR; status "FAILED: $*"; exit 1; }
unexpected() { fail "line $1: ${2%%$'\n'*} (details: sudo journalctl -u ai-server-setup)"; }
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

    status "1/7 Installing the Hyper-V kernel and the GPU module"
    # Right after the first boot the network or the package lists can still be busy.
    for _ in 1 2 3 4 5 6; do
        if apt_get update -o APT::Update::Error-Mode=any; then break; fi
        sleep 20
    done
    apt_get install linux-azure-lts-24.04 dkms gcc make
    install_dxgkrnl "$(linux-version list | grep -- '-azure$' | linux-version sort | tail -n 1)"
    touch "$DONE/kernel"
    status "1/7 Restarting the VM with the new kernel"
    systemctl reboot
    exit 0
}

install_gpu_runtime() {
    status "2/7 Checking the GPU"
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
        status "2/7 Installing Intel's GPU runtime"
        add-apt-repository -y ppa:kobuk-team/intel-graphics
        apt_get install libze-intel-gpu1 intel-opencl-icd clinfo
        touch "$DONE/gpu-runtime"
    fi
    [[ $(clinfo -l) == *'Device #0'* ]] ||
        fail "Intel's runtime cannot use the GPU. Run the installer on the PC again to refresh the driver files."
}

# While a video is being prepared, two large models are in memory at the same time. That is too much for 16 GB of RAM.
add_swap() {
    if [ ! -e /swapfile ]; then
        rm -f /swapfile.part
        fallocate -l 16G /swapfile.part
        chmod 600 /swapfile.part
        mkswap /swapfile.part
        mv /swapfile.part /swapfile
    fi
    grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
    [[ $(swapon --show=NAME --noheadings) == */swapfile* ]] || swapon /swapfile
}

install_comfyui() {
    [ ! -e "$DONE/comfyui" ] || return 0
    status "3/7 Installing PyTorch and ComfyUI (large download)"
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
        fail "PyTorch or ComfyUI could not be installed (details: sudo journalctl -u ai-server-setup)"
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

test_gpu() {
    status "4/7 Testing PyTorch on the GPU"
    GPU=$(runuser -u "$APP_USER" -- "$COMFYUI/venv/bin/python" - <<'EOF'
import torch
assert torch.xpu.is_available(), "PyTorch does not see the GPU"
a = torch.randn(512, 512)
g = a.to("xpu")
assert torch.allclose((g @ g).cpu(), a @ a, atol=0.01), "The GPU returns wrong results"
print(torch.xpu.get_device_name(0))
EOF
    ) || fail "PyTorch cannot use the GPU (details: sudo journalctl -u ai-server-setup)"
}

# Downloads a model file unless it is already there. What it is for, file, checksum, address at Hugging Face.
download_model() {
    local file=$2 sha256=$3 url=https://huggingface.co/$4
    [ ! -e "$file" ] || return 0
    status "$1: ${file##*/}"
    # Continues where an interrupted download stopped.
    runuser -u "$APP_USER" -- curl -fsSL --retry 10 --retry-all-errors -C - -o "$file.part" "$url" ||
        [ "$(sha256sum "$file.part" 2>/dev/null | cut -d ' ' -f 1)" = "$sha256" ] ||
        fail "${file##*/} could not be downloaded. Run the installer on the PC again, it continues the download."
    if ! echo "$sha256  $file.part" | sha256sum -c --quiet; then
        rm -f "$file.part"
        fail "The download of ${file##*/} is damaged. Run the installer on the PC again."
    fi
    mv "$file.part" "$file"
}

# A page for "image in, prompt, go". ComfyUI serves it as /simple and does the work.
# The image model is FLUX.2 [klein] 4B, Apache 2.0 license.
install_simple_page() {
    local dir=$COMFYUI/custom_nodes/ai-server-simple
    local klein=Comfy-Org/Flux-2-Klein-4B/resolve/5b3abca5c0dc1ecd4eaf3340868d09063fc1c965/split_files
    local models=$COMFYUI/models label="5/7 Downloading the image model (12.5 GB)"
    download_model "$label" "$models/vae/flux2-vae.safetensors" \
        868fe7b343cc8f3a19dbcfcafbc3d5f888802be3f89bd81b65b3621a066ce8f3 "$klein/vae/flux2-vae.safetensors"
    download_model "$label" "$models/diffusion_models/flux-2-klein-4b-fp8.safetensors" \
        97ed34fe0567e436200f2faee3939b88f2b5d99f8af2a4dc16532c4245c0ccb6 \
        black-forest-labs/FLUX.2-klein-4b-fp8/resolve/5b4408e59397a4a37ccb46afe426d8ed86379441/flux-2-klein-4b-fp8.safetensors
    download_model "$label" "$models/text_encoders/qwen_3_4b.safetensors" \
        6c671498573ac2f7a5501502ccce8d2b08ea6ca2f661c458e708f36b36edfc5a "$klein/text_encoders/qwen_3_4b.safetensors"

    mkdir -p "$dir"
    cat > "$dir/__init__.py" <<'EOF'
# Adds the page /simple to ComfyUI and lets the AI chat share the GPU with it: whoever works gets all of its memory.
import asyncio
from pathlib import Path

import aiohttp
from aiohttp import web

import comfy.model_management
from server import PromptServer

NODE_CLASS_MAPPINGS = {}
LLAMA = "http://127.0.0.1:8081"
server = PromptServer.instance
handover = asyncio.Lock()   # held while the GPU changes hands
answers = 0                 # chat answers being written right now


async def simple(request):
    return web.FileResponse(Path(__file__).with_name("page.html"), headers={"Cache-Control": "no-cache"})


async def loaded_chat_models(session):
    async with session.get(f"{LLAMA}/models") as response:
        models = (await response.json())["data"]
    return [model["id"] for model in models if model["status"]["value"] not in ("unloaded", "sleeping")]


@web.middleware
async def before_image(request, handler):
    if request.method != "POST" or request.path not in ("/prompt", "/api/prompt"):
        return await handler(request)
    async with handover:
        while answers:
            await asyncio.sleep(0.2)
        try:
            async with aiohttp.ClientSession(timeout=aiohttp.ClientTimeout(total=30)) as session:
                for model in await loaded_chat_models(session):
                    async with session.post(f"{LLAMA}/models/unload?wait=1", json={"model": model}):
                        pass
        except (aiohttp.ClientError, asyncio.TimeoutError):
            pass    # there is no chat, or it is not running
        return await handler(request)


async def free_image_models():
    while server.prompt_queue.get_tasks_remaining():
        await asyncio.sleep(0.2)
    if comfy.model_management.loaded_models():
        server.prompt_queue.set_flag("unload_models", True)
        server.prompt_queue.set_flag("free_memory", True)
        for _ in range(100):
            await asyncio.sleep(0.2)
            if not comfy.model_management.loaded_models():
                break
        await asyncio.sleep(1)  # the memory itself is released right after that


# The chat page asks here instead of asking llama.cpp directly.
async def chat(request):
    global answers
    works = request.method == "POST"
    if works:
        async with handover:
            await free_image_models()
            answers += 1
    try:
        async with aiohttp.ClientSession(timeout=aiohttp.ClientTimeout(total=None), auto_decompress=False) as session:
            async with session.request(request.method, f"{LLAMA}/v1/{request.match_info['path']}",
                                       data=await request.read(), headers={"Content-Type": "application/json"}) as answer:
                response = web.StreamResponse(status=answer.status, headers={
                    "Content-Type": answer.headers.get("Content-Type", "application/json")})
                await response.prepare(request)
                async for part in answer.content.iter_any():
                    await response.write(part)
                await response.write_eof()
                return response
    except aiohttp.ClientConnectorError:
        return web.json_response({"error": {"message": "The language model is not running."}}, status=503)
    finally:
        if works:
            answers -= 1


# Not with "routes" like ComfyUI's own API, which is going to be available below /api only.
server.app.router.add_get("/simple", simple)
server.app.router.add_route("*", "/chat/v1/{path:.*}", chat)
server.app.middlewares.append(before_image)
EOF
    cat > "$dir/page.html" <<'EOF'
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>AI Images</title>
<style>
:root { color-scheme: light dark; --page: light-dark(#f4f4f2, #161718); --card: light-dark(#fff, #212325);
        --line: light-dark(#c9c9c4, #46494d); --soft: light-dark(#5c5f63, #a5a9ae); --blue: #0068b5; --red: light-dark(#b3261e, #ff8a80); }
* { box-sizing: border-box; }
[hidden] { display: none !important; }
body { margin: 0; background: var(--page); font: 17px/1.5 system-ui, sans-serif; }
main { max-width: 720px; margin: 0 auto; padding: 24px 16px 64px; }
h1 { font-size: 26px; margin: 0 0 16px; }
form, article { background: var(--card); border: 1px solid var(--line); border-radius: 14px; padding: 16px; margin-bottom: 20px; }
#drop { display: grid; place-items: center; min-height: 170px; padding: 12px; text-align: center; cursor: pointer;
        border: 2px dashed var(--line); border-radius: 10px; color: var(--soft); }
#drop.over, #drop:focus-within { border-color: var(--blue); }
#drop b { display: block; color: CanvasText; font-size: 19px; }
#drop input { position: absolute; opacity: 0; width: 1px; height: 1px; }
img, video { display: block; max-width: 100%; border-radius: 8px; }
#preview { max-height: 380px; }
textarea { width: 100%; margin: 12px 0; padding: 12px; font: inherit; color: inherit; background: var(--page);
           border: 1px solid var(--line); border-radius: 10px; resize: vertical; }
button, a.button { display: inline-block; padding: 10px 16px; font: inherit; color: inherit; background: none; text-decoration: none;
                   border: 1px solid var(--line); border-radius: 10px; cursor: pointer; }
#go { width: 100%; padding: 14px; font-weight: 600; color: #fff; background: var(--blue); border-color: var(--blue); }
#remove { margin-top: 10px; }
progress { width: 100%; margin-top: 14px; accent-color: var(--blue); }
#message { margin: 6px 0 0; color: var(--soft); }
#message.error { color: var(--red); }
article p { margin: 12px 0; overflow-wrap: anywhere; }
article p.hint { margin-bottom: 0; color: var(--soft); font-size: 15px; }
</style>
</head>
<body>
<main>
<h1 data-text="title"></h1>
<form id="form">
  <label id="drop">
    <input type="file" id="file" accept="image/*">
    <span id="empty"><b data-text="drop"></b><span data-text="optional"></span></span>
    <img id="preview" alt="" hidden>
  </label>
  <button type="button" id="remove" data-text="remove" hidden></button>
  <textarea id="prompt" rows="3" required></textarea>
  <button id="go"></button>
  <progress id="bar" hidden></progress>
  <p id="message" role="status"></p>
</form>
<div id="results"></div>
</main>
<script>
const german = {
  title: 'KI-Bilder', drop: 'Bild hierher ziehen oder klicken', optional: 'Ohne Bild wird ein neues erzeugt',
  remove: 'Bild entfernen', edit: 'Was soll ge\u00e4ndert werden? Zum Beispiel: Mach den Hintergrund zu einem Strand',
  create: 'Was soll auf dem Bild sein? Zum Beispiel: Ein Fuchs im Schnee, Foto', go: 'Los', cancel: 'Abbrechen',
  prepare: 'Wird vorbereitet \u2026 (beim ersten Bild dauert das l\u00e4nger)', step: 'Schritt', finish: 'Fast fertig \u2026',
  save: 'Speichern', more: 'Weiter bearbeiten', cancelled: 'Abgebrochen.', unreadable: 'Diese Datei ist kein Bild, das der Browser lesen kann.',
  film: 'Video daraus machen', move: 'Was soll sich bewegen? Zum Beispiel: Schnee f\u00e4llt, das Rentier trinkt aus der Tasse',
  prepareFilm: 'Video wird vorbereitet \u2026 (das dauert einige Minuten)', noFilm: 'Videos gibt es nur aus Bildern, die hier ohne Foto erzeugt wurden.',
  offline: 'Der Server antwortet nicht. L\u00e4uft die VM?', failed: 'Das hat nicht geklappt: '
};
const english = {
  title: 'AI Images', drop: 'Drop an image here or click', optional: 'Without an image, a new one is created',
  remove: 'Remove image', edit: 'What should change? For example: Turn the background into a beach',
  create: 'What should be in the image? For example: A fox in the snow, photo', go: 'Go', cancel: 'Cancel',
  prepare: 'Getting ready \u2026 (the first image takes longer)', step: 'Step', finish: 'Almost done \u2026',
  save: 'Save', more: 'Keep editing', cancelled: 'Cancelled.', unreadable: 'This file is not an image the browser can read.',
  film: 'Make a video', move: 'What should move? For example: Snow is falling, the reindeer drinks from the cup',
  prepareFilm: 'Getting the video ready \u2026 (this takes a few minutes)', noFilm: 'Videos can only be made from images that were created here without a photo.',
  offline: 'The server does not answer. Is the VM running?', failed: 'That did not work: '
};
const isGerman = navigator.language.startsWith('de'), text = isGerman ? german : english;
const $ = id => document.getElementById(id);
const videoModel = 'Wan2_2-TI2V-5B-Turbo_fp16.safetensors';
const client = 'simple-' + Math.random().toString(36).slice(2);
let picture = null, job = null;       // picture: { blob, width, height, created } or null; job: ID of the running image or null
let filming = false, canFilm = false; // filming: the next result is a video of the picture; canFilm: the video model is there

document.documentElement.lang = isGerman ? 'de' : 'en';
document.title = text.title;
for (const element of document.querySelectorAll('[data-text]')) element.textContent = text[element.dataset.text];

// The model works best at about one megapixel, with sides that are multiples of 16.
// "created" tells the images made here from photos, which are not turned into videos.
async function setPicture(file, created = false, film = false) {
  if (!file) return;
  const image = new Image(), url = URL.createObjectURL(file);
  try {
    image.src = url;
    await image.decode();
    const scale = Math.sqrt(1024 * 1024 / (image.naturalWidth * image.naturalHeight));
    const canvas = document.createElement('canvas');
    canvas.width = Math.max(1, Math.round(image.naturalWidth * scale / 16)) * 16;
    canvas.height = Math.max(1, Math.round(image.naturalHeight * scale / 16)) * 16;
    const context = canvas.getContext('2d');
    context.imageSmoothingQuality = 'high';
    context.fillStyle = '#fff';       // instead of transparent areas
    context.fillRect(0, 0, canvas.width, canvas.height);
    context.drawImage(image, 0, 0, canvas.width, canvas.height);
    const blob = await new Promise(done => canvas.toBlob(done, 'image/png'));
    picture = { blob, width: canvas.width, height: canvas.height, created };
    filming = film && created;
    say('');
  } catch {
    say(text.unreadable, true);
  } finally {
    URL.revokeObjectURL(url);
  }
  showPicture();
}

function showPicture() {
  URL.revokeObjectURL($('preview').src);
  $('preview').hidden = $('remove').hidden = !picture;
  $('empty').hidden = !!picture;
  if (picture) $('preview').src = URL.createObjectURL(picture.blob); else $('preview').removeAttribute('src');
  $('prompt').placeholder = filming ? text.move : picture ? text.edit : text.create;
}

function say(message, isError = false) {
  $('message').textContent = message;
  $('message').className = isError ? 'error' : '';
}

function setBusy(busy) {
  $('bar').hidden = !busy;
  $('bar').removeAttribute('value');
  $('go').textContent = busy ? text.cancel : text.go;
}

async function api(path, options) {
  let answer;
  try { answer = await fetch(path, options); } catch { throw new Error(text.offline); }
  const data = await answer.json().catch(() => ({}));
  if (!answer.ok) throw new Error(text.failed + (data.error?.message || data.error || answer.status));
  return data;
}

const post = (path, data) => api(path, { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(data) });

// ComfyUI's own template "FLUX.2 [Klein] 4B Distilled", with or without an input image.
function workflow(prompt, image) {
  const width = picture?.width || 1024, height = picture?.height || 1024;
  const nodes = {
    model: { class_type: 'UNETLoader', inputs: { unet_name: 'flux-2-klein-4b-fp8.safetensors', weight_dtype: 'default' } },
    clip: { class_type: 'CLIPLoader', inputs: { clip_name: 'qwen_3_4b.safetensors', type: 'flux2', device: 'default' } },
    vae: { class_type: 'VAELoader', inputs: { vae_name: 'flux2-vae.safetensors' } },
    positive: { class_type: 'CLIPTextEncode', inputs: { clip: ['clip', 0], text: prompt } },
    negative: { class_type: 'ConditioningZeroOut', inputs: { conditioning: ['positive', 0] } },
    guider: { class_type: 'CFGGuider', inputs: { model: ['model', 0], positive: ['positive', 0], negative: ['negative', 0], cfg: 1 } },
    noise: { class_type: 'RandomNoise', inputs: { noise_seed: Math.floor(Math.random() * Number.MAX_SAFE_INTEGER) } },
    sampler: { class_type: 'KSamplerSelect', inputs: { sampler_name: 'euler' } },
    steps: { class_type: 'Flux2Scheduler', inputs: { steps: 4, width, height } },
    latent: { class_type: 'EmptyFlux2LatentImage', inputs: { width, height, batch_size: 1 } },
    sample: { class_type: 'SamplerCustomAdvanced', inputs: { noise: ['noise', 0], guider: ['guider', 0], sampler: ['sampler', 0],
                                                             sigmas: ['steps', 0], latent_image: ['latent', 0] } },
    decode: { class_type: 'VAEDecode', inputs: { samples: ['sample', 0], vae: ['vae', 0] } },
    save: { class_type: 'SaveImage', inputs: { images: ['decode', 0], filename_prefix: 'simple/image' } }
  };
  if (image) {
    nodes.image = { class_type: 'LoadImage', inputs: { image } };
    nodes.encode = { class_type: 'VAEEncode', inputs: { pixels: ['image', 0], vae: ['vae', 0] } };
    nodes.keep = { class_type: 'ReferenceLatent', inputs: { conditioning: ['positive', 0], latent: ['encode', 0] } };
    nodes.keepNot = { class_type: 'ReferenceLatent', inputs: { conditioning: ['negative', 0], latent: ['encode', 0] } };
    nodes.guider.inputs.positive = ['keep', 0];
    nodes.guider.inputs.negative = ['keepNot', 0];
  }
  return nodes;
}

// ComfyUI's own template "Wan 2.2 5B Video Generation" with the distilled model: 4 steps instead of 20, 5 seconds.
function videoWorkflow(prompt, image) {
  const scale = Math.sqrt(1280 * 704 / (picture.width * picture.height));
  const width = Math.round(picture.width * scale / 32) * 32, height = Math.round(picture.height * scale / 32) * 32;
  return {
    model: { class_type: 'UNETLoader', inputs: { unet_name: videoModel, weight_dtype: 'default' } },
    shift: { class_type: 'ModelSamplingSD3', inputs: { model: ['model', 0], shift: 5 } },
    clip: { class_type: 'CLIPLoader', inputs: { clip_name: 'umt5_xxl_fp8_e4m3fn_scaled.safetensors', type: 'wan', device: 'default' } },
    vae: { class_type: 'VAELoader', inputs: { vae_name: 'wan2.2_vae.safetensors' } },
    image: { class_type: 'LoadImage', inputs: { image } },
    positive: { class_type: 'CLIPTextEncode', inputs: { clip: ['clip', 0], text: prompt } },
    negative: { class_type: 'ConditioningZeroOut', inputs: { conditioning: ['positive', 0] } },
    latent: { class_type: 'Wan22ImageToVideoLatent', inputs: { vae: ['vae', 0], width, height, length: 121, batch_size: 1,
                                                               start_image: ['image', 0] } },
    sample: { class_type: 'KSampler', inputs: { model: ['shift', 0], positive: ['positive', 0], negative: ['negative', 0],
                                                latent_image: ['latent', 0], seed: Math.floor(Math.random() * Number.MAX_SAFE_INTEGER),
                                                steps: 4, cfg: 1, sampler_name: 'lcm', scheduler: 'simple', denoise: 1 } },
    // In tiles, because the whole video at once would not fit into the memory of the card.
    decode: { class_type: 'VAEDecodeTiled', inputs: { samples: ['sample', 0], vae: ['vae', 0], tile_size: 512, overlap: 128,
                                                      temporal_size: 64, temporal_overlap: 8 } },
    video: { class_type: 'CreateVideo', inputs: { images: ['decode', 0], fps: 24 } },
    save: { class_type: 'SaveVideo', inputs: { video: ['video', 0], filename_prefix: 'simple/video', format: 'auto', codec: 'auto' } }
  };
}

async function run(prompt) {
  let image = null;
  if (picture) {
    const data = new FormData();
    data.append('image', picture.blob, client + '.png');
    data.append('subfolder', 'simple');
    data.append('overwrite', 'true');
    const saved = await api('/api/upload/image', { method: 'POST', body: data });
    image = saved.subfolder + '/' + saved.name;
  }
  job = (await post('/api/prompt', { prompt: (filming ? videoWorkflow : workflow)(prompt, image), client_id: client })).prompt_id;
  for (;;) {
    await new Promise(done => setTimeout(done, 1000));
    const queue = await api('/api/queue'), result = (await api('/api/history/' + job))[job];
    if (!result) {
      if ([...queue.queue_running, ...queue.queue_pending].some(entry => entry[1] === job)) continue;
      return null;                    // taken off the queue, or ComfyUI was restarted
    }
    const problem = result.status?.messages?.find(([kind]) => kind === 'execution_error' || kind === 'execution_interrupted');
    if (problem?.[0] === 'execution_interrupted') return null;
    if (problem) throw new Error(text.failed + problem[1].exception_message);
    const { filename, subfolder, type } = result.outputs.save.images[0];
    return '/api/view?' + new URLSearchParams({ filename, subfolder, type });
  }
}

function button(label, onclick) {
  const element = document.createElement('button');
  element.textContent = label;
  element.onclick = onclick;
  return element;
}

// kind: 'video', 'created' (image made without a photo) or 'photo' (edited photo)
function showResult(url, prompt, kind) {
  const article = document.createElement('article'), title = document.createElement('p'), save = document.createElement('a');
  const result = document.createElement(kind === 'video' ? 'video' : 'img');
  const use = async film => {
    await setPicture(await (await fetch(url)).blob(), kind === 'created', film);
    $('prompt').value = '';
    $('prompt').focus();
    scrollTo({ top: 0, behavior: 'smooth' });
  };
  result.src = save.href = url;
  title.textContent = prompt;
  save.className = 'button';
  save.download = kind === 'video' ? 'ai-video.mp4' : 'ai-image.png';
  save.textContent = text.save;
  article.append(result, title, save);
  if (kind === 'video') {
    Object.assign(result, { controls: true, loop: true, muted: true, autoplay: true });
  } else {
    result.alt = prompt;
    article.append(' ', button(text.more, () => use(false)));
    if (canFilm && kind === 'created') article.append(' ', button(text.film, () => use(true)));
    if (canFilm && kind === 'photo') {
      const hint = document.createElement('p');
      hint.className = 'hint';
      hint.textContent = text.noFilm;
      article.append(hint);
    }
  }
  $('results').prepend(article);
}

// Only shows the progress. Whether the image is done is asked separately, so a lost connection does no harm.
function listen() {
  const socket = new WebSocket(`${location.protocol === 'https:' ? 'wss' : 'ws'}://${location.host}/api/ws?clientId=${client}`);
  socket.onmessage = ({ data }) => {
    if (typeof data !== 'string' || !job) return;
    const event = JSON.parse(data);
    if (event.type !== 'progress' || event.data.prompt_id !== job || event.data.node !== 'sample') return;
    const { value, max } = event.data;
    $('bar').max = max;
    $('bar').value = value;
    say(value < max ? `${text.step} ${value + 1}/${max}` : text.finish);
  };
  socket.onclose = () => setTimeout(listen, 3000);
}

let busy = false;
$('form').onsubmit = async event => {
  event.preventDefault();
  if (busy) {
    if (job) {
      post('/api/queue', { delete: [job] }).catch(() => {});
      post('/api/interrupt', { prompt_id: job }).catch(() => {});
    }
    return;
  }
  const prompt = $('prompt').value.trim();
  if (!prompt) return;
  const kind = filming ? 'video' : !picture || picture.created ? 'created' : 'photo';
  setBusy(busy = true);
  say(filming ? text.prepareFilm : text.prepare);
  try {
    const url = await run(prompt);
    say(url ? '' : text.cancelled);
    if (url) showResult(url, prompt, kind);
  } catch (error) {
    say(error.message, true);
  }
  job = null;
  setBusy(busy = false);
};
$('prompt').onkeydown = event => {
  if (event.key !== 'Enter' || event.shiftKey || event.isComposing) return;
  event.preventDefault();
  if (!busy) $('form').requestSubmit();
};
$('file').onchange = () => { setPicture($('file').files[0]); $('file').value = ''; };
$('remove').onclick = () => { picture = null; filming = false; showPicture(); };
document.onpaste = event => {
  const file = [...event.clipboardData.files].find(f => f.type.startsWith('image/'));
  if (file) { event.preventDefault(); setPicture(file); }
};
document.ondragover = event => { event.preventDefault(); $('drop').classList.add('over'); };
document.ondragleave = () => $('drop').classList.remove('over');
document.ondrop = event => { event.preventDefault(); $('drop').classList.remove('over'); setPicture(event.dataTransfer.files[0]); };

showPicture();
setBusy(false);
listen();
api('/api/models/diffusion_models').then(files => { canFilm = files.includes(videoModel); }).catch(() => {});
</script>
</body>
</html>
EOF
}

start_comfyui() {
    status "5/7 Starting ComfyUI"
    systemctl restart comfyui   # not enabled on its own: at boot it has to wait for the checks above
    for _ in $(seq 120); do
        curl -fsS -o /dev/null http://127.0.0.1:8188/simple 2>/dev/null && break
        sleep 2
    done
    curl -fsS -o /dev/null http://127.0.0.1:8188/simple || fail "ComfyUI does not start (details: sudo journalctl -u comfyui)"
}

# The AI chat: Open WebUI in the browser, llama.cpp with Gemma 4 (Apache 2.0 license) on the GPU.
install_chat() {
    local done="$DONE/chat-$LLAMA_VERSION-$WEBUI_VERSION" archive=llama-$LLAMA_VERSION-bin-ubuntu-sycl-fp16-x64.tar.gz
    local gemma=unsloth/gemma-4-26B-A4B-it-GGUF/resolve/c099eb48e663fd284577b04978a94ffccb261841
    local label="6/7 Downloading the language model (14 GB)" address answer speed
    if [ ! -e "$done" ]; then
        status "6/7 Installing the AI chat"
        runuser -u "$APP_USER" -- env HOME="/home/$APP_USER" CHAT="$CHAT" ARCHIVE="$archive" SHA256="$LLAMA_SHA256" \
            LLAMA_VERSION="$LLAMA_VERSION" WEBUI_VERSION="$WEBUI_VERSION" bash -euo pipefail <<'EOF' ||
export PIP_DISABLE_PIP_VERSION_CHECK=1 PIP_NO_CACHE_DIR=1 PIP_PROGRESS_BAR=off PIP_RETRIES=10
mkdir -p "$CHAT/model" "$CHAT/data"
cd "$CHAT"
curl -fsSL --retry 10 --retry-all-errors -o llama.tar.gz \
    "https://github.com/ggml-org/llama.cpp/releases/download/$LLAMA_VERSION/$ARCHIVE"
echo "$SHA256  llama.tar.gz" | sha256sum -c --quiet
rm -rf llama
mkdir llama
tar -xzf llama.tar.gz -C llama --strip-components=1
rm llama.tar.gz
# Intel's libraries in the version this llama.cpp was built with.
python3 -m venv runtime
runtime/bin/pip install --no-deps \
    intel-cmplr-lib-rt==2026.2.1 intel-cmplr-lib-ur==2026.2.1 intel-openmp==2026.2.1 \
    intel-sycl-rt==2026.2.1 mkl==2026.2.2 onednn==2026.1.2 onemkl-sycl-blas==2026.2.2 \
    tbb==2023.3.0 tcmlib==1.7.0 umf==1.3.0
python3 -m venv webui
webui/bin/pip install torch --index-url https://download.pytorch.org/whl/cpu    # the default one brings CUDA along
webui/bin/pip install "open-webui==$WEBUI_VERSION"
EOF
            fail "The programs could not be installed (details: sudo journalctl -u ai-server-setup)"
    fi
    download_model "$label" "$CHAT/model/gemma-4-26B-A4B-it-UD-Q3_K_M.gguf" \
        811882f6df81c8ea204a5d382f196d6bd601245091786912d4c70df41cdfa052 "$gemma/gemma-4-26B-A4B-it-UD-Q3_K_M.gguf"
    download_model "$label" "$CHAT/model/mmproj-F16.gguf" \
        418a6d8723067cd712235facbbc5cba6c8fbbd413fc1292d2aace5a027d5a42f "$gemma/mmproj-F16.gguf"

    status "6/7 Starting the AI chat"
    # Reading images is left to the CPU, so that the model itself fits into 16 GB.
    cat > "$CHAT/models.ini" <<EOF
version = 1

[$CHAT_MODEL]
model = $CHAT/model/gemma-4-26B-A4B-it-UD-Q3_K_M.gguf
mmproj = $CHAT/model/mmproj-F16.gguf
no-mmproj-offload = true
ctx-size = 16384
parallel = 1
cache-ram = 1024
reasoning = off
EOF
    cat > /etc/systemd/system/llama.service <<EOF
[Unit]
Description=llama.cpp, the language model of the AI chat

[Service]
User=$APP_USER
WorkingDirectory=$CHAT
Environment=LD_LIBRARY_PATH=$CHAT/runtime/lib ONEAPI_DEVICE_SELECTOR=level_zero:gpu
ExecStart=$CHAT/llama/llama-server --host 127.0.0.1 --port 8081 --models-preset $CHAT/models.ini --models-max 1 --no-ui
Restart=on-failure
RestartSec=10
EOF
    # No login, so only the page itself may use Open WebUI, not other websites in the same browser.
    # Its built-in tools would add about 10,000 tokens to every question.
    address=$(hostname -I | cut -d ' ' -f 1)
    cat > /etc/systemd/system/open-webui.service <<EOF
[Unit]
Description=Open WebUI, the page of the AI chat

[Service]
User=$APP_USER
WorkingDirectory=$CHAT/data
Environment=DATA_DIR=$CHAT/data WEBUI_AUTH=False ENABLE_OLLAMA_API=False ENABLE_EVALUATION_ARENA_MODELS=False
Environment=OPENAI_API_BASE_URL=http://127.0.0.1:8188/chat/v1 OPENAI_API_KEY=none
Environment=ENABLE_VERSION_UPDATE_CHECK=False ANONYMIZED_TELEMETRY=False
Environment=ENABLE_TAGS_GENERATION=False ENABLE_FOLLOW_UP_GENERATION=False
Environment='DEFAULT_MODEL_METADATA={"capabilities":{"builtin_tools":false}}'
Environment=CORS_ALLOW_ORIGIN=http://$(hostname).mshome.net:8080;http://$(hostname):8080;http://$address:8080
ExecStart=$CHAT/webui/bin/open-webui serve --host 0.0.0.0 --port 8080
Restart=on-failure
RestartSec=10
EOF
    systemctl daemon-reload
    systemctl restart llama open-webui

    if [ ! -e "$done" ]; then
        status "6/7 Testing the language model on the GPU"
        for _ in $(seq 30); do
            curl -fsS -o /dev/null http://127.0.0.1:8081/health 2>/dev/null && break
            sleep 2
        done
        answer=$(curl -sS --max-time 900 http://127.0.0.1:8188/chat/v1/chat/completions -d "{\"model\": \"$CHAT_MODEL\",
            \"max_tokens\": 120, \"messages\": [{\"role\": \"user\", \"content\": \"Describe the capital of France.\"}]}") ||
            fail "The language model does not answer (details: sudo journalctl -u llama)"
        [[ $answer == *Paris* ]] ||
            fail "The language model gives no useful answer (details: sudo journalctl -u llama): ${answer:0:200}"
        speed=$(python3 -c 'import json, sys; print(round(json.load(sys.stdin)["timings"]["predicted_per_second"]))' <<< "$answer")
        echo "The language model writes $speed tokens per second"
        touch "$done"
    fi
    for _ in $(seq 150); do
        curl -fsS -o /dev/null http://127.0.0.1:8080/health 2>/dev/null && return 0
        sleep 2
    done
    fail "Open WebUI does not start (details: sudo journalctl -u open-webui)"
}

# "Make a video" on the simple page: the distilled version of Wan 2.2 5B (Apache 2.0 license), the largest one that fits
# into 16 GB as a whole. The page offers it as soon as the model itself is there, so that one comes last.
install_video() {
    local models=$COMFYUI/models label="7/7 Downloading the video model (18 GB)"
    download_model "$label" "$models/vae/wan2.2_vae.safetensors" \
        e40321bd36b9709991dae2530eb4ac303dd168276980d3e9bc4b6e2b75fed156 \
        Comfy-Org/Wan_2.2_ComfyUI_Repackaged/resolve/5df3a4a3ed0628002308022198249dbbbd045d09/split_files/vae/wan2.2_vae.safetensors
    download_model "$label" "$models/text_encoders/umt5_xxl_fp8_e4m3fn_scaled.safetensors" \
        c3355d30191f1f066b26d93fba017ae9809dce6c627dda5f6a66eaa651204f68 \
        Comfy-Org/Wan_2.1_ComfyUI_repackaged/resolve/ddc3310a3aea914622253a6ef0f14b114ef62f3d/split_files/text_encoders/umt5_xxl_fp8_e4m3fn_scaled.safetensors
    download_model "$label" "$models/diffusion_models/Wan2_2-TI2V-5B-Turbo_fp16.safetensors" \
        fa70f4f760bd97ed435e2a8206f0b459192d9955cd60414e2815ed0c5d147f16 \
        Kijai/WanVideo_comfy/resolve/8260d429d19fd7a72304cad059160b95d843913f/Wan22-Turbo/Wan2_2-TI2V-5B-Turbo_fp16.safetensors
}

# The images work without the chat and the videos, so a problem with one of these must not stop the server.
MISSING=
optional() {
    local name=$1 problem=/run/ai-server/problem
    rm -f "$problem"
    set +e
    trap - ERR
    (
        set -Ee
        fail() { trap - ERR; echo "$*" > "$problem"; exit 1; }
        trap 'unexpected "$LINENO" "$BASH_COMMAND"' ERR
        "$2"
    )
    set -e
    trap 'unexpected "$LINENO" "$BASH_COMMAND"' ERR
    [ ! -e "$problem" ] || MISSING+=" (without $name: $(cat "$problem"))"
}

# Finish a package installation that was cut off, for example because the PC was switched off. Another one may be running.
for _ in $(seq 30); do
    dpkg --configure -a && break
    sleep 10
done
install_kernel
install_gpu_runtime
add_swap
install_comfyui
test_gpu
install_simple_page
start_comfyui
optional "the AI chat" install_chat
[[ $MISSING != *"the AI chat"* ]] || systemctl stop llama open-webui 2>/dev/null || true
optional "videos" install_video
status "READY: $GPU$MISSING"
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

# Runs a command in the VM with $Text as its input and returns the first line of the output.
function Invoke-Guest([string] $Address, [string] $KeyFile, [string] $Command, [string] $Text) {
    $ErrorActionPreference = 'SilentlyContinue'     # Windows PowerShell treats any message from ssh as an error
    # ServerAlive: without it, ssh waits forever if the VM restarts at just this moment.
    $Text | ssh.exe -i $KeyFile -o BatchMode=yes -o ConnectTimeout=5 -o ServerAliveInterval=5 -o ServerAliveCountMax=3 `
        -o StrictHostKeyChecking=no -o UserKnownHostsFile=NUL -o LogLevel=ERROR "ai@$Address" $Command 2>$null |
        Select-Object -First 1
}

# Brings the Ubuntu part of an existing VM up to date with this script.
function Update-GuestSetup([string] $VMName, [string] $KeyFile) {
    Write-Step 'Updating the setup inside the VM'
    $script = (Get-GuestSetupScript) -replace "`r" -replace '\s*$', "`n"
    $bytes = [Text.Encoding]::UTF8.GetBytes($script)
    $hash = [BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash($bytes)).Replace('-', '').ToLower()
    # The checksum also keeps out an incomplete transfer. "Restart" because the old version may already be running.
    $command = "base64 -di > /tmp/setup && echo '$hash  /tmp/setup' | sha256sum -c --quiet && " +
        'sudo install -m 755 /tmp/setup /usr/local/sbin/ai-server-setup && sudo rm -f /run/ai-server/status && ' +
        'sudo systemctl restart --no-block ai-server-setup && echo updated'
    $deadline = (Get-Date).AddMinutes(5)
    while ((Get-Date) -lt $deadline) {
        $address = Get-VMAddress $VMName
        if ($address -and (Invoke-Guest $address $KeyFile $command ([Convert]::ToBase64String($bytes))) -eq 'updated') { return }
        Start-Sleep -Seconds 5
    }
    throw "The VM cannot be reached with the SSH key $KeyFile. Look at its screen: vmconnect.exe localhost $VMName"
}

# Shows the progress inside the VM until it is ready and returns its address and the last status.
function Wait-AiServer([string] $VMName, [string] $KeyFile) {
    Write-Step 'Setting up Ubuntu in the VM. This takes a while; Ctrl+C is safe, the VM carries on by itself.'
    Write-Host "    To see its screen: vmconnect.exe localhost $VMName"
    $shown = ''
    $deadline = (Get-Date).AddHours(4)
    while ((Get-Date) -lt $deadline) {
        $address = Get-VMAddress $VMName
        $status = if ($address) { Invoke-Guest $address $KeyFile 'cat /run/ai-server/status' }
        if ($status -and $status -ne $shown) {
            Write-Host "    $(Get-Date -Format HH:mm)  $status"
            $shown = $status
        }
        if ($status -like 'READY*' -or $status -like 'FAILED*') { return [pscustomobject]@{ Address = $address; Status = $status } }
        Start-Sleep -Seconds 5
    }
    throw "The VM did not finish within four hours. Look at its screen: vmconnect.exe localhost $VMName"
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
        $isUpdate = [bool] (Get-VM -Name $VMName -ErrorAction SilentlyContinue)

        if ($isUpdate) {
            $disks = @(Get-VMHardDiskDrive -VMName $VMName)
            $driverDisk = ($disks | Where-Object { $_.Path -like '*\gpu-driver.vhdx' }).Path
            if (-not $driverDisk) { throw "There is already a VM called '$VMName' that was not created by this script. Choose another -VMName." }
            Write-Host "The VM '$VMName' already exists. It will be restarted and updated, with the current driver of the $($gpu.Name)."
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
            Write-Host "  Folder   $Path (needs about 100 GB, grows up to $DiskGB GB)"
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
        if ($isUpdate) { Update-GuestSetup $VMName $keyFile }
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
            # A shortcut for all users, because "as Administrator" can mean a different user.
            $shortcut = "$env:PUBLIC\Desktop\AI Images.url"
            Set-Content -LiteralPath $shortcut "[InternetShortcut]`r`nURL=http://${server}:8188/simple" -ErrorAction Continue
            Write-Host "Done, the AI server is running on the $($result.Status -replace '^READY: ')" -ForegroundColor Green
            Write-Host "  AI Images  http://${server}:8188/simple (also on your desktop: AI Images)" -ForegroundColor Green
            if ($result.Status -notlike '*without the AI chat*') {
                Set-Content -LiteralPath "$env:PUBLIC\Desktop\AI Chat.url" "[InternetShortcut]`r`nURL=http://${server}:8080" -ErrorAction Continue
                Write-Host "  AI Chat    http://${server}:8080 (also on your desktop: AI Chat)" -ForegroundColor Green
            }
            Write-Host "  ComfyUI    http://${server}:8188"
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
