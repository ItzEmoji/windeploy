<#
.SYNOPSIS
    Installs cloudflared and GnuPG on Windows Server, creates a temporary
    GPG key pair, prints the public key, accepts the encrypted tunnel token
    and sets up cloudflared as an automatically starting Windows service.

.DESCRIPTION
    1. Install cloudflared (MSI from GitHub)
    2. Install Gpg4win (GnuPG)
    3. Generate a temporary key pair in its own isolated GNUPGHOME
    4. Show the public key (and save it as a file on the desktop)
    5. Prompt for the encrypted message containing the token
    6. Decrypt it and extract the token
    7. "cloudflared service install <token>" -> set the service to automatic,
       restart on failure, start it
    8. Delete the private key and all temporary files

    ON THE OTHER SIDE (whoever holds the token):
        gpg --import cloudflared-pubkey-<HOSTNAME>.asc
        echo -n "eyJ...TOKEN..." | gpg --armor --encrypt --trust-model always -r "cloudflared-setup@<hostname>"
        -> Paste the full output (-----BEGIN PGP MESSAGE----- ... -----END PGP MESSAGE-----)
           into this script.

.PARAMETER SkipCloudflaredInstall
    Skip the cloudflared installation (cloudflared must already be present).

.PARAMETER SkipGpgInstall
    Skip the GnuPG installation (gpg must already be present).

.NOTES
    Run as Administrator:
    powershell.exe -ExecutionPolicy Bypass -File .\Install-CloudflaredTunnel.ps1
#>

#Requires -RunAsAdministrator
[CmdletBinding()]
param(
    [switch]$SkipCloudflaredInstall,
    [switch]$SkipGpgInstall
)

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'   # makes Invoke-WebRequest much faster in PS 5.1
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$WorkDir     = Join-Path $env:TEMP ("cf-setup-" + [guid]::NewGuid().ToString('N'))
$GpgHome     = Join-Path $WorkDir 'gnupg'
$KeyUid      = "cloudflared-setup@$($env:COMPUTERNAME.ToLower())"
$ServiceName = 'Cloudflared'

New-Item -ItemType Directory -Path $WorkDir, $GpgHome -Force | Out-Null
# Empty passphrase via file (PS 5.1 drops empty strings when calling native programs)
$EmptyPass = Join-Path $WorkDir 'empty.pass'
[IO.File]::WriteAllText($EmptyPass, '')

function Write-Step([string]$Text) {
    Write-Host ""
    Write-Host "==> $Text" -ForegroundColor Cyan
}

function Find-Exe([string]$Name, [string[]]$Candidates) {
    foreach ($p in $Candidates) { if ($p -and (Test-Path $p)) { return $p } }
    $cmd = Get-Command $Name -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    return $null
}

function Get-CloudflaredPath {
    Find-Exe 'cloudflared.exe' @(
        "${env:ProgramFiles(x86)}\cloudflared\cloudflared.exe",
        "$env:ProgramFiles\cloudflared\cloudflared.exe"
    )
}

function Get-GpgPath {
    Find-Exe 'gpg.exe' @(
        "$env:ProgramFiles\GnuPG\bin\gpg.exe",
        "${env:ProgramFiles(x86)}\GnuPG\bin\gpg.exe"
    )
}

function Invoke-Gpg {
    # Runs gpg against the isolated home directory and checks the exit code
    param([string[]]$GpgArgs)
    $all = @('--homedir', $GpgHome, '--batch', '--yes', '--quiet') + $GpgArgs
    $old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    $out = & $script:Gpg @all 2>$null
    $code = $LASTEXITCODE
    $ErrorActionPreference = $old
    if ($code -ne 0) { throw "gpg $($GpgArgs -join ' ') failed (exit code $code)." }
    return $out
}

try {
    # ------------------------------------------------------------------ 1
    Write-Step "Installing cloudflared"
    $Cloudflared = Get-CloudflaredPath
    if ($Cloudflared -or $SkipCloudflaredInstall) {
        Write-Host "cloudflared already present: $Cloudflared"
    } else {
        $arch = if ([Environment]::Is64BitOperatingSystem) { 'amd64' } else { '386' }
        $msiUrl  = "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-windows-$arch.msi"
        $msiPath = Join-Path $WorkDir 'cloudflared.msi'
        Write-Host "Downloading $msiUrl ..."
        Invoke-WebRequest -Uri $msiUrl -OutFile $msiPath -UseBasicParsing
        $p = Start-Process msiexec.exe -ArgumentList "/i `"$msiPath`" /qn /norestart" -Wait -PassThru
        if ($p.ExitCode -notin 0, 3010) { throw "cloudflared MSI failed (exit code $($p.ExitCode))." }
        $Cloudflared = Get-CloudflaredPath
        if (-not $Cloudflared) { throw "cloudflared.exe not found after installation." }
    }
    & $Cloudflared --version

    # ------------------------------------------------------------------ 2
    Write-Step "Installing GnuPG (Gpg4win)"
    $script:Gpg = Get-GpgPath
    if ($script:Gpg -or $SkipGpgInstall) {
        Write-Host "gpg already present: $script:Gpg"
    } else {
        $installed = $false
        # Option A: winget (available on newer servers)
        if (Get-Command winget.exe -ErrorAction SilentlyContinue) {
            Write-Host "Installing via winget ..."
            & winget.exe install --id GnuPG.Gpg4win -e --silent --accept-package-agreements --accept-source-agreements --scope machine
            $installed = [bool](Get-GpgPath)
        }
        # Option B: look up the current version on gpg4win.org and download it directly
        if (-not $installed) {
            Write-Host "Looking up the current Gpg4win version ..."
            $page = (Invoke-WebRequest -Uri 'https://www.gpg4win.org/thanks-for-download.html' -UseBasicParsing).Content
            $m = [regex]::Match($page, 'gpg4win-(\d+\.\d+\.\d+)\.exe')
            if (-not $m.Success) { throw "Could not determine the current Gpg4win version." }
            $exeName = "gpg4win-$($m.Groups[1].Value).exe"
            $exePath = Join-Path $WorkDir $exeName
            Write-Host "Downloading https://files.gpg4win.org/$exeName ..."
            Invoke-WebRequest -Uri "https://files.gpg4win.org/$exeName" -OutFile $exePath -UseBasicParsing
            $p = Start-Process $exePath -ArgumentList '/S' -Wait -PassThru
            if ($p.ExitCode -ne 0) { throw "Gpg4win installer failed (exit code $($p.ExitCode))." }
        }
        $script:Gpg = Get-GpgPath
        if (-not $script:Gpg) { throw "gpg.exe not found after installation." }
    }
    & $script:Gpg --version | Select-Object -First 1

    # ------------------------------------------------------------------ 3
    Write-Step "Generating temporary key pair ($KeyUid)"
    # No passphrase, valid for 1 day - the key is deleted at the end anyway.
    Invoke-Gpg @('--pinentry-mode','loopback','--passphrase-file',$EmptyPass,'--quick-gen-key',$KeyUid,'default','default','1d') | Out-Null

    # ------------------------------------------------------------------ 4
    Write-Step "Public key"
    $pubKey = (Invoke-Gpg @('--armor','--export',$KeyUid)) -join "`r`n"
    $fpr    = (Invoke-Gpg @('--with-colons','--fingerprint',$KeyUid) |
               Where-Object { $_ -like 'fpr:*' } | Select-Object -First 1).Split(':')[9]

    $pubFile = Join-Path ([Environment]::GetFolderPath('Desktop')) "cloudflared-pubkey-$env:COMPUTERNAME.asc"
    Set-Content -Path $pubFile -Value $pubKey -Encoding ASCII

    Write-Host ""
    Write-Host $pubKey -ForegroundColor Yellow
    Write-Host ""
    Write-Host "Fingerprint : $fpr"
    Write-Host "Saved to    : $pubFile"
    Write-Host ""
    Write-Host "How the other side encrypts the token:" -ForegroundColor Green
    Write-Host "  gpg --import cloudflared-pubkey-$env:COMPUTERNAME.asc"
    Write-Host "  echo -n `"<TOKEN>`" | gpg --armor --encrypt --trust-model always -r `"$KeyUid`""

    # ------------------------------------------------------------------ 5
    Write-Step "Paste the encrypted message"
    Write-Host "Paste the complete block (including -----BEGIN/END PGP MESSAGE-----)."
    Write-Host "Input ends automatically after the END line."
    $lines = New-Object System.Collections.Generic.List[string]
    do {
        $line = Read-Host
        $lines.Add($line)
    } until ($line -match '-----END PGP MESSAGE-----')

    $encFile = Join-Path $WorkDir 'token.asc'
    $decFile = Join-Path $WorkDir 'token.txt'
    Set-Content -Path $encFile -Value ($lines -join "`n") -Encoding ASCII

    # ------------------------------------------------------------------ 6
    Write-Step "Decrypting"
    Invoke-Gpg @('--pinentry-mode','loopback','--passphrase-file',$EmptyPass,'--output',$decFile,'--decrypt',$encFile) | Out-Null
    $plain = (Get-Content -Path $decFile -Raw).Trim()

    # Accepts either the bare token OR the full install command from the dashboard
    $tm = [regex]::Match($plain, 'eyJ[A-Za-z0-9+/=_-]{20,}')
    $Token = if ($tm.Success) { $tm.Value } else { ($plain -split '\s+')[-1] }
    if ([string]::IsNullOrWhiteSpace($Token) -or $Token.Length -lt 40) {
        throw "Decrypted content does not look like a tunnel token."
    }
    Write-Host "Token received ($($Token.Length) characters, starts with $($Token.Substring(0,8))...)."

    # ------------------------------------------------------------------ 7
    Write-Step "Setting up cloudflared as a service"
    if (Get-Service -Name $ServiceName -ErrorAction SilentlyContinue) {
        Write-Host "Replacing existing service ..."
        Stop-Service -Name $ServiceName -Force -ErrorAction SilentlyContinue
        & $Cloudflared service uninstall | Out-Null
        Start-Sleep -Seconds 3
    }

    & $Cloudflared service install $Token
    if ($LASTEXITCODE -ne 0) { throw "cloudflared service install failed (exit code $LASTEXITCODE)." }
    Remove-Variable Token, plain -ErrorAction SilentlyContinue

    # Automatic start, delayed so the network is guaranteed to be up
    Set-Service -Name $ServiceName -StartupType Automatic
    & sc.exe config $ServiceName start= delayed-auto | Out-Null
    # Restart automatically on failure (5s, 10s, 30s; reset the counter after 1 day)
    & sc.exe failure $ServiceName reset= 86400 actions= restart/5000/restart/10000/restart/30000 | Out-Null
    & sc.exe failureflag $ServiceName 1 | Out-Null

    if ((Get-Service $ServiceName).Status -ne 'Running') { Start-Service -Name $ServiceName }
    Start-Sleep -Seconds 5
    Get-Service -Name $ServiceName | Format-Table Name, Status, StartType -AutoSize

    Write-Host "Done. The tunnel now runs as a service and starts automatically with Windows." -ForegroundColor Green
    Write-Host "Check the status in the Cloudflare dashboard: Zero Trust > Networks > Tunnels (should be 'Healthy')."
}
finally {
    # ------------------------------------------------------------------ 8
    Write-Step "Cleaning up (private key + temporary files)"
    if ($script:Gpg) {
        $gpgconf = Join-Path (Split-Path $script:Gpg) 'gpgconf.exe'
        if (Test-Path $gpgconf) { & $gpgconf --homedir $GpgHome --kill all 2>$null | Out-Null }
    }
    Start-Sleep -Seconds 1
    Remove-Item -Path $WorkDir -Recurse -Force -ErrorAction SilentlyContinue
    if (Test-Path $WorkDir) {
        Write-Warning "Could not fully delete $WorkDir - please remove it manually."
    } else {
        Write-Host "Temporary key pair and files deleted."
    }
}
