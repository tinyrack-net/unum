# Shared by the disposable Compose runners. Keep fd 8 open while using NET.
reserve_network() {
  local i n start=$RANDOM
  for ((i=0; i<254; i++)); do
    n=$((1+(start+i)%254))
    exec 8>"/tmp/unum-$UID-net-$n.lock"
    flock -n 8 || continue
    export NET=10.241.$n
    # KEEP or a crashed run may still own a Docker network.
    if docker network ls --format '{{.ID}}' | xargs -r docker network inspect --format '{{range .IPAM.Config}}{{.Subnet}}{{end}}' 2>/dev/null | grep -Fq "$NET."; then continue; fi
    return 0
  done
  echo 'No free test network' >&2
  return 1
}
