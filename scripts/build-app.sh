#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
usage() {
  echo 'Usage: build-app.sh [--dev] [--install | output-directory]' >&2
  exit 2
}
# --dev builds "tncode Dev.app", which runs beside the release app: its own bundle ID, data folder
# (~/.tncode-dev) and link scheme. Each new Dev build starts from a copy of the release app's data.
# --install puts the app in ~/Applications instead of dist, so it outlives the checkout it was built in.
dev=false
install=false
output_dir=
for arg in "$@"; do
  case $arg in
    --dev) dev=true ;;
    --install) install=true ;;
    -*) usage ;;
    *) [[ -z $output_dir ]] || usage; output_dir=$arg ;;
  esac
done
if $install; then
  [[ -z $output_dir ]] || usage
  output_dir=$HOME/Applications
fi
output_dir=${output_dir:-dist}
if $dev; then
  app_name='tncode Dev'
  bundle_id=dev.tncode.app.dev
  link_name=dev.tncode.dev.thread-link
  link_scheme=tncode-dev
  edition_keys="  <key>TNCodeStage</key><string>Dev</string>
  <key>TNCodeDataFolder</key><string>.tncode-dev</string>
  <key>TNCodeSeed</key>
  <dict>
    <key>DataFolder</key><string>.tncode</string>
    <key>BundleIdentifier</key><string>dev.tncode.app</string>
    <key>BuildID</key><string>$(uuidgen)</string>
  </dict>
"
else
  app_name=tncode
  bundle_id=dev.tncode.app
  link_name=dev.tncode.thread-link
  link_scheme=tncode
  edition_keys=
fi

# The app names itself after its commit: the commit's day and short hash, such as 2026.12.07-7b22839. The release
# workflow tags each GitHub release the same way, so a release build can tell when a newer one is out.
if commit=$(git rev-parse --verify --quiet HEAD); then
  commit_time=$(git show -s --format=%ct HEAD)
  version="$(git show -s --format=%cd --date=format:%Y.%m.%d HEAD)-${commit:0:7}"
else
  commit= commit_time=0 version=1.0
fi

# A running app starts its thread workers from its own bundle, so replacing it under them would mix versions.
refuse_running() {
  if pgrep -f -- "^$1/Contents/MacOS/tncode( |\$)" >/dev/null; then
    echo "$1 is running. Quit it, then run this again." >&2
    exit 1
  fi
}
if $install; then
  refuse_running "$output_dir/$app_name.app"
fi

node_binary=$(command -v node)
node -e 'const [major, minor] = process.versions.node.split(".").map(Number);
if (major < 22 || (major === 22 && minor < 19)) {
  console.error("Pi requires Node.js 22.19 or newer.");
  process.exit(1);
}'

if [[ ! -f Sidecar/node_modules/@earendil-works/pi-coding-agent/package.json ]] ||
   [[ ! -f .build/sidecar-lock ]] ||
   ! cmp -s Sidecar/package-lock.json .build/sidecar-lock; then
  # Claude runs the user's own `claude`, so the Agent SDK's optional packages (its bundled Claude Code, about 320 MB)
  # stay out, as T3 Code leaves them out. So do its peers, which only its typings and in-process MCP helpers use.
  npm --prefix Sidecar ci --ignore-scripts --no-audit --no-fund --omit=optional --omit=peer
  mkdir -p .build
  cp Sidecar/package-lock.json .build/sidecar-lock
fi

if [[ ! -f Remote/node_modules/vite/package.json ]] ||
   [[ ! -f .build/remote-lock ]] ||
   ! cmp -s Remote/package-lock.json .build/remote-lock; then
  npm --prefix Remote ci --ignore-scripts --no-audit --no-fund
  mkdir -p .build
  cp Remote/package-lock.json .build/remote-lock
fi
# The page a paired device opens and the server behind it (Settings → Remote access): TypeScript, built here.
(cd Remote && node node_modules/vite/bin/vite.js build)

export SWIFTPM_MODULECACHE_OVERRIDE="$PWD/.build/module-cache"
swift build --disable-sandbox -c release
binary=$(swift build --disable-sandbox -c release --show-bin-path)/tncode
mkdir -p -- "$output_dir"
output_dir=$(cd -- "$output_dir" && pwd -P)
output_app="$output_dir/$app_name.app"
staging=$(mktemp -d "$output_dir/.package.XXXXXXXX")
trap 'rm -rf "$staging"' EXIT
app="$staging/$app_name.app"
mkdir -p "$app/Contents/"{MacOS,Helpers,Resources/Sidecar}
cp "$binary" "$app/Contents/MacOS/tncode"
cp "$node_binary" "$app/Contents/Helpers/node"
copied_sidecar=0
for module in Sidecar/*.mjs; do
  [[ "$module" == *.test.mjs ]] && continue
  cp "$module" "$app/Contents/Resources/Sidecar/"
  copied_sidecar=$((copied_sidecar + 1))
done
[[ $copied_sidecar -gt 0 && -f "$app/Contents/Resources/Sidecar/worker.mjs" ]] || {
  echo "Expected Sidecar runtime modules under Sidecar/*.mjs." >&2
  exit 1
}
# The remote access server and the page it serves. The build holds everything they need: no node_modules go along.
mkdir -p "$app/Contents/Resources/Remote"
ditto Remote/dist/server "$app/Contents/Resources/Remote/server"
ditto Remote/dist/client "$app/Contents/Resources/Remote/client"
[[ -f "$app/Contents/Resources/Remote/server/server.js" && -d "$app/Contents/Resources/Remote/client/assets" ]] || {
  echo "Expected the remote access build under Remote/dist." >&2
  exit 1
}
for localization in Localization/*.lproj; do
  [[ -d "$localization" ]] && ditto "$localization" "$app/Contents/Resources/$(basename "$localization")"
done
ditto Sidecar/node_modules "$app/Contents/Resources/Sidecar/node_modules"
# Also when Sidecar/node_modules came from a plain `npm ci`.
rm -rf "$app/Contents/Resources/Sidecar/node_modules/@anthropic-ai/claude-agent-sdk-"*
# OpenCode's client bundles everything its promise API needs. Effect (about 60 MB) and the schema packages
# only serve its Effect API and typings, so they stay out. Loading the agent from the bundle proves nothing needs them.
rm -rf "$app/Contents/Resources/Sidecar/node_modules/"{effect,@opencode/protocol,@opencode/schema,@standard-schema}
"$app/Contents/Helpers/node" --input-type=module \
  -e 'await import(process.argv[1])' "$app/Contents/Resources/Sidecar/opencode-agent.mjs"
# Loading the server from the bundle proves it needs nothing beside it. Loaded this way it does not listen.
"$app/Contents/Helpers/node" --input-type=module \
  -e 'await import(process.argv[1])' "$app/Contents/Resources/Remote/server/server.js"
"$app/Contents/Helpers/node" scripts/bundle-notices.mjs "$app/Contents/Resources" "$node_binary"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>$bundle_id</string>
  <key>CFBundleExecutable</key><string>tncode</string>
  <key>CFBundleName</key><string>$app_name</string>
  <key>CFBundleDisplayName</key><string>$app_name</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleLocalizations</key>
  <array>
    <string>en</string>
    <string>ja</string>
  </array>
  <key>CFBundleShortVersionString</key><string>$version</string>
  <key>CFBundleVersion</key><string>$commit_time</string>
  <key>TNCodeCommit</key><string>$commit</string>
  <key>TNCodeCommitTime</key><integer>$commit_time</integer>
  <key>CFBundleURLTypes</key>
  <array>
    <dict>
      <key>CFBundleURLName</key><string>$link_name</string>
      <key>CFBundleTypeRole</key><string>Viewer</string>
      <key>CFBundleURLSchemes</key><array><string>$link_scheme</string></array>
    </dict>
  </array>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
$edition_keys</dict>
</plist>
PLIST
codesign --force --sign - --identifier dev.tncode.node "$app/Contents/Helpers/node"
codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"
if $install; then
  refuse_running "$output_app"
fi
if [[ -d "$output_app" ]]; then
  mv "$output_app" "$staging/previous.app"
fi
if ! mv "$app" "$output_app"; then
  if [[ -d "$staging/previous.app" ]]; then
    mv "$staging/previous.app" "$output_app"
  fi
  exit 1
fi
printf '%s\n' "$output_app"
