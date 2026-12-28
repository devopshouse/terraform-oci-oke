set -euo pipefail

# NotAuthorizedOrNotFound does not separate "already removed" from "no permission", so the installed list decides.
installed=$(oci --connection-timeout 10 --read-timeout 60 ce cluster list-addons \
  --cluster-id '${cluster_id}' --region '${region}'%{ if oci_profile != "" } --profile '${oci_profile}'%{ endif } --all --query 'data[].name')

if ! printf '%s\n' "$installed" | grep -F '"${addon_name}"' >/dev/null; then
  echo "Addon ${addon_name} is not installed, nothing to remove"
  exit 0
fi

echo 'Removing ${addon_name} addon'
${disable_command} --region '${region}'%{ if oci_profile != "" } --profile '${oci_profile}'%{ endif }
${custom_commands}
