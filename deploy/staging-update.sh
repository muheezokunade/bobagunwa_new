#!/usr/bin/env bash
# Pull the newest verified release from GitHub and deploy it to the PROTECTED
# STAGING site, so nobody uploads zips by hand. Run on the server as the cPanel
# user (cPanel Terminal, or `ssh -p 21098 <user>@<server> '~/staging-update.sh'`).
#
#   ~/staging-update.sh                   deploy the newest build (skips if already live)
#   ~/staging-update.sh --dry-run         download and run the deploy dry run only
#   ~/staging-update.sh --tag build-<rev> deploy a particular build (for example to go back)
#   ~/staging-update.sh --download-only   download and check, deploy nothing
#   ~/staging-update.sh --force           redeploy even if that build is already live
#
# Releases are built and verified by .github/workflows/release.yml (one per push
# to main, tag build-<revision>). This script then:
#   1. reads a READ-ONLY GitHub token from $BOBA_CONFIG_DIR/github-token (mode 600;
#      a fine-grained token with "Contents: read" on this repository only) and never prints it;
#   2. finds the release, downloads the zip and its .sha256 into ~/releases and checks the hash;
#   3. refreshes ~/staging-deploy.sh, ~/staging-rollback.sh and itself from that release;
#   4. runs ~/staging-deploy.sh, which keeps every existing safety check: preflight, migrations,
#      ledger verification, protection rules, web permissions, smoke check and automatic rollback.
#
# Configuration (all optional): BOBA_PHP (default /opt/alt/php83/usr/bin/php, Namecheap/CloudLinux),
# BOBA_CONFIG_DIR (~/bobagunwa-config), BOBA_STAGING_ROOT (~/bobagunwa-v2-webcheck),
# BOBA_GITHUB_REPO (muheezokunade/bobagunwa_new), BOBA_GITHUB_API (https://api.github.com).
set -euo pipefail
umask 077

PHP=${BOBA_PHP:-/opt/alt/php83/usr/bin/php}
CONFIG=${BOBA_CONFIG_DIR:-$HOME/bobagunwa-config}
ROOT=${BOBA_STAGING_ROOT:-$HOME/bobagunwa-v2-webcheck}
REPO=${BOBA_GITHUB_REPO:-muheezokunade/bobagunwa_new}
API=${BOBA_GITHUB_API:-https://api.github.com}
RELEASES="$HOME/releases"
TOKEN_FILE="$CONFIG/github-token"

TAG=""; DRY=0; DOWNLOAD_ONLY=0; FORCE=0
while [ $# -gt 0 ]; do
  case "$1" in
    --tag) TAG=${2:?--tag needs a value such as build-08d54e0caf8a}; shift 2;;
    --dry-run) DRY=1; shift;;
    --download-only) DOWNLOAD_ONLY=1; shift;;
    --force) FORCE=1; shift;;
    -h|--help) sed -n '2,12p' "$0"; exit 0;;
    *) echo "Unknown option: $1 (see --help)" >&2; exit 2;;
  esac
done

die() { echo "ABORT: $*" >&2; exit 1; }

# ---- 0. Guards -----------------------------------------------------------------
[ "$(id -u)" -ne 0 ] || die "do not run as root"
[[ "$TAG" == "" || "$TAG" =~ ^build-[0-9a-f]{7,40}$ ]] || die "--tag must look like build-<revision>"
"$PHP" -r 'exit(version_compare(PHP_VERSION, "8.3.0", ">=") ? 0 : 1);' 2>/dev/null || die "$PHP is not PHP 8.3+ (set BOBA_PHP)"
[ -f "$TOKEN_FILE" ] || die "missing $TOKEN_FILE — create a fine-grained GitHub token (Contents: read, this repository only) and save it there with mode 600"
[ "$(stat -c %a "$TOKEN_FILE")" = 600 ] || die "$TOKEN_FILE must be mode 600 (chmod 600 $TOKEN_FILE)"
[ -s "$TOKEN_FILE" ] || die "$TOKEN_FILE is empty"
mkdir -p "$RELEASES"

WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
# The token goes into a private header file (printf is a shell builtin, so it never
# appears in the process list); curl reads the header from that file.
printf 'Authorization: Bearer %s\n' "$(tr -d '[:space:]' < "$TOKEN_FILE")" > "$WORK/auth"
CURL=(curl -fsS --retry 2 --connect-timeout 20 -H @"$WORK/auth" -H 'X-GitHub-Api-Version: 2022-11-28')
[[ "$API" == https://* ]] && CURL+=(--proto '=https' --tlsv1.2)

api_json() { "${CURL[@]}" -H 'Accept: application/vnd.github+json' "$API/repos/$REPO/$1" -o "$2" || die "GitHub request failed ($1). Check the token (expired? Contents: read on $REPO?) and that the server can reach $API."; }

# ---- 1. Find the release -----------------------------------------------------------
if [ -n "$TAG" ]; then api_json "releases/tags/$TAG" "$WORK/release.json"; else api_json "releases?per_page=30" "$WORK/release.json"; fi
# Picks the newest build-* release (or the one requested) and its zip and .sha256 assets.
"$PHP" -r '
  $d = json_decode(file_get_contents($argv[1]), true);
  $list = isset($d["tag_name"]) ? [$d] : (is_array($d) ? $d : []);
  $list = array_values(array_filter($list, fn ($r) => str_starts_with($r["tag_name"] ?? "", "build-") && empty($r["draft"])));
  usort($list, fn ($a, $b) => strcmp($b["created_at"] ?? "", $a["created_at"] ?? ""));
  $r = $list[0] ?? null;
  if (! $r) { fwrite(STDERR, "no build-* release found\n"); exit(1); }
  $zip = $sha = null;
  foreach ($r["assets"] ?? [] as $a) {
      if (preg_match("/^bobagunwa-[0-9a-f]{12}\.zip$/", $a["name"])) { $zip = $a; }
      if (preg_match("/^bobagunwa-[0-9a-f]{12}\.zip\.sha256$/", $a["name"])) { $sha = $a; }
  }
  if (! $zip || ! $sha || $sha["name"] !== $zip["name"].".sha256") { fwrite(STDERR, "release ".$r["tag_name"]." lacks its zip or .sha256\n"); exit(1); }
  echo implode("\n", [$r["tag_name"], $r["target_commitish"] ?? "", $zip["id"], $zip["name"], $sha["id"]]), "\n";
' "$WORK/release.json" > "$WORK/pick" || die "could not find a usable release"
{ read -r REL_TAG; read -r REL_COMMIT; read -r ZIP_ID; read -r ZIP_NAME; read -r SHA_ID; } < "$WORK/pick"
echo "Release: $REL_TAG ($ZIP_NAME, commit ${REL_COMMIT:0:12})"

# ---- 2. Already live? ------------------------------------------------------------
LIVE=""
[ -f "$ROOT/RELEASE.json" ] && LIVE=$("$PHP" -r 'echo json_decode(file_get_contents($argv[1]), true)["commit"] ?? "";' "$ROOT/RELEASE.json" 2>/dev/null || true)
if [ -n "$LIVE" ] && [ "$LIVE" = "$REL_COMMIT" ] && [ $FORCE -eq 0 ] && [ $DRY -eq 0 ] && [ $DOWNLOAD_ONLY -eq 0 ]; then
  echo "Staging already runs $REL_TAG. Nothing to do (use --force to redeploy it)."; exit 0
fi

# ---- 3. Download and check ----------------------------------------------------------
download() { "${CURL[@]}" -L -H 'Accept: application/octet-stream' "$API/repos/$REPO/releases/assets/$1" -o "$2" || die "download of $3 failed"; }
download "$SHA_ID" "$WORK/$ZIP_NAME.sha256" "$ZIP_NAME.sha256"
grep -qE "^[0-9a-f]{64}  $ZIP_NAME\$" "$WORK/$ZIP_NAME.sha256" || die "$ZIP_NAME.sha256 is not in the expected format"
if [ -f "$RELEASES/$ZIP_NAME" ] && (cd "$RELEASES" && sha256sum -c --quiet "$WORK/$ZIP_NAME.sha256" >/dev/null 2>&1); then
  echo "Already downloaded: $RELEASES/$ZIP_NAME (checksum OK)"
else
  download "$ZIP_ID" "$WORK/$ZIP_NAME" "$ZIP_NAME"
  (cd "$WORK" && sha256sum -c --quiet "$ZIP_NAME.sha256") || die "checksum mismatch for $ZIP_NAME — nothing deployed"
  mv "$WORK/$ZIP_NAME" "$RELEASES/$ZIP_NAME"
  echo "Downloaded $RELEASES/$ZIP_NAME ($(du -h "$RELEASES/$ZIP_NAME" | cut -f1)); checksum OK"
fi
cp "$WORK/$ZIP_NAME.sha256" "$RELEASES/$ZIP_NAME.sha256"
(cd "$RELEASES" && sha256sum -c --quiet "$ZIP_NAME.sha256") || die "checksum mismatch in $RELEASES"

# ---- 4. Refresh the deploy scripts from this release ------------------------------
# Written beside the old copies and renamed into place, so the copy of this script
# that is running is never overwritten mid-run.
for s in staging-deploy.sh staging-rollback.sh staging-update.sh; do
  if unzip -p "$RELEASES/$ZIP_NAME" "deploy/$s" > "$HOME/.$s.new" 2>/dev/null && [ -s "$HOME/.$s.new" ]; then
    chmod 700 "$HOME/.$s.new" && mv "$HOME/.$s.new" "$HOME/$s"
  else
    rm -f "$HOME/.$s.new"; [ "$s" = staging-update.sh ] || die "deploy/$s missing from $ZIP_NAME"
  fi
done
echo "Deploy scripts refreshed from $REL_TAG"

# Keep the five newest downloaded packages; older bobagunwa-*.zip files are removed.
ls -1t "$RELEASES"/bobagunwa-*.zip 2>/dev/null | tail -n +6 | while read -r old; do rm -f -- "$old" "$old.sha256"; done

if [ $DOWNLOAD_ONLY -eq 1 ]; then echo "Download only: nothing deployed."; exit 0; fi

# ---- 5. Deploy (all existing safety checks apply) ----------------------------------
if [ $DRY -eq 1 ]; then
  BOBA_DRY_RUN=1 BOBA_PHP="$PHP" "$HOME/staging-deploy.sh" "$RELEASES/$ZIP_NAME"
else
  BOBA_PHP="$PHP" "$HOME/staging-deploy.sh" "$RELEASES/$ZIP_NAME"
fi
