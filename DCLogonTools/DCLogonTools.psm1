#region Shared helpers

function ConvertTo-NormalCode {
    # Normalizes a status code to lower-case hex without leading zeros, e.g. 0x00000018 -> 0x18
    param([string]$Code)
    if ([string]::IsNullOrWhiteSpace($Code)) { return $null }
    $c = $Code.Trim().ToLower()
    if ($c -notmatch '^0x') { $c = '0x' + $c }
    if ($c -match '^0x0*([0-9a-f]+)$') { return "0x$($Matches[1])" }
    return $c
}

function Get-LogonStatusReason {
    # Readable reason for Kerberos (4768/4769/4771) and NTLM/logon (4625/4776) status codes
    param([string]$Code)
    $reasonMap = @{
        '0x0'  = 'Success'
        # Kerberos
        '0x6'  = 'Kerberos: client name not found (bad or unknown username)'
        '0x7'  = 'Kerberos: server not found in database'
        '0xc'  = 'Kerberos: policy restriction (logon hours or workstation)'
        '0xe'  = 'Kerberos: encryption type not supported'
        '0x12' = 'Kerberos: client revoked (account disabled, expired or locked out)'
        '0x17' = 'Kerberos: password expired'
        '0x18' = 'Kerberos: pre-authentication failed (bad password)'
        '0x1b' = 'Kerberos: server requires user-to-user'
        '0x1f' = 'Kerberos: integrity check failed'
        '0x20' = 'Kerberos: ticket expired'
        '0x25' = 'Kerberos: clock skew too great'
        '0x3c' = 'Kerberos: generic error'
        # NTLM / interactive logon
        '0xc0000064' = 'User name does not exist'
        '0xc000006a' = 'Bad password'
        '0xc000006c' = 'Password policy not met'
        '0xc000006d' = 'Bad username or authentication information'
        '0xc000006e' = 'Account restriction'
        '0xc000006f' = 'Logon outside allowed hours'
        '0xc0000070' = 'Logon from a workstation that is not allowed'
        '0xc0000071' = 'Password expired'
        '0xc0000072' = 'Account disabled'
        '0xc0000133' = 'Clock out of sync with the DC'
        '0xc000015b' = 'Logon type not granted on this machine'
        '0xc000018c' = 'Trust relationship failed'
        '0xc0000192' = 'Netlogon service not started'
        '0xc0000193' = 'Account expired'
        '0xc0000224' = 'User must change password at next logon'
        '0xc0000225' = 'Windows bug (not a risk)'
        '0xc0000234' = 'Account locked out'
        '0xc0000371' = 'Local account store does not contain secret material'
        '0xc0000413' = 'Authentication firewall: machine not allowed'
    }
    if ($Code -and $reasonMap.ContainsKey($Code)) { return $reasonMap[$Code] }
    if ($Code) { return 'Unknown code' }
    return $null
}

function ConvertFrom-LogonEvent {
    # Turns a raw Security log event into a flat object with the fields both functions need
    param($LogEvent)
    $xml = [xml]$LogEvent.ToXml()
    $d = @{}
    foreach ($n in $xml.Event.EventData.Data) { $d[$n.Name] = $n.'#text' }

    # Account name without the domain or realm
    $user = $d['TargetUserName']
    if ($user) { $user = (($user -split '@')[0]) -replace '^.*\\', '' }

    # Source workstation
    $workstation = switch ($LogEvent.Id) {
        4624    { $d['WorkstationName'] }
        4625    { $d['WorkstationName'] }
        4776    { $d['Workstation'] }
        4740    { $d['TargetDomainName'] }   # caller computer name
        default { $null }
    }
    if ($workstation) {
        $workstation = (($workstation.TrimStart('\') -split '\.')[0])
        if ($workstation -eq '-') { $workstation = $null }
    }

    # Source IP
    $ip = $d['IpAddress']
    if ($ip) { $ip = $ip -replace '^::ffff:', '' }
    if ($ip -in @('-', '::1', '127.0.0.1')) { $ip = $null }

    # Status code: 4625 carries the precise reason in SubStatus
    $code = switch ($LogEvent.Id) {
        4624 { '0x0' }
        4625 {
            $sub = ConvertTo-NormalCode $d['SubStatus']
            if ($sub -and $sub -ne '0x0') { $sub } else { ConvertTo-NormalCode $d['Status'] }
        }
        4740    { $null }
        default { ConvertTo-NormalCode $d['Status'] }
    }

    $result = switch ($LogEvent.Id) {
        4624    { 'Success' }
        4625    { 'Failure' }
        4740    { 'Failure' }
        4771    { 'Failure' }
        default { if ($code -eq '0x0') { 'Success' } else { 'Failure' } }
    }

    $eventNames = @{
        4624 = 'Logon (on the DC)'
        4625 = 'Logon failed'
        4740 = 'Account locked out'
        4768 = 'Kerberos TGT request'
        4769 = 'Kerberos service ticket request'
        4771 = 'Kerberos pre-auth failed'
        4776 = 'NTLM credential validation'
    }

    $reason = if ($LogEvent.Id -eq 4740) { 'Account locked out' } else { Get-LogonStatusReason $code }

    [pscustomobject]@{
        TimeCreated  = $LogEvent.TimeCreated
        EventId      = $LogEvent.Id
        EventType    = $eventNames[$LogEvent.Id]
        Result       = $result
        User         = $user
        Workstation  = $workstation
        IpAddress    = $ip
        ErrorCode    = $code
        ErrorReason  = $reason
        LogonType    = $d['LogonType']
        AuthPackage  = $d['AuthenticationPackageName']
        ServiceName  = $d['ServiceName']
    }
}

function Invoke-DCSecurityQuery {
    # Runs one FilterXml query against one DC. Returns nothing (no error) when no events match.
    param([string]$DomainController, [string]$FilterXml, [pscredential]$Credential)
    $params = @{
        ComputerName = $DomainController
        FilterXml    = [xml]$FilterXml
        ErrorAction  = 'Stop'
    }
    if ($Credential) { $params.Credential = $Credential }
    try {
        Get-WinEvent @params
    }
    catch {
        if ($_.FullyQualifiedErrorId -like 'NoMatchingEventsFound*') {
            Write-Verbose "No matching events on $DomainController in this time range."
        }
        else {
            Write-Warning "Failed to query $DomainController : $($_.Exception.Message)"
        }
    }
}

function Get-XPathTimeFilter {
    param([datetime]$StartTime, [datetime]$EndTime)
    $start = $StartTime.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
    $end   = $EndTime.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
    "TimeCreated[@SystemTime&gt;='$start' and @SystemTime&lt;='$end']"
}

function Resolve-DomainControllerList {
    # Returns the given DC names, or every DC in the current domain when none are given
    param([string[]]$DomainController)
    if ($DomainController) { return $DomainController }
    try {
        $found = @((Get-ADDomainController -Filter * -ErrorAction Stop).HostName)
    }
    catch {
        throw "No -DomainController given and AD lookup failed: $($_.Exception.Message)"
    }
    Write-Verbose "Using domain controllers: $($found -join ', ')"
    $found
}

#endregion

function Get-DCLogonFailure {
<#
.SYNOPSIS
    Finds logon and authentication failures for specific users and computers in domain controller Security logs.

.DESCRIPTION
    Queries the Security event log on each domain controller for authentication failures and account lockouts:
        4625  An account failed to log on
        4740  A user account was locked out (the caller computer is in TargetDomainName)
        4771  Kerberos pre-authentication failed
        4768  Kerberos TGT request failed     (failures only, Status != 0x0)
        4769  Kerberos service ticket failed  (failures only, Status != 0x0)
        4776  NTLM credential validation failed (failures only, Status != 0x0)

    The DC does the time and event ID filtering. This function then keeps an event when:
      - the account is one of -UserName (or a computer account such as PC01$), or
      - the source workstation name is one of -ComputerName, or
      - the source IP address resolves to one of -ComputerName (Kerberos events record only the IP).

    Error codes are translated to readable reasons. Use -ErrorCode to limit the results to some codes.
    By default every failure code is returned.

.EXAMPLE
    Get-DCLogonFailure -UserName jdoe, asmith -ComputerName PC01, PC02 | Format-Table -AutoSize

.EXAMPLE
    Get-DCLogonFailure -UserName jdoe -StartTime (Get-Date).AddDays(-7) -ErrorCode 0x18,0xC000006A |
        Export-Csv .\LogonFailures.csv -NoTypeInformation

.EXAMPLE
    Get-DCLogonFailure -ComputerName PC01 -DomainController DC01, DC02 |
        Group-Object User, ErrorReason | Sort-Object Count -Descending
#>
    [CmdletBinding()]
    param(
        # Default: every domain controller in the current domain
        [string[]]$DomainController,

        # Give -UserName, -ComputerName or both.
        [string[]]$UserName,

        [string[]]$ComputerName,

        [datetime]$StartTime = (Get-Date).AddDays(-1),

        [datetime]$EndTime = (Get-Date),

        # Optional. Examples: 0x18, 0xC000006A. Leave empty for any error code.
        [string[]]$ErrorCode,

        [pscredential]$Credential
    )

    if (-not $UserName -and -not $ComputerName) {
        throw 'Give -UserName, -ComputerName or both.'
    }
    $DomainController = Resolve-DomainControllerList $DomainController

    # Sets used for matching (case-insensitive)
    $cmp = [System.StringComparer]::OrdinalIgnoreCase
    $userSet = [System.Collections.Generic.HashSet[string]]::new($cmp)
    $compSet = [System.Collections.Generic.HashSet[string]]::new($cmp)
    $ipSet   = [System.Collections.Generic.HashSet[string]]::new($cmp)
    $ipToComputer = @{}

    foreach ($u in $UserName) { [void]$userSet.Add($u) }
    foreach ($c in $ComputerName) {
        $short = ($c -split '\.')[0]
        [void]$compSet.Add($short)
        [void]$userSet.Add("$short`$")   # the computer account, e.g. PC01$
        try {
            Resolve-DnsName -Name $c -ErrorAction Stop |
                Where-Object { $_.IPAddress } |
                ForEach-Object {
                    [void]$ipSet.Add($_.IPAddress)
                    $ipToComputer[$_.IPAddress] = $short
                }
        }
        catch {
            Write-Warning "Could not resolve $c in DNS. Kerberos events from it will match by account name only."
        }
    }

    $codeFilter = $null
    if ($ErrorCode) { $codeFilter = @($ErrorCode | ForEach-Object { ConvertTo-NormalCode $_ }) }

    # The DC filters by time and event ID. Kerberos/NTLM events are filtered to failures only.
    $time = Get-XPathTimeFilter -StartTime $StartTime -EndTime $EndTime
    $filterXml = @"
<QueryList>
  <Query Id="0" Path="Security">
    <Select Path="Security">*[System[(EventID=4625 or EventID=4740 or EventID=4771) and $time]]</Select>
    <Select Path="Security">*[System[(EventID=4768 or EventID=4769 or EventID=4776) and $time]] and *[EventData[Data[@Name='Status']!='0x0']]</Select>
  </Query>
</QueryList>
"@

    $results = foreach ($dc in $DomainController) {
        Write-Verbose "Querying $dc from $StartTime to $EndTime"

        foreach ($evt in (Invoke-DCSecurityQuery -DomainController $dc -FilterXml $filterXml -Credential $Credential)) {
            $e = ConvertFrom-LogonEvent $evt

            # Does it match one of the users or computers?
            $matchedOn = @()
            if ($e.User -and $userSet.Contains($e.User))               { $matchedOn += "User:$($e.User)" }
            if ($e.Workstation -and $compSet.Contains($e.Workstation)) { $matchedOn += "Workstation:$($e.Workstation)" }
            if ($e.IpAddress -and $ipSet.Contains($e.IpAddress))       { $matchedOn += "IP:$($e.IpAddress) ($($ipToComputer[$e.IpAddress]))" }
            if (-not $matchedOn) { continue }

            if ($codeFilter -and ($e.ErrorCode -notin $codeFilter)) { continue }

            [pscustomobject]@{
                TimeCreated      = $e.TimeCreated
                DomainController = $dc
                EventId          = $e.EventId
                EventType        = $e.EventType
                User             = $e.User
                Workstation      = if ($e.Workstation) { $e.Workstation } elseif ($e.IpAddress -and $ipToComputer[$e.IpAddress]) { $ipToComputer[$e.IpAddress] } else { $null }
                IpAddress        = $e.IpAddress
                ErrorCode        = $e.ErrorCode
                ErrorReason      = $e.ErrorReason
                LogonType        = $e.LogonType
                ServiceName      = $e.ServiceName
                MatchedOn        = $matchedOn -join '; '
            }
        }
    }

    $results | Sort-Object TimeCreated
}

function Get-DCUserLogonHistory {
<#
.SYNOPSIS
    Pulls every logon and authentication entry (success and failure) for one user from domain controller Security logs.

.DESCRIPTION
    Queries the Security event log on each domain controller for these events where the account is -UserName:
        4768  Kerberos TGT request        (success and failure; a success is the user's domain logon)
        4771  Kerberos pre-auth failed
        4776  NTLM credential validation  (success and failure)
        4624  Logon succeeded             (only logons to the DC itself, e.g. file shares, GPO, RDP on the DC)
        4625  Logon failed
        4740  Account locked out
        4769  Kerberos service ticket     (only with -IncludeServiceTickets; there are many of these)

    The user name filter runs on the DC, so only this user's events cross the network.
    Each entry shows Result (Success/Failure), the source workstation or IP, and a readable error reason.

.EXAMPLE
    Get-DCUserLogonHistory -UserName jdoe | Format-Table TimeCreated, DomainController, EventType, Result, SourceComputer, IpAddress, ErrorReason -AutoSize

.EXAMPLE
    Get-DCUserLogonHistory -UserName jdoe -StartTime (Get-Date).AddDays(-7) -IncludeServiceTickets |
        Export-Csv .\jdoe-logons.csv -NoTypeInformation

.EXAMPLE
    # Where does the user log on from?
    Get-DCUserLogonHistory -UserName jdoe -DomainController DC01 -ResolveIp |
        Group-Object Result, SourceComputer | Sort-Object Count -Descending
#>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$UserName,

        # Default: every domain controller in the current domain
        [string[]]$DomainController,

        [datetime]$StartTime = (Get-Date).AddDays(-1),

        [datetime]$EndTime = (Get-Date),

        # Kerberos realm used in 4769 events (user@REALM). Defaults to the current user's DNS domain.
        [string]$Realm = $env:USERDNSDOMAIN,

        # Also return Kerberos service ticket requests (4769). These are numerous.
        [switch]$IncludeServiceTickets,

        # Look up the computer name behind each source IP in DNS.
        [switch]$ResolveIp,

        [pscredential]$Credential
    )

    $DomainController = Resolve-DomainControllerList $DomainController

    # Name variants for the XPath user filter (XPath string comparison may be case-sensitive)
    $names = @($UserName, $UserName.ToLower(), $UserName.ToUpper()) | Select-Object -Unique
    $userClause = ($names | ForEach-Object { "Data[@Name='TargetUserName']='$_'" }) -join ' or '

    $time = Get-XPathTimeFilter -StartTime $StartTime -EndTime $EndTime

    $selects = @(
        "<Select Path=`"Security`">*[System[(EventID=4624 or EventID=4625 or EventID=4740 or EventID=4768 or EventID=4771 or EventID=4776) and $time]] and *[EventData[$userClause]]</Select>"
    )

    if ($IncludeServiceTickets) {
        if ($Realm) {
            # 4769 records the account as user@REALM
            $spnNames = @("$UserName@$Realm", "$UserName@$($Realm.ToUpper())", "$($UserName.ToLower())@$($Realm.ToUpper())") | Select-Object -Unique
            $spnClause = ($spnNames | ForEach-Object { "Data[@Name='TargetUserName']='$_'" }) -join ' or '
            $selects += "<Select Path=`"Security`">*[System[EventID=4769 and $time]] and *[EventData[$spnClause]]</Select>"
        }
        else {
            Write-Warning 'No -Realm given and USERDNSDOMAIN is empty, so service tickets (4769) are skipped.'
        }
    }

    $filterXml = @"
<QueryList>
  <Query Id="0" Path="Security">
    $($selects -join "`n    ")
  </Query>
</QueryList>
"@

    $dnsCache = @{}

    $results = foreach ($dc in $DomainController) {
        Write-Verbose "Querying $dc for $UserName from $StartTime to $EndTime"

        foreach ($evt in (Invoke-DCSecurityQuery -DomainController $dc -FilterXml $filterXml -Credential $Credential)) {
            $e = ConvertFrom-LogonEvent $evt

            # Safety check in case the DC matched a different name
            if ($e.User -ne $UserName) { continue }

            $source = $e.Workstation
            if (-not $source -and $e.IpAddress -and $ResolveIp) {
                if (-not $dnsCache.ContainsKey($e.IpAddress)) {
                    $dnsCache[$e.IpAddress] = try {
                        ((Resolve-DnsName -Name $e.IpAddress -ErrorAction Stop |
                            Select-Object -First 1).NameHost -split '\.')[0]
                    } catch { $null }
                }
                $source = $dnsCache[$e.IpAddress]
            }

            [pscustomobject]@{
                TimeCreated      = $e.TimeCreated
                DomainController = $dc
                EventId          = $e.EventId
                EventType        = $e.EventType
                Result           = $e.Result
                User             = $e.User
                SourceComputer   = $source
                IpAddress        = $e.IpAddress
                LogonType        = $e.LogonType
                AuthPackage      = $e.AuthPackage
                ServiceName      = $e.ServiceName
                ErrorCode        = $e.ErrorCode
                ErrorReason      = $e.ErrorReason
            }
        }
    }

    $results | Sort-Object TimeCreated
}

function Get-NPSAuthFailure {
<#
.SYNOPSIS
    Lists RADIUS authentication failures (Wi-Fi / VPN) on an NPS server from its Security event log.

.DESCRIPTION
    NPS writes one Security log event per decision:
        6273  Network Policy Server denied access
        6274  Network Policy Server discarded the request (e.g. EAP timeout)
        6276  Network Policy Server quarantined the user
        6272  Network Policy Server granted access (only with -IncludeGranted)

    This reads those events, not the IN*.log text files, because the NPS file log can stop being written
    without warning.

    User names in NPS look like DOMAIN\jdoe or host/PC01.domain.local (computer sign-in).
    -UserName and -ComputerName match any part of the user, computer or MAC fields.

.EXAMPLE
    Get-NPSAuthFailure -Server NPS01 | Format-Table Time, Result, User, CallingStation, SSID, Reason -AutoSize

.EXAMPLE
    # Group failures by user and reason
    Get-NPSAuthFailure -Server NPS01 | Group-Object User, Reason | Sort-Object Count -Descending | Select-Object Count, Name

.EXAMPLE
    # Everything for one laptop or user in the last 3 days, including successes
    Get-NPSAuthFailure -StartTime (Get-Date).AddDays(-3) -IncludeGranted -Server NPS01 -ComputerName PC01 -UserName jdoe
#>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Server,

        [datetime]$StartTime = (Get-Date).AddHours(-24),

        [datetime]$EndTime = (Get-Date),

        # Optional filters (partial match). If both are given, an event matching either is kept.
        [string[]]$UserName,
        [string[]]$ComputerName,

        # Also return granted requests (6272), to see failures in context.
        [switch]$IncludeGranted,

        [pscredential]$Credential
    )

    $ids = @(6273, 6274, 6276)
    if ($IncludeGranted) { $ids += 6272 }
    $idClause = ($ids | ForEach-Object { "EventID=$_" }) -join ' or '
    $time = Get-XPathTimeFilter -StartTime $StartTime -EndTime $EndTime

    $filterXml = @"
<QueryList>
  <Query Id="0" Path="Security">
    <Select Path="Security">*[System[($idClause) and $time]]</Select>
  </Query>
</QueryList>
"@

    $resultNames = @{ 6272 = 'Granted'; 6273 = 'Denied'; 6274 = 'Discarded'; 6276 = 'Quarantined' }

    # Patterns for the optional filters
    $patterns = @()
    if ($UserName)     { $patterns += $UserName }
    if ($ComputerName) { $patterns += $ComputerName }

    Write-Verbose "Querying $Server from $StartTime to $EndTime (events $($ids -join ', '))"

    $results = foreach ($evt in (Invoke-DCSecurityQuery -DomainController $Server -FilterXml $filterXml -Credential $Credential)) {
        $d = @{}
        foreach ($n in ([xml]$evt.ToXml()).Event.EventData.Data) { $d[$n.Name] = $n.'#text' }

        # Clean '-' placeholders
        foreach ($k in @($d.Keys)) { if ($d[$k] -eq '-') { $d[$k] = $null } }

        $user = if ($d['FullyQualifiedSubjectUserName']) { $d['FullyQualifiedSubjectUserName'] } else { $d['SubjectUserName'] }
        $machine = if ($d['FullyQualifiedSubjectMachineName']) { $d['FullyQualifiedSubjectMachineName'] } else { $d['SubjectMachineName'] }

        if ($patterns) {
            $haystack = "$user $($d['SubjectUserName']) $machine $($d['CallingStationID'])"
            $hit = $false
            foreach ($p in $patterns) { if ($haystack -like "*$p*") { $hit = $true; break } }
            if (-not $hit) { continue }
        }

        # Called Station ID is usually AP-MAC:SSID
        $ssid = $null
        if ($d['CalledStationID'] -match ':(?<ssid>[^:]+)$') { $ssid = $Matches['ssid'] }

        [pscustomobject]@{
            Time                    = $evt.TimeCreated
            Server                  = $Server
            EventId                 = $evt.Id
            Result                  = $resultNames[$evt.Id]
            User                    = $user
            MachineAccount          = $machine
            CallingStation          = $d['CallingStationID']     # client MAC
            SSID                    = $ssid
            CalledStation           = $d['CalledStationID']      # AP MAC:SSID
            NASIdentifier           = $d['NASIdentifier']
            RadiusClient            = $d['ClientName']
            RadiusClientIP          = $d['ClientIPAddress']
            ConnectionRequestPolicy = $d['ProxyPolicyName']
            NetworkPolicy           = $d['NetworkPolicyName']
            AuthType                = $d['AuthenticationType']
            EAPType                 = $d['EAPType']
            ReasonCode              = $d['ReasonCode']
            Reason                  = $d['Reason']
        }
    }

    $results | Sort-Object Time
}

function Invoke-DCAuditPolicyCheck {
<#
.SYNOPSIS
    Refreshes Group Policy on the domain controllers, then shows their logon audit settings and Security log size.

.DESCRIPTION
    Use after turning on failure auditing ("Force audit policy subcategory settings" and the
    Advanced Audit Policy subcategories) in the Default Domain Controllers Policy, to confirm
    each DC picked it up.

    Shows these subcategories:
        Kerberos Authentication Service  {0CCE9242-69AE-11D9-BED3-505054503030}  (4768, 4771)
        Credential Validation            {0CCE923F-69AE-11D9-BED3-505054503030}  (4776)
    Each should read "Success and Failure".

.EXAMPLE
    Invoke-DCAuditPolicyCheck

.EXAMPLE
    # Only read the settings on two DCs, without running gpupdate first
    Invoke-DCAuditPolicyCheck -DomainController DC01, DC02 -NoGpUpdate
#>
    [CmdletBinding()]
    param(
        # Default: every domain controller in the current domain
        [string[]]$DomainController,

        # Skip gpupdate and only report the current settings.
        [switch]$NoGpUpdate,

        [pscredential]$Credential
    )

    $DomainController = Resolve-DomainControllerList $DomainController

    $params = @{
        ComputerName = $DomainController
        ArgumentList = @([bool]$NoGpUpdate)
        ScriptBlock  = {
            param($NoGpUpdate)
            if (-not $NoGpUpdate) { gpupdate /target:computer /force | Out-Null }
            "=== $env:COMPUTERNAME ==="
            auditpol /get /subcategory:"{0CCE9242-69AE-11D9-BED3-505054503030}","{0CCE923F-69AE-11D9-BED3-505054503030}"
            wevtutil gl Security | Select-String 'maxSize'
        }
    }
    if ($Credential) { $params.Credential = $Credential }

    Invoke-Command @params
}

Export-ModuleMember -Function Get-DCLogonFailure, Get-DCUserLogonHistory, Get-NPSAuthFailure, Invoke-DCAuditPolicyCheck
