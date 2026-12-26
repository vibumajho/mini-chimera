//! mini-chimera-nrpn-poc — shared ChimeraUI (fixed 640x400, plugin-like
//! compact layout).
//!
//! Used by the standalone desktop GUI (gui/src/main.zig) and exported as C
//! for the Audio Unit host static library (gui/src/api.zig over this file;
//! the public C surface is Sources/ChimeraUI/include/ChimeraUI.h).
//!
//! A compact left column: the head card (title, clipped aspect-preserving
//! head view), the gender/age XY pad with its inline readouts (dormant:
//! the engine's body is fixed male — see body_mix_enabled below), the
//! pitch row (PITCH: note button + list popup opening upward; HZ: exact
//! value)
//! at y322..354 and the pronunciation row (press-and-hold-to-sound +
//! SELECT) at y356..396. The phoneme selector is a popup: a TOP-LEVEL
//! dictionary strip, IPA (X-SAMPA) / ARPABET, above the two manner-category
//! panes, the engine categories filtering the ACTIVE dictionary's entries.
//! The right column runs top to bottom: the VOICE/TONGUE/MOUTH category
//! tabs (y20..44), the two-column slider grid for the active category
//! (y52..326), a deliberate empty gap, and the standalone-only virtual-MIDI
//! toggle and its status panel in a bottom transport row (y374..396).
//! raylib provides the
//! drawing; the embedding app owns the window, the frame cadence and the
//! mouse/keyboard IO (the standalone main through raylib's own window and
//! audio, the AU host through the platform exports in plugin/raylib/
//! rcore_auhost.c).
//!
//! The UI never touches an engine instance directly: everything
//! instance-scoped flows through the MCUIHost callbacks (parameter
//! get/set, body mix, pitch, phoneme select/get, preview start/stop,
//! is-started, head build, parameter gesture brackets), so the plugin's
//! render-thread-owned engine is only ever driven by its host. Only the
//! engine's instance-free catalog
//! and metadata functions are called directly (chimera_phoneme_count/ipa/
//! arpabet/xsampa/index — the canonical 99-entry catalog — plus
//! chimera_phoneme_valid/info/category_name, chimera_parameter_name/unit/
//! range); the embedding process
//! must link them (the standalone links the engine, the AU links the
//! engine).
//!
//! Phoneme selection is dictionary-agnostic on the wire: whichever
//! dictionary displayed the pick, MCUIHost select_phoneme/start_preview
//! always receive the entry's canonical IPA (the exact string
//! chimera_start accepts), and get_phoneme mirrors the canonical catalog
//! index 0..chimera_phoneme_count()-1. raylib's default font has no IPA
//! glyphs and no font is loaded, so every visible IPA representation is
//! the entry's ASCII X-SAMPA (the IPA dictionary is labelled
//! "IPA (X-SAMPA)"; the ARPABET dictionary shows the base spelling with
//! the X-SAMPA always visible beside it).
//!
//! The layout is shared by both hosts; only the virtual-MIDI control's
//! VISIBILITY is standalone-only: hidden until the standalone main reveals
//! it through setVirtualMidiStatus (the AU host never calls, so its
//! bottom-right slot simply stays blank). The toggle shows the endpoint's
//! ACTUAL state and its click only records a one-shot request
//! (takeVirtualMidiToggle) for main to apply and report back.
//!
//! Every frame starts with a host-state sync (syncFromHost below): the
//! view's mirrors follow host automation and incoming pronunciation NRPNs
//! through the host's getters — without writing anything back, so no
//! feedback loop; the host contract (ChimeraUI.h) is that mirrors update
//! optimistically on enqueue, so a UI-originated control never snaps back
//! while its command is queued.
//!
//! Licenses of the parts bound here: raylib (zlib, vendor/raylib), raygui
//! (zlib, vendor/raygui), the CHIMERA engine (MIT, engine/). This file is
//! new code under the repository license.
//!
//! Engine API contract (engine/include/chimera.h, owned by the engine
//! agent):
//!   - CHIMERA_SAMPLE_RATE, opaque Chimera (host-owned), ChimeraHead/
//!     ChimeraPath/ChimeraPoint
//!   - ChimeraParameter enum 0..CHIMERA_PARAM_COUNT with
//!     chimera_parameter_name/unit/range/default (instance-free, direct)
//!   - chimera_get/set_parameter, chimera_set_body_mix, chimera_set/get_
//!     pitch, chimera_start/stop, chimera_is_started, chimera_build_head
//!     (instance functions — reachable only through MCUIHost)
//!   - the canonical 99-entry phoneme catalog — chimera_phoneme_count/ipa/
//!     arpabet/xsampa/index (instance-free, direct) — and
//!     chimera_phoneme_valid/info/category_name (instance-free, direct)

const std = @import("std");

// One combined C translation (see gui/src/bindings.h and the build's
// addTranslateC step) so raylib, raygui, the engine and the public
// ChimeraUI.h API share identical types.
const c = @import("c");

// ---------------------------------------------------------------- constants

/// Fixed compact window: 640x400 logical pixels, no resizing. Also the
/// exported preferred size (ChimeraUI.h: mcui_preferred_width/height).
pub const window_w = 640;
pub const window_h = 400;

/// Body-mix enablement (compile-time). The engine's body is FIXED MALE,
/// so the shared gender/age X-Y pad and its two inline readouts stay part
/// of the layout but are DORMANT: drawn as one muted group (the dedicated
/// col_disabled_* colors), pinned to the bottom-left Male/Adult point,
/// closed to every input — pad press/drag, wheel steps, value drags,
/// double-click editing and text commits — and advertising the closed
/// group with MOUSE_CURSOR_NOT_ALLOWED over the pad and the readouts (the
/// rest of the voice, Male included, stays a normal enabled control). All
/// the interaction code behind the pad is kept verbatim behind this flag
/// for future re-enablement together with an engine that morphs the body
/// mix again: flip this to true and the pad returns unchanged.
const body_mix_enabled = false;

/// Audio stream sizing: SetAudioStreamBufferSizeDefault sets the size of
/// EACH of the two sub-buffers raylib allocates (total 4096 frames ≈ 93 ms
/// at 44100 Hz; raudio.c:2140-2145). IsAudioStreamProcessed flips one whole
/// sub-buffer at a time, and UpdateAudioStream must fill the ENTIRE
/// processed sub-buffer — raylib zero-fills any remainder of it
/// (raudio.c:2761-2763), which amplitude-gated the voice (the "choppy
/// sound"). Refills therefore match the sub-buffer exactly.
/// (The standalone main owns the stream; the AU host renders audio itself.)
pub const audio_sub_buffer_frames = 2048;
pub const refill_frames = audio_sub_buffer_frames;
/// Safety cap on refills per frame so a stalled device cannot spin the loop.
pub const max_refills_per_frame = 4;

/// Numeric gesture tuning: full parameter range spans this many pixels of
/// vertical drag; pitch drags are musical (120 px per octave); a second
/// press on the same value within this window (without a drag between)
/// counts as a double-click and opens the inline editor.
const param_drag_px = 150.0;
const pitch_octave_px = 120.0;
const double_click_s = 0.45;

/// Head geometry is rebuilt at a bounded rate, not every frame.
const head_rebuild_hz = 30.0;

/// Keep rendering this long after a stop so the engine's release tail decays
/// into the stream; idle afterwards feeds silence.
pub const release_tail_s = 3.0;

/// Phoneme text buffer capacity (one ARPAbet or IPA symbol; IPA is multi-byte).
const phoneme_cap = 64;
/// Precise-Hz text buffer capacity ("1234.56" and friends).
const hz_cap = 32;

/// Phoneme selector: compile-time capacity headroom over the engine's
/// canonical 99-entry catalog (chimera_phoneme_count) and the ';'-joined
/// option-string buffer (the longest filtered list: one dictionary's every
/// row, label included — init fails cleanly when the catalog exceeds
/// either, and it proves each dictionary's full joined list fits before
/// the first frame).
const selector_max_symbols = 128;
const selector_text_cap = 2048;

/// The dictionary strip's ';'-joined label buffer ("IPA (X-SAMPA);ARPABET";
/// room for later dictionaries).
const dict_text_cap = 96;

/// One popup row label buffer (the longest: an ARPAbet row, "AAA [xsampa]").
const row_label_cap = 24;

/// Standalone virtual-MIDI status capacity (NUL included): "OFF",
/// "UNAVAILABLE" or an endpoint name (longer names truncate). 47 chars at
/// font 12 fit the 308px status panel beside the toggle.
const vm_status_cap = 48;

/// Pitch dropdown: musical notes C2..C5. Default A2 (~110 Hz, male modal
/// register). MIDI note n sounds at 440 * 2^((n-69)/12) Hz.
pub const pitch_first_midi = 36;
pub const pitch_last_midi = 72;
pub const pitch_default_midi = 45; // A2
pub const pitch_count = pitch_last_midi - pitch_first_midi + 1;

/// Head card geometry (left column).
const card_x = 8;
const card_w = 150;
const head_title_h = 16; // title row reserved inside the card
const head_view_w = 140; // bounded head view ~140x160
const head_view_h = 160;

/// Right column geometry.
const right_x = 166;
const grid_cols = 2;
const grid_rows = 6; // max rows per column
const grid_max = grid_cols * grid_rows; // sliders visible per category
const col_w = 225;
const row_h = 48;

/// Head mapping bounds, body cm: fixed stable GUI bounds containing the
/// engine's measured geometry across all bodies/poses (measured x
/// [-8.766, 9.250], y [-4.800, 23.144]; the male skin cranium tops the
/// nominal CH_VIEW y of 19.9, which used to cut the head off).
const view_x0 = -9.0;
const view_x1 = 10.5;
const view_y0 = -5.0;
const view_y1 = 23.5;

// ------------------------------------------------------------------- colors

const Color = c.Color;

const col_bg = Color{ .r = 18, .g = 20, .b = 28, .a = 255 };
const col_panel = Color{ .r = 25, .g = 28, .b = 40, .a = 255 };
const col_panel_border = Color{ .r = 62, .g = 68, .b = 92, .a = 255 };
const col_text = Color{ .r = 200, .g = 206, .b = 222, .a = 255 };
const col_text_dim = Color{ .r = 132, .g = 138, .b = 158, .a = 255 };
const col_error = Color{ .r = 232, .g = 96, .b = 88, .a = 255 };
const col_status = Color{ .r = 226, .g = 168, .b = 88, .a = 255 };
const col_hold_idle = Color{ .r = 46, .g = 110, .b = 66, .a = 255 };
const col_hold_active = Color{ .r = 76, .g = 176, .b = 96, .a = 255 };
const col_hold_border = Color{ .r = 110, .g = 200, .b = 126, .a = 255 };

// Dormant body-mix group (body_mix_enabled false): the whole gender/age
// group — the X-Y pad's background and border, its C/A/M/F axis labels,
// the pinned Male/Adult marker, the GENDER/AGE row labels and the numeric
// values — draws in these muted colors so the disability reads at a
// glance. Only the dormant branches use them; with the flag true the
// group keeps the theme colors above unchanged.
const col_disabled_panel = Color{ .r = 15, .g = 16, .b = 23, .a = 255 };
const col_disabled_border = Color{ .r = 32, .g = 34, .b = 46, .a = 255 };
const col_disabled_text = Color{ .r = 70, .g = 74, .b = 90, .a = 255 };
const col_disabled_marker = Color{ .r = 56, .g = 60, .b = 74, .a = 255 };

// Head geometry colors: a plain blue head on a dark card, with distinct
// tongue/jaw/lip/velum colors.
const col_skin = Color{ .r = 96, .g = 150, .b = 214, .a = 255 };
const col_skull = Color{ .r = 108, .g = 116, .b = 148, .a = 255 };
const col_brain = Color{ .r = 168, .g = 142, .b = 212, .a = 255 };
const col_sulcus = Color{ .r = 128, .g = 104, .b = 170, .a = 255 };
const col_nasal = Color{ .r = 92, .g = 178, .b = 186, .a = 255 };
const col_airway = Color{ .r = 150, .g = 198, .b = 236, .a = 255 };
const col_tongue = Color{ .r = 222, .g = 84, .b = 100, .a = 255 };
const col_palate = Color{ .r = 222, .g = 192, .b = 120, .a = 255 };
const col_velum = Color{ .r = 88, .g = 202, .b = 172, .a = 255 };
const col_upper_lip = Color{ .r = 232, .g = 116, .b = 158, .a = 255 };
const col_lower_lip = Color{ .r = 206, .g = 98, .b = 140, .a = 255 };
const col_jaw = Color{ .r = 236, .g = 152, .b = 72, .a = 255 };
const col_teeth = Color{ .r = 238, .g = 236, .b = 224, .a = 255 };
const col_trachea = Color{ .r = 120, .g = 132, .b = 156, .a = 255 };
const col_vertebrae = Color{ .r = 132, .g = 138, .b = 156, .a = 255 };
const col_eye = Color{ .r = 240, .g = 240, .b = 232, .a = 255 };
const col_eye_rim = Color{ .r = 40, .g = 44, .b = 58, .a = 255 };

const note_names = [_][]const u8{
    "C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B",
};

// ---------------------------------------------------------------- categories

/// Central enum-to-category mapping. The indices come from the engine header
/// constants (not raw numbers), and a comptime check below enforces that
/// every ChimeraParameter is categorized exactly once and that each category
/// fits the visible grid. The sliders are drawn from this table filtered by
/// the active tab; no per-control state is duplicated.
const category_names = [_][]const u8{ "VOICE", "TONGUE", "MOUTH" };
const category_params = [3][]const usize{
    // VOICE: the source controls (GENDER/AGE are owned by the XY pad).
    &.{
        @intCast(c.CHIMERA_PARAM_GLIDE),
        @intCast(c.CHIMERA_PARAM_PRESSURE),
        @intCast(c.CHIMERA_PARAM_BREATHINESS),
        @intCast(c.CHIMERA_PARAM_TENSION),
        @intCast(c.CHIMERA_PARAM_FRY),
        @intCast(c.CHIMERA_PARAM_ROUGHNESS),
        @intCast(c.CHIMERA_PARAM_VIBRATO_DEPTH),
        @intCast(c.CHIMERA_PARAM_VIBRATO_RATE),
        @intCast(c.CHIMERA_PARAM_DRIFT),
        @intCast(c.CHIMERA_PARAM_BRIGHTNESS),
    },
    // TONGUE: tongue articulators plus lateral/dorsum.
    &.{
        @intCast(c.CHIMERA_PARAM_TONGUE_BODY_X),
        @intCast(c.CHIMERA_PARAM_TONGUE_BODY_Y),
        @intCast(c.CHIMERA_PARAM_TONGUE_TIP_X),
        @intCast(c.CHIMERA_PARAM_TONGUE_TIP_Y),
        @intCast(c.CHIMERA_PARAM_TONGUE_TIP_CURL),
        @intCast(c.CHIMERA_PARAM_TONGUE_ROOT),
        @intCast(c.CHIMERA_PARAM_LATERAL),
        @intCast(c.CHIMERA_PARAM_DORSUM),
    },
    // MOUTH: jaw, lips, labiodental, velum and larynx group.
    &.{
        @intCast(c.CHIMERA_PARAM_JAW),
        @intCast(c.CHIMERA_PARAM_LIP_APERTURE),
        @intCast(c.CHIMERA_PARAM_LIP_PROTRUSION),
        @intCast(c.CHIMERA_PARAM_LIP_WIDTH),
        @intCast(c.CHIMERA_PARAM_LABIODENTAL),
        @intCast(c.CHIMERA_PARAM_VELUM),
        @intCast(c.CHIMERA_PARAM_LARYNX),
        @intCast(c.CHIMERA_PARAM_EPILARYNX),
        @intCast(c.CHIMERA_PARAM_VENTRICULAR),
    },
};

comptime {
    // Every parameter must be owned exactly once: GENDER/AGE by the XY pad,
    // everything else by its category grid — and each category must fit the
    // visible grid.
    @setEvalBranchQuota(100000);
    var seen: [c.CHIMERA_PARAM_COUNT]u8 = @splat(0);
    seen[@intCast(c.CHIMERA_PARAM_GENDER)] += 1; // XY pad
    seen[@intCast(c.CHIMERA_PARAM_AGE)] += 1; // XY pad
    for (category_params) |cat| {
        if (cat.len > grid_max) @compileError("a category exceeds the visible slider grid");
        for (cat) |pi| seen[pi] += 1;
    }
    for (seen) |s| {
        if (s != 1) @compileError("category mapping must cover every parameter exactly once");
    }
}

// --------------------------------------------------------------------- host

/// The engine host callbacks with non-optional pointers, validated once at
/// create() from the public MCUIHost (ChimeraUI.h, translated as c.MCUIHost
/// through gui/src/bindings.h — the comptime check below pins the layout to
/// that header's struct, so the C API and this vtable cannot drift).
const Host = struct {
    context: ?*anyopaque,
    get_parameter: *const fn (?*anyopaque, c_int) callconv(.c) f32,
    set_parameter: *const fn (?*anyopaque, c_int, f32) callconv(.c) void,
    set_body_mix: *const fn (?*anyopaque, f32, f32) callconv(.c) void,
    get_pitch: *const fn (?*anyopaque) callconv(.c) f32,
    set_pitch: *const fn (?*anyopaque, f32) callconv(.c) void,
    // NOTE: symbol parameters use the header's translated C-pointer type
    // ([*c]const u8, from `const char *`) so the vtable layout check and the
    // host-struct assignment in gui/src/main.zig compile exactly against the
    // canonical ChimeraUI.h declaration.
    select_phoneme: *const fn (?*anyopaque, [*c]const u8) callconv(.c) void,
    get_phoneme: *const fn (?*anyopaque) callconv(.c) c_int,
    start_preview: *const fn (?*anyopaque, [*c]const u8, f32) callconv(.c) c_int,
    stop_preview: *const fn (?*anyopaque) callconv(.c) void,
    is_started: *const fn (?*anyopaque) callconv(.c) c_int,
    // NOTE: build_head's out parameter uses the header's translated
    // C-pointer type ([*c]ChimeraHead, from `ChimeraHead *`), matching the
    // canonical ChimeraUI.h declaration.
    build_head: *const fn (?*anyopaque, [*c]c.ChimeraHead) callconv(.c) c_int,

    // A user value-gesture bracket for one engine parameter (phase 0 =
    // begin, 1 = end; see ChimeraUI.h for the exact hook semantics). Pitch
    // is not automatable and never gestures; the standalone no-ops.
    parameter_gesture: *const fn (?*anyopaque, c_int, c_int) callconv(.c) void,

    /// Copy and validate the public MCUIHost; null when a callback is
    /// missing (context may be anything, including null). Every callback is
    /// required.
    fn fromC(host: *const c.MCUIHost) ?Host {
        return .{
            .context = host.context,
            .get_parameter = host.get_parameter orelse return null,
            .set_parameter = host.set_parameter orelse return null,
            .set_body_mix = host.set_body_mix orelse return null,
            .get_pitch = host.get_pitch orelse return null,
            .set_pitch = host.set_pitch orelse return null,
            .select_phoneme = host.select_phoneme orelse return null,
            .get_phoneme = host.get_phoneme orelse return null,
            .start_preview = host.start_preview orelse return null,
            .stop_preview = host.stop_preview orelse return null,
            .is_started = host.is_started orelse return null,
            .build_head = host.build_head orelse return null,
            .parameter_gesture = host.parameter_gesture orelse return null,
        };
    }
};

comptime {
    // ChimeraUI.h is the canonical public API: the internal vtable must
    // match the translated c.MCUIHost field-for-field.
    std.debug.assert(@sizeOf(Host) == @sizeOf(c.MCUIHost));
    for (@typeInfo(Host).@"struct".field_names) |name| {
        std.debug.assert(@offsetOf(Host, name) == @offsetOf(c.MCUIHost, name));
    }
}

// ----------------------------------------------------- phoneme dictionaries

/// One canonical catalog entry, loaded once at init from the engine's
/// instance-free catalog API (chimera_phoneme_*): the strings are the
/// engine's own stable static literals, so the UI holds no second inventory
/// to drift. `ipa` is what the host receives; the display forms are ASCII.
const Entry = struct {
    ipa: []const u8, // canonical UTF-8 IPA (NUL-terminated engine string)
    xsampa: []const u8, // ASCII X-SAMPA (raylib's default font)
    arpabet: ?[]const u8, // base ARPAbet spelling; null for an IPA-only entry
};

/// The out-of-range fallback (never drawn with real data: entry_count is
/// validated at init and every index is range-checked before use).
const empty_entry = Entry{ .ipa = "", .xsampa = "", .arpabet = null };

/// How one dictionary renders a catalog entry (the popup row label and the
/// current-phoneme button): a display lens over the SAME canonical
/// selection — a pick always sends the entry's canonical IPA through
/// MCUIHost, never the lens's label.
const DictLens = enum {
    /// "IPA (X-SAMPA)": every catalog entry, shown by its ASCII X-SAMPA
    /// (raylib's default font has no IPA glyphs; no font is loaded).
    ipa,
    /// "ARPABET": only the entries with a base ARPAbet spelling (39);
    /// ARPAbet primary, X-SAMPA always visible as the secondary.
    arpabet,
};

/// One dictionary descriptor. The dictionaries are data — a later one is a
/// row here plus (only if it needs a new label style) a DictLens case; the
/// category filter logic never changes.
const DictDef = struct {
    label: []const u8, // the strip toggle's text (printable ASCII)
    lens: DictLens,
};

/// The dictionaries, in strip order. The IPA dictionary carries all 99
/// entries; the ARPABET dictionary shows the 39 with a base spelling.
const dicts = [_]DictDef{
    .{ .label = "IPA (X-SAMPA)", .lens = .ipa },
    .{ .label = "ARPABET", .lens = .arpabet },
};

comptime {
    // The strip is drawn with raylib's default font: labels stay printable
    // ASCII, nonempty, and inside the strip's joined buffer.
    var joined = 0;
    for (dicts) |d| {
        if (d.label.len == 0) @compileError("a dictionary label must not be empty");
        for (d.label) |ch| {
            if (ch < 0x20 or ch > 0x7e) @compileError("dictionary labels must be printable ASCII");
        }
        joined += d.label.len + 1;
    }
    if (joined >= dict_text_cap) @compileError("the dictionary labels exceed dict_text_cap");
}

/// Which catalog entries one dictionary shows (kept in canonical order).
fn dictIncludes(lens: DictLens, entry: Entry) bool {
    return switch (lens) {
        .ipa => true,
        .arpabet => entry.arpabet != null,
    };
}

/// One dictionary row's list label: the primary display spelling, with the
/// X-SAMPA kept visible for the ARPAbet lens (a uniform-font list row
/// cannot shrink a secondary, so it rides along in brackets). Writes into
/// buf and returns the written slice (empty on overflow — callers skip).
fn dictRowLabel(buf: []u8, lens: DictLens, entry: Entry) []const u8 {
    return switch (lens) {
        .ipa => std.fmt.bufPrint(buf, "{s}", .{entry.xsampa}) catch buf[0..0],
        .arpabet => std.fmt.bufPrint(buf, "{s} [{s}]", .{ entry.arpabet.?, entry.xsampa }) catch buf[0..0],
    };
}

// ---------------------------------------------------------------------- app

/// A function's C-side truthiness: returns bool for bool, `!= 0` for ints,
/// so the GUI compiles regardless of whether the engine header uses bool or
/// int for predicates.
fn asBool(v: anytype) bool {
    return switch (@typeInfo(@TypeOf(v))) {
        .bool => v,
        else => v != 0,
    };
}

fn spanOr(ptr: [*c]const u8, fallback: []const u8) []const u8 {
    if (ptr == null) return fallback;
    return std.mem.span(@as([*:0]const u8, @ptrCast(ptr)));
}

/// Global ChimeraParameter index as the engine's C enum type.
pub fn paramAt(i: usize) c.ChimeraParameter {
    // translate-c renders the header's enums as integer aliases (c_uint).
    return @intCast(i);
}

/// Global ChimeraParameter index as the host callback's int.
fn paramIdx(i: usize) c_int {
    return @intCast(i);
}

pub fn midiToHz(note: i32) f32 {
    const n: f32 = @floatFromInt(note);
    return 440.0 * std.math.pow(f32, 2.0, (n - 69.0) / 12.0);
}

fn pitchMidi(index: c_int) i32 {
    return pitch_first_midi + @as(i32, @intCast(index));
}

/// Parse the bounded Hz text: finite and 0 < hz <= 10000, else null.
fn parseHz(buf: *const [hz_cap:0]u8) ?f32 {
    const hz = parseFinite(buf) orelse return null;
    if (hz <= 0.0 or hz > 10000.0) return null;
    return hz;
}

/// Parse a finite number, else null (the engine range-clamps values).
fn parseFinite(buf: *const [hz_cap:0]u8) ?f32 {
    const text = std.mem.sliceTo(buf, 0);
    const v = std.fmt.parseFloat(f32, text) catch return null;
    if (!std.math.isFinite(v)) return null;
    return v;
}

/// Commit-time parse with percent support for eligible controls: "50%"
/// becomes 0.5. Empty/partial text ("-"/"1."/"") is null — callers restore
/// the engine value.
fn parseNumeric(buf: *const [hz_cap:0]u8, allow_percent: bool) ?f32 {
    const full = std.mem.sliceTo(buf, 0);
    var text: []const u8 = full;
    var scale: f32 = 1.0;
    if (allow_percent and text.len > 0 and text[text.len - 1] == '%') {
        scale = 0.01;
        text = text[0 .. text.len - 1];
    }
    const v = std.fmt.parseFloat(f32, text) catch return null;
    if (!std.math.isFinite(v)) return null;
    return v * scale;
}

/// Syntax filter for a focused numeric editor: digits, at most one '.', an
/// optional leading '-' only when the engine minimum is negative, and an
/// optional single trailing '%' only for normalized 0..1 parameters. No
/// letters, exponent notation, whitespace or other symbols. Empty and
/// partial states ("-"/"1."/"%") pass while editing and are rejected on
/// commit.
fn numericSyntaxOk(buf: *const [hz_cap:0]u8, allow_minus: bool, allow_percent: bool) bool {
    const text = std.mem.sliceTo(buf, 0);
    var seen_dot = false;
    for (text, 0..) |ch, i| {
        switch (ch) {
            '0'...'9' => {},
            '.' => {
                if (seen_dot) return false;
                seen_dot = true;
            },
            '-' => {
                if (!allow_minus or i != 0) return false;
            },
            '%' => {
                if (!allow_percent or i != text.len - 1) return false;
            },
            else => return false,
        }
    }
    return true;
}

/// The single text-focus owner: exactly one of these may be editing at a
/// time. Every text control runs with editMode = (it is the focus owner)
/// and is instantiated only while focused, so characters/backspace reach
/// exactly the focused field (raygui's GuiTextBox handles keys only inside
/// its `if (editMode)` branch; unfocused fields are plain drawn text and
/// consume nothing).
const Focus = union(enum) {
    none,
    hz,
    parameter: usize, // global ChimeraParameter index (incl. GENDER/AGE)
};

/// Which numeric value a press/drag gesture targets.
const ValueId = union(enum) {
    pitch, // the Hz display
    parameter: usize,
};

fn valueIdEq(a: ValueId, b: ValueId) bool {
    return switch (a) {
        .pitch => std.meta.activeTag(b) == .pitch,
        .parameter => |ap| switch (b) {
            .parameter => |bp| bp == ap,
            else => false,
        },
    };
}

/// Active numeric value drag (audio-plugin gesture): press on a value arms
/// it, vertical movement adjusts, release ends.
const ValueDrag = enum { none, pitch, parameter };

/// The single open popup, if any.
const Popup = enum { none, phoneme, pitch };

/// One UI view: all control/interaction state (the C-side opaque MCUI).
/// Everything instance-scoped runs through `host`; raylib window, frame
/// cadence and mouse/keyboard IO belong to the embedding app.
pub const App = struct {
    host: Host,

    head: c.ChimeraHead,
    head_acc: f32 = 1.0, // >= period: the head builds on the first frame

    params: [c.CHIMERA_PARAM_COUNT]f32 = @splat(0),

    phoneme_buf: [phoneme_cap:0]u8 = @splat(0),
    phoneme_valid: bool = false,

    // The engine's canonical 99-entry phoneme catalog, loaded once (the
    // entry strings are the engine's own static literals), the per-
    // dictionary member lists (canonical order, filtered by membership) and
    // the strip's ';'-joined labels. Fixed buffers; init fails cleanly on a
    // contract violation or an oversized catalog/label.
    entries: [selector_max_symbols]Entry = @splat(empty_entry),
    entry_count: usize = 0,
    dict_entries: [dicts.len][selector_max_symbols]usize = @splat(@splat(0)),
    dict_counts: [dicts.len]usize = @splat(0),
    dict_text: [dict_text_cap:0]u8 = @splat(0),
    /// The active dictionary (index into `dicts`, the strip's order): a
    /// top-level choice, never a peer of the manner categories.
    dict_index: c_int = 0,
    /// The selection: canonical catalog index 0..chimera_phoneme_count()-1.
    phoneme_index: c_int = 0,

    // pitch note list + precise-Hz field
    pitch_text: [224:0]u8 = @splat(0),
    pitch_index: c_int = pitch_default_midi - pitch_first_midi,
    pitch_scroll: c_int = 0,
    /// Note button label: the exact note name, or NOTE±N¢ for off-note Hz
    /// (UTF-8 cent sign; room for name + sign + digits + multibyte sign).
    note_label: [24:0]u8 = @splat(0),
    hz_buf: [hz_cap:0]u8 = @splat(0),
    hz_valid: bool = true,

    // phoneme popup: dictionary strip (above), category filter (left) ->
    // the active dictionary's filtered entries (right). filter_map keeps
    // each shown row's GLOBAL canonical catalog index so a pick always
    // selects exactly the chosen phoneme.
    category_text: [256:0]u8 = @splat(0), // "ALL;<engine category names>"
    phoneme_filter: c_int = 0, // 0 = ALL, 1..10 = engine category value + 1
    phoneme_filter_scroll: c_int = 0,
    filter_text: [selector_text_cap:0]u8 = @splat(0),
    filter_map: [selector_max_symbols]usize = @splat(0),
    filter_count: usize = 0,
    filter_pick_index: c_int = -1,
    filter_pick_scroll: c_int = 0,
    phoneme_cat_label: [24:0]u8 = @splat(0), // current phoneme's category
    /// Set when a host-side phoneme change was adopted while the phoneme
    /// popup was open (the popup's strip and panes are browsing state and
    /// are not touched then): the filter rebuild is deferred to the first
    /// frame the popup is closed again.
    filter_stale: bool = false,

    // gender/age live in params (owned by the XY pad + its inline readouts;
    // the old cycling body combo is gone). While body_mix_enabled is false
    // the host sync forces both mirrors to 0, so the pad and the readouts
    // always show the fixed-male Male/Adult state.
    category: c_int = 0, // active tab: VOICE/TONGUE/MOUTH

    popup: Popup = .none, // the single open popup, if any

    /// The one text-focus owner (Hz / one inline parameter editor).
    focus: Focus = .none,
    /// Buffer of the focused inline parameter editor (shortest round-trip
    /// float text).
    param_edit_buf: [hz_cap:0]u8 = @splat(0),
    param_edit_valid: bool = true,
    /// Engine range of the focused parameter editor, cached at edit start
    /// (drives the minus/percent filter and the drag mapping).
    edit_min: f32 = 0,
    edit_max: f32 = 1,

    // numeric value drag gesture (vertical hold on a value)
    drag: ValueDrag = .none,
    drag_param: usize = 0,
    drag_start_y: f32 = 0,
    drag_start_hz: f32 = 0,
    drag_start_val: f32 = 0,
    drag_min: f32 = 0,
    drag_max: f32 = 1,
    drag_moved: bool = false,
    // double-click detection for the inline editors
    last_press: ?ValueId = null,
    last_press_t: f64 = 0,
    last_press_was_drag: bool = false,
    /// Press-origin lockout: true from a fresh left press that did NOT begin
    /// inside an active grid slider (or when a popup/capture/text editor owns
    /// the gesture) until the button is released — the slider grid stays
    /// GuiLocked for that span so held-pointer entry cannot engage a slider.
    slider_lockout: bool = false,

    holding: bool = false,
    quiet_for: f32 = 0, // seconds since the host last reported started
    xy_dragging: bool = false, // left button captured by the body-mix pad

    /// MCUIHost.parameter_gesture bookkeeping. gesture_param is the ONE
    /// continuous single-parameter gesture (an armed value drag, or the
    /// grid slider's press — TN2104 mouse-down — through release);
    /// xy_gesture mirrors
    /// xy_dragging (gender and age begin together on pad capture). Wheel
    /// steps and accepted inline text commits carry a synchronous one-shot
    /// begin+end pair instead and never touch this state. Pitch is not
    /// automatable and never gestures; syncFromHost, initialization and
    /// non-finite recovery never gesture.
    gesture_param: ?usize = null,
    xy_gesture: bool = false,

    /// The cursor request this view last pushed through SetMouseCursor
    /// (null until the first frame). The call happens only on a change:
    /// raylib's GLFW backend builds a fresh standard cursor object per
    /// non-default call, so an every-frame call would churn cursor objects
    /// for no effect. Per-view state on purpose: the AU host snapshots
    /// CORE.Input.Mouse.cursor with each view's CoreData, so a view that
    /// skips the call still re-imports its own request every frame.
    cursor_requested: ?c_int = null,

    /// Audio-side status line: true while the embedding app's audio path is
    /// up. The standalone main sets it from its raylib stream (false shows
    /// the "AUDIO OFF" line exactly as before); the AU host never needs to
    /// call — its preview audio flows through the AU render, so the default
    /// is up.
    audio_ok: bool = true,

    /// Standalone-only virtual-MIDI control visibility (the toggle and its
    /// status panel in the right column's bottom transport row). Hidden
    /// until the standalone main reveals it through setVirtualMidiStatus;
    /// the AU host
    /// never calls, so its slot stays blank — every other part of the layout
    /// is shared. `vm_enabled` is the endpoint's ACTUAL state: the toggle
    /// visual always starts from it, and a click only records the one-shot
    /// `vm_toggle` request for main to apply and report back — the stored
    /// state (and so the visual) never optimistically flips, so the control
    /// cannot drift from reality. The status line is App-owned NUL-
    /// terminated storage; setVirtualMidiStatus copies into it, nothing
    /// borrowed survives the call.
    vm_visible: bool = false,
    vm_enabled: bool = false,
    vm_toggle: bool = false,
    vm_status: [vm_status_cap:0]u8 = @splat(0),

    /// ';'-joined pitch note names, built once (C2..C5).
    fn initPitchText(self: *App) void {
        var len: usize = 0;
        for (0..pitch_count) |i| {
            const midi: i32 = pitch_first_midi + @as(i32, @intCast(i));
            var name_buf: [8]u8 = undefined;
            const name = std.fmt.bufPrint(&name_buf, "{s}{d}", .{
                note_names[@intCast(@mod(midi, 12))],
                @divFloor(midi, 12) - 1,
            }) catch unreachable;
            @memcpy(self.pitch_text[len .. len + name.len], name);
            len += name.len;
            self.pitch_text[len] = ';';
            len += 1;
        }
        self.pitch_text[len - 1] = 0; // last separator becomes the terminator
    }

    fn setHzText(self: *App, hz: f32) void {
        const s = std.fmt.bufPrint(&self.hz_buf, "{d:.2}", .{hz}) catch return;
        self.hz_buf[s.len] = 0;
    }

    /// Label the note button for a pitch: exactly the nearest note when the
    /// value lands within half a cent of it, otherwise `NOTE±N¢` so custom /
    /// microtonal Hz is visible. Pure display: no host call.
    fn labelNote(self: *App, hz: f32) void {
        const midi_f = 69.0 + 12.0 * std.math.log2(hz / 440.0);
        const nearest_f = @round(midi_f);
        const nearest: i32 = @intFromFloat(nearest_f);
        const cents = (midi_f - nearest_f) * 100.0;
        const name = note_names[@intCast(@mod(nearest, 12))];
        const octave = @divFloor(nearest, 12) - 1;
        if (@abs(cents) < 0.5) {
            const s = std.fmt.bufPrint(&self.note_label, "{s}{d}", .{ name, octave }) catch return;
            self.note_label[s.len] = 0;
        } else {
            const cents_abs: i32 = @intFromFloat(@round(@abs(cents)));
            const sign: u8 = if (cents >= 0) '+' else '-';
            const s = std.fmt.bufPrint(&self.note_label, "{s}{c}{d}¢", .{ name, sign, cents_abs }) catch return;
            self.note_label[s.len] = 0;
        }
    }

    /// The single pitch-setting path: send Hz to the host, then label the
    /// note button (labelNote). Valid Hz commits and note picks both route
    /// through here; invalid Hz never reaches this function.
    fn setPitch(self: *App, hz: f32) void {
        self.host.set_pitch(self.host.context, hz);
        self.labelNote(hz);
    }

    /// Load the engine's canonical phoneme catalog (chimera_phoneme_count/
    /// ipa/xsampa/arpabet — instance-free engine metadata, direct call) into
    /// the fixed entries, build every dictionary's member list (proving each
    /// dictionary's FULL joined label list fits, so no runtime rebuild can
    /// truncate), join the strip labels, and select the default phoneme
    /// ("AA") wherever the catalog keeps it. Returns false on a clean
    /// contract failure (empty/oversized catalog, NULL/empty/oversized or
    /// non-ASCII display text, a label or list over its fixed capacity). The
    /// buffers are stable for raygui's splitters across frames.
    fn initCatalog(self: *App) bool {
        const count: usize = @intCast(c.chimera_phoneme_count());
        if (count == 0) {
            std.debug.print("phoneme catalog is empty\n", .{});
            return false;
        }
        if (count > selector_max_symbols) {
            std.debug.print("phoneme catalog ({d}) exceeds the selector capacity ({d})\n", .{ count, selector_max_symbols });
            return false;
        }
        for (0..count) |i| {
            const ipa_ptr = c.chimera_phoneme_ipa(@intCast(i));
            const xs_ptr = c.chimera_phoneme_xsampa(@intCast(i));
            const arpa_ptr = c.chimera_phoneme_arpabet(@intCast(i));
            if (ipa_ptr == null or xs_ptr == null) {
                std.debug.print("phoneme catalog entry {d} is missing its IPA or X-SAMPA\n", .{i});
                return false;
            }
            const ipa = std.mem.span(@as([*:0]const u8, @ptrCast(ipa_ptr)));
            const xs = std.mem.span(@as([*:0]const u8, @ptrCast(xs_ptr)));
            const arpa: ?[]const u8 = if (arpa_ptr == null)
                null
            else
                std.mem.span(@as([*:0]const u8, @ptrCast(arpa_ptr)));
            if (ipa.len == 0 or ipa.len >= phoneme_cap or xs.len == 0) {
                std.debug.print("phoneme catalog entry {d} does not fit the phoneme buffer\n", .{i});
                return false;
            }
            // raylib's default font draws printable ASCII only: refuse a
            // catalog whose display forms would need a font (IPA itself is
            // never drawn, only sent to the host/engine).
            for (xs) |ch| {
                if (ch < 0x20 or ch > 0x7e) {
                    std.debug.print("phoneme catalog entry {d}'s X-SAMPA is not printable ASCII\n", .{i});
                    return false;
                }
            }
            if (arpa) |a| {
                if (a.len == 0) {
                    std.debug.print("phoneme catalog entry {d} has an empty ARPAbet spelling\n", .{i});
                    return false;
                }
                for (a) |ch| {
                    if (ch < 'A' or ch > 'Z') {
                        std.debug.print("phoneme catalog entry {d}'s ARPAbet is not uppercase ASCII\n", .{i});
                        return false;
                    }
                }
            }
            // The catalog's own contract: every entry's canonical IPA is
            // accepted by the resolver (the engine tests prove it for the
            // real catalog; refuse one that drifts).
            if (!asBool(c.chimera_phoneme_valid(ipa.ptr))) {
                std.debug.print("phoneme catalog entry {d}'s IPA is not accepted by the resolver\n", .{i});
                return false;
            }
            self.entries[i] = .{ .ipa = ipa, .xsampa = xs, .arpabet = arpa };
        }
        self.entry_count = count;
        // the dictionaries' member lists, in canonical order — and the
        // worst-case proof: each dictionary's whole joined label list must
        // fit the pane buffer before the first frame
        for (dicts, 0..) |d, di| {
            var label_buf: [row_label_cap]u8 = undefined;
            var n: usize = 0;
            var len: usize = 0;
            for (0..count) |i| {
                if (!dictIncludes(d.lens, self.entries[i])) continue;
                const label = dictRowLabel(&label_buf, d.lens, self.entries[i]);
                if (label.len == 0 or len + label.len + 1 >= selector_text_cap or n >= selector_max_symbols) {
                    std.debug.print("dictionary {d}'s list exceeds a fixed capacity\n", .{di});
                    return false;
                }
                self.dict_entries[di][n] = i;
                n += 1;
                len += label.len + 1;
            }
            self.dict_counts[di] = n;
        }
        // the strip's ';'-joined labels (capacity proven at comptime)
        var dlen: usize = 0;
        for (dicts) |d| {
            @memcpy(self.dict_text[dlen .. dlen + d.label.len], d.label);
            dlen += d.label.len;
            self.dict_text[dlen] = ';';
            dlen += 1;
        }
        self.dict_text[dlen - 1] = 0; // last separator becomes the terminator
        // the default phoneme ("AA"), wherever the catalog keeps it
        const def = c.chimera_phoneme_index("AA");
        self.phoneme_index = if (def >= 0) def else 0;
        return true;
    }

    /// Point the bounded NUL-terminated phoneme buffer at the selected
    /// entry's canonical IPA (what the host receives on select/preview),
    /// refresh validity and the category label. No host call, no allocation.
    fn loadSelectedPhoneme(self: *App) void {
        const idx: usize = @intCast(@max(self.phoneme_index, 0));
        if (idx >= self.entry_count) return;
        const ipa = self.entries[idx].ipa;
        const n = @min(ipa.len, phoneme_cap - 1);
        @memcpy(self.phoneme_buf[0..n], ipa[0..n]);
        self.phoneme_buf[n] = 0;
        self.phoneme_valid = asBool(c.chimera_phoneme_valid(&self.phoneme_buf));
        self.refreshPhonemeCategory();
    }

    /// A phoneme list pick: the caller has set phoneme_index to the picked
    /// canonical catalog index; adopt it into the buffer and tell the host
    /// which canonical IPA is now selected (both hosts emit the pronunciation
    /// NRPN for an explicit selection: the plugin through its render output,
    /// the standalone through its virtual source when enabled). Which
    /// dictionary displayed the pick is irrelevant on the wire. No
    /// allocation.
    fn applyPhonemePick(self: *App) void {
        const idx: usize = @intCast(@max(self.phoneme_index, 0));
        if (idx >= self.entry_count) return;
        self.loadSelectedPhoneme();
        if (!self.phoneme_valid) return;
        self.host.select_phoneme(self.host.context, &self.phoneme_buf);
    }

    /// A pitch list pick: sound the note's Hz, mirror it into the precise-Hz
    /// field and relabel the note button through the shared pitch helper.
    fn applyPitchPick(self: *App) void {
        const idx: usize = @intCast(self.pitch_index);
        if (idx >= pitch_count) return;
        const hz = midiToHz(pitchMidi(self.pitch_index));
        self.setPitch(hz);
        self.setHzText(hz);
    }

    /// Category name of the current phoneme (engine metadata, works for
    /// direct IPA input too) into phoneme_cat_label; empty when invalid or
    /// unknown. Fixed buffer, no allocation.
    fn refreshPhonemeCategory(self: *App) void {
        self.phoneme_cat_label[0] = 0;
        if (!self.phoneme_valid) return;
        var info = std.mem.zeroes(c.ChimeraPhonemeInfo);
        if (c.chimera_phoneme_info(&self.phoneme_buf, &info) != 0) return;
        const name = spanOr(c.chimera_phoneme_category_name(@intCast(info.category)), "");
        const n = @min(name.len, self.phoneme_cat_label.len - 1);
        @memcpy(self.phoneme_cat_label[0..n], name[0..n]);
        self.phoneme_cat_label[n] = 0;
    }

    /// Rebuild the right pane's filtered list for the ACTIVE dictionary: the
    /// dictionary's entries whose engine category matches the filter
    /// (0 = ALL), each row labeled through the dictionary's lens, keeping
    /// every shown row's GLOBAL canonical catalog index in filter_map so a
    /// pick always selects exactly the chosen phoneme. Runs on init,
    /// dictionary and category changes only; fixed buffers, no allocation
    /// (init proved each dictionary's full list fits, so the break below is
    /// a backstop that cannot trigger). The result is ALWAYS a valid
    /// NUL-terminated list — an empty one too (the ARPABET dictionary has
    /// no tap/trill rows): the pane must clear, never keep the previous
    /// rebuild's rows, and filter_count alone never clears raygui's joined
    /// text.
    fn rebuildPhonemeFilter(self: *App, filter: c_int) void {
        const d: usize = @intCast(std.math.clamp(self.dict_index, 0, @as(c_int, @intCast(dicts.len - 1))));
        var label_buf: [row_label_cap]u8 = undefined;
        var len: usize = 0;
        var n: usize = 0;
        for (self.dict_entries[d][0..self.dict_counts[d]]) |ci| {
            const e = self.entries[ci];
            if (filter != 0) {
                var info = std.mem.zeroes(c.ChimeraPhonemeInfo);
                if (c.chimera_phoneme_info(e.ipa.ptr, &info) != 0) continue;
                // Filter values are engine category value + 1 (0 is ALL);
                // the header declares the categories 0..9 in order.
                if (info.category != @as(c_uint, @intCast(filter - 1))) continue;
            }
            const label = dictRowLabel(&label_buf, dicts[d].lens, e);
            if (label.len == 0 or len + label.len + 1 >= selector_text_cap or n >= selector_max_symbols) break;
            self.filter_map[n] = ci;
            n += 1;
            @memcpy(self.filter_text[len .. len + label.len], label);
            len += label.len;
            self.filter_text[len] = ';';
            len += 1;
        }
        // Terminate a valid list in BOTH cases: the empty filtered set
        // (ARPABET + tap/trill) must blank the pane, not leave the previous
        // rebuild's rows visible.
        if (len > 0) {
            self.filter_text[len - 1] = 0; // the last separator becomes the terminator
        } else {
            self.filter_text[0] = 0; // the empty list's terminator, right away
        }
        self.filter_count = n;
        // Deterministic guard over the invariant above: a rebuild always
        // leaves a NUL exactly here (empty or not). Debug/ReleaseSafe trips
        // the moment a rebuild lets stale rows through again.
        std.debug.assert(self.filter_text[if (n == 0) 0 else len - 1] == 0);
        self.filter_pick_scroll = 0;
        // highlight the current phoneme's position in the filtered list
        // (absent when the active dictionary does not carry it)
        self.filter_pick_index = -1;
        const current: usize = @intCast(@max(self.phoneme_index, 0));
        for (0..n) |k| {
            if (self.filter_map[k] == current) {
                self.filter_pick_index = @intCast(k);
                break;
            }
        }
    }

    /// Build the left pane's category list once: "ALL" plus the ten engine
    /// category names. Returns false on a clean contract failure.
    fn initCategoryText(self: *App) bool {
        @memcpy(self.category_text[0..3], "ALL");
        var len: usize = 3;
        self.category_text[len] = ';';
        len += 1;
        for (0..10) |i| {
            const name = spanOr(c.chimera_phoneme_category_name(@intCast(i)), "");
            if (name.len == 0) {
                std.debug.print("phoneme category {d} has no name\n", .{i});
                return false;
            }
            if (len + name.len + 1 >= self.category_text.len) {
                std.debug.print("phoneme category list exceeds its buffer\n", .{});
                return false;
            }
            @memcpy(self.category_text[len .. len + name.len], name);
            len += name.len;
            self.category_text[len] = ';';
            len += 1;
        }
        self.category_text[len - 1] = 0; // last separator becomes the terminator
        return true;
    }

    /// Activate a text focus, committing/defocusing whatever was editing
    /// before: defocusAll handles EVERY previous owner (Hz commits a valid
    /// pending entry, an inline parameter editor commits through the host
    /// with read-back, phoneme defocuses), so switching fields never silently
    /// loses typed text. No recursion: defocusAll leaves focus = .none and
    /// the new focus is assigned afterwards.
    fn activateFocus(self: *App, new_focus: Focus) void {
        self.defocusAll();
        self.focus = new_focus;
    }

    fn startHold(self: *App) void {
        if (!self.phoneme_valid) return;
        // Only treat the hold as held when the host actually accepted the
        // phoneme (0 = CHIMERA_OK; the standalone wrapper is chimera_start,
        // the plugin host starts its render-thread preview). The preview
        // sounds at the host's current pitch.
        const hz = self.host.get_pitch(self.host.context);
        if (self.host.start_preview(self.host.context, &self.phoneme_buf, hz) != 0) return;
        self.holding = true;
        self.quiet_for = 0;
    }

    /// The engine's non-finite watchdog recovery, mirrored on the UI side:
    /// the engine OWNER (standalone main, plugin render thread) resets its
    /// engine around this call; the UI drops the hold, treats the release
    /// tail as already spent (a watchdog trip has no release tail) and
    /// re-reads every parameter through the host. No allocation.
    fn recoverAfterNonfinite(self: *App) void {
        self.holding = false;
        self.quiet_for = release_tail_s;
        for (0..c.CHIMERA_PARAM_COUNT) |i| {
            self.params[i] = self.host.get_parameter(self.host.context, paramIdx(i));
        }
    }

    fn stopHold(self: *App) void {
        if (!self.holding) return;
        self.host.stop_preview(self.host.context);
        self.holding = false;
        self.quiet_for = 0; // the release tail starts now
    }

    /// Start editing parameter pi's value inline (the explicit double-click
    /// action): commit/defocus whatever is editing, cache the engine range
    /// for the syntax filter, and seed the buffer with the parameter's
    /// current value at full round-trip precision.
    fn beginParamEdit(self: *App, pi: usize) void {
        self.defocusAll();
        c.chimera_parameter_range(paramAt(pi), &self.edit_min, &self.edit_max);
        self.focus = .{ .parameter = pi };
        const s = std.fmt.bufPrint(&self.param_edit_buf, "{d}", .{self.params[pi]}) catch return;
        self.param_edit_buf[s.len] = 0;
        self.param_edit_valid = true;
    }

    /// Start editing the Hz field (the explicit double-click action): the
    /// buffer is seeded from the host's actual pitch so the editor and the
    /// engine agree before the first keystroke.
    fn beginHzEdit(self: *App) void {
        self.activateFocus(.hz);
        self.setHzText(self.host.get_pitch(self.host.context));
    }

    // --------------------------------- parameter gestures (MCUIHost) -----

    /// Emit MCUIHost.parameter_gesture begin (phase 0).
    fn gestureBegin(self: *App, pi: usize) void {
        self.host.parameter_gesture(self.host.context, paramIdx(pi), 0);
    }

    /// Emit MCUIHost.parameter_gesture end (phase 1).
    fn gestureEnd(self: *App, pi: usize) void {
        self.host.parameter_gesture(self.host.context, paramIdx(pi), 1);
    }

    /// Begin the continuous single-parameter gesture (an armed value drag
    /// or the grid slider's mouse-down): a bracket already open for
    /// THIS parameter stays open — one engagement is ONE gesture, so every
    /// further changed slider frame flows inside it without re-beginning
    /// (the host sees one begin/end pair per engagement, never the old
    /// per-frame end+begin flapping) — while any other leftover tracking
    /// ends first — unreachable under the single-capture model, kept so a
    /// gesture can never leak across another capture beginning — then
    /// begin emits. pub for gui/src/ui_gesture_test.zig, which drives
    /// the exact drawControls call sequence headlessly.
    pub fn continuousGestureBegin(self: *App, pi: usize) void {
        if (self.gesture_param) |gp| {
            if (gp == pi) return;
        }
        self.endContinuousGesture();
        self.gesture_param = pi;
        self.gestureBegin(pi);
    }
    /// End the continuous single-parameter gesture, if one is active (a
    /// second end on a closed bracket is a no-op). pub for
    /// gui/src/ui_gesture_test.zig, which drives the release path
    /// (drawControls ends the slider's bracket when the button is up).
    pub fn endContinuousGesture(self: *App) void {
        if (self.gesture_param) |pi| {
            self.gesture_param = null;
            self.gestureEnd(pi);
        }
    }

    /// Begin the XY pair gesture: gender and age begin together on pad
    /// capture (a capture needs a fresh press, so no continuous gesture can
    /// be active; the cleanup call is defensive only).
    fn xyGestureBegin(self: *App) void {
        self.endContinuousGesture();
        self.xy_gesture = true;
        self.gestureBegin(@intCast(c.CHIMERA_PARAM_GENDER));
        self.gestureBegin(@intCast(c.CHIMERA_PARAM_AGE));
    }

    /// End the XY pair gesture, if active.
    fn endXYGesture(self: *App) void {
        if (self.xy_gesture) {
            self.xy_gesture = false;
            self.gestureEnd(@intCast(c.CHIMERA_PARAM_GENDER));
            self.gestureEnd(@intCast(c.CHIMERA_PARAM_AGE));
        }
    }

    /// True when a one-shot change (wheel step, accepted inline text commit)
    /// must carry its own synchronous begin+end pair: no continuous gesture
    /// is active, or it belongs to another parameter (the pair then nests
    /// around this change). The same parameter's continuous bracket already
    /// covers the change, so no second pair is sent for it. One-shots never
    /// touch the continuous tracking.
    fn oneShotBracket(self: *App, pi: usize) bool {
        const active = self.gesture_param orelse return true;
        return active != pi;
    }

    /// Arm a vertical value drag on a numeric value (defocusing any editor).
    /// A parameter drag begins its gesture on arming; it ends on release,
    /// focus loss or mcui_cancel. Pitch drags are not automatable: no
    /// gesture is emitted for them.
    fn beginValueDrag(self: *App, id: ValueId, y: f32) void {
        self.defocusAll();
        // A fresh capture never overlaps a continuous gesture (it needs the
        // button the capture holds), but end any leftover tracking first so
        // nothing can leak across another drag beginning.
        self.endContinuousGesture();
        switch (id) {
            .pitch => {
                self.drag = .pitch;
                self.drag_start_hz = self.host.get_pitch(self.host.context);
            },
            .parameter => |pi| {
                c.chimera_parameter_range(paramAt(pi), &self.drag_min, &self.drag_max);
                self.drag = .parameter;
                self.drag_param = pi;
                self.drag_start_val = self.params[pi];
                self.gesture_param = pi;
                self.gestureBegin(pi);
            },
        }
        self.drag_start_y = y;
        self.drag_moved = false;
    }

    /// Commit the focused inline parameter editor: numeric input (percent
    /// converted for eligible 0..1 parameters) is sent to the host (which
    /// range-clamps), then read back so the UI shows the engine's actual
    /// value; invalid/partial input restores the engine value without
    /// applying. The accepted commit carries a one-shot gesture bracket;
    /// invalid/cancelled edits emit no events. The engine morphs a mix
    /// change, so gender/age commits keep the hold sounding. Defocuses.
    /// While the body mix is dormant a gender/age editor can never open,
    /// but a commit never reaches the host either: the fixed-male mirror
    /// value is restored instead (belt and braces behind the same flag).
    fn commitParamEdit(self: *App) void {
        const pi = switch (self.focus) {
            .parameter => |p| p,
            else => return,
        };
        const gender_idx: usize = @intCast(c.CHIMERA_PARAM_GENDER);
        const age_idx: usize = @intCast(c.CHIMERA_PARAM_AGE);
        if (!body_mix_enabled and (pi == gender_idx or pi == age_idx)) {
            self.params[pi] = 0;
            self.focus = .none;
            return;
        }
        const allow_percent = self.edit_min == 0.0 and self.edit_max == 1.0;
        if (parseNumeric(&self.param_edit_buf, allow_percent)) |v| {
            const bracket = self.oneShotBracket(pi);
            if (bracket) self.gestureBegin(pi);
            self.host.set_parameter(self.host.context, paramIdx(pi), v);
            self.params[pi] = self.host.get_parameter(self.host.context, paramIdx(pi));
            if (bracket) self.gestureEnd(pi);
        }
        // restore/refresh the buffer from the engine value either way
        const s = std.fmt.bufPrint(&self.param_edit_buf, "{d}", .{self.params[pi]}) catch return;
        self.param_edit_buf[s.len] = 0;
        self.focus = .none;
    }

    /// Nudge the pitch by semitone_steps (fractions give fine steps: 0.01 is
    /// one cent). Clamped, then the note/cent label and the visible Hz text
    /// follow through the shared pitch helper.
    fn nudgePitch(self: *App, semitone_steps: f32) void {
        const hz0 = self.host.get_pitch(self.host.context);
        const hz = std.math.clamp(hz0 * std.math.pow(f32, 2.0, semitone_steps / 12.0), 1.0, 10000.0);
        if (hz != hz0) {
            self.setPitch(hz);
            self.setHzText(hz);
        }
    }

    /// Nudge a parameter by delta (already scaled by the caller to the
    /// wanted fraction of the engine range). Host range-clamped and read
    /// back; the applied change carries a one-shot gesture bracket (none
    /// when this parameter's own continuous gesture already brackets it).
    /// Gender/age go through set_body_mix atomically; the engine morphs a
    /// mix change, so the hold keeps sounding.
    fn nudgeParameter(self: *App, pi: usize, wheel: f32, fine: bool) void {
        var min: f32 = 0;
        var max: f32 = 1;
        c.chimera_parameter_range(paramAt(pi), &min, &max);
        const step = (max - min) / @as(f32, if (fine) 1000.0 else 100.0);
        const v = std.math.clamp(self.params[pi] + wheel * step, min, max);
        if (v == self.params[pi]) return;
        const bracket = self.oneShotBracket(pi);
        if (bracket) self.gestureBegin(pi);
        const gender_idx: usize = @intCast(c.CHIMERA_PARAM_GENDER);
        const age_idx: usize = @intCast(c.CHIMERA_PARAM_AGE);
        if (pi == gender_idx or pi == age_idx) {
            const gv: f32 = if (pi == gender_idx) v else std.math.clamp(self.params[gender_idx], 0.0, 1.0);
            const av: f32 = if (pi == age_idx) v else std.math.clamp(self.params[age_idx], 0.0, 1.0);
            self.host.set_body_mix(self.host.context, gv, av);
        } else {
            self.host.set_parameter(self.host.context, paramIdx(pi), v);
        }
        self.params[pi] = self.host.get_parameter(self.host.context, paramIdx(pi));
        if (bracket) self.gestureEnd(pi);
    }

    /// Defocus whatever is editing, committing cleanly: Hz commits a valid
    /// pending entry (an invalid/partial entry restores the engine pitch),
    /// an inline parameter editor commits through the host (clamped, read
    /// back). Used on popup opens, category changes, XY-pad interactions and
    /// focus switches.
    fn defocusAll(self: *App) void {
        switch (self.focus) {
            .none => {},
            .hz => {
                if (parseHz(&self.hz_buf)) |hz| {
                    self.setPitch(hz);
                } else {
                    self.setHzText(self.host.get_pitch(self.host.context));
                }
            },
            .parameter => self.commitParamEdit(),
        }
        self.focus = .none;
    }

    /// Pull the host's current state into the view's mirrors so an open view
    /// follows host automation and incoming pronunciation NRPNs. Runs
    /// automatically at the start of every frame (and once after create); no
    /// separate host call exists for it, and it never writes back to the
    /// host (get_* only), so it cannot feed back into the host. UI-originated
    /// controls stay put because the host contract (ChimeraUI.h) is that
    /// mirrors update optimistically on enqueue.
    ///
    /// A live UI gesture owns its values and is exempt: a parameter being
    /// text-edited or value-dragged is skipped, gender/age are skipped
    /// during an XY-pad capture, and the pitch display is skipped while the
    /// Hz editor or a pitch drag is active. The hold is a pure mouse gesture:
    /// is_started is never read here, and a preview is never started or
    /// stopped by the sync. No parameter_gesture is ever emitted from the
    /// sync (nor from initialization or non-finite recovery): brackets wrap
    /// user-originated changes only.
    fn syncFromHost(self: *App) void {
        // Parameters: everything except what a live gesture owns.
        const editing: ?usize = switch (self.focus) {
            .parameter => |pi| pi,
            else => null,
        };
        const dragging: ?usize = if (self.drag == .parameter) self.drag_param else null;
        const xy_capture = self.xy_dragging;
        const gender_idx: usize = @intCast(c.CHIMERA_PARAM_GENDER);
        const age_idx: usize = @intCast(c.CHIMERA_PARAM_AGE);
        for (0..c.CHIMERA_PARAM_COUNT) |i| {
            if (editing != null and editing.? == i) continue;
            if (dragging != null and dragging.? == i) continue;
            if (xy_capture and (i == gender_idx or i == age_idx)) continue;
            self.params[i] = self.host.get_parameter(self.host.context, paramIdx(i));
        }
        // Dormant body mix: the two mirrors are pinned to the fixed-male
        // 0 values no matter what the host holds (host automation cannot
        // move a control that no longer exists), so every readout and the
        // pad point show Male/Adult. No gesture can own them while
        // disabled (capture/drag/edit arming is gated off), so the force
        // cannot fight a live interaction.
        if (!body_mix_enabled) {
            self.params[gender_idx] = 0;
            self.params[age_idx] = 0;
        }

        // Pitch: display + note label from the host — never host.set_pitch.
        // The Hz editor and the pitch drag own the display while active; the
        // note-list selection (pitch_index) is popup browsing state and is
        // never moved by the sync.
        const hz_editing = std.meta.activeTag(self.focus) == .hz;
        const pitch_dragging = self.drag == .pitch;
        if (!hz_editing and !pitch_dragging) {
            const hz = self.host.get_pitch(self.host.context);
            self.setHzText(hz);
            self.labelNote(hz);
        }

        // Phoneme: adopt the host's selected canonical catalog index (its
        // mirror of select_phoneme and of incoming NRPNs) WITHOUT emitting
        // select_phoneme. Out-of-range indices are ignored.
        const idx = self.host.get_phoneme(self.host.context);
        const count: c_int = @intCast(self.entry_count);
        if (idx >= 0 and idx < count and idx != self.phoneme_index) {
            self.phoneme_index = idx;
            self.loadSelectedPhoneme();
            // The popup's strip and panes are browsing state: refresh the
            // filter's highlight only while the popup is closed (rebuilding
            // resets its scroll, which would yank an open browse);
            // otherwise defer the rebuild.
            if (self.popup == .none) {
                self.rebuildPhonemeFilter(self.phoneme_filter);
            } else {
                self.filter_stale = true;
            }
        }

        // A phoneme change adopted during an open popup: catch the filter up
        // on the first frame the popup is closed again.
        if (self.filter_stale and self.popup == .none) {
            self.rebuildPhonemeFilter(self.phoneme_filter);
            self.filter_stale = false;
        }
    }
};

/// The opaque handle exported to C as `MCUI *` (ChimeraUI.h). One instance
/// is one UI view's complete state; the embedding app creates one per view.
pub const Mcui = App;

// ------------------------------------------------------------------ layout

const Ui = struct {
    head_card: c.Rectangle,
    head_view: c.Rectangle,
    xy_pad: c.Rectangle, // gender (x, M->F) / age (y, adult->child) pad
    gender_box: c.Rectangle, // inline gender readout/editor
    age_box: c.Rectangle, // inline age readout/editor
    phoneme_button: c.Rectangle, // green press-and-hold-to-sound button
    select_box: c.Rectangle, // SELECT button (opens the categorized popup)
    /// Standalone-only virtual-MIDI toggle (x166,y374,150x22 — the right
    /// column's bottom transport row, drawn only when vm_visible; the AU
    /// leaves the slot blank). Its rectangle overlaps no popup (the phoneme
    /// popup ends at y318, the pitch popup at y328), so its input locks for
    /// captures only (drawControls).
    vm_toggle_box: c.Rectangle,
    /// The toggle's noninteractive status panel (x324,y374,308x22, an 8px
    /// gap right of the toggle; "OFF", "UNAVAILABLE" or the endpoint name,
    /// centered) — plain drawing, no input.
    vm_status_box: c.Rectangle,
    /// The PITCH/HZ note button (left pitch row, x8,y332,54x22).
    note_box: c.Rectangle,
    /// The exact-Hz display/editor (left pitch row, x66,y332,92x22; right
    /// edge 158 aligns with the left column).
    hz_box: c.Rectangle,
    tabs_box: c.Rectangle,
    sliders: [grid_max]c.Rectangle,
    /// Height reserved above each slider for its name/unit label; the label
    /// font size that fits it.
    label_h: f32,
    label_px: c_int,
    /// The PITCH/HZ labels' geometry (drawn at their boxes' x): y322 font8,
    /// 2px above the pitch boxes at y332 and 2px below the age row
    /// ending y316.
    transport_label_y: c_int,
    transport_label_px: c_int,
    /// The green hold button's text rows (pixel offsets inside the 40px
    /// button): ARPAbet spelling 13px, X-SAMPA 10px below it, manner 9px at
    /// the bottom — or the X-SAMPA primary 16px with the manner 10px in
    /// IPA mode.
    hold_arpa_y: f32,
    hold_xs_y: f32,
    hold_cat_y: f32,
    hold_ipa_y: f32,
    hold_ipa_cat_y: f32,

    fn compute() Ui {
        var self: Ui = undefined;
        self.head_card = .{ .x = card_x, .y = 6, .width = card_w, .height = 184 };
        self.head_view = .{
            .x = card_x + 5,
            .y = 6 + head_title_h + 2,
            .width = head_view_w,
            .height = head_view_h,
        };
        // XY pad below the (compact) head card, then the full-label gender /
        // age readout rows; the green phoneme hold button and SELECT share
        // the bottom row.
        self.xy_pad = .{ .x = card_x, .y = 192, .width = card_w, .height = 66 };
        self.gender_box = .{ .x = 48, .y = 274, .width = 102, .height = 20 };
        self.age_box = .{ .x = 48, .y = 296, .width = 102, .height = 20 };
        // Green/select pronunciation row of the left column (fixed 150px):
        // hold button x8..96, 4px gap, SELECT x100..158, both 40px tall at
        // y356 (ending y396, a 4px bottom margin; 2px below the pitch boxes
        // ending y354). Both fit their
        // labels ("SELECT" at raygui's default 10px ≈ 38px; the longest
        // category name ≈ 66px inside the 88px button).
        self.phoneme_button = .{ .x = card_x, .y = 356, .width = 88, .height = 40 };
        self.select_box = .{ .x = card_x + 92, .y = 356, .width = 58, .height = 40 };
        // The right column's bottom transport row: the standalone-only
        // virtual-MIDI toggle and its status panel (toggle x166..316, 8px
        // gap, panel x324..632, y374..396 — a 4px bottom margin, below the
        // deliberate y326..374 gap that closes the column; the AU never
        // calls setVirtualMidiStatus, so the whole row stays blank there) —
        self.vm_toggle_box = .{ .x = right_x, .y = 374, .width = 150, .height = 22 };
        self.vm_status_box = .{ .x = right_x + 158, .y = 374, .width = 308, .height = 22 };
        // — and the left column's pitch row sits between the age row
        // (ending y316) and the pronunciation row: labels at y322 (2px
        // above the boxes), note x8..62 y332..354, 4px gap, Hz x66..158
        // (the left column's right edge).
        self.note_box = .{ .x = 8, .y = 332, .width = 54, .height = 22 };
        self.hz_box = .{ .x = 66, .y = 332, .width = 92, .height = 22 };
        self.transport_label_y = 322;
        self.transport_label_px = 8;
        self.hold_arpa_y = 2;
        self.hold_xs_y = 16;
        self.hold_cat_y = 28;
        self.hold_ipa_y = 3;
        self.hold_ipa_cat_y = 25;
        // Right column, top to bottom ("other things, space, VIRTUAL
        // MIDI"): the category tab strip at the very top (y20..44, 8px
        // above the grid's first labels), then the slider grid (base y52:
        // labels there, slider rects from y66, last rect ending y326), then
        // the deliberate empty gap down to the transport row at y374 (the
        // AUDIO OFF warning parks there when it is showing).
        self.tabs_box = .{ .x = 166, .y = 20, .width = 300, .height = 24 };
        self.label_h = 14;
        self.label_px = 12;
        for (0..grid_max) |i| {
            const col = i / grid_rows;
            const row = i % grid_rows;
            self.sliders[i] = .{
                .x = right_x + @as(f32, @floatFromInt(col)) * (col_w + 16),
                .y = 52 + @as(f32, @floatFromInt(row)) * row_h + self.label_h,
                .width = col_w,
                .height = 20,
            };
        }
        return self;
    }
};

/// Maps the head bounds (body cm) into a view rectangle (y flips: the view
/// is y-up, the screen y-down). Keeps aspect and centers, so the whole
/// measured head fits the card.
const ViewMap = struct {
    scale: f32,
    cx: f32,
    cy: f32,
    mid_x: f32,
    mid_y: f32,

    fn init(panel: c.Rectangle) ViewMap {
        const vw = view_x1 - view_x0;
        const vh = view_y1 - view_y0;
        const scale = @min(panel.width * 0.92 / vw, panel.height * 0.92 / vh);
        return .{
            .scale = scale,
            .cx = panel.x + panel.width / 2,
            .cy = panel.y + panel.height / 2,
            .mid_x = (view_x0 + view_x1) / 2.0,
            .mid_y = (view_y0 + view_y1) / 2.0,
        };
    }

    fn toScreen(self: ViewMap, p: c.ChimeraPoint) c.Vector2 {
        return .{
            .x = self.cx + (p.x - self.mid_x) * self.scale,
            .y = self.cy - (p.y - self.mid_y) * self.scale,
        };
    }
};

// ------------------------------------------------------------------- update

fn update(app: *App, ui: *const Ui, dt: f32) void {
    // Hold-to-sound: start on mouse press inside the button — but not while
    // a popup is open, so list clicks never sound the engine; stop on
    // release anywhere (including outside the button), on focus loss, and on
    // close (after the loop). GuiButton's click-on-release is deliberately
    // not used for the gesture.
    const mouse = c.GetMousePosition();
    if (!app.holding and app.popup == .none and
        c.IsMouseButtonPressed(c.MOUSE_BUTTON_LEFT) and
        c.CheckCollisionPointRec(mouse, ui.phoneme_button))
    {
        app.startHold();
    }
    if (app.holding and (c.IsMouseButtonReleased(c.MOUSE_BUTTON_LEFT) or !c.IsWindowFocused())) {
        app.stopHold();
    }

    // Focus loss and window close cancel transient capture cleanly (the
    // hold stops above; the pad drag and any popup close without applying
    // anything). Active gestures end with their capture and the armed drag
    // cancels like mcui_cancel does, so a regained focus can never resume a
    // drag outside its gesture bracket.
    if (!c.IsWindowFocused()) {
        app.endXYGesture();
        app.xy_dragging = false;
        app.endContinuousGesture();
        app.drag = .none;
        app.popup = .none;
    }

    // Tail/idle bookkeeping for the (standalone) audio refill.
    if (asBool(app.host.is_started(app.host.context))) {
        app.quiet_for = 0;
    } else {
        app.quiet_for += dt;
    }

    // Rebuild the head at a bounded rate.
    app.head_acc += dt;
    if (app.head_acc >= 1.0 / head_rebuild_hz) {
        app.head_acc = 0;
        _ = app.host.build_head(app.host.context, &app.head);
    }
}

// --------------------------------------------------------------------- draw

fn drawPath(map: ViewMap, path: *const c.ChimeraPath, closed: bool, color: Color) void {
    const n: usize = @intCast(@min(@max(path.count, 0), c.CHIMERA_HEAD_POINTS));
    if (n < 2) return;
    var pts: [c.CHIMERA_HEAD_POINTS]c.Vector2 = undefined;
    for (0..n) |i| pts[i] = map.toScreen(path.points[i]);
    c.DrawLineStrip(&pts, @intCast(n), color);
    if (closed) c.DrawLineV(pts[n - 1], pts[0], color);
}

fn drawVertebrae(map: ViewMap, head: *const c.ChimeraHead) void {
    var i: usize = 0;
    while (i < head.vertebrae_count and i < 9) : (i += 1) {
        const a = map.toScreen(head.vertebrae[i][0]);
        const b = map.toScreen(head.vertebrae[i][1]);
        const rect = c.Rectangle{
            .x = @min(a.x, b.x),
            .y = @min(a.y, b.y),
            .width = @abs(a.x - b.x),
            .height = @abs(a.y - b.y),
        };
        c.DrawRectangleLinesEx(rect, 1, col_vertebrae);
    }
}

/// The compact head card: title, then the clipped, aspect-preserving head
/// view. Every head path (and eye/vertebrae) draws inside the same scissor.
fn drawHead(app: *const App, ui: *const Ui) void {
    const card = ui.head_card;
    c.DrawRectangleRec(card, col_panel);
    c.DrawRectangleLinesEx(card, 1, col_panel_border);
    c.DrawText("HEAD", @intFromFloat(card.x + 5), @intFromFloat(card.y + 3), 10, col_text_dim);

    const view = ui.head_view;
    c.BeginScissorMode(@intFromFloat(view.x), @intFromFloat(view.y), @intFromFloat(view.width), @intFromFloat(view.height));

    const map = ViewMap.init(view);
    const head = &app.head;

    // Back to front: spine, throat, skull, brain, nasal, mouth, face.
    drawVertebrae(map, head);
    for (0..2) |k| drawPath(map, &head.trachea[k], false, col_trachea);
    drawPath(map, &head.skull, true, col_skull);
    drawPath(map, &head.brain, true, col_brain);
    drawPath(map, &head.sulcus, false, col_sulcus);
    drawPath(map, &head.nasal, true, col_nasal);
    drawPath(map, &head.palate, false, col_palate);
    drawPath(map, &head.velum, false, col_velum);
    drawPath(map, &head.airway, true, col_airway);
    drawPath(map, &head.tongue, true, col_tongue);
    drawPath(map, &head.upper_teeth, true, col_teeth);
    drawPath(map, &head.lower_teeth, true, col_teeth);
    drawPath(map, &head.upper_lip, true, col_upper_lip);
    drawPath(map, &head.lower_lip, true, col_lower_lip);
    drawPath(map, &head.jaw, false, col_jaw);
    drawPath(map, &head.skin, true, col_skin);

    const eye = map.toScreen(head.eye_center);
    c.DrawEllipseV(eye, head.eye_rx * map.scale, head.eye_ry * map.scale, col_eye);
    c.DrawEllipseLinesV(eye, head.eye_rx * map.scale, head.eye_ry * map.scale, col_eye_rim);
    c.EndScissorMode();
}

/// "name (unit)" written into buf, NUL-terminated there, so callers can
/// truncate against it safely. Falls back to "?" on NULL / overflow.
fn paramLabel(buf: []u8, i: usize) []const u8 {
    const name = spanOr(c.chimera_parameter_name(paramAt(i)), "?");
    const unit = spanOr(c.chimera_parameter_unit(paramAt(i)), "");
    const s = if (unit.len == 0)
        std.fmt.bufPrint(buf, "{s}", .{name}) catch buf[0..0]
    else
        std.fmt.bufPrint(buf, "{s} ({s})", .{ name, unit }) catch buf[0..0];
    buf[s.len] = 0;
    return s;
}

/// One focused numeric GuiTextBox frame wrapped in the context-sensitive
/// syntax filter: the buffer is snapshotted, the box edits it, and an edit
/// that violates the numeric syntax is reverted from the snapshot (raygui
/// clamps its shared caret to the text length every frame, raygui.h:2654,
/// so the revert keeps the caret sane). Returns true exactly on a commit
/// frame (Enter / click outside while editMode) — the caller then parses and
/// commits, or restores the engine value when the text is invalid/partial.
fn numericTextBoxFrame(
    buf: *[hz_cap:0]u8,
    valid: *bool,
    rect: c.Rectangle,
    allow_minus: bool,
    allow_percent: bool,
) bool {
    const snap = buf.*;
    const r = c.GuiTextBox(rect, buf, hz_cap, true);
    if (r != 0) return true;
    if (!numericSyntaxOk(buf, allow_minus, allow_percent)) buf.* = snap;
    valid.* = parseNumeric(buf, allow_percent) != null;
    return false;
}

/// One inline readout/editor of the XY pad: the full label sits left of the
/// box; the box holds the value text and is the click-to-edit area. Editing
/// swaps in a small GuiTextBox on the shared focus owner. Gender/age commits
/// flow through set_parameter like any readout (the engine morphs a mix
/// change, so the hold keeps sounding) and keep the pad/readouts in sync
/// with the host's clamped values.
/// Dormant (body_mix_enabled false): the value draws in the muted disabled
/// color (col_disabled_text), `hovered` can never become true (the wheel
/// target is gated off), and no editor can open — the whole editing arm
/// above this function is dead behind the flag.
fn drawReadout(app: *App, box: c.Rectangle, pi: usize, hovered: bool) void {
    const highlight: Color = if (hovered) col_hold_border else col_panel_border;
    const editing = switch (app.focus) {
        .parameter => |fp| fp == pi,
        else => false,
    };
    if (editing) {
        const edit_rect = c.Rectangle{
            .x = box.x + 2,
            .y = box.y + 2,
            .width = box.width - 4,
            .height = box.height - 4,
        };
        const allow_minus = app.edit_min < 0.0;
        const allow_percent = app.edit_min == 0.0 and app.edit_max == 1.0;
        const commit = numericTextBoxFrame(&app.param_edit_buf, &app.param_edit_valid, edit_rect, allow_minus, allow_percent);
        if (commit) app.commitParamEdit();
        if (!app.param_edit_valid) {
            c.DrawRectangle(
                @intFromFloat(edit_rect.x),
                @intFromFloat(edit_rect.y + edit_rect.height - 2),
                @intFromFloat(edit_rect.width),
                2,
                col_error,
            );
        }
    } else {
        var vbuf: [32:0]u8 = undefined;
        const s = std.fmt.bufPrint(&vbuf, "{d:.2}", .{app.params[pi]}) catch return;
        vbuf[s.len] = 0;
        const vw = c.MeasureText(vbuf[0..].ptr, 12);
        c.DrawText(
            vbuf[0..].ptr,
            @intFromFloat(box.x + box.width - @as(f32, @floatFromInt(vw)) - 6),
            @intFromFloat(box.y + (box.height - 12) / 2 + 2),
            12,
            if (body_mix_enabled) col_text else col_disabled_text,
        );
        if (hovered) {
            // subtle wheel-hover affordance (existing theme colors)
            c.DrawRectangle(
                @intFromFloat(box.x + box.width - @as(f32, @floatFromInt(vw)) - 8),
                @intFromFloat(box.y + box.height - 4),
                vw + 10,
                2,
                highlight,
            );
        }
    }
}

/// The wheel-hover/hit-test area of a grid row: the slider plus its label
/// row. Shared by the wheel handler and the hover highlight so they cannot
/// drift.
fn gridRowRect(ui: *const Ui, k: usize) c.Rectangle {
    const rect = ui.sliders[k];
    return .{
        .x = rect.x,
        .y = rect.y - ui.label_h,
        .width = rect.width,
        .height = ui.label_h + rect.height,
    };
}

/// The right-aligned numeric value geometry of a grid row (value formatted
/// at the label font). Shared by the press/double-click hit test, the hover
/// highlight and the draw pass so all three agree.
fn gridValueRect(app: *const App, ui: *const Ui, k: usize) c.Rectangle {
    const pi = category_params[@intCast(app.category)][k];
    var vbuf: [32:0]u8 = undefined;
    const s = std.fmt.bufPrint(&vbuf, "{d:.3}", .{app.params[pi]}) catch {
        return .{ .x = 0, .y = 0, .width = 0, .height = 0 };
    };
    vbuf[s.len] = 0;
    const vw: f32 = @floatFromInt(c.MeasureText(vbuf[0..].ptr, ui.label_px));
    const rect = ui.sliders[k];
    return .{
        .x = rect.x + rect.width - vw - 4,
        .y = rect.y - ui.label_h,
        .width = vw + 4,
        .height = ui.label_h,
    };
}

fn drawControls(app: *App, ui: *const Ui) void {
    const mouse_pos = c.GetMousePosition();

    // Slider press-origin lockout: raygui sliders engage on BUTTON-DOWN
    // inside their bounds (raygui.h:3455-3462), so a press anywhere else
    // followed by sliding the held pointer over a slider would change it.
    // On every fresh left press, slider engagement is allowed only when that
    // press began inside an active grid slider AND no popup/capture/text
    // editor owns the gesture; any other press locks the slider grid until
    // release (the lockout is cleared after the release frame, so the next
    // fresh press re-evaluates). Buttons/tabs/hold/SELECT/note/popups and
    // the XY/numeric editors are unaffected — the lock is applied
    // selectively around the slider grid only.
    if (c.IsMouseButtonPressed(c.MOUSE_BUTTON_LEFT)) {
        const owned = app.popup != .none or app.xy_dragging or app.drag != .none or
            std.meta.activeTag(app.focus) != .none;
        var origin_in_slider = false;
        if (!owned) {
            const cat: usize = @intCast(app.category);
            for (category_params[cat], 0..) |pi, k| {
                if (c.CheckCollisionPointRec(mouse_pos, ui.sliders[k])) {
                    origin_in_slider = true;
                    // Apple TN2104: a parameter gesture begins with the
                    // user's mouse-DOWN. This block is the first thing the
                    // frame does with a fresh press — before GuiSlider and
                    // before any set_parameter — so the host captures the
                    // pre-drag value INSIDE the bracket. The same-parameter
                    // idempotence in continuousGestureBegin then keeps every
                    // later changed frame of the engagement inside this one
                    // bracket (release, focus loss or mcui_cancel ends it).
                    app.continuousGestureBegin(pi);
                    break;
                }
            }
        }
        app.slider_lockout = owned or !origin_in_slider;
    }

    // XY capture is handled BEFORE any Gui control sees the mouse this
    // frame. raygui sliders engage on BUTTON-DOWN inside their bounds
    // (raygui.h:3455-3462), so the whole capture — start, every drag frame,
    // and the release frame itself — runs under GuiLock: every other control
    // still draws (locked state, visuals not skipped) but processes nothing,
    // and no button can consume the release after xy_dragging clears. The
    // custom pad updates here run while raygui is locked; values clamp
    // outbound as before. A fresh click after release works normally (the
    // lock is gone by then).
    var xy_capture_frame = false;
    if (app.xy_dragging) {
        xy_capture_frame = true;
        if (!c.IsMouseButtonDown(c.MOUSE_BUTTON_LEFT)) {
            app.endXYGesture(); // release ends the paired gender/age gesture
            app.xy_dragging = false; // release anywhere stops; lock holds this frame
        } else {
            const gender_idx: usize = @intCast(c.CHIMERA_PARAM_GENDER);
            const age_idx: usize = @intCast(c.CHIMERA_PARAM_AGE);
            const ng = std.math.clamp((mouse_pos.x - ui.xy_pad.x) / ui.xy_pad.width, 0.0, 1.0);
            const na = std.math.clamp((ui.xy_pad.y + ui.xy_pad.height - mouse_pos.y) / ui.xy_pad.height, 0.0, 1.0);
            if (ng != app.params[gender_idx] or na != app.params[age_idx]) {
                // The engine morphs a mix change (the phoneme and its
                // dynamic state survive), so the hold is left untouched;
                // set_body_mix stays the value path.
                app.host.set_body_mix(app.host.context, ng, na);
                app.params[gender_idx] = ng;
                app.params[age_idx] = na;
            }
        }
    } else if (body_mix_enabled and app.popup == .none and
        c.IsMouseButtonPressed(c.MOUSE_BUTTON_LEFT) and
        c.CheckCollisionPointRec(mouse_pos, ui.xy_pad))
    {
        // Dormant body mix: the whole capture/drag block above is kept
        // for the future re-enabled pad, but while disabled a press never
        // arms it (xy_dragging stays false, so the drag branch is dead).
        app.defocusAll(); // commit any editor first, then capture the drag
        app.xy_dragging = true;
        app.xyGestureBegin(); // gender and age begin together on pad capture
        xy_capture_frame = true;
    }

    // Numeric value drag (audio-plugin gesture): press on a value arms it,
    // vertical movement adjusts it, release anywhere ends it. Also locked
    // through its release frame so no control consumes the release. Pitch
    // drags are musical (120 px per octave, drag up raises); other values
    // map the full engine range to param_drag_px; gender/age go through
    // set_body_mix atomically (the engine morphs, the hold keeps sounding).
    var drag_capture_frame = false;
    if (app.drag == .pitch) {
        drag_capture_frame = true;
        if (!c.IsMouseButtonDown(c.MOUSE_BUTTON_LEFT)) {
            app.last_press_was_drag = app.drag_moved;
            app.drag = .none;
        } else {
            const dy = mouse_pos.y - app.drag_start_y;
            const hz = std.math.clamp(
                app.drag_start_hz * std.math.pow(f32, 2.0, -dy / pitch_octave_px),
                1.0,
                10000.0,
            );
            if (hz != app.host.get_pitch(app.host.context)) {
                app.setPitch(hz);
                app.setHzText(hz);
                app.drag_moved = true;
            }
        }
    } else if (app.drag == .parameter) {
        drag_capture_frame = true;
        if (!c.IsMouseButtonDown(c.MOUSE_BUTTON_LEFT)) {
            app.endContinuousGesture(); // release ends the drag's gesture
            app.last_press_was_drag = app.drag_moved;
            app.drag = .none;
        } else {
            const dy = mouse_pos.y - app.drag_start_y;
            const v = std.math.clamp(
                app.drag_start_val - dy / param_drag_px * (app.drag_max - app.drag_min),
                app.drag_min,
                app.drag_max,
            );
            if (v != app.params[app.drag_param]) {
                const pi = app.drag_param;
                const gender_idx: usize = @intCast(c.CHIMERA_PARAM_GENDER);
                const age_idx: usize = @intCast(c.CHIMERA_PARAM_AGE);
                if (pi == gender_idx or pi == age_idx) {
                    // The engine morphs a mix change, so the hold is left
                    // untouched; set_body_mix stays the value path.
                    const gv: f32 = if (pi == gender_idx) v else std.math.clamp(app.params[gender_idx], 0.0, 1.0);
                    const av: f32 = if (pi == age_idx) v else std.math.clamp(app.params[age_idx], 0.0, 1.0);
                    app.host.set_body_mix(app.host.context, gv, av);
                } else {
                    app.host.set_parameter(app.host.context, paramIdx(pi), v);
                }
                app.params[pi] = app.host.get_parameter(app.host.context, paramIdx(pi));
                app.drag_moved = true;
            }
        }
    }
    // capture covers the ENTIRE gesture including the arms frame and the
    // release frame. It is recomputed after the numeric press below (a new
    // drag must be captured from its arms frame on), and `locked` tracks the
    // GuiLock so it is applied exactly once.
    var capture = xy_capture_frame or app.xy_dragging or
        drag_capture_frame or app.drag != .none;
    var locked = false;

    // While a popup is open or a capture is active the background controls
    // still draw but process no clicks (GuiLock; the text boxes additionally
    // leave edit mode, because raygui lets an editMode text box bypass the
    // lock).
    if (app.popup != .none or capture) {
        c.GuiLock();
        locked = true;
    }

    // Mouse wheel: hovering a value adjusts it. Disabled while any popup is
    // open (the lists scroll), during an XY/numeric drag capture, and while
    // a text editor has focus — so the wheel never leaks into another
    // control on a captured frame. Shift gives fine steps (pitch: one cent;
    // parameters: range/1000). The hovered target is resolved with the same
    // rectangles the wheel applies to and remembered for the hover highlight
    // below; it disappears whenever the wheel is disabled or the pointer
    // leaves.
    var wheel_hover: ?ValueId = null;
    if (app.popup == .none and !capture and std.meta.activeTag(app.focus) == .none) {
        if (c.CheckCollisionPointRec(mouse_pos, ui.hz_box)) {
            wheel_hover = .pitch;
        } else if (body_mix_enabled and c.CheckCollisionPointRec(mouse_pos, ui.gender_box)) {
            // Dormant body mix: hovering the gender/age readouts never
            // becomes a wheel target while disabled.
            wheel_hover = .{ .parameter = @intCast(c.CHIMERA_PARAM_GENDER) };
        } else if (body_mix_enabled and c.CheckCollisionPointRec(mouse_pos, ui.age_box)) {
            wheel_hover = .{ .parameter = @intCast(c.CHIMERA_PARAM_AGE) };
        } else {
            const cat: usize = @intCast(app.category);
            for (category_params[cat], 0..) |pi, k| {
                if (c.CheckCollisionPointRec(mouse_pos, gridRowRect(ui, k))) {
                    wheel_hover = .{ .parameter = pi };
                    break;
                }
            }
        }
        const wheel = c.GetMouseWheelMove();
        if (wheel != 0 and wheel_hover != null) {
            const fine = c.IsKeyDown(c.KEY_LEFT_SHIFT) or c.IsKeyDown(c.KEY_RIGHT_SHIFT);
            switch (wheel_hover.?) {
                .pitch => app.nudgePitch(if (fine) wheel * 0.01 else wheel),
                .parameter => |pi| app.nudgeParameter(pi, wheel, fine),
            }
        }
    }

    // Numeric value press: a single press arms a vertical value drag; a
    // double-click (same target within the window, no drag movement between
    // the two presses) is the explicit inline text edit. A single click with
    // no drag changes nothing. Focus-owned fields are skipped (their box
    // owns the click); presses elsewhere commit the editor via defocusAll in
    // begin*/activateFocus.
    if (app.popup == .none and !capture and app.drag == .none and
        std.meta.activeTag(app.focus) == .none and
        c.IsMouseButtonPressed(c.MOUSE_BUTTON_LEFT))
    {
        const now = c.GetTime();
        var pid: ?ValueId = null;
        if (c.CheckCollisionPointRec(mouse_pos, ui.hz_box)) {
            pid = .pitch;
        } else if (body_mix_enabled and c.CheckCollisionPointRec(mouse_pos, ui.gender_box)) {
            // Dormant body mix: a press/double-click on the gender/age
            // readouts arms neither a value drag nor an inline editor
            // while disabled.
            pid = .{ .parameter = @intCast(c.CHIMERA_PARAM_GENDER) };
        } else if (body_mix_enabled and c.CheckCollisionPointRec(mouse_pos, ui.age_box)) {
            pid = .{ .parameter = @intCast(c.CHIMERA_PARAM_AGE) };
        } else {
            const cat: usize = @intCast(app.category);
            for (category_params[cat], 0..) |pi, k| {
                if (c.CheckCollisionPointRec(mouse_pos, gridValueRect(app, ui, k))) {
                    pid = .{ .parameter = pi };
                    break;
                }
            }
        }
        const dbl = if (pid) |p| (app.last_press != null and
            valueIdEq(app.last_press.?, p) and
            (now - app.last_press_t) <= double_click_s and
            !app.last_press_was_drag) else false;
        app.last_press_t = now;
        app.last_press = pid;
        app.last_press_was_drag = false;
        if (pid) |p| {
            if (dbl) {
                switch (p) {
                    .pitch => app.beginHzEdit(),
                    .parameter => |pi| app.beginParamEdit(pi),
                }
            } else {
                app.beginValueDrag(p, mouse_pos.y);
                drag_capture_frame = true; // the arms frame is captured too
            }
            // a just-armed drag must be captured from its arms frame on:
            // recompute and lock immediately, before any control below
            // processes input (avoiding a redundant double GuiLock).
            if (app.drag != .none) {
                capture = true;
                if (!locked) {
                    c.GuiLock();
                    locked = true;
                }
            }
        }
    }

    // Labels are derived from their rectangles and the layout's label
    // geometry (Ui.compute): PITCH/HZ sit at their boxes' x, y322 font8 —
    // 2px below the age row (ending y316) and 2px above the pitch boxes.
    c.DrawText("PITCH", @intFromFloat(ui.note_box.x), ui.transport_label_y, ui.transport_label_px, col_text_dim);
    c.DrawText("HZ", @intFromFloat(ui.hz_box.x), ui.transport_label_y, ui.transport_label_px, if (app.hz_valid) col_text_dim else col_error);

    // Current phoneme: the green press-and-hold-to-sound button shows the
    // selection through the ACTIVE dictionary's lens — IPA mode: X-SAMPA
    // primary; ARPABET mode: the base spelling large with the X-SAMPA
    // smaller under it (always visible; an IPA-only entry selected while
    // ARPABET is active falls back to X-SAMPA) — plus the engine category in
    // small text. The Unicode IPA itself is never drawn (raylib's default
    // font has no IPA glyphs; no font is loaded); it is only what
    // start_preview sounds. Entries arrive only from the catalog, so it can
    // never show an invalid state; press inside starts the sound, release
    // anywhere stops it (handled in update()). Direct IPA input stays an
    // engine API, not a GUI field.
    app.phoneme_valid = asBool(c.chimera_phoneme_valid(&app.phoneme_buf));
    app.refreshPhonemeCategory();
    {
        const btn = ui.phoneme_button;
        const fill: Color = if (app.holding) col_hold_active else col_hold_idle;
        c.DrawRectangleRounded(btn, 0.25, 8, fill);
        c.DrawRectangleRoundedLinesEx(btn, 0.25, 8, 1, col_hold_border);
        const idx: usize = @intCast(@max(app.phoneme_index, 0));
        const e: Entry = if (idx < app.entry_count) app.entries[idx] else empty_entry;
        const lens = dicts[@intCast(std.math.clamp(app.dict_index, 0, @as(c_int, @intCast(dicts.len - 1))))].lens;
        if (lens == .arpabet and e.arpabet != null) {
            // ARPABET mode: spelling primary (13px), X-SAMPA secondary
            // (10px), manner small (9px) — three rows inside the 40px
            // button (rows y+2/+16/+28, from Ui.compute).
            const a = e.arpabet.?;
            const a_tw = c.MeasureText(a.ptr, 13);
            c.DrawText(
                a.ptr,
                @intFromFloat(btn.x + (btn.width - @as(f32, @floatFromInt(a_tw))) / 2),
                @intFromFloat(btn.y + ui.hold_arpa_y),
                13,
                col_text,
            );
            const x_tw = c.MeasureText(e.xsampa.ptr, 10);
            c.DrawText(
                e.xsampa.ptr,
                @intFromFloat(btn.x + (btn.width - @as(f32, @floatFromInt(x_tw))) / 2),
                @intFromFloat(btn.y + ui.hold_xs_y),
                10,
                col_text,
            );
            if (app.phoneme_cat_label[0] != 0) {
                const cat_tw = c.MeasureText(&app.phoneme_cat_label, 9);
                c.DrawText(
                    &app.phoneme_cat_label,
                    @intFromFloat(btn.x + (btn.width - @as(f32, @floatFromInt(cat_tw))) / 2),
                    @intFromFloat(btn.y + ui.hold_cat_y),
                    9,
                    col_text_dim,
                );
            }
        } else {
            // IPA mode (or an IPA-only entry in ARPABET mode): X-SAMPA
            // primary (16px), manner small (10px) — rows y+3/+25 inside the
            // 40px button (from Ui.compute).
            const sym_tw = c.MeasureText(e.xsampa.ptr, 16);
            c.DrawText(
                e.xsampa.ptr,
                @intFromFloat(btn.x + (btn.width - @as(f32, @floatFromInt(sym_tw))) / 2),
                @intFromFloat(btn.y + ui.hold_ipa_y),
                16,
                col_text,
            );
            if (app.phoneme_cat_label[0] != 0) {
                const cat_tw = c.MeasureText(&app.phoneme_cat_label, 10);
                c.DrawText(
                    &app.phoneme_cat_label,
                    @intFromFloat(btn.x + (btn.width - @as(f32, @floatFromInt(cat_tw))) / 2),
                    @intFromFloat(btn.y + ui.hold_ipa_cat_y),
                    10,
                    col_text_dim,
                );
            }
        }
    }

    // Precise-Hz field: a static display when unfocused (mirrors the
    // engine's committed pitch; double-click to edit, vertical drag = musical
    // adjustment), a filtered bounded text box while focused (digits and one
    // dot only — Hz is positive). Commits happen on Enter or click outside;
    // invalid/partial text restores the engine pitch and shows a red
    // underline + red label. The GuiTextBox is instantiated only while
    // focused.
    const hz_edit = std.meta.activeTag(app.focus) == .hz;
    if (hz_edit) {
        const edit_rect = c.Rectangle{
            .x = ui.hz_box.x,
            .y = ui.hz_box.y + 3,
            .width = ui.hz_box.width,
            .height = ui.hz_box.height - 6,
        };
        const hz_commit = numericTextBoxFrame(&app.hz_buf, &app.hz_valid, edit_rect, false, false);
        if (hz_commit) {
            if (parseHz(&app.hz_buf)) |hz| {
                app.setPitch(hz);
            } else {
                // invalid/partial entry: restore the engine pitch
                app.setHzText(app.host.get_pitch(app.host.context));
            }
            app.focus = .none;
        }
        if (!app.hz_valid) {
            // the derived "HZ" header label above already turns red
            c.DrawRectangle(
                @intFromFloat(edit_rect.x),
                @intFromFloat(edit_rect.y + edit_rect.height - 2),
                @intFromFloat(edit_rect.width),
                2,
                col_error,
            );
        }
    } else {
        const hovered = if (wheel_hover) |wh| std.meta.activeTag(wh) == .pitch else false;
        if (hovered) {
            // subtle wheel-hover affordance (existing theme colors)
            c.DrawRectangleLinesEx(ui.hz_box, 1, col_hold_border);
        }
        const text = std.mem.sliceTo(&app.hz_buf, 0);
        const tw = c.MeasureText(text.ptr, 12);
        c.DrawText(
            text.ptr,
            @intFromFloat(ui.hz_box.x + (ui.hz_box.width - @as(f32, @floatFromInt(tw))) / 2),
            @intFromFloat(ui.hz_box.y + (ui.hz_box.height - 12) / 2 + 2),
            12,
            if (hovered) col_text else col_text_dim,
        );
        // single press arms the musical value drag; double-click opens the
        // text editor (handled centrally at the top of this function)
    }

    // Category tabs (UI-only grouping; not engine modes). Switching commits
    // any active inline editor.
    const prev_cat = app.category;
    _ = c.GuiToggleGroup(ui.tabs_box, "VOICE;TONGUE;MOUTH", &app.category);
    if (app.category != prev_cat) app.defocusAll();

    // Body mix XY pad: x = gender (M 0 -> F 1), y = age (adult 0 at the
    // bottom -> child 1 at the top). Input is owned solely by the early
    // capture/update block at the top of this function (defocus, press
    // arming, clamped drag, release); everything below only draws. The
    // readouts are inline click-to-type editors on the same focus owner; the
    // head rebuild picks up mix changes at its bounded 30 Hz rate.
    // Dormant (body_mix_enabled false): the pad and its labels draw in the
    // muted disabled colors with the point pinned to the bottom-left
    // Male/Adult corner regardless of host state; the pinned values are
    // literals, not the mirrors, so a stray host state can never flash
    // through.
    const pad = ui.xy_pad;
    const pad_bg: Color = if (body_mix_enabled) col_panel else col_disabled_panel;
    const pad_border: Color = if (body_mix_enabled) col_panel_border else col_disabled_border;
    const pad_label: Color = if (body_mix_enabled) col_text_dim else col_disabled_text;
    c.DrawRectangleRec(pad, pad_bg);
    c.DrawRectangleLinesEx(pad, 1, pad_border);
    c.DrawText("C", @intFromFloat(pad.x + 4), @intFromFloat(pad.y + 2), 10, pad_label);
    c.DrawText("A", @intFromFloat(pad.x + 4), @intFromFloat(pad.y + pad.height - 12), 10, pad_label);
    // X-axis labels sit between the pad and the readouts (no overlap).
    c.DrawText("M", @intFromFloat(pad.x + 2), @intFromFloat(pad.y + pad.height + 2), 10, pad_label);
    c.DrawText("F", @intFromFloat(pad.x + pad.width - 8), @intFromFloat(pad.y + pad.height + 2), 10, pad_label);
    const gender_idx: usize = @intCast(c.CHIMERA_PARAM_GENDER);
    const age_idx: usize = @intCast(c.CHIMERA_PARAM_AGE);
    const g: f32 = if (body_mix_enabled) std.math.clamp(app.params[gender_idx], 0.0, 1.0) else 0.0;
    const a: f32 = if (body_mix_enabled) std.math.clamp(app.params[age_idx], 0.0, 1.0) else 0.0;
    c.DrawCircleV(
        .{ .x = pad.x + g * pad.width, .y = pad.y + (1.0 - a) * pad.height },
        4,
        if (body_mix_enabled) col_hold_border else col_disabled_marker,
    );
    // Full-label readout rows: GENDER and AGE, each click-to-type inline on
    // the shared focus owner (dormant while body_mix_enabled is false —
    // drawReadout draws muted and no input path can reach them). The
    // wheel-hover highlight (border) matches the wheel hit-test rectangles.
    const gender_hover = if (wheel_hover) |wh| valueIdEq(wh, .{ .parameter = gender_idx }) else false;
    const age_hover = if (wheel_hover) |wh| valueIdEq(wh, .{ .parameter = age_idx }) else false;
    c.DrawText("GENDER", 8, 278, 10, pad_label);
    drawReadout(app, ui.gender_box, gender_idx, gender_hover);
    c.DrawText("AGE", 8, 300, 10, pad_label);
    drawReadout(app, ui.age_box, age_idx, age_hover);

    // Active category's sliders in a two-column grid: the central
    // category_params table filtered by the active tab (GENDER/AGE live on
    // the XY pad, not here; comptime-checked). Each value is click-to-type
    // inline (double-click): editing replaces the value text with a small
    // text box and the slider with a non-interactive bar, so dragging and
    // typing never fight. While the slider press-origin lockout is active
    // the grid alone runs GuiLocked (sliders draw but cannot engage);
    // everything outside the grid stays live.
    var label_buf: [96]u8 = undefined;
    var value_buf: [32]u8 = undefined;
    const cat: usize = @intCast(app.category);
    var grid_locked = false;
    if (app.slider_lockout and !locked) {
        c.GuiLock();
        grid_locked = true;
    }
    for (category_params[cat], 0..) |pi, k| {
        const p = paramAt(pi);
        const rect = ui.sliders[k];
        var min: f32 = 0;
        var max: f32 = 1;
        c.chimera_parameter_range(p, &min, &max);
        const prev = app.params[pi];
        const editing_this = switch (app.focus) {
            .parameter => |fp| fp == pi,
            else => false,
        };
        const hovered = if (wheel_hover) |wh|
            valueIdEq(wh, .{ .parameter = pi })
        else
            false;

        // Label row: parameter name on the left.
        _ = paramLabel(&label_buf, pi);
        const label_y: c_int = @intFromFloat(rect.y - ui.label_h);
        c.DrawText(label_buf[0..].ptr, @intFromFloat(rect.x), label_y, ui.label_px, col_text);

        if (editing_this) {
            // Small filtered text box in the value's place; commits on
            // Enter/outside through the engine clamp + read-back. A red
            // underline marks non-numeric input (never applied). Minus is
            // allowed only when the engine minimum is negative; '%' only
            // for normalized 0..1 parameters (commit converts to 0..1).
            const edit_rect = c.Rectangle{
                .x = rect.x + rect.width - 76,
                .y = rect.y - ui.label_h - 2,
                .width = 76,
                .height = ui.label_h + 4,
            };
            const allow_minus = app.edit_min < 0.0;
            const allow_percent = app.edit_min == 0.0 and app.edit_max == 1.0;
            // The slider press-origin lockout holds the whole grid locked,
            // but the focused editor must receive input: raygui's GuiTextBox
            // requires !guiLocked even in editMode (raygui.h:2633-2637).
            // Temporarily unlock around its frame only, then restore the
            // lock so every subsequent slider stays locked.
            if (grid_locked) {
                c.GuiUnlock();
                grid_locked = false;
            }
            const commit = numericTextBoxFrame(&app.param_edit_buf, &app.param_edit_valid, edit_rect, allow_minus, allow_percent);
            if (commit) app.commitParamEdit();
            if (app.slider_lockout) {
                c.GuiLock();
                grid_locked = true;
            }
            if (!app.param_edit_valid) {
                c.DrawRectangle(
                    @intFromFloat(edit_rect.x),
                    @intFromFloat(edit_rect.y + edit_rect.height - 2),
                    @intFromFloat(edit_rect.width),
                    2,
                    col_error,
                );
            }
            // Non-interactive position indicator while editing.
            var norm: f32 = 0;
            if (max > min) norm = std.math.clamp((app.params[pi] - min) / (max - min), 0.0, 1.0);
            _ = c.GuiProgressBar(rect, null, null, &norm, 0.0, 1.0);
        } else {
            // Value right-aligned inside the owning column; no built-in
            // slider text (raygui draws textRight outside the bounds — it
            // would spill into the other column / past the window). The
            // (ASCII) label truncates if the row would spill; the value is
            // never truncated. Stack buffers only. Hovering the row (when
            // the wheel is available) brightens the value and adds a subtle
            // underline matching the wheel target geometry.
            const value = std.fmt.bufPrint(&value_buf, "{d:.3}", .{app.params[pi]}) catch "?";
            value_buf[value.len] = 0;
            const value_rect = gridValueRect(app, ui, k);
            const max_label_w = rect.width - value_rect.width - 6;
            if (max_label_w <= 0) {
                label_buf[0] = 0;
            } else {
                while (@as(f32, @floatFromInt(c.MeasureText(label_buf[0..].ptr, ui.label_px))) > max_label_w and
                    label_buf[1] != 0)
                {
                    const len = std.mem.len(@as([*:0]const u8, @ptrCast(&label_buf)));
                    label_buf[len - 1] = 0;
                }
            }
            c.DrawText(
                value_buf[0..].ptr,
                @intFromFloat(value_rect.x),
                label_y,
                ui.label_px,
                if (hovered) col_text else col_text_dim,
            );
            if (hovered) {
                c.DrawRectangle(
                    @intFromFloat(value_rect.x),
                    @intFromFloat(value_rect.y + value_rect.height - 2),
                    @intFromFloat(value_rect.width),
                    2,
                    col_hold_border,
                );
            }

            _ = c.GuiSlider(rect, null, null, &app.params[pi], min, max);
            if (app.params[pi] != prev) {
                // The engagement's bracket opened at the mouse-down (the
                // press-origin block at the top of this function); the
                // same-parameter guard in continuousGestureBegin keeps every
                // changed value inside that ONE bracket — no per-frame
                // end+begin flapping — and would only re-open a bracket
                // here if a cancel ended it mid-drag, so a value is never
                // forwarded unbracketed. Host-sync updates never pass
                // through here (the sync writes the mirrors directly), so
                // this path is user slider input only.
                app.continuousGestureBegin(pi);
                app.host.set_parameter(app.host.context, paramIdx(pi), app.params[pi]);
            }
            // (value press/double-click handling is centralized at the top
            // of this function, before any Gui control processes the click)
        }
    }
    if (grid_locked) c.GuiUnlock();
    c.GuiUnlock();

    // The press-origin lockout spans the release frame; it resets as soon as
    // the button is up so the next fresh press re-evaluates its origin.
    if (app.slider_lockout and !c.IsMouseButtonDown(c.MOUSE_BUTTON_LEFT)) {
        app.slider_lockout = false;
    }

    // A slider gesture ends with the button (release anywhere, even without
    // a further change: the press began the bracket, so a no-change
    // press/release emits an EMPTY begin/end pair — no value events between
    // for the host to record undo state from). Value drags already ended
    // their gesture with their capture above, so any gesture still tracked
    // here belongs to the grid.
    if (app.gesture_param != null and !c.IsMouseButtonDown(c.MOUSE_BUTTON_LEFT)) {
        app.endContinuousGesture();
    }

    // Audio status: short warning message. The right column's deliberate
    // gap (slider grid ends y326, virtual-MIDI starts y374) is the one free
    // right-column spot, so the warning parks there (right_x, y344) and can
    // never overlap the grid or the VM row; the gap stays blank while the
    // audio is okay.
    if (!app.audio_ok) {
        c.DrawText("AUDIO OFF - SILENT", right_x, 344, 10, col_status);
    }

    // Popup geometry: the phoneme popup is a TOP-LEVEL dictionary strip above
    // two panes (the engine's manner categories left, the active dictionary's
    // filtered entries right). It opens as a fixed bounded panel (y8..318),
    // fully inside the window and clear of every bottom control (the pitch
    // row starts at y322, the pronunciation row at y356, virtual-MIDI at
    // y374). The pitch popup is a single list that opens UPWARD from the
    // pitch row's note button: x = note_box.x, top y8, bottom at
    // note_box.y - 4 (height note_box.y - 12 = 320) — 4px clear of the note
    // button beneath (y332); it paints over the small PITCH/HZ labels while
    // open, which is fine (plain text, no live input beneath it), and it no
    // longer reaches SELECT (y356). Both panes scroll, so every
    // category and entry is reachable.
    const phoneme_popup = c.Rectangle{
        .x = 8,
        .y = 8,
        .width = 204, // strip 24 + category pane 88 + gap 4 + entry pane 112
        .height = 310,
    };
    const pitch_popup = c.Rectangle{
        .x = ui.note_box.x,
        .y = 8,
        .width = 110,
        .height = ui.note_box.y - 12, // bottom at note_box.y - 4
    };

    // Close the open popup on a click outside it and outside both toggle
    // buttons (those handle their own toggle).
    if (app.popup != .none and
        c.IsMouseButtonPressed(c.MOUSE_BUTTON_LEFT) and
        !c.CheckCollisionPointRec(mouse_pos, ui.select_box) and
        !c.CheckCollisionPointRec(mouse_pos, ui.note_box))
    {
        const open_bounds: c.Rectangle = switch (app.popup) {
            .phoneme => phoneme_popup,
            .pitch => pitch_popup,
            .none => c.Rectangle{ .x = 0, .y = 0, .width = 0, .height = 0 },
        };
        if (!c.CheckCollisionPointRec(mouse_pos, open_bounds)) {
            app.popup = .none;
        }
    }

    // Live selector buttons (outside the main lock so they can toggle/close
    // the popup from any state) — but during an XY/numeric capture they are
    // locked (still drawn) so they can neither engage nor consume the
    // release. raygui's GuiLock is STATE, not a counted nested lock, so
    // every control here owns its full lock -> call -> unlock window: an
    // unlock inside a shared window would re-arm every control drawn after
    // it, and a control outside its own condition must stay live. Nothing
    // else is instantiated between the windows, so the unlocked gaps are
    // inert. The final layout is non-overlapping: SELECT (y356..396), the
    // note button (y332..354) and the virtual-MIDI toggle (y374..396) sit
    // beneath no popup (the phoneme popup ends at y318, the pitch popup at
    // y328), so the obsolete popup-specific input masks are gone — every
    // lock window here is capture-only, and a painted-over click cannot
    // happen (and must not be reintroduced as click-through).
    // SELECT: capture-only lock. Unlocked it toggles the phoneme popup
    // exactly as before.
    if (capture) c.GuiLock();
    const select_pressed = c.GuiButton(ui.select_box, "SELECT") != 0;
    if (capture) c.GuiUnlock();
    // The pitch note button (x8..62, y332..354) is likewise clear of every
    // popup (the pitch popup ends 4px above it, the phoneme popup at y318):
    // capture-only lock. Unlocked it opens/closes its own pitch popup
    // exactly as before, and nothing can fire beneath a popup's paint.
    if (capture) c.GuiLock();
    const note_pressed = c.GuiButton(ui.note_box, &app.note_label) != 0;
    if (capture) c.GuiUnlock();
    // Standalone-only: the virtual-MIDI toggle (the right column's bottom
    // transport row, x166..316 y374..396). Its rectangle overlaps no popup
    // either, so its lock window is capture-only as well (still drawn; can
    // neither engage nor consume the release). The status panel beside it
    // is noninteractive drawing.
    if (app.vm_visible) {
        // Actual-state semantics: the visual starts from the endpoint's
        // REAL state, and a click only records the one-shot request — the
        // stored state never optimistically flips, so the toggle cannot
        // drift from reality while main applies the request and reports
        // back through setVirtualMidiStatus.
        if (capture) c.GuiLock();
        var active = app.vm_enabled;
        _ = c.GuiToggle(ui.vm_toggle_box, "VIRTUAL MIDI", &active);
        if (active != app.vm_enabled)
            app.vm_toggle = true;
        if (capture) c.GuiUnlock();
        // the status panel: a subtle panel/border with the bounded,
        // App-owned status ("OFF", "UNAVAILABLE" or the endpoint name)
        // centered at font 12 — plain drawing, no input, no lock
        c.DrawRectangleRec(ui.vm_status_box, col_panel);
        c.DrawRectangleLinesEx(ui.vm_status_box, 1, col_panel_border);
        const vm_tw = c.MeasureText(&app.vm_status, 12);
        c.DrawText(
            &app.vm_status,
            @intFromFloat(ui.vm_status_box.x + (ui.vm_status_box.width - @as(f32, @floatFromInt(vm_tw))) / 2),
            @intFromFloat(ui.vm_status_box.y + (ui.vm_status_box.height - 12) / 2 + 2),
            12,
            col_text_dim,
        );
    }
    if (!capture) {
        if (select_pressed) {
            if (app.popup != .phoneme) app.defocusAll();
            app.popup = if (app.popup == .phoneme) .none else .phoneme;
            if (app.popup == .phoneme) {
                app.phoneme_filter_scroll = 0;
                app.filter_pick_scroll = 0;
            }
        }
        if (note_pressed) {
            if (app.popup != .pitch) app.defocusAll();
            app.popup = if (app.popup == .pitch) .none else .pitch;
            if (app.popup == .pitch) {
                app.pitch_scroll = @max(0, app.pitch_index - 1);
            }
        }
    }

    // The open popup's lists, drawn last so they sit above every control.
    // raygui's lists scroll (wheel + scrollbar) so every category and every
    // filtered entry is reachable; they return RESULT_CHANGED whenever the
    // selection moves, including to -1 when the selected row is clicked
    // again. The phoneme popup is a dictionary strip ABOVE two panes: the
    // strip is the top-level dictionary selector (never a peer of the
    // manner categories), the left pane is the engine category filter, the
    // right pane the active dictionary's filtered entries (filter_map
    // preserves each row's global canonical catalog index, so a pick always
    // selects exactly the chosen phoneme — whichever dictionary showed it).
    if (app.popup == .phoneme) {
        const dict_bounds = c.Rectangle{
            .x = phoneme_popup.x,
            .y = phoneme_popup.y,
            .width = phoneme_popup.width,
            .height = 24,
        };
        const cat_bounds = c.Rectangle{
            .x = phoneme_popup.x,
            .y = phoneme_popup.y + 28,
            .width = 88,
            .height = phoneme_popup.height - 28,
        };
        const sym_bounds = c.Rectangle{
            .x = phoneme_popup.x + 92,
            .y = phoneme_popup.y + 28,
            .width = 112,
            .height = phoneme_popup.height - 28,
        };

        // The dictionary strip: switching dictionaries rebuilds the right
        // pane within the new dictionary (the category filter itself stays —
        // it applies within whichever dictionary is active). A user-driven
        // switch may reset the pane's scroll; host-driven changes never
        // touch this browsing state (see syncFromHost).
        const prev_dict = app.dict_index;
        _ = c.GuiToggleGroup(dict_bounds, &app.dict_text, &app.dict_index);
        if (app.dict_index != prev_dict) {
            app.dict_index = std.math.clamp(app.dict_index, 0, @as(c_int, @intCast(dicts.len - 1)));
            app.rebuildPhonemeFilter(app.phoneme_filter);
        }

        const prev_filter = app.phoneme_filter;
        const cat_result = c.GuiListView(cat_bounds, &app.category_text, &app.phoneme_filter_scroll, &app.phoneme_filter);
        if (cat_result == c.RESULT_CHANGED) {
            if (app.phoneme_filter >= 0) {
                app.rebuildPhonemeFilter(app.phoneme_filter);
            } else {
                app.phoneme_filter = prev_filter;
            }
        }

        const prev_pick = app.filter_pick_index;
        const sym_result = c.GuiListView(sym_bounds, &app.filter_text, &app.filter_pick_scroll, &app.filter_pick_index);
        if (sym_result == c.RESULT_CHANGED) {
            if (app.filter_pick_index >= 0) {
                const k: usize = @intCast(app.filter_pick_index);
                if (k < app.filter_count) {
                    app.phoneme_index = @intCast(app.filter_map[k]);
                    app.applyPhonemePick();
                    app.popup = .none;
                } else {
                    app.filter_pick_index = prev_pick;
                }
            } else {
                app.filter_pick_index = prev_pick;
            }
        }
    } else if (app.popup == .pitch) {
        const prev_index = app.pitch_index;
        const result = c.GuiListView(pitch_popup, &app.pitch_text, &app.pitch_scroll, &app.pitch_index);
        if (result == c.RESULT_CHANGED) {
            if (app.pitch_index >= 0) {
                app.applyPitchPick();
            } else {
                app.pitch_index = prev_index;
            }
            app.popup = .none;
        }
    }

    // Dormant body-mix cursor request: MOUSE_CURSOR_NOT_ALLOWED over the
    // disabled X-Y pad and the gender/age readouts, MOUSE_CURSOR_DEFAULT
    // everywhere else (every active-mode frame included). The request is
    // suppressed while a popup is open or a capture holds the background
    // input lock — the pad/readouts are painted over or owned by the
    // gesture then, and a locked background must not advertise
    // not-allowed. Pure per-frame state: no input path changes. The
    // standalone applies the request through raylib's own backend; the AU
    // host reads it back through mcui_platform_mouse_cursor() after each
    // frame and mirrors it onto the native cursor. The call is pushed only
    // on a change (cursor_requested: the GLFW backend builds a fresh
    // standard cursor per non-default call), and the request itself rides
    // the per-view CORE snapshot, so the AU host's multiplexed views stay
    // correct without an unconditional per-frame push.
    const disabled_pointer = !body_mix_enabled and app.popup == .none and !capture and
        (c.CheckCollisionPointRec(mouse_pos, ui.xy_pad) or
            c.CheckCollisionPointRec(mouse_pos, ui.gender_box) or
            c.CheckCollisionPointRec(mouse_pos, ui.age_box));
    const cursor_request: c_int =
        if (disabled_pointer) c.MOUSE_CURSOR_NOT_ALLOWED else c.MOUSE_CURSOR_DEFAULT;
    if (app.cursor_requested == null or app.cursor_requested.? != cursor_request) {
        c.SetMouseCursor(cursor_request);
        app.cursor_requested = cursor_request;
    }
}

fn draw(app: *App, ui: *const Ui) void {
    c.BeginDrawing();
    defer c.EndDrawing();
    c.ClearBackground(col_bg);
    drawHead(app, ui);
    drawControls(app, ui);
}

// --------------------------------------------------------------- lifecycle

/// The opaque handle exported to C (see Mcui above).
pub const preferred_width = window_w;
pub const preferred_height = window_h;

pub const CreateError = error{ OutOfMemory, MissingHostCallback, CatalogFailed };

/// Pitch list selection closest to hz, clamped into C2..C5.
fn nearestPitchIndex(hz: f32) c_int {
    if (!std.math.isFinite(hz) or hz <= 0.0) return pitch_default_midi - pitch_first_midi;
    const midi_f = 69.0 + 12.0 * std.math.log2(hz / 440.0);
    const nearest: i32 = @intFromFloat(std.math.clamp(@round(midi_f), pitch_first_midi, pitch_last_midi));
    return @intCast(nearest - pitch_first_midi);
}

/// Create one UI view over the host's engine. Allocates (c_allocator, for
/// the C side's free/malloc pairing), validates the callbacks, then
/// initializes the view's mirrors through the host: the pitch display (the
/// note list selection follows the host's current pitch), the engine's
/// canonical phoneme catalog and its dictionaries, the selected phoneme,
/// every parameter and the initial head. The engine OWNER has created and
/// configured its engine before this call; the UI only reads it back. Never
/// touches the render thread.
pub fn create(host: *const c.MCUIHost) CreateError!*App {
    const vtable = Host.fromC(host) orelse return error.MissingHostCallback;
    const app = std.heap.c_allocator.create(App) catch return error.OutOfMemory;
    errdefer std.heap.c_allocator.destroy(app);
    app.* = .{ .host = vtable, .head = std.mem.zeroes(c.ChimeraHead) };

    app.initPitchText();

    // Pitch: read the host's current Hz into the display (label + precise
    // text) and start the note list at the nearest note. No host write —
    // the owner already holds this pitch.
    const hz = vtable.get_pitch(vtable.context);
    app.labelNote(hz);
    app.setHzText(hz);
    app.pitch_index = nearestPitchIndex(hz);

    // Default phoneme "AA" as the pre-catalog fallback; the catalog init
    // selects its matching canonical entry and the canonical IPA below
    // replaces the fallback text.
    @memcpy(app.phoneme_buf[0..2], "AA");

    // Canonical phoneme catalog: load it and the dictionaries once (fails
    // cleanly on a contract violation), build the category pane from the
    // engine metadata, and adopt the default selection's canonical IPA.
    if (!app.initCatalog()) return error.CatalogFailed;
    if (!app.initCategoryText()) return error.CatalogFailed;
    app.loadSelectedPhoneme();
    app.rebuildPhonemeFilter(0);

    // Tab strip: split the tab bounds evenly across the categories.
    c.GuiSetStyle(c.TOGGLE, c.GROUP_WIDTH_FULL, 1);
    c.GuiSetStyle(c.TOGGLE, c.GROUP_PADDING, 0);

    // Adopt the host's current state into the mirrors: every parameter, the
    // pitch display (idempotent here) and the host's selected phoneme (the
    // "AA" above is only the fallback for a host that has none yet).
    app.syncFromHost();

    // The initial head geometry.
    _ = vtable.build_head(vtable.context, &app.head);

    return app;
}

pub fn destroy(app: *App) void {
    std.heap.c_allocator.destroy(app);
}

/// One UI frame: the host-state sync, then the existing update plus the
/// existing draw (BeginDrawing/draw/EndDrawing). The caller owns the frame
/// cadence (standalone: raylib's default EndDrawing swap/poll; AU host:
/// mcui_platform_finish_frame after this returns). dt is seconds since the
/// previous frame.
pub fn frame(app: *App, dt: f32) void {
    // Follow host automation and incoming pronunciation NRPNs before
    // anything else (read-only through the host; live gestures are exempt,
    // see syncFromHost).
    app.syncFromHost();
    const u = Ui.compute();
    update(app, &u, dt);
    draw(app, &u);
}

/// Cancel every transient interaction (view lost the screen / interrupted):
/// stop the preview, close the popup, abort pad/value drags and the slider
/// lockout, and end any active parameter gestures (the XY pair and the one
/// value/slider gesture). Mirrors the focus-loss path of update(); a focused
/// editor is left as-is, like a focus loss leaves it.
pub fn cancel(app: *App) void {
    app.stopHold();
    app.popup = .none;
    app.endXYGesture();
    app.xy_dragging = false;
    app.endContinuousGesture();
    app.drag = .none;
    app.slider_lockout = false;
    app.last_press = null;
}

/// True while the standalone audio refill should render engine samples
/// (holding, or inside the release tail after a stop).
pub fn isSounding(app: *const App) bool {
    return app.holding or app.quiet_for < release_tail_s;
}

/// The UI side of the engine's non-finite watchdog recovery; the engine
/// OWNER resets its engine around this call.
pub fn recoverAfterNonfinite(app: *App) void {
    app.recoverAfterNonfinite();
}

/// Standalone-only: reflect the raylib audio stream status in the UI's
/// "AUDIO OFF - SILENT" line.
pub fn setAudioStatus(app: *App, ok: bool) void {
    app.audio_ok = ok;
}

/// Standalone-only: reveal or hide the virtual-MIDI toggle and its status
/// panel (the right column's bottom transport row — the AU never calls
/// this, so the row stays blank there; every other part of the layout is
/// shared) and
/// mirror the endpoint's ACTUAL state into the toggle visual. `status`
/// ("OFF", "UNAVAILABLE" or the endpoint name) is COPIED into App-owned
/// NUL-terminated storage — bounded, longer text truncates, no borrowed
/// slice survives the call.
pub fn setVirtualMidiStatus(app: *App, visible: bool, enabled: bool, status: []const u8) void {
    app.vm_visible = visible;
    app.vm_enabled = enabled;
    const n = @min(status.len, vm_status_cap - 1);
    @memcpy(app.vm_status[0..n], status[0..n]);
    app.vm_status[n] = 0;
}

/// Standalone-only: take the one-shot virtual-MIDI toggle request — true at
/// most once per click. The caller applies it and reports the result back
/// through setVirtualMidiStatus; until then the toggle visual keeps showing
/// the actual state.
pub fn takeVirtualMidiToggle(app: *App) bool {
    const pending = app.vm_toggle;
    app.vm_toggle = false;
    return pending;
}
