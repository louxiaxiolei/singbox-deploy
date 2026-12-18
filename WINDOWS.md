# Windows LM (x64)

Independent of the Linux installer and relay scripts. Windows PowerShell 5.1,
administrator, Windows Server 2019 (build 17763) or later / Windows 10 1809 or
later on AMD64. Use a fully patched supported Windows edition. No changes to
SSH, RDP, Windows Update, Linux hosts or existing Linux LM.

## Install

In an elevated PowerShell session, download from this repository and run after
reviewing the script. The execution policy switch affects only the child
process.

    [Net.ServicePointManager]::SecurityProtocol=[Net.SecurityProtocolType]::Tls12; $f=Join-Path $env:TEMP 'singbox-windows.ps1'; Invoke-WebRequest -UseBasicParsing 'https://raw.githubusercontent.com/louxiaxiolei/singbox-deploy/main/windows.ps1' -OutFile $f; powershell.exe -NoProfile -ExecutionPolicy Bypass -File $f

Run `LM` after reconnecting SSH, or invoke the absolute launcher from PowerShell:
`& "$env:ProgramData\SingboxDeployWindows\LM.cmd"`. Each node has a distinct
random available port in 20000–48999, credentials, configuration, scheduled task
and program-specific firewall rules. Startup tasks run independently of RDP/SSH;
they are not Windows SCM services. Cores are downloaded only as needed, pinned
to versions with official release archive SHA-256 values and checked before use.
On addition failure, only the new node's task/rules/config are removed. Cached
verified binaries remain for reuse. The menu validates configs before starting,
shows logs and links, stops/disables autostart, and deletes individual nodes.

## Protocols

| Menu | Core | Transport | Client |
|---|---|---|---|
| 1 VLESS REALITY | sing-box | TCP | Egern share URI / config |
| 2 VLESS XHTTP REALITY | Xray | TCP | XHTTP-capable client; Egern support not documented |
| 3 Hysteria2 | sing-box | UDP | Egern pinned certificate config |
| 4 SS2022 | sing-box | TCP/UDP | Egern share URI / config |
| 5 TUIC | sing-box | UDP | Egern pinned certificate config |
| 6 VMess AEAD | sing-box | TCP | Egern share URI / config |

Menu 7 prints share URI and, where applicable, an Egern JSON configuration
snippet (JSON is YAML-compatible). Merge its proxies into your existing
configuration; do not replace your entire profile. HY2/TUIC generate a unique
12-month self-signed certificate: use fingerprint_sha256 from the snippet;
never disable verification. TUIC URI alone may not convey certificate pinning.
Server-side startup is not an end-to-end client or public-network test. Provider
TCP/UDP ingress must be allowed. REALITY requires a suitable reachable TLS
target; use an authorized target and confirm client compatibility.

Node credentials and cert private keys are private. Default storage is
ProgramData\SingboxDeployWindows, accessible to Administrators and SYSTEM. Do
not publish node link/config files. Logs have no automatic rotation; periodically
inspect disk use. Delete nodes through LM before manually removing the root
directory and its User PATH entry. No core auto-update is performed.

## Tests

`powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\windows.ps1 -SelfTest`
uses a unique temporary directory, loopback only, no firewall changes, tests
configuration, background startup and TCP/UDP listeners for each protocol then
cleans up. Requires administrator rights and access to official releases.
The workflow runs on Windows Server 2022. Actual Server 2019 and client
interoperability remain deployment checks.

References: https://sing-box.sagernet.org/configuration/inbound/ ,
https://xtls.github.io/config/transports/reality ,
https://xtls.github.io/config/transport ,
https://doc.egernapp.com/docs/configuration/proxies/ .
