# Manual encrypted Supabase logical backup

## Purpose and scope

This workflow creates a **manual logical backup of user-managed database schemas** for SCRAPERCREATOR. It is intended as a preservation checkpoint before any operational-data cleanup.

It is **not** a full Supabase project backup. Supabase CLI `db dump` excludes managed schemas such as `auth` and `storage`, plus schemas created by extensions. It also does not back up Storage object binaries, Edge Function source/deployments, project secrets, Auth configuration, or the complete project configuration. Do not treat it as a complete disaster-recovery image.

The archive contains three SQL dumps:

- `roles.sql`: custom database roles.
- `schema.sql`: user-managed schemas, tables, functions, triggers, policies, and other schema objects included by the CLI.
- `data.sql`: table data using `COPY` statements.

The workflow fails closed unless the schema and data dumps contain the SCRAPERCREATOR preservation tables, including `private.project_memory` and `private.project_work_log`. It then creates a SHA-256 manifest, encrypts the archive with GPG AES-256, decrypts it again on the runner to test the encryption round-trip, and uploads only the encrypted archive plus its checksum.

## Repository visibility and artifact confidentiality

The GitHub repository is public. Workflow artifacts from a public repository can be downloaded by repository readers. Therefore:

- Never upload plaintext SQL files or an unencrypted archive.
- The workflow requires an explicit manual confirmation before running.
- The artifact is encrypted before upload and retained for 7 days.
- Download the encrypted artifact and checksum before they expire, then store them in private/offline storage.
- Save the decryption passphrase separately in a password manager. Without it, the encrypted artifact cannot be recovered.

## Required GitHub Actions secrets

Configure these under **Settings → Secrets and variables → Actions** for `renderscraper1/SCRAPERCREATOR`:

### `SUPABASE_DB_URL`

Use the PostgreSQL **Session Pooler** connection URI from the Supabase Dashboard Connect panel for project `dqbutacrhqqdlvcaheuh`. Use the Session Pooler (IPv4-compatible) connection, normally on port `5432`; do not use the direct database hostname for a GitHub-hosted runner.

This value contains the database password. Enter it directly into GitHub's secret editor. Never commit it, put it in a workflow input, or send it through chat. This is the database password, not the Supabase anon key or service-role API key.

If the existing database password is unknown, do not reset it casually: changing it can break applications and other integrations that still use the old connection string. First identify and update every dependent secret/connection.

### `BACKUP_ENCRYPTION_PASSPHRASE`

Generate a random passphrase of at least 32 characters, store it as a GitHub Actions secret, and save a separate copy in a password manager or secure offline location. Do not use a chat message or repository file to transport it.

## Running the backup

After the workflow is merged into the default branch and both secrets are configured:

1. Open the repository's **Actions** tab.
2. Select **Manual encrypted Supabase backup**.
3. Choose **Run workflow**.
4. Check the confirmation that the artifact will be publicly downloadable in encrypted form.
5. Wait for all steps to complete successfully.
6. Download `scrapercreator-encrypted-backup-*` and its `.sha256` file from the run's Artifacts section.
7. Store both files privately before the 7-day retention expires.

A successful workflow run is not yet proof of recoverability. The next gate is a restore test against a separate disposable Supabase project, followed by verification of table counts and preservation records. Never test restoration by overwriting the production project.

## Decrypting and inspecting an artifact

On a trusted machine with GPG and tar installed, verify the checksum first:

```bash
sha256sum -c scrapercreator-db-<run-id>-<attempt>.tar.gz.gpg.sha256
```

Decrypt using the separately stored passphrase:

```bash
gpg --output scrapercreator-backup.tar.gz --decrypt scrapercreator-db-<run-id>-<attempt>.tar.gz.gpg
tar -tzf scrapercreator-backup.tar.gz
mkdir scrapercreator-backup
tar -xzf scrapercreator-backup.tar.gz -C scrapercreator-backup
cd scrapercreator-backup
sha256sum -c SHA256SUMS
```

Do not upload decrypted files to this public repository.

## Restore cautions

Restore into a separate test project first. Supabase CLI documentation notes that managed schemas are excluded from `db dump`, and privileges/default privileges may differ on a target project. Custom role passwords may need to be reset after restoration. Review the dump and target project configuration before applying any SQL.

Preserve the encrypted archive, its checksum, and the passphrase independently. Do not delete production rows until the restore test confirms that the required SCRAPERCREATOR data and learning records can be recovered.
