#Requires -Version 5.1
#Requires -RunAsAdministrator
[CmdletBinding()]
param([switch]$SelfTest,[switch]$UpgradeOnly)
$version='2026.12.22'
$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
if (-not [Environment]::Is64BitOperatingSystem -or $env:PROCESSOR_ARCHITECTURE -ne 'AMD64') { throw 'Windows x64 PowerShell required.' }
if ([Environment]::OSVersion.Version.Build -lt 17763) { throw 'Windows Server 2019 / Windows 10 1809 or newer required.' }
$root = Join-Path $env:ProgramData 'SingboxDeployWindows'
if ($SelfTest) { $root = Join-Path $env:ProgramData ('SingboxDeployTest-' + [guid]::NewGuid().ToString('N')) }
$nodes = Join-Path $root 'nodes'
$prefix = if ($SelfTest) { 'SBDW-Test-' + [guid]::NewGuid().ToString('N').Substring(0,8) + '-' } else { 'SBDW-' }
$utf8 = New-Object System.Text.UTF8Encoding($false)
function Write-Text($Path,$Text) { [IO.File]::WriteAllText($Path,$Text,$utf8) }
function Json($Object) { ConvertTo-Json -InputObject $Object -Depth 30 }
function Random-Bytes([int]$Length) {
    $bytes = New-Object byte[] $Length
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
    return ,$bytes
}
function Hex([byte[]]$Bytes) { [BitConverter]::ToString($Bytes).Replace('-','').ToLowerInvariant() }
function B64([byte[]]$Bytes) { [Convert]::ToBase64String($Bytes) }
function B64Url([byte[]]$Bytes) { (B64 $Bytes).TrimEnd('=').Replace('+','-').Replace('/','_') }
function Escape($Value) { [uri]::EscapeDataString([string]$Value) }
function Assert-Link([string]$Link,[string]$Protocol,[int]$Port) {
    if ([string]::IsNullOrWhiteSpace($Link) -or $Link -match '\s' -or $Link -match '%(?![0-9a-fA-F]{2})') { throw 'Invalid link: whitespace or encoding.' }
    $uuid = '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
    if ($Protocol -eq 'vmess') {
        if (-not $Link.StartsWith('vmess://')) { throw 'Invalid VMess scheme.' }
        $v = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Link.Substring(8))) | ConvertFrom-Json
        if ($v.id -notmatch $uuid -or [int]$v.port -ne $Port -or -not $v.add) { throw 'Invalid VMess payload.' }
        return
    }
    $scheme = switch ($Protocol) { 'reality' {'vless'} 'xhttp' {'vless'} 'ss2022' {'ss'} default {$Protocol} }
    $u=$null
    if (-not [uri]::TryCreate($Link,[UriKind]::Absolute,[ref]$u) -or $u.Scheme -ne $scheme -or -not $u.Host -or $u.Port -ne $Port -or -not $u.UserInfo) { throw 'Invalid URI or endpoint.' }
    $q=@{}
    foreach ($pair in ($u.Query.TrimStart('?') -split '&')) {
        if (-not $pair) { continue }
        $parts=$pair -split '=',2
        if ($parts.Count -ne 2 -or $q.ContainsKey($parts[0])) { throw 'Invalid query.' }
        $q[$parts[0]]=[uri]::UnescapeDataString($parts[1])
    }
    switch ($Protocol) {
        {$_ -in @('reality','xhttp')} {
            if ($u.UserInfo -notmatch $uuid -or $q.security -ne 'reality' -or $q.pbk -notmatch '^[A-Za-z0-9_-]{43}$' -or $q.sid -notmatch '^[A-Fa-f0-9]{16}$' -or -not $q.sni) { throw 'Invalid REALITY URI.' }
            if ($Protocol -eq 'reality' -and ($q.type -ne 'tcp' -or $q.flow -ne 'xtls-rprx-vision')) { throw 'Invalid TCP parameters.' }
            if ($Protocol -eq 'xhttp' -and ($q.type -ne 'xhttp' -or -not $q.path)) { throw 'Invalid XHTTP parameters.' }
        }
        'hysteria2' { if ($q.pinSHA256 -notmatch '^[A-Fa-f0-9]{64}$' -or -not $q.sni) { throw 'Missing certificate pin.' } }
        'tuic' { $c=$u.UserInfo -split ':',2; if ($c.Count -ne 2 -or $c[0] -notmatch $uuid -or -not $c[1]) { throw 'Invalid TUIC credentials.' } }
        'ss2022' { $c=[uri]::UnescapeDataString($u.UserInfo) -split ':',2; if ($c.Count -ne 2 -or $c[0] -ne '2022-blake3-aes-128-gcm' -or [Convert]::FromBase64String($c[1]).Length -ne 16) { throw 'Invalid SS2022 credentials.' } }
    }
}
function Read-NodeLink($Node) {
    $link=[IO.File]::ReadAllText((Join-Path $Node.dir 'link.txt'))
    Assert-Link $link $Node.protocol $Node.port
    return $link
}
function Export-Link($Node) {
    $link=Read-NodeLink $Node
    $exports=Join-Path $root 'exports'
    New-Item -ItemType Directory -Force -Path $exports | Out-Null
    $file=Join-Path $exports ($Node.id+'.txt')
    Write-Text $file $link
    Write-Text (Join-Path $exports 'latest.txt') $link
    if ([IO.File]::ReadAllText($file) -cne $link) { throw 'TXT round-trip failed.' }
    Write-Host "Validated TXT: $file"
    Write-Host "Latest TXT: $(Join-Path $exports 'latest.txt')"
    return $file
}
function Get-QrLibrary {
    $dll=Join-Path $root 'QRCoder-1.6.0.dll'
    $hash='5ae2792c76262943a4e34140bbd64b2aa7d9ed5c5822680c00d9eaa322412680'
    if (-not (Test-Path $dll)) {
        $stage=Join-Path $root ('qr-download-'+[guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory $stage | Out-Null
        try {
            $zip=Join-Path $stage 'qrcoder.zip'
            Invoke-WebRequest -UseBasicParsing -Uri 'https://api.nuget.org/v3-flatcontainer/qrcoder/1.6.0/qrcoder.1.6.0.nupkg' -OutFile $zip -TimeoutSec 90
            if ((Get-FileHash $zip -Algorithm SHA256).Hash -ne 'd84bffe9decf1fa2b8755610407959f998209029c3b6b95a1b282ceb9983a36f') { throw 'QR package SHA256 mismatch.' }
            Expand-Archive -LiteralPath $zip -DestinationPath (Join-Path $stage 'unpack')
            $source=Join-Path $stage 'unpack\lib\net40\QRCoder.dll'
            if ((Get-FileHash $source -Algorithm SHA256).Hash -ne $hash) { throw 'QR DLL SHA256 mismatch.' }
            Copy-Item -LiteralPath $source -Destination $dll
        } finally { Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue }
    }
    if ((Get-FileHash $dll -Algorithm SHA256).Hash -ne $hash) { throw 'QR DLL SHA256 mismatch.' }
    if (-not ('QRCoder.QRCodeGenerator' -as [type])) { Add-Type -LiteralPath $dll }
}
function Export-Qr($Node) {
    $link=Read-NodeLink $Node
    $file=Export-Link $Node
    $png=[IO.Path]::ChangeExtension($file,'png')
    Get-QrLibrary
    $gen=New-Object QRCoder.QRCodeGenerator
    $data=$null; $qr=$null
    try {
        $data=$gen.CreateQrCode($link,[QRCoder.QRCodeGenerator+ECCLevel]::M)
        $qr=New-Object QRCoder.PngByteQRCode -ArgumentList $data
        $bytes=$qr.GetGraphic(8)
        if ($bytes.Length -lt 8 -or [BitConverter]::ToString($bytes,0,8) -ne '89-50-4E-47-0D-0A-1A-0A') { throw 'Invalid PNG.' }
        [IO.File]::WriteAllBytes($png,$bytes)
        Write-Host "Local QR PNG: $png"
        return $png
    } finally { if ($qr) {$qr.Dispose()}; if ($data) {$data.Dispose()}; $gen.Dispose() }
}
function Core-Run($Exe,[string[]]$Arguments) {
    $out = & $Exe @Arguments
    if ($LASTEXITCODE -ne 0) { throw "Core command failed ($LASTEXITCODE): $($Arguments[0])" }
    return ($out -join [Environment]::NewLine)
}
function Init-Root {
    if (Test-Path $root) {
        if ((Get-Item $root -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Unsafe root path.' }
    } else { New-Item -ItemType Directory -Path $root | Out-Null }
    & icacls.exe $root /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'Cannot protect the installation directory.' }
    New-Item -ItemType Directory -Force -Path $nodes | Out-Null
}
# Versions and SHA256 values from the official GitHub release asset metadata.
$releases = @{
    'sing-box' = @{ version='1.14.9'; url='https://github.com/SagerNet/sing-box/releases/download/v1.14.9/sing-box-1.14.9-windows-amd64.zip'; sha='51fe912f6b357aca1863a747e9e521603c922fdc1557eecbef5f1271186c76f1'; exe='sing-box.exe' }
    'xray' = @{ version='26.11.9'; url='https://github.com/XTLS/Xray-core/releases/download/v26.11.9/Xray-windows-64.zip'; sha='1262522266337b824f07beb8e1375786b437683b3890105469088f8e17e0a69d'; exe='xray.exe' }
}
function Get-Core([string]$Core) {
    $r = $releases[$Core]
    $dest = Join-Path $root ($Core + '-' + $r.version)
    $exe = Join-Path $dest $r.exe
    if (Test-Path $exe) {
        $null = Core-Run $exe @('version')
        return $exe
    }
    $stage = Join-Path $root ('download-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory $stage | Out-Null
    try {
        $zip = Join-Path $stage 'core.zip'
        Write-Host "Downloading $Core $($r.version)..."
        Invoke-WebRequest -UseBasicParsing -Uri $r.url -OutFile $zip -TimeoutSec 180
        if ((Get-FileHash -Algorithm SHA256 $zip).Hash -ne $r.sha) { throw 'Official ZIP SHA256 mismatch.' }
        $unzip = Join-Path $stage 'unzip'
        Expand-Archive -LiteralPath $zip -DestinationPath $unzip
        $found = @(Get-ChildItem $unzip -Recurse -File -Filter $r.exe)
        if ($found.Count -ne 1) { throw 'Unexpected archive structure.' }
        $null = Core-Run $found[0].FullName @('version')
        if (Test-Path $dest) { throw 'Incomplete core directory exists; inspect manually.' }
        Move-Item -LiteralPath $found[0].DirectoryName -Destination $dest
        return $exe
    } finally { Remove-Item $stage -Recurse -Force -ErrorAction SilentlyContinue }
}
function Get-Nodes {
    foreach ($dir in (Get-ChildItem $nodes -Directory)) {
        $meta = Join-Path $dir.FullName 'node.json'
        if (Test-Path $meta) { Get-Content -Raw $meta | ConvertFrom-Json }
    }
}
function New-Port {
    $reserved = @((Get-Nodes) | ForEach-Object { $_.port })
    for ($i=0; $i -lt 200; $i++) {
        # Avoid the default Windows dynamic port range (49152-65535).
        $p = Get-Random -Minimum 20000 -Maximum 49000
        if ($p -in $reserved) { continue }
        if (Get-NetTCPConnection -LocalPort $p -ErrorAction SilentlyContinue) { continue }
        if (Get-NetUDPEndpoint -LocalPort $p -ErrorAction SilentlyContinue) { continue }
        return $p
    }
    throw 'Could not find an unused port.'
}
function Reality-Keys($Exe,$Core) {
    $s = if ($Core -eq 'xray') { Core-Run $Exe @('x25519') } else { Core-Run (Get-Core 'xray') @('x25519') }
    $pr = [regex]::Match($s,'(?im)^\s*Private\s*Key\s*:\s*([A-Za-z0-9_-]{43})\s*$')
    $pu = [regex]::Match($s,'(?im)^\s*(?:Public\s*Key|Password(?:\s*\(PublicKey\))?)\s*:\s*([A-Za-z0-9_-]{43})\s*$')
    if (-not ($pr.Success -and $pu.Success)) { throw 'Unrecognized REALITY key output.' }
    @{ private=$pr.Groups[1].Value; public=$pu.Groups[1].Value }
}
function New-Tls($Exe,$Dir,$ServerName) {
    $pem = Core-Run $Exe @('generate','tls-keypair','--months','12',$ServerName)
    $cert = [regex]::Match($pem,'(?s)-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----').Value
    $key = [regex]::Match($pem,'(?s)-----BEGIN (?:[A-Z]+ )?PRIVATE KEY-----.*?-----END (?:[A-Z]+ )?PRIVATE KEY-----').Value
    if (-not $cert -or -not $key) { throw 'Invalid generated certificate.' }
    $cp = Join-Path $Dir 'cert.pem'; $kp = Join-Path $Dir 'key.pem'
    Write-Text $cp ($cert + [Environment]::NewLine)
    Write-Text $kp ($key + [Environment]::NewLine)
    $der = [Convert]::FromBase64String(($cert -replace '-----[^-]+-----','' -replace '\s',''))
    $sha = [Security.Cryptography.SHA256]::Create()
    try { $pin = Hex ($sha.ComputeHash($der)) } finally { $sha.Dispose() }
    @{ settings=@{enabled=$true;certificate_path=$cp;key_path=$kp;alpn=@('h3')}; pin=$pin }
}
function Check-Config($Core,$Exe,$Config) {
    if ($Core -eq 'xray') { $null = Core-Run $Exe @('run','-test','-config',$Config) }
    else { $null = Core-Run $Exe @('check','-c',$Config) }
}
function Test-Listening($Node) {
    $expected = [IO.Path]::GetFullPath($Node.exe)
    foreach ($proto in $Node.networks) {
        $ep = if ($proto -eq 'TCP') { @(Get-NetTCPConnection -LocalPort $Node.port -State Listen -ErrorAction SilentlyContinue) } else { @(Get-NetUDPEndpoint -LocalPort $Node.port -ErrorAction SilentlyContinue) }
        $owned = @($ep | Where-Object {
            $proc = Get-Process -Id $_.OwningProcess -ErrorAction SilentlyContinue
            $proc -and $proc.Path -eq $expected
        })
        if ($owned.Count -eq 0) { return $false }
    }
    return $true
}
function Wait-Node($Node) {
    for ($i=0;$i -lt 20;$i++) {
        if ((Get-ScheduledTask -TaskName $Node.task).State -eq 'Running' -and (Test-Listening $Node)) { return }
        Start-Sleep -Seconds 1
    }
    throw 'Core failed to listen. Inspect node log and Task Scheduler.'
}
function Remove-Node($Node) {
    $task = Get-ScheduledTask -TaskName $Node.task -ErrorAction SilentlyContinue
    if ($task) {
        if ($task.State -eq 'Running') { Stop-ScheduledTask -TaskName $Node.task }
        Unregister-ScheduledTask -TaskName $Node.task -Confirm:$false
    }
    foreach ($proto in $Node.networks) {
        Remove-NetFirewallRule -Name ($Node.task + '-' + $proto) -ErrorAction SilentlyContinue
    }
    if (Test-Path $Node.dir) { Remove-Item -LiteralPath $Node.dir -Recurse -Force }
}
function Add-Node([ValidateSet('reality','xhttp','hysteria2','ss2022','tuic','vmess')][string]$Protocol,[string]$Server,[string]$Sni='www.microsoft.com') {
    $parsed = $null
    if (-not [Net.IPAddress]::TryParse($Server,[ref]$parsed) -or $parsed.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork) { throw 'Enter a public IPv4 address.' }
    if ($Sni -notmatch '^[a-zA-Z0-9][a-zA-Z0-9.-]+\.[a-zA-Z]{2,}$') { throw 'Enter a valid DNS hostname for REALITY.' }
    $id = [guid]::NewGuid().ToString('N').Substring(0,12)
    $dir = Join-Path $nodes $id
    $taskName = $prefix + $id
    $port = New-Port
    $core = if ($Protocol -eq 'xhttp') { 'xray' } else { 'sing-box' }
    $exe = Get-Core $core
    $nets = switch ($Protocol) { 'hysteria2' {@('UDP')} 'tuic' {@('UDP')} 'ss2022' {@('TCP','UDP')} default {@('TCP')} }
    $nets = @($nets)
    $uuid = [guid]::NewGuid().ToString()
    $password = B64Url (Random-Bytes 24)
    $name = "Windows-$Protocol-$id"
    $label = Escape $name
    $endpoint = "${Server}:$port"
    $listen = if ($SelfTest) {'127.0.0.1'} else {'0.0.0.0'}
    $config = Join-Path $dir 'config.json'
    $log = Join-Path $dir 'core.log'
    $node = @{ id=$id; protocol=$Protocol; core=$core; exe=$exe; dir=$dir; config=$config; task=$taskName; port=$port; networks=$nets; name=$name; log=$log }
    New-Item -ItemType Directory $dir | Out-Null
    $madeTask = $false
    $madeRules = @()
    try {
        $in = @{type=$Protocol;tag='in';listen=$listen;listen_port=$port}
        $client = @{name=$name;server=$Server;port=$port}
        $clientType = $Protocol
        switch ($Protocol) {
            'reality' {
                $keys = Reality-Keys $exe $core
                $sid = Hex (Random-Bytes 8)
                $in.type='vless'
                $in.users=@(@{uuid=$uuid;flow='xtls-rprx-vision'})
                $in.tls=@{enabled=$true;server_name=$Sni;reality=@{enabled=$true;handshake=@{server=$Sni;server_port=443};private_key=$keys.private;short_id=@($sid)}}
                $link="vless://$uuid@${endpoint}?encryption=none&security=reality&type=tcp&flow=xtls-rprx-vision&sni=$Sni&fp=chrome&pbk=$($keys.public)&sid=${sid}#$label"
                $clientType='vless'; $client.user_id=$uuid; $client.flow='xtls-rprx-vision'; $client.transport=@{tls=@{sni=$Sni;reality=@{public_key=$keys.public;short_id=$sid}}}
            }
            'xhttp' {
                $keys = Reality-Keys $exe $core
                $sid = Hex (Random-Bytes 8)
                $path = '/' + (Hex (Random-Bytes 12))
                $in = @{listen=$listen;port=$port;protocol='vless';settings=@{clients=@(@{id=$uuid});decryption='none'};streamSettings=@{network='xhttp';security='reality';realitySettings=@{show=$false;target="${Sni}:443";serverNames=@($Sni);privateKey=$keys.private;shortIds=@($sid)};xhttpSettings=@{path=$path;mode='auto'}}}
                $link="vless://$uuid@${endpoint}?encryption=none&security=reality&type=xhttp&mode=auto&path=$(Escape $path)&sni=$Sni&fp=chrome&pbk=$($keys.public)&sid=${sid}#$label"
                $client = $null
            }
            'hysteria2' {
                $tls = New-Tls $exe $dir 'singbox.local'
                $in.users=@(@{password=$password}); $in.tls=$tls.settings
                $link="hysteria2://$password@${endpoint}?sni=singbox.local&pinSHA256=$($tls.pin)#$label"
                $client.auth=$password; $client.sni='singbox.local'; $client.fingerprint_sha256=$tls.pin
            }
            'tuic' {
                $tls = New-Tls $exe $dir 'singbox.local'
                $in.users=@(@{uuid=$uuid;password=$password}); $in.congestion_control='cubic'; $in.tls=$tls.settings
                $link="tuic://${uuid}:$password@${endpoint}?sni=singbox.local&alpn=h3&congestion_control=cubic&udp_relay_mode=native#$label"
                $client.uuid=$uuid; $client.password=$password; $client.sni='singbox.local'; $client.alpn=@('h3'); $client.udp_relay_mode='native'; $client.fingerprint_sha256=$tls.pin
            }
            'ss2022' {
                $in.type='shadowsocks'; $in.method='2022-blake3-aes-128-gcm'; $in.password=B64 (Random-Bytes 16)
                $link="ss://$(Escape $in.method):$(Escape $in.password)@${endpoint}#$label"
                $clientType='shadowsocks'; $client.method=$in.method; $client.password=$in.password
            }
            'vmess' {
                $in.users=@(@{uuid=$uuid;alterId=0})
                $v=@{v='2';ps=$name;add=$Server;port=[string]$port;id=$uuid;aid='0';scy='auto';net='tcp';type='none';host='';path='';tls=''}
                $link='vmess://' + (B64 ([Text.Encoding]::UTF8.GetBytes((Json $v))))
                $client.user_id=$uuid; $client.security='auto'; $client.legacy=$false
            }
        }
        $cfg = if ($core -eq 'xray') { @{log=@{loglevel='warning';error=$log};inbounds=@($in);outbounds=@(@{protocol='freedom';tag='direct'})} } else { @{log=@{level='warn';output=$log;timestamp=$true};inbounds=@($in);outbounds=@(@{type='direct';tag='direct'})} }
        Write-Text $config (Json $cfg)
        Check-Config $core $exe $config
        Assert-Link $link $Protocol $port
        Write-Text (Join-Path $dir 'link.txt') $link
        if ($client) {
            $entry = @{}; $entry[$clientType]=$client
            Write-Text (Join-Path $dir 'egern.json') (Json @{proxies=@($entry)})
        }
        Write-Text (Join-Path $dir 'node.json') (Json $node)
        $arg = if ($core -eq 'xray') { 'run -config "'+$config+'"' } else { 'run -c "'+$config+'"' }
        $action = New-ScheduledTaskAction -Execute $exe -Argument $arg -WorkingDirectory (Split-Path $exe)
        $trigger = New-ScheduledTaskTrigger -AtStartup
        $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
        $settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1) -MultipleInstances IgnoreNew -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
        Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings | Out-Null
        $madeTask=$true
        Start-ScheduledTask -TaskName $taskName
        Wait-Node ([pscustomobject]$node)
        if (-not $SelfTest) {
            foreach ($proto in $nets) {
                $ruleName = "$taskName-$proto"
                New-NetFirewallRule -Name $ruleName -DisplayName $ruleName -Direction Inbound -Action Allow -Enabled True -Protocol $proto -LocalPort $port -Program $exe | Out-Null
                $madeRules += $ruleName
            }
            Write-Host "Ready: $name ($($nets -join '/'))"
            Write-Host $link
            try { $null=Export-Link ([pscustomobject]$node) } catch { Write-Warning ('TXT export failed; node is running: '+$_.Exception.Message) }
            if ($Protocol -in @('hysteria2','tuic')) { Write-Host "Use the pinned certificate in egern.json; do not disable TLS verification." }
            if ($Protocol -eq 'xhttp') { Write-Host 'XHTTP requires a client supporting XHTTP; Egern support is not documented.' }
        }
        return [pscustomobject]$node
    } catch {
        if ($madeTask) {
            Stop-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
            Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
        }
        foreach ($rule in $madeRules) { Remove-NetFirewallRule -Name $rule -ErrorAction SilentlyContinue }
        if (Test-Path $log) { Write-Warning (Get-Content $log -Tail 10 | Out-String) }
        Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue
        throw
    }
}
function Install-LM {
    $installed = Join-Path $root 'windows.ps1'
    if ($PSCommandPath -ne $installed) {
        $stage=Join-Path $root ('windows-'+[guid]::NewGuid().ToString('N')+'.tmp')
        Copy-Item -LiteralPath $PSCommandPath -Destination $stage
        try {
            $tokens=$null; $errors=$null
            $null=[System.Management.Automation.Language.Parser]::ParseFile($stage,[ref]$tokens,[ref]$errors)
            if ($errors.Count) { throw 'New script has syntax errors.' }
            if (Test-Path $installed) {
                $backup=Join-Path $root ('windows.ps1.bak-'+[guid]::NewGuid().ToString('N'))
                [IO.File]::Replace($stage,$installed,$backup)
                Write-Host "Previous script backup: $backup"
            } else { Move-Item -LiteralPath $stage -Destination $installed }
        } finally { if (Test-Path $stage) { Remove-Item -LiteralPath $stage -Force } }
    }
    $launcher = Join-Path $root 'LM.cmd'
    Write-Text $launcher ('@echo off' + [Environment]::NewLine + 'powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0windows.ps1"')
    $path = [Environment]::GetEnvironmentVariable('Path','User')
    if ($root -notin @($path -split ';')) {
        [Environment]::SetEnvironmentVariable('Path',((@($path,$root) | Where-Object {$_}) -join ';'),'User')
    }
    Write-Host "LM installed: $launcher (new SSH session picks up PATH)"
}
function Select-Node {
    $all = @(Get-Nodes)
    for ($i=0;$i -lt $all.Count;$i++) {
        $n=$all[$i]; $state=(Get-ScheduledTask -TaskName $n.task -ErrorAction SilentlyContinue).State
        Write-Host "$($i+1). $($n.name) port=$($n.port) state=$state"
    }
    if ($all.Count -eq 0) { Write-Host 'No nodes.'; return }
    $selection=0
    if ([int]::TryParse((Read-Host 'Choose node number (0 cancel)'),[ref]$selection) -and $selection -ge 1 -and $selection -le $all.Count) { return $all[$selection-1] }
}
$mutex = New-Object Threading.Mutex($false,'Global\SingboxDeployWindows')
$locked=$false
try {
    $locked=$mutex.WaitOne(0)
    if (-not $locked) { throw 'Another LM session is active.' }
    Init-Root
    if ($SelfTest) {
        foreach ($p in @('reality','xhttp','hysteria2','ss2022','tuic','vmess')) {
            $n=Add-Node $p '127.0.0.1'
            if (-not (Test-Listening $n)) { throw "Self-test failed: $p" }
            $link=Read-NodeLink $n
            $file=Export-Link $n
            if ([IO.File]::ReadAllText($file) -cne $link) { throw 'Export mismatch.' }
            $rejected=$false
            try { Assert-Link ($link+[Environment]::NewLine) $n.protocol $n.port } catch { $rejected=$true }
            if (-not $rejected) { throw 'Whitespace validation failed.' }
            if ($p -eq 'reality') { $null=Export-Qr $n }
            Write-Host "PASS config + startup + socket + link + TXT: $p"
            Remove-Node $n
        }
        Write-Host 'ALL SIX PROTOCOLS PASSED'
        return
    }
    Install-LM
    if ($UpgradeOnly) { Write-Host 'LM updated; no node services changed.'; return }
    while ($true) {
        Write-Host ''
        Write-Host "==== LM Windows $version ===="
        Write-Host '1 VLESS REALITY   2 XHTTP REALITY   3 Hysteria2'
        Write-Host '4 Shadowsocks 2022   5 TUIC   6 VMess'
        Write-Host '7 List / links   8 Start / restart   9 Stop / disable autostart'
        Write-Host '10 Validate config   11 Logs   12 Delete node'
        Write-Host '13 Export TXT   14 Export QR PNG   15 Copy to server clipboard   0 Exit'
        $choice=Read-Host 'Choice'
        try {
            if ($choice -eq '0') { break }
            if ($choice -in @('1','2','3','4','5','6')) {
                $protocol=@('reality','xhttp','hysteria2','ss2022','tuic','vmess')[[int]$choice-1]
                $server=Read-Host 'Public IPv4 (blank = detect using api.ipify.org)'
                if (-not $server) { $server=[string](Invoke-RestMethod -Uri 'https://api.ipify.org' -TimeoutSec 15) }
                $sni='www.microsoft.com'
                if ($protocol -in @('reality','xhttp')) { $custom=Read-Host 'REALITY target hostname [www.microsoft.com]'; if ($custom) {$sni=$custom} }
                $null=Add-Node $protocol $server $sni
                continue
            }
            if ($choice -notin @('7','8','9','10','11','12','13','14','15')) { continue }
            $n=Select-Node
            if (-not $n) { continue }
            switch ($choice) {
                '7' { $link=Read-NodeLink $n; Write-Host $link; $null=Export-Link $n; $f=Join-Path $n.dir 'egern.json'; if (Test-Path $f) {Get-Content $f} }
                '13' { $null=Export-Link $n }
                '14' { $null=Export-Qr $n }
                '15' { Set-Clipboard -Value (Read-NodeLink $n); Write-Host 'Copied to SERVER clipboard (use RDP or SCP for your local PC).' }
                '8' { Check-Config $n.core $n.exe $n.config; Enable-ScheduledTask -TaskName $n.task | Out-Null; if ((Get-ScheduledTask -TaskName $n.task).State -eq 'Running') {Stop-ScheduledTask -TaskName $n.task; Start-Sleep -Seconds 2}; Start-ScheduledTask -TaskName $n.task; Wait-Node $n }
                '9' { Disable-ScheduledTask -TaskName $n.task | Out-Null; Stop-ScheduledTask -TaskName $n.task; Write-Host 'Stopped.' }
                '10' { Check-Config $n.core $n.exe $n.config; Write-Host 'Config OK' }
                '11' { if (Test-Path $n.log) {Get-Content $n.log -Tail 50} else {Write-Host 'No log yet.'}; Get-ScheduledTaskInfo -TaskName $n.task | Format-List }
                '12' { if ((Read-Host "Type DELETE to remove $($n.name)") -ceq 'DELETE') {Remove-Node $n} }
            }
        } catch { Write-Warning $_.Exception.Message }
    }
} finally {
    if ($SelfTest -and $locked -and (Test-Path $nodes)) {
        foreach ($n in @(Get-Nodes)) { Remove-Node $n }
        Remove-Item $root -Recurse -Force -ErrorAction SilentlyContinue
    }
    if ($locked) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
}
