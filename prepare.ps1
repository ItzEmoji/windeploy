function Get-WindowsDrive {
    Get-PSDrive -PSProvider FileSystem |
        Where-Object {
            Test-Path "$($_.Root)Windows\System32"
        } |
        Select-Object -First 1
}
$drive = Get-WindowsDrive

function Invoke-OSD {
	Install-Module OSD
	Start-OSDCloud -ZTI
}

function Invoke-Unattended {
	irm "https://raw.githubusercontent.com/ItzEmoji/windeploy/refs/heads/main/unattended.xml -OutFile "$($drive.Root)Windows\System32"
}


