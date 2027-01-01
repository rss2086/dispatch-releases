#!/usr/bin/env bash
# Thumbs one-line installer (dispatchd compatibility command).
#
#   curl -fsSL https://raw.githubusercontent.com/rss2086/dispatch-releases/main/install.sh | bash
#
# Installs the dispatchd single binary, starts it as a service, and prints the
# pairing card (server URL + token) to add this box in the Thumbs app.
# Idempotent: re-running upgrades the binary and leaves token/state alone.
# The binary itself extracts agent hooks and wires ~/.claude/settings.json on
# boot. On a Fly Sprite (or with DISPATCH_FULL=1) this script also provisions
# the box so the first session has what the operator's own box has: gh, the
# starter profile (CLAUDE.md, settings, skills), opencode, agent-browser.
# Extras are best-effort. Managed computers report required-agent readiness
# separately so the broker never hands out a half-prepared computer.
set -euo pipefail

REPO="${DISPATCH_RELEASES_REPO:-rss2086/dispatch-releases}"
PORT="${DISPATCH_PORT:-4000}"

say()  { printf '\033[1m[thumbs]\033[0m %s\n' "$*"; }
fail() { printf '\033[31m[thumbs]\033[0m %s\n' "$*" >&2; exit 1; }
# fetch <curl options, with -o>: a website away for a moment is asked again.
fetch() { local i; for i in 2 4 6; do curl "$@" && return; sleep "$i"; done; curl "$@"; }

# --- provisioning (sprite, or DISPATCH_FULL=1) ------------------------------
# Foreground: small and needed by the first session (gh, profile). Background:
# large downloads (opencode, Chrome) that must not hold up pairing. Each step
# logs to ~/.dispatch/provision.log and never fails the install.
PLOG="$HOME/.dispatch/provision.log"
plog() { mkdir -p "$HOME/.dispatch"; printf '%s %s\n' "$(date -u +%FT%TZ)" "$*" >> "$PLOG"; }

# GNU timeout is not part of macOS. The fallback gives the command its own
# process group so a timed-out npm download cannot leave children running.
run_bounded() {
  if command -v timeout >/dev/null; then timeout "$@"; return $?; fi
  (
    set +e
    set -m
    local seconds="$1"; shift
    "$@" & local child=$!
    ( sleep "$seconds"; kill -TERM -- "-$child" 2>/dev/null; sleep 1; kill -KILL -- "-$child" 2>/dev/null ) & local guard=$!
    wait "$child"; local result=$?
    kill -TERM -- "-$guard" 2>/dev/null
    wait "$guard" 2>/dev/null
    exit "$result"
  ) 2>/dev/null
}

provision_gh() {
  command -v gh >/dev/null && { plog "gh: present"; return 0; }
  local tag ver tmp arch
  arch="$([ "$ARCH" = x64 ] && echo amd64 || echo arm64)"
  tag="$(curl -fsSL -m 15 https://api.github.com/repos/cli/cli/releases/latest 2>/dev/null | sed -n 's/.*"tag_name": *"v\([^"]*\)".*/\1/p' | head -1 || true)"
  if [ -n "$tag" ]; then
    tmp="$(mktemp -d)"
    if curl -fsSL -m 120 "https://github.com/cli/cli/releases/download/v$tag/gh_${tag}_${OS}_${arch}.tar.gz" | tar -xz -C "$tmp" 2>/dev/null \
       && install -m 755 "$tmp"/gh_*/bin/gh "$BIN_DIR/gh"; then
      rm -rf "$tmp"; plog "gh: installed $tag"; return 0
    fi
    rm -rf "$tmp"
  fi
  if command -v apt-get >/dev/null && [ -n "${SUDO:-}$([ "$(id -u)" = 0 ] && echo root)" ]; then
    ${SUDO:-} apt-get install -y -qq gh >/dev/null 2>&1 && { plog "gh: installed via apt"; return 0; }
  fi
  plog "gh: FAILED (install it later: https://cli.github.com)"; return 0
}

# ~/.claude/{CLAUDE.md,settings.json,skills/*} (and the same skills in
# ~/.agents/skills, where Codex reads them) from the release's profile.tar.gz.
# The rules live in `dispatchd profile-sync` (server/src/profile-sync.ts), the
# same code a self-updated dispatchd runs at boot: missing → installed; a
# starter skill nobody edited → replaced by the new version; an edited one →
# kept and logged; CLAUDE.md/settings.json are never overwritten.
provision_profile() {
  local tmp url n=0 out="" sync="${DISPATCH_PROFILE_SYNC_BIN:-$BIN_DIR/dispatchd}"
  tmp="$(mktemp -d)"
  if [ -n "${DISPATCH_PROFILE_TAR:-}" ]; then
    tar -xzf "$DISPATCH_PROFILE_TAR" -C "$tmp" 2>/dev/null || { plog "profile: bad local tarball"; rm -rf "$tmp"; return 0; }
  else
    url="https://github.com/$REPO/releases/latest/download/profile.tar.gz"
    # 20 s cap: this runs before the service starts, inside the broker's budget.
    curl -fsSL -m 20 "$url" | tar -xz -C "$tmp" 2>/dev/null || { plog "profile: download failed ($url)"; rm -rf "$tmp"; return 0; }
  fi
  if [ -x "$sync" ] && out="$("$sync" profile-sync --dir "$tmp" 2>&1)"; then
    while IFS= read -r l; do [ -n "$l" ] && plog "profile: $l"; done <<<"$out"
    rm -rf "$tmp"; return 0
  fi
  # No runnable dispatchd (provisioning-only runs): copy what is missing.
  [ -n "$out" ] && plog "profile: profile-sync failed (${out##*$'\n'}) — copying missing items only"
  mkdir -p "$HOME/.claude/skills"
  for f in CLAUDE.md settings.json; do
    [ -f "$tmp/$f" ] || continue
    if [ -e "$HOME/.claude/$f" ]; then plog "profile: kept existing $f"; else cp "$tmp/$f" "$HOME/.claude/$f"; n=$((n+1)); fi
  done
  if [ -d "$tmp/skills" ]; then
    for d in "$tmp"/skills/*/; do
      [ -d "$d" ] || continue
      local name; name="$(basename "$d")"
      if [ -e "$HOME/.claude/skills/$name" ]; then plog "profile: kept existing skill $name"; else cp -R "$d" "$HOME/.claude/skills/$name"; n=$((n+1)); fi
    done
  fi
  rm -rf "$tmp"
  plog "profile: $n new item(s)"
}

# Everything with a download, detached: the pairing card must not wait on
# Chrome, and the broker's exec budget must not pay for GitHub being slow.
# setsid puts it in its own session so the end of the installer's shell (a
# sprite exec, an ssh) does not take it down.
provision_background() {
  local runner="$HOME/.dispatch/provision-bg.sh"
  mkdir -p "$HOME/.dispatch"
  cat > "$runner" <<BGEOF
#!/usr/bin/env bash
# Written by install.sh: the background half of provisioning. Safe to re-run.
set -u
set -o pipefail
BIN_DIR="$BIN_DIR"; PORT="$PORT"; OS="$OS"; ARCH="$ARCH"; REPO="$REPO"; SUDO="${SUDO:-}"
PLOG="$PLOG"
$(declare -f plog provision_gh run_bounded)
plog "background: start"
export PATH="\$BIN_DIR:\$HOME/.bun/bin:\$HOME/.npm-global/bin:\$HOME/.opencode/bin:\$PATH"
# dispatchd wires its hooks into ~/.claude/settings.json at boot; the plugin
# install below rewrites the same file. Wait for the boot to be over first.
for i in \$(seq 1 60); do curl -sf -m 2 "http://127.0.0.1:\$PORT/health" >/dev/null 2>&1 && break; sleep 2; done
sleep 3
BGEOF
  cat >> "$runner" <<'BGEOF'
# Required agents install concurrently into separate private prefixes. Never
# change global npm config or replace a working user-installed executable.
install_agent() {
  local tool="$1" package="$2" prefix="$HOME/.local/share/thumbs-tools/$1"
  if command -v "$tool" >/dev/null && run_bounded 5 "$tool" --version >/dev/null 2>&1; then plog "$tool: present"; return; fi
  if ! command -v npm >/dev/null; then plog "$tool: FAILED (npm unavailable)"; return; fi
  mkdir -p "$prefix" "$BIN_DIR"
  if run_bounded 75 npm install --prefix "$prefix" --no-audit --no-fund "$package" >/dev/null 2>&1 \
     && [ -x "$prefix/node_modules/.bin/$tool" ]; then
    # npm can leave OpenCode's launcher installed while lifecycle scripts are
    # disabled. Run only that package's required setup; keep global npm policy.
    # Verify the candidate before replacing an executable on the user's PATH.
    if [ "$tool" = opencode ] \
       && ! run_bounded 5 "$prefix/node_modules/.bin/$tool" --version >/dev/null 2>&1 \
       && [ -f "$prefix/node_modules/$package/postinstall.mjs" ]; then
      run_bounded 20 node "$prefix/node_modules/$package/postinstall.mjs" >/dev/null 2>&1 || true
    fi
    if run_bounded 5 "$prefix/node_modules/.bin/$tool" --version >/dev/null 2>&1; then
      ln -sf "$prefix/node_modules/.bin/$tool" "$BIN_DIR/$tool"
      plog "$tool: installed"
    else plog "$tool: FAILED (installed executable did not start)"; fi
  else plog "$tool: FAILED"; fi
}
install_agent claude @anthropic-ai/claude-code & claude_pid=$!
install_agent codex @openai/codex & codex_pid=$!
install_agent opencode @opencode/cli & opencode_pid=$!
wait "$claude_pid" "$codex_pid" "$opencode_pid" || true
missing=""
for tool in claude codex opencode; do
  if ! command -v "$tool" >/dev/null || ! run_bounded 5 "$tool" --version >/dev/null 2>&1; then
    missing="${missing}${missing:+,}\"$tool\""
  fi
done
# One working helper is enough to hand the computer over: the person signs in
# to the one they pay for, or uses the free one. All three used to be
# required, so one slow download (a helper they may never use) threw away the
# whole computer and they started again from nothing. What is missing gets
# one more try below, after the hand-over.
write_agent_status() {
  printf '{"state":"%s","missing":[%s]}\n' "$1" "$2" > "$HOME/.dispatch/provision-status.json.tmp"
  mv "$HOME/.dispatch/provision-status.json.tmp" "$HOME/.dispatch/provision-status.json"
}
state=ready; [ "$missing" != '"claude","codex","opencode"' ] || state=failed
write_agent_status "$state" "$missing"
plog "required agents: $state${missing:+ (missing: $missing)}"
if [ -n "$missing" ]; then
  still=""
  for tool in claude codex opencode; do
    case "$missing" in *"\"$tool\""*) ;; *) continue ;; esac
    case "$tool" in claude) pkg=@anthropic-ai/claude-code ;; codex) pkg=@openai/codex ;; *) pkg=@opencode/cli ;; esac
    install_agent "$tool" "$pkg"
    if ! command -v "$tool" >/dev/null || ! run_bounded 5 "$tool" --version >/dev/null 2>&1; then still="${still}${still:+,}\"$tool\""; fi
  done
  [ "$still" = '"claude","codex","opencode"' ] || state=ready
  write_agent_status "$state" "$still"
  plog "required agents after retry: $state${still:+ (missing: $still)}"
fi
# End required agents
# Antigravity (Google's agent; its own installer, not an npm package).
# Preloaded, never required: Google being slow or down must not fail a box
# that already has the three agents above. Signing in is done from the phone.
if command -v agy >/dev/null && run_bounded 5 agy --version >/dev/null 2>&1; then plog "antigravity: present"
elif command -v curl >/dev/null \
  && run_bounded 180 bash -c 'set -eu; t="$(mktemp)"; trap "rm -f \"$t\"" EXIT; curl -fsSL --connect-timeout 15 --max-time 120 -o "$t" https://antigravity.google/cli/install.sh; bash "$t" --dir "$1"' _ "$BIN_DIR" >/dev/null 2>&1 \
  && run_bounded 5 "$BIN_DIR/agy" --version >/dev/null 2>&1; then plog "antigravity: installed"
else plog "antigravity: FAILED (install it later from Agents & accounts)"; fi
provision_gh
install_agent agent-browser agent-browser
if command -v agent-browser >/dev/null && [ ! -d "$HOME/.agent-browser/browsers" ]; then
  if agent-browser install >/dev/null 2>&1; then plog "chrome: installed"; else plog "chrome: FAILED"; fi
fi
# Office work: decks, spreadsheets, documents and flyers are most of what
# people ask a computer for. poppler draws PDF pages and the Python libraries
# write real .pptx/.xlsx/.docx files. No LibreOffice (2026-11-08): its apt
# install timed out at 10 min on a fresh sprite; WordCraft and OfficeCLI
# below render Office files without it.
office_missing=""
for pkg in poppler-utils fonts-dejavu-core fonts-liberation2; do
  dpkg -s "$pkg" >/dev/null 2>&1 || office_missing="$office_missing $pkg"
done
if [ -z "$office_missing" ]; then plog "office: present"
elif command -v apt-get >/dev/null && [ -n "$SUDO$([ "$(id -u)" = 0 ] && echo root)" ]; then
  if run_bounded 600 $SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends $office_missing >/dev/null 2>&1; then plog "office: installed"
  else plog "office: FAILED ($office_missing)"; fi
else plog "office: skipped (no apt/sudo:$office_missing)"; fi
if command -v python3 >/dev/null && ! python3 -c 'import pptx, openpyxl, docx' >/dev/null 2>&1; then
  if run_bounded 180 python3 -m pip install --user -q --break-system-packages python-pptx openpyxl python-docx >/dev/null 2>&1 \
     || run_bounded 180 python3 -m pip install --user -q python-pptx openpyxl python-docx >/dev/null 2>&1; then plog "office python: installed"
  else plog "office python: FAILED"; fi
fi
# OfficeCLI (Apache-2.0, iOfficeAI/OfficeCLI): one static binary that edits
# .docx/.xlsx/.pptx and renders them to PNG with no LibreOffice and no root,
# so a sprite can check its own slides and the phone's Results show page one.
# Pinned; the checksum comes from the same release.
OFFICECLI_VERSION=v1.0.160
if command -v officecli >/dev/null; then plog "officecli: present"
else
  oc_os=linux; [ "$OS" = darwin ] && oc_os=mac
  oc_asset="officecli-$oc_os-$ARCH"; oc_tmp="$(mktemp -d)"
  oc_base="https://github.com/iOfficeAI/OfficeCLI/releases/download/$OFFICECLI_VERSION"
  if run_bounded 120 curl -fsSL -o "$oc_tmp/$oc_asset" "$oc_base/$oc_asset" \
     && run_bounded 30 curl -fsSL -o "$oc_tmp/SHA256SUMS" "$oc_base/SHA256SUMS" \
     && (cd "$oc_tmp" && grep " \*\?$oc_asset\$" SHA256SUMS | { command -v sha256sum >/dev/null && sha256sum -c - || shasum -a 256 -c -; } >/dev/null 2>&1); then
    mkdir -p "$BIN_DIR" && install -m 755 "$oc_tmp/$oc_asset" "$BIN_DIR/officecli" && plog "officecli: installed $OFFICECLI_VERSION"
  else plog "officecli: FAILED"; fi
  rm -rf "$oc_tmp"
fi
if command -v claude >/dev/null; then
  if run_bounded 120 claude plugin marketplace add obra/superpowers-marketplace </dev/null >/dev/null 2>&1      && run_bounded 120 claude plugin install superpowers@superpowers-marketplace --scope user </dev/null >/dev/null 2>&1; then plog "superpowers: installed"; else plog "superpowers: FAILED (install from the app later)"; fi
fi
# The storytold "Craft" apps (MIT/Apache): clean-room Word, Excel,
# PowerPoint, page layout and PDF in Rust, each with a headless CLI. Thumbs'
# in-app editor (server/src/craft/) drives them: inspect a file, apply the
# person's edits, render the page the phone taps on. WordCraft's MCP also
# gives agents 422 real word-processor commands. Only each CLI is kept.
# Pinned; every archive is checked against its release's SHA256SUMS.txt.
# Linux: <repo>-<ver>-linux-<x86_64|aarch64>.tar.gz, extract */bin/<repo>-cli.
# macOS: <repo>-cli-<ver>-macos-universal.zip (all five ship one).
install_craft() {
  local repo="$1" ver="$2" bin="$1-cli" tmp base asset arch
  if command -v "$bin" >/dev/null || [ -x "$BIN_DIR/$bin" ]; then plog "$repo: present"; return 0; fi
  tmp="$(mktemp -d)"; base="https://github.com/storytold/$repo/releases/download/v$ver"
  if [ "$OS" = darwin ]; then asset="$repo-cli-$ver-macos-universal.zip"
  else arch=x86_64; [ "$ARCH" = arm64 ] && arch=aarch64; asset="$repo-$ver-linux-$arch.tar.gz"; fi
  if run_bounded 300 curl -fsSL -o "$tmp/$asset" "$base/$asset" \
     && run_bounded 30 curl -fsSL -o "$tmp/SHA256SUMS.txt" "$base/SHA256SUMS.txt" \
     && (cd "$tmp" && grep " \*\?$asset\$" SHA256SUMS.txt | { command -v sha256sum >/dev/null && sha256sum -c - || shasum -a 256 -c -; } >/dev/null 2>&1); then
    case "$asset" in
      *.zip) (cd "$tmp" && unzip -q "$asset") ;;
      *) tar -xzf "$tmp/$asset" -C "$tmp" --wildcards "*/bin/$bin" ;;
    esac
    local found; found="$(find "$tmp" -type f -name "$bin" | head -1)"
    if [ -n "$found" ]; then mkdir -p "$BIN_DIR" && install -m 755 "$found" "$BIN_DIR/$bin" && plog "$repo: installed $ver"
    else plog "$repo: FAILED (no $bin in $asset)"; fi
  else plog "$repo: FAILED"; fi
  rm -rf "$tmp"
}
WORDCRAFT_VERSION=0.15.0
GRIDCRAFT_VERSION=0.16.0
DECKCRAFT_VERSION=0.15.0
DESIGNCRAFT_VERSION=0.17.0
PDFCRAFT_VERSION=0.18.0
install_craft wordcraft "$WORDCRAFT_VERSION"
install_craft gridcraft "$GRIDCRAFT_VERSION"
install_craft deckcraft "$DECKCRAFT_VERSION"
install_craft designcraft "$DESIGNCRAFT_VERSION"
install_craft pdfcraft "$PDFCRAFT_VERSION"
# Emoji in the editors' page pictures: DeckCraft and DesignCraft draw only
# outline fonts and fall back to "Noto Emoji" by name; a colour-bitmap emoji
# font (what most boxes have, if any) draws as empty boxes there. Google's
# monochrome Noto Emoji (OFL), pinned to a google/fonts commit and checked,
# into ~/.dispatch/fonts — server/src/craft/index.ts shows it to every CLI
# run through the run's private HOME. No sudo, no system font change.
NOTO_EMOJI_URL="https://raw.githubusercontent.com/google/fonts/b979dba422e445492b0eb9951ac52ee0b4d648c3/ofl/notoemoji/NotoEmoji%5Bwght%5D.ttf"
NOTO_EMOJI_SHA=de6c18832938afc99caf132b39d6a30a19bac7f2e812e28db2535b4608d27551
FONT_DIR="$HOME/.dispatch/fonts"
if [ -f "$FONT_DIR/NotoEmoji.ttf" ]; then plog "noto emoji: present"
else
  font_tmp="$(mktemp)"
  if run_bounded 120 curl -fsSL -o "$font_tmp" "$NOTO_EMOJI_URL" \
     && [ "$( { command -v sha256sum >/dev/null && sha256sum "$font_tmp" || shasum -a 256 "$font_tmp"; } | awk '{print $1}')" = "$NOTO_EMOJI_SHA" ]; then
    mkdir -p "$FONT_DIR" && install -m 644 "$font_tmp" "$FONT_DIR/NotoEmoji.ttf" && plog "noto emoji: installed"
  else plog "noto emoji: FAILED (emoji draw as boxes in deck and flyer pictures)"; fi
  rm -f "$font_tmp"
fi
# Also where a helper's own drawing tools look: the editors borrow the font
# from ~/.dispatch/fonts, but a flyer the helper renders itself found no emoji
# font and drew empty boxes.
if [ -f "$FONT_DIR/NotoEmoji.ttf" ]; then mkdir -p "$HOME/.local/share/fonts" && ln -sf "$FONT_DIR/NotoEmoji.ttf" "$HOME/.local/share/fonts/NotoEmoji.ttf"; fi
# Georgia in deck pictures and PDFs: the editorial deck theme uses Georgia, which
# PowerPoint and iPhones have and a Linux box does not. Gelasio (OFL) has Georgia's
# widths. Static faces, because DeckCraft draws a variable font at its default
# weight only. Pinned to a commit and checked, into ~/.dispatch/fonts for the
# editors, linked into ~/.local/share/fonts for agents and LibreOffice (fontconfig
# maps Georgia to it). DeckCraft does not substitute by itself: a render swaps the
# name first (office-work skill, server/src/craft/deck.ts).
GELASIO_BASE="https://raw.githubusercontent.com/SorkinType/Gelasio/7ab20e7e5c42791e603b9ee3201a0b49849cfdb2/fonts/ttf"
gelasio_ok=1
for g in Regular:48c797fbe0e07c48a18cb962e7bdfa23f19618327dddf54093265328dc9eb39d Bold:e0ef3addf1acf35f5c6aef2be00d0a2c01363bf70a5950e16650976051a0c462 Italic:1d8bda4ff258bb8251eae4f7d7500c8d97d084136192bb264bc2305168765d1b BoldItalic:aa87e21b46aef3dcb50a68dc6e1946f0c0a9819d067e4be6a98a6daa8f5b3c16; do
  g_name="Gelasio-${g%%:*}.ttf"
  if [ ! -f "$FONT_DIR/$g_name" ]; then
    font_tmp="$(mktemp)"
    if run_bounded 60 curl -fsSL -o "$font_tmp" "$GELASIO_BASE/$g_name" \
       && [ "$( { command -v sha256sum >/dev/null && sha256sum "$font_tmp" || shasum -a 256 "$font_tmp"; } | awk '{print $1}')" = "${g##*:}" ]; then
      mkdir -p "$FONT_DIR" && install -m 644 "$font_tmp" "$FONT_DIR/$g_name"
    else gelasio_ok=0; fi
    rm -f "$font_tmp"
  fi
  if [ -f "$FONT_DIR/$g_name" ]; then mkdir -p "$HOME/.local/share/fonts" && ln -sf "$FONT_DIR/$g_name" "$HOME/.local/share/fonts/$g_name"; fi
done
if [ "$gelasio_ok" = 1 ]; then plog "gelasio: ready"; else plog "gelasio: FAILED (Georgia draws as a sans in deck pictures)"; fi
command -v fc-cache >/dev/null && fc-cache -f "$HOME/.local/share/fonts" >/dev/null 2>&1 || true
if command -v claude >/dev/null && command -v wordcraft-cli >/dev/null && ! claude mcp get wordcraft </dev/null >/dev/null 2>&1; then
  if run_bounded 30 claude mcp add --scope user wordcraft -- "$(command -v wordcraft-cli)" mcp </dev/null >/dev/null 2>&1; then plog "wordcraft mcp: added"
  else plog "wordcraft mcp: FAILED"; fi
fi
# Anthropic's own skills, fetched from their marketplace on this box (never
# redistributed in profile/: the document skills are not open source).
# document-skills = pptx, xlsx, docx, pdf; example-skills carries
# canvas-design (posters, flyers, art) and theme-factory (consistent looks).
if command -v claude >/dev/null; then
  if run_bounded 120 claude plugin marketplace add anthropics/skills </dev/null >/dev/null 2>&1 \
     && run_bounded 120 claude plugin install document-skills@anthropic-agent-skills --scope user </dev/null >/dev/null 2>&1 \
     && run_bounded 120 claude plugin install example-skills@anthropic-agent-skills --scope user </dev/null >/dev/null 2>&1; then plog "anthropic skills: installed"
  else plog "anthropic skills: FAILED (claude plugin install document-skills@anthropic-agent-skills)"; fi
fi
plog "background: done"
date -u +%FT%TZ > "$HOME/.dispatch/provisioned"
BGEOF
  chmod 700 "$runner"
  if command -v setsid >/dev/null; then setsid bash "$runner" </dev/null >/dev/null 2>&1 &
  else nohup bash "$runner" </dev/null >/dev/null 2>&1 & fi
  disown 2>/dev/null || true
}

# Only the profile runs before the service: small, and the first session
# should read the box's CLAUDE.md. Tools come in the background.
provision_foreground() {
  mkdir -p "$BIN_DIR"
  export PATH="$BIN_DIR:$PATH"
  plog "foreground: start"
  # Atomic marker exists before /health can answer: no legacy-ready window.
  printf '%s\n' '{"state":"preparing","missing":["claude","codex","opencode"]}' > "$HOME/.dispatch/provision-status.json.tmp"
  mv "$HOME/.dispatch/provision-status.json.tmp" "$HOME/.dispatch/provision-status.json"
  provision_profile || true
  plog "foreground: done"
}

OS="$(uname -s | tr '[:upper:]' '[:lower:]')"
case "$OS" in linux|darwin) ;; *) fail "dispatchd runs on Linux boxes and macOS laptops (this is $(uname -s))" ;; esac
case "$(uname -m)" in
  x86_64|amd64)  ARCH=x64 ;;
  aarch64|arm64) ARCH=arm64 ;;
  *) fail "unsupported arch: $(uname -m)" ;;
esac

# A Fly Sprite has no systemd; the runtime supervises services itself and
# routes the sprite's public HTTPS URL to one service's port.
ON_SPRITE=""
if [ -S /.sprite/api.sock ] && command -v sprite-env >/dev/null; then ON_SPRITE=1; fi

# Provision fully on a sprite, or anywhere that asks for it.
FULL="${DISPATCH_FULL:-$ON_SPRITE}"
# Test hook: run only the provisioning stage against this HOME, then exit.
if [ -n "${DISPATCH_PROVISION_ONLY:-}" ]; then
  BIN_DIR="$HOME/.local/bin"; SUDO=""
  provision_foreground || true
  [ -n "${DISPATCH_PROVISION_SKIP_BACKGROUND:-}" ] || provision_background || true
  exit 0
fi

SUDO=""
if [ "$(id -u)" -ne 0 ]; then
  if sudo -n true 2>/dev/null; then SUDO="sudo"; fi
fi

# --- dependencies the agents need at runtime (the server itself needs none) ---
# A Mac gets ready-made programs in Thumbs' own folder: no Homebrew, no password,
# and no "install developer tools" window, which the stand-in /usr/bin/git opens.
mac_tools() {
  local bin="$HOME/.local/bin" tools="$HOME/.local/share/thumbs-tools" tmp a sum
  mkdir -p "$bin" "$tools"; export PATH="$bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
  tmp="$(mktemp -d)"
  get() {
    fetch -fsSL -m 600 -o "$tmp/$1" "$3" || fail "could not download $1. Check your internet and try again"
    [ "$(shasum -a 256 "$tmp/$1" | awk '{print $1}')" = "$2" ] || fail "the $1 download was damaged. Try again"
  }
  if ! command -v tmux >/dev/null; then
    a=arm64; sum=548ea629c0439c44d8fdae413af509aa26e1ede9fc579fd9bdd731ef7d918aa9
    [ "$ARCH" = arm64 ] || { a=x86_64; sum=d672f75b75151c27554ba0bd2ed18077db3d4117546381ec38ae5e669b2a2aba; }
    get tmux.tgz "$sum" "https://github.com/tmux/tmux-builds/releases/download/v3.8a/tmux-3.8a-macos-$a.tar.gz"
    tar -xzf "$tmp/tmux.tgz" -C "$tmp" && mkdir -p "$tools/tmux" && install -m 755 "$tmp/tmux" "$tools/tmux/tmux" && ln -sf "$tools/tmux/tmux" "$bin/tmux"
  fi
  if ! command -v jq >/dev/null; then
    a=arm64; sum=2d75340ba57a4b4b4c8708a21c2dc8e958a48aaa8bba13b27f77f6e4c0eca07e
    [ "$ARCH" = arm64 ] || { a=amd64; sum=e94b266e3c26690550006abe63152b782280f4e14374accdf04cbde844f00bc0; }
    get jq "$sum" "https://github.com/jqlang/jq/releases/download/jq-1.8.2/jq-macos-$a"
    mkdir -p "$tools/jq" && install -m 755 "$tmp/jq" "$tools/jq/jq" && ln -sf "$tools/jq/jq" "$bin/jq"
  fi
  if [ "$(command -v git)" = /usr/bin/git ] && ! xcode-select -p >/dev/null 2>&1; then
    a=arm64; sum=50d3cc0c2370304a137f52083912607b458fd05b2e1fed323379a8d264b5582a
    [ "$ARCH" = arm64 ] || { a=x64; sum=4522e2bdcc52c8f205f5fe561d337a24fa0a16d190ac47eb85fcc09a5fdb9da4; }
    get git.tgz "$sum" "https://github.com/desktop/dugite-native/releases/download/v2.56.1-1/dugite-native-v2.56.1-43cd244-macOS-$a.tar.gz"
    rm -rf "$tools/git"; mkdir -p "$tools/git"; tar -xzf "$tmp/git.tgz" -C "$tools/git"
    cat > "$tools/git/thumbs-git" <<'GIT'
#!/bin/sh
# Written by Thumbs: Git from its own folder.
d="$HOME/.local/share/thumbs-tools/git"
export GIT_EXEC_PATH="$d/libexec/git-core" GIT_TEMPLATE_DIR="$d/share/git-core/templates" GIT_CONFIG_SYSTEM="$d/etc/gitconfig"
exec "$d/bin/git" "$@"
GIT
    chmod 755 "$tools/git/thumbs-git" && ln -sf "$tools/git/thumbs-git" "$bin/git"
  fi
  rm -rf "$tmp"
}
if [ "$OS" = darwin ]; then mac_tools; fi
missing=""
for dep in curl tmux git jq; do command -v "$dep" >/dev/null || missing="$missing $dep"; done
if [ -n "$missing" ]; then
  say "installing dependencies:$missing"
  if [ "$OS" = darwin ]; then fail "could not add$missing"
  elif command -v apt-get >/dev/null && [ -n "$SUDO$([ "$(id -u)" = 0 ] && echo root)" ]; then
    $SUDO apt-get update -qq && $SUDO apt-get install -y -qq $missing
  elif command -v dnf >/dev/null; then $SUDO dnf install -y -q $missing
  elif command -v apk >/dev/null; then $SUDO apk add -q $missing
  else fail "please install$missing and re-run"
  fi
fi

# bubblewrap is best-effort too: emailed work only ever runs inside it, so a box
# without it refuses email and says why in Settings. Never a reason to fail here.
if [ "$OS" != darwin ] && ! command -v bwrap >/dev/null; then
  if command -v apt-get >/dev/null; then $SUDO apt-get install -y -qq bubblewrap >/dev/null 2>&1 || true
  elif command -v dnf >/dev/null; then $SUDO dnf install -y -q bubblewrap >/dev/null 2>&1 || true
  elif command -v apk >/dev/null; then $SUDO apk add -q bubblewrap >/dev/null 2>&1 || true
  fi
fi

# qrencode is best-effort: it draws the pairing QR at the end. Never a reason
# to fail the install — without it the card degrades to URL + token as text.
if ! command -v qrencode >/dev/null; then
  if command -v apt-get >/dev/null; then $SUDO apt-get install -y -qq qrencode >/dev/null 2>&1 || true
  elif command -v dnf >/dev/null; then $SUDO dnf install -y -q qrencode >/dev/null 2>&1 || true
  elif command -v apk >/dev/null; then $SUDO apk add -q libqrencode-tools >/dev/null 2>&1 || $SUDO apk add -q libqrencode >/dev/null 2>&1 || true
  fi
fi

# --- binary ---
# Self-update atomically renames a sibling file over the executable. The
# directory must therefore belong to the service user, even when that user
# has sudo for installing the systemd unit. /usr/local/bin broke updates on
# existing non-root services with EACCES creating dispatchd.next.
BIN_DIR="$HOME/.local/bin"
mkdir -p "$BIN_DIR"
BIN="$BIN_DIR/dispatchd"
# macOS names a program by its file when it asks for a folder, so on a Mac the
# file is called Thumbs. `dispatchd` stays as a link for the command line.
if [ "$OS" = darwin ]; then BIN="$HOME/.local/share/thumbs/Thumbs"; mkdir -p "${BIN%/*}"; fi
if [ -n "${DISPATCH_BINARY:-}" ]; then
  # Dev path: install a binary built on this machine (scripts/build-dispatchd.sh)
  # instead of the latest release. Everything after this line is identical.
  [ -f "$DISPATCH_BINARY" ] || fail "DISPATCH_BINARY=$DISPATCH_BINARY does not exist"
  say "installing local binary $DISPATCH_BINARY"
  TMP="$(mktemp)"; cp "$DISPATCH_BINARY" "$TMP"
else
  ASSET="dispatchd-$OS-$ARCH"
  URL="https://github.com/$REPO/releases/latest/download/$ASSET"
  say "downloading $ASSET from $REPO"
  TMP="$(mktemp)"
  fetch -fSL --progress-bar "$URL" -o "$TMP"
  fetch -fsSL "https://github.com/$REPO/releases/latest/download/checksums.txt" -o "$TMP.sums"
  WANT="$(grep "$ASSET\$" "$TMP.sums" | awk '{print $1}')"
  if command -v sha256sum >/dev/null; then GOT="$(sha256sum "$TMP" | awk '{print $1}')"; else GOT="$(shasum -a 256 "$TMP" | awk '{print $1}')"; fi
  [ -n "$WANT" ] && [ "$WANT" = "$GOT" ] || fail "checksum mismatch — refusing to install"
  rm -f "$TMP.sums"
fi
chmod 755 "$TMP"
# The Mac app adding a helper for someone who doesn't want the background part.
if [ -n "${DISPATCH_HELPER_ONLY:-}" ]; then
  "$TMP" helper install "$DISPATCH_HELPER_ONLY" || { rm -f "$TMP"; exit 1; }
  rm -f "$TMP"; exit 0
fi
mv "$TMP" "$BIN"
[ "$BIN" = "$BIN_DIR/dispatchd" ] || ln -sf "$BIN" "$BIN_DIR/dispatchd"
say "installed $BIN ($("$BIN" --version 2>/dev/null || echo binary))"

# --- provisioning, foreground part: what the first session needs ---
if [ -n "$FULL" ]; then
  say "provisioning the box (starter profile)"
  provision_foreground || true
fi

# --- workspace root: where projects live and sessions start ---
if [ -z "${DISPATCH_WORKSPACE:-}" ]; then
  # A new Mac keeps its projects in ~/Thumbs; one that has ~/workspace stays there.
  if [ "$OS" = darwin ] && [ ! -d "$HOME/workspace" ]; then DISPATCH_WORKSPACE="$HOME/Thumbs"; mkdir -p "$DISPATCH_WORKSPACE"
  # A /workspace holding only hidden folders (.trees, .tmp) is Dispatch's own
  # leftovers, not projects: a re-run must not move a box off ~/workspace.
  elif [ -d /workspace ] && { [ ! -d "$HOME/workspace" ] || [ -n "$(ls /workspace 2>/dev/null)" ]; }; then DISPATCH_WORKSPACE=/workspace; else DISPATCH_WORKSPACE="$HOME/workspace"; mkdir -p "$DISPATCH_WORKSPACE"; fi
fi

# --- take over from a legacy source-run server holding the port ---
if curl -sf -m 3 "http://127.0.0.1:$PORT/health" | grep -q '"ok":true'; then
  say "a dispatch server already holds :$PORT — taking over"
  tmux kill-session -t dispatch-server 2>/dev/null || true
  ${SUDO:+$SUDO }systemctl stop dispatchd 2>/dev/null || true
  if [ -n "$ON_SPRITE" ]; then sprite-env services stop dispatchd >/dev/null 2>&1 || true; fi
  if [ "$OS" = darwin ]; then launchctl unload "$HOME/Library/LaunchAgents/com.dispatch.dispatchd.plist" 2>/dev/null || true; fi
  sleep 1
fi

# --- supervision: systemd unit when we can, tmux loop when we cannot ---
RUN_USER="$(id -un)"
if [ "$OS" = darwin ]; then
  # A laptop is a box too: a LaunchAgent keeps dispatchd up while you are
  # logged in (reachable through the pairing relay, no Tailscale needed).
  say "macOS — installing a LaunchAgent (runs at login)"
  PLIST="$HOME/Library/LaunchAgents/com.dispatch.dispatchd.plist"
  mkdir -p "$HOME/Library/LaunchAgents" "$HOME/.dispatch"
  cat > "$PLIST" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>com.dispatch.dispatchd</string>
  <key>AssociatedBundleIdentifiers</key><string>com.thumbs.terminal</string>
  <key>ProgramArguments</key><array><string>$BIN</string></array>
  <key>EnvironmentVariables</key><dict>
    <key>HOME</key><string>$HOME</string>
    <key>DISPATCH_PORT</key><string>$PORT</string>
    <key>DISPATCH_WORKSPACE</key><string>$DISPATCH_WORKSPACE</string>
    <key>PATH</key><string>$HOME/.local/bin:$HOME/.bun/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin</string>
    <key>LANG</key><string>en_US.UTF-8</string>
  </dict>
  <key>RunAtLoad</key><true/><key>KeepAlive</key><true/>
  <key>StandardOutPath</key><string>$HOME/.dispatch/dispatchd.log</string>
  <key>StandardErrorPath</key><string>$HOME/.dispatch/dispatchd.log</string>
</dict></plist>
PL
  launchctl unload "$PLIST" 2>/dev/null || true
  launchctl load "$PLIST"
elif [ -n "$ON_SPRITE" ]; then
  say "sprite runtime detected — registering dispatchd as a sprite-env service"
  sprite-env services delete dispatchd >/dev/null 2>&1 || true
  # The runtime restarts a service that CRASHES but not one that exits
  # cleanly — and self-update exits cleanly after swapping the binary
  # (observed 2026-10-04: service "running" with a dead pid, :4000 closed).
  # So the service is a loop around the binary, like the tmux fallback.
  LOOP="$BIN_DIR/dispatchd-loop.sh"
  cat > "$LOOP" <<LOOPEOF
#!/usr/bin/env bash
# Written by install.sh: keeps dispatchd up across clean exits (self-update).
while true; do "$BIN"; sleep 2; done
LOOPEOF
  chmod 755 "$LOOP"
  # Emailed work runs only inside bubblewrap (server/src/mail-sandbox.ts), and
  # stock bwrap refuses to start on a sprite twice over: every process has
  # ambient capabilities ("Unexpected capabilities but not setuid"), and the
  # runtime's read-only masks over /proc/kcore, keys, timer_list and scsi make
  # the kernel refuse a fresh /proc in a new user namespace. This wrapper, root
  # owned, removes the masks in a PRIVATE mount namespace only (the box's own
  # /proc keeps them), clears ambient and inheritable capabilities, drops back
  # to the box user and runs the real bwrap with the server's flags unchanged.
  # It also sets kernel.dmesg_restrict, because the kernel log was readable
  # from inside the sandbox through syslog(2) (bwrap's /dev has no kmsg).
  # The server's probe still really starts a sandbox through it before every
  # job, so a wrapper that stops working refuses email, never runs it outside.
  # Measured 2026-11-07: 65 escape attempts blocked, 0 leaked.
  # No sudo, or no setpriv/unshare: nothing is written, and email stays off
  # with the reason in Settings, exactly as on any box that can't sandbox.
  SPRITE_BWRAP=/usr/local/libexec/thumbs/bwrap-sprite
  SPRITE_BWRAP_ENV=""
  if [ -n "$SUDO" ] && [ -x /usr/bin/bwrap ] && [ -x /usr/bin/setpriv ] && [ -x /usr/bin/unshare ]; then
    $SUDO mkdir -p "$(dirname "$SPRITE_BWRAP")"
    $SUDO tee "$SPRITE_BWRAP" >/dev/null <<'BWRAPEOF'
#!/bin/bash
# Written by install.sh on a Fly Sprite (see the comment there). Arguments go to
# /usr/bin/bwrap unchanged; the caller's uid and gid come back before it runs,
# and env -i again, because sudo's own environment (SUDO_COMMAND names every
# host path in the command) would otherwise be readable at /proc/1/environ inside.
uid="$(id -u)"; gid="$(id -g)"
exec /usr/bin/sudo -n /usr/bin/unshare -m /bin/bash -c '
  for m in /proc/kcore /proc/keys /proc/timer_list /proc/scsi; do /usr/bin/umount -l "$m" 2>/dev/null || /bin/umount -l "$m" 2>/dev/null || true; done
  { printf 1 > /proc/sys/kernel/dmesg_restrict; } 2>/dev/null || true
  u="$0"; g="$1"; shift
  exec /usr/bin/env -i /usr/bin/setpriv --reuid="$u" --regid="$g" --clear-groups --ambient-caps=-all --inh-caps=-all /usr/bin/bwrap "$@"' "$uid" "$gid" "$@"
BWRAPEOF
    $SUDO chown root:root "$SPRITE_BWRAP"
    $SUDO chmod 755 "$SPRITE_BWRAP"
    SPRITE_BWRAP_ENV=",DISPATCH_BWRAP=$SPRITE_BWRAP"
  else
    say "no sudo/setpriv here: emailed work stays off on this sprite (it only runs sandboxed)"
  fi
  # --env is comma-separated: PATH may hold colons but never commas.
  sprite-env services create dispatchd \
    --cmd /usr/bin/env --args "bash,$LOOP" --dir "$HOME" \
    --env "HOME=$HOME,DISPATCH_PORT=$PORT,DISPATCH_WORKSPACE=$DISPATCH_WORKSPACE,PATH=$HOME/.local/bin:$HOME/.bun/bin:$HOME/.npm-global/bin:/.sprite/bin:/usr/local/bin:/usr/bin:/bin$SPRITE_BWRAP_ENV" \
    --http-port "$PORT" --no-stream >/dev/null
elif command -v systemctl >/dev/null && { [ "$(id -u)" = 0 ] || [ -n "$SUDO" ]; }; then
  say "installing systemd service (runs as $RUN_USER)"
  $SUDO tee /etc/systemd/system/dispatchd.service >/dev/null <<UNIT
[Unit]
Description=Thumbs agent control plane
After=network-online.target

[Service]
User=$RUN_USER
Environment=HOME=$HOME
Environment=DISPATCH_PORT=$PORT
Environment=DISPATCH_WORKSPACE=$DISPATCH_WORKSPACE
Environment=PATH=/usr/local/bin:/usr/bin:/bin:$HOME/.local/bin:$HOME/.bun/bin:$HOME/.npm-global/bin
ExecStart=$BIN
Restart=always
RestartSec=2
# Agent sessions run in tmux under this service's cgroup. The default
# control-group kill on stop/restart took every running agent down with the
# daemon — a self-update at 20:00 killed a Codex implementer mid-turn. Kill
# only the daemon; the tmux server and its sessions survive, and the next
# dispatchd re-reads them from the same tmux socket.
KillMode=process

[Install]
WantedBy=multi-user.target
UNIT
  $SUDO systemctl daemon-reload
  $SUDO systemctl enable --now dispatchd
elif command -v tmux >/dev/null; then
  say "no systemd access — supervising with a tmux loop"
  tmux kill-session -t dispatchd 2>/dev/null || true
  # HOME and PATH explicitly: a tmux session inherits the tmux SERVER's
  # environment (whatever shell started it, whenever), not this installer's.
  tmux new-session -d -s dispatchd \
    "while true; do HOME='$HOME' PATH='$PATH' DISPATCH_PORT=$PORT DISPATCH_WORKSPACE='$DISPATCH_WORKSPACE' '$BIN' >> /tmp/dispatchd.log 2>&1; sleep 2; done"
else
  fail "no systemd and no tmux — install tmux and re-run"
fi

# --- wait for boot, then print the pairing card ---
for _ in $(seq 1 20); do
  sleep 0.5
  HEALTH="$(curl -sf -m 2 "http://127.0.0.1:$PORT/health" || true)"
  [ -n "$HEALTH" ] && break
done
[ -n "${HEALTH:-}" ] || fail "server did not come up — check: journalctl -u dispatchd -n 50, /tmp/dispatchd.log, or ~/.dispatch/dispatchd.log on macOS"

TOKEN="$(cat "$HOME/.dispatch/token")"
VERSION="$(printf '%s' "$HEALTH" | sed -n 's/.*"version":"\([^"]*\)".*/\1/p')"
IPS="$( (hostname -I 2>/dev/null || ipconfig getifaddr en0 2>/dev/null) | tr ' ' '\n' | grep -Ev '^(127\.|::|$)' | head -3 | tr '\n' ' ')"
PUB="$(curl -fsS -m 4 https://api.ipify.org 2>/dev/null || true)"
TSHOST="$(command -v tailscale >/dev/null && tailscale status --json 2>/dev/null | jq -r '.Self.DNSName // empty' | sed 's/\.$//' || true)"
SPRITE_URL=""
[ -n "$ON_SPRITE" ] && SPRITE_URL="$(sprite-env info 2>/dev/null | jq -r '.sprite_url // empty')"
# Pairing relay: the box dialled out at boot; when it is connected, this URL
# works from any network — no Tailscale, no open port.
RELAY_URL="$(printf '%s' "$HEALTH" | jq -r '.relay.publicUrl // empty' 2>/dev/null || true)"
RELAY_UP="$(printf '%s' "$HEALTH" | jq -r '.relay.connected // false' 2>/dev/null || echo false)"
[ "$RELAY_UP" = "true" ] || RELAY_URL=""

printf '\n'
say "dispatchd $VERSION is running ✓"
printf '\n  \033[1mPair this box in the Thumbs app\033[0m  (Settings → Boxes → Add box)\n\n'
[ -n "$SPRITE_URL" ] && printf '    Server:  %s   (sprite — public HTTPS, preferred)\n' "$SPRITE_URL"
[ -n "$RELAY_URL" ]  && printf '    Server:  %s   (relay — works from anywhere)\n' "$RELAY_URL"
[ -n "$TSHOST" ] && printf '    Server:  http://%s:%s   (tailnet — preferred)\n' "$TSHOST" "$PORT"
# On a sprite only the HTTPS proxy is reachable: the public and LAN lines would
# be wrong advice ("open port 4000") for an address nothing can route to.
if [ -z "$ON_SPRITE" ]; then
  [ -n "$PUB" ]    && printf '    Server:  http://%s:%s   (public — open port %s in the firewall)\n' "$PUB" "$PORT" "$PORT"
  [ -n "$IPS" ]    && printf '    Server:  http://%s:%s   (LAN)\n' "$(echo "$IPS" | awk '{print $1}')" "$PORT"
fi
printf '    Token:   %s\n\n' "$TOKEN"

# --- QR pairing: the app already handles dispatch://pair?server=…&token=… ---
# Prefer the sprite's HTTPS URL, then the tailnet hostname, then LAN. Never the
# public IP: scanning must not be the thing that nudges someone into exposing
# plain :4000 to the internet.
if [ -n "$SPRITE_URL" ]; then PAIR_SERVER="$SPRITE_URL"
elif [ -n "$RELAY_URL" ]; then PAIR_SERVER="$RELAY_URL"
elif [ -n "$TSHOST" ]; then PAIR_SERVER="http://$TSHOST:$PORT"
elif [ -n "${IPS:-}" ]; then PAIR_SERVER="http://$(echo "$IPS" | awk '{print $1}'):$PORT"
else PAIR_SERVER=""; fi
if command -v qrencode >/dev/null && [ -n "$PAIR_SERVER" ]; then
  # Percent-encode the server URL: it rides inside a query param, and the
  # app's Linking.parse decodes params — ':' and '/' must not read as URL
  # structure. The token is hex, safe as-is.
  ENC_SERVER="$(printf '%s' "$PAIR_SERVER" | sed -e 's,%,%25,g' -e 's,:,%3A,g' -e 's,/,%2F,g')"
  printf '  \033[1mOr scan with the phone camera\033[0m — opens the Thumbs app and pairs in one tap:\n\n'
  qrencode -t ANSIUTF8 -m 2 "dispatch://pair?server=$ENC_SERVER&token=$TOKEN" | sed 's/^/    /'
  printf '\n'
fi
# A short code to type instead of scanning (`dispatchd pair`, through the
# pairing relay). Best effort and silent: no relay, an older binary or any
# failure prints nothing and the card above stands.
PAIR_CODE=""
if command -v timeout >/dev/null; then
  PAIR_CODE="$(DISPATCH_PORT="$PORT" timeout 20 "$BIN" pair --code-only ${PAIR_SERVER:+--server "$PAIR_SERVER"} 2>/dev/null || true)"
else
  PAIR_CODE="$(DISPATCH_PORT="$PORT" "$BIN" pair --code-only ${PAIR_SERVER:+--server "$PAIR_SERVER"} 2>/dev/null || true)"
fi
case "$PAIR_CODE" in
  [A-Z][A-Z][A-Z][A-Z]-[0-9][0-9][0-9][0-9]|[A-Z][A-Z][A-Z][A-Z]-[A-Z][A-Z][A-Z][A-Z]-[0-9][0-9][0-9][0-9]) printf '  \033[1mOr type  %s  in Thumbs\033[0m  (good for 10 minutes)\n\n' "$PAIR_CODE" ;;
esac

say "update later from the app, or: curl -X POST -H \"Authorization: Bearer \$(cat ~/.dispatch/token)\" http://127.0.0.1:$PORT/update"

# --- provisioning, background part: opencode, agent-browser + Chrome ---
if [ -n "$FULL" ]; then
  say "finishing setup in the background (gh, opencode, browser) — log: $PLOG"
  provision_background || true
fi
