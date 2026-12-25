# Removes everything install.ps1 has put on this PC: the VM with its disks, the SSH key and the desktop shortcut.
# Asks whether Hyper-V and WSL should go as well. Run in PowerShell as Administrator:
#
#   irm https://raw.githubusercontent.com/Phydran6/Ai-Server-with-Intel-Arc-GPU/main/uninstall.ps1 | iex
#
# Keep this file pure ASCII: Windows PowerShell 5.1 misreads anything else when the file is run from disk.
param(
    [string] $VMName = 'ai-server',
    [switch] $Yes                            # delete without asking; Hyper-V and WSL stay
)

function Write-Step([string] $Text) { Write-Host "==> $Text" -ForegroundColor Cyan }

function Test-Yes([string] $Question) {
    if ($Yes) { return $false }
    return (Read-Host "$Question Type yes to do it, or just press Enter to keep it") -in 'yes', 'y', 'ja', 'j'
}

# Windows can keep a disk file open for a moment after the VM is gone.
function Remove-DiskFile([string] $File) {
    for ($try = 0; Test-Path -LiteralPath $File; $try++) {
        try { Remove-Item -LiteralPath $File -Force } catch {
            if ($try -eq 10) { throw }
            Start-Sleep -Seconds 1
        }
    }
}

# Deletes the folder and those inside it if there are no files in it.
function Remove-EmptyFolder([string] $Folder) {
    if (-not (Test-Path -LiteralPath $Folder) -or (Split-Path $Folder -Leaf) -notin $VMName, 'AI-Server') { return }
    if (Get-ChildItem -LiteralPath $Folder -Recurse -Force -File) {
        Write-Host "    Kept because there are other files in it: $Folder"
    } else {
        Remove-Item -LiteralPath $Folder -Recurse -Force
    }
}

function Remove-AiServerVM {
    $disks = @((Get-VMHardDiskDrive -VMName $VMName).Path)
    $folder = $disks | Where-Object { $_ -like '*\gpu-driver.vhdx' } | Select-Object -First 1 | Split-Path
    if (-not $folder) { throw "The VM '$VMName' was not created by install.ps1, so it stays. Choose another -VMName." }
    # Only the files that install.ps1 creates, not disks that were added to the VM later.
    $files = 'ubuntu.vhdx', 'gpu-driver.vhdx', 'seed.vhdx' | ForEach-Object { "$folder\$_" }

    Write-Host ''
    Write-Host "This deletes the VM '$VMName' in $folder" -ForegroundColor Yellow
    Write-Host 'with everything inside: ComfyUI, all models and ALL IMAGES. Save the images you want to keep first.' -ForegroundColor Yellow
    if (-not $Yes -and (Read-Host 'Type yes to delete it, or just press Enter to cancel') -notin 'yes', 'y', 'ja', 'j') { return $false }

    Write-Step "Deleting the VM '$VMName'"
    if ((Get-VM -Name $VMName).State -notin 'Off', 'Saved') { Stop-VM -Name $VMName -TurnOff -Force }
    Remove-VM -Name $VMName -Force
    $files | ForEach-Object { Remove-DiskFile $_ }
    Remove-EmptyFolder $folder
    Remove-EmptyFolder (Split-Path $folder)
    return $true
}

function Remove-PersonalFile {
    Write-Step 'Deleting the SSH key and the desktop shortcut'
    $key = Join-Path $HOME ".ssh\$VMName"
    # install.ps1 marks its keys with the comment "ai-server".
    if ((Get-Content -LiteralPath "$key.pub" -ErrorAction SilentlyContinue) -like '* ai-server') {
        Remove-Item -LiteralPath $key, "$key.pub" -Force -ErrorAction Continue
    }
    $knownHosts = Join-Path $HOME '.ssh\known_hosts'
    if (Test-Path -LiteralPath $knownHosts) {
        $lines = @(Get-Content -LiteralPath $knownHosts)
        $others = @($lines | Where-Object { $_ -notlike "$VMName.mshome.net*" })
        if ($others.Count -lt $lines.Count) { [IO.File]::WriteAllText($knownHosts, -join ($others | ForEach-Object { "$_`n" })) }
    }
    Remove-Item -LiteralPath "$env:PUBLIC\Desktop\AI Images.url", "$env:PUBLIC\Desktop\AI Chat.url" -Force -ErrorAction SilentlyContinue
}

# Returns $true if Windows has to be restarted.
function Disable-HyperV {
    if (-not (Get-Service vmms -ErrorAction SilentlyContinue)) { return $false }
    $others = @(if (Get-Command Get-VM -ErrorAction SilentlyContinue) { Get-VM })
    if ($others) {
        Write-Host "Hyper-V stays on, because it runs other VMs: $($others.Name -join ', ')"
        return $false
    }
    Write-Host ''
    if (-not (Test-Yes 'Turn off Hyper-V too? Keep it if you used it before. WSL2 works without it.')) { return $false }
    Write-Step 'Turning off Hyper-V'
    dism.exe /Online /Disable-Feature /NoRestart /FeatureName:Microsoft-Hyper-V-All | Out-Host
    if ($LASTEXITCODE -and $LASTEXITCODE -ne 3010) { throw "Hyper-V could not be turned off (dism error $LASTEXITCODE)." }
    return $LASTEXITCODE -eq 3010
}

function Remove-Wsl {
    if (-not (Test-Path "$env:ProgramFiles\WSL\wsl.exe")) { return }
    # Never touch WSL while somebody has a Linux in it. Docker Desktop has one as well.
    if (Get-ChildItem 'Registry::HKEY_USERS\*\Software\Microsoft\Windows\CurrentVersion\Lxss\{*}' -ErrorAction SilentlyContinue) {
        Write-Host 'WSL stays, because there is a Linux installed in it.'
        return
    }
    Write-Host ''
    if (-not (Test-Yes 'Uninstall WSL too? There is no Linux installed in it.')) { return }
    Write-Step 'Uninstalling WSL'
    wsl.exe --uninstall | Out-Host
    if ($LASTEXITCODE) { Write-Host 'That did not work. You can uninstall it in Settings > Apps.' -ForegroundColor Yellow }
}

function Uninstall-AiServer {
    $ErrorActionPreference = 'Stop'
    try {
        $user = New-Object Security.Principal.WindowsPrincipal ([Security.Principal.WindowsIdentity]::GetCurrent())
        if (-not $user.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
            throw 'Please run this in PowerShell as Administrator (Win+X, then "Terminal (Administrator)").'
        }
        if ((Get-Command Get-VM -ErrorAction SilentlyContinue) -and (Get-VM -Name $VMName -ErrorAction SilentlyContinue)) {
            if (-not (Remove-AiServerVM)) {
                Write-Host 'Cancelled, nothing was deleted.'
                return
            }
        } else {
            Write-Host "There is no VM called '$VMName' (any more)."
        }
        Remove-PersonalFile
        $restart = Disable-HyperV
        Remove-Wsl
        Write-Host ''
        Write-Host 'Done, the AI server is gone.' -ForegroundColor Green
        if ($restart) { Write-Host 'Restart Windows to finish turning off Hyper-V.' -ForegroundColor Yellow }
    } catch {
        Write-Host "ERROR: $_" -ForegroundColor Red
        Write-Host $_.ScriptStackTrace -ForegroundColor DarkGray
    }
}

Uninstall-AiServer
