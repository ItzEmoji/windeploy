<#
.SYNOPSIS
    Installiert cloudflared + GnuPG auf Windows Server, erstellt ein temporäres
    GPG-Schlüsselpaar, gibt den öffentlichen Schlüssel aus, nimmt den
    verschlüsselten Tunnel-Token entgegen und richtet cloudflared als
    automatisch startenden Windows-Dienst ein.

.ABLAUF
    1. cloudflared (MSI von GitHub) installieren
    2. Gpg4win (GnuPG) installieren
    3. Temporäres Schlüsselpaar in einem eigenen, isolierten GNUPGHOME erzeugen
    4. Öffentlichen Schlüssel anzeigen (+ als Datei auf dem Desktop ablegen)
    5. Verschlüsselte Nachricht (mit dem Token) einfügen lassen
    6. Entschlüsseln, Token extrahieren
    7. "cloudflared service install <token>" -> Dienst auf Automatisch,
       Neustart bei Absturz, starten
    8. Privaten Schlüssel und alle Temp-Dateien löschen

.AUF DER ANDEREN SEITE (wer den Token hat):
    gpg --import server-pubkey.asc
    echo -n "eyJ...TOKEN..." | gpg --armor --encrypt --trust-model always -r "cloudflared-setup@<HOSTNAME>"
    -> Ausgabe (-----BEGIN PGP MESSAGE----- ... -----END PGP MESSAGE-----)
       komplett in dieses Script einfügen.

.NOTES
    Als Administrator ausführen:
    powershell.exe -ExecutionPolicy Bypass -File .\Install-CloudflaredTunnel.ps1
#>

#Requires -RunAsAdministrator
[CmdletBinding()]
param(
    [switch]$SkipCloudflaredInstall,
    [switch]$SkipGpgInstall
)

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'   # macht Invoke-WebRequest in PS 5.1 massiv schneller
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$WorkDir     = Join-Path $env:TEMP ("cf-setup-" + [guid]::NewGuid().ToString('N'))
$GpgHome     = Join-Path $WorkDir 'gnupg'
$KeyUid      = "cloudflared-setup@$($env:COMPUTERNAME.ToLower())"
$ServiceName = 'Cloudflared'

New-Item -ItemType Directory -Path $WorkDir, $GpgHome -Force | Out-Null
# Leere Passphrase über Datei (PS 5.1 verschluckt leere Strings bei nativen Aufrufen)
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
    # Ruft gpg mit isoliertem Home auf und prüft den Exit-Code
    param([string[]]$GpgArgs)
    $all = @('--homedir', $GpgHome, '--batch', '--yes', '--quiet') + $GpgArgs
    $old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    $out = & $script:Gpg @all 2>$null
    $code = $LASTEXITCODE
    $ErrorActionPreference = $old
    if ($code -ne 0) { throw "gpg $($GpgArgs -join ' ') ist fehlgeschlagen (Exit-Code $code)." }
    return $out
}

try {
    # ------------------------------------------------------------------ 1
    Write-Step "cloudflared installieren"
    $Cloudflared = Get-CloudflaredPath
    if ($Cloudflared -or $SkipCloudflaredInstall) {
        Write-Host "cloudflared bereits vorhanden: $Cloudflared"
    } else {
        $arch = if ([Environment]::Is64BitOperatingSystem) { 'amd64' } else { '386' }
        $msiUrl  = "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-windows-$arch.msi"
        $msiPath = Join-Path $WorkDir 'cloudflared.msi'
        Write-Host "Lade $msiUrl ..."
        Invoke-WebRequest -Uri $msiUrl -OutFile $msiPath -UseBasicParsing
        $p = Start-Process msiexec.exe -ArgumentList "/i `"$msiPath`" /qn /norestart" -Wait -PassThru
        if ($p.ExitCode -notin 0, 3010) { throw "cloudflared-MSI fehlgeschlagen (Exit-Code $($p.ExitCode))." }
        $Cloudflared = Get-CloudflaredPath
        if (-not $Cloudflared) { throw "cloudflared.exe nach der Installation nicht gefunden." }
    }
    & $Cloudflared --version

    # ------------------------------------------------------------------ 2
    Write-Step "GnuPG (Gpg4win) installieren"
    $script:Gpg = Get-GpgPath
    if ($script:Gpg -or $SkipGpgInstall) {
        Write-Host "gpg bereits vorhanden: $script:Gpg"
    } else {
        $installed = $false
        # Variante A: winget (auf neueren Servern vorhanden)
        if (Get-Command winget.exe -ErrorAction SilentlyContinue) {
            Write-Host "Installiere via winget ..."
            & winget.exe install --id GnuPG.Gpg4win -e --silent --accept-package-agreements --accept-source-agreements --scope machine
            $installed = [bool](Get-GpgPath)
        }
        # Variante B: Aktuelle Version von gpg4win.org ermitteln und direkt laden
        if (-not $installed) {
            Write-Host "Ermittle aktuelle Gpg4win-Version ..."
            $page = (Invoke-WebRequest -Uri 'https://www.gpg4win.org/thanks-for-download.html' -UseBasicParsing).Content
            $m = [regex]::Match($page, 'gpg4win-(\d+\.\d+\.\d+)\.exe')
            if (-not $m.Success) { throw "Konnte die aktuelle Gpg4win-Version nicht ermitteln." }
            $exeName = "gpg4win-$($m.Groups[1].Value).exe"
            $exePath = Join-Path $WorkDir $exeName
            Write-Host "Lade https://files.gpg4win.org/$exeName ..."
            Invoke-WebRequest -Uri "https://files.gpg4win.org/$exeName" -OutFile $exePath -UseBasicParsing
            $p = Start-Process $exePath -ArgumentList '/S' -Wait -PassThru
            if ($p.ExitCode -ne 0) { throw "Gpg4win-Installer fehlgeschlagen (Exit-Code $($p.ExitCode))." }
        }
        $script:Gpg = Get-GpgPath
        if (-not $script:Gpg) { throw "gpg.exe nach der Installation nicht gefunden." }
    }
    & $script:Gpg --version | Select-Object -First 1

    # ------------------------------------------------------------------ 3
    Write-Step "Temporäres Schlüsselpaar erzeugen ($KeyUid)"
    # Ohne Passphrase, gültig 1 Tag – der Schlüssel wird am Ende ohnehin gelöscht.
    Invoke-Gpg @('--pinentry-mode','loopback','--passphrase-file',$EmptyPass,'--quick-gen-key',$KeyUid,'default','default','1d') | Out-Null

    # ------------------------------------------------------------------ 4
    Write-Step "Öffentlicher Schlüssel"
    $pubKey = (Invoke-Gpg @('--armor','--export',$KeyUid)) -join "`r`n"
    $fpr    = (Invoke-Gpg @('--with-colons','--fingerprint',$KeyUid) |
               Where-Object { $_ -like 'fpr:*' } | Select-Object -First 1).Split(':')[9]

    $pubFile = Join-Path ([Environment]::GetFolderPath('Desktop')) "cloudflared-pubkey-$env:COMPUTERNAME.asc"
    Set-Content -Path $pubFile -Value $pubKey -Encoding ASCII

    Write-Host ""
    Write-Host $pubKey -ForegroundColor Yellow
    Write-Host ""
    Write-Host "Fingerprint : $fpr"
    Write-Host "Gespeichert : $pubFile"
    Write-Host ""
    Write-Host "So verschlüsselt die Gegenseite den Token:" -ForegroundColor Green
    Write-Host "  gpg --import cloudflared-pubkey-$env:COMPUTERNAME.asc"
    Write-Host "  echo -n `"<TOKEN>`" | gpg --armor --encrypt --trust-model always -r `"$KeyUid`""

    # ------------------------------------------------------------------ 5
    Write-Step "Verschlüsselte Nachricht einfügen"
    Write-Host "Füge den kompletten Block ein (inkl. -----BEGIN/END PGP MESSAGE-----)."
    Write-Host "Das Einlesen endet automatisch nach der END-Zeile."
    $lines = New-Object System.Collections.Generic.List[string]
    do {
        $line = Read-Host
        $lines.Add($line)
    } until ($line -match '-----END PGP MESSAGE-----')

    $encFile = Join-Path $WorkDir 'token.asc'
    $decFile = Join-Path $WorkDir 'token.txt'
    Set-Content -Path $encFile -Value ($lines -join "`n") -Encoding ASCII

    # ------------------------------------------------------------------ 6
    Write-Step "Entschlüsseln"
    Invoke-Gpg @('--pinentry-mode','loopback','--passphrase-file',$EmptyPass,'--output',$decFile,'--decrypt',$encFile) | Out-Null
    $plain = (Get-Content -Path $decFile -Raw).Trim()

    # Akzeptiert nur den Token ODER den ganzen Befehl aus dem Dashboard
    $tm = [regex]::Match($plain, 'eyJ[A-Za-z0-9+/=_-]{20,}')
    $Token = if ($tm.Success) { $tm.Value } else { ($plain -split '\s+')[-1] }
    if ([string]::IsNullOrWhiteSpace($Token) -or $Token.Length -lt 40) {
        throw "Entschlüsselter Inhalt sieht nicht nach einem Tunnel-Token aus."
    }
    Write-Host "Token erhalten ($($Token.Length) Zeichen, beginnt mit $($Token.Substring(0,8))...)."

    # ------------------------------------------------------------------ 7
    Write-Step "cloudflared als Dienst einrichten"
    if (Get-Service -Name $ServiceName -ErrorAction SilentlyContinue) {
        Write-Host "Vorhandener Dienst wird ersetzt ..."
        Stop-Service -Name $ServiceName -Force -ErrorAction SilentlyContinue
        & $Cloudflared service uninstall | Out-Null
        Start-Sleep -Seconds 3
    }

    & $Cloudflared service install $Token
    if ($LASTEXITCODE -ne 0) { throw "cloudflared service install fehlgeschlagen (Exit-Code $LASTEXITCODE)." }
    Remove-Variable Token, plain -ErrorAction SilentlyContinue

    # Automatischer Start + verzögerter Start (Netzwerk ist dann sicher oben)
    Set-Service -Name $ServiceName -StartupType Automatic
    & sc.exe config $ServiceName start= delayed-auto | Out-Null
    # Bei Absturz automatisch neu starten (5s, 10s, 30s; Zähler nach 1 Tag zurücksetzen)
    & sc.exe failure $ServiceName reset= 86400 actions= restart/5000/restart/10000/restart/30000 | Out-Null
    & sc.exe failureflag $ServiceName 1 | Out-Null

    if ((Get-Service $ServiceName).Status -ne 'Running') { Start-Service -Name $ServiceName }
    Start-Sleep -Seconds 5
    Get-Service -Name $ServiceName | Format-Table Name, Status, StartType -AutoSize

    Write-Host "Fertig. Der Tunnel läuft jetzt als Dienst und startet mit Windows automatisch." -ForegroundColor Green
    Write-Host "Status im Cloudflare-Dashboard prüfen: Zero Trust > Networks > Tunnels (sollte 'Healthy' sein)."
}
finally {
    # ------------------------------------------------------------------ 8
    Write-Step "Aufräumen (privater Schlüssel + Temp-Dateien)"
    if ($script:Gpg) {
        $gpgconf = Join-Path (Split-Path $script:Gpg) 'gpgconf.exe'
        if (Test-Path $gpgconf) { & $gpgconf --homedir $GpgHome --kill all 2>$null | Out-Null }
    }
    Start-Sleep -Seconds 1
    Remove-Item -Path $WorkDir -Recurse -Force -ErrorAction SilentlyContinue
    if (Test-Path $WorkDir) {
        Write-Warning "Konnte $WorkDir nicht vollständig löschen – bitte manuell entfernen."
    } else {
        Write-Host "Temporäres Schlüsselpaar und Dateien gelöscht."
    }
}
