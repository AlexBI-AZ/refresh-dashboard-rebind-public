# Offline tests for the refresh runner's authorization (runtime\refresh-engine.ps1):
# renewal from a token's own expiry, the 401 and 403 retries, and the failure details
# written to the log. The real Invoke-PowerBiRequest runs against a fake
# Invoke-RestMethod; nothing signs in and nothing reaches the service.

$ErrorActionPreference = "Stop"

function Assert {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

class FakeHttpException : System.Exception {
    [object]$Response
    FakeHttpException([string]$Message, [int]$Code, [string]$RequestId) : base($Message) {
        $this.Response = [pscustomobject]@{ StatusCode = $Code; Headers = @{ RequestId = $RequestId } }
    }
}

. (Join-Path $PSScriptRoot "runtime\refresh-engine.ps1")
$script:RefreshQuiet = $true

# A clock the tests move by hand. Every other use of Get-Date is passed through.
$global:FakeNow = $null
function Get-Date {
    if ($null -ne $global:FakeNow -and $args.Count -eq 0) { return $global:FakeNow }
    return Microsoft.PowerShell.Utility\Get-Date @args
}

$global:Log = New-Object System.Collections.Generic.List[string]
function Write-RefreshLog { param([string]$Message) $global:Log.Add($Message) }

function New-TestToken {
    # An unsigned JWT with only an "exp" claim, as the runner reads it.
    param([datetime]$ExpiresUtc, [string]$Tag = "t")
    $epoch = New-Object DateTime 1970, 1, 1, 0, 0, 0, ([DateTimeKind]::Utc)
    $exp = [long]($ExpiresUtc.ToUniversalTime() - $epoch).TotalSeconds
    $encode = { param([string]$Text) [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($Text)).TrimEnd('=').Replace('+', '-').Replace('/', '_') }
    return (& $encode '{"alg":"none","typ":"JWT"}') + "." + (& $encode ('{"exp":' + $exp + ',"tag":"' + $Tag + '"}')) + ".signature-" + $Tag
}

# The token source: each renewal hands out a fresh token valid for 75 minutes.
$global:Renewals = 0
$global:RenewalFails = $false
function New-PowerBiAuthContext { return [pscustomobject]@{ Mode = "delegated" } }
function Get-PowerBiAccessToken {
    param($Context, [switch]$ForceRefresh)
    if ($global:RenewalFails) { throw "AADSTS70043: The refresh token has expired." }
    $global:Renewals++
    return New-TestToken -ExpiresUtc ((Get-Date).ToUniversalTime().AddMinutes(75)) -Tag "renewed$global:Renewals"
}

# The service: a queue of answers, one per call. 200 answers with an object.
$global:Answers = New-Object System.Collections.Generic.Queue[object]
$global:Calls = New-Object System.Collections.Generic.List[object]
function Invoke-RestMethod {
    param($Method, $Uri, $Headers, $Body, $ErrorAction)
    $global:Calls.Add([pscustomobject]@{ Method = $Method; Authorization = [string]$Headers.Authorization })
    $answer = if ($global:Answers.Count -gt 0) { $global:Answers.Dequeue() } else { @{ Code = 200 } }
    if ($answer.Code -eq 200) { return [pscustomobject]@{ status = "Unknown" } }
    $exception = [FakeHttpException]::new("The remote server returned an error: ($($answer.Code)).", $answer.Code, [string]$answer.RequestId)
    $record = New-Object System.Management.Automation.ErrorRecord($exception, "FakeHttp", "InvalidOperation", $null)
    if ($answer.Body) { $record.ErrorDetails = New-Object System.Management.Automation.ErrorDetails $answer.Body }
    throw $record
}

function Reset-Test {
    param([object[]]$Answers = @())
    $global:Renewals = 0
    $global:RenewalFails = $false
    $global:Answers.Clear()
    foreach ($answer in $Answers) { $global:Answers.Enqueue($answer) }
    $global:Calls.Clear()
    $global:Log.Clear()
    $script:RefreshAuthContext = $null
}

$uri = "https://api.powerbi.com/v1.0/myorg/groups/ws/datasets/ds/refreshes/req"
$checks = 0

# --- renewal is scheduled from the token's own expiry ---------------------------------------

# The December 14 incident: the panel handed over a token at 11:18:09 local (10:18:09 UTC)
# that expired at 10:33:20 UTC. The old schedule renewed 45 minutes after the hand-over.
$global:FakeNow = New-Object DateTime 2026, 12, 14, 11, 18, 9, ([DateTimeKind]::Local)
$handoffUtc = $global:FakeNow.ToUniversalTime()
$incidentToken = New-TestToken -ExpiresUtc $handoffUtc.AddMinutes(15).AddSeconds(11) -Tag "handed"
Reset-Test
Initialize-RefreshAuthorization -InitialToken $incidentToken -InitialMode "delegated"
Assert ($script:RefreshTokenExpiresOn -eq $handoffUtc.AddMinutes(15).AddSeconds(11)) "The handed-over token's own expiry is read"
$global:FakeNow = $global:FakeNow.AddMinutes(4)
Invoke-PowerBiRequest -Method GET -Uri $uri | Out-Null
Assert ($global:Renewals -eq 0) "No renewal while the token is well within its lifetime"
$global:FakeNow = $global:FakeNow.AddMinutes(2)   # 11:24:09, inside the 10-minute margin
Invoke-PowerBiRequest -Method GET -Uri $uri | Out-Null
Assert ($global:Renewals -eq 1 -and $global:Calls[-1].Authorization -like "Bearer *renewed1") "Renewal happens before expiry, not 45 minutes after the hand-over"
Assert (@($global:Log | Where-Object { $_ -like "*scheduled token renewal*token valid until*" }).Count -eq 1) "The renewal and the new token's expiry are logged"
$checks += 4

# A token whose expiry cannot be read counts as old and is renewed before its first use.
$global:FakeNow = $null
Reset-Test
Initialize-RefreshAuthorization -InitialToken "opaque-token-value" -InitialMode "delegated"
Assert ($null -eq $script:RefreshTokenExpiresOn) "An opaque token has no readable expiry"
Invoke-PowerBiRequest -Method GET -Uri $uri | Out-Null
Assert ($global:Renewals -eq 1 -and $global:Calls[0].Authorization -notlike "*opaque*") "An opaque token is renewed before the first request"
$checks += 2

# A fresh token is used as it is.
Reset-Test
Initialize-RefreshAuthorization -InitialToken (New-TestToken -ExpiresUtc ((Get-Date).ToUniversalTime().AddMinutes(70)) -Tag "fresh") -InitialMode "delegated"
Invoke-PowerBiRequest -Method GET -Uri $uri | Out-Null
Assert ($global:Renewals -eq 0 -and $global:Calls[0].Authorization -like "*fresh") "A token with 70 minutes left is used without renewal"
$checks++

# A failed scheduled renewal keeps the token and waits five minutes before trying again.
$global:FakeNow = Microsoft.PowerShell.Utility\Get-Date
Reset-Test
Initialize-RefreshAuthorization -InitialToken (New-TestToken -ExpiresUtc ($global:FakeNow.ToUniversalTime().AddMinutes(8)) -Tag "short") -InitialMode "delegated"
$global:RenewalFails = $true
Invoke-PowerBiRequest -Method GET -Uri $uri | Out-Null
Invoke-PowerBiRequest -Method GET -Uri $uri | Out-Null
Assert ($global:Calls.Count -eq 2 -and $global:Calls[1].Authorization -like "*short") "The current token is kept when renewal fails"
Assert (@($global:Log | Where-Object { $_ -like "WARNING: Scheduled token renewal failed*" }).Count -eq 1) "A failed renewal is not retried on every request"
$global:RenewalFails = $false
$global:FakeNow = $global:FakeNow.AddMinutes(6)
Invoke-PowerBiRequest -Method GET -Uri $uri | Out-Null
Assert ($global:Renewals -eq 1) "Renewal is tried again after five minutes"
$global:FakeNow = $null
$checks += 3

# --- 401 and 403 ---------------------------------------------------------------------------------

$fresh = { New-TestToken -ExpiresUtc ((Get-Date).ToUniversalTime().AddMinutes(60)) -Tag "current" }

Reset-Test @(@{ Code = 401 }, @{ Code = 200 })
Initialize-RefreshAuthorization -InitialToken (& $fresh) -InitialMode "delegated"
Invoke-PowerBiRequest -Method GET -Uri $uri | Out-Null
Assert ($global:Renewals -eq 1 -and $global:Calls.Count -eq 2) "401: renewed once and read again"
$checks++

# The service says the token expired: renew and read again, even if the token looked valid.
Reset-Test @(@{ Code = 403; Body = '{"error":{"code":"TokenExpired","message":"Access token has expired, resubmit with a new access token"}}'; RequestId = "rid-1" }, @{ Code = 200 })
Initialize-RefreshAuthorization -InitialToken (& $fresh) -InitialMode "delegated"
Invoke-PowerBiRequest -Method GET -Uri $uri | Out-Null
Assert ($global:Renewals -eq 1 -and $global:Calls.Count -eq 2) "403 TokenExpired: renewed once and read again"
$logged = @($global:Log | Where-Object { $_ -like "*refused a read (403)*" }) -join " "
Assert ($logged -match "service error code TokenExpired" -and $logged -match "service request ID rid-1") "The 403 is logged with the service error code and request ID"
Assert ($logged -notmatch "Bearer" -and $logged -notmatch "signature-current") "No token or header value is logged"
$checks += 3

# A 403 with a token still valid and no expiry code is an access problem: no renewal.
Reset-Test @(@{ Code = 403; Body = '{"error":{"code":"PowerBINotAuthorizedException"}}' })
Initialize-RefreshAuthorization -InitialToken (& $fresh) -InitialMode "delegated"
$failure = $null
try { Invoke-PowerBiRequest -Method GET -Uri $uri | Out-Null } catch { $failure = $_ }
Assert ($null -ne $failure -and (Get-RefreshHttpStatusCode $failure) -eq 403) "A 403 for missing access is reported as it is"
Assert ($global:Renewals -eq 0 -and $global:Calls.Count -eq 1) "A 403 for missing access is not retried"
$diagnostic = Get-RefreshFailureDiagnostic $failure
Assert ($diagnostic -match "^HTTP 403; service error code PowerBINotAuthorizedException; at \d\d:\d\d:\d\d UTC; token valid until \d\d:\d\d:\d\d UTC$") "The diagnostic names status, code, time and token expiry"
$checks += 3

# A 403 after the token's own expiry, with no code in the body (Windows PowerShell may
# not keep it): renew and read again.
$global:FakeNow = Microsoft.PowerShell.Utility\Get-Date
Reset-Test @(@{ Code = 403 }, @{ Code = 200 })
Initialize-RefreshAuthorization -InitialToken (New-TestToken -ExpiresUtc ($global:FakeNow.ToUniversalTime().AddMinutes(30)) -Tag "aging") -InitialMode "delegated"
$global:FakeNow = $global:FakeNow.AddMinutes(31)
# Expired while a failed scheduled renewal is backing off, so no renewal precedes the read.
$script:RefreshRenewalNotBefore = $global:FakeNow.AddMinutes(5)
Invoke-PowerBiRequest -Method GET -Uri $uri | Out-Null
Assert ($global:Calls.Count -eq 2 -and $global:Renewals -eq 1) "403 after the token's expiry: renewed and read again"
$global:FakeNow = $null
$checks++

# When renewal after a 403 fails, the original 403 is reported, not the renewal error.
Reset-Test @(@{ Code = 403; Body = '{"error":{"code":"TokenExpired"}}' })
Initialize-RefreshAuthorization -InitialToken (& $fresh) -InitialMode "delegated"
$global:RenewalFails = $true
$failure = $null
try { Invoke-PowerBiRequest -Method GET -Uri $uri | Out-Null } catch { $failure = $_ }
Assert ($null -ne $failure -and (Get-RefreshHttpStatusCode $failure) -eq 403) "A failed renewal after a 403 keeps the 403 as the reported error"
Assert (@($global:Log | Where-Object { $_ -like "WARNING: Token renewal after the 403 failed*" }).Count -eq 1) "The failed renewal is logged"
$checks += 2

# A POST refused with 403 is never sent again: it could start a second refresh.
Reset-Test @(@{ Code = 403; Body = '{"error":{"code":"TokenExpired"}}' }, @{ Code = 200 })
Initialize-RefreshAuthorization -InitialToken (& $fresh) -InitialMode "delegated"
$failure = $null
try { Invoke-PowerBiRequest -Method POST -Uri $uri -Body "{}" | Out-Null } catch { $failure = $_ }
Assert ($null -ne $failure -and $global:Calls.Count -eq 1 -and $global:Renewals -eq 0) "A refused POST is not repeated"
$checks++

# --- the token's expiry is read safely ----------------------------------------------------------

Assert ($null -eq (Get-RefreshTokenExpiry "not.a-jwt")) "An unreadable payload has no expiry"
Assert ($null -eq (Get-RefreshTokenExpiry "")) "An empty token has no expiry"
Assert ($null -eq (Get-RefreshTokenExpiry ((New-TestToken -ExpiresUtc (Get-Date)).Split('.')[0] + "." + [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes('{"aud":"x"}')).TrimEnd('=') + ".sig"))) "A token without exp has no expiry"
Assert (Test-RefreshTokenNearExpiry (New-TestToken -ExpiresUtc ((Get-Date).ToUniversalTime().AddMinutes(9)))) "Nine minutes left is near expiry"
Assert (-not (Test-RefreshTokenNearExpiry (New-TestToken -ExpiresUtc ((Get-Date).ToUniversalTime().AddMinutes(11))))) "Eleven minutes left is not"
Assert (-not (Test-RefreshTokenNearExpiry "opaque")) "An opaque token is not judged near expiry"
$checks += 6

Write-Host "Refresh authorization tests OK ($checks checks)"
