#!/usr/bin/env bash
set -euo pipefail

# SCITRecomp — One-command Apple Silicon installer & .app builder
# Usage:
#   ./install.sh [path/to/Santa Claus in Trouble]
#   ./install.sh [--game-dir PATH] [--standalone | --no-standalone]
#                [--applications | --no-applications] [--no-launch] [--yes]

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

# Colors (only when stdout is a TTY)
if [ -t 1 ]; then
    BOLD=$'\033[1m'
    DIM=$'\033[2m'
    RED=$'\033[31m'
    GREEN=$'\033[32m'
    YELLOW=$'\033[33m'
    CYAN=$'\033[36m'
    RESET=$'\033[0m'
else
    BOLD=""; DIM=""; RED=""; GREEN=""; YELLOW=""; CYAN=""; RESET=""
fi

info() { printf "%s==>%s %s%s%s\n" "$CYAN" "$RESET" "$BOLD" "$1" "$RESET"; }
ok()   { printf "%s✓%s %s\n" "$GREEN" "$RESET" "$1"; }
warn() { printf "%s!%s %s\n" "$YELLOW" "$RESET" "$1"; }
err()  { printf "%s✗ Error:%s %s\n" "$RED" "$RESET" "$1" >&2; }

GAME_DIR=""
STANDALONE=""
INSTALL_APPS=""
AUTO_YES=0
NO_LAUNCH=0
FORCE_CLEAN=0

while [ $# -gt 0 ]; do
    case "$1" in
        --game-dir)
            shift
            GAME_DIR="${1:-}"
            ;;
        --standalone)      STANDALONE="yes" ;;
        --no-standalone)   STANDALONE="no" ;;
        --applications)    INSTALL_APPS="yes" ;;
        --no-applications) INSTALL_APPS="no" ;;
        --no-launch)       NO_LAUNCH=1 ;;
        --clean)           FORCE_CLEAN=1 ;;
        -y|--yes)          AUTO_YES=1 ;;
        -h|--help)
            cat <<EOF
Usage: ./install.sh [options] [game_folder]

Options:
  --game-dir PATH     Path to your original "Santa Claus in Trouble" folder
  --standalone        Embed game assets inside the .app (self-contained)
  --no-standalone     Keep the .app lightweight (references external game folder)
  --applications      Copy the built .app into /Applications
  --no-applications   Keep the built .app in build/
  --no-launch         Do not prompt to launch the game when finished
  --clean             Re-lift and recompile everything from scratch
  -y, --yes           Accept defaults without prompting
  -h, --help          Show this help message
EOF
            exit 0
            ;;
        -*)
            err "Unknown option: $1 (try --help)"
            exit 1
            ;;
        *)
            GAME_DIR="$1"
            ;;
    esac
    shift
done

ask_yn() {
    local prompt="$1"
    local default="$2" # "y" or "n"
    if [ "$AUTO_YES" -eq 1 ] || [ ! -t 0 ]; then
        [ "$default" = "y" ] && return 0 || return 1
    fi
    local hint="[y/N]"
    [ "$default" = "y" ] && hint="[Y/n]"
    local reply=""
    printf "%s %s " "$prompt" "$hint"
    read -r reply
    reply="$(printf "%s" "$reply" | tr '[:upper:]' '[:lower:]')"
    if [ -z "$reply" ]; then
        [ "$default" = "y" ] && return 0 || return 1
    fi
    [[ "$reply" == y* ]]
}

validate_game_dir() {
    local dir="$1"
    [ -d "$dir" ] && \
    [ -f "$dir/SantaClausInTrouble.exe" ] && \
    [ -f "$dir/shaderMagic.dll" ] && \
    [ -f "$dir/data_win32.pak" ]
}

printf "\n%s==========================================================%s\n" "$CYAN" "$RESET"
printf "%s  Santa Claus in Trouble HD — Apple Silicon Native Setup  %s\n" "$BOLD" "$RESET"
printf "%s==========================================================%s\n\n" "$CYAN" "$RESET"

# 1. Verify macOS + Apple Silicon
if [ "$(uname -s)" != "Darwin" ]; then
    err "SCITRecomp requires macOS on Apple Silicon (arm64)."
    exit 1
fi
if [ "$(uname -m)" != "arm64" ]; then
    err "SCITRecomp targets Apple Silicon Macs (M1/M2/M3/M4, arm64). Detected: $(uname -m)"
    exit 1
fi

# 2. Check Xcode Command Line Tools
info "Checking build tools"
if ! xcode-select -p >/dev/null 2>&1 || ! command -v clang++ >/dev/null 2>&1; then
    warn "Xcode Command Line Tools (clang) are not installed."
    if ask_yn "Install Xcode Command Line Tools now?" "y"; then
        xcode-select --install || true
        echo ""
        echo "Please finish the macOS Command Line Tools popup, then re-run ./install.sh."
        exit 0
    else
        err "Xcode Command Line Tools are required to compile the game."
        exit 1
    fi
fi
ok "Xcode Command Line Tools found"

# 3. Check Homebrew + capstone + sdl2
BREW_BIN="$(command -v brew || true)"
if [ -z "$BREW_BIN" ] && [ -x /opt/homebrew/bin/brew ]; then
    BREW_BIN="/opt/homebrew/bin/brew"
    export PATH="/opt/homebrew/bin:$PATH"
fi

if [ -z "$BREW_BIN" ]; then
    err "Homebrew is not installed (needed for capstone & sdl2)."
    echo "Install Homebrew from https://brew.sh with:"
    echo '  /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"'
    echo "Then re-run ./install.sh."
    exit 1
fi

BREW_PREFIX="$("$BREW_BIN" --prefix)"
MISSING_DEPS=()
if [ ! -f "$BREW_PREFIX/opt/capstone/include/capstone/capstone.h" ] && \
   [ ! -f "$BREW_PREFIX/include/capstone/capstone.h" ]; then
    MISSING_DEPS+=("capstone")
fi
if [ ! -f "$BREW_PREFIX/include/SDL2/SDL.h" ] && \
   [ ! -f "$BREW_PREFIX/opt/sdl2/include/SDL2/SDL.h" ] && \
   [ ! -f "$BREW_PREFIX/opt/sdl2-compat/include/SDL2/SDL.h" ]; then
    MISSING_DEPS+=("sdl2")
fi

if [ ${#MISSING_DEPS[@]} -gt 0 ]; then
    warn "Missing Homebrew dependencies: ${MISSING_DEPS[*]}"
    if ask_yn "Install them now with 'brew install ${MISSING_DEPS[*]}'?" "y"; then
        "$BREW_BIN" install "${MISSING_DEPS[@]}"
    else
        err "Please run 'brew install ${MISSING_DEPS[*]}' and re-run ./install.sh."
        exit 1
    fi
fi
ok "Dependencies ready (capstone, sdl2)"

# 4. Locate the user's original game directory
info "Locating your copy of Santa Claus in Trouble HD"
if [ -n "$GAME_DIR" ]; then
    if ! validate_game_dir "$GAME_DIR"; then
        err "Invalid game folder: $GAME_DIR"
        echo "Expected SantaClausInTrouble.exe, shaderMagic.dll, and data_win32.pak inside it."
        exit 1
    fi
else
    for candidate in \
        "$SCRIPT_DIR/Santa Claus in Trouble" \
        "$SCRIPT_DIR/../Santa Claus in Trouble" \
        "$HOME/Desktop/Santa Claus in Trouble" \
        "$HOME/Downloads/Santa Claus in Trouble" \
        "$HOME/Library/Application Support/Steam/steamapps/common/Santa Claus in Trouble"
    do
        if validate_game_dir "$candidate"; then
            GAME_DIR="$(cd "$candidate" && pwd)"
            break
        fi
    done

    if [ -z "$GAME_DIR" ]; then
        echo "Could not auto-detect your \"Santa Claus in Trouble\" folder."
        if command -v osascript >/dev/null 2>&1; then
            echo "Opening Finder to choose your game folder..."
            PICKED="$(osascript -e 'POSIX path of (choose folder with prompt "Select your original \"Santa Claus in Trouble\" folder (containing SantaClausInTrouble.exe):")' 2>/dev/null || true)"
            PICKED="${PICKED%/}"
            if [ -n "$PICKED" ]; then
                GAME_DIR="$PICKED"
            fi
        fi
        if [ -z "$GAME_DIR" ] && [ -t 0 ]; then
            printf "Drag and drop your \"Santa Claus in Trouble\" folder here and press Enter: "
            read -r GAME_DIR
            # Strip surrounding quotes or trailing spaces from Terminal drag-and-drop
            GAME_DIR="${GAME_DIR%\' }"
            GAME_DIR="${GAME_DIR#\'}"
            GAME_DIR="${GAME_DIR%\'}"
            GAME_DIR="${GAME_DIR%\"}"
            GAME_DIR="${GAME_DIR#\"}"
            GAME_DIR="${GAME_DIR%/}"
        fi
        if ! validate_game_dir "$GAME_DIR"; then
            err "Could not find SantaClausInTrouble.exe, shaderMagic.dll, and data_win32.pak in: ${GAME_DIR:-<none>}"
            echo "Tip: Re-run with ./install.sh \"/path/to/Santa Claus in Trouble\""
            exit 1
        fi
    fi
fi
GAME_DIR="$(cd "$GAME_DIR" && pwd)"
ok "Game folder: $GAME_DIR"

# 5. Ask simple packaging preferences (unless passed via flags)
if [ -z "$STANDALONE" ]; then
    echo ""
    if ask_yn "Bundle game assets inside the .app? (~750 MB, fully self-contained)" "y"; then
        STANDALONE="yes"
    else
        STANDALONE="no"
    fi
fi

if [ -z "$INSTALL_APPS" ]; then
    if ask_yn "Install \"Santa Claus in Trouble HD.app\" into /Applications?" "y"; then
        INSTALL_APPS="yes"
    else
        INSTALL_APPS="no"
    fi
fi

CORES="$(sysctl -n hw.ncpu 2>/dev/null || echo 8)"

if [ "$FORCE_CLEAN" -eq 1 ]; then
    info "Cleaning previous build outputs"
    make clean
fi

echo ""
info "[1/4] Building x86 -> C static recompiler"
make recompiler

echo ""
info "[2/4] Lifting Windows binaries (SantaClausInTrouble.exe + 5 DLLs)"
if [ ! -f generated/recomp_registry.c ] || [ build/scit_recomp -nt generated/recomp_registry.c ]; then
    make lift GAME_DIR="$GAME_DIR"
else
    ok "Lifted C shards already up to date (pass --clean to force re-lift)"
fi

echo ""
info "[3/4] Compiling native Apple Silicon binary using $CORES CPU cores (first build takes ~2-4 min)"
make -j"$CORES" link

echo ""
info "[4/4] Packaging Santa Claus in Trouble HD.app"
if [ "$STANDALONE" = "yes" ]; then
    make app-standalone GAME_DIR="$GAME_DIR"
else
    make app GAME_DIR="$GAME_DIR"
fi

BUILT_APP="$SCRIPT_DIR/build/Santa Claus in Trouble HD.app"
FINAL_APP="$BUILT_APP"

if [ "$INSTALL_APPS" = "yes" ]; then
    DEST_APP="/Applications/Santa Claus in Trouble HD.app"
    info "Installing into /Applications"
    if [ -w "/Applications" ]; then
        rm -rf "$DEST_APP"
        cp -R "$BUILT_APP" "$DEST_APP"
    else
        sudo rm -rf "$DEST_APP"
        sudo cp -R "$BUILT_APP" "$DEST_APP"
    fi
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$DEST_APP" 2>/dev/null || true
    FINAL_APP="$DEST_APP"
    ok "Installed to $DEST_APP"
fi

echo ""
printf "%s==========================================================%s\n" "$GREEN" "$RESET"
printf "%s  All done! Ready to play on Apple Silicon Metal!         %s\n" "$BOLD" "$RESET"
printf "%s==========================================================%s\n" "$GREEN" "$RESET"
echo "  App: $FINAL_APP"
if [ "$STANDALONE" = "no" ]; then
    echo "  Note: Keep your game folder at $GAME_DIR (or pick it on first launch)."
fi
echo ""

if [ "$NO_LAUNCH" -eq 0 ] && ask_yn "Launch Santa Claus in Trouble HD now?" "y"; then
    open "$FINAL_APP"
fi
