#!/usr/bin/env bash
set -euo pipefail

# Usage: scripts/build_app.sh <binary_path> <game_dir> <out_app_path> [--standalone]
BIN_PATH="$1"
GAME_DIR="$2"
APP_PATH="$3"
STANDALONE="${4:-}"

CONTENTS="$APP_PATH/Contents"
MACOS_DIR="$CONTENTS/MacOS"
FW_DIR="$CONTENTS/Frameworks"
RES_DIR="$CONTENTS/Resources"

echo "[app] Packaging $APP_PATH ..."
rm -rf "$APP_PATH"
mkdir -p "$MACOS_DIR" "$FW_DIR" "$RES_DIR"

# 1. Copy native ARM64 executable
EXE_DST="$MACOS_DIR/SantaClausInTrouble"
cp "$BIN_PATH" "$EXE_DST"
chmod +x "$EXE_DST"

# 2. Bundle libSDL2 (and libSDL3 if sdl2-compat is installed) so the .app has zero Homebrew dependency
SDL2_ORIG=$(otool -L "$EXE_DST" | awk '/libSDL2/ {print $1; exit}')
if [ -n "$SDL2_ORIG" ] && [ -f "$SDL2_ORIG" ]; then
    SDL2_BASE=$(basename "$SDL2_ORIG")
    cp -L "$SDL2_ORIG" "$FW_DIR/$SDL2_BASE"
    chmod u+w "$FW_DIR/$SDL2_BASE"
    install_name_tool -id "@executable_path/../Frameworks/$SDL2_BASE" "$FW_DIR/$SDL2_BASE"
    install_name_tool -change "$SDL2_ORIG" "@executable_path/../Frameworks/$SDL2_BASE" "$EXE_DST"
    echo "[app] Bundled $SDL2_BASE"

    # sdl2-compat dynamically dlopens @loader_path/libSDL3.dylib
    if strings "$FW_DIR/$SDL2_BASE" | grep -q "libSDL3.dylib"; then
        BREW_PREFIX="$(brew --prefix 2>/dev/null || echo /opt/homebrew)"
        SDL3_SRC=""
        for cand in "$(dirname "$SDL2_ORIG")/libSDL3.dylib" "$BREW_PREFIX/lib/libSDL3.dylib" "/opt/homebrew/lib/libSDL3.dylib"; do
            if [ -f "$cand" ]; then
                SDL3_SRC="$cand"
                break
            fi
        done
        if [ -n "$SDL3_SRC" ]; then
            cp -L "$SDL3_SRC" "$FW_DIR/libSDL3.dylib"
            chmod u+w "$FW_DIR/libSDL3.dylib"
            install_name_tool -id "@loader_path/libSDL3.dylib" "$FW_DIR/libSDL3.dylib"
            echo "[app] Bundled libSDL3.dylib (for sdl2-compat)"
        fi
    fi
fi

# 3. Extract original Windows icon from SantaClausInTrouble.exe -> Assets.car + AppIcon.icns
ICON_PLIST=""
if [ -f "$GAME_DIR/SantaClausInTrouble.exe" ]; then
    if python3 "$(dirname "$0")/extract_icon.py" "$GAME_DIR/SantaClausInTrouble.exe" "$RES_DIR/AppIcon.icns"; then
        ICON_PLIST="<key>CFBundleIconFile</key><string>AppIcon</string>"
        if [ -f "$RES_DIR/Assets.car" ]; then
            ICON_PLIST="${ICON_PLIST}
    <key>CFBundleIconName</key><string>AppIcon</string>"
        fi
    fi
fi

# 4. Optionally bundle original game data for a 100% self-contained .app
if [ "$STANDALONE" = "--standalone" ]; then
    echo "[app] Copying game data from $GAME_DIR into Contents/Resources/GameData ..."
    mkdir -p "$RES_DIR/GameData"
    cp -R "$GAME_DIR"/. "$RES_DIR/GameData/"
    rm -f "$RES_DIR/GameData/log.txt" "$RES_DIR/GameData/useroptions.bin" "$RES_DIR/GameData"/savegame*.bin
fi

# 5. Write Info.plist
cat > "$CONTENTS/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>Santa Claus in Trouble HD</string>
    <key>CFBundleExecutable</key>
    <string>SantaClausInTrouble</string>
    ${ICON_PLIST}
    <key>CFBundleIdentifier</key>
    <string>com.scitrecomp.SantaClausInTroubleHD</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Santa Claus in Trouble HD</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.games</string>
    <key>LSSupportsGameMode</key>
    <true/>
    <key>GCSupportsGameMode</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <true/>
</dict>
</plist>
EOF

# 6. Ad-hoc sign the bundle so Apple Silicon AMFI runs the modified Mach-O cleanly
codesign --force --deep --sign - "$APP_PATH"
touch "$APP_PATH"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP_PATH" 2>/dev/null || true
echo "[app] Successfully built: $APP_PATH"
