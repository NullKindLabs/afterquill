[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string[]]$Path,

    [string]$ExpectedSubject = "",

    [switch]$AllowMissingTimestamp
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$rawExpectedSubject = $ExpectedSubject
if ($null -eq $rawExpectedSubject) {
    $rawExpectedSubject = ""
}
$ExpectedSubject = $rawExpectedSubject.Trim()
if ($rawExpectedSubject -ne "" -and $ExpectedSubject -eq "") {
    Write-Error "ExpectedSubject must not be whitespace-only." -ErrorAction Continue
    exit 1
}

$failed = $false

foreach ($pattern in $Path) {
    if ([string]::IsNullOrWhiteSpace($pattern)) {
        Write-Error "Path pattern must not be empty." -ErrorAction Continue
        $failed = $true
        continue
    }

    # Try a literal path first so filenames containing wildcard characters work; fall back
    # to wildcard expansion for patterns such as signed-windows/*.exe.
    $resolved = @(Get-Item -LiteralPath $pattern -ErrorAction SilentlyContinue)
    if ($resolved.Count -eq 0) {
        $resolved = @(Get-Item -Path $pattern -ErrorAction SilentlyContinue)
    }
    if ($resolved.Count -eq 0) {
        Write-Error "Missing artifact matching path: $pattern" -ErrorAction Continue
        $failed = $true
        continue
    }

    $seen = @{}
    foreach ($candidate in $resolved) {
        $fullName = $candidate.FullName
        if ($seen.ContainsKey($fullName)) {
            continue
        }
        $seen[$fullName] = $true

        if ($candidate.PSIsContainer) {
            Write-Error "Expected a file but found a directory: $fullName" -ErrorAction Continue
            $failed = $true
            continue
        }

        if ($candidate.Length -le 0) {
            Write-Error "Empty artifact: $fullName" -ErrorAction Continue
            $failed = $true
            continue
        }

        try {
            $sig = Get-AuthenticodeSignature -LiteralPath $fullName -ErrorAction Stop
        } catch {
            Write-Error "Failed to read Authenticode signature from ${fullName}: $($_.Exception.Message)" -ErrorAction Continue
            $failed = $true
            continue
        }

        if ($sig.Status -ne "Valid") {
            Write-Error "Invalid Authenticode signature on ${fullName}: status=$($sig.Status) message=$($sig.StatusMessage)" -ErrorAction Continue
            $failed = $true
            continue
        }

        if ($null -eq $sig.SignerCertificate) {
            Write-Error "Missing signer certificate on $fullName" -ErrorAction Continue
            $failed = $true
            continue
        }

        $subject = [string]$sig.SignerCertificate.Subject
        if ($ExpectedSubject -ne "" -and $subject.IndexOf($ExpectedSubject, [System.StringComparison]::OrdinalIgnoreCase) -lt 0) {
            Write-Error "Unexpected signer subject on ${fullName}: got '$subject', expected to contain '$ExpectedSubject'" -ErrorAction Continue
            $failed = $true
            continue
        }

        $hasTimestamp = $null -ne $sig.TimeStamperCertificate
        if (-not $AllowMissingTimestamp -and -not $hasTimestamp) {
            Write-Error "Missing Authenticode timestamp counter-signature on $fullName" -ErrorAction Continue
            $failed = $true
            continue
        }

        $thumbprint = $sig.SignerCertificate.Thumbprint
        Write-Host "OK: $fullName | Status=$($sig.Status) | Timestamp=$hasTimestamp | Thumbprint=$thumbprint | Subject=$subject"
    }
}

if ($failed) {
    exit 1
}
exit 0
