#!/usr/bin/env bash
# Workbench migration. Run on the target host as the instance user, never
# forward password material to the GUI, argv, stdout or a temporary JSON file.
set -euo pipefail
set +x
umask 077
binary=$1 config=$2 engine=$3 app=$4 installation=$5 profile=$6 server=$7 sni=$8 password=$9 rules_file=${10}
[[ -f "$password" && ! -L "$password" && -O "$password" && $(stat -c %a "$password") == 600 ]]
wb() { "$binary" --workbench-application-variables "$config" "$engine"; }
request() {
  jq -c --arg app "$app" --arg inst "$installation" \
    '{app_id:$app,installation_id:$inst,include_import_status:true,change:.}' | wb
}
catalog=$(printf '%s\n' '{"action":"profile_network_list"}' | request)
jq -e '.catalog.templates.hy2 != null and .catalog.network_rules == ""' <<<"$catalog" >/dev/null
rev=$(jq -er '.catalog.network_revision' <<<"$catalog")
rules=$(cat "$rules_file")
[[ -n "$rules" ]]
rev=$(jq -cn --arg id "$profile" --arg server "$server" --arg sni "$sni" \
    --arg rev "$rev" --rawfile password "$password" \
    '{action:"profile_network_create",expected:$rev,name:$id,profile:{type:"hy2",name:$id,
      values:{server:$server,sni:$sni,password:($password|sub("[\\r\\n]+$";""))}}}' |
    request | jq -er '.catalog.network_revision | select(length == 64)')
jq -cn --arg rev "$rev" --arg rules "$rules" '{action:"profile_network_save",expected:$rev,value:$rules}' |
    request | jq -e --arg rules "$rules" 'select(.catalog.network_rules==$rules) | .catalog | {profiles,network_rules}'
