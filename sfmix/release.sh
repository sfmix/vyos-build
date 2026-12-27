#!/usr/bin/env bash
# Build SFMIX VyOS images from frozen inputs, archive them, and rebuild them later.
#
#   sfmix/release.sh <version>             build, archive and upload a release;
#                                          HEAD must carry an annotated tag of that name
#   sfmix/release.sh --dev                 test build of HEAD; no tag, no upload
#   sfmix/release.sh --rebuild <version>   rebuild from the archived inputs with networking
#                                          disabled, and compare the package lists
#   sfmix/release.sh --upload <version>    retry an upload that failed
#
# Environment:
#   SFMIX_RELEASE_DIR  local archive (default: ~/vyos-releases)
#   SFMIX_ARCHIVE      remote archive, host:/path (default: backup01's image store)
#   BUILDER_IMAGE      builder for new builds; rebuilds use the archived one
set -euo pipefail
umask 022

FLAVOR=sfmix_gw
# Test builds use this too. "development" would add vyos-1x-smoketest, which pulls container images
# from Docker Hub while it installs, so those builds can't be replayed offline.
BUILD_TYPE=release
BUILDER_IMAGE=${BUILDER_IMAGE:-vyos/vyos-build:rolling}
RELEASE_DIR=${SFMIX_RELEASE_DIR:-$HOME/vyos-releases}
ARCHIVE=${SFMIX_ARCHIVE:-backup01.scl04.sfmix.org:/srv/images/vyos}
ARCHIVE_HOST=${ARCHIVE%%:*}
ARCHIVE_PATH=${ARCHIVE#*:}
TOOLS=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
RSYNC=(rsync -rt --partial --chmod=D2770,F640)

die() { echo "error: $*" >&2; exit 1; }
say() { echo "==> $*"; }
field() { sed -n "s/^$1=//p" "$2/provenance.txt"; }

# build_image <mode> <work dir> <version> <build by>
# Expects $work/src (clone) and $work/inputs. Uses $builder_id and $geoip_month.
build_image() {
    local mode=$1 work=$2 version=$3 build_by=$4
    local network=() hook=$work/src/data/live-build-config/hooks/live/40-init-geoip-database.chroot

    # This upstream hook downloads whatever this month's database is, over https, which the
    # proxy can't see. Pin the month and send it through the proxy (which uses https upstream).
    sed -i -e "s|\$(date +%Y-%m)|$geoip_month|" -e 's|https://download.db-ip.com|http://download.db-ip.com|' "$hook"
    [ "$(grep -c 'http://download.db-ip.com' "$hook")" = 2 ] && grep -q "DATE_SUFFIX=$geoip_month" "$hook" \
        || die "the GeoIP hook changed upstream; update build_image() to match"

    if [ "$mode" = replay ]; then
        network=(--network none)
        # Archived Debian indexes expire after a week. Signatures are still checked.
        # live-build removes this file from the image again.
        mkdir -p "$work/src/data/live-build-config/apt"
        echo 'Acquire::Check-Valid-Until "false";' > "$work/src/data/live-build-config/apt/apt.conf"
    fi

    docker run --rm --privileged "${network[@]}" \
        --sysctl net.ipv6.conf.lo.disable_ipv6=0 \
        -v "$work/src:/vyos" -v "$work/inputs:/inputs" -v "$TOOLS:/sfmix:ro" -w /vyos \
        -e GOSU_UID="$(id -u)" -e GOSU_GID="$(id -g)" \
        "$builder_id" bash -c '
            set -e
            python3 /sfmix/input-proxy.py "$1" /inputs/http &
            for _ in $(seq 50); do (: < /dev/tcp/127.0.0.1/3142) 2>/dev/null && break; sleep 0.1; done
            shift
            sudo env http_proxy=http://127.0.0.1:3142 VYOS1X_REPO_URL=/inputs/vyos-1x.git "$@"
        ' _ "$mode" ./build-vyos-image --architecture amd64 \
            --vyos-mirror http://packages.vyos.net/repositories/rolling \
            --build-by "$build_by" --build-type "$BUILD_TYPE" --version "$version" "$FLAVOR" \
        2>&1 | tee "$work/build.log"

    [ -s "$work/src/build/vyos-$version-$FLAVOR-amd64.iso" ] || die "the build produced no ISO; see $work/build.log"
    # The hook only prints a message when a download fails, so check for it here.
    ! grep -q 'Failed to download GeoIP' "$work/build.log" || die "a GeoIP download failed"
}

# The build tree is owned by root, so empty it from inside a container.
remove_work() {
    docker run --rm --network none -v "$1:/work" --entrypoint find "$builder_id" /work -mindepth 1 -delete
    rmdir "$1"
}

upload() {
    local version=$1 staging="$ARCHIVE_PATH/.incoming-$1" builder
    builder=$(field builder_file "$RELEASE_DIR/$version")
    say "Uploading $version to $ARCHIVE"
    ssh "$ARCHIVE_HOST" "test ! -e '$ARCHIVE_PATH/$version' && mkdir -p '$staging' '$ARCHIVE_PATH/builders'" \
        || die "can't upload: $ARCHIVE/$version already exists, or the host is unreachable"
    "${RSYNC[@]}" --ignore-existing "$RELEASE_DIR/builders/$builder"{,.sha256} "$ARCHIVE/builders/"
    "${RSYNC[@]}" "$RELEASE_DIR/$version/" "$ARCHIVE_HOST:$staging/"
    # Publish under the real name only once the far side has verified every checksum.
    ssh "$ARCHIVE_HOST" "cd '$ARCHIVE_PATH/builders' && sha256sum --quiet -c '$builder.sha256' \
        && cd '$staging' && sha256sum --quiet -c SHA256SUMS && mv -nT '$staging' '$ARCHIVE_PATH/$version' && test ! -e '$staging'" \
        || die "upload verification failed; left in $staging, retry with: $0 --upload $version"
    say "Uploaded and verified: $ARCHIVE/$version"
}

new_build() {
    local version=$1 commit out work branch builder_file iso
    commit=$(git rev-parse HEAD)
    out=$RELEASE_DIR/$version
    work=$RELEASE_DIR/.work/$version
    [ ! -e "$out" ] && [ ! -e "$work" ] || die "$out or $work exists; version names must never be reused"
    mkdir -p "$work/inputs" "$RELEASE_DIR/builders"
    geoip_month=$(date -u +%Y-%m)

    # A clean clone keeps uncommitted files, old caches and stale helper checkouts out of the image.
    git clone --quiet --no-hardlinks . "$work/src"
    git -C "$work/src" checkout --quiet -B sfmix "$commit"
    branch=$(sed -n 's/^vyos_branch = "\(.*\)"/\1/p' data/defaults.toml)
    git clone --quiet --bare --depth 1 --branch "$branch" https://github.com/vyos/vyos-1x "$work/inputs/vyos-1x.git"

    docker pull --quiet "$BUILDER_IMAGE" >/dev/null
    builder_id=$(docker image inspect --format '{{.Id}}' "$BUILDER_IMAGE")
    builder_file=vyos-build-${builder_id:7:12}.tar.zst
    if [ ! -e "$RELEASE_DIR/builders/$builder_file.sha256" ]; then
        say "Saving builder image"
        docker save "$builder_id" | zstd -q -T8 -f -o "$RELEASE_DIR/builders/$builder_file"
        (cd "$RELEASE_DIR/builders" && sha256sum "$builder_file" > "$builder_file.sha256")
    fi

    say "Building $version from $commit"
    build_image record "$work" "$version" "$(git config user.email)"

    mkdir "$work/out"
    iso=vyos-$version-$FLAVOR-amd64.iso
    cp "$work/src/build/$iso" "$work/src/build/manifest.json" "$work/build.log" "$work/out/"
    cp "$work/src/build/${iso%.iso}".{cdx,spdx}.json "$work/out/"
    cp "$work/src/build/binary/live/filesystem.packages" "$work/out/packages.txt"
    tar -C "$work" -cf "$work/out/inputs.tar" inputs
    cat > "$work/out/provenance.txt" <<META
version=$version
build_by=$(git config user.email)
vyos_build_commit=$commit
upstream_base=$(git merge-base HEAD origin/rolling)
vyos_1x_commit=$(git -C "$work/inputs/vyos-1x.git" rev-parse HEAD)
builder_id=$builder_id
builder_digest=$(docker image inspect --format '{{index .RepoDigests 0}}' "$BUILDER_IMAGE")
builder_file=$builder_file
geoip_month=$geoip_month
built_utc=$(date -u +%FT%TZ)
META
    (cd "$work/out" && sha256sum -- * > SHA256SUMS)
    mv -T "$work/out" "$out"
    remove_work "$work"
    say "Archived in $out"
}

rebuild() {
    local version=$1 out=$RELEASE_DIR/$1 work=$RELEASE_DIR/.work/rebuild-$1 builder_file commit
    [ ! -e "$work" ] || die "$work exists from an earlier attempt"
    if [ ! -d "$out" ]; then
        say "Fetching $version from $ARCHIVE"
        mkdir -p "$RELEASE_DIR/builders"
        rsync -rt --partial "$ARCHIVE/$version/" "$out/"
    fi
    (cd "$out" && sha256sum --quiet -c SHA256SUMS) || die "$out is damaged"

    commit=$(field vyos_build_commit "$out")
    git cat-file -e "$commit^{commit}" || die "commit $commit is not in this clone; fetch the '$version' tag"
    builder_id=$(field builder_id "$out")
    geoip_month=$(field geoip_month "$out")
    if ! docker image inspect "$builder_id" >/dev/null 2>&1; then
        builder_file=$(field builder_file "$out")
        [ -e "$RELEASE_DIR/builders/$builder_file.sha256" ] \
            || rsync -t --partial "$ARCHIVE/builders/$builder_file"{,.sha256} "$RELEASE_DIR/builders/"
        (cd "$RELEASE_DIR/builders" && sha256sum --quiet -c "$builder_file.sha256") || die "builder image is damaged"
        zstd -qdc "$RELEASE_DIR/builders/$builder_file" | docker load
    fi

    mkdir -p "$work"
    tar -C "$work" -xf "$out/inputs.tar"
    git clone --quiet --no-hardlinks . "$work/src"
    git -C "$work/src" checkout --quiet -B sfmix "$commit"

    say "Rebuilding $version with networking disabled"
    build_image replay "$work" "$version" "$(field build_by "$out")"

    diff -u "$out/packages.txt" "$work/src/build/binary/live/filesystem.packages" \
        || die "package lists differ; build tree kept in $work"
    say "Rebuilt: all $(wc -l < "$out/packages.txt") packages match"
    cp "$work/src/build/vyos-$version-$FLAVOR-amd64.iso" "$RELEASE_DIR/rebuilt-$version.iso"
    remove_work "$work"
    say "ISO: $RELEASE_DIR/rebuilt-$version.iso"
}

cd "$(git -C "$TOOLS" rev-parse --show-toplevel)"

case "${1:-}:$#" in
    --rebuild:2) rebuild "$2" ;;
    --upload:2)  upload "$2" ;;
    --*:1|[!-]*:1)
        [ -z "$(git status --porcelain --untracked-files=no)" ] || die "tracked files are modified; commit first"
        if [ "$1" = --dev ]; then
            new_build "999.$(date -u +%Y%m%d%H%M)"
        elif [ "${1#-}" != "$1" ]; then
            die "unknown option $1"
        else
            [[ $1 =~ ^[A-Za-z0-9._-]+$ ]] || die "bad version name"
            git ls-files --error-unmatch sfmix/release.sh sfmix/input-proxy.py >/dev/null || die "commit the release tools first"
            [ "$(git cat-file -t "refs/tags/$1" 2>/dev/null)" = tag ] || die "no annotated tag '$1'"
            [ "$(git rev-parse "refs/tags/$1^{commit}")" = "$(git rev-parse HEAD)" ] || die "tag '$1' is not HEAD"
            new_build "$1"
            upload "$1"
        fi ;;
    *) sed -n '2,15s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"; exit 2 ;;
esac
