# New-DCAuditBaselineGPO

Creates a Group Policy Object that gives every domain controller in a domain a complete
Advanced Audit Policy and properly sized event logs, in one command. Works in any domain:
it detects the domain, the PDC emulator and the Domain Controllers OU itself.

Companion to the NinjaOne script `ninja_Set_AuditLoggingBaseline.ps1`. The GPO uses the same
DC baseline, so the Ninja script (run with `auditOnly`) reports **COMPLIANT** once the GPO
applies, and flags any drift afterwards.

## Why a GPO for domain controllers

Domain controllers refresh Group Policy every 5 minutes. If any GPO applies Advanced Audit
Policy to them, Windows replaces local audit settings with the GPO's at each refresh, so a
script that sets audit policy locally on a DC is undone within minutes. The audit policy has
to live in a GPO. This script builds that GPO.

Out of the box, many domains audit very little on DCs. A typical finding: only Logon, Logoff,
Special Logon and User Account Management, with no Kerberos (4768/4769), NTLM (4776),
group membership changes (4728/4732/4756), process creation (4688), audit policy changes
(4719) or directory changes (5136), and a 128 MB Security log holding less than a day.

## What the GPO contains

| Area | Setting |
|---|---|
| Advanced Audit Policy | 31 subcategories (table below) |
| Security Options | Audit: Force audit policy subcategory settings to override category settings = **Enabled** |
| Event Log | Security **4000 MB**, System and Application **256 MB**, overwrite as needed |
| Administrative Templates | Include command line in process creation events (4688) = **Enabled** |
| Administrative Templates | PowerShell Script Block Logging (4104) = **Enabled** |

| Category | Subcategory | Setting |
|---|---|---|
| Account Logon | Credential Validation | Success and Failure |
| Account Logon | Kerberos Authentication Service | Success and Failure |
| Account Logon | Kerberos Service Ticket Operations | Success and Failure |
| Account Management | Computer Account Management | Success and Failure |
| Account Management | Other Account Management Events | Success and Failure |
| Account Management | Security Group Management | Success and Failure |
| Account Management | User Account Management | Success and Failure |
| Detailed Tracking | Plug and Play Events | Success |
| Detailed Tracking | Process Creation | Success |
| Detailed Tracking | Process Termination | Success |
| DS Access | Directory Service Access | Failure |
| DS Access | Directory Service Changes | Success |
| Logon/Logoff | Account Lockout | Success and Failure |
| Logon/Logoff | Group Membership | Success |
| Logon/Logoff | Logoff | Success |
| Logon/Logoff | Logon | Success and Failure |
| Logon/Logoff | Other Logon/Logoff Events | Success and Failure |
| Logon/Logoff | Special Logon | Success and Failure |
| Object Access | File Share | Failure |
| Object Access | Filtering Platform Connection | No Auditing |
| Object Access | Other Object Access Events | Success and Failure |
| Object Access | Removable Storage | No Auditing |
| Policy Change | Audit Policy Change | Success and Failure |
| Policy Change | Authentication Policy Change | Success |
| Policy Change | Filtering Platform Policy Change | No Auditing |
| Policy Change | MPSSVC Rule-Level Policy Change | Success |
| System | IPsec Driver | Success and Failure |
| System | Other System Events | Success and Failure |
| System | Security State Change | Success and Failure |
| System | Security System Extension | Success and Failure |
| System | System Integrity | Success and Failure |

## Before you run it: check what already applies to the DCs

Two kinds of existing GPO settings will conflict with this one. Find them first (read-only,
run on a DC as Domain Admin).

**1. GPOs that already define Advanced Audit Policy**

Settings spread across several GPOs may not merge the way you expect, so this GPO should be
the only one defining DC audit policy. The script also lists these at the end of every run.

```powershell
Get-ChildItem "$env:SystemRoot\SYSVOL\domain\Policies" -Recurse -Filter audit.csv -ErrorAction SilentlyContinue | ForEach-Object {
  $guid = [regex]::Match($_.FullName, '\{[0-9A-Fa-f-]{36}\}').Value.Trim('{}')
  $links = ([xml](Get-GPOReport -Guid $guid -ReportType Xml)).GPO.LinksTo | ForEach-Object { $_.SOMPath }
  "===== $((Get-GPO -Guid $guid).DisplayName)  |  Linked to: $($links -join '; ')"
  Import-Csv $_.FullName | Select-Object Subcategory, 'Inclusion Setting' | Format-Table -AutoSize | Out-String
}
```

**2. GPOs that set event log sizes**

Event log sizes can be set in two places, and either can shrink the logs below this baseline:

- *Computer Configuration > Policies > Windows Settings > Security Settings > Event Log*
  (stored in the GPO's `GptTmpl.inf`)
- *Computer Configuration > Policies > Administrative Templates > Windows Components > Event Log Service*
  (stored in `registry.pol`, applied to `HKLM\SOFTWARE\Policies\Microsoft\Windows\EventLog`)

```powershell
Get-ChildItem "$env:SystemRoot\SYSVOL\domain\Policies" -Recurse -Filter GptTmpl.inf -ErrorAction SilentlyContinue | ForEach-Object {
  $hit = $false; $out = @()
  foreach ($l in Get-Content $_.FullName) {
    if ($l -match '^\[(System|Security|Application) Log\]') { $hit = $true; $out += $l; continue }
    if ($l -match '^\[') { $hit = $false }
    if ($hit -and $l -match 'MaximumLogSize') { $out += "   $l" }
  }
  if ($out) {
    $guid = [regex]::Match($_.FullName, '\{[0-9A-Fa-f-]{36}\}').Value.Trim('{}')
    $links = ([xml](Get-GPOReport -Guid $guid -ReportType Xml)).GPO.LinksTo | ForEach-Object { $_.SOMPath }
    "===== $((Get-GPO -Guid $guid).DisplayName)  |  Linked to: $($links -join '; ')"; $out; ''
  }
}
```

`MaximumLogSize` is in KB. A GPO linked to the **domain root** applies to DCs too, but an
OU-linked GPO (this one) wins over it unless the domain-level link is **Enforced**. Member
server OUs often carry their own small sizes (30 MB is common); those don't affect DCs but
are worth fixing separately (see *Member servers* below).

## Usage

```powershell
.\New-DCAuditBaselineGPO.ps1 -WhatIf     # list every step, change nothing
.\New-DCAuditBaselineGPO.ps1             # create the GPO, unlinked
.\New-DCAuditBaselineGPO.ps1 -Link       # create (or reuse) and link to Domain Controllers at order 1
```

| Parameter | Default | Purpose |
|---|---|---|
| `-GpoName` | `Computer - DC Audit Baseline` | GPO name. Re-running with the same name rewrites its settings |
| `-Link` | off | Link to the Domain Controllers OU at link order 1 |
| `-SecurityLogSizeMB` | 4000 | Security log maximum (64-4000) |
| `-SystemLogSizeMB` | 256 | System and Application log maximum |
| `-SkipLogSizes` | off | Leave log sizes out of the GPO |
| `-WhatIf` | | Show what would change |

Run as Domain Admin on a DC, or on a member server with RSAT Group Policy Management.
A transcript is written to `C:\ProgramData\MarkleyTech\Logs`.

## Recommended rollout

1. Run the two checks above and note the GPOs they find.
2. `.\New-DCAuditBaselineGPO.ps1 -WhatIf`, then `.\New-DCAuditBaselineGPO.ps1` (creates it unlinked).
3. In GPMC open the new GPO > **Settings** tab. Confirm Advanced Audit Policy, Security Options
   and Event Log all show the values above.
4. In each GPO found by check 1, set its audit subcategories back to **Not Configured**
   (Advanced Audit Policy Configuration > Audit Policies > *subcategory* > uncheck
   "Configure the following audit events"). If a GPO held nothing else, remove its link instead.
5. `.\New-DCAuditBaselineGPO.ps1 -Link`
6. On each DC: `gpupdate /force`, then `auditpol /get /category:*` and compare with the table.
7. Run `ninja_Set_AuditLoggingBaseline.ps1` with `auditOnly` on each DC: expect
   **COMPLIANT, Audit 31/31, 4688: OK**.
8. A day later, check the Ninja report's Security coverage. Kerberos and credential validation
   are high-volume on DCs; if coverage is well under 30 days, raise the size or forward the
   Security log to a SIEM.

## Gotcha: new log sizes don't take effect until the Event Log service reloads them

A GPO size change writes the new value to
`HKLM\SYSTEM\CurrentControlSet\Services\EventLog\<log>\MaxSize`, but the running Event Log
service keeps enforcing the size it loaded at startup. `Get-WinEvent -ListLog Security`
shows the old size until one of these happens:

- the Ninja script runs with `auditOnly` unchecked (it sets the size through the event log
  API, which applies immediately), or
- `wevtutil sl Security /ms:<bytes>`, or
- a reboot.

## Member servers

This GPO is for domain controllers only. Member servers are handled by
`ninja_Set_AuditLoggingBaseline.ps1` directly, as long as no GPO on their OU sets smaller
event log sizes (check 2). If one does, align the GPO with the member-server baseline:
Security **2097152 KB (2048 MB)**, System/Application **262144 KB (256 MB)**. Otherwise,
policy refresh may revert the script's resize. Existing larger logs should be preserved;
use a higher Security log size if additional retention is required. The **4000 MB**
Security default (4096000 KB) applies to domain controllers, not member servers.

## Rollback

Unlink or delete the GPO in GPMC, then re-enable whatever audit settings were removed in
step 4. Audit settings revert at the next refresh; log sizes stay where they are (Windows
never shrinks a log on its own).

## How it builds the GPO

No GPMC import or backup folder is needed. The script:

1. Creates the GPO on the PDC emulator (`New-GPO`).
2. Sets the two registry policies with `Set-GPRegistryValue`.
3. Writes `Machine\Microsoft\Windows NT\Audit\audit.csv` (Advanced Audit Policy).
4. Writes `Machine\Microsoft\Windows NT\SecEdit\GptTmpl.inf` (security options and event log sizes).
5. Registers the Audit Policy Configuration and Security client-side extensions in
   `gPCMachineExtensionNames` and raises the computer version in AD and `GPT.INI`, so DCs
   process the new files at the next refresh.

## Requirements and limits

- Windows PowerShell 5.1, GroupPolicy module, Domain Admin.
- Assumes the default `OU=Domain Controllers` container.
- The Security log maximum through this policy is about 4 GB.
- Plan for the disk space: up to ~4.5 GB of event logs per DC with the defaults.

## Version

1.0 - 12-24-2026 - Initial release. Tested on Windows Server 2025 domain controllers.
