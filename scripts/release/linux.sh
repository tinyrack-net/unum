#!/usr/bin/env bash
# Package the same Flutter bundle as a Debian package and a type 2 AppImage.
set -euo pipefail
case $1 in
  amd64) cpu=x64; asset=657374641; digest=617aa77314d57c8b8e4fae9c3f0b35af7b30d5529cb69e98f64f92510ed98a46 ;;
  arm64) cpu=arm64; asset=657373827; digest=9a72a744d221576c9347ec074243acc5c3c7568896b12714e0e82e9f0bf47900 ;;
  *) exit 2 ;;
esac
bundle=app/build/linux/$cpu/release/bundle
python3 native/browser/bundle.py "linux-$1" "$bundle"
python3 scripts/release/desktop.py verify "linux-$1" "$bundle"
test -x "$bundle/unum"
# Do not silently ship a release with only the native form fallback.
readelf -d "$bundle/unum" | grep -F 'libwebkit2gtk-4.1.so.0' >/dev/null
mkdir -p out/desktop
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
app=$work/AppDir
deb=$work/deb
mkdir -p "$app" "$deb/DEBIAN" "$deb/opt" "$deb/usr/bin" "$deb/usr/share/applications" "$deb/usr/share/icons/hicolor/512x512/apps"
cp -a "$bundle" "$deb/opt/unum"
# The staged Flutter bundle may inherit a private build umask. Both archives
# are root-owned and must be readable/traversable by the installing user.
chmod -R a+rX "$deb/opt/unum"
ln -s /opt/unum/unum "$deb/usr/bin/unum"
cp app/assets/icons/app.png "$app/unum.png"
ln -s unum.png "$app/.DirIcon"
cat > "$app/unum.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=Unum
Exec=unum
Icon=unum
Categories=Utility;
Terminal=false
EOF
cp "$app/unum.desktop" "$deb/usr/share/applications/"
cp "$app/unum.png" "$deb/usr/share/icons/hicolor/512x512/apps/"
cat > "$deb/DEBIAN/control" <<EOF
Package: unum
Version: ${VERSION/-/~}
Architecture: $1
Maintainer: Tinyrack
Depends: libwebkit2gtk-4.1-0 (>= 2.38), libmpv2, libepoxy0, libgtk-3-0t64, libxi6, libx11-6, libstdc++6, libglib2.0-0t64, libnss3, libgbm1, libasound2t64, libcups2t64, libxss1
Description: Unum personal AI assistant with optional local execution environment
EOF
base=out/desktop/unum-$VERSION-linux-$1
dpkg-deb --root-owner-group --build "$deb" "$base.deb"
dpkg-deb -x "$base.deb" "$work/check"
python3 scripts/release/desktop.py verify "linux-$1" "$work/check/opt/unum"
cp -a "$deb/opt/unum" "$app/usr"
ln -s usr/unum "$app/AppRun"
gh api "repos/AppImage/type2-runtime/releases/assets/$asset" -H 'Accept: application/octet-stream' > "$base.AppImage"
echo "$digest  $base.AppImage" | sha256sum -c -
mksquashfs "$app" "$work/app.squashfs" -noappend -all-root -quiet -no-progress
cat "$work/app.squashfs" >> "$base.AppImage"
chmod +x "$base.AppImage"
image=$(realpath "$base.AppImage")
(cd "$work" && "$image" --appimage-extract >/dev/null)
python3 scripts/release/desktop.py verify "linux-$1" "$work/squashfs-root/usr"
test -x "$work/squashfs-root/AppRun"
