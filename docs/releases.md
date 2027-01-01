# Releases

A pushed tag `vMAJOR.MINOR.PATCH` (for example, `v1.0.1`) starts the Release workflow.
The tagged commit must belong to the history of `main`; a tag on an unmerged
feature branch fails validation. Pushing to `main` alone does not publish a release.
The workflow must already exist at the tagged commit.

The workflow runs local unit tests, builds a signed release APK and Android App
Bundle, and publishes a GitHub Release with generated notes, the APK, AAB,
R8 mapping file, and SHA-256 checksums. Only the publish job has write access.

## Configure signing once

Use one persistent release keystore and keep an offline backup of it and its
passwords. Reuse an existing production key if the app has already been distributed.
Losing or replacing the signing key prevents APK updates over existing installs.
Earlier releases signed with a debug key require a separate migration or reinstall.

Add these repository secrets in **Settings → Secrets and variables → Actions**:

| Secret | Value |
| --- | --- |
| `ANDROID_KEYSTORE_BASE64` | Base64 encoding of the release keystore |
| `ANDROID_KEYSTORE_PASSWORD` | Keystore password |
| `ANDROID_KEY_ALIAS` | Signing key alias |
| `ANDROID_KEY_PASSWORD` | Signing key password |

If no production key exists, create one locally with interactive password prompts:

```bash
keytool -genkeypair -v -keystore tixly-release.jks \
  -alias tixly -keyalg RSA -keysize 3072 -validity 10000
```

With an authenticated GitHub CLI, upload the keystore without printing it:

```bash
base64 -w 0 tixly-release.jks | gh secret set ANDROID_KEYSTORE_BASE64 --repo Antkom777/Tixly
gh secret set ANDROID_KEYSTORE_PASSWORD --repo Antkom777/Tixly
gh secret set ANDROID_KEY_ALIAS --repo Antkom777/Tixly
gh secret set ANDROID_KEY_PASSWORD --repo Antkom777/Tixly
```

Enter the alias used when creating the key (for the example above, `tixly`).
Do not commit the keystore, base64 data, or passwords. The workflow fails
before building if any signing secret is missing. Secrets are not required for debug builds.

## Publish a release

After merging and pushing the desired changes to `main`:

```bash
git switch main
git pull --ff-only origin main
git tag -a v1.0.1 -m "Release 1.0.1"
git push origin v1.0.1
```

Use a new version each time; do not move published release tags.
The existing `v1.0.0` tag predates this workflow update.
If a run fails before a release is created, fix its external cause (for example,
missing secrets) and rerun the failed jobs in GitHub Actions.

`versionName` is the tag without `v`.
`versionCode = MAJOR * 1,000,000 + MINOR * 1,000 + PATCH`.
Minor and patch must be 0–999; major is 0–2100, with the final code limited
to Android's range 1–2,100,000,000. Leading zeros and prerelease suffixes
are rejected. Choose increasing versions to allow Android updates.

Local builds can override the version with `-PreleaseVersionName=1.0.1`
and `-PreleaseVersionCode=1000001`. Local release builds are unsigned by
default. To sign locally, supply `RELEASE_STORE_FILE`,
`RELEASE_STORE_PASSWORD`, `RELEASE_KEY_ALIAS`, and `RELEASE_KEY_PASSWORD`
as environment variables and disable the Gradle configuration/build caches.
