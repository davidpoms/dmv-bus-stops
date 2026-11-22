[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet('NewAttempt', 'GetPlan', 'SendEnvelope', 'Rehearse')]
    [string]$Action,
    [string]$AttemptId,
    [string]$ExpectedPlanSha256,
    [switch]$InteractiveAuthentication
)

$script:TransferHost = 'davidpoms@ssh.pythonanywhere.com'
$script:OfflineBudget = 300
$script:ReturnBudget = 180
$script:RemoteProgram = @'
import datetime as dt
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import sys

CAP = 262144
ROOT = ".dmv-recovery-transfer"
PLAN_FIELDS = {"format", "id", "old_root", "new_root", "recovery_key_sha256", "scope",
               "reason", "created_at_utc", "expires_at_utc"}

class Rejected(Exception):
    pass

def need(condition, code):
    if not condition:
        raise Rejected(code)

def protect(path, directory=False, private=False):
    info = path.lstat()
    right_type = stat.S_ISDIR(info.st_mode) if directory else stat.S_ISREG(info.st_mode)
    need(right_type and info.st_uid == os.geteuid()
         and not info.st_mode & (0o077 if private else 0o022)
         and (directory or info.st_nlink == 1), "unsafe_permissions")

def absent(path):
    need(not path.exists() and not path.is_symlink(), "destination_exists")

def publish_noreplace(partial, final):
    # Link exclusively on NFS. If linking or cleanup fails, do not touch final.
    os.link(partial, final, follow_symlinks=False)
    partial.unlink()

def read(path):
    protect(path)
    with path.open("rb") as source:
        raw = source.read(CAP + 1)
    need(0 < len(raw) <= CAP, "artifact_size")
    return raw

def digest(raw):
    return hashlib.sha256(raw).hexdigest()

def canonical(raw):
    value = json.loads(raw.decode("ascii"))
    need(json.dumps(value, sort_keys=True, separators=(",", ":"), allow_nan=False).encode("ascii") == raw,
         "noncanonical_json")
    return value

def stamp(text):
    parsed = dt.datetime.strptime(text, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=dt.timezone.utc)
    need(parsed.strftime("%Y-%m-%dT%H:%M:%SZ") == text, "invalid_time")
    return parsed

def check_plan(attempt, expected, minimum):
    raw = read(attempt / "plan.json")
    need(digest(raw) == expected, "plan_hash_mismatch")
    value = canonical(raw)
    need(type(value) is dict and set(value) == PLAN_FIELDS
         and value["format"] == "recognition-governance-root-cutover-v1", "invalid_plan")
    start, end = stamp(value["created_at_utc"]), stamp(value["expires_at_utc"])
    now = dt.datetime.now(dt.timezone.utc)
    need(0 < (end - start).total_seconds() <= 600 and start <= now < end, "invalid_time")
    remaining = int((end - now).total_seconds())
    need(remaining >= minimum, "insufficient_time")
    return raw, remaining

def main():
    verb, identifier, token, expected, plan_hash = sys.argv[1:]
    need(re.fullmatch("[a-f0-9]{32}", identifier) is not None, "invalid_attempt")
    home = Path.home()
    need(home == home.resolve(), "unsafe_permissions")
    protect(home, directory=True)
    root = home / ROOT
    attempt = root / identifier
    if verb == "new":
        root.mkdir(mode=0o700, exist_ok=True)
        protect(root, directory=True, private=True)
        absent(attempt)
        attempt.mkdir(mode=0o700)
        protect(attempt, directory=True, private=True)
        return {}
    protect(root, directory=True, private=True)
    protect(attempt, directory=True, private=True)
    if verb == "plan":
        return {"sha256": digest(check_plan(attempt, plan_hash, 300)[0])}
    need(re.fullmatch("[a-f0-9]{32}", token) is not None, "invalid_attempt")
    need(verb in ("reserve-dummy", "reserve-envelope", "finish-dummy", "finish-envelope"), "invalid_action")
    envelope = verb.endswith("-envelope")
    final = attempt / ("authorization.json" if envelope else "dummy.txt")
    partial = attempt / (token + ".part")
    absent(final)
    if verb.startswith("reserve-"):
        if envelope:
            check_plan(attempt, plan_hash, 180)
        fd = os.open(partial, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        os.close(fd)
        return {}
    raw = read(partial)
    need(digest(raw) == expected, "upload_hash_mismatch")
    remaining = None
    if envelope:
        plan, _ = check_plan(attempt, plan_hash, 180)
        value = canonical(raw)
        need(type(value) is dict and set(value) == {"serialized_approval", "signature"}
             and value["serialized_approval"] == plan.decode("ascii"), "envelope_plan_mismatch")
        import base64
        signature = base64.b64decode(value["signature"], validate=True)
        need(len(signature) == 64 and base64.b64encode(signature).decode("ascii") == value["signature"],
             "invalid_signature_encoding")
        _, remaining = check_plan(attempt, plan_hash, 180)
    publish_noreplace(partial, final)
    # A final file is usable only after cleanup and a fresh single-link check.
    try:
        final_hash = digest(read(final))
    except FileNotFoundError:
        raise Rejected("published_artifact_missing") from None
    need(final_hash == expected, "published_hash_mismatch")
    return {"sha256": final_hash, "remaining": remaining}

try:
    print(json.dumps({"ok": True, **main()}))
except Rejected as error:
    print(json.dumps({"ok": False, "code": error.args[0]}))
except FileExistsError:
    print('{"ok":false,"code":"destination_exists"}')
except (OSError, ValueError, TypeError, KeyError, UnicodeError):
    print('{"ok":false,"code":"remote_artifact_or_io"}')
'@

function Stop-Transfer([string]$Code) {
    throw "DMV_TRANSFER:$Code"
}

function Write-TransferLog([string]$Event, [string]$Id, [string]$Details = '') {
    $stamp = [DateTime]::UtcNow.ToString('o')
    Write-Host "$stamp $Event attempt=$Id $Details"
}

function Get-SshOptions {
    $identity = Join-Path ([Environment]::GetFolderPath('UserProfile')) '.ssh/dmv_pa_transfer'
    if (-not (Test-Path -LiteralPath $identity -PathType Leaf)) { Stop-Transfer 'ssh_identity_missing' }
    @('-F', 'NUL', '-i', $identity,
      '-o', 'StrictHostKeyChecking=yes', '-o', 'UpdateHostKeys=no',
      '-o', 'IdentitiesOnly=yes', '-o', 'ForwardAgent=no', '-o', 'ClearAllForwardings=yes',
      '-o', 'PreferredAuthentications=publickey', '-o', 'PasswordAuthentication=no',
      '-o', 'KbdInteractiveAuthentication=no',
      '-o', 'ConnectTimeout=10', '-o', 'ServerAliveInterval=5', '-o', 'ServerAliveCountMax=2')
    if ($script:InteractiveAuthentication) {
        @('-o', 'BatchMode=no', '-o', 'IdentityAgent=none')
    }
    else {
        @('-o', 'BatchMode=yes')
    }
}

function Test-TransferConsole {
    -not [Console]::IsInputRedirected
}

function New-TransferProcessStartInfo([string]$Executable, [string[]]$Arguments) {
    $info = [Diagnostics.ProcessStartInfo]::new()
    $info.FileName = $Executable
    # PowerShell 5.1 uses the Windows command-line string form of ProcessStartInfo.
    $quoted = foreach ($argument in $Arguments) {
        '"' + (($argument -replace '(\\*)"', '$1$1\"') -replace '(\\+)$', '$1$1') + '"'
    }
    $info.Arguments = $quoted -join ' '
    $info.UseShellExecute = $false
    $info.RedirectStandardInput = $false
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = -not $script:InteractiveAuthentication
    $info.EnvironmentVariables['SSH_ASKPASS_REQUIRE'] = 'never'
    $info
}

function Invoke-TransferProcess([string]$Executable, [string[]]$Arguments) {
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = New-TransferProcessStartInfo $Executable $Arguments
    try {
        if (-not $process.Start()) { Stop-Transfer 'ssh_process_start_failed' }
        $stderr = if ($process.StartInfo.RedirectStandardError) { $process.StandardError.ReadToEndAsync() }
        $output = $process.StandardOutput.ReadToEnd()
        $process.WaitForExit()
        if ($null -ne $stderr) { $null = $stderr.GetAwaiter().GetResult() }
        [pscustomobject]@{ ExitCode = $process.ExitCode; Output = $output }
    }
    finally { $process.Dispose() }
}

function Invoke-TransferSsh([string]$Command) {
    $exe = Join-Path $env:WINDIR 'System32/OpenSSH/ssh.exe'
    $result = Invoke-TransferProcess $exe (@(Get-SshOptions) + @($script:TransferHost, $Command))
    $output = $result.Output.TrimEnd([char[]](13, 10))
    if ($result.ExitCode -ne 0 -or -not $output -or $output -match '[\r\n]') {
        Stop-Transfer 'ssh_or_remote_command_failed'
    }
    $output
}

function Invoke-TransferScp([string]$Source, [string]$Destination) {
    $exe = Join-Path $env:WINDIR 'System32/OpenSSH/scp.exe'
    $result = Invoke-TransferProcess $exe (@('-q') + @(Get-SshOptions) + @('--', $Source, $Destination))
    if ($result.ExitCode -ne 0) { Stop-Transfer 'scp_failed' }
}

function Invoke-RemoteStep([string]$Verb, [string]$Id, [string]$Token = '-',
                           [string]$Sha256 = '-', [string]$PlanHash = '-') {
    # Pass the fixed helper as an argument so SSH inherits its local console input.
    # The encoded helper and the remaining verb/hex arguments contain no shell syntax.
    $commandFormat = 'python3 -I -B -c "import base64;exec(base64.b64decode(''{0}''))" {1} {2} {3} {4} {5}'
    $encoded = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes($script:RemoteProgram))
    $command = $commandFormat -f $encoded, $Verb, $Id, $Token, $Sha256, $PlanHash
    $reply = Invoke-TransferSsh $command | ConvertFrom-Json -ErrorAction Stop
    if ($reply.ok -ne $true) {
        $known = @('unsafe_permissions', 'destination_exists', 'artifact_size', 'noncanonical_json',
                   'invalid_plan', 'invalid_time', 'insufficient_time', 'plan_hash_mismatch',
                   'upload_hash_mismatch', 'envelope_plan_mismatch', 'invalid_signature_encoding',
                   'remote_artifact_or_io', 'published_artifact_missing', 'published_hash_mismatch')
        if ($known -ccontains $reply.code) { Stop-Transfer $reply.code }
        Stop-Transfer 'unexpected_remote_response'
    }
    $reply
}

function Assert-PlainPath([string]$Path, [bool]$Directory = $false) {
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if ($item.PSIsContainer -ne $Directory -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        Stop-Transfer 'unsafe_local_path'
    }
    $item
}

function Get-ArtifactHash([string]$Path) {
    $item = Assert-PlainPath $Path
    if ($item.Length -lt 1 -or $item.Length -gt 262144) { Stop-Transfer 'artifact_size' }
    (Get-FileHash -LiteralPath $Path -Algorithm SHA256 -ErrorAction Stop).Hash.ToLowerInvariant()
}

function Assert-Hash([string]$Actual, [string]$Expected) {
    if ($Actual -cne $Expected) { Stop-Transfer 'sha256_mismatch' }
}

function Assert-PlanBudget([string]$Text, [int]$Minimum) {
    $plan = ConvertFrom-Json -InputObject $Text -ErrorAction Stop
    $format = "yyyy-MM-dd'T'HH:mm:ss'Z'"
    $culture = [Globalization.CultureInfo]::InvariantCulture
    $style = [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal
    $start = [DateTimeOffset]::ParseExact([string]$plan.created_at_utc, $format, $culture, $style)
    $end = [DateTimeOffset]::ParseExact([string]$plan.expires_at_utc, $format, $culture, $style)
    $now = [DateTimeOffset]::UtcNow
    if ($plan.format -cne 'recognition-governance-root-cutover-v1' -or
        ($end - $start).TotalSeconds -le 0 -or ($end - $start).TotalSeconds -gt 600 -or
        $now -lt $start -or $now -ge $end) { Stop-Transfer 'invalid_time' }
    $remaining = [Math]::Floor(($end - $now).TotalSeconds)
    if ($remaining -lt $Minimum) { Stop-Transfer 'insufficient_time' }
    $remaining
}

function Read-ArtifactText([string]$Path) {
    $item = Assert-PlainPath $Path
    if ($item.Length -lt 1 -or $item.Length -gt 262144) { Stop-Transfer 'artifact_size' }
    [IO.File]::ReadAllText($item.FullName, [Text.UTF8Encoding]::new($false, $true))
}

function Get-RemoteArtifact([string]$Id, [string]$Folder, [string]$Name, [string]$Expected,
                            [int]$Minimum = 0) {
    $destination = Join-Path $Folder $Name
    if (Test-Path -LiteralPath $destination) { Stop-Transfer 'destination_exists' }
    $temporary = Join-Path $Folder (([Guid]::NewGuid().ToString('N')) + '.part')
    [IO.File]::Open($temporary, [IO.FileMode]::CreateNew).Dispose()
    try {
        $watch = [Diagnostics.Stopwatch]::StartNew()
        Invoke-TransferScp "$($script:TransferHost):.dmv-recovery-transfer/$Id/$Name" $temporary
        $downloadMs = $watch.ElapsedMilliseconds
        $watch.Restart()
        Assert-Hash (Get-ArtifactHash $temporary) $Expected
        $hashMs = $watch.ElapsedMilliseconds
        if ($Minimum -gt 0) {
            $remaining = Assert-PlanBudget (Read-ArtifactText $temporary) $Minimum
            Write-TransferLog 'plan_verified' $Id "sha256=$Expected remaining_s=$remaining"
        }
        [IO.File]::Move($temporary, $destination)
        Write-TransferLog 'download_verified' $Id "sha256=$Expected download_ms=$downloadMs hash_ms=$hashMs"
    }
    finally {
        if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) }
    }
}

function Send-RemoteArtifact([string]$Id, [string]$Path, [string]$Kind, [string]$PlanHash = '-') {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $hash = Get-ArtifactHash $Path
    $localHashMs = $watch.ElapsedMilliseconds
    $token = [Guid]::NewGuid().ToString('N')
    $null = Invoke-RemoteStep "reserve-$Kind" $Id $token $hash $PlanHash
    $watch.Restart()
    Invoke-TransferScp $Path "$($script:TransferHost):.dmv-recovery-transfer/$Id/$token.part"
    $uploadMs = $watch.ElapsedMilliseconds
    $watch.Restart()
    $reply = Invoke-RemoteStep "finish-$Kind" $Id $token $hash $PlanHash
    Assert-Hash $reply.sha256 $hash
    Write-TransferLog 'upload_verified' $Id "sha256=$hash upload_ms=$uploadMs local_hash_ms=$localHashMs remote_verify_ms=$($watch.ElapsedMilliseconds)"
    if ($Kind -eq 'envelope') {
        $remaining = [int]$reply.remaining
        if ($remaining -lt $script:ReturnBudget -or $remaining -gt 600) { Stop-Transfer 'unexpected_remote_response' }
        Write-TransferLog 'authorization_artifact_verified' $Id "sha256=$hash remaining_s=$remaining execution_authority=false"
    }
    $hash
}

function Invoke-GovernanceTransfer([string]$Operation, [string]$Id, [string]$PlanHash, [string]$LocalData) {
    $ErrorActionPreference = 'Stop'
    if ($script:InteractiveAuthentication -and -not (Test-TransferConsole)) {
        Stop-Transfer 'interactive_console_required'
    }
    $total = [Diagnostics.Stopwatch]::StartNew()
    if ($Operation -in @('NewAttempt', 'Rehearse')) {
        if ($Id -or $PlanHash) { Stop-Transfer 'unexpected_arguments' }
        $Id = [Guid]::NewGuid().ToString('N')
    }
    elseif ($Id -cnotmatch '\A[a-f0-9]{32}\z' -or $PlanHash -notmatch '\A[a-f0-9]{64}\z') {
        Stop-Transfer 'attempt_and_plan_sha256_required'
    }
    else { $PlanHash = $PlanHash.ToLowerInvariant() }

    $data = Assert-PlainPath $LocalData $true
    $root = Join-Path $data.FullName 'DmvGovernanceTransfer'
    $folder = Join-Path $root $Id
    if ($Operation -in @('NewAttempt', 'Rehearse')) {
        if (-not (Test-Path -LiteralPath $root)) { $null = New-Item -ItemType Directory -Path $root }
        $null = Assert-PlainPath $root $true
        $null = New-Item -ItemType Directory -Path $folder -ErrorAction Stop
        $null = Invoke-RemoteStep 'new' $Id
        Write-TransferLog 'attempt_created' $Id
        if ($Operation -eq 'Rehearse') {
            $dummy = Join-Path $folder 'dummy-original.txt'
            [IO.File]::WriteAllText($dummy, "DMV transfer rehearsal $Id", [Text.Encoding]::ASCII)
            $hash = Send-RemoteArtifact $Id $dummy 'dummy'
            Get-RemoteArtifact $Id $folder 'dummy.txt' $hash
            Write-TransferLog 'rehearsal_complete' $Id "round_trip_ms=$($total.ElapsedMilliseconds)"
        }
        return
    }
    $null = Assert-PlainPath $root $true
    $null = Assert-PlainPath $folder $true
    if ($Operation -eq 'GetPlan') {
        $reply = Invoke-RemoteStep 'plan' $Id '-' '-' $PlanHash
        Assert-Hash $reply.sha256 $PlanHash
        Get-RemoteArtifact $Id $folder 'plan.json' $PlanHash $script:OfflineBudget
        return
    }

    $plan = Join-Path $folder 'plan.json'
    Assert-Hash (Get-ArtifactHash $plan) $PlanHash
    $planText = Read-ArtifactText $plan
    $null = Assert-PlanBudget $planText $script:ReturnBudget
    $envelopePath = Join-Path $folder 'envelope.json'
    $envelope = ConvertFrom-Json -InputObject (Read-ArtifactText $envelopePath) -ErrorAction Stop
    if (@($envelope.PSObject.Properties).Count -ne 2 -or
        $envelope.serialized_approval -cne $planText -or $envelope.signature -cnotmatch '\A[A-Za-z0-9+/]{86}==\z') {
        Stop-Transfer 'invalid_envelope'
    }
    $null = Send-RemoteArtifact $Id $envelopePath 'envelope' $PlanHash
}

if ($MyInvocation.InvocationName -ne '.') {
    try {
        Invoke-GovernanceTransfer $Action $AttemptId $ExpectedPlanSha256 (
            [Environment]::GetFolderPath('LocalApplicationData'))
    }
    catch {
        $message = $_.Exception.Message
        $code = 'local_input_or_io'
        if ($message -cmatch '^DMV_TRANSFER:([a-z0-9_]+)$') { $code = $Matches[1] }
        $stamp = [DateTime]::UtcNow.ToString('o')
        [Console]::Error.WriteLine("$stamp ERROR $code")
        exit 1
    }
}
