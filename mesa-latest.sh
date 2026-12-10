#!/usr/bin/env bash
#
# mesa-latest.sh - find the most recent mesa version published in a fixed set
# of archives, without downloading any packages.
#
# Sources checked:
#   * the Kisak PPAs (kisak-mesa and turtle), for each Ubuntu series listed
#   * the Ubuntu primary archive (Release pocket), for each listed series
#   * Debian experimental
#   * the published gaming-graphics-core26 snap (one line per channel for its
#     amd64 build; its snap version is the mesa version it bundles)
#
# Only package metadata is fetched (Launchpad, sources.debian.org and
# Snap Store APIs). Each source is listed with its most recent version and
# build time; there is no overall winner. Versions are compared with Debian
# version ordering (dpkg --compare-versions).
#
# Usage: mesa-latest.sh
#
# Environment overrides:
#   PACKAGE=mesa  UBUNTU_SERIES="stonking resolute noble"
#   DEBIAN_SUITE=experimental  SNAP=gaming-graphics-core26

set -u -o pipefail

PACKAGE=${PACKAGE:-mesa}
# Ubuntu series to check, space separated
read -r -a SERIES <<<"${UBUNTU_SERIES:-resolute}"
read -r -a DEBIAN_SUITES <<<"${DEBIAN_SUITES:-experimental sid}"
SNAP=${SNAP:-gaming-graphics-core26}

LP_API=https://api.launchpad.net/1.0
SRC_DEB_API=https://sources.debian.org/api/src
SNAP_API=https://api.snapcraft.io/v2/snaps/info

# "Name|Launchpad PPA url|snap track published from that PPA"
PPAS=(
  "Kisak-fresh|https://launchpad.net/~kisak/+archive/ubuntu/kisak-mesa|kisak-fresh"
  "Kisak-turtle|https://launchpad.net/~kisak/+archive/ubuntu/turtle|kisak-turtle"
)

# ---------------------------------------------------------------------------
# helpers
# ---------------------------------------------------------------------------

die() {
  echo "error: $*" >&2
  exit 1
}
warn() { echo "warning: $*" >&2; }

for tool in curl jq dpkg date; do
  command -v "$tool" >/dev/null 2>&1 || die "$tool is required but not installed"
done

fetch() { curl -fsSL --max-time 60 "$1" 2>/dev/null; }

# true (0) if $1 is strictly newer than $2 in Debian version ordering
is_newer() { dpkg --compare-versions "$1" gt "$2" 2>/dev/null; }

# list "version<TAB>built" lines from a Launchpad getPublishedSources
# collection, following pagination.  "built" is the date the source was
# created (built and uploaded), in UTC.
# $1 = archive API url, $2.. = extra query parameters
lp_versions() {
  local archive=$1
  shift
  local url="$archive?ws.op=getPublishedSources&source_name=$PACKAGE&exact_match=true&status=Published&order_by_date=true"
  local q page
  for q in "$@"; do url+="&$q"; done
  while [[ -n $url ]]; do
    page=$(fetch "$url") || return 1
    jq -r '.entries[]? | [.source_package_version,
          (.date_created // "" | sub("\\.[0-9]+\\+00:00$"; "") | gsub("T"; " "))] | @tsv' <<<"$page"
    url=$(jq -r '.next_collection_link // empty' <<<"$page")
  done | sort -u
}

# newest entry out of a list of "version<TAB>built" lines (empty -> nothing);
# prints the matching "version<TAB>built" line
newest() {
  local best='' line='' v built
  while IFS=$'\t' read -r v built; do
    [[ -n $v ]] || continue
    if [[ -z $best ]] || is_newer "$v" "$best"; then
      best=$v
      line="$v"$'\t'"$built"
    fi
  done
  [[ -n $best ]] && printf '%s\n' "$line"
}

# when a Debian source version was added to the archive: the Last-Modified
# time of its .dsc in the pool, in UTC ("YYYY-MM-DD HH:MM:SS")
deb_built() {
  local pkg=$1 ver=$2 dir
  if [[ $pkg == lib* ]]; then dir="${pkg:0:4}/$pkg"; else dir="${pkg:0:1}/$pkg"; fi
  curl -fsSLI --max-time 60 \
    "https://deb.debian.org/debian/pool/main/$dir/${pkg}_${ver}.dsc" 2>/dev/null |
    tr -d '\r' | awk 'tolower($1) == "last-modified:" {
      $1 = ""; print substr($0, 2); exit
    }' | {
    read -r d
    date -u -d "$d" '+%Y-%m-%d %H:%M:%S' 2>/dev/null
  }
}

# ---------------------------------------------------------------------------
# collect: "label<TAB>version<TAB>built" lines
# ---------------------------------------------------------------------------

results=$(mktemp)
trap 'rm -f "$results"' EXIT

# --- published snap channel metadata (amd64 only, no oibaf/default tracks) -----
# The snap's own version string is the mesa version it bundles.  "built" is
# the time the revision was created, in UTC.
snap_json=$(curl -fsSL --max-time 60 -H 'Snap-Device-Series: 16' "$SNAP_API/$SNAP" 2>/dev/null) ||
  warn "snap $SNAP: failed to query the Snap Store"

# "Snap <track>/<risk><TAB>version<TAB>built" lines for one track
snap_lines() {
  jq -r --arg t "$1" '."channel-map"[]? |
    select(.version != null and .channel.architecture == "amd64" and
           .channel.track != "oibaf-latest" and .channel.track != "latest" and .channel.track == $t) |
    ["Snap \(.channel.name)", .version,
     (.["created-at"] // "" | sub("\\.[0-9]+\\+00:00$"; "") | gsub("T"; " "))] | @tsv' <<<"$snap_json" |
    sort -u
}

# --- Ubuntu primary archive, one line per series -------------------------------
for series in "${SERIES[@]}"; do
  if versions=$(lp_versions "$LP_API/ubuntu/+archive/primary" "distro_series=$LP_API/ubuntu/$series" "pocket=Updates"); then
    best=$(newest <<<"$versions")
    [[ -n $best ]] && printf 'Ubuntu Archive (%s-updates)\t%s\n' "$series" "$best" >>"$results"
  else
    warn "Ubuntu $series: failed to query Launchpad"
  fi
done

# --- Debian experimental ----------------------------------------------------
for suite in "${DEBIAN_SUITES[@]}"; do
  if json=$(fetch "$SRC_DEB_API/$PACKAGE/"); then
    best=$(jq -r --arg s "$suite" \
      '.versions[]? | select(.suites[]? == $s) | .version + "\t"' <<<"$json" | newest)
    ver=${best%%$'\t'*}
    if [[ -n $ver ]]; then
      built=$(deb_built "$PACKAGE" "$ver")
      printf 'Debian %s\t%s\t%s\n' "$suite" "$ver" "${built:-unknown}" >>"$results"
    else
      warn "Debian $suite: no $PACKAGE version found"
    fi
  else
    warn "Debian $suite: failed to query sources.debian.org"
  fi
done

# --- PPAs, one line per series that has the package, then the snap channels
# --- published from that PPA ---------------------------------------------------
for ppa in "${PPAS[@]}"; do
  printf "\n" >>"$results"
  name=${ppa%%|*}
  rest=${ppa#*|}
  ref=${rest%%|*}
  track=${rest#*|}
  for series in "${SERIES[@]}"; do
    if versions=$(lp_versions "$LP_API/${ref#https://launchpad.net/}" "distro_series=$LP_API/ubuntu/$series"); then
      best=$(newest <<<"$versions")
      [[ -n $best ]] && printf 'PPA %s (%s)\t%s\n' "$name" "$series" "$best" >>"$results"
    else
      warn "PPA $name ($series): failed to query $ref"
    fi
  done
  if [[ -n $snap_json ]]; then
    if snaps=$(snap_lines "$track") && [[ -n $snaps ]]; then
      printf '%s\n' "$snaps" >>"$results"
    else
      warn "snap $SNAP: no amd64 channels on track $track"
    fi
  fi
done

# ---------------------------------------------------------------------------
# report
# ---------------------------------------------------------------------------

if [[ ! -s $results ]]; then
  die "no versions found for $PACKAGE in any archive"
fi

date -u

while IFS=$'\t' read -r label ver built; do
  if [ -n "$label" ]; then
    printf '%-36s %-16s %s\n' "$label:" "$ver" "${built:-unknown}"
  else
    printf "\n"
  fi
done <"$results"
