#!/bin/bash

# Enable job control to properly handle background processes
set -m

# Resolve all project-relative paths from the script location.
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
cd -- "$SCRIPT_DIR" || exit 1

fail() {
    echo "✗ $*" >&2
    exit 1
}

echo "=== Tixly App Deployment Script ==="

# Flag to track if we're in cleanup
CLEANUP_STARTED=false

# Function to cleanup emulator on script exit
cleanup_emulator() {
    # Prevent multiple cleanup calls
    if [ "$CLEANUP_STARTED" = true ]; then
        return
    fi
    CLEANUP_STARTED=true

    if [ ! -z "$EMULATOR_PID" ] && kill -0 "$EMULATOR_PID" 2>/dev/null; then
        echo ""
        echo "Shutting down emulator gracefully..."

        # Try to kill the entire process group first (if we have PGID)
        if [ ! -z "$EMULATOR_PGID" ]; then
            kill -TERM -$EMULATOR_PGID 2>/dev/null
        else
            # Fallback to killing just the process
            kill -TERM $EMULATOR_PID 2>/dev/null
        fi

        # Wait a bit for graceful shutdown
        sleep 3

        # Check if still running and force kill if needed
        if kill -0 "$EMULATOR_PID" 2>/dev/null; then
            echo "Force stopping emulator..."
            if [ ! -z "$EMULATOR_PGID" ]; then
                kill -KILL -$EMULATOR_PGID 2>/dev/null
            else
                kill -KILL $EMULATOR_PID 2>/dev/null
            fi
            sleep 1
        fi
        echo "✓ Emulator shutdown complete"
    fi
}

# Function to handle Ctrl+C
handle_interrupt() {
    echo ""
    echo "⚠ Script interrupted by user (Ctrl+C)"
    cleanup_emulator
    exit 130
}

# Function to handle terminal close (SIGHUP)
handle_terminal_close() {
    echo ""
    echo "⚠ Terminal closed - cleaning up..."
    cleanup_emulator
    exit 129
}

# Set up trap to cleanup on script exit and all termination signals
trap cleanup_emulator EXIT
trap handle_interrupt INT TERM
trap handle_terminal_close HUP

# Prefer explicit environment settings, then Gradle's SDK and common locations.
SDK_FROM_PROPERTIES=""
if [ -f local.properties ]; then
    SDK_FROM_PROPERTIES=$(sed -n 's/^sdk\.dir=//p' local.properties | tail -n 1 | tr -d '\r')
fi
SDK_DIR=""
for candidate in "${ANDROID_HOME:-}" "${ANDROID_SDK_ROOT:-}" "$SDK_FROM_PROPERTIES" "$HOME/Android/Sdk" /usr/local/pkg/android-sdk; do
    if [ -x "$candidate/platform-tools/adb" ] && [ -x "$candidate/emulator/emulator" ]; then
        SDK_DIR="$candidate"
        break
    fi
done
[ -n "$SDK_DIR" ] || fail "Android SDK tools not found. Set ANDROID_HOME to your SDK directory."
export ANDROID_HOME="$SDK_DIR"
export ANDROID_SDK_ROOT="$SDK_DIR"
export PATH="$SDK_DIR/platform-tools:$SDK_DIR/emulator:$SDK_DIR/cmdline-tools/latest/bin:$PATH"
echo "Android SDK: $SDK_DIR"

# Configuration
APK_PATH="app/build/outputs/apk/debug/app-debug.apk"
PACKAGE_NAME="com.tixly.app.debug"  # Debug builds have .debug suffix
MAIN_ACTIVITY="TicketsActivity"
TEST_FILES_DIR="test-files"  # Test files directory in project root

# Clean build to ensure all changes are applied
echo "1. Cleaning previous build..."
./gradlew clean
if [ $? -ne 0 ]; then
    echo "✗ Clean failed"
    exit 1
fi
echo "✓ Clean completed!"

# Build the app
echo "2. Building the application..."
./gradlew assembleDebug

if [ $? -ne 0 ]; then
    echo "✗ Build failed"
    exit 1
fi
echo "✓ APK built successfully!"

# Select a single target, including devices still booting or awaiting authorization.
echo "3. Checking device connection..."
adb start-server || fail "Could not start ADB."
DEVICE_LIST=$(adb devices) || fail "Could not list devices."
mapfile -t DEVICE_SERIALS < <(printf '%s\n' "$DEVICE_LIST" | awk 'NR > 1 && NF >= 2 {print $1}')
if [ -z "${ANDROID_SERIAL:-}" ]; then
    case "${#DEVICE_SERIALS[@]}" in
        0) ;;
        1) export ANDROID_SERIAL="${DEVICE_SERIALS[0]}" ;;
        *) fail "Multiple devices found. Run ANDROID_SERIAL=<serial> ./deploy.sh to select one." ;;
    esac
fi

if [ -z "${ANDROID_SERIAL:-}" ]; then
    AVD_LIST=$(emulator -list-avds) || fail "Could not list emulators."
    AVD_NAME="${AVD_NAME:-$(printf '%s\n' "$AVD_LIST" | sed -n '/[^[:space:]]/{p;q;}')}"
    [ -n "$AVD_NAME" ] || fail "No AVD available. Create one in Android Studio's Device Manager."
    export ANDROID_SERIAL=emulator-5554
    echo "Starting emulator $AVD_NAME without erasing data..."
    # Software rendering avoids the host GPU crash seen on this machine.
    emulator -avd "$AVD_NAME" -port 5554 -no-audio -no-snapshot-load -no-snapshot-save \
        -gpu "${EMULATOR_GPU:-software}" -feature -Vulkan -crash-report-mode disabled &
    EMULATOR_PID=$!
    EMULATOR_PGID=$(ps -o pgid= -p "$EMULATOR_PID" | tr -d ' ')
fi

echo "Waiting for $ANDROID_SERIAL to boot..."
echo "If Android asks 'Allow USB debugging?', choose Allow. Press Ctrl+C to cancel."
BOOT_COMPLETED=false
for ((attempt=0; attempt<150; attempt++)); do
    if [ -n "${EMULATOR_PID:-}" ] && ! kill -0 "$EMULATOR_PID" 2>/dev/null; then
        fail "Emulator exited before boot completed. See its output above."
    fi
    if [ "$(adb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = "1" ]; then
        BOOT_COMPLETED=true
        break
    fi
    sleep 2
done
[ "$BOOT_COMPLETED" = true ] || fail "Device did not boot or authorize ADB within 5 minutes."
echo "✓ Device ready: $ANDROID_SERIAL"
echo "4. Keeping existing app data"

# Install the app
echo "5. Installing application..."
INSTALL_RESULT=$(adb install -r "$APK_PATH" 2>&1)

if [[ $INSTALL_RESULT == *"Success"* ]]; then
    echo "✓ Application installed successfully!"
else
    echo "✗ Installation failed: $INSTALL_RESULT"
    exit 1
fi

# Copy test PDF if it exists
if [ -f "$TEST_FILES_DIR/ticket4.pdf" ]; then
    echo "6. Copying test PDF to device..."
    adb push "$TEST_FILES_DIR/ticket4.pdf" /sdcard/Download/ || fail "Could not copy test file."
    echo "✓ ticket4.pdf copied to device"
fi

# Copy test ticket images if they exist
echo "7. Copying test ticket images to device..."

TICKETS_COPIED=0
if [ -f "$TEST_FILES_DIR/ticket1.png" ]; then
    adb push "$TEST_FILES_DIR/ticket1.png" /sdcard/Download/ || fail "Could not copy test file."
    echo "✓ ticket1.png copied to device"
    ((TICKETS_COPIED++))
fi

if [ -f "$TEST_FILES_DIR/ticket2.png" ]; then
    adb push "$TEST_FILES_DIR/ticket2.png" /sdcard/Download/ || fail "Could not copy test file."
    echo "✓ ticket2.png copied to device"
    ((TICKETS_COPIED++))
fi

if [ -f "$TEST_FILES_DIR/ticket3.jpg" ]; then
    adb push "$TEST_FILES_DIR/ticket3.jpg" /sdcard/Download/ || fail "Could not copy test file."
    echo "✓ ticket3.jpg copied to device"
    ((TICKETS_COPIED++))
fi

if [ $TICKETS_COPIED -eq 0 ]; then
    echo "⚠ No test ticket images found in $TEST_FILES_DIR"
else
    echo "✓ $TICKETS_COPIED test ticket images copied to device"
fi

# Launch the app
echo "8. Launching application..."
adb shell am start -W -a android.intent.action.MAIN -c android.intent.category.LAUNCHER -n "$PACKAGE_NAME/com.tixly.app.$MAIN_ACTIVITY" || fail "Could not launch application."

echo ""
echo "✓ Tixly app deployed and launched successfully!"
echo ""
echo "Available features:"
echo "- Tap 'Scan PDF' to process PDF files"
echo "- Tap 'View Tickets' to see saved tickets"
echo "- Tap 'Exit' to close the application"
echo ""
echo "Test files available in Downloads folder:"
if [ -f "$TEST_FILES_DIR/ticket4.pdf" ]; then
    echo "- ticket4.pdf (PDF format)"
fi
if [ $TICKETS_COPIED -gt 0 ]; then
    echo "- ticket1.png, ticket2.png, ticket3.jpg (Image formats)"
    echo ""
    echo "To test image scanning:"
    echo "1. Open file manager on emulator"
    echo "2. Navigate to Downloads folder"
    echo "3. Select ticket images to test scanning functionality"
fi

# Note about emulator management
if [ ! -z "$EMULATOR_PID" ] && kill -0 "$EMULATOR_PID" 2>/dev/null; then
    echo ""
    echo "✓ Emulator is running in background"
    echo "  Press Ctrl+C or close this terminal to stop the emulator"
    echo "  To manually stop it: adb emu kill"
    echo ""
    echo "Emulator will keep running until you close this terminal..."

    # Wait for emulator process to finish or for user to interrupt
    # This allows proper signal handling (Ctrl+C, terminal close)
    wait $EMULATOR_PID 2>/dev/null

    echo ""
    echo "✓ Emulator has stopped"
fi
