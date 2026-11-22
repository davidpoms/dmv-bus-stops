"""Local-only coordinator tests. No SSH credentials or network connections."""
import base64
from datetime import datetime, timedelta, timezone
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[1]
COORDINATOR = ROOT / 'scripts/operator/transfer_governance_recovery.ps1'
SOURCE = re.search(r"\$script:RemoteProgram = @'\n(.*?)\n'@", COORDINATOR.read_text(), re.S)[1]
# Load the helpers without invoking the SSH entry point.
HELPERS = SOURCE.split('\ntry:\n    print(', 1)[0]


def canonical(value):
    return json.dumps(value, sort_keys=True, separators=(',', ':')).encode('ascii')


def sha256(raw):
    return hashlib.sha256(raw).hexdigest()


def dummy_plan(now, remaining=550):
    start = now + timedelta(seconds=remaining - 600)
    deadline = now + timedelta(seconds=remaining)
    stamp = lambda value: value.strftime('%Y-%m-%dT%H:%M:%SZ')
    return canonical(dict(format='recognition-governance-root-cutover-v1', id='synthetic',
                          old_root={}, new_root={}, scope={}, reason='transport test only',
                          recovery_key_sha256='0' * 64, created_at_utc=stamp(start),
                          expires_at_utc=stamp(deadline)))


class RemoteTransferTests(unittest.TestCase):
    def setUp(self):
        self.home = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.home.chmod(0o700)
        self.identifier = 'a' * 32
        self.token = 'b' * 32
        self.path = self.home / '.dmv-recovery-transfer' / self.identifier
        self.program = {}
        exec(HELPERS, self.program)
        self.enterContext(patch.object(Path, 'home', return_value=self.home))
        if os.name == 'nt':
            # Exercise native link counts and file types on Windows. The
            # POSIX mode and ownership predicate is tested separately below.
            def protect_windows(path, directory=False, private=False):
                info = path.lstat()
                valid = stat.S_ISDIR(info.st_mode) if directory else (
                    stat.S_ISREG(info.st_mode) and info.st_nlink == 1)
                self.program['need'](valid, 'unsafe_permissions')

            self.program['protect'] = protect_windows
        self.run_step('new')

    def run_step(self, verb, transfer_hash='-', plan_hash='-'):
        args = ['-', verb, self.identifier, self.token, transfer_hash, plan_hash]
        with patch.object(sys, 'argv', args):
            return self.program['main']()

    def put(self, name, raw):
        path = self.path / name
        path.write_bytes(raw)
        path.chmod(0o600)
        return sha256(raw)

    def test_full_hash_binding_and_exclusive_publish(self):
        plan = dummy_plan(datetime.now(timezone.utc))
        plan_hash = self.put('plan.json', plan)
        self.assertEqual(plan_hash, self.run_step('plan', plan_hash=plan_hash)['sha256'])
        self.run_step('reserve-envelope', plan_hash=plan_hash)
        fake_signature = base64.b64encode(bytes(64)).decode('ascii')
        wrong = canonical(dict(serialized_approval='{}', signature=fake_signature))
        wrong_hash = self.put(self.token + '.part', wrong)
        with self.assertRaisesRegex(self.program['Rejected'], 'upload_hash_mismatch'):
            self.run_step('finish-envelope', '0' * 64, plan_hash)
        with self.assertRaisesRegex(self.program['Rejected'], 'envelope_plan_mismatch'):
            self.run_step('finish-envelope', wrong_hash, plan_hash)
        final = self.path / 'authorization.json'
        self.assertFalse(final.exists())
        envelope = canonical(dict(serialized_approval=plan.decode(), signature=fake_signature))
        envelope_hash = self.put(self.token + '.part', envelope)
        self.assertEqual(envelope_hash, self.run_step('finish-envelope', envelope_hash, plan_hash)['sha256'])
        self.assertEqual(envelope, final.read_bytes())
        self.assertEqual(1, final.stat().st_nlink)
        self.assertFalse((self.path / (self.token + '.part')).exists())
        with self.assertRaisesRegex(self.program['Rejected'], 'destination_exists'):
            self.run_step('reserve-envelope', plan_hash=plan_hash)
        self.assertEqual(envelope, final.read_bytes())

    def test_interrupted_upload_does_not_publish_and_retry_uses_new_part(self):
        self.run_step('reserve-dummy')
        interrupted = self.token + '.part'
        complete = b'synthetic finished upload'
        self.put(interrupted, complete[:4])
        with self.assertRaisesRegex(self.program['Rejected'], 'upload_hash_mismatch'):
            self.run_step('finish-dummy', sha256(complete))
        final = self.path / 'dummy.txt'
        self.assertFalse(final.exists())

        self.token = 'c' * 32
        self.run_step('reserve-dummy')
        self.run_step('finish-dummy', self.put(self.token + '.part', complete))
        self.assertEqual(complete, final.read_bytes())
        self.assertEqual(1, final.stat().st_nlink)
        self.assertEqual(complete[:4], (self.path / interrupted).read_bytes())

    def test_publication_race_preserves_destination_and_staged_bytes(self):
        self.run_step('reserve-dummy')
        partial = self.token + '.part'
        upload_hash = self.put(partial, b'staged bytes')
        publish = self.program['publish_noreplace']

        def publish_after_competitor(source, final):
            final.write_bytes(b'first publisher')
            publish(source, final)

        with patch.dict(self.program, publish_noreplace=publish_after_competitor):
            with self.assertRaises(FileExistsError):
                self.run_step('finish-dummy', upload_hash)
        self.assertEqual(b'first publisher', (self.path / 'dummy.txt').read_bytes())
        self.assertEqual(b'staged bytes', (self.path / partial).read_bytes())

    def test_lost_acknowledgement_leaves_single_link_and_retry_refuses(self):
        self.run_step('reserve-dummy')
        partial = self.token + '.part'
        content = b'verified before acknowledgement was lost'
        upload_hash = self.put(partial, content)
        publish = self.program['publish_noreplace']

        def publish_then_interrupt(source, final):
            publish(source, final)
            raise InterruptedError

        with patch.dict(self.program, publish_noreplace=publish_then_interrupt):
            with self.assertRaises(InterruptedError):
                self.run_step('finish-dummy', upload_hash)
        final = self.path / 'dummy.txt'
        self.assertEqual(content, final.read_bytes())
        self.assertEqual(1, final.stat().st_nlink)
        self.assertFalse((self.path / partial).exists())
        with self.assertRaisesRegex(self.program['Rejected'], 'destination_exists'):
            self.run_step('finish-dummy', upload_hash)
        self.assertEqual(content, final.read_bytes())

    def test_interruption_before_link_preserves_part(self):
        self.run_step('reserve-dummy')
        partial = self.path / (self.token + '.part')
        raw = b'verified before publication'
        upload_hash = self.put(partial.name, raw)
        with patch.object(os, 'link', side_effect=InterruptedError):
            with self.assertRaises(InterruptedError):
                self.run_step('finish-dummy', upload_hash)
        self.assertFalse((self.path / 'dummy.txt').exists())
        self.assertEqual(raw, partial.read_bytes())
        self.assertEqual(1, partial.stat().st_nlink)

    def test_interruption_after_link_leaves_both_names_and_retry_refuses(self):
        self.run_step('reserve-dummy')
        partial = self.path / (self.token + '.part')
        final = self.path / 'dummy.txt'
        raw = b'verified before cleanup'
        upload_hash = self.put(partial.name, raw)
        with patch.object(Path, 'unlink', side_effect=InterruptedError):
            with self.assertRaises(InterruptedError):
                self.run_step('finish-dummy', upload_hash)
        self.assertTrue(os.path.samefile(partial, final))
        with self.assertRaisesRegex(self.program['Rejected'], 'unsafe_permissions'):
            self.program['read'](final)
        for verb in ('reserve-dummy', 'finish-dummy'):
            with self.assertRaisesRegex(self.program['Rejected'], 'destination_exists'):
                self.run_step(verb, upload_hash)
        for path in (partial, final):
            self.assertEqual(raw, path.read_bytes())
            self.assertEqual(2, path.stat().st_nlink)

    def test_final_link_count_is_checked_after_cleanup(self):
        self.run_step('reserve-dummy')
        partial = self.path / (self.token + '.part')
        final = self.path / 'dummy.txt'
        extra = self.path / 'extra.part'
        upload_hash = self.put(partial.name, b'verified dummy bytes')
        publish = self.program['publish_noreplace']

        def add_link_after_cleanup(source, destination):
            publish(source, destination)
            os.link(destination, extra)

        with patch.dict(self.program, publish_noreplace=add_link_after_cleanup):
            with self.assertRaisesRegex(self.program['Rejected'], 'unsafe_permissions'):
                self.run_step('finish-dummy', upload_hash)
        self.assertFalse(partial.exists())
        self.assertTrue(os.path.samefile(final, extra))
        self.assertEqual(2, final.stat().st_nlink)

    def test_final_digest_and_missing_file_fail_closed(self):
        for label in ('published_hash_mismatch', 'published_artifact_missing'):
            with self.subTest(label=label):
                self.identifier = 'c' * 32 if label == 'published_hash_mismatch' else 'd' * 32
                self.path = self.path.parent / self.identifier
                self.run_step('new')
                self.run_step('reserve-dummy')
                partial = self.path / (self.token + '.part')
                final = self.path / 'dummy.txt'
                raw = b'verified dummy bytes'
                upload_hash = self.put(partial.name, raw)
                read = self.program['read']

                def read_after_cleanup(path):
                    if path == final:
                        self.assertFalse(partial.exists())
                        if label == 'published_artifact_missing':
                            raise FileNotFoundError
                        return b'unexpected dummy bytes'
                    return read(path)

                with patch.dict(self.program, read=read_after_cleanup):
                    with self.assertRaisesRegex(self.program['Rejected'], label):
                        self.run_step('finish-dummy', upload_hash)
                self.assertEqual(raw, final.read_bytes())
                self.assertEqual(1, final.stat().st_nlink)

    def test_expired_low_budget_and_noncanonical_plans_rejected(self):
        now = datetime.now(timezone.utc)
        for raw, failure in ((dummy_plan(now, -1), 'invalid_time'),
                             (dummy_plan(now, 250), 'insufficient_time'),
                             (dummy_plan(now) + b'\n', 'noncanonical_json')):
            with self.subTest(failure=failure), self.assertRaisesRegex(self.program['Rejected'], failure):
                self.run_step('plan', plan_hash=self.put('plan.json', raw))
        permit = self.put('plan.json', dummy_plan(now, 190))
        self.run_step('reserve-envelope', plan_hash=permit)
        # A different plan cannot be substituted after staging.
        self.put('plan.json', dummy_plan(now, 170))
        with self.assertRaisesRegex(self.program['Rejected'], 'plan_hash_mismatch'):
            self.run_step('reserve-envelope', plan_hash=permit)
        with self.assertRaisesRegex(self.program['Rejected'], 'insufficient_time'):
            self.run_step('reserve-envelope', plan_hash=sha256((self.path / 'plan.json').read_bytes()))

    def test_posix_permissions_reject_0775_symlinks_and_hard_links(self):
        program = {}
        exec(HELPERS, program)
        for kind, mode, owner, links in ((True, 0o40775, 42, 1), (True, 0o120700, 42, 1),
                                          (False, 0o100600, 42, 2), (False, 0o100600, 43, 1),
                                          (False, 0o100664, 42, 1)):
            item = SimpleNamespace(lstat=lambda: SimpleNamespace(st_mode=mode, st_uid=owner, st_nlink=links))
            with self.subTest(mode=mode, owner=owner, links=links), patch.object(os, 'geteuid', return_value=42, create=True):
                with self.assertRaisesRegex(program['Rejected'], 'unsafe_permissions'):
                    program['protect'](item, directory=kind)


@unittest.skipUnless(os.name == 'nt' and shutil.which('powershell.exe'), 'Windows PowerShell unavailable')
class WindowsTransferTests(unittest.TestCase):
    def test_rehearsal_plan_envelope_and_corrupt_transport(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            local = root / 'local'
            remote = root / 'remote'
            for folder in (local, remote):
                folder.mkdir()
            bridge = root / 'bridge.py'
            bridge.write_text(
                'import json, sys\nfrom pathlib import Path\n'
                'home = Path(sys.argv.pop(1))\n'
                + HELPERS
                + '\nPath.home = classmethod(lambda cls: home)\n'
                  'protect = lambda *a, **kw: None\n'
                  'try:\n    print(json.dumps({"ok": True, **main()}))\n'
                  'except Rejected as error:\n    print(json.dumps({"ok": False, "code": error.args[0]}))\n',
                encoding='ascii',
            )
            plan = dummy_plan(datetime.now(timezone.utc))
            fixture = root / 'fixture'
            fixture.mkdir()
            (fixture / 'plan').write_bytes(plan)
            (fixture / 'envelope').write_bytes(canonical(dict(
                serialized_approval=plan.decode(), signature=base64.b64encode(bytes(64)).decode(),
            )))
            harness = root / 'harness.ps1'
            harness.write_text(r"""
$ErrorActionPreference = 'Stop'
. $env:DMV_TEST_COORDINATOR -Action Rehearse
& {
    function Test-Path { return $true }
    $batch = @(Get-SshOptions)
    $batchProcess = New-TransferProcessStartInfo 'ssh.exe' $batch
    if ($batch -cnotcontains 'BatchMode=yes' -or $batch -ccontains 'IdentityAgent=none' -or
        -not $batchProcess.RedirectStandardError) { throw 'default batch mode changed' }

    $script:InteractiveAuthentication = $true
    try {
        $interactive = @(Get-SshOptions)
        $interactiveProcess = New-TransferProcessStartInfo 'ssh.exe' $interactive
        if ($interactive -cnotcontains 'BatchMode=no' -or $interactive -ccontains 'BatchMode=yes' -or
            $interactive -cnotcontains 'IdentityAgent=none' -or
            $interactiveProcess.RedirectStandardInput -or $interactiveProcess.RedirectStandardError -or
            -not $interactiveProcess.RedirectStandardOutput -or
            $interactiveProcess.EnvironmentVariables['SSH_ASKPASS_REQUIRE'] -cne 'never') {
            throw 'interactive process did not preserve console input and error handles'
        }
        try {
            Invoke-GovernanceTransfer Rehearse '' '' $env:DMV_TEST_LOCAL
            throw 'redirected console was accepted'
        }
        catch { if ($_.Exception.Message -ne 'DMV_TRANSFER:interactive_console_required') { throw } }

        function Invoke-TransferProcess {
            [pscustomobject]@{ExitCode = 255; Output = 'synthetic transport failure details'}
        }
        try { Invoke-TransferSsh 'test'; throw 'failed SSH was accepted' }
        catch { if ($_.Exception.Message -ne 'DMV_TRANSFER:ssh_or_remote_command_failed') { throw } }
        try { Invoke-TransferScp 'source' 'target'; throw 'failed SCP was accepted' }
        catch { if ($_.Exception.Message -ne 'DMV_TRANSFER:scp_failed') { throw } }
    }
    finally { $script:InteractiveAuthentication = $false }

    foreach ($options in @(,$batch; ,$interactive)) {
        foreach ($required in @('StrictHostKeyChecking=yes', 'UpdateHostKeys=no', 'ForwardAgent=no',
                                'IdentitiesOnly=yes', 'PreferredAuthentications=publickey',
                                'PasswordAuthentication=no', 'KbdInteractiveAuthentication=no')) {
            if ($options -cnotcontains $required) { throw 'missing secure SSH option' }
        }
        $identity = [Array]::IndexOf($options, '-i')
        if ($identity -lt 0 -or (Split-Path -Leaf $options[$identity + 1]) -cne 'dmv_pa_transfer') {
            throw 'unexpected SSH identity'
        }
    }
}
$native = Invoke-TransferProcess $env:DMV_TEST_PYTHON @(
    '-B', '-c', 'import json,sys; print(json.dumps(sys.argv[1:]))',
    'space value', 'quote"value', 'trail\')
$decoded = ConvertFrom-Json -InputObject $native.Output
if ($native.ExitCode -ne 0 -or $decoded.Count -ne 3 -or $decoded[0] -cne 'space value' -or
    $decoded[1] -cne 'quote"value' -or $decoded[2] -cne 'trail\') {
    throw 'native argument quoting changed subprocess arguments'
}
& {
    function Invoke-TransferSsh {
        ConvertTo-Json -Compress @{ok=$false; code=$code}
    }
    $approved = @('destination_exists', 'unsafe_permissions', 'remote_artifact_or_io',
                  'published_artifact_missing', 'published_hash_mismatch')
    foreach ($code in ($approved + 'synthetic private path /not/logged')) {
        $expected = if ($code -in $approved) { $code } else { 'unexpected_remote_response' }
        try {
            Invoke-RemoteStep 'finish-dummy' ('a' * 32)
            throw 'publication failure was accepted'
        }
        catch {
            if ($_.Exception.Message -cne "DMV_TRANSFER:$expected") { throw }
        }
    }
}
function Invoke-TransferSsh([string]$Command) {
    if ($Command -cnotmatch "base64\.b64decode\('([A-Za-z0-9+/=]+)'\)") {
        throw 'remote helper was not passed as an argument'
    }
    $decoded = [Text.Encoding]::ASCII.GetString([Convert]::FromBase64String($Matches[1]))
    if ($decoded -cne $script:RemoteProgram) { throw 'remote helper bytes changed' }
    $parts = $Command.Split(' ')
    $arguments = $parts[-5..-1]
    & $env:DMV_TEST_PYTHON -B $env:DMV_TEST_BRIDGE $env:DMV_TEST_REMOTE @arguments
    if ($LASTEXITCODE) { throw 'test transport failed' }
}
function Invoke-TransferScp([string]$Source, [string]$Destination) {
    $prefix = "$($script:TransferHost):"
    if ($Source.StartsWith($prefix)) {
        $Source = Join-Path $env:DMV_TEST_REMOTE $Source.Substring($prefix.Length)
    }
    elseif ($Destination.StartsWith($prefix)) {
        $Destination = Join-Path $env:DMV_TEST_REMOTE $Destination.Substring($prefix.Length)
    }
    else { throw 'unexpected transport invocation' }
    [IO.File]::Copy($Source, $Destination, $true)
    if ($script:CorruptCopy) { [IO.File]::AppendAllText($Destination, 'corrupt') }
}
Invoke-GovernanceTransfer Rehearse '' '' $env:DMV_TEST_LOCAL
& {
    # Only the console-presence predicate is simulated; all transfer stages
    # run again through the same local transport fixture in interactive mode.
    function Test-TransferConsole { return $true }
    $script:InteractiveAuthentication = $true
    try { Invoke-GovernanceTransfer Rehearse '' '' $env:DMV_TEST_LOCAL }
    finally { $script:InteractiveAuthentication = $false }
}
$root = Join-Path $env:DMV_TEST_LOCAL DmvGovernanceTransfer
$before = @(Get-ChildItem $root -Directory | Select-Object -ExpandProperty Name)
Invoke-GovernanceTransfer NewAttempt '' '' $env:DMV_TEST_LOCAL
$attempt = Get-ChildItem $root -Directory | Where-Object { $_.Name -notin $before }
$id = $attempt.Name
$remoteRoot = Join-Path $env:DMV_TEST_REMOTE '.dmv-recovery-transfer'
$remoteAttempt = Join-Path $remoteRoot $id
$remotePlan = Join-Path $remoteAttempt 'plan.json'
[IO.File]::Copy((Join-Path $env:DMV_TEST_FIXTURE 'plan'), $remotePlan)
$hash = (Get-FileHash $remotePlan).Hash
$script:CorruptCopy = $true
try {
    Invoke-GovernanceTransfer GetPlan $id $hash $env:DMV_TEST_LOCAL
    throw 'corrupt transport accepted'
}
catch { if ($_.Exception.Message -ne 'DMV_TRANSFER:sha256_mismatch') { throw } }
if (Test-Path (Join-Path $attempt.FullName 'plan.json')) { throw 'corruption published locally' }
$script:CorruptCopy = $false
try {
    Invoke-GovernanceTransfer GetPlan ($id + [char]10) $hash $env:DMV_TEST_LOCAL
    throw 'bad attempt accepted'
}
catch { if ($_.Exception.Message -ne 'DMV_TRANSFER:attempt_and_plan_sha256_required') { throw } }
Invoke-GovernanceTransfer GetPlan $id $hash $env:DMV_TEST_LOCAL
[IO.File]::Copy((Join-Path $env:DMV_TEST_FIXTURE 'envelope'), (Join-Path $attempt.FullName 'envelope.json'))
Invoke-GovernanceTransfer SendEnvelope $id $hash $env:DMV_TEST_LOCAL
try {
    Invoke-GovernanceTransfer SendEnvelope $id $hash $env:DMV_TEST_LOCAL
    throw 'existing authorization overwritten'
}
catch { if ($_.Exception.Message -ne 'DMV_TRANSFER:destination_exists') { throw } }
""", encoding='ascii')
            env = dict(os.environ, DMV_TEST_COORDINATOR=str(COORDINATOR), DMV_TEST_PYTHON=sys.executable,
                       DMV_TEST_BRIDGE=str(bridge), DMV_TEST_REMOTE=str(remote), DMV_TEST_LOCAL=str(local),
                       DMV_TEST_FIXTURE=str(fixture))
            result = subprocess.run(['powershell.exe', '-NoProfile', '-NonInteractive',
                                     '-ExecutionPolicy', 'RemoteSigned', '-File', str(harness)],
                                    env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=60)
            self.assertEqual(0, result.returncode, result.stdout + result.stderr)
            self.assertEqual(2, result.stdout.count('rehearsal_complete'))
            self.assertIn('authorization_artifact_verified', result.stdout)
            outputs = list(remote.glob('.dmv-recovery-transfer/*/authorization.json'))
            self.assertEqual(1, len(outputs))
            self.assertEqual((fixture / 'envelope').read_bytes(), outputs[0].read_bytes())
