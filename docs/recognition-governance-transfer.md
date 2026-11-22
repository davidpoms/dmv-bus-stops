# Governance recovery artifact transfer

This Windows PowerShell 5.1 coordinator transfers the public recovery plan and
signed authorization envelope. It handles no governance key material and grants
no execution authority. Keep the signer offline and move only the artifacts
between the signer and the network-connected transfer computer. Treat the
signed envelope as sensitive while it is usable.

## One-time operator setup

- Use Windows OpenSSH with its normal SFTP-based SCP mode and the dedicated
  `~/.ssh/dmv_pa_transfer` authentication key. Verify the saved host key for
  `ssh.pythonanywhere.com` against PythonAnywhere's published fingerprint before
  use. The coordinator uses the existing Windows OpenSSH `known_hosts` store,
  strict verification, and public-key-only authentication as `davidpoms`.
- Default batch mode requires the dedicated SSH key to be available without a
  prompt, for example through an already-running agent. To use the existing
  passphrase-protected key directly from a Windows console, select
  `-InteractiveAuthentication`. This mode uses no agent and gives OpenSSH
  the local console for its key-unlock prompt. Both modes disable agent
  forwarding and PythonAnywhere password and keyboard-interactive fallback.
- Keep `%LOCALAPPDATA%\DmvGovernanceTransfer` inside the connected user's private
  profile and away from any directory holding the recovery private key. Confirm
  nobody else can write there. The coordinator refuses local reparse points at
  its staging roots and inputs. On PythonAnywhere, it checks the ownership and
  mode of the home directory and uses private, owner-only directories under
  `/home/davidpoms/.dmv-recovery-transfer`. A group-writable home such as mode
  `0775` fails this check. Resolve that separately in the operator console.
- PythonAnywhere must provide `python3` and support exclusive hard-link creation
  on the staging filesystem. The dummy rehearsal exercises that operation.
  The SSH credential is an account credential. The coordinator's fixed paths
  do not restrict what the server grants to that key.

[PythonAnywhere SSH access](https://help.pythonanywhere.com/pages/SSHAccess/)

## Rehearse with dummy data

Run from the repository in a regular Windows PowerShell console. If the SSH
agent is disabled, the following command requires no administrator privileges,
service changes, or new credentials. Enter the existing SSH key's passphrase
only in OpenSSH's prompt. SSH and SCP make separate connections, so expect
multiple prompts. Use the same switch for `NewAttempt`, `GetPlan`, and
`SendEnvelope` when operating without an agent. Redirected console input is
refused in this mode.

```powershell
.\scripts\operator\transfer_governance_recovery.ps1 -Action Rehearse -InteractiveAuthentication
```

Omit `-InteractiveAuthentication` to use the default batch mode with an
already-unlocked identity. If interactive authentication fails or is cancelled,
the coordinator stops and reports a sanitized error. OpenSSH prompts and
diagnostics appear directly in the operator's console.

The rehearsal creates a fresh attempt, uploads a dummy text file, checks its
hash on the host, downloads the checked result, and compares the full SHA-256
locally. Logs show outbound and inbound transfer times, local hash time, remote
verification round-trip time, and end-to-end time. No recovery plan is used.
Time the offline media handoff separately with dummy files.

## Transfer an approved plan and envelope

1. Run `-Action NewAttempt` before starting the plan timer. Record the printed
   attempt ID. If preparing a real plan is separately authorized, use the existing
   PythonAnywhere runbook and write its canonical output to
   `/home/davidpoms/.dmv-recovery-transfer/<attempt-id>/plan.json`. Record the
   independently reviewed plan SHA-256 from the host console. The coordinator
   does not create the plan.
2. Download it using the expected full digest. The host checks canonical JSON
   and expiry; Windows verifies the bytes and checks UTC again. Both must see
   at least 300 seconds remaining before handoff.

   ```powershell
   .\scripts\operator\transfer_governance_recovery.ps1 -Action GetPlan -AttemptId <attempt-id> -ExpectedPlanSha256 <reviewed-sha256>
   ```

3. Move `plan.json` from `%LOCALAPPDATA%\DmvGovernanceTransfer\<attempt-id>` to the
   offline signer using your approved handoff. Use the existing offline signing
   procedure. Review and type the exact digest and unlock the recovery key
   yourself. Copy only the resulting public envelope back to the connected
   attempt as `envelope.json`.
4. Return the envelope. The coordinator checks its exact plan bytes against the
   reviewed plan, validates the envelope shape and signature encoding, and
   verifies the uploaded SHA-256 before publishing `authorization.json` in the
   remote attempt. Windows and the host enforce a 180-second minimum remaining
   budget. The logged time is sampled before finalization; recheck the deadline
   before any separately authorized operation.

   ```powershell
   .\scripts\operator\transfer_governance_recovery.ps1 -Action SendEnvelope -AttemptId <attempt-id> -ExpectedPlanSha256 <reviewed-sha256>
   ```

`authorization_artifact_verified` confirms delivery and exact-plan binding.
Cryptographic admission, current scope, audit freshness and production
execution are evaluated by the existing recovery ceremony. Transport verification
never invokes it or publishes a governance certificate.

Each transfer stages a unique temporary file. The host verifies the upload
before creating the final name with an exclusive hard link on NFS. It then
removes the temporary name. Success requires a fresh check of the final
file's type, ownership, permissions, single-link count, and full SHA-256.
A failure or interruption can leave the final name absent, the final file
with two links, or a complete single-link final file whose acknowledgement
was lost. The coordinator leaves the final file alone and refuses to
overwrite it on retry.

If a transfer fails or its acknowledgement is lost, use this read-only check
in the existing host console before retrying. Substitute the reported attempt
ID. Use `dummy.txt` instead of `authorization.json` for a rehearsal.

```bash
dir="$HOME/.dmv-recovery-transfer/<attempt-id>"
if [ -d "$dir" ] && [ ! -L "$dir" ]; then
    find "$dir" -mindepth 1 -maxdepth 1 -printf '%f type=%y links=%n inode=%i\n'
    if [ -f "$dir/authorization.json" ] && [ ! -L "$dir/authorization.json" ]; then
        stat -c 'type=%F owner=%u mode=%a links=%h inode=%i' -- "$dir/authorization.json"
        sha256sum -- "$dir/authorization.json"
    fi
else
    printf '%s\n' 'STOP: attempt directory missing or unsafe'
fi
```

- A protected regular final file owned by the custodian, with one hard link
  and the expected full digest, can be treated as delivered. Recheck the deadline and scope before considering any
  separately authorized operation.
- If the final name is absent, a new upload reserves a fresh temporary name.
  Retry only if the same plan is still current and meets the time budget.
- If the final name exists but has the wrong type, digest, or link count,
  preserve all files and stop for review. An interruption between linking
  and unlinking may leave the final and a temporary file sharing an inode.
  Do not use that envelope or remove either name as part of a retry.

The UTC log contains event labels, attempt IDs, full artifact digests, elapsed
times and sanitized error codes. If SSH fails, check the stored host pin and
agent state in your own terminal. Keep raw debug output and credentials out of
shared logs.

[Existing recovery ceremony](recognition-governance-key-recovery.md)
