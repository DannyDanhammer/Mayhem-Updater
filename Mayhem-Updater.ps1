#requires -Version 5.1
<#
.SYNOPSIS
Update one supported Mayhem PortaPack from the official stable GitHub release.
.DESCRIPTION
Windows PowerShell 5.1 or PowerShell 7 on Windows. No driver changes or DFU.
Connect one unit with a data cable. Close other SDR and serial programs.
Start on the Mayhem menu. Older firmware may need manual HackRF mode.
Back up your microSD before updating. Matching app names are overwritten.
Full checks firmware, offers apps and SD data. Firmware skips SD, Apps and
Data only run on the target version. Check reads version without flashing.
DryRun verifies packages without switching modes or writing to the device.
A dry run started in HackRF mode also reads flash to a local backup.
Keep power connected until verification completes. Use the per-run log.
No downgrade between numbered stable releases. Unnumbered or custom builds
require explicit consent to migrate and a known compatible hardware model.
.EXAMPLE
.\Mayhem-Updater.ps1 -DryRun -Verbose
.EXAMPLE
.\Mayhem-Updater.ps1 -Mode Full
.EXAMPLE
.\Mayhem-Updater.ps1 -Mode Apps
#>
[CmdletBinding()]
param(
    [ValidateSet('Full','Firmware','Apps','Data','Check')][string]$Mode='Full',
    [switch]$DryRun
)
$script:lastStatus = ''
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$dir = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) ('Mayhem-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $dir
$log = Join-Path $dir 'update.log'
$serial = $null

$oldTls = [Net.ServicePointManager]::SecurityProtocol
function Write-Status([string]$Message, [switch]$Detail) {
    $line = "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff') $Message"
    Add-Content -LiteralPath $log -Value $line -Encoding UTF8
    if ($Detail) { Write-Verbose $line } else { Write-Host $Message }
}
function Find-Mayhem {
    $devices = @(Get-CimInstance Win32_PnPEntity -Filter 'Present=True' -Verbose:$false | Where-Object {
        $_.PNPDeviceID -match '^USB\\VID_1D50&PID_6018[&\\]'
    })
    $seen = @{}
    $lines = @()
    foreach ($dev in $devices) {
        $id = $dev.PNPDeviceID
        $com = $null
        if ($dev.ConfigManagerErrorCode -eq 0) {
            if ($dev.Name -match '\((COM\d+)\)') { $com = $Matches[1] }
            if (!$com) {
                $key = $null
                try {
                    $key = Get-Item -LiteralPath "HKLM:\SYSTEM\CurrentControlSet\Enum\$id\Device Parameters" -ErrorAction Stop
                    $com = $key.GetValue('PortName',$null)
                } catch { Write-Verbose "Optional registry lookup skipped for $id" }
                finally { if ($key) { $key.Close() } }
            }
        }
        $lines += "USB $id | $($dev.Name) | driver=$($dev.Service) | problem=$($dev.ConfigManagerErrorCode) | port=$com"
        if ($com -match '^COM[1-9]\d*$') { $seen[$com]=$id }
    }
    try {
        foreach ($item in (Get-CimInstance Win32_SerialPort -ErrorAction Stop -Verbose:$false)) {
            if ($item.PNPDeviceID -match '^USB\\VID_1D50&PID_6018[&\\]' -and $item.DeviceID -match '^COM[1-9]\d*$') {
                $seen[$item.DeviceID]=$item.PNPDeviceID
            }
        }
    } catch { Write-Verbose "Serial port query unavailable: $($_.Exception.Message)" }
    $summary = ($lines -join "`r`n") + " Mayhem ports: " + ($seen.Keys -join ', ')
    if ($summary -ne $script:lastStatus) { Write-Status $summary; $script:lastStatus=$summary }
    foreach ($com in $seen.Keys) { [pscustomobject]@{Name=$com; Id=$seen[$com]} }
}
function Open-Mayhem([string]$Name) {
    $script:serial = [IO.Ports.SerialPort]::new($Name,115200)
    $serial.ReadBufferSize = 65536
    $serial.WriteTimeout = 10000
    $serial.DtrEnable = $true
    $serial.RtsEnable = $true
    $serial.Open()
    Start-Sleep -Milliseconds 500
    $serial.DiscardInBuffer()
}
function Receive-Mayhem([string]$End = 'ch> $', [int]$Seconds = 12) {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $reply = ''
    while ($watch.Elapsed.TotalSeconds -lt $Seconds) {
        if ($serial.BytesToRead -eq 0) { Start-Sleep -Milliseconds 5; continue }
        $reply += $serial.ReadExisting()
        if ($reply.Length -gt 65536) { throw 'Unexpectedly large serial reply.' }
        if ($reply -match $End) { return $reply }
    }
    throw "Serial timeout waiting for $End. Received $($reply.Length) characters. $($reply.Substring(0,[Math]::Min(150,$reply.Length)))"
}
function Invoke-Mayhem([string]$Command) {
    $serial.Write($Command + [char]13)
    $answer = Receive-Mayhem
    $prefix = $Command + "`r`n"
    if (!$answer.StartsWith($prefix)) { throw "Unexpected echo for $Command. Close other serial software and check Mayhem mode." }
    return $answer.Substring($prefix.Length, $answer.Length - $prefix.Length - 4).Trim()
}
function Assert-MayhemOK([string]$Command) {
    $result = Invoke-Mayhem $Command
    if ($result -ne 'ok' -and !($Command.StartsWith('mkdir ') -and $result -eq 'directory already exists.')) {
        throw "$Command failed. Reply [$result]. Check SD card and available space."
    }
}
function Get-ReleaseFile([string]$Url,[string]$Destination) {
    $ProgressPreference = 'SilentlyContinue'
    for ($i=1; $i -le 3; $i++) {
        try {
            Write-Status "GET $Url (attempt $i)" -Detail
            Invoke-WebRequest -UseBasicParsing -Uri $Url -UserAgent 'MayhemUpdater/1.0' -TimeoutSec 1800 -OutFile $Destination
            return
        } catch {
            Write-Status "Download failed. $($_.Exception.Message)"
            if ($i -eq 3) { throw }
            Start-Sleep -Seconds (2*$i)
        }
    }
}
function Copy-MayhemPackage([string]$Path,[byte[]]$Data) {

    foreach ($phase in 'Upload','Readback') {
        Write-Status "$phase $Path ($($Data.Length) bytes)" -Detail
        Assert-MayhemOK "fopen $Path"
        Assert-MayhemOK 'fseek 0'
        if ($phase -eq 'Upload') { Assert-MayhemOK 'ftruncate' }
        $next = 0
        $pos = 0
        # Never retry a partial binary write or send commands into binary mode.
        while ($pos -lt $Data.Length) {
            if ($phase -eq 'Upload') {
                $n = [Math]::Min(16384, $Data.Length-$pos)
                $serial.Write("fwb $n`r")
                $ready = Receive-Mayhem '( bytes\r\n|ch> )$'
                if ($ready -ne "fwb $n`r`nsend $n bytes`r`n") { throw "Unexpected fwb response at $pos [$ready]" }
                for ($j=0; $j -lt $n; $j+=64) {
                    $serial.Write($Data, ($pos+$j), [Math]::Min(64,$n-$j))
                }
                $ack = Receive-Mayhem
                if ($ack.Trim() -ne "ok`r`nch>") { throw "Upload failed at $pos [$ack]" }
            } else {
                $n = [Math]::Min(930,$Data.Length-$pos)
                $hex = (Invoke-Mayhem "fread $n") -replace '\s',''
                $expected = [BitConverter]::ToString($Data,$pos,$n).Replace('-','') + 'ok'
                if ($hex -ne $expected) { throw "SD readback mismatch in block at byte $pos. App update stopped." }
            }
            $pos += $n
            $pct = [int][Math]::Floor(100.0*$pos/$Data.Length)
            if ($pct -ge $next) { Write-Verbose "$phase $pct% ($pos bytes)"; $next+=10 }
        }
        Assert-MayhemOK 'fclose'
        if ($phase -eq 'Upload') {
            $size = Invoke-Mayhem "filesize $Path"
            if ($size -ne "$($Data.Length)`r`nok") { throw "Wrong SD file size [$size]. App update stopped." }
        }
    }
}
function Invoke-Utility([string]$Program,[string]$Options) {
    Write-Status "$Program $Options" -Detail
    $p = New-Object System.Diagnostics.Process
    $p.StartInfo.FileName = Join-Path $dir $Program
    $p.StartInfo.WorkingDirectory = $dir
    $p.StartInfo.Arguments = $Options
    $p.StartInfo.UseShellExecute = $false
    $p.StartInfo.CreateNoWindow = $true
    $p.StartInfo.RedirectStandardOutput = $true
    $p.StartInfo.RedirectStandardError = $true
    try {
        $null = $p.Start()
        $stdout = $p.StandardOutput.ReadToEndAsync()
        $stderr = $p.StandardError.ReadToEndAsync()
        while (!$p.WaitForExit(15000)) { Write-Host "$Program still running. Keep power connected." }
        $result = $stdout.Result + "`n" + $stderr.Result
        Write-Status "Exit $($p.ExitCode) $result" -Detail
        if ($p.ExitCode -ne 0) { throw "$Program failed ($($p.ExitCode)). $result" }
        return $result
    } finally { $p.Dispose() }
}
function Read-Flash([string]$FileName) {
    $null = Invoke-Utility 'hackrf_spiflash.exe' "-d $usbSerial -l $flashSize -r $FileName"
    $path = Join-Path $dir $FileName
    if ((Get-Item -LiteralPath $path).Length -ne $flashSize) { throw 'Incomplete flash read.' }
    return (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash
}
function Get-AppSet($Path) {
    $script:tarHash = $null
    # Read the pinned uncompressed TAR without invoking an external archiver.
    $raw = [IO.File]::ReadAllBytes($Path)
    $apps = @{}
    $ascii = [Text.Encoding]::ASCII
    for ($i=0; $i+512 -le $raw.Length; ) {
        $name = $ascii.GetString($raw,$i,100).TrimEnd([char]0)
        if (!$name) { break }
        $size = [Convert]::ToInt32($ascii.GetString($raw,$i+124,12).Trim([char]0,' '),8)
        $i += 512
        if ($name -cmatch '^APPS/[a-zA-Z0-9_-]+\.ppm[ap]$') {
            $data = [byte[]]::new($size)
            [Array]::Copy($raw,$i,$data,0,$size)
            $apps.Add('/'+$name,$data)
        }
        elseif ($name -ceq "FIRMWARE/portapack-mayhem_$tag.bin") {
            if ($script:tarHash -or $size -ne $flashSize) {throw 'Unexpected TAR firmware.'}
            $bin = [byte[]]::new($size)
            [Array]::Copy($raw,$i,$bin,0,$size)
            $script:tarHash = Get-BytesDigest $bin
        } elseif ($name -notin 'FIRMWARE/','APPS/') {throw "Unrecognized TAR entry $name"}
        $i += [int](512*[Math]::Ceiling($size/512.0))
    }
    if (!$script:tarHash -or !$apps.ContainsKey('/APPS/sdusb.ppma')) {throw 'Incomplete app archive.'}
    return $apps
}
function Close-Port {
    if ($serial) { $serial.Dispose(); $script:serial=$null }
}
function Get-Classic {
    Get-CimInstance Win32_PnPEntity -Filter 'Present=True' -Verbose:$false |
        Where-Object { $_.PNPDeviceID -match '^USB\\VID_1D50&PID_6089\\' }
}
function Read-Identity {
    $info = Invoke-Mayhem 'info'
    Write-Status $info -Detail
    if ($info -notmatch '(?im)^Mayhem Version:[ \t]*([^\r\n]+)') {throw 'No Mayhem version from serial. Switch manually to HackRF mode and rerun.'}
    $versionText = $Matches[1].Trim()
    $model = ''
    if ($info -match '(?im)^Device:[ \t]*([^\r\n]+)') {
        $model = switch ($Matches[1].Trim()) {
            'HackRF One' {'hackrf'}
            'HackRF Pro' {'hpro'}
            'PortaRF' {'portarf'}
            default {throw "Unsupported hardware: $($Matches[1])"}
        }
    } elseif ($info -match 'HackRF Pro|PRALINE') { $model='hpro' }
    elseif ($info -match 'PortaRF') { $model='portarf' }
    return [pscustomobject]@{Model=$model; Version=$versionText}
}
function Get-Asset($Name) {
    $list = @($release.assets | Where-Object name -ceq $Name)
    if ($list.Count -ne 1) {throw "No unique official asset $Name for $tag. Review the release before proceeding."}
    $a = $list[0]
    $url = "https://github.com/portapack-mayhem/mayhem-firmware/releases/download/$tag/$Name"
    if ($a.browser_download_url -cne $url -or $a.digest -notmatch '^sha256:([a-f0-9]{64})$') {throw "Missing SHA256 or unexpected URL for $Name"}
    $expected = $Matches[1]
    $cache = Join-Path $base $expected
    if ([IO.File]::Exists($cache) -and (Get-Digest $cache) -eq $expected) {
        Write-Status "Verified cached $Name"
        return $cache
    }
    $dest = Join-Path $dir $Name
    Write-Status "Downloading $Name ($($a.size) bytes)"
    Get-ReleaseFile $url $dest
    if ((Get-Item -LiteralPath $dest).Length -ne $a.size -or (Get-Digest $dest) -ne $expected) {throw "Size or digest mismatch for $Name"}
    Write-Status "Verified $Name SHA256 $expected"
    if ([IO.File]::Exists($cache)) {return $dest}
    [IO.File]::Move($dest,$cache)
    return $cache
}
function Get-Tools {
    $package = Get-Asset "FIRMWARE_mayhem_$tag.zip"
    $archive = [IO.Compression.ZipFile]::OpenRead($package)
    try {
        foreach ($entryPath in 'utils/hackrf_info.exe','utils/hackrf_spiflash.exe','firmware/firmware_hackrf.bin','firmware/firmware_hpro.bin','firmware/firmware_portarf.bin') {
            $entry = $archive.GetEntry($entryPath)
            if (!$entry -and $entryPath.StartsWith('firmware/')) {continue}
            if (!$entry) { throw "Missing $entryPath" }
            [IO.Compression.ZipFileExtensions]::ExtractToFile($entry,(Join-Path $dir $entry.Name))
        }
    } finally { $archive.Dispose() }
}
function Assert-OneRadio {
    $list = @(Get-Classic)
    if ($list.Count -ne 1 -or $list[0].ConfigManagerErrorCode -ne 0 -or $list[0].PNPDeviceID -ne "USB\VID_1D50&PID_6089\$usbSerial" -or @(Find-Mayhem).Count) {
        throw 'The device changed or Windows reports more than one device. Disconnect other radios.'
    }
}
function Read-Radio {
    $info = Invoke-Utility 'hackrf_info.exe' ''
    $numbers = [regex]::Matches($info,'(?im)^Serial number:[ \t]*([0-9a-f]{32})[ \t]*\r?$')
    if ($numbers.Count -ne 1 -or $info -match '(?im)^Error:') {throw "Expected one healthy HackRF. $info"}
    $script:usbSerial = $numbers[0].Groups[1].Value
    Assert-OneRadio
    if ($info -match 'Board ID Number:\s*5\s*\(HackRF Pro\)') { $script:board='hpro' }
    elseif ($info -match 'Board ID Number:\s*2\s*\(HackRF One\)') { $script:board='hackrf' }
    else {throw "Unsupported board. $info"}
    if ($info -notmatch '(?im)^Firmware Version:[ \t]*([^\r\n]+)') {throw 'Firmware version unavailable.'}
    $script:radioVersion = ($Matches[1] -replace '\s*\(API:.*$','').Trim()
    Write-Status "Radio $board ending $($usbSerial.Substring(28)), firmware $radioVersion"
    Start-Sleep -Milliseconds 750
}
function Get-VersionNumber([string]$Text) {
    if ($Text -match '^v?(\d+\.\d+\.\d+)$') {return [version]$Matches[1]}
    return $null
}
function Wait-Mayhem {
    Start-Sleep -Seconds 6
    for ($i=0;$i -lt 30;$i++) {
        $ports = @(Find-Mayhem)
        if ($ports.Count -gt 1) {throw 'Multiple Mayhem ports. Stop and reconnect only the target.'}
        if ($ports.Count -eq 1) {
            try {
                Open-Mayhem $ports[0].Name
                $id = Read-Identity
            } catch {
                Write-Status $_.Exception.Message -Detail
                Close-Port
                Start-Sleep -Seconds 3
                continue
            }
            if ((Get-VersionNumber $id.Version) -ne $target -or ($id.Model -and $id.Model -ne $model)) {throw "Unexpected boot identity $($id.Model) $($id.Version). SD update withheld."}
            Write-Status "Boot verified on $($ports[0].Name): $($id.Version)"
            return
        }
        Start-Sleep -Seconds 3
    }
    throw 'No Mayhem serial port after reset. Check display and drivers. After boot, rerun from the main menu.'
}
function Get-BytesDigest([byte[]]$bytes) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try {return [BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-','')} finally {$sha.Dispose()}
}
function Get-EntryDigest($Entry) {
    $sha = [Security.Cryptography.SHA256]::Create()
    $source = $Entry.Open()
    try {return [BitConverter]::ToString($sha.ComputeHash($source)).Replace('-','')} finally {$source.Dispose(); $sha.Dispose()}
}
function Copy-Entry($Entry,$Path) {
    $source = $Entry.Open()
    try {
        $file = [IO.File]::Open($Path,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write)
        try {
            $buf = [byte[]]::new(1048576)
            $next = 64MB
            while (($len=$source.Read($buf,0,$buf.Length)) -gt 0) {
                $file.Write($buf,0,$len)
                if ($file.Position -ge $next) {
                    Write-Status "  Copied $([int]($file.Position/1MB)) of $([int]($Entry.Length/1MB)) MiB"
                    $next += 64MB
                }
            }
            $file.Flush($true)
        } finally { $file.Dispose() }
    } finally { $source.Dispose() }
}
$stock = @{
    'MACADDRESS/macaddress.db' = '3fad767bc3705c1b6ae8c827e989dfb9d5cfc979555e2f06e2dc255c6bd9efd7'
    'WATERFALLS/viridis.txt' = 'b596f4c57471b826396a46869a9b73bc54266a49c255dad05af982e96949c8f2'
    'WATERFALLS/aurora.txt' = 'df0e8a2e34cf9c4147fe0833e0083158a9fda2436a59eea2fd0c62c4f95a1ccf'
    'WATERFALLS/default.txt' = '938ecdc292b8d89efb0219ab2078c5d985b8ac9e362ec56030a362875d899381'
    'WATERFALLS/octarine.txt' = 'e6923697932cf0964f840e7e6f6a9aca8950cb4adeca20a91282b0bb7e39ed50'
    'WATERFALLS/sunset.txt' = '80692ef5f5d246116a39133382a546c172663cbabaf9835146700edb07ef6ef7'
    'WATERFALLS/flame.txt' = '36ef97521500e3f69a285241633834e5885631e1951fac16b1191b41f6b9642e'
    'WATERFALLS/magma.txt' = '406e6ec8a067efc7d0a22aaa1bda4c444ca5d0661fab638332d4ac51d54d9af8'
    'WATERFALLS/apricity.txt' = '64aac62a9b5429f975a34b23fcf3e6fdf2717fbf5c82e67ec4033e9db92c01aa'
    'WATERFALLS/arbre.txt' = '1a851afa7eab579355e0dc6b346bc796367629a849a52cc7ee744a95267c79b6'
    'WATERFALLS/mako.txt' = '5ffbbbe7f73723dbb768491e1133df22bf66afa658724e03ab1453fc90e66423'
    'WATERFALLS/cividis.txt' = '3ba2ab7e54bd8998586c37e930bfc1a750a906693b890a1bb73e01e59d20a0c3'
    'WATERFALLS/plasma.txt' = '19f5ea672858d01521b8bc351ac9cd18b4f743fff50edb14938181b143ad628f'
    'WATERFALLS/inferno.txt' = 'e227510ced92c5763c9237fb8d91de026582a2ac5e522b679dee1a1ef8687d39'
    'WATERFALLS/kelp.txt' = '28483f71244b47d36dc0b91b8e1175535cf249d5747d0927927832533c0fb2e9'
    'WATERFALLS/matrix.txt' = 'ee05b3ae71cec5da4b2dcae125f6be1ff0398361112da08f4379930a43c81758'
    'WATERFALLS/dusk.txt' = 'cc31ff579c0f83d2eca14151bc733cb878aa57a4cc94d968e7eef723eb22dabb'
    'BLETX/BLE Tx Sample.txt' = '1bae1e9aa9cd5f3c44d1a32f28454e95a4ce7b4f84a66139f9912fd8d1d03146'
    'BLETX/Discovery Packet.txt' = 'c8e62261bc1e38671fb69e4f1328ccd54aa6965b360d5b27cfc2e265b23538c4'
    'BLETX/Android Spam v4.txt' = 'd8a78d9c8d49333b209fcc580874386f66df08cf248bdc8f99a8974df88f8f65'
    'AIS/mids.db' = '5221fffa6a20c9418541963aa5a820b5dac1a2ddb597f1c2edda5c6bf883f5ac'
    'CVSFILES/Recordable_Media_Department_ENGLISH.C16' = '63757cfeead7e60842a0e32d9e1c729665191883b54c108c1d38d1195a7905f2'
    'CVSFILES/Aisle_Fourteen_ENGLISH.C16' = '700ce344e8d9c5899e887315236cc59ef6c77ef0daad4d369ef9eec784dbc594'
    'CVSFILES/Aisle_Eleven_ENGLISH_SPANISH.C16' = 'aa3e095e3a6e114e9158a545ebb2046bc9a11ea6408a38cc8de6e252da2adcb6'
    'CVSFILES/Aisle_Thirteen_ENGLISH.C16' = '83c5e44d5ec8596f371b99d36b808dc82f986214a86b418e8916923857adadd9'
    'CVSFILES/Foot_Care_Department_ENGLISH_SPANISH.C16' = 'a0d03beaf97af5ab8b6753efa54008d7887b14c7845681c12d627446f8d16aa8'
    'CVSFILES/Vitamin_Department_ENGLISH_SPANISH.C16' = 'ddba6537796aa5c82d62629c4169563282a747afb2099f7bb820779910c0c980'
    'CVSFILES/Aisle_Nineteen_ENGLISH.C16' = 'f041f8a7e5a724c3a8a77065131f926a58bdd701e976d3e358e121b29c446e61'
    'CVSFILES/Ding_1_ENGLISH.C16' = '3a4006ffa43311106053b2b241b524ff43f73145f0a23477337aaf6ee4b4952b'
    'CVSFILES/Skin_Care_Department_ENGLISH.C16' = '387366a21edaef48690b572ccb7178ccdc44fb0020d5fd11016e606cfd4fb593'
    'CVSFILES/Skin_Care_Department_ENGLISH_SPANISH.C16' = 'e9573127758b67ccf991351202ef4a158bfa577e40cd0828a969318b171beddd'
    'CVSFILES/the_Pharmacy_ENGLISH.C16' = 'f6bc43d26ad73cd5107ec6454d8658d1ef3039b4b8582c503f684c84ac22f0ab'
    'CVSFILES/Cough_Cold_ENGLISH_SPANISH.C16' = 'a7ad1050fdef22b4f105939fe2cd8c5a855cfdf640b59a525fedb86ed147cc35'
    'CVSFILES/Foot_Care_Department_ENGLISH.C16' = 'da98969143a8421884b6db49cad71b4d15cfe87fb1af7c9057b60900ef11a1d3'
    'CVSFILES/Family_Planning_ENGLISH.C16' = '4a0093a18f6ee437ebfaf11767f88c8be683907ec9e328aa2640f1cff825bd1f'
    'CVSFILES/Aisle_One_ENGLISH.C16' = 'eccc2dd8afa1e782543aa1dad5259f92a3de799c98afdeec92d7ef4e322559a9'
    'CVSFILES/Aisle_Four_ENGLISH.C16' = '6fa77df7f08b2af5e2e51e29c7a650a87d643ee14bf2a920353ce93dc6ad1596'
    'CVSFILES/Aisle_Nineteen_Customer_Service_needed_ENGLISH_SPANISH.C16' = 'f4a5b7464b8969070330fdbe0e1b3a481ded055d361d0426a3eb461763a7bc42'
    'CVSFILES/Aisle_Sixteen_Customer_Service_ENGLISH_SPANISH.C16' = 'fbad81fcb0206efef5e5c6e4a8dfec6830c78930aa828bcd748e0f8398337458'
    'CVSFILES/Allergy_Department_ENGLISH.C16' = 'b46dec8e1f9bf8a65eebd5485f1db0fa87736b782bd13411ba5c5063dcbc48a7'
    'CVSFILES/Customer_Service_Scan_All_Aisles_ENGLISH.C16' = 'fd1384ee424df33a9125ebb1dfbebfa890b43c2f80227c259473520daf4bcdef'
    'CVSFILES/Hair-Care_Department_ENGLISH.C16' = '89321ed3ab711020618010f7d0619d48cc9631781e8c00fc2a5ecbf0ddf4b815'
    'CVSFILES/Aisle_Ten_ENGLISH.C16' = '1b4b5b46959329b3dd8b8df64d6e353d2def3dbe47829616330003975217f193'
    'CVSFILES/Aisle_Seventeen_ENGLISH.C16' = 'd0ea9f05184dd7cd75b48866b5485555a5e8ea46896425cc2fb0cb495e4f2bf3'
    'CVSFILES/Family_Planning_ENGLISH_SPANISH.C16' = '9b6ebe3c963b400ae4d0834d4d28585e0faea99f8e720086666a43a74e959c4c'
    'CVSFILES/Pre-Recorded_Video_Department_ENGLISH.C16' = '0d5a29ad027c08d697e8b980b82daa268c590f1af47f964b9a4038264e02ce57'
    'CVSFILES/Pain_Reliever_Department_ENGLISH.C16' = '53527c274dacb03c30fb9acf4f2945d491ff5999bbb45f69de9b729b8419d4ab'
    'CVSFILES/Aisle_Nine_ENGLISH_SPANISH.C16' = '7cade7b9f5db5c70925022b2b917779745fa8191fdfecbff29045e862df51605'
    'CVSFILES/Aisle_Eleven_ENGLISH.C16' = '7fc51f8c1284ce6fe0dca738df4c0c512db5c025ed1215130a005209456f4dea'
    'CVSFILES/Film_Department_ENGLISH.C16' = 'c9684f9373ff3a46495d804cb072d965323e2a0fea295d52a12973ce416800ef'
    'CVSFILES/Aisle_Eighteen_Customer_Service_ENGLISH_SPANISH.C16' = '4ee7161f7e53c6c86ff45313ff260a89fdcf8c8ed42aab92eaedb87fc0724607'
    'CVSFILES/Aisle_Seventeen_Customer_Service_ENGLISH_SPANISH.C16' = '9d5d6f285541301162f322abcc9c6282f74998bccc38a5ca649168bf616ccba3'
    'CVSFILES/Film_Department_ENGLISH_SPANISH.C16' = '3dd3a8afe934c021b300decfe32a682453639b6c5d1c11f1e9a3fcf7844ba251'
    'CVSFILES/First_Aid_Department_ENGLISH_SPANISH.C16' = 'c552f111aab1f341b665920c154c7931d433e3f1e4d5ff64061c0887338e80b2'
    'CVSFILES/Liquor_Department_ENGLISH_SPANISH.C16' = 'acd1c4c3b16d6a7bc12877cd813fd080a8ac58011eaefe6c340574652e167dd9'
    'CVSFILES/Aisle_Two_ENGLISH.C16' = 'cdedf92bd422297e4b2b234c0aa1d727b83155e3cbef383e55ad5137144953a7'
    'CVSFILES/Baby_Formula_ENGLISH_SPANISH.C16' = 'fac525ec77ed2488bf04f92ed505b8a3919676a87576e21ae2e69992f7a797e8'
    'CVSFILES/Special_Ding_ENGLISH.C16' = '30bbfd9c048564057c8bf82b3ebc90bcaa17119380e98d6f06db91e57d1daf1c'
    'CVSFILES/the_Photo_Lab_ENGLISH_SPANISH.C16' = '2746d44f53e8abeb3574d51d3e1ee23d19cea43a77db5f40f34ff7b3b3c20397'
    'CVSFILES/Body_Wash_ENGLISH.C16' = '9eee1c57ca4729c17ccc9214923639031e673111e08347a08d75aa959f221fd2'
    'CVSFILES/the_Pharmacy_ENGLISH_SPANISH.C16' = '00c3fa4afeaffccf2cffbaec51e7586fa124270fd86514eb80297d44e62a524b'
    'CVSFILES/Aisle_Sixteen_ENGLISH.C16' = '215431c255cbd5d753da80a645f7eac49511cd39db1b34b299bb2fc9ee002872'
    'CVSFILES/Electronics_ENGLISH_SPANISH.C16' = '93ed38fbc2d129efb9890c464d4f0c3335c6352ea9bbc614934ea7c92f47bd86'
    'CVSFILES/Body_Wash_ENGLISH_SPANISH.C16' = 'b699bae3267a6c5a22c76186090e3338c79f774ccbe892a82a4a31e51a8add50'
    'CVSFILES/Cosmetics_Department_ENGLISH_SPANISH.C16' = '7e261576c1390adfa1eef2fbec3f0e1e241ba698ce2a128048b55057e37abfd1'
    'CVSFILES/Aisle_Five_ENGLISH.C16' = '99d430c67ef2bf96490135c659745f1087774d43a7370129d826c389814aac29'
    'CVSFILES/Aisle_Twenty_Medical_Alert_to_the_Minute_ENGLISH_SPANISH.C16' = '2782f4041ed5e77b867c90164c403d6995befb2e6611df9a4468ea76b9724a5c'
    'CVSFILES/Aisle_Five_ENGLISH_SPANISH.C16' = '4aba55410ae82cc5133207d7aa06b7e63f76bff71ddeef7f4f6194dbbb657686'
    'CVSFILES/Recordable_Media_Department_ENGLISH_SPANISH.C16' = 'ad92973f1d2fd6e400a1b2714d86e4c1785890614e173a5ef74c917bb4ddd71a'
    'CVSFILES/Telecommunications_Department_ENGLISH.C16' = 'cd91fa682e78279323f6a40a1d9de7e93501ae57455f9a1d33c8adf1f3cea014'
    'CVSFILES/Vitamin_Department_ENGLISH.C16' = 'f00cc82ef62a76f39ec7fd242b01373cfc30de69bac342a1829906b687898ef0'
    'CVSFILES/Womens_Health_Department_ENGLISH_SPANISH.C16' = 'd0884d322b1501000a8153fcd86f2c814d63f068d180576cd9a226c29abc5700'
    'CVSFILES/Aisle_Thirteen_ENGLISH_SPANISH.C16' = '1e12943e3893a71ce8358b408bfa957e14d0d1bc1b20a7b926d5895172dec804'
    'CVSFILES/Small_Appliances_ENGLISH.C16' = 'e54598374b15c6c247f821617673d18bd3ddd595e021c1c52ab074f3081d5a81'
    'CVSFILES/Stationery_ENGLISH_SPANISH.C16' = '2e3d44424de6e9b36869c69a1a6a3aa01b07f7918582841921a40cc68e5af695'
    'CVSFILES/Aisle_Twenty_ENGLISH.C16' = '652e3828e86d85509dd0d6af28a9e6efdbd4a2a73a31e85ec5f96ee2c0fa8af4'
    'CVSFILES/Cosmetics_Department_ENGLISH.C16' = 'd9100b17b11913492e33e5ef807aa77cbab1b7c213cde004b892ffee4ae36ff7'
    'CVSFILES/Telecommunications_Department_ENGLISH_SPANISH.C16' = '197b959c8e8c9e288cd5a084559a0a4f5642015f0b9ea08028cfd5aebb1b9910'
    'CVSFILES/Deodorants_ENGLISH_SPANISH.C16' = '6a27a98455fe8cc147554363053fe24c0c62b6b3788ca166b895157e707b23c4'
    'CVSFILES/Hair-Care_Department_ENGLISH_SPANISH.C16' = '4a607e6c5bb82c0773da8e570afe408c90f8de17acf5de5c0f4d5849545f0c7b'
    'CVSFILES/Baby_Formula_ENGLISH.C16' = 'dfd23a42a43dafee4ffbd5afef98f1154e834fa43e16691b32fc540acd46d6c5'
    'CVSFILES/Diet_and_Nutrition_Department_ENGLISH.C16' = '76531a759dc1d686ad6c572a9319e8b4033099ca21ad2125b71f8bd4375165c1'
    'CVSFILES/Dental_Care_ENGLISH.C16' = 'b4c684d2066efa9ff0e4052793ae27d58da5279987b24927843c85094b26c123'
    'CVSFILES/Eye_Care_Department_ENGLISH_SPANISH.C16' = '246da605d224250c48414222b2f6c40a342d69317ec3fc6a3a3dd2fafe779b92'
    'CVSFILES/Stomach_Remedies_ENGLISH.C16' = '336a996ec2514dcbcaa70cdd0058eec10521edee731098caadcdaf02792c0b19'
    'CVSFILES/Aisle_Twelve_ENGLISH.C16' = 'a573639e697b6e52eb1ed7b8c1bc64b8b6258ca8af701b08939c7eff55df80d1'
    'CVSFILES/Aisle_Fifteen_ENGLISH.C16' = '491ac59e7d4a0581aec82a36e657dbd85d808b00521e8698bef92721565c3d2a'
    'CVSFILES/Security_to_the_Front_of_the_Store_ENGLISH.C16' = 'b9086dbe03ebf0b2de2329bc228e4920713ec9646d0416fd9425b21e84433f83'
    'CVSFILES/Aisle_Seven_ENGLISH.C16' = 'f69c241861bae78896d0e01ff1fb42ef040aa683227dfd188f49d12346f9639b'
    'CVSFILES/Security_to_the_Minute_Clinic_Customer_ENGLISH_SPANISH.C16' = '90048d087bc3b82ec70c9aa8b6425dab30b13c97a7b3829776c62994ec53e233'
    'CVSFILES/Aisle_Eighteen_ENGLISH.C16' = 'b519cf40ea1cfe5fbf9e91a79f58d39583e63893b3eb41b83a2879993ed80aba'
    'CVSFILES/Aisle_Eight_ENGLISH_SPANISH.C16' = '048b3ba74b84e38796376dbb2d1ba840deed6ec84a153eeced09e918907ed28d'
    'CVSFILES/Batteries_ENGLISH_SPANISH.C16' = 'fa213c4c44b25b74950dbb0472c5c0661bcbd4ae0d5527eab6f9857474af2e2e'
    'CVSFILES/Liquor_Department_ENGLISH.C16' = '3b1b6124978269c6a7812ffe121e844d27512d99bf354ba43786403b8fb43a4c'
    'CVSFILES/Aisle_Six_ENGLISH.C16' = '4e611582cc944abcddcfe12057f04c3db15d0a04f1762d18b39994581e61bdf4'
    'CVSFILES/Security_to_the_Front_of_the_Store_ENGLISH_SPANISH.C16' = '146a8fc9dd48b0f039cad450a78d70898102dfa7886d5d0019002f85243dc092'
    'CVSFILES/Aisle_Three_ENGLISH.C16' = 'fc610324ce8bdfa8b63a43222721f8e03bcbfe7bd1cda6cc45ae044c143f4da9'
    'CVSFILES/Shaving_Department_ENGLISH_SPANISH.C16' = 'd009445621eb808883b654c98842e7196214573ae49c35c7c9214ff42cbb1167'
    'CVSFILES/Manager_to_the_Front_of_the_Store_ENGLISH.C16' = '68a8a81345b9b361e4a35ca976be60b49e63e1683f94bf639e6b708e675372d4'
    'CVSFILES/Aisle_Eight_ENGLISH.C16' = 'ba29b7180a738acba59a9d2c23c4185602fa6c9b959c44cad88d2b163ae1f7b4'
    'CVSFILES/Aisle_Three_ENGLISH_SPANISH.C16' = 'f02323a2b24cb44789cfb822f8c52639bafc0863e9955592e4e14369759a6c6f'
    'CVSFILES/Aisle_One_ENGLISH_SPANISH.C16' = 'aa70092a4e349452525d8e61f25725e65a3d949afd67446f9bbfe2f3191781b7'
    'CVSFILES/Small_Appliances_ENGLISH_SPANISH.C16' = '826a5574e81abe134b6f760ea3feb11b1661ec6105983e3b4f1f2472f8ef4868'
    'CVSFILES/Electric_Razors_ENGLISH.C16' = 'e45c401ca1fc7d7b798f60e1300d23eb5ecedc229ae8947fb143827ea19ec515'
    'CVSFILES/Diet_and_Nutrition_Department_ENGLISH_SPANISH.C16' = '8fc2ff14b874911b76be8cede5b3e46af603905083e9fac0a082826d3898b61f'
    'CVSFILES/Stationery_ENGLISH.C16' = '93806730137fa76b2fb26daeea0faac626380c7b618d78c9cd8cf5e42c58c373'
    'CVSFILES/the_Photo_Lab_ENGLISH.C16' = '67b7ba9766ccfae6622fb616bd21e422d2962573e0a9094a374ba44dd449143a'
    'CVSFILES/Cough_Cold_ENGLISH.C16' = '687ce0c5c9cefcdb0ab611100f74c599cc5018e8e8899a37aaf1a21d91be8709'
    'CVSFILES/Home_Diagnostics_ENGLISH_SPANISH.C16' = 'dbd98de13e6971c4b0019f9625a891ab09bf1fcdd5e6bb60b1f9f8df596b9b93'
    'CVSFILES/Dental_Care_ENGLISH_SPANISH.C16' = '365a9bb959afa5e8bd340c677ad21bdebaa14cf00552f3a4a9213ea4e676a69b'
    'CVSFILES/Aisle_Twelve_ENGLISH_SPANISH.C16' = 'baaff1342391cf6120e6079b511e8142004c211ec28382adac66fe5cd08c9bc0'
    'CVSFILES/Eye_Care_Department_ENGLISH.C16' = '255f45cd1eef5f90e163102dad3180f70e69f2fcac0a28849fbedaa8c51a484f'
    'CVSFILES/the_Fragrance_Case_ENGLISH.C16' = 'd8c7a529b6152ae11df1e046da6a66b6591a191749b9fde2a17f8256392a8416'
    'CVSFILES/Minute_Clinic_2_OTC_ENGLISH_SPANISH.C16' = '7b86dde9463c3cd5d9b550a2d691e4d3fd87a02889e4e6036b093848b462e562'
    'CVSFILES/Batteries_ENGLISH.C16' = 'a9077703a87a5a228684c6a0ea364155773d769601ce1d35d905054db3b33e8c'
    'CVSFILES/Aisle_Seven_ENGLISH_SPANISH.C16' = '2e78c17893a07bf9b83221ee29b51c2905b91dc9ab1c5bb02ab39ea8e444cb5e'
    'CVSFILES/Manager_to_the_Front_of_the_Store_ENGLISH_SPANISH.C16' = '9701a335dd2e53e57e5100a07ae66d1d6a1f9e37f8cc9c3863f4868d7a1e9f06'
    'CVSFILES/Aisle_Six_ENGLISH_SPANISH.C16' = '8e7c10b3c2999752624bbecc92d4aab91321a8a4340cad381bcb9bad8abdf125'
    'CVSFILES/Aisle_Two_ENGLISH_SPANISH.C16' = '7104e139c5f806bfdff64849a4bcfe31ee414cfa08018b3b4946e37cccd31eb3'
    'CVSFILES/Cashier_to_the_Front_of_the_Store_ENGLISH.C16' = '55a18b83892530933fe550387405697da3a708e588822b3f94c5d2807f02f930'
    'CVSFILES/Electric_Razors_ENGLISH_SPANISH.C16' = '9106516229ff84e1e934347b472e7bd19b009b473ff74e8becbfd039c2a7a5cb'
    'CVSFILES/Clinic_1_Medical_Alert_to_the_ENGLISH.C16' = 'cd435962d51385887ba83caa1e90c202adce629e4d702b68fadf5eec00762bc9'
    'CVSFILES/Aisle_Ten_ENGLISH_SPANISH.C16' = '0211b5e26f1274dda32ec72a8ca012ad65ed14b50e16a031127e5854adcf7c4d'
    'CVSFILES/First_Aid_Department_ENGLISH.C16' = '0fcbd8f01397c920e90b213c9ecdbd294f363039e0da582dcf239c283bc031ba'
    'CVSFILES/the_Fragrance_Case_ENGLISH_SPANISH.C16' = '9b293212e7ad54646a013e10db87748443b0a223477fe5cf82c5f512e1420f04'
    'CVSFILES/Electronics_ENGLISH.C16' = 'ac2b118a8b625d03e16e1b13203830e17046c93ec77696498e55498b5d46c25a'
    'CVSFILES/Pre-Recorded_Video_Department_ENGLISH_SPANISH.C16' = '5f1213b63435369590e628fc66a4b5dd57f75935c78167b2b461b8e6d3aec791'
    'CVSFILES/Health_Department_OTC_Health_ENGLISH.C16' = 'c2af7653963c2a6686ca8337c4c0dd5b2b9bd7c353e27208358781cf423f8d57'
    'CVSFILES/Deodorants_ENGLISH.C16' = 'aa2c1f9ce9a9e0de60b5392ca87f6401585ac12a725c24ef4929ed47c09a2415'
    'CVSFILES/Pain_Reliever_Department_ENGLISH_SPANISH.C16' = 'ee051bb1fd8609ff1b76ffc4d8b5cbe467c54466420a6824cff8981ffe851e0f'
    'CVSFILES/the_Beauty_Counter_ENGLISH_SPANISH.C16' = 'def5bbef2db370df08851a629fecb9543d7d452bcc3196ca0151515681af1ed5'
    'OSM/readme.md' = 'ded3036a9f047d866b026fb06510e8ad8ee0285035dfeb0338ecd4823e2e30e2'
    'SPLASH/mayhem-mt.bmp' = '1d8b153827ef3277a0e7d271196a72725690a941b7e0e9c13215231064d4ffde'
    'SPLASH/README.txt' = '1bc25a72bd01effccdac1f9b68c84d36d48d7eccbd60dcf65c2769ca2b44f4b5'
    'SPLASH/mayhem-default.bmp' = '7016bbea55aeefbc4375825dffd82b3ceb1500f7e9b5c011a1e538d0fdcaac9d'
    'GPS/How to generate files for the GPS Sim.url' = '7e8fbf9a5c7c80980caeda28ca62896c3d58e0336b8ed4fe74a52485c5279f04'
    'BLESPAM/NAME.txt' = '0bd4c836ca541eef621b77f18ba335547f6946246fc62daeb4d2ba322ba6ff9d'
    'EPIRB/BEACONS.TXT' = '52c766bf140ba1ac58893eba2e6ac38676a89299b812e5a0f70364e8c73ce7c3'
    'EPIRB/FREQ.TXT' = '374bae97a3d1a61b75b0e6244c2912f72d85ca00b7921ae030e93d0113e070fa'
    'EPIRB/RES/COUNTRY.RES' = 'a8b41690d3d653ef5abff6c6b10c672fdd6ba60c35a8904137ede09f9fa2c8e8'
    'EPIRB/RES/BEACON.RES' = '254676804369b14b98058de84b3e80f98eb8d0eea42b4be32569878b1461ed5c'
    'FREQMAN/KEYFOB.txt' = 'b088c3fdeb1e827b8d4974a856db8d7c04b5aaa6b18406fe5a4c87193cfe6006'
    'FREQMAN/CB_BAND_E.TXT' = 'c7ddc277ca203e8a1fe9aa9c1d5dec6e9a378647b1e28a073b5f1345e3a6f827'
    'FREQMAN/CB_BAND_B.TXT' = 'dd8e0064381970d21c2a47a17da23ce3f6ccf5dfad40ab7a9d4cb7c83ffa09bd'
    'FREQMAN/NOAAWEATHER.TXT' = 'be76c25405d50c77eaaec618453dfb97e49bfcae23bd31e02cf60a4794a135cd'
    'FREQMAN/CB_BAND_D.TXT' = 'ddc016fb0126c525fe8cc9ca4e1d1c02f05069fbce887b3333d7f7e4cb3b8428'
    'FREQMAN/FM_STANDARD_BAND.TXT' = '79c176a7a26aea511d8f3b4f86b49585629be92d4057531222e7e881268b3df9'
    'FREQMAN/ACARS.TXT' = '8ae12eefeac5d35de5dac2fb42f050cc7479b979b71ede962958153ec79e9753'
    'FREQMAN/FREENET.TXT' = 'd322b722f15c84f84b932ddee3990a1ae18402e43c87366a48f12668ccc5af5e'
    'FREQMAN/GSM-NL.TXT' = '080455bf6ab609e08c80e569968ed791df214e177b346dfb6d7d87848aec04e5'
    'FREQMAN/CB_BAND_I.TXT' = '5b715d379a12e591b24b7c416fec682329467c3393e90d08ff365290324e4512'
    'FREQMAN/WLAN2_4.TXT' = 'aaf606ebd02a00a30ba1b9ac7eefd978cefb83015b6c1a35d818f76457949b80'
    'FREQMAN/FM_JAPAN_BAND.TXT' = 'db99dae04eb5f6461f06ddcb12db3d230fabc544e24fdb8586b6c460eb0a3e9d'
    'FREQMAN/WEFAX_1.TXT' = '07a91dcd90acb1b5415ffeb7abdb34a889e6377987f428dad5b3423e7817c11c'
    'FREQMAN/ZARE_REG_MREP.TXT' = '88685e681b21b4a9234b6fa9862c63f72328e9b25a8b6f06feead6bb562800da'
    'FREQMAN/CB_BAND_C.TXT' = 'c136191cc97f159c8ebcbd3429bff05cc73c11d16140a1512f19eaf03f81eceb'
    'FREQMAN/TIMEFREQ.TXT' = '65f6c7eeabddb574d7b093b755774093f95db8685695e6037c800b26037bfc32'
    'FREQMAN/KDR444.TXT' = 'ddb018c2953418e010206ed73c0d0f7b586eeef25973470d8b1104cd765bfea1'
    'FREQMAN/DABPLUS.TXT' = 'a8b4f220457f601fa3572f7e57a89768dd526e0ca6560d2d915e022b9c998846'
    'FREQMAN/RECON.TXT' = 'e0bf07ab14811e1a59863aca008070d3cc4673fd636c8e8cecd9d400263edc2b'
    'FREQMAN/CB_BAND_A.TXT' = '1e956783d4c4e216f185d697c2acc858d6385a3822d8bfebeefa8c1becaef42d'
    'FREQMAN/FRS.TXT' = '5dbc6f50f97588e968c63a96e0751a5101a3d9d03e13ae208e2b7b5b2e2043f3'
    'FREQMAN/MURS.TXT' = '53ee3d0fa219a67b5281cba2bb847fa46cab87df8ebadbeb64dd9df3e7276ef9'
    'FREQMAN/GSM-FR.TXT' = '03ac141c5dbd2968098f343d43de3304a6f3af5edc470e8c1a4921ad335f82a1'
    'FREQMAN/CB_BAND_E_GER_1.TXT' = '9a54ccd10f0f864d50bc515c9bee1b0772caf2766fd165c1ecf6925d9f26e284'
    'FREQMAN/CB_BAND_J.TXT' = '37d931f897a5ef754e6b82b5d2d9f0a739f5c47ffde7310ab2124d79ac7b537b'
    'FREQMAN/LPD433_1.TXT' = 'f321062ec615562f06b9a0d722f747e90ffdd30dae25c8a57f19e41f1d29664a'
    'FREQMAN/RECON_F0_LIST.TXT' = 'd1f0480efc0e70bb475f65605892749e355a93998d83b4188f639fadcb37b567'
    'FREQMAN/GMRS.TXT' = 'fa7089014a0aee0fef72611b9b5c414300976704cbc2f8c3ccc6b69787d0fe53'
    'FREQMAN/CB_BAND_F.TXT' = '50ca982bb754c3a0228b0391391ff025b623c19309c05d5a990fae0355d523d1'
    'FREQMAN/SCANNER.TXT' = '368f8a9137e0562832f1892d1a6f3ccd862f88952679572b8ec2ef2c04c85ce6'
    'FREQMAN/CB_BAND_E_GER_2.TXT' = '9851d76e5a09ff0be4a84e7ea6889929644b286351958c2b75b09fe5c964091c'
    'FREQMAN/DPMR446.TXT' = '96b4bed5057344213455ca82232021c2f89602d494536af28a6c348879b85357'
    'FREQMAN/POCSAG.TXT' = '992e760328e45971dccb27b82bba0d30082bc0af4284bde30ae3f50fa067a22b'
    'FREQMAN/MARINE_VHF.TXT' = 'bada8a912227ea4f512fe19611ccb664c1d85cf9dd5c19023f489a652a8eb012'
    'FREQMAN/FPV_ANALOG.TXT' = 'e99ba716b446a2e83ebd7a08242b715bf3e474d5520fc306e2f74a44c1829de0'
    'FREQMAN/LPD433_2.TXT' = 'f43444f78245de2e03a92078adf97ce1b9f9f230067291a0973dc7f1560c1df1'
    'FREQMAN/RADIOSONDE.TXT' = '45f48c2fab66ff813a2f58ab82b8ddf35417a0031468b962ff675da55f9ee47d'
    'FREQMAN/JAMMER_GSM_GPS.TXT' = '4e9ebf71a6ca391d0ff50187dee88a74b85070afefaa92d16bbcde79cedb2676'
    'FREQMAN/SSTV.TXT' = '7276e836037a8792da74558c001c62859ab1827a899e87ab5d720d0fef2ab379'
    'FREQMAN/CHIPD.TXT' = '9bf4b299ffbbab9338e2aee01c94ef5b11f7dcedbe7e997d81c78b5ce74ac8a6'
    'FREQMAN/ZARE_ZARE.TXT' = '12ed6c4a6115161dac767d1156295c66a605dcb59e4f83778db2bb83433a6ef1'
    'FREQMAN/PMR446.TXT' = '6f218b8a5d08b41fd4640a5af6a8e957909db2c865a7e11e40692b9e95bde96b'
    'FREQMAN/CB_BAND_G.TXT' = 'b16719843eb2dbb09f8f8ea3102d743c64fda4dcac4927c482813f113668489e'
    'FREQMAN/DETECTOR.TXT' = 'c1bd9ea6085235eeb6f73eb08bc5358972091dd181305a6090d36bd1cdb17da4'
    'FREQMAN/RADIOSONDE_EUCENTRAL.TXT' = 'cb2968a7debc59215772bc14253faee9eb4108fea0e7016426665f7a9e70233c'
    'FREQMAN/CB_BAND_H.TXT' = '4ca3163384cadb3a2838a3537c090b5e66583ddd891dfa49fdcdb3c34368a493'
    'FREQMAN/WEFAX_2.TXT' = '3e041ffddbc7b513e15a505be28919ede8f7203052fbc7969b1afc9f68a36cb4'
    'FREQMAN/JAMMER_WIFI.txt' = '54e348c7a90e44afb9c170fa2d95df383d940b9ea4966b95906542954f791bd0'
    'FREQMAN/FM_OIRT_BAND.TXT' = 'a38d2c634af56dbb21f424d0e4e5f3a8c8bff385eec294e770ba8d0e026b97eb'
    'FREQMAN/CB_UHF_AUSTRALIA.txt' = 'ecbc2cd1df5e2bc7058efefe40696c12e6e50e3c8a376aa621a38573bb5ebfde'
    'FREQMAN/HAM_2M_BAND.TXT' = '29744bb85a45193d77c6affde74d80dce76a02c9e5876c760a6161b593fedf46'
    'FREQMAN/DVB-T_FR.TXT' = 'd70863a859674714152c48446225ad3402e38dd36746b2b3ff869762fcac201a'
    'FREQMAN/ISM.TXT' = '0ef3632eb7fa2a5949268c2bfe4a6815e5d2e467ad52f2c7f77832c949adad1e'
    'FREQMAN/WLAN5_8.TXT' = 'b21921e04bb1ee5fca25e45159753f5d5ce6c8001f3f05a64bebd50f3a3aa136'
    'FREQMAN/HAM_70CM_BAND.TXT' = '62aaf81ef2e6d6f3bfd92711b88a1f78c22e9ceebedea400b1375bb6fe418c7f'
    'FREQMAN/RECON_F0_HOPLIST.TXT' = '1a710389b9e6472d870c3c428364e4027dbf1b8178898c0742e61089f3e2619e'
    'FREQMAN/OTHERS.TXT' = 'f4bc965dbc5467b7f066de295a5592b5830dea6e9c52060f36efd935f2f4250e'
    'FREQMAN/WATER_METERS.TXT' = 'cfcc79766e585e09ea76100d737cb9fa17c99cf6201debd571d000ce25d71dce'
    'ADSB/world_map.jpg' = 'ee1c0c4b5d75a1a696f5dd0d10dfaf33576a929584c439813fb7f3883f7377f0'
    'ADSB/world_map_2048.bin' = '314ab2462894fe0a09cdea9f9f46be03066fdc7dd9c2590d35b80f4420e3442f'
    'ADSB/airlines.db' = '1b76f9f506e95f627a11bacbf422efa4ea5fcf41523c6317ccc6be4e70eaf2c3'
    'ADSB/icao24.db' = '04d12d10718239de7114907797492daa7ba7b39876c61b7c6dfa755ddc121f70'
    'ADSB/About the new world_map.bin.url' = 'bae1dad3b11dae1d94f4cd758298a9dd3ba693dfe53a0653d26c4a3d914da91f'
    'ADSB/world_map.bin' = 'bb6f932dac78a5c6675cd183b62288f2947c1cdc26ac3967193c4d6d10ede5a8'
    'KEELOQKEYS/README.md' = 'eb79c133c23333a8dbb3bf65fdca17c8b2465bdc4eb04c8d24c86d8887cd7ae0'
    'KEELOQKEYS/MFCODES' = 'c81f5944fdee4d80915d2a22341c9617d000a78660f6fea9f766ee5aa451e10a'
    'LOOKINGGLASS/HAM_RADIO.TXT' = '56bede77d1f76068fc8e6d351fd5afda018406615e2c56f3f5357ca546897cf8'
    'LOOKINGGLASS/WIFI.TXT' = '3dc0c2918483d037628c5476c982f1deb011ca1ba42405fb563f0d6e5dbb054b'
    'LOOKINGGLASS/FULL.TXT' = '4870164b3f4e1f6efabe95fa16ab5cb1060c111501e6a36507cca0f4f266f420'
    'LOOKINGGLASS/ITU_DEFINED_BANDS.TXT' = '13afb5010248e7f3c1d454c8f49fca111a8e62a8d48fbeab82eebce50021dc24'
    'LOOKINGGLASS/LoRa.TXT' = '269fb6897f44474eaec0e889cf6887fdadc8a211df62b7a8981e5acc92a74c17'
    'LOOKINGGLASS/DECT.TXT' = 'f660698b0f68ff7cdf348108abdddd3432bd30092407951a49e0707492413dc6'
    'LOOKINGGLASS/MICS.TXT' = 'b1cf192cdbddbbe2e87f4d6745d55d420d77fe6308bc2492b9c480264d9ab2bc'
    'LOOKINGGLASS/AVIATION.TXT' = 'aeddcf25dd14a3a71f180e4430eb11b051ea28e8f406cae05370f798e6d8776a'
    'LOOKINGGLASS/BROADCAST_RADIO.TXT' = '71eff3fba400c06916f10885ad63db7ccb08cb82fca58dd06168fbe5f35fb216'
    'LOOKINGGLASS/AUS_UHF_CB.TXT' = '90a367be5b6a8d940e2fe4cbefb7e52fe194a38049d43494b78b4c49db8189b3'
    'LOOKINGGLASS/MARINE_BAND.TXT' = 'e04db7d1c6793ec9cd132106cddd7a584f6c0d4ec2ea622b56ee8f5f6081a745'
    'LOOKINGGLASS/NOAA_WEATHER_RADIO.TXT' = '99316554b064f668cc31172d949639ab6e6bcfe10bc648c7c70aa495525c7a02'
    'LOOKINGGLASS/CubeSats.TXT' = '478eb6ef2a8539aaf25755e9681f5576cc15aab85c91882528dfc2f844f49207'
    'LOOKINGGLASS/PAGERS.TXT' = '9644697e8c509f0e55d48bb5b35b6e562855d12621639790bcf72a63b4d5db82'
    'LOOKINGGLASS/RAILROAD.TXT' = 'b888c15e1dfb2c79095a01c3d0e29a4d17cfde209e1df57f47bd5689e4261457'
    'LOOKINGGLASS/MULTI_USE_RADIO_SERVICE_MURS.TXT' = '946bdaa88b52259a218a942c8a0de66d7f530ea22ffad9b59241aea70b35334f'
    'LOOKINGGLASS/KEYFOBS.TXT' = 'ff40201f222a35cc5c6af044349849582b7b95f91376ceaf45d45a87a3bfa16a'
    'LOOKINGGLASS/COMMON_PUBLIC_SERVICE_BANDS.TXT' = 'e052aa649e505e179cb974dfbf5001968710ccf3ca3d0c16e9efe4f6c282a200'
    'LOOKINGGLASS/FRSGMRS.TXT' = 'f196d974bc1ee914695ad2693a60d7f1ea61d14785a5da41dce75340a43ff074'
    'LOOKINGGLASS/RADIOSONDES.TXT' = 'ef8d581bc34a35ee00abd0f5091349c0550d4fc6cb6fefcfc36fdfa83118e018'
    'LOOKINGGLASS/433_MHz_BAND.TXT' = '61b6dfaba029304f245e704c018fc6a833124c4b94b34bde550b6571df5b6114'
    'LOOKINGGLASS/CITIZENS_BAND_RADIO.TXT' = 'cfe0e9a84561c0aec719d78a9c58d4fb7c96330c35928277aa95420642e0f2c8'
    'LOOKINGGLASS/WATER_METERS.TXT' = 'fdcb915342712dad468548133a53d88cab878b39070eec177e36bc49eb8d2c6d'
    'PLAYLIST/TESLAS.PPL' = '68de154313bdff34a6c8087a5db21a31842b4b4a9177b16a600d741d9e7bde99'
    'WAV/sexy.wav' = '9edd01593837d673d9e6129ce9ee2be93a4af9f035f3b90b6ec70768d05c4e71'
    'WAV/final countdown.wav' = 'a9c127daa0f8263a49828f4f0feaac8c0d5eedd31a272791484fc8b75c18dd27'
    'WAV/shopping_cart_unlock.wav' = '849f6d2fb784ea63f93d1a49504109b0d33af3f679deb2730f4a25315c0e344a'
    'WAV/trololol.wav' = '60a3f38f46dd64d62e34b3f97da5fa89c43cededfd682cebcb263c04224bba5e'
    'WAV/How to generate WAV files.url' = '488b9622db4fed7ff3241c89a7ce4dd3e6f10cbce7e5a751b8a5bf2ca0cc437d'
    'WAV/do not give up.wav' = '5320dad2e1a0354f3b49fd944a1bbff8cd7a3a1f4a482b4bcfc7c23f8d668483'
    'WAV/shopping_cart_lock.wav' = '09e15fdb0546c1a7b820f53e6e0c89bb4934e212fc04e4acb21630b0f4a78699'
    'WAV/thug life.wav' = '0b3865ea21af9c65b9d15d4bb7a287c6d21d10348153ada16b7c4eeb6561ca3d'
    'WAV/epic sax.wav' = 'f5c586ab7b5de4ea35a058b59127be66b5e81a63632bc115ad81ba1711a72005'
    'WAV/mission impossible.wav' = 'ca87a1f974279ea86b66e1037dc049b483316b4109be4dd5b8d550af833c1f27'
    'SAMPLES/LED/Aurora_RGB/MODE-.TXT' = 'b3ef61121334efe71ba1d05ca5db17e38a5ac4e97c54474787a7a6cd724cfd40'
    'SAMPLES/LED/Aurora_RGB/Q1.C16' = '9dcc7b3e0b54f2f8b616ccea69b3df0bedf21db93e51120d255c899c608364cb'
    'SAMPLES/LED/Aurora_RGB/FAN_AUTO.C16' = 'e094e7ff828e620b4d7e37d6d181ed0d6ba9a1050fbfa5bb3ddf5474601d54ca'
    'SAMPLES/LED/Aurora_RGB/Mode+.C16' = 'b938f9da40ff577765c16d948cae189c77e0d12f4b47a591c00391e5bd591559'
    'SAMPLES/LED/Aurora_RGB/Q4.TXT' = 'b3ef61121334efe71ba1d05ca5db17e38a5ac4e97c54474787a7a6cd724cfd40'
    'SAMPLES/LED/Aurora_RGB/M_B_sync.C16' = '6064f55dafef28af5fa86c099d9f4c1e921269944df923fa543c70719258253e'
    'SAMPLES/LED/Aurora_RGB/Q3.TXT' = 'b3ef61121334efe71ba1d05ca5db17e38a5ac4e97c54474787a7a6cd724cfd40'
    'SAMPLES/LED/Aurora_RGB/README.md' = '2f21dc0bdd6801cb11514508ab4cfcf914cb8346a0acb5dd517c58d595bd328d'
    'SAMPLES/LED/Aurora_RGB/Q5.C16' = '6b4e769f3b357ba1db2c9751d64393ec3b886e8e7c2ed02a0c811daef28cd201'
    'SAMPLES/LED/Aurora_RGB/BLUE.C16' = '33c24109b8f99d3ee668f245816649d01ed39094c54f213357df7f46785b06c0'
    'SAMPLES/LED/Aurora_RGB/GREEN.C16' = '461f6a1c64e73e1f13088d982bf2b1360dff68d3de9f2a43af1254da0d72f8d3'
    'SAMPLES/LED/Aurora_RGB/Mode+.TXT' = 'b3ef61121334efe71ba1d05ca5db17e38a5ac4e97c54474787a7a6cd724cfd40'
    'SAMPLES/LED/Aurora_RGB/POWER.C16' = '3204be6b4c353ed8a6e731c276d1c688dc43fd581e6fe8d857412e4b24869eb2'
    'SAMPLES/LED/Aurora_RGB/Q4.C16' = '2fee23dbabf2d56f92d0d8c965c91135240d02386f6255ed78975b5a885b52c9'
    'SAMPLES/LED/Aurora_RGB/RED.C16' = 'fecb035f71a173c4eb12115319392c630924bfc926b912de31ec6498c3890341'
    'SAMPLES/LED/Aurora_RGB/HOLD.C16' = 'cf40dab3f11d72b2946f8326fdc893fe6a2b2b59f54aee0c55cec13e637998e1'
    'SAMPLES/LED/Aurora_RGB/BLUE.TXT' = 'b3ef61121334efe71ba1d05ca5db17e38a5ac4e97c54474787a7a6cd724cfd40'
    'SAMPLES/LED/Aurora_RGB/LOCK.TXT' = 'b3ef61121334efe71ba1d05ca5db17e38a5ac4e97c54474787a7a6cd724cfd40'
    'SAMPLES/LED/Aurora_RGB/Q3.C16' = '0f96cc8ba1632fa9fd0c99a2a787f81afc4536e6e1fd6759411d88fc45e25d98'
    'SAMPLES/LED/Aurora_RGB/Q5.TXT' = 'b3ef61121334efe71ba1d05ca5db17e38a5ac4e97c54474787a7a6cd724cfd40'
    'SAMPLES/LED/Aurora_RGB/POWER.TXT' = 'b3ef61121334efe71ba1d05ca5db17e38a5ac4e97c54474787a7a6cd724cfd40'
    'SAMPLES/LED/Aurora_RGB/LOCK.C16' = 'c42511ed01f413537a899c7ff21e4f78296a5807c85ee3bbbff24d8cdf730aa3'
    'SAMPLES/LED/Aurora_RGB/Q2.TXT' = 'b3ef61121334efe71ba1d05ca5db17e38a5ac4e97c54474787a7a6cd724cfd40'
    'SAMPLES/LED/Aurora_RGB/Q2.C16' = 'b72d42aa5af8ee902d99ddce16671dd80c100d606c0ac5b3cdd1e52926a9298e'
    'SAMPLES/LED/Aurora_RGB/LED_SPEED.C16' = '5f65e57177dacae12ea8fffb83e0ed6d8b0e0b94fc02c7ce08ec71a0dcfa73fa'
    'SAMPLES/LED/Aurora_RGB/M_B_sync.TXT' = 'b3ef61121334efe71ba1d05ca5db17e38a5ac4e97c54474787a7a6cd724cfd40'
    'SAMPLES/LED/Aurora_RGB/MODE-.C16' = '34a0b7dccded1c7a316b76313d742c9df8dfbe6822c4e122bbc9d5b5206b373e'
    'SAMPLES/LED/Aurora_RGB/FAN_AUTO.TXT' = 'b3ef61121334efe71ba1d05ca5db17e38a5ac4e97c54474787a7a6cd724cfd40'
    'SAMPLES/LED/Aurora_RGB/Q1.TXT' = 'b3ef61121334efe71ba1d05ca5db17e38a5ac4e97c54474787a7a6cd724cfd40'
    'SAMPLES/LED/Aurora_RGB/HOLD.TXT' = 'b3ef61121334efe71ba1d05ca5db17e38a5ac4e97c54474787a7a6cd724cfd40'
    'SAMPLES/LED/Aurora_RGB/remote.jpeg' = 'f2a35668a5203584d9838d237cca4c70fe3f585bd144fb71aa91d38cded27395'
    'SAMPLES/LED/Aurora_RGB/FAN+-.TXT' = 'b3ef61121334efe71ba1d05ca5db17e38a5ac4e97c54474787a7a6cd724cfd40'
    'SAMPLES/LED/Aurora_RGB/GREEN.TXT' = 'b3ef61121334efe71ba1d05ca5db17e38a5ac4e97c54474787a7a6cd724cfd40'
    'SAMPLES/LED/Aurora_RGB/LED_SPEED.TXT' = 'b3ef61121334efe71ba1d05ca5db17e38a5ac4e97c54474787a7a6cd724cfd40'
    'SAMPLES/LED/Aurora_RGB/FAN+-.C16' = '59c57fa59bfc7861c164a5bc0eed3dff0054dd9f2b25fa6dbe6690d1d6bbb6ca'
    'SAMPLES/LED/Aurora_RGB/RED.TXT' = 'b3ef61121334efe71ba1d05ca5db17e38a5ac4e97c54474787a7a6cd724cfd40'
    'SAMPLES/README.md' = '626c6d49d6fc3d0fd338b57325847e9c9521c602f1dec5bf9950293d0d56ebab'
    'SAMPLES/HamptonBayFanOnOff.TXT' = '7ed20b8a411be9b04645192373782c313c3dcc9098302c153264791dd1ed8537'
    'SAMPLES/TeslaChargePort_EU_AU.TXT' = 'ee0f0d066364221e34b229fb668f8d3b696fd0aa20ef54b348ce35763bc29638'
    'SAMPLES/TeslaChargePort_EU_AU.C16' = '2befa80fbd8f64e0a9d91fa17eeb4c6189905c285fde91407b6e2d6e635164f8'
    'SAMPLES/TeslaChargePort_US.C16' = '2befa80fbd8f64e0a9d91fa17eeb4c6189905c285fde91407b6e2d6e635164f8'
    'SAMPLES/HamptonBayFanOnOff.C16' = 'aafb2f1fa726cce5b81b63d815b4b720c02673bd83004b12a261b822babc4154'
    'SAMPLES/TeslaChargePort_US.TXT' = 'f8c4693caad24c6a2af6ef1894b38cc980eb2d2f3fe6620825ca32fde14aaad6'
    'SPECTRUM/pepe.bmp' = 'd88b4316856a11d4f94f6a81bc3b106d439c6ce8c02d3a356097934d4bd95b00'
    'SPECTRUM/doge.bmp' = '98b685442f45c757ebb5f100823ef321b2cae0174539dd0f96782f85d1a78e69'
    'SPECTRUM/troll.bmp' = 'e48ca6d7ab814853305db650f4c513ebac99edad62cbbbbcb815e5223d9c1322'
    'SUBGHZ/flipper_tx_example.sub' = '822d81b6be61c0c7f30a06ddaac313e0fa89371df9f9d76afb1d41eb9f1628c5'
    'OOKFILES/OOK_EXAMPLE.OOK' = 'bd9010ea32d27465efa411ed70ea44d82b17c6e950764dabc9c6c4e366a87ffb'
    'WHIPCALC/ANTENNAS.TXT' = 'f16d865638dadb2b6f5021e7d6a0c4c8b323fcf96e297fb3a57bf6bc214d3d4e'
    'HOPPER/fobs_common.PHOP' = 'c03cdbdd3d59b3d7cd343558508df70b2452314fa1ee2a4e75b24934f8913761'
    'HOPPER/BLE_adv.PHOP' = '9f074d6caf6b0caff9a7681628c0e23f7c2405993901ad0d836baab4ca5fff48'
    'HOPPER/fobs.PHOP' = 'd2be7c90e248f71cf5191e4e65ee73a09ed4cfd967a960569dffbdcc9d1f13fb'
    'SSTV/320240BW.bmp' = '78734a39087c42c9ea8947701949ddc7bf0420dc66e1949aadffa2ddc7803cbb'
    'SSTV/sstvtest.bmp' = '05441245b1aa0af3a4a8672620c79f19b89c9ad070b636b9ecffdab3d05fa96b'
    'SSTV/320256C.bmp' = 'f15149f78222abe7f60aeadbef86e001f580ad93147210fa312b80abbc86b017'
    'KEELOQREMOTES/GW60_DOWN.KEELOQ' = '26e3929b7b18a8d26c5aad6f60528f051671a8fd918aa1c277ddfe4c2f78ca3f'
    'KEELOQREMOTES/GW60_UP.KEELOQ' = '8dec942e42cfa3a05d16b53637dc8605e81753b78a18078c5b0fc20d19f32569'
    'KEELOQREMOTES/GW60_STOP.KEELOQ' = '5e37da7cab8cb759226a9b8e5409fd876a22313764633f492cdf6d0c16ef20e6'
    'REMOTES/touchtunes.txt' = 'f7d2599103c54bcb59445badb13baefcc6fec89dee7c289d2a1f7382760792ac'
}
$legacy = @{
    'GPS/How to generate files for the GPS Sim.url' = '57a05d7d2010cffbb90c1ffae0ae1e65868df7292d39433f49757a609d413dcd'
    'FREQMAN/POCSAG.TXT' = '84ab8ed91f71ee7826db59b972affc0c4f9cbdd21d6da70e0fb2e901927d15bf'
    'FREQMAN/RADIOSONDE.TXT' = '3f9cc6a26b2aac7f4ff298f72122fa31ed339c423bfb184aaf4f6fa41580bdbf'
    'FREQMAN/CHIPD.TXT' = 'a074af87b3c41d12baf25e2c2c8c3c71edb4929a9ce4d679e031d5e41afa3ceb'
    'ADSB/airlines.db' = '78ac496ce792c95359267e913b71d07b3855a0845deb329769785223aec89464'
    'ADSB/icao24.db' = 'caadc7179c8998ce845b2d8c3737b25164a866d977e85b1f49cd0b51b60b5959'
    'SAMPLES/README.md' = 'a125c3482c4d9e13a1eb825eab7f075cd58855f409bc97bed6282b730a7090eb'
    'WHIPCALC/ANTENNAS.TXT' = '72c8a119aaed2fe9ee0c435cd610389e00226639720cb1c933377d376265220f'
}
function Get-Digest($Path) {
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
}
function Find-Card {
    foreach ($disk in [IO.DriveInfo]::GetDrives()) {
        if (!$disk.IsReady -or $disk.DriveFormat -ne 'FAT32') {continue}
        $marker = Join-Path $disk.RootDirectory.FullName 'APPS/sdusb.ppma'
        if ([IO.File]::Exists($marker) -and (Get-Digest $marker) -eq $markerHash) { $disk }
    }
}
function Update-Data($root,$archive,$free) {
    $plan = @()
    $keep = 0
    $same = 0
    [long]$needed = 0
    foreach ($entry in $archive.Entries) {
        $name = $entry.FullName
        if (!$entry.Name -or $name -match '^(APPS|FIRMWARE)/') {continue}
        if (!$new.ContainsKey($name)) { throw "Unexpected file $name" }
        $dest = Join-Path $root $name
        $old = $null
        if ([IO.File]::Exists($dest)) {
            if ($entry.Length -gt 50MB) { Write-Status "Checking $name. Large files can take several minutes." }
            $old = Get-Digest $dest
            if ($old -eq $new[$name]) { $same++; continue }
            if ($old -ne $legacy[$name] -and $old -ne $stock[$name]) { Write-Status "Preserving non-stock file $name"; $keep++; continue }
        }
        $needed += $entry.Length + 65536
        $plan += [pscustomobject]@{Entry=$entry; Dest=$dest; Old=$old}
    }
    if (($same+$keep+$plan.Count) -ne $new.Count) {throw 'Archive inventory mismatch.'}
    Write-Status "Current $same | preserved custom or unknown $keep | pending $($plan.Count)"
    if ($needed -gt 0 -and $free -lt ($needed + 16MB)) {throw "Insufficient space. Allow $([Math]::Ceiling($needed/1MB)+16) MiB free."}
    if ($DryRun) { Write-Status 'Dry run complete. No card changes.'; return }
    if ($plan.Count -eq 0) { Write-Status 'No eligible changes.'; return }
    if ((Read-Host "Confirm $root is the PortaPack card. Type UPDATE to install data files") -cne 'UPDATE') {Write-Status 'Cancelled'; return}
    $index = 0
    foreach ($job in $plan) {
        $index++
        $name = $job.Entry.FullName
        $dest = $job.Dest
        Write-Status "[$index/$($plan.Count)] $name ($($job.Entry.Length) bytes)"
        $parent = [IO.Path]::GetDirectoryName($dest)
        $null = [IO.Directory]::CreateDirectory($parent)
        $tmp = Join-Path $parent ([guid]::NewGuid().ToString('N')+'.tmp')
        $prior = $tmp + '.old'
        try {
            Copy-Entry $job.Entry $tmp
            if ($job.Entry.Length -gt 50MB) { Write-Status '  Checking SD readback.' }
            if ((Get-Digest $tmp) -ne $new[$name]) {throw "Readback failed for $name"}
            if ($job.Old) {
                $backup = Join-Path $dir ('backup/'+$name)
                $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($backup))
                [IO.File]::Copy($dest,$backup)
                if ((Get-Digest $backup) -ne $job.Old) {throw "Backup mismatch for $name"}
                [IO.File]::Move($dest,$prior)
                try { [IO.File]::Move($tmp,$dest) }
                catch { [IO.File]::Move($prior,$dest); throw }
                [IO.File]::Delete($prior)
            } else { [IO.File]::Move($tmp,$dest) }
        } finally { if ([IO.File]::Exists($tmp)) { [IO.File]::Delete($tmp) } }
    }
    Write-Status "Finished. Verified $index installed and $same unchanged. Preserved $keep custom or unknown files."
}
function Sync-Data {
    $markerHash = Get-BytesDigest $apps['/APPS/sdusb.ppma']
    $zip = Get-Asset "COPY_TO_SDCARD_${model}_mayhem_$tag.zip"
    $archive = [IO.Compression.ZipFile]::OpenRead($zip)
    try {
        $new = @{}
        Write-Status 'Preparing SD data inventory. Large maps may take several minutes.'
        foreach ($entry in $archive.Entries) {
            $name = $entry.FullName
            if (!$entry.Name -or $name -match '^(APPS|FIRMWARE)/') {continue}
            if ($name -match '(^/|\\|:|(^|/)\.{1,2}(/|$)|[. ]/|[. ]$)' -or $entry.Length -gt 4294967295) {throw "Unsupported SD path $name"}
            if ($tag -eq 'v3.0.0' -and $model -eq 'hackrf' -and $stock.ContainsKey($name)) { $hash = $stock[$name] }
            else { $hash = Get-EntryDigest $entry }
            $new.Add($name,$hash)
        }
        if (!$new.Count) { throw 'No data files in the release.' }
        Write-Status "$($new.Count) data files in $tag."
        if ($DryRun) {return}
        $cards = @(Find-Card)
        if (!$cards.Count) {
            if ($serial) {
                Write-Status 'Starting SD over USB. Accept on the device if prompted.'
                try { $serial.Write("sd_over_usb`r"); Start-Sleep -Seconds 2 }
                catch { Write-Status $_.Exception.Message -Detail }
                finally { Close-Port }
            }
            Write-Status 'Waiting for FAT32 card. If needed start SD over USB manually or use a reader. Decline Windows format prompts.'
            for ($n=0;$n -lt 45;$n++) {
                Start-Sleep -Seconds 2
                $cards = @(Find-Card)
                if ($cards.Count) {break}
            }
        }
        if ($cards.Count -ne 1) {throw 'Need exactly one FAT32 card with the matching sdusb app. Run -Mode Apps first if missing.'}
        $disk = $cards[0]
        Write-Status "Card $($disk.Name) $($disk.VolumeLabel) with $([Math]::Floor($disk.AvailableFreeSpace/1MB)) MiB free."
        Update-Data $disk.RootDirectory.FullName $archive $disk.AvailableFreeSpace
    } finally {
        $archive.Dispose()
        if (!$DryRun) { Write-Host 'Safely eject the card in Windows before disconnecting.' }
    }
}
$writeStarted = $false
$flashVerified = $false
$toolsReady = $false
$board = ''
$model = ''
$usbSerial = ''
$radioVersion = ''
$base = Split-Path $dir -Parent
try {
    Write-Status "Mayhem updater | $Mode | DryRun=$DryRun | PowerShell $($PSVersionTable.PSVersion)"
    Write-Status "Log and backups: $dir"
    if ($env:OS -ne 'Windows_NT') {throw 'Run on Windows with one connected PortaPack.'}
    [Net.ServicePointManager]::SecurityProtocol = $oldTls -bor [Net.SecurityProtocolType]::Tls12
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $json = Join-Path $dir 'latest.json'
    Get-ReleaseFile 'https://api.github.com/repos/portapack-mayhem/mayhem-firmware/releases/latest' $json
    $release = Get-Content -LiteralPath $json -Raw -Encoding UTF8 | ConvertFrom-Json
    $tag = $release.tag_name
    if ($release.draft -or $release.prerelease -or $tag -cnotmatch '^v(\d+\.\d+\.\d+)$') {throw 'Unexpected stable release format.'}
    $target = [version]$Matches[1]
    Write-Status "Latest stable Mayhem $tag"
    $ports = @(Find-Mayhem)
    $radios = @(Get-Classic)
    if (!$ports.Count -and !$radios.Count) {
        Write-Status 'No Mayhem serial port. For legacy firmware choose HackRF on the device now. Check data cable and driver. Waiting 45 seconds.'
        for ($i=0;$i -lt 15;$i++) {
            Start-Sleep -Seconds 3
            $ports = @(Find-Mayhem)
            $radios = @(Get-Classic)
            if ($ports.Count -or $radios.Count) {break}
        }
    }
    if (($ports.Count + $radios.Count) -ne 1) {throw 'Connect exactly one supported device. DFU and USB disk modes cannot report firmware.'}
    if ($ports.Count) {
        Open-Mayhem $ports[0].Name
        $identity = Read-Identity
        $model = $identity.Model
        $installed = $identity.Version
    } else {
        Get-Tools
        $toolsReady = $true
        Read-Radio
        $installed = $radioVersion
        if ($board -eq 'hpro') { $model='hpro' }
    }
    $current = Get-VersionNumber $installed
    Write-Status "Installed $installed | stable $tag"
    if ($current -and $current -gt $target) {throw 'Installed firmware is newer. Downgrade refused.'}
    $needsFlash = $current -ne $target
    if (!$needsFlash) {Write-Status 'Already current. No firmware write needed.'}
    if ($Mode -eq 'Check') {return}
    if ($needsFlash -and $Mode -in 'Apps','Data') {throw 'Version mismatch. Use Full mode to update firmware first.'}
    if (!$needsFlash -and $Mode -eq 'Firmware') {return}
    if (!$model) {
        Write-Status 'Hardware family is ambiguous. H1/H2/H2+/H4/H4M with a standard HackRF One use hackrf. Do not proceed for incompatible H3 or vendor forks.'
        $model = (Read-Host 'Enter hackrf, portarf or hpro from the hardware label, or press Enter to stop').Trim().ToLowerInvariant()
        if ($model -notin 'hackrf','portarf','hpro') {throw 'Hardware family unconfirmed.'}
    }
    Write-Status "Selected $model for $tag. Back up the microSD separately. Only use official Mayhem-compatible hardware."
    if (!$current -and !$DryRun) {
        Write-Status "Cannot order $installed against stable $tag. Switching may downgrade or replace a custom build."
        if ((Read-Host 'Type MIGRATE only for a known compatible Mayhem build') -cne 'MIGRATE') {return}
    }
    $flashSize = @{hackrf=1048576; hpro=4194304; portarf=2097152}[$model]
    $tar = Get-Asset "OCI_${model}_mayhem_$tag.ppfw.tar"
    $apps = Get-AppSet $tar
    Write-Status "$($apps.Count) matching apps found."
    if ($needsFlash) {
        if (!$toolsReady) {Get-Tools}
        $image = "firmware_$model.bin"
        $imagePath = Join-Path $dir $image
        if ((Get-Item -LiteralPath $imagePath).Length -ne $flashSize -or (Get-Digest $imagePath) -ne $tarHash) { throw 'Firmware packages disagree or flash size is unsupported.' }
        if ($serial -and !$DryRun) {
            if ((Read-Host 'Type SWITCH to enter HackRF mode for backup. This does not flash') -cne 'SWITCH') {return}
            $serial.Write("hackrf`r")
            Start-Sleep -Milliseconds 500
            Close-Port
            Write-Status 'Waiting for HackRF mode. Select it manually if needed.'
            for ($n=0;$n -lt 20;$n++) {Start-Sleep -Seconds 3; if (@(Get-Classic).Count) {break}}
            Read-Radio
            if ((Get-VersionNumber $radioVersion) -ne $current -or (!$current -and $installed -ne $radioVersion)) {throw "Radio version changed to $radioVersion. Check device before retrying."}
        }
        if ($serial) { Write-Status 'Serial dry run verified release files. Backup and radio checks require HackRF mode.' }
        else {
            if (($model -eq 'hpro') -ne ($board -eq 'hpro')) {throw 'Radio board and package disagree.'}
            Write-Status "Reading $flashSize bytes of original flash."
            $before = Read-Flash 'backup.bin'
            Write-Status "Backup $dir\backup.bin SHA256 $before"
            if (!$DryRun) {
                if ($before -eq $tarHash) {throw 'Flash already matches the target but version differs. Restart the device before retrying.'}
                Write-Status "Target $model serial $usbSerial | $installed -> $tag | keep USB and power connected."
                if ((Read-Host 'Confirm the hardware and type FLASH to write once') -cne 'FLASH') {Write-Status 'Cancelled before writing.';return}
                Assert-OneRadio
                if ((Get-Digest $imagePath) -ne $tarHash) {throw 'Firmware file changed.'}
                $writeStarted = $true
                $null = Invoke-Utility 'hackrf_spiflash.exe' "-d $usbSerial -w $image"
                Write-Status 'Verifying flash before reset.'
                if ((Read-Flash 'readback.bin') -ne $tarHash) {throw 'Firmware verification failed. Reset withheld.'}
                $flashVerified = $true
                Write-Status 'Flash readback verified. Waiting for Mayhem to boot.'
                try { $null = Invoke-Utility 'hackrf_spiflash.exe' "-d $usbSerial -R" }
                catch {Write-Status 'Auto reset unavailable. Restart normally now and leave at the Mayhem menu.'}
                Wait-Mayhem
            }
        }
    }
    if ($DryRun) {
        if ($Mode -in 'Full','Data') {Sync-Data}
        Write-Status 'Dry run complete. No device writes.'
        return
    }
    if ($Mode -eq 'Firmware') {return}
    if (!$serial) {
        Write-Status 'Return to the standalone Mayhem menu. Waiting for the serial port.'
        Wait-Mayhem
    }
    if ($Mode -in 'Full','Apps') {
        if ((Read-Host 'Type APPS to replace matching app files, or press Enter to skip') -ceq 'APPS') {
            Assert-MayhemOK 'mkdir /APPS'
            $count = 0
            foreach ($path in ($apps.Keys | Sort-Object)) {
                $count++
                Write-Status "[$count/$($apps.Count)] $path"
                Copy-MayhemPackage $path $apps[$path]
            }
            Write-Status "Readback verified for $count apps."
        } else {Write-Status 'Apps skipped.'}
    }
    if ($Mode -eq 'Data' -or ($Mode -eq 'Full' -and (Read-Host 'Type DATA for the full SD resources including maps, or Enter to skip') -ceq 'DATA')) {Sync-Data}
} catch {
    Write-Status "ERROR $($_.Exception.Message) $($_.ScriptStackTrace)"
    if ($writeStarted -and !$flashVerified) {Write-Status 'Flash unverified. Keep connected. No automatic retry or reset. Preserve the backup.'}
    elseif ($flashVerified) {Write-Status 'Firmware readback passed. After normal boot resume using -Mode Apps or -Mode Data.'}
    else {Write-Status 'No firmware write attempted.'}
    throw
} finally {
    Close-Port
    [Net.ServicePointManager]::SecurityProtocol = $oldTls
}
