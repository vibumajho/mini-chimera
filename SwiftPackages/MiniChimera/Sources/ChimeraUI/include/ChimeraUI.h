/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 mini-chimera-nrpn-poc contributors
 *
 * ChimeraUI — public C API of the mini-chimera GUI exported as a static
 * library (libChimeraUI.a, `zig build plugin-ui`).
 *
 * The library is the exact existing Zig/raygui UI (gui/src/ui.zig) plus a
 * project-owned custom macOS raylib backend (plugin/raylib/rcore_auhost.c)
 * adapted for an Audio Unit (AU) NSOpenGL host. The UI never touches an
 * engine instance directly: every instance-scoped access flows through the
 * host callbacks below, so the plugin's render-thread-owned engine is driven
 * only by its host. Only the engine's instance-free catalog and metadata
 * functions (chimera_phoneme_*, chimera_parameter_
 * name/unit/range) are called directly by the UI and must be linkable from
 * the embedding process.
 *
 * Linking (the static archive keeps these undefined for the host to
 * resolve):
 *   - the engine static library (the instance-free functions above, and
 *     nothing else — no chimera_* instance symbol is referenced);
 *   - CoreFoundation (the backend's GL proc loader; Swift links it
 *     transitively);
 *   - libSystem (libc; the standalone Zig build provides everything else).
 *
 * Threading model (main thread only):
 *
 *   - Every function in this header is called from the process main thread
 *     only. The standalone app and the AU view controller both drive frames
 *     from the main thread; the engine render thread is never involved.
 *   - One process-global raylib initialization: mcui_platform_init() is
 *     called once per process (it is the raylib InitWindow; GL extensions
 *     load through the already-current host NSOpenGLContext).
 *   - All renderer globals (rlgl batch state, the default font and
 *     textures) are shared by design and main-thread serialized. GL
 *     server state is the exception: it is per-context, so every view's
 *     context gets rlglInit's defaults re-asserted by mcui_set_viewport
 *     (see below). A host may show several views: each view gets its own
 *     MCUI instance and its own CoreData + raygui cursor-state snapshot
 *     (see the per-view protocol below); nothing else is per-view.
 *
 * AU per-view frame protocol (all main thread):
 *
 *   // once per process, after making the view's NSOpenGLContext current:
 *   mcui_platform_register_swap(swap_context, swap_fn);
 *   mcui_platform_init(width, height, title);
 *   // once per view:
 *   MCUI *ui = mcui_create(&host);
 *
 *   // every frame of a view (make the view's context current first):
 *   mcui_core_state_import(view_snapshot, mcui_core_state_size());
 *   mcui_set_viewport(view_width, view_height);
 *   // ... mcui_inject_* events collected for this view since last frame ...
 *   mcui_frame(ui, dt);
 *   mcui_platform_finish_frame();          // SwapScreenBuffer + PollInputEvents
 *   mcui_core_state_export(view_snapshot, cap);
 *   mcui_raygui_cursor_state_save(&cursor);
 *
 * Standalone behavior is unchanged: the desktop app keeps raylib's default
 * frame control (EndDrawing swaps and polls) and drives the same mcui_frame
 * from its own loop.
 */

#ifndef CHIMERA_UI_H
#define CHIMERA_UI_H

#include <stddef.h>
#include <stdint.h>

#include "chimera.h" /* engine public API: ChimeraHead, parameter indices */

#ifdef __cplusplus
extern "C" {
#endif

/* ------------------------------------------------------------------ host ---
 *
 * The embedding app's engine access, copied by mcui_create(). `context` is
 * passed back untouched (the host's engine or view object). Callbacks use
 * the engine's public semantics: parameter indices are ChimeraParameter
 * values, all parameter values are clamped by the host, gender/age normalize
 * to zero for the fixed-Male engine, and pitch is Hz (> 0, finite).
 */

typedef struct MCUIHost {
    void *context;

    /* Current value of an engine parameter (read at UI init and after the
     * host applies changes). */
    float (*get_parameter)(void *context, int parameter);

    /* Apply a parameter change (engine range-clamps; the plugin forwards it
     * to the render-thread engine / NRPN stream). */
    void (*set_parameter)(void *context, int parameter, float value);

    /* Reserved body-mix callback, retained for future real anatomical
     * structures. The current X-Y pad and readouts are disabled and the UI
     * never calls this; the fixed-Male host normalizes finite values to zero
     * (chimera_set_body_mix semantics). */
    void (*set_body_mix)(void *context, float gender, float age);

    /* Current fundamental frequency in Hz. */
    float (*get_pitch)(void *context);

    /* Set the fundamental frequency in Hz (finite, > 0). */
    void (*set_pitch)(void *context, float hz);

    /* A phoneme was selected in the UI (the phoneme's canonical IPA, e.g.
     * "tʃ", "ɝ", "aʊ" — NUL-terminated UTF-8). The standalone app
     * no-ops; the plugin host emits the pronunciation NRPN. */
    void (*select_phoneme)(void *context, const char *symbol);

    /* The engine phoneme catalog index (0..chimera_phoneme_count()-1) of
     * the currently selected phoneme: the host's mirror of what
     * select_phoneme delivered and of incoming pronunciation NRPNs. The
     * per-frame sync (see below) adopts it into the view — updating the
     * phoneme display, catalog index, filter highlight and category label
     * — WITHOUT emitting select_phoneme. Out-of-range values are ignored.
     * The standalone mirrors the UI's own picks; the plugin mirrors its
     * render-thread state. */
    int (*get_phoneme)(void *context);

    /* Begin sounding the phoneme (canonical IPA, NUL-terminated UTF-8) at
     * hz. Returns 0 when accepted (the UI then shows the hold as active),
     * non-zero on rejection (chimera_start semantics). */
    int (*start_preview)(void *context, const char *symbol, float hz);

    /* Stop the current phoneme (adds the release behaviour). */
    void (*stop_preview)(void *context);

    /* 1 while a phoneme is sounding (held or within a tap's intrinsic
     * span). */
    int (*is_started)(void *context);

    /* Build the 2D midsagittal head for the current articulation into *out
     * (chimera_build_head semantics: 0 on success). Called at a bounded
     * rate from the UI frame. */
    int (*build_head)(void *context, ChimeraHead *out);

    /* A user value gesture on one engine parameter began (phase 0) or ended
     * (phase 1). `parameter` is the ChimeraParameter index (0..
     * CHIMERA_PARAM_COUNT-1); pitch is not a parameter and never gestures.
     * The UI emits strictly paired begin/end brackets around user-originated
     * value gestures only:
     *
     *   - numeric value drag: begin when the drag is armed (press on a
     *     value), end on release, focus loss or mcui_cancel — even when the
     *     drag never moved the value;
     *   - grid sliders: begin with the mouse-DOWN inside a slider — Apple
     *     TN2104, and before GuiSlider can change anything, so the DAW
     *     captures the pre-drag value — end when the button is released, on
     *     focus loss or mcui_cancel; a press and release without a changed
     *     value emits an empty begin/end bracket (no value events between,
     *     so there is nothing for the host to record undo state from);
     *   - XY pad (dormant while body mixing is disabled): gender and age
     *     begin together when the pad captures the pointer and end together
     *     on release / focus loss / mcui_cancel (set_body_mix stays the
     *     value path);
     *   - wheel steps and accepted inline text commits: one synchronous
     *     begin+end pair wrapped around the single applied change (no events
     *     for invalid or cancelled edits).
     *
     * Never emitted from the automatic host sync (syncFromHost),
     * initialization, non-finite recovery or any other non-user mirror
     * update. The standalone app no-ops; the plugin host maps begin/end to
     * AUEventListenerNotify begin/end parameter gestures so the DAW brackets
     * automation. */
    void (*parameter_gesture)(void *context, int parameter, int phase);
} MCUIHost;

/* ------------------------------------------------------------------- MCUI ---
 *
 * One MCUI is one UI view's complete state (controls, mirrors, popups). It
 * is allocated outside the render thread (mcui_create) and freed by
 * mcui_destroy. All MCUI functions are main-thread only.
 */

typedef struct MCUI MCUI; /* opaque (Zig-side: gui/src/ui.zig App) */

/* Create a UI view over the host's engine. Copies the host struct,
 * validates that every callback is non-NULL, reads the current parameters,
 * pitch and selected phoneme through the host, loads the engine's phoneme
 * catalog metadata and builds the initial head. Returns NULL on failure
 * (missing callback, allocation, or a violated catalog contract). */
MCUI *mcui_create(const MCUIHost *host);

/* ------------------------------------------------------ automatic sync ---
 *
 * Every mcui_frame() FIRST pulls the host's current state into the view's
 * mirrors (see also gui/src/ui.zig, syncFromHost) — no separate host call
 * is needed, and the sync never writes back to the host, so it cannot loop:
 *
 *   - every parameter is refreshed from get_parameter, then gender/age are
 *     pinned to zero while the body-mix controls are disabled;
 *   - the pitch display and note label are refreshed from get_pitch (the
 *     note-list selection itself is popup browsing state and never moves);
 *   - the selected phoneme, its canonical catalog index, its category label
 *     and the selector filter's highlight are refreshed from get_phoneme,
 *     without emitting select_phoneme.
 *
 * Values owned by a live UI gesture are exempt, so a drag or an open editor
 * is never fought: a parameter currently being text-edited or value-dragged
 * is skipped, gender/age are skipped during an XY-pad capture, the pitch
 * display is skipped while the Hz editor or a pitch drag is active, and the
 * phoneme popup's dictionary strip and filtered panes are untouched while
 * that popup is open (the filter's highlight catches up on the first frame
 * the popup is closed again — the open scroll/browse state is never reset by
 * an incoming host change). The green hold button is a pure mouse gesture:
 * the sync never starts or stops a preview, and incoming is_started does
 * not turn the hold on.
 *
 * Queued commands: hosts update their mirrors OPTIMISTICALLY ON ENQUEUE.
 * When a set_parameter / set_body_mix / set_pitch / select_phoneme /
 * start_preview / stop_preview callback runs, the host immediately records
 * the value its get_parameter / get_pitch / get_phoneme mirror will return
 * — before the command reaches the render thread — so a UI-originated
 * control never snaps back while its command is in flight.
 */

/* Free a UI view (never the engine; the host owns it). */
void mcui_destroy(MCUI *ui);

/* One UI frame: the existing update (hold bookkeeping, bounded head
 * rebuild) followed by BeginDrawing / draw / EndDrawing. Draw into the
 * currently current GL context; the caller owns buffer swap and input
 * polling (see mcui_platform_finish_frame). dt is seconds since the last
 * frame. Returns 0 on success, -1 on a NULL UI. */
int mcui_frame(MCUI *ui, float dt);

/* Cancel every transient interaction: stop the preview, close the popup,
 * abort pad/value drags and the slider lockout, and end any active
 * parameter_gesture brackets (the XY pair and the one value/slider gesture).
 * Use when the view loses the screen or is interrupted. */
void mcui_cancel(MCUI *ui);

/* True while the standalone audio refill should render engine samples
 * (holding, or inside the release tail after a stop). The plugin does not
 * use this; the standalone main's stream refill does. */
int mcui_is_sounding(const MCUI *ui);

/* Mirror of the engine's non-finite watchdog recovery on the UI side: drop
 * the hold, treat the release tail as spent and re-read every parameter
 * through the host. The engine OWNER (standalone main, plugin render
 * thread) resets its own engine around this call. */
void mcui_recover_after_nonfinite(MCUI *ui);

/* Standalone-only: reflect the raylib audio stream status in the UI's
 * "AUDIO OFF - SILENT" line (the plugin's preview audio flows through the
 * AU render, so the AU host never needs this; the status defaults to up). */
void mcui_set_audio_status(MCUI *ui, int audio_ok);

/* The UI's fixed preferred size (logical pixels). */
int mcui_preferred_width(void);
int mcui_preferred_height(void);

/* ------------------------------------------------------- platform (macOS) ---
 *
 * The custom raylib backend (plugin/raylib/rcore_auhost.c): the process
 * adopts the host's already-current NSOpenGLContext — no window of its own
 * — and presents frames by calling back into the host. All main thread.
 */

/* Buffer-present callback: called from SwapScreenBuffer. The Swift side
 * registers a @convention(c) function (with its context) that flushes the
 * current NSOpenGLContext ([context makeCurrentContext]; [context
 * flushBuffer]). With several views, either one closure that flushes the
 * current context, or re-register per view frame before its
 * mcui_platform_finish_frame. */
typedef void (*MCUISwapFn)(void *context);

void mcui_platform_register_swap(void *context, MCUISwapFn swap);

/* Process-global raylib init (raylib InitWindow under the custom backend):
 * the host must have made its NSOpenGLContext current first, and should
 * register the swap callback before this call. The title is copied to
 * process-lifetime storage. Idempotent: returns 0 if already initialized.
 * Returns 0 on success, -1 if the graphics device failed. */
int mcui_platform_init(int width, int height, const char *title);

/* Process-global raylib teardown (raylib CloseWindow). Call once when the
 * last view goes away. */
void mcui_platform_close(void);

/* Finish a frame under SUPPORT_CUSTOM_FRAME_CONTROL: SwapScreenBuffer (the
 * registered swap callback) followed by PollInputEvents (latches current
 * input states to previous and zeroes the wheel and key/char queues, so
 * the next frame's pressed/released edges come from the injections that
 * follow). The standalone app never calls this: its EndDrawing does it. */
void mcui_platform_finish_frame(void);

/* The currently requested raylib mouse cursor (MouseCursor enum; the last
 * value passed to SetMouseCursor — MOUSE_CURSOR_DEFAULT before the first
 * request; the backend normalizes InitWindow's MOUSE_CURSOR_ARROW seed in
 * mcui_platform_init's InitPlatform). The UI requests it every frame:
 * MOUSE_CURSOR_NOT_ALLOWED over the dormant body-mix X-Y pad and
 * gender/age readouts, MOUSE_CURSOR_DEFAULT everywhere else. The request
 * rides each view's CoreData snapshot (it lives in CORE.Input.Mouse.cursor),
 * so a host mirroring it onto the native cursor must read it while that
 * view's snapshot is live — right after its mcui_frame — and only for the
 * view containing the pointer (.operationNotAllowed for
 * MOUSE_CURSOR_NOT_ALLOWED, .arrow otherwise). The standalone app does
 * not need this: raylib's own backend applies SetMouseCursor directly. */
int mcui_platform_mouse_cursor(void);

/* -------------------------------------------------------- multi-view state ---
 *
 * Per-view CoreData (raylib's CORE) snapshots: several views multiplex one
 * process-global raylib init. The host keeps one snapshot buffer per view
 * (size mcui_core_state_size()) plus one MCUICursorState per view.
 *
 * Pointer fields stay process-lifetime: exporting drops drop-file paths,
 * and importing always preserves the live window title, storage base path
 * and drop-file pointers.
 */

size_t mcui_core_state_size(void);

/* Copy the live CORE state into dst (capacity in bytes; returns the copied
 * size, or 0 if dst is NULL or too small). */
size_t mcui_core_state_export(void *dst, size_t capacity);

/* Make the snapshot in src the live CORE state. The live title/basePath
 * pointers are preserved (process-lifetime pinned; the snapshot's copies
 * are ignored). Returns 0 on success, -1 on a NULL src or a size mismatch
 * (rebuild the snapshot via mcui_core_state_export). */
int mcui_core_state_import(const void *src, size_t size);

/* Reset the internal frame clock so the next frame's time deltas measure
 * from now (call after a view switch or a long idle gap). */
void mcui_reset_frame_time(void);

/* Point raylib's screen/render/framebuffer at the current view: updates
 * CORE screen/render/currentFbo and screenScale, re-runs the viewport and
 * orthographic projection setup, and pins rlgl's framebuffer size. It also
 * re-asserts rlglInit's default GL server state (depth func LEQUAL + test
 * off, blend SRC_ALPHA/ONE_MINUS_SRC_ALPHA + blending on, cull BACK/CCW +
 * culling on, GL_TEXTURE_CUBE_MAP_SEAMLESS on GL 3.3, clear depth 1.0):
 * GL server state is per-context, so each view's NSOpenGLContext — however
 * closely it shares GL objects with the primary — starts from OpenGL
 * defaults and needs this before the frame's draws. Call with the view's
 * current drawable size, after importing its snapshot and making its
 * context current. */
void mcui_set_viewport(int width, int height);

/* ------------------------------------------------------ input injection ---
 *
 * Feed host events into the live CORE, after a view imported its snapshot
 * (they mirror raylib's GLFW callback semantics). All main thread.
 */

/* Mouse moved to (x, y) in view coordinates (also mirrors touch point 0). */
void mcui_inject_mouse_move(float x, float y);

/* Mouse button state (button: MouseButton 0..7, down: 1 pressed / 0
 * released; also mirrors touch state). */
void mcui_inject_mouse_button(int button, int down);

/* Wheel deltas; accumulates within the frame (the wheel zeroes at the next
 * mcui_platform_finish_frame). */
void mcui_inject_mouse_wheel(float delta_x, float delta_y);

/* Key state (key: KeyboardKey 0..511, down: 1 / 0). A press also queues
 * the key for GetKeyPressed. */
void mcui_inject_key(int key, int down);

/* Key auto-repeat tick (marks the key repeated for this frame). */
void mcui_inject_key_repeat(int key);

/* Unicode character input; queues it for GetCharPressed. */
void mcui_inject_char(unsigned int codepoint);

/* Focus state: 1 focused, 0 lost. Losing focus is what stops holds and
 * closes popups in the UI's update. */
void mcui_inject_focus(int focused);

/* Cursor inside the view: 1 / 0. */
void mcui_inject_cursor_on_screen(int on_screen);

/* ------------------------------------------------ raygui editor state ---
 *
 * raygui keeps live text-box editor state in two file-scope counters; a
 * host multiplexing views saves/restores them alongside the CoreData
 * snapshot (from gui/src/raygui_impl.c).
 */

typedef struct MCUICursorState {
    int text_box_cursor_index; /* raygui textBoxCursorIndex (caret offset) */
    int auto_cursor_counter;   /* raygui autoCursorCounter (key repeat) */
} MCUICursorState;

void mcui_raygui_cursor_state_save(MCUICursorState *out);
void mcui_raygui_cursor_state_restore(const MCUICursorState *state);

#ifdef __cplusplus
}
#endif

#endif /* CHIMERA_UI_H */
