/* Custom raylib platform backend for the ChimeraUI Audio Unit host
 * (macOS; the principal's final plugin format is an AU .component).
 *
 * This translation unit IS the rcore of the ChimeraUI static library
 * (`zig build plugin-ui`): it #includes the vendored raylib rcore.c —
 * raylib 6.0, zlib, vendor/raylib, commit
 * dbc56a87da87d973a9c5baa4e7438a9d20121d28 — with NO PLATFORM_* macro set,
 * so rcore.c's platform-include chain pulls in no vendor backend (its #else
 * branch only emits a "#pragma message" note) and every platform-specific
 * function rcore.c declares (the full set of its rcore_template.c contract)
 * is provided below, in this file. The build (build.zig, plugin-ui step)
 * compiles this file instead of vendor rcore.c, plus rshapes/rtextures/rtext;
 * there is no GLFW and no raudio. Everything else in this file is new code
 * under the repository license.
 *
 * Design:
 *
 *   - No window of its own. The AU host has already made its NSOpenGLContext
 *     current (main thread) when it calls mcui_platform_init(); this backend
 *     adopts that context. Frames present through a host-registered swap
 *     callback (Swift registers an @convention(c) function with its context)
 *     — no Objective-C is used here, only CoreFoundation C APIs.
 *   - GL procedure addresses load through CoreFoundation's
 *     com.apple.opengl bundle, so the static library links no OpenGL
 *     framework of its own (rlgl 3.3 resolves everything through the
 *     loader passed to rlLoadExtensions).
 *   - The host drives frames (SUPPORT_CUSTOM_FRAME_CONTROL=1):
 *     EndDrawing neither swaps nor polls; the host calls
 *     mcui_platform_finish_frame() (SwapScreenBuffer + PollInputEvents).
 *   - Input arrives by injection (mcui_inject_*), mirroring raylib's GLFW
 *     callback semantics onto the live CORE state.
 *   - One process-global raylib init: a host may show several AU views,
 *     each with its own MCUI instance, multiplexed over this one backend.
 *     Per-view state is exactly CoreData (raylib CORE) plus raygui's
 *     text-box editor counters (mcui_raygui_cursor_state_save/restore):
 *     the host snapshots them per view (mcui_core_state_export/import).
 *     All other renderer globals (rlgl batch state, the default font and
 *     textures, GL object names) are shared by design: the host's view
 *     contexts must share GL objects (NSOpenGLContext shareContext:) and
 *     all calls are main-thread serialized. This is intentional and
 *     documented in Sources/ChimeraUI/include/ChimeraUI.h.
 *
 * Every export below is main-thread only.
 */

#if !defined(__APPLE__)
#error "rcore_auhost.c is the macOS AU-host raylib backend; it cannot build elsewhere."
#endif

#include <time.h>               // Required for: clock_gettime() [Used in GetTime()]

#include "ChimeraUI.h"          // The exports this backend provides

// Minimal CoreFoundation declarations for the GL proc loader below —
// declared locally instead of including <CoreFoundation/...>: the CF headers
// pull in MacTypes.h, whose own Point/Size typedefs collide with the ones
// rcore.c defines right after this. The signatures mirror
// CoreFoundation.framework's public headers exactly (CFBundle.h:56,295,
// CFString.h:181, CFBase.h:781) — same C symbol names and pointer ABIs. The
// archive keeps them as undefined symbols: the AU host's final link
// resolves them (Swift links CoreFoundation transitively; build.zig also
// records the framework via linkFramework for completeness).
typedef const void *mcui_cftype_ref;     // CFTypeRef
typedef const void *mcui_cfstring_ref;   // CFStringRef
typedef const void *mcui_cfbundle_ref;   // CFBundleRef

extern mcui_cfbundle_ref CFBundleGetBundleWithIdentifier(mcui_cfstring_ref bundleID);
extern void *CFBundleGetFunctionPointerForName(mcui_cfbundle_ref bundle, mcui_cfstring_ref functionName);
extern mcui_cfstring_ref CFStringCreateWithCString(mcui_cftype_ref alloc, const char *cStr, uint32_t encoding);
extern void CFRelease(mcui_cftype_ref cf);

// kCFStringEncodingASCII (CFString.h): ASCII, values > 0x7F map to Unicode.
#define MCUI_KCFSTRING_ENCODING_ASCII 0x0600

// CFSTR(cStr) for non-Microsoft compilers (CFString.h:158): a clang builtin
// that builds the constant string in read-only data.
#define MCUI_CFSTR(cStr) ((mcui_cfstring_ref)__builtin___CFStringMakeConstantString("" cStr ""))

// The vendored rcore (which includes config.h, rlgl, raymath and — because
// no PLATFORM_* macro is defined — no vendor platform file; the platform
// functions rcore.c declares extern are defined below in this TU).
#include "rcore.c"

// The plugin-ui build must set these before including config.h (they come
// from the command line in build.zig; asserted here to fail loudly if not).
#if !SUPPORT_CUSTOM_FRAME_CONTROL
#error "rcore_auhost.c requires SUPPORT_CUSTOM_FRAME_CONTROL=1 (the host drives frames)."
#endif
#if defined(PLATFORM_DESKTOP_GLFW) || defined(PLATFORM_DESKTOP_SDL) || defined(PLATFORM_DESKTOP_RGFW) || defined(PLATFORM_DESKTOP_WIN32) || defined(PLATFORM_WEB) || defined(PLATFORM_DRM) || defined(PLATFORM_ANDROID) || defined(PLATFORM_MEMORY)
#error "rcore_auhost.c must be built with no vendor PLATFORM_* macro; it IS the platform backend."
#endif

//----------------------------------------------------------------------------------
// Types and Structures Definition
//----------------------------------------------------------------------------------

typedef struct {
    void *swap_context;         // Host context passed to the swap callback
    void (*swap)(void *swap_context); // Host buffer-present callback
    int initialized;            // One process-global InitWindow guard
} PlatformData;

//----------------------------------------------------------------------------------
// Global Variables Definition
//----------------------------------------------------------------------------------
extern CoreData CORE;                   // Global CORE state context

static PlatformData platform = { 0 };   // Platform specific data

// The pinned window title: raylib's CORE.Window.title stores the pointer
// it was given for the process lifetime, so mcui_platform_init copies the
// host's title here instead of pinning the caller's storage.
static char auWindowTitle[64] = "ChimeraUI";

//----------------------------------------------------------------------------------
// Module Internal Functions Declaration
//----------------------------------------------------------------------------------
static void *AUGetProcAddress(const char *name);    // GL proc loader (CoreFoundation)

//----------------------------------------------------------------------------------
// Module Internal Functions Definition
//----------------------------------------------------------------------------------

// OpenGL procedure address through CoreFoundation's com.apple.opengl
// bundle: pure C, no Objective-C, no OpenGL framework linkage of our own.
// The host's NSOpenGLContext must already be current when
// mcui_platform_init() runs, so the addresses belong to its GL.
static void *AUGetProcAddress(const char *name)
{
    static mcui_cfbundle_ref glBundle = NULL;   // Cached bundle reference

    if (glBundle == NULL)
    {
        glBundle = CFBundleGetBundleWithIdentifier(MCUI_CFSTR("com.apple.opengl"));
        if (glBundle == NULL) TRACELOG(LOG_WARNING, "AUHOST: com.apple.opengl CF bundle not found");
    }

    if ((glBundle == NULL) || (name == NULL)) return NULL;

    mcui_cfstring_ref nameRef = CFStringCreateWithCString(NULL, name, MCUI_KCFSTRING_ENCODING_ASCII);
    if (nameRef == NULL) return NULL;

    void *proc = CFBundleGetFunctionPointerForName(glBundle, nameRef);

    CFRelease(nameRef);

    return proc;
}

//----------------------------------------------------------------------------------
// Module Functions Definition: Window and Graphics Device
//----------------------------------------------------------------------------------

// Check if application should close: never — the host owns the view's
// lifetime (shouldClose is not set by this backend). A not-ready backend
// reports "close" so a naive caller would not spin on a dead window.
bool WindowShouldClose(void)
{
    if (CORE.Window.ready) return CORE.Window.shouldClose;
    else return true;
}

// Toggle fullscreen mode: no window to toggle
void ToggleFullscreen(void)
{
    TRACELOG(LOG_WARNING, "ToggleFullscreen() not available on target platform");
}

// Toggle borderless windowed mode: no window to toggle
void ToggleBorderlessWindowed(void)
{
    TRACELOG(LOG_WARNING, "ToggleBorderlessWindowed() not available on target platform");
}

// Set window state: maximized, if resizable: no window
void MaximizeWindow(void)
{
    TRACELOG(LOG_WARNING, "MaximizeWindow() not available on target platform");
}

// Set window state: minimized: no window
void MinimizeWindow(void)
{
    TRACELOG(LOG_WARNING, "MinimizeWindow() not available on target platform");
}

// Restore window from being minimized/maximized: no window
void RestoreWindow(void)
{
    TRACELOG(LOG_WARNING, "RestoreWindow() not available on target platform");
}

// Set window configuration state using flags: no window
void SetWindowState(unsigned int flags)
{
    TRACELOG(LOG_WARNING, "SetWindowState() not available on target platform");
}

// Clear window configuration state flags: no window
void ClearWindowState(unsigned int flags)
{
    TRACELOG(LOG_WARNING, "ClearWindowState() not available on target platform");
}

// Set icon for window: no window
void SetWindowIcon(Image image)
{
    TRACELOG(LOG_WARNING, "SetWindowIcon() not available on target platform");
}

// Set icons for window: no window
void SetWindowIcons(Image *images, int count)
{
    TRACELOG(LOG_WARNING, "SetWindowIcons() not available on target platform");
}

// Set title for window: keep CORE's pinned pointer in sync with the request
void SetWindowTitle(const char *title)
{
    if ((title != NULL) && (title[0] != 0))
    {
        strncpy(auWindowTitle, title, sizeof(auWindowTitle) - 1);
        auWindowTitle[sizeof(auWindowTitle) - 1] = '\0';
        CORE.Window.title = auWindowTitle;
    }
}

// Set window position on screen (windowed mode): no window
void SetWindowPosition(int x, int y)
{
    TRACELOG(LOG_WARNING, "SetWindowPosition() not available on target platform");
}

// Set monitor for the current window: no window
void SetWindowMonitor(int monitor)
{
    TRACELOG(LOG_WARNING, "SetWindowMonitor() not available on target platform");
}

// Set window minimum dimensions (FLAG_WINDOW_RESIZABLE)
void SetWindowMinSize(int width, int height)
{
    CORE.Window.screenMin.width = width;
    CORE.Window.screenMin.height = height;
}

// Set window maximum dimensions (FLAG_WINDOW_RESIZABLE)
void SetWindowMaxSize(int width, int height)
{
    CORE.Window.screenMax.width = width;
    CORE.Window.screenMax.height = height;
}

// Set window dimensions: the host resizes its view and calls
// mcui_set_viewport(); nothing to do here
void SetWindowSize(int width, int height)
{
    TRACELOG(LOG_WARNING, "SetWindowSize() not available on target platform (use mcui_set_viewport)");
}

// Set window opacity: no window
void SetWindowOpacity(float opacity)
{
    TRACELOG(LOG_WARNING, "SetWindowOpacity() not available on target platform");
}

// Set window focused: no window
void SetWindowFocused(void)
{
    TRACELOG(LOG_WARNING, "SetWindowFocused() not available on target platform");
}

// Get native window handle: none
void *GetWindowHandle(void)
{
    return NULL;
}

// Get number of monitors
int GetMonitorCount(void)
{
    return 1;
}

// Get current monitor where window is placed
int GetCurrentMonitor(void)
{
    return 0;
}

// Get selected monitor position
Vector2 GetMonitorPosition(int monitor)
{
    return (Vector2){ 0.0f, 0.0f };
}

// Get selected monitor width (currently used by monitor)
int GetMonitorWidth(int monitor)
{
    return CORE.Window.display.width;
}

// Get selected monitor height (currently used by monitor)
int GetMonitorHeight(int monitor)
{
    return CORE.Window.display.height;
}

// Get selected monitor physical width in millimetres
int GetMonitorPhysicalWidth(int monitor)
{
    return 0;
}

// Get selected monitor physical height in millimetres
int GetMonitorPhysicalHeight(int monitor)
{
    return 0;
}

// Get selected monitor refresh rate
int GetMonitorRefreshRate(int monitor)
{
    return 0;
}

// Get the human-readable, UTF-8 encoded name of the selected monitor
const char *GetMonitorName(int monitor)
{
    return "";
}

// Get window position XY on monitor: no window
Vector2 GetWindowPosition(void)
{
    return (Vector2){ 0.0f, 0.0f };
}

// Get window scale DPI factor for the current view.
// NOTE: Called per frame by BeginScissorMode() on __APPLE__; stays silent
// and reports no scaling — the host injects view coordinates directly.
Vector2 GetWindowScaleDPI(void)
{
    return (Vector2){ 1.0f, 1.0f };
}

// Set clipboard text content: not available (host-owned)
void SetClipboardText(const char *text)
{
    TRACELOG(LOG_WARNING, "SetClipboardText() not available on target platform");
}

// Get clipboard text content: not available (host-owned)
const char *GetClipboardText(void)
{
    return NULL;
}

// Get clipboard image: not available (host-owned)
Image GetClipboardImage(void)
{
    Image image = { 0 };

    TRACELOG(LOG_WARNING, "GetClipboardImage() not available on target platform");

    return image;
}

// Show mouse cursor
void ShowCursor(void)
{
    CORE.Input.Mouse.cursorHidden = false;
}

// Hides mouse cursor
void HideCursor(void)
{
    CORE.Input.Mouse.cursorHidden = true;
}

// Enables cursor (unlock cursor)
void EnableCursor(void)
{
    CORE.Input.Mouse.cursorHidden = false;
}

// Disables cursor (lock cursor): no window to trap the pointer in; state only
void DisableCursor(void)
{
    CORE.Input.Mouse.cursorHidden = true;
}

// Swap back buffer with front buffer (screen drawing): present through the
// host's registered callback (the Swift side flushes its current
// NSOpenGLContext). Missing callback: nothing to present.
void SwapScreenBuffer(void)
{
    if (platform.swap != NULL) platform.swap(platform.swap_context);
}

//----------------------------------------------------------------------------------
// Module Functions Definition: Misc
//----------------------------------------------------------------------------------

// Get elapsed time measure in seconds since InitTimer()
// NOTE: Clock based on CLOCK_MONOTONIC; CORE.Time.base is pinned by
// InitPlatform() below (macOS is not covered by InitTimer()'s own base
// setup, which is Linux/BSD-only).
double GetTime(void)
{
    struct timespec ts = { 0 };
    clock_gettime(CLOCK_MONOTONIC, &ts);
    unsigned long long int nanoSeconds = (unsigned long long int)ts.tv_sec*1000000000LLU + (unsigned long long int)ts.tv_nsec;

    return (double)(nanoSeconds - CORE.Time.base)*1e-9;
}

// Open URL with default system browser: not available inside the AU host
void OpenURL(const char *url)
{
    // Security check kept from the platform contract (avoid ['] command injection)
    if (strchr(url, '\'') != NULL) TRACELOG(LOG_WARNING, "SYSTEM: Provided URL could be potentially malicious, avoid [\'] character");
    else TRACELOG(LOG_WARNING, "OpenURL() not available on target platform");
}

//----------------------------------------------------------------------------------
// Module Functions Definition: Inputs
//----------------------------------------------------------------------------------

// Set internal gamepad mappings: no gamepads
int SetGamepadMappings(const char *mappings)
{
    TRACELOG(LOG_WARNING, "SetGamepadMappings() not implemented on target platform");
    return 0;
}

// Set gamepad vibration: no gamepads
void SetGamepadVibration(int gamepad, float leftMotor, float rightMotor, float duration)
{
    TRACELOG(LOG_WARNING, "SetGamepadVibration() not available on target platform");
}

// Set mouse position XY (see mcui_inject_mouse_move for the host input path)
void SetMousePosition(int x, int y)
{
    CORE.Input.Mouse.currentPosition = (Vector2){ (float)x, (float)y };
    CORE.Input.Mouse.previousPosition = CORE.Input.Mouse.currentPosition;
}

// Set mouse cursor (state only; the host draws the real cursor — read the
// request back through mcui_platform_mouse_cursor())
void SetMouseCursor(int cursor)
{
    CORE.Input.Mouse.cursor = cursor;
}

// Get physical key name: not available (no native keymap here)
const char *GetKeyName(int key)
{
    return "";
}

// Register all input events.
// NOTE: Mirrors rcore_desktop_glfw.c:1258-1304 exactly (the GLFW backend's
// PollInputEvents), minus its joystick polling: key/char queues reset, all
// MAX_KEYBOARD_KEYS previous states and repeats latched, mouse buttons and
// position latched, wheel latched then zeroed, touch states latched and
// touch point 0 mirrored to the mouse. Input itself arrives between polls
// through the mcui_inject_* functions.
void PollInputEvents(void)
{
#if SUPPORT_GESTURES_SYSTEM
    // NOTE: Gestures update must be called every frame to reset gestures correctly
    // because ProcessGestureEvent() is called on an event, not every frame
    UpdateGestures();
#endif

    // Reset keys/chars pressed registered
    CORE.Input.Keyboard.keyPressedQueueCount = 0;
    CORE.Input.Keyboard.charPressedQueueCount = 0;

    // Reset last gamepad button/axis registered state
    CORE.Input.Gamepad.lastButtonPressed = GAMEPAD_BUTTON_UNKNOWN;
    //CORE.Input.Gamepad.axisCount = 0;

    // Register previous keys states
    for (int i = 0; i < MAX_KEYBOARD_KEYS; i++)
    {
        CORE.Input.Keyboard.previousKeyState[i] = CORE.Input.Keyboard.currentKeyState[i];
        CORE.Input.Keyboard.keyRepeatInFrame[i] = 0;
    }

    // Register previous mouse states
    for (int i = 0; i < MAX_MOUSE_BUTTONS; i++) CORE.Input.Mouse.previousButtonState[i] = CORE.Input.Mouse.currentButtonState[i];

    // Register previous mouse wheel state
    CORE.Input.Mouse.previousWheelMove = CORE.Input.Mouse.currentWheelMove;
    CORE.Input.Mouse.currentWheelMove = (Vector2){ 0.0f, 0.0f };

    // Register previous mouse position
    CORE.Input.Mouse.previousPosition = CORE.Input.Mouse.currentPosition;

    // Register previous touch states
    for (int i = 0; i < MAX_TOUCH_POINTS; i++) CORE.Input.Touch.previousTouchState[i] = CORE.Input.Touch.currentTouchState[i];

    // Map touch position to mouse position for convenience
    // NOTE: If the host reports real touches it injects them itself; the
    // mouse mirror keeps the raylib desktop contract.
    CORE.Input.Touch.position[0] = CORE.Input.Mouse.currentPosition;
}

//----------------------------------------------------------------------------------
// Module Internal Functions Definition
//----------------------------------------------------------------------------------

// Initialize platform: graphics, inputs and more.
// NOTE: The host has made its NSOpenGLContext current before
// mcui_platform_init() called InitWindow(); there is nothing of ours to
// create — we adopt that context and load every GL proc through
// CoreFoundation's com.apple.opengl bundle.
int InitPlatform(void)
{
    if (platform.swap == NULL) TRACELOG(LOG_WARNING, "AUHOST: no swap callback registered yet; frames will not present");

    // Normalize the cursor seed: InitWindow leaves CORE.Input.Mouse.cursor
    // at MOUSE_CURSOR_ARROW (rcore.c), but this backend's requested-cursor
    // state starts UNSET — MOUSE_CURSOR_DEFAULT — until the UI's first
    // SetMouseCursor request (the value mcui_platform_mouse_cursor()
    // documents). Behaviorally identical either way: the host maps every
    // non-NOT_ALLOWED value to the native arrow, and the UI pushes a
    // request on its first frame regardless.
    CORE.Input.Mouse.cursor = MOUSE_CURSOR_DEFAULT;

    // The host-reported viewport size (mcui_set_viewport) starts from the
    // InitWindow() arguments.
    CORE.Window.ready = true;

    CORE.Window.display.width = CORE.Window.screen.width;
    CORE.Window.display.height = CORE.Window.screen.height;
    CORE.Window.render.width = CORE.Window.screen.width;
    CORE.Window.render.height = CORE.Window.screen.height;
    CORE.Window.currentFbo.width = CORE.Window.render.width;
    CORE.Window.currentFbo.height = CORE.Window.render.height;

    TRACELOG(LOG_INFO, "DISPLAY: Device initialized successfully (AU host NSOpenGLContext)");
    TRACELOG(LOG_INFO, "    > Display size: %i x %i", CORE.Window.display.width, CORE.Window.display.height);
    TRACELOG(LOG_INFO, "    > Screen size:  %i x %i", CORE.Window.screen.width, CORE.Window.screen.height);
    TRACELOG(LOG_INFO, "    > Render size:  %i x %i", CORE.Window.render.width, CORE.Window.render.height);

    // Load OpenGL extensions
    // NOTE: GL procedures address loader is required to load extensions
    // (rlgl's glad resolves all GL 3.3 core pointers through it)
    rlLoadExtensions(AUGetProcAddress);
    //----------------------------------------------------------------------------

    // Initialize timing system
    //----------------------------------------------------------------------------
    // macOS is not covered by InitTimer()'s own base setup (that branch is
    // Linux/BSD/Emscripten-only), so pin CLOCK_MONOTONIC here first: GetTime()
    // then counts from this process's init, like glfwGetTime() does.
    struct timespec now = { 0 };
    clock_gettime(CLOCK_MONOTONIC, &now);
    CORE.Time.base = (unsigned long long int)now.tv_sec*1000000000LLU + (unsigned long long int)now.tv_nsec;
    InitTimer();
    //----------------------------------------------------------------------------

    // Initialize storage system: pinned process-lifetime pointer
    // (GetWorkingDirectory() returns a static rcore buffer)
    //----------------------------------------------------------------------------
    CORE.Storage.basePath = GetWorkingDirectory();
    //----------------------------------------------------------------------------

    platform.initialized = 1;

    TRACELOG(LOG_INFO, "PLATFORM: AUHOST: Initialized successfully");

    return 0;
}

// Close platform: the host owns the GL context, the window and the swap
// callback; nothing to tear down here.
void ClosePlatform(void)
{
    platform.initialized = 0;
}

//----------------------------------------------------------------------------------
// ChimeraUI platform exports (see Sources/ChimeraUI/include/ChimeraUI.h)
// NOTE: main thread only.
//----------------------------------------------------------------------------------

void mcui_platform_register_swap(void *context, MCUISwapFn swap)
{
    platform.swap_context = context;
    platform.swap = swap;
}

int mcui_platform_init(int width, int height, const char *title)
{
    // One process-global raylib init, whatever the number of views.
    if (CORE.Window.ready) return 0;

    // Pin the title into our process-lifetime storage (CORE.Window.title
    // keeps the pointer it is given).
    if ((title != NULL) && (title[0] != 0))
    {
        strncpy(auWindowTitle, title, sizeof(auWindowTitle) - 1);
        auWindowTitle[sizeof(auWindowTitle) - 1] = '\0';
    }

    InitWindow(width, height, auWindowTitle);

    return CORE.Window.ready ? 0 : -1;
}

void mcui_platform_close(void)
{
    if (!CORE.Window.ready) return;

    CloseWindow();
}

// Finish a frame under SUPPORT_CUSTOM_FRAME_CONTROL: present, then latch
// input so the next frame's edges come from the injections that follow.
void mcui_platform_finish_frame(void)
{
    SwapScreenBuffer();
    PollInputEvents();
}

// The currently requested raylib mouse cursor (MouseCursor; the last
// SetMouseCursor value, MOUSE_CURSOR_DEFAULT before the first request).
// Per-view state on purpose: the cursor lives in CORE.Input.Mouse.cursor
// and rides each view's CoreData snapshot, so a host mirroring the request
// onto the native cursor must read it while that view's snapshot is live
// (right after its mcui_frame).
int mcui_platform_mouse_cursor(void)
{
    return CORE.Input.Mouse.cursor;
}

//----------------------------------------------------------------------------------
// ChimeraUI multi-view CORE snapshot exports (main thread only)
//----------------------------------------------------------------------------------

size_t mcui_core_state_size(void)
{
    return sizeof(CoreData);
}

size_t mcui_core_state_export(void *dst, size_t capacity)
{
    if ((dst == NULL) || (capacity < sizeof(CoreData))) return 0;

    memcpy(dst, &CORE, sizeof(CoreData));

    // Pointer fields: the window title and the storage base path are
    // process-lifetime and identical for every view (kept, harmless on
    // import); the drop-file paths list is runtime-owned memory and this
    // backend never fills it — a snapshot must never carry it.
    CoreData *snap = (CoreData *)dst;
    snap->Window.dropFilepaths = NULL;
    snap->Window.dropFileCount = 0;

    return sizeof(CoreData);
}

int mcui_core_state_import(const void *src, size_t size)
{
    if ((src == NULL) || (size != sizeof(CoreData))) return -1;

    // Keep the live process-lifetime pointer fields: a snapshot (possibly
    // taken by another view, or stale) must never plant a foreign or stale
    // pointer for the pinned title, the storage base path or the drop-file
    // list into the live CORE.
    const char *title = CORE.Window.title;
    const char *basePath = CORE.Storage.basePath;
    char **dropFilepaths = CORE.Window.dropFilepaths;
    unsigned int dropFileCount = CORE.Window.dropFileCount;

    memcpy(&CORE, src, sizeof(CoreData));

    CORE.Window.title = title;
    CORE.Storage.basePath = basePath;
    CORE.Window.dropFilepaths = dropFilepaths;
    CORE.Window.dropFileCount = dropFileCount;

    return 0;
}

void mcui_reset_frame_time(void)
{
    // Fresh deltas: the next BeginDrawing() measures from now, so a view
    // switch or a long idle gap cannot leak into CORE.Time.update/draw.
    CORE.Time.current = GetTime();
    CORE.Time.previous = CORE.Time.current;
    CORE.Time.update = 0.0;
    CORE.Time.draw = 0.0;
    CORE.Time.frame = 0.0;
}

// Point raylib's screen/render/framebuffer at the current view.
// NOTE: SetupViewport() (rcore.c, same TU) sets render + the GL viewport and
// the orthographic projection; rlSetFramebufferWidth/Height() pin rlgl's
// framebuffer size (its scissor and projection math). screenScale stays
// identity: the host injects view coordinates 1:1.
//
// Per-view GL server state: each AU view renders through its own
// NSOpenGLContext (sharing GL objects with the process's primary context).
// OpenGL server state — enable bits, blend func, depth func, cull mode,
// clear values — is PER-CONTEXT, not per-object: sharing contexts share
// objects (textures/shaders/VBOs/VAOs), never this state. rlglInit()
// established it once (in whichever context was current at init), and
// rlgl's draw path (rlDrawRenderBatch) re-establishes only object bindings,
// uniforms and per-draw texture binds — it RELIES on the init-time server
// state staying as initialized (rlgl.h rlglInit's "Initialize OpenGL
// default states" block). A newly created shared context starts from
// OpenGL defaults (blending OFF, culling OFF, blend func GL_ONE/GL_ZERO),
// so every retarget re-asserts that init state here, right after the host
// made this view's context current. Mirrors rlglInit() exactly minus what
// the per-frame path already covers: ClearBackground() re-sets the clear
// color and clears color+depth before any draw, and blend equation stays
// at its GL default (GL_FUNC_ADD; nothing in rlglInit or the UI's default
// batch path ever changes it). Raw glBlendFunc — NOT rlSetBlendMode(
// RL_BLEND_ALPHA): that call is CPU-cache-gated (it issues nothing when
// the shared CPU cache already says ALPHA, which it does from zero-init
// because RL_BLEND_ALPHA == 0) and would leave a fresh per-view context
// blending-disabled. The cache stays valid: it describes exactly the
// state every view context now holds.
void mcui_set_viewport(int width, int height)
{
    if ((width <= 0) || (height <= 0) || !CORE.Window.ready) return;

    CORE.Window.screen.width = width;
    CORE.Window.screen.height = height;
    CORE.Window.display.width = width;
    CORE.Window.display.height = height;
    CORE.Window.currentFbo.width = width;
    CORE.Window.currentFbo.height = height;
    CORE.Window.screenScale = MatrixIdentity();

    SetupViewport(width, height);

    rlSetFramebufferWidth(width);
    rlSetFramebufferHeight(height);

    // Re-assert rlglInit()'s per-context default state (rlgl.h, same TU)
    // in the current view's context (see the comment above).
    glDepthFunc(GL_LEQUAL);                                 // Depth testing type
    glDisable(GL_DEPTH_TEST);                               // Depth testing off (2D)
    glBlendFunc(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA);      // Alpha blending func
    glEnable(GL_BLEND);                                     // Blending on
    glCullFace(GL_BACK);                                    // Cull the back face
    glFrontFace(GL_CCW);                                    // Front faces are CCW
    glEnable(GL_CULL_FACE);                                 // Backface culling on
#if defined(GRAPHICS_API_OPENGL_33)
    glEnable(GL_TEXTURE_CUBE_MAP_SEAMLESS);                 // Seamless cubemaps
#endif
    glClearDepth(1.0f);                                     // Clear depth value
}

//----------------------------------------------------------------------------------
// ChimeraUI input injection exports (main thread only).
// NOTE: Mirrors raylib's GLFW callback semantics (rcore_desktop_glfw.c
// KeyCallback/CharCallback/MouseButtonCallback/MouseCursorPosCallback/
// MouseScrollCallback/WindowFocusCallback/CursorEnterCallback) onto the live
// CORE state, after the active view imported its snapshot.
//----------------------------------------------------------------------------------

void mcui_inject_mouse_move(float x, float y)
{
    CORE.Input.Mouse.currentPosition.x = x;
    CORE.Input.Mouse.currentPosition.y = y;
    CORE.Input.Touch.position[0] = CORE.Input.Mouse.currentPosition;
}

void mcui_inject_mouse_button(int button, int down)
{
    if ((button < 0) || (button >= MAX_MOUSE_BUTTONS)) return;

    CORE.Input.Mouse.currentButtonState[button] = (down != 0);
    CORE.Input.Touch.currentTouchState[button] = (down != 0);
}

void mcui_inject_mouse_wheel(float delta_x, float delta_y)
{
    // GLFW's scroll callback overwrites the wheel state per event; here the
    // host batches its scroll events, so deltas accumulate within the frame
    // and the whole gesture reaches GetMouseWheelMove() before
    // mcui_platform_finish_frame() zeroes it.
    CORE.Input.Mouse.currentWheelMove.x += delta_x;
    CORE.Input.Mouse.currentWheelMove.y += delta_y;
}

void mcui_inject_key(int key, int down)
{
    if ((key < 0) || (key >= MAX_KEYBOARD_KEYS)) return;

    if (down)
    {
        CORE.Input.Keyboard.currentKeyState[key] = 1;

        // A fresh press also queues the key (KeyCallback behaviour), so
        // GetKeyPressed() sees it this frame.
        if (CORE.Input.Keyboard.keyPressedQueueCount < MAX_KEY_PRESSED_QUEUE)
        {
            CORE.Input.Keyboard.keyPressedQueue[CORE.Input.Keyboard.keyPressedQueueCount] = key;
            CORE.Input.Keyboard.keyPressedQueueCount++;
        }
    }
    else CORE.Input.Keyboard.currentKeyState[key] = 0;
}

void mcui_inject_key_repeat(int key)
{
    if ((key < 0) || (key >= MAX_KEYBOARD_KEYS)) return;

    CORE.Input.Keyboard.keyRepeatInFrame[key] = 1;
}

void mcui_inject_char(unsigned int codepoint)
{
    // Check if there is space available in the queue (CharCallback behaviour)
    if (CORE.Input.Keyboard.charPressedQueueCount < MAX_CHAR_PRESSED_QUEUE)
    {
        CORE.Input.Keyboard.charPressedQueue[CORE.Input.Keyboard.charPressedQueueCount] = codepoint;
        CORE.Input.Keyboard.charPressedQueueCount++;
    }
}

void mcui_inject_focus(int focused)
{
    if (focused) FLAG_CLEAR(CORE.Window.flags, FLAG_WINDOW_UNFOCUSED);    // The view was focused
    else FLAG_SET(CORE.Window.flags, FLAG_WINDOW_UNFOCUSED);              // The view lost focus
}

void mcui_inject_cursor_on_screen(int on_screen)
{
    CORE.Input.Mouse.cursorOnScreen = (on_screen != 0);
}
