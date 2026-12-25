#!/usr/bin/env bash
# Reconcile declarative arr-stack settings through the app APIs.
#
# Runs inside a pods/exec-capable Job (bitnami/kubectl); the actual API calls
# and JSON transforms run inside the arr-stack containers, which already have
# curl, jq, and their own API-key environment variables.
set -euo pipefail

NS=apps
SPLIT_NS=apps-privileged
APP=deploy/arr-stack

log() { printf '%s\n' "$*"; }

wait_for_arr_stack() {
  local i=0 pod ready
  while [ "$i" -lt 60 ]; do
    pod="$(kubectl -n "$NS" get pods -l app=arr-stack \
      -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null | head -n1 || true)"
    if [ -n "$pod" ]; then
      ready="$(kubectl -n "$NS" get "pod/$pod" \
        -o jsonpath='{range .status.containerStatuses[*]}{.ready}{"\n"}{end}' 2>/dev/null || true)"
      if [ -n "$ready" ] && ! printf '%s\n' "$ready" | grep -qx 'false'; then
        return 0
      fi
    fi
    i=$((i + 1))
    sleep 2
  done
  log "arr-stack pod did not become ready" >&2
  return 1
}

wait_for_arr_stack

# ---------------------------------------------------------------- Prowlarr ---
kubectl -n "$NS" exec -i "$APP" -c prowlarr -- sh -s <<'EOF'
set -eu
H="X-Api-Key: $PROWLARR__AUTH__APIKEY"
API=http://localhost:9696/api/v1
same_json() {
  jq -S . "$1" > /tmp/a.json
  jq -S . "$2" > /tmp/b.json
  cmp -s /tmp/a.json /tmp/b.json
}

# Sync profile: all synced torrent indexers require at least 10 seeders.
curl -fsS -H "$H" "$API/appprofile/1" > /tmp/appprofile.json
jq '.minimumSeeders = 10' /tmp/appprofile.json > /tmp/appprofile.new.json
if ! same_json /tmp/appprofile.json /tmp/appprofile.new.json; then
  curl -fsS -o /dev/null -H "$H" -H 'Content-Type: application/json' \
    -X PUT --data @/tmp/appprofile.new.json "$API/appprofile/1"
  echo "prowlarr: updated app profile minimumSeeders=10"
fi

# 1337x and Magnet Cat cannot pass Cloudflare with FlareSolverr; remove them so
# full sync also removes them from Sonarr/Radarr.
for id in $(curl -fsS -H "$H" "$API/indexer" | jq -r '
    .[] | select(.name == "1337x" or .name == "Magnet Cat") | .id'); do
  name="$(curl -fsS -H "$H" "$API/indexer/$id" | jq -r .name)"
  curl -fsS -o /dev/null -H "$H" -X DELETE "$API/indexer/$id"
  echo "prowlarr: deleted unsupported indexer $name"
done

# Keep indexer priorities and proxy tags in the desired shape. Indexer priority
# is a tiebreaker ahead of seeders in *arr, so all indexers use the same value.
# TorrentDownload stays off FlareSolverr (its search endpoint times out).
for id in $(curl -fsS -H "$H" "$API/indexer" | jq -r '.[].id'); do
  curl -fsS -H "$H" "$API/indexer/$id" > /tmp/indexer.json
  jq '
    .priority = 25
    | .tags = []
    | .enable = true
  ' /tmp/indexer.json > /tmp/indexer.new.json
  if ! same_json /tmp/indexer.json /tmp/indexer.new.json; then
    curl -fsS -o /dev/null -H "$H" -H 'Content-Type: application/json' \
      -X PUT --data @/tmp/indexer.new.json "$API/indexer/$id"
    echo "prowlarr: updated indexer $(jq -r .name /tmp/indexer.new.json)"
  fi
done

# Push sync-profile/indexer settings to Sonarr and Radarr.
resp="$(curl -fsS -H "$H" -H 'Content-Type: application/json' \
  -X POST -d '{"name":"ApplicationIndexerSync","forceSync":true}' "$API/command")"
cmd_id="$(printf '%s' "$resp" | jq -r '.id // empty')"
if [ -n "$cmd_id" ]; then
  i=0
  while [ "$i" -lt 30 ]; do
    status="$(curl -fsS -H "$H" "$API/command/$cmd_id" | jq -r '.status // empty')"
    case "$status" in
      completed) break ;;
      failed|aborted|cancelled) echo "prowlarr: app indexer sync $status" >&2; exit 1 ;;
    esac
    sleep 1
    i=$((i + 1))
  done
fi
echo "prowlarr: reconciled"
EOF

# ------------------------------------------------------------------ Radarr ---
kubectl -n "$NS" exec -i "$APP" -c radarr -- sh -s <<'EOF'
set -eu
H="X-Api-Key: $RADARR__AUTH__APIKEY"
API=http://localhost:7878/api/v3
PROFILE_ID=6
same_json() {
  jq -S . "$1" > /tmp/a.json
  jq -S . "$2" > /tmp/b.json
  cmp -s /tmp/a.json /tmp/b.json
}

# qBittorrent lives in apps-privileged; keep the persisted client pointed there.
curl -fsS -H "$H" "$API/downloadclient" > /tmp/dcs.json
for id in $(jq -r '.[] | select(.implementation == "QBittorrent") | .id' /tmp/dcs.json); do
  jq --argjson id "$id" '.[] | select(.id == $id)' /tmp/dcs.json > /tmp/dc.json
  jq '
    (.fields[] | select(.name == "host") | .value) = "qbittorrent.apps-privileged.svc.cluster.local"
    | (.fields[] | select(.name == "port") | .value) = 8080
  ' /tmp/dc.json > /tmp/dc.new.json
  if ! same_json /tmp/dc.json /tmp/dc.new.json; then
    curl -fsS -o /dev/null -H "$H" -H 'Content-Type: application/json' \
      -X PUT --data @/tmp/dc.new.json "$API/downloadclient/$id?forceSave=true"
    echo "radarr: updated qBittorrent download client host"
  fi
done

# Belt-and-suspenders rejection for CAM/screener releases whose titles carry
# cam-like tokens that a parser might otherwise treat as another quality.
curl -fsS -H "$H" "$API/customformat" > /tmp/cfs.json
if ! jq -e '.[] | select(.name == "CAM-like reject")' /tmp/cfs.json >/dev/null; then
  jq -n --arg re '(?i)(?:\b(?:HD-?CAM(?:Rip)?|HQCAM|CAMRIP|NEWCAM|TELESYNC|HD-?TS|TELECINE|HD-?TC|DVDSCR(?:EENER)?|WORKPRINT)\b|\bCAM\b(?=[ ._-](?:x264|x265|h264|h265|hevc|avc|2160p|1080p|720p|480p|aac|ac3|eac3|dts|ddp|bluray|web)))' '{
    name: "CAM-like reject",
    includeCustomFormatWhenRenaming: false,
    specifications: [{
      name: "CAM-like",
      implementation: "ReleaseTitleSpecification",
      negate: false,
      required: false,
      fields: [{name: "value", value: $re}]
    }]
  }' > /tmp/cf.new.json
  curl -fsS -o /dev/null -H "$H" -H 'Content-Type: application/json' \
    -X POST --data @/tmp/cf.new.json "$API/customformat"
  echo "radarr: created CAM-like reject custom format"
  curl -fsS -H "$H" "$API/customformat" > /tmp/cfs.json
fi

curl -fsS -H "$H" "$API/qualityprofile/$PROFILE_ID" > /tmp/profile.json
jq --slurpfile cfs /tmp/cfs.json '
. as $p
| ([ $p.items[] | if .quality then .quality else .items[].quality end ]
   | map({key: .name, value: .}) | from_entries) as $q
| def qi($name; $allowed): {quality: $q[$name], items: [], allowed: $allowed};
  def grp($id; $name; $allowed; $names): {
    id: $id, name: $name, allowed: $allowed,
    items: [$names[] | {quality: $q[.], items: [], allowed: $allowed}]
  };
  .items = [
    qi("Unknown"; false),
    qi("WORKPRINT"; false),
    qi("CAM"; false),
    qi("TELESYNC"; false),
    qi("TELECINE"; false),
    qi("REGIONAL"; false),
    qi("DVDSCR"; false),
    qi("Remux-1080p"; false),
    qi("HDTV-2160p"; false),
    grp(1003; "WEB 2160p"; false; ["WEBDL-2160p","WEBRip-2160p"]),
    qi("Bluray-2160p"; false),
    qi("Remux-2160p"; false),
    qi("BR-DISK"; false),
    qi("Raw-HD"; false),
    qi("SDTV"; true),
    qi("DVD"; true),
    qi("DVD-R"; true),
    grp(1000; "WEB 480p"; true; ["WEBDL-480p","WEBRip-480p"]),
    qi("Bluray-480p"; true),
    qi("Bluray-576p"; true),
    qi("HDTV-720p"; true),
    qi("Bluray-720p"; true),
    qi("HDTV-1080p"; true),
    qi("Bluray-1080p"; true),
    grp(1004; "WEB 720p/1080p"; true;
        ["WEBDL-720p","WEBRip-720p","WEBDL-1080p","WEBRip-1080p"])
  ]
| ($cfs[0][] | select(.name == "CAM-like reject")) as $camcf
| .formatItems = ([ (.formatItems // [])[] | select(.format != $camcf.id) ] + [{format: $camcf.id, name: $camcf.name, score: -10000}])
| .upgradeAllowed = true
| .cutoff = 1004
| .minFormatScore = 0
| .cutoffFormatScore = 0
' /tmp/profile.json > /tmp/profile.new.json
if ! same_json /tmp/profile.json /tmp/profile.new.json; then
  curl -fsS -o /dev/null -H "$H" -H 'Content-Type: application/json' \
    -X PUT --data @/tmp/profile.new.json "$API/qualityprofile/$PROFILE_ID"
  echo "radarr: updated quality profile $PROFILE_ID"
fi

# Size limits are per-minute so they scale with movie/episode runtime.
curl -fsS -H "$H" "$API/qualitydefinition" > /tmp/qd.json
jq 'map(
  if (.quality.name | test("^(HDTV-720p|WEBDL-720p|WEBRip-720p|Bluray-720p)$")) then
    .maxSize = 40 | .preferredSize = 25
  elif (.quality.name | test("^(HDTV-1080p|WEBDL-1080p|WEBRip-1080p|Bluray-1080p)$")) then
    .maxSize = 60 | .preferredSize = 35
  elif (.quality.name | test("^(SDTV|DVD|DVD-R|WEBDL-480p|WEBRip-480p|Bluray-480p|Bluray-576p)$")) then
    .maxSize = 25 | .preferredSize = 12
  else . end
)' /tmp/qd.json > /tmp/qd.new.json
for id in $(jq -r --slurpfile new /tmp/qd.new.json \
    '.[] | select(. as $o | ($new[0][] | select(.id == $o.id)) as $n | $o != $n) | .id' /tmp/qd.json); do
  jq --argjson id "$id" '.[] | select(.id == $id)' /tmp/qd.new.json > /tmp/qd.item.json
  curl -fsS -o /dev/null -H "$H" -H 'Content-Type: application/json' \
    -X PUT --data @/tmp/qd.item.json "$API/qualitydefinition/$id"
  echo "radarr: updated quality definition $id"
done
echo "radarr: reconciled"
EOF

# ------------------------------------------------------------------ Sonarr ---
kubectl -n "$NS" exec -i "$APP" -c sonarr -- sh -s <<'EOF'
set -eu
H="X-Api-Key: $SONARR__AUTH__APIKEY"
API=http://localhost:8989/api/v3
PROFILE_ID=6
same_json() {
  jq -S . "$1" > /tmp/a.json
  jq -S . "$2" > /tmp/b.json
  cmp -s /tmp/a.json /tmp/b.json
}

# qBittorrent lives in apps-privileged; keep the persisted client pointed there.
curl -fsS -H "$H" "$API/downloadclient" > /tmp/dcs.json
for id in $(jq -r '.[] | select(.implementation == "QBittorrent") | .id' /tmp/dcs.json); do
  jq --argjson id "$id" '.[] | select(.id == $id)' /tmp/dcs.json > /tmp/dc.json
  jq '
    (.fields[] | select(.name == "host") | .value) = "qbittorrent.apps-privileged.svc.cluster.local"
    | (.fields[] | select(.name == "port") | .value) = 8080
  ' /tmp/dc.json > /tmp/dc.new.json
  if ! same_json /tmp/dc.json /tmp/dc.new.json; then
    curl -fsS -o /dev/null -H "$H" -H 'Content-Type: application/json' \
      -X PUT --data @/tmp/dc.new.json "$API/downloadclient/$id?forceSave=true"
    echo "sonarr: updated qBittorrent download client host"
  fi
done

# Sonarr has no CAM/TS/TC quality types; reject cam-like titles explicitly.
curl -fsS -H "$H" "$API/customformat" > /tmp/cfs.json
if ! jq -e '.[] | select(.name == "CAM-like reject")' /tmp/cfs.json >/dev/null; then
  jq -n --arg re '(?i)(?:\b(?:HD-?CAM(?:Rip)?|HQCAM|CAMRIP|NEWCAM|TELESYNC|HD-?TS|TELECINE|HD-?TC|DVDSCR(?:EENER)?|WORKPRINT)\b|\bCAM\b(?=[ ._-](?:x264|x265|h264|h265|hevc|avc|2160p|1080p|720p|480p|aac|ac3|eac3|dts|ddp|bluray|web)))' '{
    name: "CAM-like reject",
    includeCustomFormatWhenRenaming: false,
    specifications: [{
      name: "CAM-like",
      implementation: "ReleaseTitleSpecification",
      negate: false,
      required: false,
      fields: [{name: "value", value: $re}]
    }]
  }' > /tmp/cf.new.json
  curl -fsS -o /dev/null -H "$H" -H 'Content-Type: application/json' \
    -X POST --data @/tmp/cf.new.json "$API/customformat"
  echo "sonarr: created CAM-like reject custom format"
  curl -fsS -H "$H" "$API/customformat" > /tmp/cfs.json
fi

curl -fsS -H "$H" "$API/qualityprofile/$PROFILE_ID" > /tmp/profile.json
jq --slurpfile cfs /tmp/cfs.json '
. as $p
| ([ $p.items[] | if .quality then .quality else .items[].quality end ]
   | map({key: .name, value: .}) | from_entries) as $q
| def qi($name; $allowed): {quality: $q[$name], items: [], allowed: $allowed};
  def grp($id; $name; $allowed; $names): {
    id: $id, name: $name, allowed: $allowed,
    items: [$names[] | {quality: $q[.], items: [], allowed: $allowed}]
  };
  .items = [
    qi("Unknown"; false),
    qi("Raw-HD"; false),
    qi("Bluray-1080p Remux"; false),
    qi("HDTV-2160p"; false),
    grp(1003; "WEB 2160p"; false; ["WEBRip-2160p","WEBDL-2160p"]),
    qi("Bluray-2160p"; false),
    qi("Bluray-2160p Remux"; false),
    qi("SDTV"; true),
    qi("DVD"; true),
    grp(1000; "WEB 480p"; true; ["WEBRip-480p","WEBDL-480p"]),
    qi("Bluray-480p"; true),
    qi("Bluray-576p"; true),
    qi("HDTV-720p"; true),
    qi("Bluray-720p"; true),
    qi("HDTV-1080p"; true),
    qi("Bluray-1080p"; true),
    grp(1004; "WEB 720p/1080p"; true;
        ["WEBRip-720p","WEBDL-720p","WEBRip-1080p","WEBDL-1080p"])
  ]
| ($cfs[0][] | select(.name == "CAM-like reject")) as $camcf
| .formatItems = ([ (.formatItems // [])[] | select(.format != $camcf.id) ] + [{format: $camcf.id, name: $camcf.name, score: -10000}])
| .upgradeAllowed = true
| .cutoff = 1004
| .minFormatScore = 0
| .cutoffFormatScore = 0
' /tmp/profile.json > /tmp/profile.new.json
if ! same_json /tmp/profile.json /tmp/profile.new.json; then
  curl -fsS -o /dev/null -H "$H" -H 'Content-Type: application/json' \
    -X PUT --data @/tmp/profile.new.json "$API/qualityprofile/$PROFILE_ID"
  echo "sonarr: updated quality profile $PROFILE_ID"
fi

# Size limits are per-minute so they scale with movie/episode runtime.
curl -fsS -H "$H" "$API/qualitydefinition" > /tmp/qd.json
jq 'map(
  if (.quality.name | test("^(HDTV-720p|WEBDL-720p|WEBRip-720p|Bluray-720p)$")) then
    .maxSize = 40 | .preferredSize = 25
  elif (.quality.name | test("^(HDTV-1080p|WEBDL-1080p|WEBRip-1080p|Bluray-1080p)$")) then
    .maxSize = 60 | .preferredSize = 35
  elif (.quality.name | test("^(SDTV|DVD|DVD-R|WEBDL-480p|WEBRip-480p|Bluray-480p|Bluray-576p)$")) then
    .maxSize = 25 | .preferredSize = 12
  else . end
)' /tmp/qd.json > /tmp/qd.new.json
for id in $(jq -r --slurpfile new /tmp/qd.new.json \
    '.[] | select(. as $o | ($new[0][] | select(.id == $o.id)) as $n | $o != $n) | .id' /tmp/qd.json); do
  jq --argjson id "$id" '.[] | select(.id == $id)' /tmp/qd.new.json > /tmp/qd.item.json
  curl -fsS -o /dev/null -H "$H" -H 'Content-Type: application/json' \
    -X PUT --data @/tmp/qd.item.json "$API/qualitydefinition/$id"
  echo "sonarr: updated quality definition $id"
done
echo "sonarr: reconciled"
EOF

# -------------------------------------------------------------- qBittorrent ---
kubectl -n "$SPLIT_NS" exec -i deploy/qbittorrent -c qbittorrent -- sh -s <<'EOF'
set -eu
BASE=http://localhost:8080/api/v2
curl -fsS -o /dev/null -c /tmp/qbt.cookie -X POST \
  -d 'username=admin&password=adminadmin' "$BASE/auth/login"
act="$(curl -fsS -b /tmp/qbt.cookie "$BASE/app/preferences" | jq -r '.max_ratio_act')"
if [ "$act" != "0" ]; then
  curl -fsS -o /dev/null -b /tmp/qbt.cookie \
    --data-urlencode 'json={"max_ratio_act":0}' "$BASE/app/setPreferences"
  echo "qbittorrent: set share-ratio limit action to pause"
fi
curl -fsS -o /dev/null -b /tmp/qbt.cookie -X POST "$BASE/auth/logout" || true
echo "qbittorrent: reconciled"
EOF

log "arr-config-sync: complete"
