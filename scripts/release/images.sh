#!/usr/bin/env bash
# Run from the repository root. Only publish needs registry access.
set -euo pipefail
: "${REVISION:?set REVISION to the Git commit}"
registry=ghcr.io/tinyrack-net
bake=(docker buildx bake -f deploy/images.hcl)
plan=$("${bake[@]}" --print)
mapfile -t images < <(jq -r '.target | keys[]' <<<"$plan")
[[ ${images[*]} == "browser sandbox server" ]]

case ${1:-} in
  build)
    arch=${2:?expected amd64 or arm64}
    [[ $arch == amd64 || $arch == arm64 ]]
    test -s out/web/index.html
    "${bake[@]}" --load --provenance=false
    tags=()
    for image in "${images[@]}"; do
      local_tag="unum-$image:$REVISION"
      [[ $(docker image inspect --format '{{.Os}}/{{.Architecture}}' "$local_tag") == "linux/$arch" ]]
      if [[ $image == browser ]]; then
        docker run --rm --network none --entrypoint chromium "$local_tag" --version
      else
        docker run --rm --network none "$local_tag" --version
      fi
      tag="$registry/unum-$image:sha-$REVISION-$arch"
      docker tag "$local_tag" "$tag"
      tags+=("$tag")
    done
    if [[ ${EXPORT_IMAGES:-false} == true && ${GITHUB_REF:-} == refs/heads/main ]]; then
      docker save "${tags[@]}" | zstd -T2 -3 -o "out/images-$arch.tar.zst"
    fi
    ;;
  publish)
    [[ $REVISION =~ ^[a-f0-9]{40}$ ]]
    for arch in amd64 arm64; do
      zstd -dc "out/images-$arch.tar.zst" | docker load
      for image in "${images[@]}"; do
        tag="$registry/unum-$image:sha-$REVISION-$arch"
        [[ $(docker image inspect --format '{{.Architecture}}' "$tag") == "$arch" ]]
        docker push "$tag"
      done
    done
    for image in "${images[@]}"; do
      tag="$registry/unum-$image:sha-$REVISION"
      docker buildx imagetools create --tag "$tag" "$tag-amd64" "$tag-arm64"
      docker buildx imagetools inspect --raw "$tag" | jq -e '
        [.manifests[].platform | .os + "/" + .architecture] | sort == ["linux/amd64", "linux/arm64"]'
      echo "- \`$tag\` (linux/amd64, linux/arm64)" >> "${GITHUB_STEP_SUMMARY:-/dev/stdout}"
    done
    ;;
  *) echo 'Usage: images.sh build {amd64|arm64} | publish' >&2; exit 2 ;;
esac
