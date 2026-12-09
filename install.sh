#!/usr/bin/env bash
# Dudescord server installer (ADR 0024).
#
#   curl -fsSL https://github.com/tapyard/dudescord/releases/latest/download/install.sh | sudo bash
#
# Installs the Dudescord server on a Linux machine with systemd and a public
# IPv4 address: the server itself (Galene) under its own system user, a
# certificate from Let's Encrypt for the machine's address (a bare IP address
# is enough, a domain name is optional) renewed by a timer, and the `dudescord`
# command for invites and accounts.  Run it again to update or to change the
# address: accounts and settings stay.
#
# The settings live in one file, /opt/dudescord/dudescord.conf: edit it and run
# `dudescord apply`.  Nothing here asks a question; --check runs every check
# and changes nothing.  A guide for coding agents is AGENTS.md beside this
# script (https://github.com/tapyard/dudescord).
#
# It touches only /opt/dudescord, seven units named dudescord*, the command
# /usr/local/bin/dudescord, the system user "dudescord" and — when ufw or
# firewalld is active — the firewall rules for its own ports.
#
# The script works in two phases: without --unpacked it downloads the release
# bundle, checks its checksum and hands over to the install.sh inside the
# bundle, so the code that installs a release is always that release's own.

set -euo pipefail

# Where releases come from (ADR 0039): UPDATE_REPO of the settings file, the
# official project by default.  DUDESCORD_RELEASES_URL is for tests.
OFFICIAL_REPO=tapyard/dudescord
RELEASES_OVERRIDE="${DUDESCORD_RELEASES_URL:-}"
RELEASES_URL="${RELEASES_OVERRIDE:-https://github.com/$OFFICIAL_REPO/releases}"
# The first release whose SHA256SUMS is signed: an older one can only be
# named (--version), and is then checked by its checksums alone.
FIRST_SIGNED_VERSION=2.6.0
DIR=/opt/dudescord
# The settings file (ADR 0026).  Release 2.2.0 called it install.conf: that
# one is read when there is no other, and replaced.
CONF="$DIR/dudescord.conf"
OLD_CONF="$DIR/install.conf"
UNIT_DIR=/etc/systemd/system
WRAPPER=/usr/local/bin/dudescord
UDP_RANGE=40000-49999
LETSENCRYPT_STAGING=https://acme-staging-v02.api.letsencrypt.org/directory

ADDRESS=""
PORT=""
ACME_PORT=""
TURN_PORT=""
EMAIL=""
UPDATE_CHANNEL=""
UPDATE_REPO=""
UPDATE_KEY=""
ACME_DIRECTORY=""
CONFIG=""
VERSION_TAG=""
# 1 when the release was chosen here (the channel's newest), not named with
# --version: such a release never passes without its signature
VERSION_CHOSEN=0
BUNDLE=""
UNPACKED=""
MODE=install
YES=0
KEEP_DATA=0
# The directory phase 1 downloaded into; removed when this process exits.
DOWNLOAD_DIR=""

say() { printf '%s\n' "$*"; }
step() { printf '\n==> %s\n' "$*"; }
warn() { printf 'dudescord: %s\n' "$*" >&2; }
die() {
  printf '\ndudescord: %s\n' "$*" >&2
  exit 1
}
# A wrong command line is exit status 2; everything else that fails is 1.
die_usage() {
  printf '\ndudescord: %s\n' "$*" >&2
  exit 2
}

usage() {
  cat <<'USAGE'
Dudescord server installer.

  install.sh [options]              install, update, or change the settings
  install.sh --check [options]      run every check of an install, change nothing
  install.sh --uninstall [--yes] [--keep-data]

The settings are kept in /opt/dudescord/dudescord.conf (ADDRESS, PORT,
TURN_PORT, ACME_PORT, EMAIL).  After the install: edit that file and run
`dudescord apply`.  An option below overrides the file.  Nothing asks a
question.  Exit status: 0 done, 1 failed, 2 wrong command line.

Options:
  --config <file>          settings for this run, in the shape of that file
                           (KEY=value lines; an option overrides the file)
  --address <ip or name>   the public address of this machine: its IPv4 address
                           or a domain name that points to it
                           (default: the public IPv4 address, detected)
  --port <n>               HTTPS port of the site (default: a port of this machine's
                           own between 20000 and 31999; 443 if you want the usual)
  --turn-port <n>          port of the built-in TURN relay, TCP and UDP
                           (default: another port of this machine's own)
  --acme-port <n>          where the certificate proof listens (default 80).
                           Let's Encrypt always connects to port 80: give another
                           port only when a web server of yours owns port 80 and
                           forwards /.well-known/acme-challenge/ to 127.0.0.1:<n>
  --email <address>        e-mail for Let's Encrypt expiry notices (optional)
  --version <tag>          install this release instead of the newest (e.g. v2.2.0)
  --bundle <file>          install from a downloaded bundle instead of the network
  --staging                use Let's Encrypt's staging CA (untrusted test certificates)
  --check                  check the machine, the settings, the address and the
                           ports; print what an install would do; change nothing
  --uninstall              remove the server; asks before deleting accounts
  --yes                    do not ask (with --uninstall)
  --keep-data              with --uninstall: keep accounts, settings and the certificate
USAGE
}

# --- validation: every value below ends up in a systemd unit or a command ---

valid_ipv4() {
  local ip="$1" part
  [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  local IFS=.
  for part in $ip; do
    [ "$((10#$part))" -le 255 ] || return 1
    # no leading zeros: 010.1.1.1 is another address to some parsers
    [ "$part" = "$((10#$part))" ] || return 1
  done
}

valid_name() {
  local name="$1"
  [ "${#name}" -le 253 ] || return 1
  [[ "$name" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]] || return 1
  # a name, not a number: at least one letter and one dot
  [[ "$name" == *.* && "$name" =~ [a-z] ]] || return 1
  [[ "$name" != *..* ]]
}

valid_address() { valid_ipv4 "$1" || valid_name "$1"; }

valid_port() {
  [[ "$1" =~ ^[1-9][0-9]{0,4}$ ]] && [ "$1" -le 65535 ]
}

# No "%": the address goes into ExecStart, where systemd expands specifiers.
valid_email() { [[ "$1" =~ ^[A-Za-z0-9._+-]+@[A-Za-z0-9.-]+$ ]]; }

valid_tag() { [[ "$1" =~ ^v[0-9]+(\.[0-9]+){1,3}(-[0-9A-Za-z.-]+)?$ ]]; }

valid_directory() { [[ "$1" =~ ^https://[A-Za-z0-9.-]+(:[0-9]{1,5})?(/[A-Za-z0-9._/-]*)?$ ]]; }

valid_release() { [[ "$1" =~ ^[0-9]{14}-[0-9a-f]{7,40}(-dirty)?$ ]]; }

valid_channel() { [[ "$1" =~ ^(stable|beta|off)$ ]]; }

# A GitHub project: owner/name.
valid_repo() {
  [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9-]{0,38}/[A-Za-z0-9._-]{1,100}$ ]] &&
    [ "${1#*/}" != . ] && [ "${1#*/}" != .. ]
}

# The text of a minisign public key file, as `tauri signer` writes it: base64.
valid_update_key() { [ "${#1}" -le 400 ] && [[ "$1" =~ ^[A-Za-z0-9+/]{40,}={0,2}$ ]]; }

official_repo() { [ "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" = "$OFFICIAL_REPO" ]; }

# --- command line ---

parse_args() {
  while [ "$#" -gt 0 ]; do
    case "$1" in
    --address | --port | --turn-port | --acme-port | --email | --version | --bundle | --unpacked | --acme-directory | --config)
      [ "$#" -ge 2 ] && [ -n "$2" ] || die_usage "$1 needs a value (see --help)"
      case "$1" in
      --address) ADDRESS="$2" ;;
      --port) PORT="$2" ;;
      --turn-port) TURN_PORT="$2" ;;
      --acme-port) ACME_PORT="$2" ;;
      --email) EMAIL="$2" ;;
      --version) VERSION_TAG="$2" ;;
      --bundle) BUNDLE="$2" ;;
      --unpacked) UNPACKED="$2" ;;
      --acme-directory) ACME_DIRECTORY="$2" ;;
      --config) CONFIG="$2" ;;
      esac
      shift 2
      ;;
    --staging)
      ACME_DIRECTORY="$LETSENCRYPT_STAGING"
      shift
      ;;
    --uninstall | --check)
      # one or the other, whatever the order: --check promises to change
      # nothing, and must never end in an uninstall
      [ "$MODE" = install ] || [ "$MODE" = "${1#--}" ] ||
        die_usage "--check and --uninstall do not go together"
      MODE="${1#--}"
      shift
      ;;
    --yes)
      YES=1
      shift
      ;;
    --keep-data)
      KEEP_DATA=1
      shift
      ;;
    --help | -h)
      usage
      exit 0
      ;;
    *) die_usage "unknown option $1 (see --help)" ;;
    esac
  done

  [ -z "$ADDRESS" ] || valid_address "$ADDRESS" ||
    die_usage "--address must be an IPv4 address (203.0.113.5) or a domain name in lower case (chat.example.org)"
  [ -z "$PORT" ] || valid_port "$PORT" || die_usage "--port must be a port number"
  [ -z "$TURN_PORT" ] || valid_port "$TURN_PORT" || die_usage "--turn-port must be a port number"
  [ -z "$ACME_PORT" ] || valid_port "$ACME_PORT" || die_usage "--acme-port must be a port number"
  [ -z "$EMAIL" ] || valid_email "$EMAIL" || die_usage "--email does not look like an e-mail address"
  [ -z "$VERSION_TAG" ] || valid_tag "$VERSION_TAG" || die_usage "--version must be a release tag like v2.2.0"
  [ -z "$ACME_DIRECTORY" ] || valid_directory "$ACME_DIRECTORY" || die_usage "--acme-directory must be an https URL"
  [ -z "$CONFIG" ] || [ -f "$CONFIG" ] || die_usage "--config: there is no file $CONFIG"
  [ -z "$CONFIG" ] || [ -r "$CONFIG" ] || die_usage "--config: $CONFIG cannot be read"
  if [ "$MODE" = uninstall ] && [ -n "$CONFIG" ]; then
    die_usage "--config does not go with --uninstall"
  fi
  if [ "$MODE" != uninstall ] && { [ "$YES" -eq 1 ] || [ "$KEEP_DATA" -eq 1 ]; }; then
    die_usage "--yes and --keep-data go with --uninstall only"
  fi
}

# --- the settings file (ADR 0026) ---
#
# KEY=value lines, "#" comments, nothing else; read as data, never executed.
# A setting already chosen by something stronger — an option, or a file read
# before this one — is kept: the order is the command line, then --config,
# then the server's own file.  An unknown key or a bad value stops the run
# with the line named: the file is edited by people and agents, and a typo
# that is silently ignored would look like a setting that does not work.
SETTING_NAMES="ADDRESS, PORT, TURN_PORT, ACME_PORT, EMAIL, UPDATE_CHANNEL, UPDATE_REPO, UPDATE_KEY"

read_settings() {
  local file="$1" line key value number=0 seen=" "
  [ -f "$file" ] && [ -r "$file" ] ||
    die "$file is not a file that can be read. Nothing was changed."
  while IFS= read -r line || [ -n "$line" ]; do
    number=$((number + 1))
    line="${line%$'\r'}"
    # leading and trailing blanks
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    case "$line" in
    '' | '#'*) continue ;;
    esac
    [[ "$line" == *=* ]] ||
      die "$file, line $number: expected KEY=value, found: $line. Nothing was changed."
    key="${line%%=*}"
    value="${line#*=}"
    key="${key%"${key##*[![:space:]]}"}"
    value="${value#"${value%%[![:space:]]*}"}"
    # one line per setting: with two, which one counts would be a guess
    [[ "$seen" != *" $key "* ]] ||
      die "$file, line $number: $key is set twice in this file. Nothing was changed."
    seen="$seen$key "
    case "$key" in
    ADDRESS)
      [ -z "$value" ] || valid_address "$value" ||
        die "$file, line $number: ADDRESS must be an IPv4 address (203.0.113.5) or a domain name in lower case (chat.example.org). Nothing was changed."
      [ -n "$ADDRESS" ] || ADDRESS="$value"
      ;;
    PORT)
      [ -z "$value" ] || valid_port "$value" || die "$file, line $number: PORT must be a port number. Nothing was changed."
      [ -n "$PORT" ] || PORT="$value"
      ;;
    TURN_PORT)
      [ -z "$value" ] || valid_port "$value" || die "$file, line $number: TURN_PORT must be a port number. Nothing was changed."
      [ -n "$TURN_PORT" ] || TURN_PORT="$value"
      ;;
    ACME_PORT)
      [ -z "$value" ] || valid_port "$value" || die "$file, line $number: ACME_PORT must be a port number. Nothing was changed."
      [ -n "$ACME_PORT" ] || ACME_PORT="$value"
      ;;
    EMAIL)
      [ -z "$value" ] || valid_email "$value" || die "$file, line $number: EMAIL does not look like an e-mail address. Nothing was changed."
      # an empty EMAIL in a file is a choice — "no e-mail" — that a weaker
      # file must not undo
      if [ -z "$EMAIL" ] && [ "$EMAIL_CHOSEN" -eq 0 ]; then
        EMAIL="$value"
        EMAIL_CHOSEN=1
      fi
      ;;
    UPDATE_CHANNEL)
      [ -z "$value" ] || valid_channel "$value" ||
        die "$file, line $number: UPDATE_CHANNEL must be stable, beta or off. Nothing was changed."
      [ -n "$UPDATE_CHANNEL" ] || UPDATE_CHANNEL="$value"
      ;;
    UPDATE_REPO)
      [ -z "$value" ] || valid_repo "$value" ||
        die "$file, line $number: UPDATE_REPO must be a GitHub project, owner/name (like $OFFICIAL_REPO). Nothing was changed."
      [ -n "$UPDATE_REPO" ] || UPDATE_REPO="$value"
      ;;
    UPDATE_KEY)
      [ -z "$value" ] || valid_update_key "$value" ||
        die "$file, line $number: UPDATE_KEY must be the text of a public key file of tauri signer (base64). Nothing was changed."
      [ -n "$UPDATE_KEY" ] || UPDATE_KEY="$value"
      ;;
    *)
      die "$file, line $number: unknown setting $key. The settings are: $SETTING_NAMES. Nothing was changed."
      ;;
    esac
  done <"$file"
}

# The file of this run (--config), then what the server already has.  The
# certificate authority is not a setting: --staging is for one test run, and
# the next plain run returns to Let's Encrypt proper.
EMAIL_CHOSEN=0
load_settings() {
  local path
  # Something that is not a file where a settings file belongs — a directory
  # restored in its place — is never stepped over: the run would write the
  # new file into it and lose the mark that this server is ours.
  for path in "$CONF" "$OLD_CONF" "$CONF.new"; do
    [ ! -e "$path" ] && [ ! -L "$path" ] || [ -f "$path" ] ||
      die "$path is not a regular file; move it away and run this again. Nothing was changed."
  done
  [ -z "$EMAIL" ] || EMAIL_CHOSEN=1
  [ -z "$CONFIG" ] || read_settings "$CONFIG"
  if [ -f "$CONF" ]; then
    read_settings "$CONF"
  elif [ -f "$OLD_CONF" ]; then
    read_settings "$OLD_CONF"
  fi
  UPDATE_CHANNEL="${UPDATE_CHANNEL:-stable}"
  UPDATE_REPO="${UPDATE_REPO:-$OFFICIAL_REPO}"
  if [ -n "$UPDATE_KEY" ] && official_repo "$UPDATE_REPO"; then
    die "UPDATE_KEY is for a fork: the key of $OFFICIAL_REPO is built in. Empty that line of the settings file. Nothing was changed."
  fi
}

# Is the server in $DIR one that this installer put there?  The developers'
# deploy tool builds the same layout and leaves no settings file.
installed_by_us() { [ -f "$CONF" ] || [ -f "$OLD_CONF" ]; }

render_conf() {
  cat <<CONF
# Dudescord server settings.
#
# To change a setting: edit this file, then run   sudo dudescord apply
# (it checks the new values first, then restarts the server; accounts stay).
# Lines are KEY=value.  The guide: $DIR/current/AGENTS.md

# The public address of this machine: its IPv4 address, or a domain name
# that points to it.  It is in every invite link and in the certificate.
ADDRESS=$ADDRESS

# The HTTPS port of the site (TCP).  The installer chose one of this machine's
# own; with 443 the address has no port in it.
PORT=$PORT

# The port of the built-in TURN relay (TCP and UDP), for people whose network
# blocks direct media.
TURN_PORT=$TURN_PORT

# Where the certificate proof listens.  Let's Encrypt always connects to
# port 80; another number here only when a web server of yours owns port 80
# and forwards /.well-known/acme-challenge/ to 127.0.0.1:<this port>.
ACME_PORT=$ACME_PORT

# E-mail for Let's Encrypt's notices about the certificate (may stay empty).
EMAIL=$EMAIL

# Updates.  The server looks for a newer release four times a day; its owners
# see it in the app's settings ("Server") and can install it there; here
# the command dudescord update-check says it.  These three need no apply.
#   stable: releases; beta: pre-releases too; off: no looking.
UPDATE_CHANNEL=$UPDATE_CHANNEL

# Where the releases come from: a GitHub project, owner/name.  Another one
# than $OFFICIAL_REPO is a fork: its code runs this server after the
# next update.
UPDATE_REPO=$UPDATE_REPO

# A fork's public key (the text of its tauri signer .pub file): its releases
# must then be signed with it.  Empty for $OFFICIAL_REPO, whose key is
# built in; a fork without one is checked by its checksums only.
UPDATE_KEY=$UPDATE_KEY
CONF
}

# --- the machine ---

machine_arch() {
  case "$(uname -m)" in
  x86_64 | amd64) say amd64 ;;
  aarch64 | arm64) say arm64 ;;
  *) die "this machine is $(uname -m); Dudescord is built for x86-64 and arm64" ;;
  esac
}

check_machine() {
  [ "$(uname -s)" = Linux ] || die "the server runs on Linux; this is $(uname -s)"
  [ "${EUID:-$(id -u)}" -eq 0 ] ||
    die "run this as root: it creates a system user and writes $DIR and $UNIT_DIR. Nothing was changed."
  [ -d /run/systemd/system ] || die "this machine does not run systemd, which the installer needs. Nothing was changed."
  local tool
  for tool in curl tar sha256sum cksum runuser useradd install; do
    command -v "$tool" >/dev/null 2>&1 ||
      die "the command '$tool' is missing; install it with the system's package manager and run this again. Nothing was changed."
  done
  # `ss` says who listens on a port; without it an update could move a
  # working server onto a port somebody else holds.
  command -v ss >/dev/null 2>&1 ||
    die "the command 'ss' is missing; install the package iproute2 (iproute on some systems) and run this again. Nothing was changed."
  machine_arch >/dev/null
}

# The public IPv4 address as the internet sees it: asked from three services,
# the first valid answer wins.
detect_address() {
  local url answer
  for url in https://api.ipify.org https://ipv4.icanhazip.com https://ifconfig.me/ip; do
    answer="$(curl -4 -fsS --max-time 10 "$url" 2>/dev/null | tr -d '[:space:]' || true)"
    if valid_ipv4 "$answer"; then
      say "$answer"
      return 0
    fi
  done
  return 1
}

# The IPv4 address the TURN relay announces: the address itself, or what the
# name resolves to.
relay_address() {
  local address="$1" resolved
  if valid_ipv4 "$address"; then
    say "$address"
    return 0
  fi
  resolved="$(getent ahostsv4 "$address" 2>/dev/null | awk '{print $1; exit}' || true)"
  valid_ipv4 "$resolved" || return 1
  say "$resolved"
}

# The main process of the running server, or nothing.
service_pid() {
  local pid
  pid="$(systemctl show -p MainPID --value dudescord.service 2>/dev/null || true)"
  [[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 0
  say "$pid"
}

# Does a program other than the running server listen on the port?
# $1: t (TCP) or u (UDP).  Whose socket it is comes from the socket itself
# (`ss -p` names the processes), never from what install.conf remembers: after
# an update that failed half-way the file describes the attempt, not the
# process.
#
# A socket is the server's own only when every process that holds it is the
# server's main process: a listener without process information, or one that
# a stranger holds as well (an inherited or passed socket), is somebody
# else's.  When the question cannot be asked — no `ss`, or it fails — the
# install stops: "free" is not an answer to a question nobody answered.
port_taken() {
  local proto="$1" port="$2" own listing line rest seen
  own="$(service_pid)"
  listing="$(ss -H -l"$proto"np "sport = :$port" 2>/dev/null)" ||
    die "cannot find out who listens on port $port: 'ss -H -l${proto}np' failed. Install the package iproute2, or see why it fails, and run this again. Nothing was changed."
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    [ -n "$own" ] || return 0
    rest="$line"
    seen=0
    while [[ "$rest" =~ pid=([0-9]+) ]]; do
      [ "${BASH_REMATCH[1]}" = "$own" ] || return 0
      seen=1
      rest="${rest#*"${BASH_REMATCH[0]}"}"
    done
    [ "$seen" = 1 ] || return 0
  done <<<"$listing"
  return 1
}

# The three TCP ports must differ from each other, and port 80 belongs to the
# certificate proof alone — Let's Encrypt connects there for every renewal,
# directly or through the web server that forwards to --acme-port.  The
# relay's UDP port must stay out of the media range.
check_ports() {
  local low="${UDP_RANGE%-*}" high="${UDP_RANGE#*-}"
  [ "$PORT" != 80 ] ||
    die "--port 80 cannot work: Let's Encrypt checks the address on port 80 at every renewal. Choose another port. Nothing was changed."
  [ "$TURN_PORT" != 80 ] ||
    die "--turn-port 80 cannot work: Let's Encrypt checks the address on port 80 at every renewal. Choose another port. Nothing was changed."
  [ "$PORT" != "$TURN_PORT" ] ||
    die "the site (--port) and the TURN relay (--turn-port) cannot share port $PORT. Nothing was changed."
  [ "$PORT" != "$ACME_PORT" ] ||
    die "the site (--port) and the certificate proof (--acme-port) cannot share port $PORT. Nothing was changed."
  [ "$TURN_PORT" != "$ACME_PORT" ] ||
    die "the TURN relay (--turn-port) and the certificate proof (--acme-port) cannot share port $TURN_PORT. Nothing was changed."
  if [ "$TURN_PORT" -ge "$low" ] && [ "$TURN_PORT" -le "$high" ]; then
    die "--turn-port $TURN_PORT is inside the media range (UDP $UDP_RANGE). Choose a port outside it. Nothing was changed."
  fi
}

# Nothing else may hold a port this install is about to use: an update that
# cannot bind leaves a working server down, and nothing is rolled back.
preflight_ports() {
  check_ports
  ! port_taken t "$PORT" ||
    die "TCP port $PORT is in use by another program. Free it, or choose another port with --port (the address then becomes https://$ADDRESS:<port>). Nothing was changed."
  if port_taken t "$TURN_PORT" || port_taken u "$TURN_PORT"; then
    die "port $TURN_PORT is in use by another program. Choose another one for the TURN relay with --turn-port. Nothing was changed."
  fi
  if port_taken t "$ACME_PORT"; then
    if [ "$ACME_PORT" = 80 ]; then
      die "TCP port 80 is in use by another program, and Let's Encrypt proves the address there. Stop that program, or keep it and make it forward /.well-known/acme-challenge/ to 127.0.0.1:<n>, then run again with --acme-port <n>. Nothing was changed."
    fi
    die "TCP port $ACME_PORT (--acme-port) is in use by another program. Nothing was changed."
  fi
}

# The download directory is ours to delete only when phase 1 made it: its
# exact shape (no further slashes, so no "..") and the marker phase 1 left.
# An --unpacked tree that somebody else prepared is never touched.
own_download_dir() {
  [[ "$UNPACKED" =~ ^(/tmp/dudescord-install\.[A-Za-z0-9]{8})/bundle$ ]] || return 0
  local dir="${BASH_REMATCH[1]}"
  [ -f "$dir/.dudescord-download" ] && [ ! -L "$dir" ] || return 0
  DOWNLOAD_DIR="$dir"
}

remove_download_dir() {
  [ -z "$DOWNLOAD_DIR" ] || rm -rf "$DOWNLOAD_DIR"
}

# --- phase 1: fetch the bundle and hand over to its own installer ---

fetch_and_hand_over() {
  local arch name base tmp progress=-sS signed=""
  arch="$(machine_arch)"
  name="dudescord-server-linux-$arch.tar.gz"
  if [ -z "$BUNDLE" ]; then
    # the settings file is checked before anything is downloaded, and names
    # where the release comes from (ADR 0039)
    load_settings
    [ -n "$RELEASES_OVERRIDE" ] || RELEASES_URL="https://github.com/$UPDATE_REPO/releases"
    choose_release
  fi
  tmp="$(mktemp -d /tmp/dudescord-install.XXXXXXXX)"
  # Until the hand-over a failure removes the download; after it (exec runs
  # no trap) the bundle's installer owns the directory, known by this marker.
  DOWNLOAD_DIR="$tmp"
  trap remove_download_dir EXIT
  : >"$tmp/.dudescord-download"
  [ ! -t 2 ] || progress=--progress-bar
  if [ -n "$BUNDLE" ]; then
    [ -f "$BUNDLE" ] || die "--bundle: $BUNDLE is not a file"
    step "Unpacking $BUNDLE"
    cp "$BUNDLE" "$tmp/$name"
  else
    if [ -n "$VERSION_TAG" ]; then
      base="$RELEASES_URL/download/$VERSION_TAG"
    else
      base="$RELEASES_URL/latest/download"
    fi
    step "Downloading the Dudescord server ($arch) from $UPDATE_REPO"
    # Nothing is checked before it is downloaded, so what is downloaded is
    # bounded: a bundle is about 50 MB, the other files are lines.
    fetch_limited "$base/$name" "$tmp/$name" 314572800 1800 "$progress" ||
      die "could not download $base/$name. Nothing was changed."
    fetch_limited "$base/SHA256SUMS" "$tmp/SHA256SUMS" 65536 120 ||
      die "could not download $base/SHA256SUMS. Nothing was changed."
    signed="$(check_signature "$tmp" "$base")"
    (cd "$tmp" && grep -F "  $name" SHA256SUMS | sha256sum -c --status -) ||
      die "the downloaded bundle does not match its checksum; try again. Nothing was changed."
  fi
  mkdir "$tmp/bundle"
  tar -xzf "$tmp/$name" -C "$tmp/bundle" --no-same-owner
  rm -f "$tmp/$name"
  [ -f "$tmp/bundle/install.sh" ] || die "the bundle has no install.sh: it is not a Dudescord server bundle"
  # the signature names a version: the bundle must be that one, not an older
  # release's bundle under a newer release's name
  if [ -n "$signed" ] && [ "$(head -n 1 "$tmp/bundle/VERSION" 2>/dev/null)" != "$signed" ]; then
    die "the bundle is not the release $signed that its signature names. Nothing was changed."
  fi
  exec bash "$tmp/bundle/install.sh" "$@" --unpacked "$tmp/bundle" </dev/null
}

# fetch_limited URL FILE BYTES SECONDS [PROGRESS]: downloads at most BYTES
# into FILE; more fails.  The byte count is kept here, not by curl, whose own
# limit lets an answer of unknown size through before curl 8.4.
fetch_limited() {
  local url="$1" file="$2" limit="$3" seconds="$4" progress="${5:--sS}" status=0
  curl -fL --connect-timeout 20 --max-time "$seconds" --max-filesize "$limit" "$progress" "$url" |
    head -c "$((limit + 1))" >"$file" || status=$?
  if [ "$(wc -c <"$file")" -gt "$limit" ]; then
    warn "$url is larger than $limit bytes: refused"
    return 1
  fi
  return "$status"
}

# The installed helper, when there is one: it knows the channel and checks
# signatures (2.6.0 on).  A first install has none.
installed_helper() {
  local ctl="$DIR/current/dudescordctl"
  [ -x "$ctl" ] && say "$ctl"
}

# Without --version: the newest release of the channel (ADR 0039), as the
# installed helper finds it; GitHub's "latest" is the stable one only.  When
# there is no helper that can tell, or the channel is off, or the question
# fails, "latest" it is.
choose_release() {
  local ctl tag status=0
  [ -z "$VERSION_TAG" ] || return 0
  [ "$UPDATE_CHANNEL" != off ] || return 0
  ctl="$(installed_helper)" || return 0
  tag="$("$ctl" update-check --tag --channel "$UPDATE_CHANNEL" --repo "$UPDATE_REPO" ${UPDATE_KEY:+--key "$UPDATE_KEY"} 2>/dev/null)" || status=$?
  if [ "$status" -eq 0 ] && valid_tag "$tag"; then
    VERSION_TAG="$tag"
    VERSION_CHOSEN=1
    say "The newest release of the $UPDATE_CHANNEL channel is $tag."
  elif [ "$status" -eq 1 ]; then
    warn "the $UPDATE_CHANNEL channel of $UPDATE_REPO could not be asked (dudescord update-check says why); taking its latest release"
  fi
}

# older_than A B: version A comes before version B (numbers only).
older_than() {
  [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n 1)" = "$1" ]
}

# Checks SHA256SUMS against its signature (ADR 0039) and prints the version
# it was signed for; prints nothing when the release needs none.  The
# official project's releases are signed from 2.6.0 on, a fork's when the
# settings name its key.  What checks is the installed release's helper:
# nothing that came with this download.
check_signature() {
  local tmp="$1" base="$2" ctl key=() named="" signed status=0
  if official_repo "$UPDATE_REPO"; then
    :
  elif [ -n "$UPDATE_KEY" ]; then
    key=(--key "$UPDATE_KEY")
  else
    warn "$UPDATE_REPO is not signed (no UPDATE_KEY): the download is checked by its checksums only"
    return 0
  fi
  [ -z "$VERSION_TAG" ] || named="${VERSION_TAG#v}"
  if ! fetch_limited "$base/SHA256SUMS.sig" "$tmp/SHA256SUMS.sig" 4096 120; then
    # only a release the person named: one the channel offered must be signed,
    # or a compromised project could offer an old unsigned one
    # …and only of the official project, whose releases before 2.6.0 were made
    # before signing: a fork that names its key signs every release
    if [ -n "$named" ] && [ "$VERSION_CHOSEN" -eq 0 ] && official_repo "$UPDATE_REPO" &&
      older_than "${named%%-*}" "$FIRST_SIGNED_VERSION"; then
      warn "release $named is older than signing ($FIRST_SIGNED_VERSION): it is checked by its checksums only"
      return 0
    fi
    die "the release has no signature (SHA256SUMS.sig) and $UPDATE_REPO's releases must have one: refusing it. Nothing was changed."
  fi
  if ! ctl="$(installed_helper)"; then
    warn "nothing installed here checks signatures yet (a first install): the download is checked by its checksums"
    return 0
  fi
  signed="$("$ctl" verify-release --sums "$tmp/SHA256SUMS" --sig "$tmp/SHA256SUMS.sig" ${named:+--version "$named"} ${key[@]+"${key[@]}"} 2>"$tmp/verify.err")" || status=$?
  if [ "$status" -eq 2 ] && grep -q 'unknown command' "$tmp/verify.err"; then
    # a helper older than 2.6.0
    warn "the installed release does not check signatures yet: the download is checked by its checksums"
    return 0
  fi
  [ "$status" -eq 0 ] ||
    die "the release's signature does not hold ($(head -n 1 "$tmp/verify.err")): refusing it. Nothing was changed."
  say "$signed"
}

# --- units ---

render_unit() {
  cat <<UNIT
[Unit]
Description=Dudescord (Galene)
After=network-online.target
Wants=network-online.target

[Service]
User=dudescord
Group=dudescord
ExecStart=$DIR/current/galene -http :$PORT -static $DIR/current/static -data $DIR/data -groups $DIR/groups -turn $RELAY:$TURN_PORT -udp-range $UDP_RANGE
Restart=always
RestartSec=3
MemoryMax=256M
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
ReadWritePaths=$DIR/data $DIR/groups
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
UNIT
}

# The proof listens on every interface on port 80, or on loopback only when
# the host's own web server forwards to another port.
render_cert_unit() {
  local options="--data $DIR/data --id $ADDRESS --http-port $ACME_PORT"
  [ "$ACME_PORT" = 80 ] || options="$options --http-addr 127.0.0.1"
  [ -z "$ACME_DIRECTORY" ] || options="$options --directory $ACME_DIRECTORY"
  [ -z "$EMAIL" ] || options="$options --email $EMAIL"
  cat <<UNIT
[Unit]
Description=Dudescord certificate (Let's Encrypt)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
User=dudescord
Group=dudescord
ExecStart=$DIR/current/dudescordctl cert $options
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
ReadWritePaths=$DIR/data
UNIT
}

# Four times a day: a certificate for an IP address lives six days and is
# renewed at half of that, so a failed attempt has many more before it matters.
render_cert_timer() {
  cat <<'UNIT'
[Unit]
Description=Renew the Dudescord certificate

[Timer]
OnCalendar=*-*-* 00/6:00:00
RandomizedDelaySec=1h
Persistent=true

[Install]
WantedBy=timers.target
UNIT
}

# ADR 0039: the look for a newer release, as the service user; what it finds
# goes to data/update/available.json, which the owners' panel shows.
render_update_check_unit() {
  cat <<UNIT
[Unit]
Description=Look for a newer Dudescord release
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
User=dudescord
Group=dudescord
ExecStart=$DIR/current/dudescordctl update-check --save
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
ReadWritePaths=$DIR/data
UNIT
}

render_update_check_timer() {
  cat <<'UNIT'
[Unit]
Description=Look for a newer Dudescord release four times a day

[Timer]
OnBootSec=10min
OnUnitActiveSec=6h
RandomizedDelaySec=30min

[Install]
WantedBy=timers.target
UNIT
}

# The owners' panel writes its request into data/update/ (Galene does it, as
# the service user); root sees it here and does it: dudescordctl
# update-request takes the request out, and installs only a newer release of
# the channel the settings file names.
render_update_path() {
  cat <<UNIT
[Unit]
Description=Wait for an update asked for in the app's settings

[Path]
PathExists=$DIR/data/update/request
Unit=dudescord-update.service

[Install]
WantedBy=multi-user.target
UNIT
}

render_update_unit() {
  cat <<UNIT
[Unit]
Description=Dudescord update asked for in the app's settings

[Service]
Type=oneshot
ExecStart=$DIR/current/dudescordctl update-request
TimeoutStartSec=20min
UNIT
}

# `dudescord update` and `dudescord uninstall` are this installer; everything
# else is the helper of the current release.
render_wrapper() {
  cat <<WRAPPER
#!/usr/bin/env bash
# Dudescord server command (installed by the Dudescord installer).
set -euo pipefail
case "\${1:-}" in
update)
  shift
  exec bash $DIR/current/install.sh "\$@"
  ;;
apply)
  # the settings file, applied by the installed release's own installer:
  # no download, the same checks, units and restart as an update
  shift
  exec bash $DIR/current/install.sh --unpacked $DIR/current "\$@"
  ;;
uninstall)
  shift
  exec bash $DIR/current/install.sh --uninstall "\$@"
  ;;
*) exec $DIR/current/dudescordctl "\$@" ;;
esac
WRAPPER
}

# Installs stdin as a file when it differs; says what it did.
install_file() {
  local path="$1" mode="$2" body
  body="$(cat)"
  # `mv` would move the new file INTO a directory of that name and call it done
  [ ! -d "$path" ] || die "$path is a directory where a file belongs; move it away and run this again."
  if [ -f "$path" ] && [ "$body" = "$(cat "$path")" ]; then
    return 0
  fi
  printf '%s\n' "$body" >"$path.new"
  chmod "$mode" "$path.new"
  mv "$path.new" "$path"
  say "installed $path"
}

# --- firewall ---

firewall_ports_tcp() {
  [ "$ACME_PORT" != 80 ] || printf '80 '
  printf '%s %s\n' "$PORT" "$TURN_PORT"
}

open_firewall() {
  local port
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then
    step "Opening the ports in ufw"
    for port in $(firewall_ports_tcp); do
      ufw allow "$port/tcp" comment dudescord >/dev/null || warn "ufw allow $port/tcp failed"
    done
    ufw allow "$TURN_PORT/udp" comment dudescord >/dev/null || warn "ufw allow $TURN_PORT/udp failed"
    ufw allow "${UDP_RANGE/-/:}/udp" comment dudescord >/dev/null || warn "ufw allow ${UDP_RANGE/-/:}/udp failed"
  elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    # Each port goes into the running and the permanent configuration by
    # itself.  Never `--reload`: it would drop every runtime-only rule of
    # whatever else lives on this machine.
    step "Opening the ports in firewalld"
    for port in $(firewall_ports_tcp); do
      firewalld_open "$port/tcp"
    done
    firewalld_open "$TURN_PORT/udp"
    firewalld_open "$UDP_RANGE/udp"
  fi
}

firewalld_open() {
  firewall-cmd --quiet --add-port="$1" || warn "firewall-cmd --add-port=$1 failed"
  firewall-cmd --quiet --permanent --add-port="$1" || warn "firewall-cmd --permanent --add-port=$1 failed"
}

ports_summary() {
  local tcp
  tcp="$(firewall_ports_tcp)"
  say "  TCP ${tcp// /, }    UDP $TURN_PORT, $UDP_RANGE"
}

# --- releases ---

# Keeps the three newest releases; never the one in use.
prune_releases() {
  local old total=0 index=0
  cd "$DIR/releases"
  for old in [0-9]*-*/; do
    [ -d "$old" ] && total=$((total + 1))
  done
  for old in [0-9]*-*/; do
    [ -d "$old" ] || continue
    index=$((index + 1))
    [ "$index" -le "$((total - 3))" ] || continue
    [ "$old" -ef "$DIR/current" ] && continue
    rm -rf "$old" || warn "could not remove the old release $DIR/releases/$old"
  done
  cd /
}

# --- phase 2: install the unpacked release ---

# The ports of an install that names none (ADR 0028).  Not 443 and not 1194:
# those are other programs' ports — a web server's, OpenVPN's — on a machine
# that may run them, and the first ports every scanner tries.  Each machine
# gets its own pair between 20000 and 31999 (above the registered services,
# below the range the kernel hands out for outgoing connections), derived
# from its machine id: the same every time this is asked on this machine, so
# that --check names the ports an install will take, and a second run after
# a failed first one takes the same.  A port that something holds is skipped.
# What is chosen goes into the settings file and stays for the life of the
# install; a port named by an option or by the settings file is used as it is.
PORT_FLOOR=20000
PORT_SPAN=12000

machine_seed() {
  local seed=""
  [ ! -r /etc/machine-id ] || seed="$(head -n 1 /etc/machine-id 2>/dev/null || true)"
  [ -n "$seed" ] || seed="$(uname -n 2>/dev/null || true)"
  say "${DUDESCORD_PORT_SEED:-$seed}"
}

# $1: what the port is for; $2: the attempt.  Prints a port.
candidate_port() {
  local sum
  sum="$(printf '%s:%s:%s' "$(machine_seed)" "$1" "$2" | cksum)"
  sum="${sum%% *}"
  say "$((PORT_FLOOR + sum % PORT_SPAN))"
}

choose_ports() {
  local attempt candidate
  if [ -z "$PORT" ]; then
    for attempt in 0 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19; do
      candidate="$(candidate_port site "$attempt")"
      [ "$candidate" != "$TURN_PORT" ] && [ "$candidate" != "$ACME_PORT" ] || continue
      ! port_taken t "$candidate" || continue
      PORT="$candidate"
      break
    done
    [ -n "$PORT" ] ||
      die "could not find a free port for the site between $PORT_FLOOR and $((PORT_FLOOR + PORT_SPAN - 1)). Name one with --port. Nothing was changed."
  fi
  if [ -z "$TURN_PORT" ]; then
    for attempt in 0 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19; do
      candidate="$(candidate_port turn "$attempt")"
      [ "$candidate" != "$PORT" ] && [ "$candidate" != "$ACME_PORT" ] || continue
      ! port_taken t "$candidate" || continue
      ! port_taken u "$candidate" || continue
      TURN_PORT="$candidate"
      break
    done
    [ -n "$TURN_PORT" ] ||
      die "could not find a free port for the TURN relay between $PORT_FLOOR and $((PORT_FLOOR + PORT_SPAN - 1)). Name one with --turn-port. Nothing was changed."
  fi
}

# A port of the server that is installed here, from its unit — $1: http or
# turn.  Prints nothing when it cannot be read.
applied_port() {
  local line port
  line="$(grep -m 1 '^ExecStart=' "$UNIT_DIR/dudescord.service" 2>/dev/null || true)"
  case "$1" in
  http) [[ "$line" =~ \ -http\ :([0-9]+)(\ |$) ]] || return 0 ;;
  turn) [[ "$line" =~ \ -turn\ [^\ ]+:([0-9]+)(\ |$) ]] || return 0 ;;
  *) return 0 ;;
  esac
  # kept aside: valid_port matches a pattern of its own
  port="${BASH_REMATCH[1]}"
  ! valid_port "$port" || say "$port"
}

# A server that is installed keeps its ports through every update: a port
# that neither an option nor a settings file names is the one it runs on,
# never a new choice — its address is in people's invite links and in the
# provider's firewall.  (A file of 2.3.0 or older could leave a port out, and
# that meant 443 and 1194; the unit says which.)  When the unit does not say,
# nothing is guessed.
keep_applied_ports() {
  [ -f "$UNIT_DIR/dudescord.service" ] && installed_by_us || return 0
  if [ -z "$PORT" ]; then
    PORT="$(applied_port http)"
    [ -n "$PORT" ] ||
      die "$CONF does not name PORT, and the port this server runs on could not be read from $UNIT_DIR/dudescord.service. Write PORT=<the site's port> to $CONF and run this again. Nothing was changed."
  fi
  if [ -z "$TURN_PORT" ]; then
    TURN_PORT="$(applied_port turn)"
    [ -n "$TURN_PORT" ] ||
      die "$CONF does not name TURN_PORT, and the port this server's relay runs on could not be read from $UNIT_DIR/dudescord.service. Write TURN_PORT=<the relay's port> to $CONF and run this again. Nothing was changed."
  fi
}

# --keep-data keeps the settings for the next install, and removes the unit —
# the only place that names a port the settings file leaves out.  Such a port
# is written into the file first, so that the next install is on the same
# ports and not on newly chosen ones.
#
# The file is never edited in place: the new one is written whole beside it
# and renamed over it, and a file that cannot be read or written fails the
# call with the settings as they were.  (Every step is checked by hand: the
# caller asks "did it work", and bash does not stop at errors inside such a
# question.)
remember_applied_ports() {
  local file key port status new
  if [ -f "$CONF" ]; then
    file="$CONF"
  elif [ -f "$OLD_CONF" ]; then
    file="$OLD_CONF"
  else
    return 0
  fi
  new="$file.ports"
  for key in PORT TURN_PORT; do
    # 0: the file names it, and that is what the next install reads;
    # 1: it does not; anything else: the file could not be read
    status=0
    grep -Eq "^[[:space:]]*${key}[[:space:]]*=[[:space:]]*[^[:space:]]" "$file" || status=$?
    [ "$status" -ne 0 ] || continue
    [ "$status" -eq 1 ] || return 1
    case "$key" in
    PORT) port="$(applied_port http)" ;;
    *) port="$(applied_port turn)" ;;
    esac
    [ -n "$port" ] || continue
    # without the key's empty line, if there is one: a key may be set once
    # (1 from grep: no other line was left)
    status=0
    grep -Ev "^[[:space:]]*${key}[[:space:]]*=[[:space:]]*\$" "$file" >"$new" || status=$?
    if [ "$status" -gt 1 ] ||
      ! printf '%s=%s\n' "$key" "$port" >>"$new" ||
      ! chmod 0644 "$new" ||
      ! mv "$new" "$file"; then
      rm -f "$new"
      return 1
    fi
  done
}

# Everything that can be known before the first change: whose server this
# is, the settings (options, files, defaults), the address, the ports.  An
# install starts with it, and --check is nothing else.
resolve_settings() {
  # A server put here by the developers' deploy tool is not ours to change.
  if [ -e "$DIR/current" ] && ! installed_by_us; then
    die "$DIR holds a Dudescord server that this installer did not install (deployed from the source repository). Nothing was changed."
  fi
  load_settings
  ACME_PORT="${ACME_PORT:-80}"
  keep_applied_ports
  choose_ports
  if [ -z "$ADDRESS" ]; then
    step "Finding this machine's public address"
    ADDRESS="$(detect_address)" ||
      die "could not find this machine's public IPv4 address. Set it: --address <the address>, or ADDRESS= in the settings file. Nothing was changed."
    say "$ADDRESS"
  fi
  RELAY="$(relay_address "$ADDRESS")" ||
    die "$ADDRESS does not resolve to an IPv4 address. Create an A record that points to this machine, wait until it is visible, and run this again. Nothing was changed."
  preflight_ports
}

# --check: every check of an install, and what it would do.
check_only() {
  resolve_settings
  local url="https://$ADDRESS"
  [ "$PORT" = 443 ] || url="https://$ADDRESS:$PORT"
  say ""
  if [ -e "$DIR/current" ]; then
    say "Ready: Dudescord is installed here; a run now updates it and applies these settings."
  else
    say "Ready: Dudescord is not installed here; a run now installs it."
  fi
  say "Nothing was changed."
  say ""
  say "  address      $url"
  say "  ADDRESS      $ADDRESS"
  say "  PORT         $PORT"
  say "  TURN_PORT    $TURN_PORT"
  say "  ACME_PORT    $ACME_PORT"
  say "  EMAIL        $EMAIL"
  say "  updates      $UPDATE_CHANNEL channel of $UPDATE_REPO"
  say "  settings     $CONF"
  say ""
  say "These ports must be reachable from the internet (the provider's firewall or"
  say "security group, if there is one — the installer cannot open that one):"
  ports_summary
}

install_release() {
  local release bundle_arch dest ctl

  local part
  for part in RELEASE ARCH galene dudescordctl static/index.html; do
    [ -f "$UNPACKED/$part" ] || die "the bundle is incomplete: no $part"
  done
  release="$(head -n 1 "$UNPACKED/RELEASE")"
  valid_release "$release" || die "the bundle names its release strangely: refusing to install it"
  bundle_arch="$(head -n 1 "$UNPACKED/ARCH")"
  [ "$bundle_arch" = "$(machine_arch)" ] ||
    die "this bundle is for $bundle_arch and this machine is $(machine_arch)"

  resolve_settings

  step "Installing release $release to $DIR"
  id -u dudescord >/dev/null 2>&1 ||
    useradd --system --home-dir "$DIR/data" --shell /usr/sbin/nologin dudescord
  install -d -m 0755 -o root -g root "$DIR" "$DIR/releases"
  install -d -m 0750 -o dudescord -g dudescord "$DIR/data" "$DIR/groups"

  dest="$DIR/releases/$release"
  if [ ! -d "$dest" ]; then
    # copied beside its final place and renamed: a release directory is
    # either complete or absent
    rm -rf "$DIR/releases/.incoming"
    cp -R "$UNPACKED" "$DIR/releases/.incoming"
    chown -R root:root "$DIR/releases/.incoming"
    chmod -R u=rwX,go=rX "$DIR/releases/.incoming"
    chmod 0755 "$DIR/releases/.incoming/galene" "$DIR/releases/.incoming/dudescordctl"
    mv "$DIR/releases/.incoming" "$dest"
  fi
  ctl="$dest/dudescordctl"

  # server.json (root only) holds the admin password; data/ belongs to the
  # service user, so its files are created by that user and not by root.
  "$ctl" init --address "$ADDRESS" --port "$PORT"
  "$ctl" admin-config | runuser -u dudescord -- "$ctl" init-data

  render_conf | install_file "$CONF" 0644
  rm -f "$OLD_CONF"
  render_unit | install_file "$UNIT_DIR/dudescord.service" 0644
  render_cert_unit | install_file "$UNIT_DIR/dudescord-cert.service" 0644
  render_cert_timer | install_file "$UNIT_DIR/dudescord-cert.timer" 0644
  render_update_check_unit | install_file "$UNIT_DIR/dudescord-update-check.service" 0644
  render_update_check_timer | install_file "$UNIT_DIR/dudescord-update-check.timer" 0644
  render_update_path | install_file "$UNIT_DIR/dudescord-update.path" 0644
  render_update_unit | install_file "$UNIT_DIR/dudescord-update.service" 0644
  render_wrapper | install_file "$WRAPPER" 0755

  ln -sfn "$dest" "$DIR/current"
  systemctl daemon-reload

  open_firewall

  step "Getting the certificate for $ADDRESS from Let's Encrypt"
  if ! systemctl start dudescord-cert.service; then
    journalctl -u dudescord-cert.service -n 25 --no-pager -o cat >&2 || true
    die "no certificate yet, so the server was not started; the reason is in the lines above. Most often Let's Encrypt cannot reach http://$ADDRESS/ (TCP port 80) from the internet: open that port in the provider's firewall or security group, check the address, and run the installer again."
  fi
  systemctl enable --quiet --now dudescord-cert.timer

  step "Starting the server"
  systemctl enable --quiet dudescord.service
  systemctl restart dudescord.service
  if ! "$ctl" wait-healthy --seconds 40; then
    journalctl -u dudescord.service -n 30 --no-pager -o cat >&2 || true
    die "the server does not answer; its last log lines are above. Earlier releases, if any, are in $DIR/releases."
  fi
  prune_releases

  # ADR 0055: the media players the apps download (mpv, ffmpeg) come from
  # this server; a file that cannot be had now is fetched by the next update,
  # and the apps go to its publisher meanwhile
  step "Fetching the players the apps download from this server"
  "$ctl" tools --release "$dest" >/dev/null ||
    warn "not every player could be fetched (the reason is above); the apps download it from its publisher until the next update"

  # ADR 0039: the look for newer releases, and the owners' requests.  The
  # first look is now, so that the panel has something to say at once.
  systemctl enable --quiet --now dudescord-update-check.timer dudescord-update.path
  systemctl start --no-block dudescord-update-check.service || warn "the first look for a newer release did not start: dudescord update-check"

  # An empty server ends every run with a link to send; a server that has
  # accounts is only reported on.
  local link
  link="$("$ctl" first-invite)"
  say ""
  if [ -n "$link" ]; then
    say "Dudescord is running. Send this link to your friends: everyone who opens it"
    say "chooses a name and a password. It works for any number of people; a new link"
    say "lasts 7 days."
    say ""
    say "  $link"
  else
    say "Dudescord is updated and running."
  fi
  say ""
  # the report says so itself when something is not right — a test
  # certificate of --staging, for one; the install is done either way
  "$ctl" status || true
  say ""
  say "  dudescord invite            a new invite link"
  say "  dudescord users             who has an account"
  say "  dudescord owner <name>      make an account the owner: it gets invites and"
  say "                              accounts in the app's settings (\"Server\")"
  say "  dudescord status            is everything all right"
  say "  dudescord update-check      is there a newer release (UPDATE_CHANNEL)"
  say "  dudescord update            install the newest release"
  say ""
  say "Settings: $CONF — edit, then: dudescord apply"
  say "invite, users, owner and status answer in JSON with --json (update and apply"
  say "print text). The guide for agents: $DIR/current/AGENTS.md"
  say ""
  say "These ports must be reachable from the internet (the provider's firewall or"
  say "security group, if there is one):"
  ports_summary
}

# --- uninstall ---

uninstall() {
  [ "${EUID:-$(id -u)}" -eq 0 ] || die "run this as root"
  if [ -e "$DIR/current" ] && ! installed_by_us; then
    die "$DIR holds a Dudescord server that this installer did not install. Nothing was changed."
  fi
  if [ "$KEEP_DATA" -eq 0 ] && [ "$YES" -eq 0 ]; then
    if [ -t 0 ]; then
      local answer
      printf 'This removes the server with every account, the invites and the chat history.\nType "yes" to go on: '
      read -r answer
      [ "$answer" = yes ] || die "not removed"
    else
      die "this removes every account; say so with --yes, or keep them with --keep-data"
    fi
  fi
  if [ "$KEEP_DATA" -eq 1 ] && ! remember_applied_ports; then
    die "could not write the ports this server runs on into its settings file, which --keep-data keeps for the next install. See that the file in $DIR can be read and $DIR written, and run this again. Nothing was changed."
  fi
  systemctl disable --quiet --now dudescord-cert.timer dudescord-update-check.timer dudescord-update.path dudescord.service 2>/dev/null || true
  systemctl stop dudescord-cert.service dudescord-update-check.service dudescord-update.service 2>/dev/null || true
  rm -f "$UNIT_DIR/dudescord.service" "$UNIT_DIR/dudescord-cert.service" "$UNIT_DIR/dudescord-cert.timer" \
    "$UNIT_DIR/dudescord-update-check.service" "$UNIT_DIR/dudescord-update-check.timer" \
    "$UNIT_DIR/dudescord-update.path" "$UNIT_DIR/dudescord-update.service" "$WRAPPER"
  systemctl daemon-reload
  # a refused request leaves its unit marked failed; nothing of it outlives the units
  systemctl reset-failed 'dudescord*' 2>/dev/null || true
  if [ "$KEEP_DATA" -eq 1 ]; then
    rm -rf "$DIR/releases" "$DIR/current"
    say "Dudescord is removed. Accounts, settings and the certificate stay in $DIR;"
    say "the installer picks them up if you install again."
  else
    rm -rf "$DIR"
    ! id -u dudescord >/dev/null 2>&1 || userdel dudescord 2>/dev/null || warn "could not remove the user dudescord"
    say "Dudescord is removed."
  fi
  say "Firewall rules, if the installer added any, are still there (comment or port list: dudescord)."
}

main() {
  parse_args "$@"
  if [ "$MODE" = uninstall ]; then
    uninstall
    return
  fi
  check_machine
  if [ "$MODE" = check ]; then
    # the checks need no bundle: nothing is downloaded either
    check_only
    return
  fi
  if [ -z "$UNPACKED" ]; then
    fetch_and_hand_over "$@"
  fi
  [ -d "$UNPACKED" ] || die "--unpacked: $UNPACKED is not a directory"
  phase_two
}

# Whatever happens to the install, the download of phase 1 is removed.
phase_two() {
  own_download_dir
  trap remove_download_dir EXIT
  install_release
}

# Sourced by the tests for its functions; run otherwise.  Everything is inside
# functions and main is the last line, so a script cut short by a broken
# download does nothing.
if [ "${DUDESCORD_INSTALL_SOURCED:-}" != 1 ]; then
  main "$@"
fi
