// Copyright (C) 2023-2026  Lightpanda (Selecy SAS)
//
// Francis Bouvier <francis@lightpanda.io>
// Pierre Tachoire <pierre@lightpanda.io>
//
// This program is free software: you can redistribute it and/or modify
// it under the terms of the GNU Affero General Public License as
// published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version.
//
// This program is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
// GNU Affero General Public License for more details.
//
// You should have received a copy of the GNU Affero General Public License
// along with this program.  If not, see <https://www.gnu.org/licenses/>.

//! System font discovery and CSS font-family matching for canvas text,
//! mimicking Chrome on Linux (Blink default font prefs + fontconfig + Skia's
//! metric-compatible substitutes).
//!
//! The font directories are scanned once, lazily, reading only each face's
//! table directory and its head / OS/2 / name tables. A face's file is read
//! into memory the first time the face is matched and kept for the life of
//! the index; per-face cmap coverage (for per-character fallback) is read the
//! first time it is needed. Everything sits behind one mutex, so an index can
//! be shared by threads. The process-wide index behind `match` and
//! `fallbackFor` is never freed: the `*const truetype.Font` it returns stays
//! valid forever.

const std = @import("std");
const builtin = @import("builtin");
const truetype = @import("truetype.zig");
const hint = @import("hint.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Request = struct {
    /// CSS font-family list. Unquoted generic names (serif, sans-serif,
    /// monospace, ...) are recognized case-insensitively; a name still in
    /// CSS quotes is only ever a family name.
    families: []const []const u8,
    weight: u16 = 400,
    italic: bool = false,
};

pub const Match = struct {
    font: *const truetype.Font,
    /// Requested weight exceeds the face's by more than 200 (Skia's rule).
    synthetic_bold: bool,
    /// Italic requested but the face is upright.
    synthetic_italic: bool,
    /// Display family name of the chosen face.
    family: []const u8,
    /// The chosen face's own weight and slant.
    weight: u16,
    italic: bool,
    path: []const u8,
    face_index: u32,
};

/// Resolves a font-family list with the process-wide index. Null only when no
/// usable font is installed.
pub fn match(io: Io, request: Request) ?Match {
    return global.match(io, request);
}

/// Whether an installed face has `name` as its full or PostScript name (any
/// case): what a FontFace's local() source loads in Chrome, without the
/// family matching and substitutes of `match`.
pub fn hasLocalFace(io: Io, name: []const u8) bool {
    return global.hasLocalFace(io, name);
}

/// Per-character fallback with the process-wide index: the first family (in
/// `fallback_preference` order) with a face covering `codepoint`.
pub fn fallbackFor(io: Io, codepoint: u21, weight: u16, italic: bool) ?Match {
    return global.fallbackFor(io, codepoint, weight, italic);
}

/// The regular face of family `name` made bold or slanted, if it has
/// `codepoint`.
pub fn regularFor(io: Io, name: []const u8, codepoint: u21, weight: u16, italic: bool) ?Match {
    return global.regularFor(io, name, codepoint, weight, italic);
}

/// Replaces the process-wide index with a fresh one scanning `roots` (null =
/// the default directories). Frees the old one, so every Match returned
/// before (and its font) becomes invalid: tests only, with no other thread
/// using the index.
pub fn resetForTesting(io: Io, roots: ?[]const []const u8) void {
    global.mutex.lockUncancelable(io);
    global.deinitLocked();
    global = .init(std.heap.page_allocator, roots);
}

var global: Index = .init(std.heap.page_allocator, null);

// ---------------------------------------------------------------------------
// The desktop's interface font

const schemas_dir = "/usr/share/glib-2.0/schemas";

/// The family of the GNOME interface font, which Chrome on Linux takes as
/// system-ui (GTK's gtk-font-name): org.gnome.desktop.interface font-name as
/// GLib's schema overrides give it. In each section the last file in name
/// order wins; a section for one of `current_desktops` (XDG_CURRENT_DESKTOP,
/// colon-separated, the first taking priority) wins over the generic one,
/// which wins over the schema's own default. A user's own change (dconf) is
/// not read.
fn desktopFontFamily(io: Io, arena: Allocator, dir_path: []const u8, current_desktops: []const u8) ?[]const u8 {
    var desktops: std.ArrayList([]const u8) = .empty;
    var parts = std.mem.tokenizeScalar(u8, current_desktops, ':');
    while (parts.next()) |d| desktops.append(arena, d) catch return null;
    // [generic, desktops...]
    const values = arena.alloc(?[]const u8, desktops.items.len + 1) catch return null;
    @memset(values, null);
    var dir = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return null;
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".gschema.override")) continue;
        names.append(arena, arena.dupe(u8, entry.name) catch continue) catch continue;
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);
    for (names.items) |name| {
        const text = dir.readFileAlloc(io, name, arena, .limited(1 << 20)) catch continue;
        if (overrideFontName(text, null)) |v| values[0] = v;
        for (desktops.items, 1..) |d, k| {
            if (overrideFontName(text, d)) |v| values[k] = v;
        }
    }
    var value: ?[]const u8 = null;
    for (values[1..]) |v| if (v != null) {
        value = v;
        break;
    };
    if (value == null) value = values[0];
    if (value == null) {
        const xml = dir.readFileAlloc(io, "org.gnome.desktop.interface.gschema.xml", arena, .limited(1 << 20)) catch return null;
        value = schemaDefaultFontName(xml);
    }
    return pangoFamily(value orelse return null);
}

/// `font-name` in an override file's [org.gnome.desktop.interface], or its
/// [org.gnome.desktop.interface:`desktop`].
fn overrideFontName(text: []const u8, desktop: ?[]const u8) ?[]const u8 {
    const schema = "org.gnome.desktop.interface";
    var found: ?[]const u8 = null;
    var in_section = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (line[0] == '[') {
            const name = std.mem.trim(u8, line[1 .. std.mem.lastIndexOfScalar(u8, line, ']') orelse line.len], " ");
            in_section = if (desktop) |d|
                name.len == schema.len + 1 + d.len and std.mem.startsWith(u8, name, schema ++ ":") and std.mem.endsWith(u8, name, d)
            else
                std.mem.eql(u8, name, schema);
            continue;
        }
        if (!in_section) continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        if (!std.mem.eql(u8, std.mem.trim(u8, line[0..eq], " \t"), "font-name")) continue;
        found = unquote(std.mem.trim(u8, line[eq + 1 ..], " \t"));
    }
    return found;
}

fn schemaDefaultFontName(xml: []const u8) ?[]const u8 {
    const key = std.mem.find(u8, xml, "<key name=\"font-name\"") orelse return null;
    const open = std.mem.findPos(u8, xml, key, "<default>") orelse return null;
    const close = std.mem.findPos(u8, xml, open, "</default>") orelse return null;
    return unquote(std.mem.trim(u8, xml[open + "<default>".len .. close], " \t\r\n"));
}

fn unquote(v: []const u8) []const u8 {
    if (v.len >= 2 and (v[0] == '\'' or v[0] == '"') and v[v.len - 1] == v[0]) return v[1 .. v.len - 1];
    return v;
}

/// The family of a Pango font description, "Ubuntu Sans Bold 11": the first
/// of its families, without the size and style words after it.
fn pangoFamily(desc: []const u8) ?[]const u8 {
    var family = desc;
    if (std.mem.indexOfScalar(u8, family, ',')) |comma| family = family[0..comma];
    const styles = [_][]const u8{
        "normal",      "roman",           "oblique",         "italic",    "small-caps",     "thin",          "ultra-light", "extra-light",    "light",          "semi-light", "demi-light",
        "book",        "regular",         "medium",          "semi-bold", "demi-bold",      "bold",          "ultra-bold",  "extra-bold",     "heavy",          "black",      "ultra-heavy",
        "extra-heavy", "ultra-condensed", "extra-condensed", "condensed", "semi-condensed", "semi-expanded", "expanded",    "extra-expanded", "ultra-expanded",
    };
    while (true) {
        family = std.mem.trimEnd(u8, family, " ");
        const space = std.mem.lastIndexOfScalar(u8, family, ' ') orelse break;
        const word = family[space + 1 ..];
        const is_size = word.len > 0 and (std.ascii.isDigit(word[0]) or word[0] == '.');
        var is_style = false;
        for (styles) |st| {
            if (std.ascii.eqlIgnoreCase(word, st)) is_style = true;
        }
        if (!is_size and !is_style) break;
        family = family[0..space];
    }
    family = std.mem.trim(u8, family, " ");
    return if (family.len == 0) null else family;
}

// ---------------------------------------------------------------------------
// Data tables (Chrome on Linux)

pub const Generic = struct {
    name: []const u8,
    /// Tried in order; each goes through the same alias resolution as a
    /// family named by the page.
    families: []const []const u8,
};

// Chrome's default prefs: standard/serif "Times New Roman", sans-serif
// "Arial", fixed "Monospace" (fontconfig: DejaVu Sans Mono).
const serif_families: []const []const u8 = &.{ "Times New Roman", "DejaVu Serif", "Noto Serif", "FreeSerif" };
const sans_families: []const []const u8 = &.{ "Arial", "DejaVu Sans", "Noto Sans", "FreeSans" };
const mono_families: []const []const u8 = &.{ "DejaVu Sans Mono", "Liberation Mono", "Noto Sans Mono", "Noto Mono", "Ubuntu Mono", "FreeMono" };
const emoji_families: []const []const u8 = &.{ "Noto Color Emoji", "Twemoji", "JoyPixels", "Arial", "DejaVu Sans" };

// The rest have no setting of their own, so they are the standard font.
pub const generic_families = [_]Generic{
    .{ .name = "serif", .families = serif_families },
    .{ .name = "sans-serif", .families = sans_families },
    .{ .name = "monospace", .families = mono_families },
    .{ .name = "cursive", .families = serif_families },
    .{ .name = "fantasy", .families = serif_families },
    .{ .name = "system-ui", .families = sans_families },
    .{ .name = "ui-sans-serif", .families = serif_families },
    .{ .name = "ui-serif", .families = serif_families },
    .{ .name = "ui-monospace", .families = serif_families },
    .{ .name = "ui-rounded", .families = serif_families },
    .{ .name = "math", .families = serif_families },
    .{ .name = "emoji", .families = emoji_families },
    .{ .name = "fangsong", .families = serif_families },
};

/// Used when nothing in the list matched: Chrome's standard font, then
/// DejaVu; after that any installed face with glyf outlines.
pub const standard_families = [_][]const u8{ "Times New Roman", "DejaVu Serif", "DejaVu Sans" };

/// Skia's metric-compatible classes (SkFontConfigInterface_direct.cpp): a
/// missing family may be replaced by another member of its class, in this
/// order (fontconfig prefers Liberation, then the Chrome OS fonts).
pub const metric_classes = [_][]const []const u8{
    &.{ "Liberation Sans", "Arimo", "Arial" },
    &.{ "Liberation Serif", "Tinos", "Times New Roman" },
    &.{ "Liberation Mono", "Cousine", "Courier New" },
    &.{ "Caladea", "Cambria" },
    &.{ "Carlito", "Calibri" },
    &.{ "Symbol Neu", "Symbol" },
};

/// Blink's FontCache::AlternateFamilyName, tried when a family isn't found.
pub const alternate_names = [_][2][]const u8{
    .{ "Arial", "Helvetica" },
    .{ "Courier New", "Courier" },
    .{ "Times New Roman", "Times" },
};

pub const FallbackPreference = struct {
    name: []const u8,
    /// Also matches every family whose name starts with `name` (sorted by name).
    prefix: bool = false,
};

/// Per-character fallback order, after the families fontconfig's files prefer
/// for sans-serif (see `preferredFamilies`). Unlisted families follow, those
/// with glyf outlines first, in path order. Emoji presentation codepoints try
/// color fonts first.
pub const fallback_preference = [_]FallbackPreference{
    .{ .name = "DejaVu Sans" },
    .{ .name = "Liberation Sans" },
    .{ .name = "Noto Sans", .prefix = true },
    .{ .name = "FreeSans" },
    .{ .name = "FreeSerif" },
    .{ .name = "Droid Sans Fallback" },
};

/// Emoji_Presentation=Yes codepoints (Unicode emoji-data), condensed.
const emoji_presentation = [_][2]u21{
    .{ 0x231A, 0x231B },   .{ 0x23E9, 0x23EC },   .{ 0x23F0, 0x23F0 },   .{ 0x23F3, 0x23F3 },
    .{ 0x25FD, 0x25FE },   .{ 0x2614, 0x2615 },   .{ 0x2648, 0x2653 },   .{ 0x267F, 0x267F },
    .{ 0x2693, 0x2693 },   .{ 0x26A1, 0x26A1 },   .{ 0x26AA, 0x26AB },   .{ 0x26BD, 0x26BE },
    .{ 0x26C4, 0x26C5 },   .{ 0x26CE, 0x26CE },   .{ 0x26D4, 0x26D4 },   .{ 0x26EA, 0x26EA },
    .{ 0x26F2, 0x26F3 },   .{ 0x26F5, 0x26F5 },   .{ 0x26FA, 0x26FA },   .{ 0x26FD, 0x26FD },
    .{ 0x2705, 0x2705 },   .{ 0x270A, 0x270B },   .{ 0x2728, 0x2728 },   .{ 0x274C, 0x274C },
    .{ 0x274E, 0x274E },   .{ 0x2753, 0x2755 },   .{ 0x2757, 0x2757 },   .{ 0x2795, 0x2797 },
    .{ 0x27B0, 0x27B0 },   .{ 0x27BF, 0x27BF },   .{ 0x2B1B, 0x2B1C },   .{ 0x2B50, 0x2B50 },
    .{ 0x2B55, 0x2B55 },   .{ 0x1F004, 0x1F004 }, .{ 0x1F0CF, 0x1F0CF }, .{ 0x1F18E, 0x1F18E },
    .{ 0x1F191, 0x1F19A }, .{ 0x1F1E6, 0x1F1FF }, .{ 0x1F201, 0x1F201 }, .{ 0x1F21A, 0x1F21A },
    .{ 0x1F22F, 0x1F22F }, .{ 0x1F232, 0x1F236 }, .{ 0x1F238, 0x1F23A }, .{ 0x1F250, 0x1F251 },
    .{ 0x1F300, 0x1F320 }, .{ 0x1F32D, 0x1F335 }, .{ 0x1F337, 0x1F37C }, .{ 0x1F37E, 0x1F393 },
    .{ 0x1F3A0, 0x1F3CA }, .{ 0x1F3CF, 0x1F3D3 }, .{ 0x1F3E0, 0x1F3F0 }, .{ 0x1F3F4, 0x1F3F4 },
    .{ 0x1F3F8, 0x1F43E }, .{ 0x1F440, 0x1F440 }, .{ 0x1F442, 0x1F4FC }, .{ 0x1F4FF, 0x1F53D },
    .{ 0x1F54B, 0x1F54E }, .{ 0x1F550, 0x1F567 }, .{ 0x1F57A, 0x1F57A }, .{ 0x1F595, 0x1F596 },
    .{ 0x1F5A4, 0x1F5A4 }, .{ 0x1F5FB, 0x1F64F }, .{ 0x1F680, 0x1F6C5 }, .{ 0x1F6CC, 0x1F6CC },
    .{ 0x1F6D0, 0x1F6D2 }, .{ 0x1F6D5, 0x1F6D7 }, .{ 0x1F6DC, 0x1F6DF }, .{ 0x1F6EB, 0x1F6EC },
    .{ 0x1F6F4, 0x1F6FC }, .{ 0x1F7E0, 0x1F7EB }, .{ 0x1F7F0, 0x1F7F0 }, .{ 0x1F90C, 0x1F93A },
    .{ 0x1F93C, 0x1F945 }, .{ 0x1F947, 0x1F9FF }, .{ 0x1FA70, 0x1FAFF },
};

const fontconfig_dir = "/etc/fonts/conf.d";

const FontconfigGeneric = enum { @"sans-serif", serif, monospace };

/// The families fontconfig tries for `generic`, best first: what its files,
/// read in name order, prefer for it.
fn preferredFamilies(io: Io, arena: Allocator, dir_path: []const u8, generic: []const u8) []const []const u8 {
    var dir = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return &.{};
    defer dir.close(io);
    var files: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".conf")) continue;
        files.append(arena, arena.dupe(u8, entry.name) catch break) catch break;
    }
    std.mem.sort([]const u8, files.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);
    var names: std.ArrayList([]const u8) = .empty;
    for (files.items) |file| {
        const xml = dir.readFileAlloc(io, file, arena, .limited(1 << 20)) catch continue;
        appendPreferred(arena, xml, generic, &names) catch break;
    }
    return names.items;
}

fn appendPreferred(arena: Allocator, xml: []const u8, generic: []const u8, names: *std.ArrayList([]const u8)) !void {
    // Without its comments, which may hold aliases of their own.
    var text: std.ArrayList(u8) = .empty;
    var comments = std.mem.splitSequence(u8, xml, "<!--");
    try text.appendSlice(arena, comments.first());
    while (comments.next()) |part| {
        const end = std.mem.indexOf(u8, part, "-->") orelse continue;
        try text.appendSlice(arena, part[end + 3 ..]);
    }
    var aliases = std.mem.splitSequence(u8, text.items, "<alias");
    _ = aliases.first();
    while (aliases.next()) |rest| {
        const alias = rest[0 .. std.mem.indexOf(u8, rest, "</alias>") orelse continue];
        const start = std.mem.indexOf(u8, alias, "<prefer>") orelse continue;
        const end = std.mem.indexOfPos(u8, alias, start, "</prefer>") orelse continue;
        const matched = for ([_][]const u8{ alias[0..start], alias[end..] }) |part| {
            var it: FamilyIterator = .{ .xml = part };
            if (it.next()) |name| break std.mem.eql(u8, name, generic);
        } else false;
        if (!matched) continue;
        var it: FamilyIterator = .{ .xml = alias[start..end] };
        while (it.next()) |name| try names.append(arena, name);
    }
}

const FamilyIterator = struct {
    xml: []const u8,

    fn next(self: *FamilyIterator) ?[]const u8 {
        const open = "<family>";
        const start = (std.mem.indexOf(u8, self.xml, open) orelse return null) + open.len;
        const end = std.mem.indexOfPos(u8, self.xml, start, "</family>") orelse return null;
        defer self.xml = self.xml[end..];
        return std.mem.trim(u8, self.xml[start..end], " \t\r\n");
    }
};

fn isEmojiPresentation(cp: u21) bool {
    if (cp < 0x231A) return false;
    for (emoji_presentation) |r| {
        if (cp < r[0]) return false;
        if (cp <= r[1]) return true;
    }
    return false;
}

const max_name_len = 256;
const max_name_table = 1 << 20;
const max_cmap_table = 16 << 20;
const max_font_file = 512 << 20;
const max_dir_depth = 16;
const max_faces_per_file = 256;
const none: u32 = std.math.maxInt(u32);

// ---------------------------------------------------------------------------
// Index

const Style = enum { normal, italic, oblique };

const FileEntry = struct {
    path: []const u8,
    /// Whole file, read on first use (owned by `Index.gpa`).
    data: ?[]u8 = null,
    failed: bool = false,
};

const Face = struct {
    file: u32,
    face_index: u32,
    family: []const u8,
    weight: u16,
    width: u16,
    style: Style,
    has_glyf: bool,
    color: bool,
    cmap: truetype.TableRecord,
    maxp: truetype.TableRecord,
    font: ?*truetype.Font = null,
    coverage: ?[]const truetype.Range = null,
    broken: bool = false,
};

const Family = struct {
    name: []const u8,
    key: []const u8,
    faces: std.ArrayList(u32) = .empty,
    /// Primary family (typographic, else legacy name) of at least one face.
    primary: bool = false,
    any_glyf: bool = false,
    color: bool = false,
};

pub const Stats = struct {
    files: usize,
    faces: usize,
    families: usize,
    scan_ns: u64,
};

pub const Index = struct {
    /// Owns loaded font files.
    gpa: Allocator,
    /// Everything else: paths, names, faces, families, caches.
    arena: std.heap.ArenaAllocator,
    /// Directories to scan; null = the default system and user directories.
    roots: ?[]const []const u8,
    mutex: Io.Mutex = .init,
    scanned: bool = false,
    scan_ns: u64 = 0,
    files: std.ArrayList(FileEntry) = .empty,
    faces: std.ArrayList(Face) = .empty,
    families: std.ArrayList(Family) = .empty,
    by_name: std.StringHashMapUnmanaged(u32) = .empty,
    /// Every face's full and PostScript names, lowercase.
    local_names: std.StringHashMapUnmanaged(void) = .empty,
    fallback_order: ?[]const u32 = null,
    /// See `preferred`.
    preferred_families: std.EnumArray(FontconfigGeneric, ?u32) = .initFill(null),
    /// codepoint -> family id (or `none`).
    fallback_cache: std.AutoHashMapUnmanaged(u21, u32) = .empty,
    /// The desktop's interface font family, which system-ui tries first.
    ui_family: ?[]const u8 = null,

    pub fn init(gpa: Allocator, roots: ?[]const []const u8) Index {
        return .{ .gpa = gpa, .arena = .init(gpa), .roots = roots };
    }

    /// Frees everything; every Match returned by this index becomes invalid.
    pub fn deinit(self: *Index) void {
        self.deinitLocked();
    }

    fn deinitLocked(self: *Index) void {
        for (self.faces.items) |face| {
            const font = face.font orelse continue;
            if (font.hinted) |hinted| hint.close(hinted);
        }
        for (self.files.items) |f| {
            if (f.data) |d| self.gpa.free(d);
        }
        self.arena.deinit();
    }

    pub fn hasLocalFace(self: *Index, io: Io, name: []const u8) bool {
        var buf: [max_name_len]u8 = undefined;
        if (name.len == 0 or name.len > buf.len) return false;
        const key = std.ascii.lowerString(&buf, name);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.ensureScanned(io);
        return self.local_names.contains(key);
    }

    pub fn match(self: *Index, io: Io, request: Request) ?Match {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.ensureScanned(io);

        for (request.families) |raw| {
            const name, const quoted = cleanName(raw);
            if (name.len == 0) continue;
            if (if (quoted) null else genericFor(name)) |generic| {
                if (std.mem.eql(u8, generic.name, "system-ui")) {
                    if (self.ui_family) |ui| if (self.resolve(io, ui, request)) |m| return m;
                    if (self.preferred(io, .@"sans-serif")) |fid| if (self.pickFace(io, fid, request.weight, request.italic, null)) |m| return m;
                }
                for (generic.families) |family| {
                    if (self.resolve(io, family, request)) |m| return m;
                }
                continue;
            }
            if (self.resolve(io, name, request)) |m| return m;
        }
        for (standard_families) |family| {
            if (self.resolve(io, family, request)) |m| return m;
        }
        // Any installed face, glyf outlines first, in path order.
        for ([_]bool{ true, false }) |need_glyf| {
            for (self.families.items, 0..) |family, fid| {
                if (!family.primary or (need_glyf and !family.any_glyf)) continue;
                if (self.pickFace(io, @intCast(fid), request.weight, request.italic, null)) |m| return m;
            }
        }
        return null;
    }

    pub fn fallbackFor(self: *Index, io: Io, codepoint: u21, weight: u16, italic: bool) ?Match {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.ensureScanned(io);

        while (true) {
            const fid = self.fallbackFamily(io, codepoint) orelse return null;
            // Blink asks fontconfig without a style.
            if (self.regularFace(io, fid, codepoint, weight, italic)) |m| return m;
            // Every covering face of `fid` failed to load (they are now marked
            // broken, so the family no longer covers `codepoint`): search again.
            _ = self.fallback_cache.remove(codepoint);
        }
    }

    pub fn stats(self: *Index, io: Io) Stats {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.ensureScanned(io);
        return .{
            .files = self.files.items.len,
            .faces = self.faces.items.len,
            .families = self.families.items.len,
            .scan_ns = self.scan_ns,
        };
    }

    // -- resolution --------------------------------------------------------

    fn findFamily(self: *const Index, name: []const u8) ?u32 {
        var buf: [max_name_len]u8 = undefined;
        if (name.len > buf.len) return null;
        return self.by_name.get(std.ascii.lowerString(&buf, name));
    }

    /// The regular face of a family, which Skia then makes bold or slanted.
    fn regularFace(self: *Index, io: Io, fid: u32, codepoint: u21, weight: u16, italic: bool) ?Match {
        var out = self.pickFace(io, fid, 400, false, codepoint) orelse return null;
        out.synthetic_bold = weight >= 600 and out.weight < 600;
        out.synthetic_italic = italic and !out.italic;
        return out;
    }

    pub fn regularFor(self: *Index, io: Io, raw: []const u8, codepoint: u21, weight: u16, italic: bool) ?Match {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.ensureScanned(io);
        // An emoji goes to the emoji font.
        if (isEmojiPresentation(codepoint)) return null;
        const name, const quoted = cleanName(raw);
        // Blink passes a generic family's name on to fontconfig here.
        const generic = if (quoted) null else std.meta.stringToEnum(FontconfigGeneric, name);
        if (generic) |g| return self.regularFace(io, self.preferred(io, g) orelse return null, codepoint, weight, italic);
        const m = self.resolve(io, name, .{ .families = &.{}, .weight = 400 }) orelse return null;
        return self.regularFace(io, self.findFamily(m.family) orelse return null, codepoint, weight, italic);
    }

    /// The installed family fontconfig prefers for `generic`.
    fn preferred(self: *Index, io: Io, generic: FontconfigGeneric) ?u32 {
        const slot = self.preferred_families.getPtr(generic);
        if (slot.* == null) {
            slot.* = none;
            for (preferredFamilies(io, self.arena.allocator(), fontconfig_dir, @tagName(generic))) |name| {
                slot.* = self.findFamily(name) orelse continue;
                break;
            }
        }
        return if (slot.*.? == none) null else slot.*;
    }

    /// `name`, its metric-compatible substitutes, then Blink's alternate
    /// name and its substitutes.
    fn resolve(self: *Index, io: Io, name: []const u8, request: Request) ?Match {
        var candidates: [16][]const u8 = undefined;
        var n: usize = 0;
        const add = struct {
            fn f(list: *[16][]const u8, len: *usize, family: []const u8) void {
                for (list[0..len.*]) |c| {
                    if (std.ascii.eqlIgnoreCase(c, family)) return;
                }
                if (len.* == list.len) return;
                list[len.*] = family;
                len.* += 1;
            }
        }.f;
        add(&candidates, &n, name);
        if (metricClass(name)) |class| for (class) |c| add(&candidates, &n, c);
        if (alternateName(name)) |alt| {
            add(&candidates, &n, alt);
            if (metricClass(alt)) |class| for (class) |c| add(&candidates, &n, c);
        }
        for (candidates[0..n]) |candidate| {
            const fid = self.findFamily(candidate) orelse continue;
            if (self.pickFace(io, fid, request.weight, request.italic, null)) |m| return m;
        }
        return null;
    }

    /// Best loadable face of the family for the requested style (CSS font
    /// matching: stretch, then style, then weight), optionally restricted to
    /// faces covering `codepoint`.
    fn pickFace(self: *Index, io: Io, fid: u32, weight: u16, italic: bool, codepoint: ?u21) ?Match {
        while (true) {
            const face_id = self.selectFace(io, fid, weight, italic, codepoint) orelse return null;
            const font = self.loadFace(io, face_id) orelse continue;
            const face = &self.faces.items[face_id];
            return .{
                .font = font,
                .synthetic_bold = weight > face.weight + 200,
                .synthetic_italic = italic and face.style == .normal,
                .family = face.family,
                .weight = face.weight,
                .italic = face.style != .normal,
                .path = self.files.items[face.file].path,
                .face_index = face.face_index,
            };
        }
    }

    fn selectFace(self: *Index, io: Io, fid: u32, weight: u16, italic: bool, codepoint: ?u21) ?u32 {
        var best: ?u32 = null;
        var best_key: u64 = std.math.maxInt(u64);
        for (self.families.items[fid].faces.items) |face_id| {
            const face = &self.faces.items[face_id];
            if (face.broken) continue;
            if (codepoint) |cp| {
                if (!self.covers(io, face_id, cp)) continue;
            }
            const key = (@as(u64, widthKey(face.width)) << 32) |
                (@as(u64, styleKey(face.style, italic)) << 16) |
                weightKey(weight, face.weight);
            if (key < best_key) {
                best_key = key;
                best = face_id;
            }
        }
        return best;
    }

    // -- per-character fallback ---------------------------------------------

    fn fallbackFamily(self: *Index, io: Io, cp: u21) ?u32 {
        if (self.fallback_cache.get(cp)) |fid| return if (fid == none) null else fid;
        const order = self.fallbackOrder(io);
        var found: u32 = none;
        if (isEmojiPresentation(cp)) {
            for (order) |fid| {
                if (self.families.items[fid].color and self.familyCovers(io, fid, cp)) {
                    found = fid;
                    break;
                }
            }
        }
        if (found == none) {
            for (order) |fid| {
                if (self.familyCovers(io, fid, cp)) {
                    found = fid;
                    break;
                }
            }
        }
        self.fallback_cache.put(self.arena.allocator(), cp, found) catch {};
        return if (found == none) null else found;
    }

    fn familyCovers(self: *Index, io: Io, fid: u32, cp: u21) bool {
        for (self.families.items[fid].faces.items) |face_id| {
            if (!self.faces.items[face_id].broken and self.covers(io, face_id, cp)) return true;
        }
        return false;
    }

    fn fallbackOrder(self: *Index, io: Io) []const u32 {
        if (self.fallback_order) |order| return order;
        const arena = self.arena.allocator();
        var list: std.ArrayList(u32) = .empty;
        for (self.families.items, 0..) |family, fid| {
            if (family.primary) list.append(arena, @intCast(fid)) catch break;
        }
        const Ctx = struct {
            families: []const Family,
            /// Family id to its place among fontconfig's preferences.
            ranks: *const std.AutoHashMapUnmanaged(u32, usize),

            fn tier(family: *const Family) usize {
                for (fallback_preference, 0..) |pref, i| {
                    const hit = if (pref.prefix)
                        std.ascii.startsWithIgnoreCase(family.key, pref.name)
                    else
                        std.ascii.eqlIgnoreCase(family.key, pref.name);
                    if (hit) return i;
                }
                return fallback_preference.len;
            }

            fn lessThan(ctx: @This(), a: u32, b: u32) bool {
                const ra = ctx.ranks.get(a) orelse std.math.maxInt(usize);
                const rb = ctx.ranks.get(b) orelse std.math.maxInt(usize);
                if (ra != rb) return ra < rb;
                const fa = &ctx.families[a];
                const fb = &ctx.families[b];
                if (fa.any_glyf != fb.any_glyf) return fa.any_glyf;
                const ta = tier(fa);
                const tb = tier(fb);
                if (ta != tb) return ta < tb;
                // Listed tiers sort by name; the rest keep path order.
                if (ta < fallback_preference.len and !std.mem.eql(u8, fa.key, fb.key)) {
                    return std.mem.lessThan(u8, fa.key, fb.key);
                }
                return a < b;
            }
        };
        var ranks: std.AutoHashMapUnmanaged(u32, usize) = .empty;
        for (preferredFamilies(io, arena, fontconfig_dir, "sans-serif"), 0..) |name, i| {
            const fid = self.findFamily(name) orelse continue;
            const entry = ranks.getOrPut(arena, fid) catch break;
            if (!entry.found_existing) entry.value_ptr.* = i;
        }
        std.mem.sort(u32, list.items, Ctx{ .families = self.families.items, .ranks = &ranks }, Ctx.lessThan);
        self.fallback_order = list.items;
        return list.items;
    }

    fn covers(self: *Index, io: Io, face_id: u32, cp: u21) bool {
        const face = &self.faces.items[face_id];
        if (face.coverage == null) face.coverage = self.loadCoverage(io, face) orelse &.{};
        return truetype.rangesContain(face.coverage.?, cp);
    }

    fn loadCoverage(self: *Index, io: Io, face: *const Face) ?[]const truetype.Range {
        const arena = self.arena.allocator();
        if (face.font) |font| {
            const ranges = font.coverage(self.gpa) catch return null;
            defer self.gpa.free(ranges);
            return arena.dupe(truetype.Range, ranges) catch null;
        }
        // Read just maxp and cmap rather than the whole file.
        const file = Io.Dir.cwd().openFile(io, self.files.items[face.file].path, .{}) catch return null;
        defer file.close(io);
        var maxp: [6]u8 = undefined;
        const num_glyphs = std.mem.readInt(u16, (readAt(io, file, &maxp, face.maxp.offset) orelse return null)[4..6], .big);
        if (face.cmap.length > max_cmap_table) return null;
        const cmap = self.gpa.alloc(u8, face.cmap.length) catch return null;
        defer self.gpa.free(cmap);
        _ = readAt(io, file, cmap, face.cmap.offset) orelse return null;
        const ranges = truetype.Cmap.init(cmap).coverage(self.gpa, num_glyphs) catch return null;
        defer self.gpa.free(ranges);
        return arena.dupe(truetype.Range, ranges) catch null;
    }

    // -- loading -----------------------------------------------------------

    fn loadFace(self: *Index, io: Io, face_id: u32) ?*const truetype.Font {
        const face = &self.faces.items[face_id];
        if (face.font) |font| return font;
        if (face.broken) return null;
        face.broken = true; // until proven otherwise
        const data = self.loadFile(io, face.file) orelse return null;
        const font = self.arena.allocator().create(truetype.Font) catch return null;
        font.* = truetype.Font.init(data, face.face_index) catch return null;
        font.hinted = hint.open(data, face.face_index);
        face.font = font;
        face.broken = false;
        return font;
    }

    fn loadFile(self: *Index, io: Io, file_id: u32) ?[]const u8 {
        const entry = &self.files.items[file_id];
        if (entry.data) |data| return data;
        if (entry.failed) return null;
        entry.failed = true; // until proven otherwise
        const file = Io.Dir.cwd().openFile(io, entry.path, .{}) catch return null;
        defer file.close(io);
        const size = file.length(io) catch return null;
        if (size > max_font_file) return null;
        const data = self.gpa.alloc(u8, @intCast(size)) catch return null;
        const n = file.readPositionalAll(io, data, 0) catch 0;
        if (n != data.len) {
            self.gpa.free(data);
            return null;
        }
        entry.data = data;
        entry.failed = false;
        return data;
    }

    // -- scanning ----------------------------------------------------------

    fn ensureScanned(self: *Index, io: Io) void {
        if (self.scanned) return;
        self.scanned = true;
        const start = Io.Timestamp.now(io, .awake);
        self.scan(io);
        const ns = start.untilNow(io, .awake).toNanoseconds();
        self.scan_ns = @intCast(@max(ns, 0));
    }

    fn scan(self: *Index, io: Io) void {
        const arena = self.arena.allocator();
        if (self.roots == null) self.ui_family = desktopFontFamily(io, arena, schemas_dir, getenv("XDG_CURRENT_DESKTOP") orelse "");
        var paths: std.ArrayList(FoundFile) = .empty;
        defer paths.deinit(self.gpa);
        for (self.rootList()) |root| self.walk(io, root, 0, &paths);
        // Deterministic order; real files before symlinks so that a file
        // reached both ways is recorded under its own name.
        std.mem.sort(FoundFile, paths.items, {}, struct {
            fn lt(_: void, a: FoundFile, b: FoundFile) bool {
                if (a.link != b.link) return !a.link;
                return std.mem.lessThan(u8, a.path, b.path);
            }
        }.lt);

        var ctx: ScanContext = .{ .gpa = self.gpa };
        defer ctx.deinit();
        for (paths.items) |found| self.indexFile(io, found.path, &ctx);

        // Families, in face (path) order.
        for (ctx.members.items) |m| {
            const gop = self.by_name.getOrPut(arena, m.key) catch return;
            if (!gop.found_existing) {
                gop.value_ptr.* = @intCast(self.families.items.len);
                self.families.append(arena, .{ .name = m.name, .key = m.key }) catch return;
            }
            const family = &self.families.items[gop.value_ptr.*];
            family.faces.append(arena, m.face) catch return;
            const face = &self.faces.items[m.face];
            if (m.primary) family.primary = true;
            if (face.has_glyf) family.any_glyf = true;
            if (face.color) family.color = true;
        }
    }

    fn rootList(self: *Index) []const []const u8 {
        if (self.roots) |roots| return roots;
        const arena = self.arena.allocator();
        var list: std.ArrayList([]const u8) = .empty;
        list.appendSlice(arena, &.{ "/usr/share/fonts", "/usr/local/share/fonts" }) catch return list.items;
        const home = getenv("HOME");
        if (getenv("XDG_DATA_HOME")) |xdg| {
            if (joinPath(arena, xdg, "fonts")) |p| list.append(arena, p) catch {} else |_| {}
        } else if (home) |h| {
            if (joinPath(arena, h, ".local/share/fonts")) |p| list.append(arena, p) catch {} else |_| {}
        }
        if (home) |h| {
            if (joinPath(arena, h, ".fonts")) |p| list.append(arena, p) catch {} else |_| {}
        }
        return list.items;
    }

    const FoundFile = struct { path: []const u8, link: bool };

    fn walk(self: *Index, io: Io, path: []const u8, depth: usize, out: *std.ArrayList(FoundFile)) void {
        if (depth > max_dir_depth) return;
        var dir = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return;
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch null) |entry| {
            if (entry.name.len == 0 or entry.name[0] == '.') continue;
            var kind = entry.kind;
            if (kind == .sym_link or kind == .unknown) {
                const st = dir.statFile(io, entry.name, .{}) catch continue;
                kind = st.kind;
            }
            switch (kind) {
                .directory => {
                    const sub = joinPath(self.gpa, path, entry.name) catch continue;
                    defer self.gpa.free(sub);
                    self.walk(io, sub, depth + 1, out);
                },
                .file => {
                    if (!isFontFile(entry.name)) continue;
                    const full = joinPath(self.arena.allocator(), path, entry.name) catch continue;
                    out.append(self.gpa, .{ .path = full, .link = entry.kind != .file }) catch return;
                },
                else => {},
            }
        }
    }

    fn indexFile(self: *Index, io: Io, path: []const u8, ctx: *ScanContext) void {
        const file = Io.Dir.cwd().openFile(io, path, .{}) catch return;
        defer file.close(io);
        const st = file.stat(io) catch return;
        if (st.kind != .file) return;
        // The same file reached through a symlink or another root.
        const seen = ctx.seen.getOrPut(ctx.gpa, .{ .inode = st.inode, .size = st.size }) catch return;
        if (seen.found_existing) return;

        var header: [12]u8 = undefined;
        const h = readAt(io, file, &header, 0) orelse return;
        var offsets_buf: [max_faces_per_file]u32 = undefined;
        var offsets: []const u32 = &.{0};
        if (std.mem.readInt(u32, h[0..4], .big) == truetype.tag("ttcf")) {
            const n = @min(std.mem.readInt(u32, h[8..12], .big), max_faces_per_file);
            const raw = ctx.buffer(.dir, 4 * n) orelse return;
            _ = readAt(io, file, raw, 12) orelse return;
            for (0..n) |i| offsets_buf[i] = std.mem.readInt(u32, raw[4 * i ..][0..4], .big);
            offsets = offsets_buf[0..n];
        }

        const file_id: u32 = @intCast(self.files.items.len);
        self.files.append(self.arena.allocator(), .{ .path = path }) catch return;
        var added = false;
        for (offsets, 0..) |offset, face_index| {
            if (self.indexFace(io, file, st.size, file_id, @intCast(face_index), offset, ctx)) added = true;
        }
        if (!added) _ = self.files.pop();
    }

    /// Records one face from its table directory and head / OS/2 / name
    /// tables (positional reads; the rest of the file is not read).
    fn indexFace(self: *Index, io: Io, file: Io.File, file_size: u64, file_id: u32, face_index: u32, offset: u32, ctx: *ScanContext) bool {
        const tag = truetype.tag;
        const find = truetype.findTable;
        var header: [12]u8 = undefined;
        const h = readAt(io, file, &header, offset) orelse return false;
        const dir_size = truetype.directorySize(h) orelse return false;
        const dir = ctx.buffer(.dir, dir_size) orelse return false;
        _ = readAt(io, file, dir, offset) orelse return false;

        const head_rec = find(dir, tag("head")) orelse return false;
        const cmap_rec = find(dir, tag("cmap")) orelse return false;
        const maxp_rec = find(dir, tag("maxp")) orelse return false;
        const name_rec = find(dir, tag("name")) orelse return false;
        if (find(dir, tag("hhea")) == null or find(dir, tag("hmtx")) == null) return false;
        for ([_]truetype.TableRecord{ head_rec, cmap_rec, maxp_rec, name_rec }) |rec| {
            if (@as(u64, rec.offset) + rec.length > file_size) return false;
        }
        if (maxp_rec.length < 6 or head_rec.length < 54) return false;

        var head_buf: [54]u8 = undefined;
        const head = truetype.parseHead(readAt(io, file, &head_buf, head_rec.offset) orelse return false) orelse return false;

        var os2: ?truetype.Os2 = null;
        if (find(dir, tag("OS/2"))) |rec| {
            var buf: [100]u8 = undefined;
            const len = @min(rec.length, buf.len);
            if (@as(u64, rec.offset) + len <= file_size) {
                if (readAt(io, file, buf[0..len], rec.offset)) |t| os2 = truetype.parseOs2(t);
            }
        }

        const names = ctx.buffer(.name, @min(name_rec.length, max_name_table)) orelse return false;
        _ = readAt(io, file, names, name_rec.offset) orelse return false;
        var typo_buf: [max_name_len]u8 = undefined;
        var legacy_buf: [max_name_len]u8 = undefined;
        const typo = truetype.nameString(names, truetype.name_id.typographic_family, &typo_buf);
        const legacy = truetype.nameString(names, truetype.name_id.family, &legacy_buf);
        const primary = typo orelse legacy orelse return false;

        const fs: u16 = if (os2) |o| o.fs_selection else 0;
        const style: Style = if (fs & truetype.Os2.fs_oblique != 0)
            .oblique
        else if (fs & truetype.Os2.fs_italic != 0 or head.mac_style & 2 != 0)
            .italic
        else
            .normal;
        const weight: u16 = if (os2) |o| o.weight_class else if (head.mac_style & 1 != 0) 700 else 400;

        const face_id: u32 = @intCast(self.faces.items.len);
        const display = self.arena.allocator().dupe(u8, primary) catch return false;
        self.faces.append(self.arena.allocator(), .{
            .file = file_id,
            .face_index = face_index,
            .family = display,
            .weight = weight,
            .width = if (os2) |o| o.width_class else 5,
            .style = style,
            .has_glyf = find(dir, tag("glyf")) != null and find(dir, tag("loca")) != null,
            .color = find(dir, tag("CBDT")) != null or find(dir, tag("COLR")) != null or
                find(dir, tag("sbix")) != null or find(dir, tag("SVG ")) != null,
            .cmap = cmap_rec,
            .maxp = maxp_rec,
        }) catch return false;
        self.addMember(ctx, display, face_id, true) catch return false;
        inline for (.{ truetype.name_id.full, truetype.name_id.postscript }) |id| {
            var buf: [max_name_len]u8 = undefined;
            if (truetype.nameString(names, id, &buf)) |local| {
                self.addLocalName(local) catch {};
            }
        }
        if (typo != null) {
            if (legacy) |l| {
                if (!std.ascii.eqlIgnoreCase(l, primary)) self.addMember(ctx, l, face_id, false) catch {};
            }
        }
        return true;
    }

    fn addLocalName(self: *Index, name: []const u8) !void {
        const arena = self.arena.allocator();
        const key = try arena.alloc(u8, name.len);
        _ = std.ascii.lowerString(key, name);
        try self.local_names.put(arena, key, {});
    }

    fn addMember(self: *Index, ctx: *ScanContext, name: []const u8, face: u32, primary: bool) !void {
        const arena = self.arena.allocator();
        const key = try arena.alloc(u8, name.len);
        _ = std.ascii.lowerString(key, name);
        const display = if (primary) name else try arena.dupe(u8, name);
        try ctx.members.append(ctx.gpa, .{ .key = key, .name = display, .face = face, .primary = primary });
    }
};

/// Scratch state of one scan.
const ScanContext = struct {
    gpa: Allocator,
    seen: std.AutoHashMapUnmanaged(FileKey, void) = .empty,
    members: std.ArrayList(Membership) = .empty,
    dir_buf: std.ArrayList(u8) = .empty,
    name_buf: std.ArrayList(u8) = .empty,

    const FileKey = struct { inode: Io.File.INode, size: u64 };

    const Membership = struct {
        key: []const u8,
        name: []const u8,
        face: u32,
        primary: bool,
    };

    fn deinit(self: *ScanContext) void {
        self.seen.deinit(self.gpa);
        self.members.deinit(self.gpa);
        self.dir_buf.deinit(self.gpa);
        self.name_buf.deinit(self.gpa);
    }

    fn buffer(self: *ScanContext, which: enum { dir, name }, len: usize) ?[]u8 {
        const list = switch (which) {
            .dir => &self.dir_buf,
            .name => &self.name_buf,
        };
        list.resize(self.gpa, len) catch return null;
        return list.items;
    }
};

fn readAt(io: Io, file: Io.File, buf: []u8, offset: u64) ?[]u8 {
    const n = file.readPositionalAll(io, buf, offset) catch return null;
    if (n != buf.len) return null;
    return buf;
}

fn getenv(name: [:0]const u8) ?[]const u8 {
    if (builtin.link_libc) {
        const value = std.c.getenv(name) orelse return null;
        return std.mem.span(value);
    }
    if (builtin.is_test) return std.testing.environ.getPosix(name);
    return null;
}

fn joinPath(allocator: Allocator, dir: []const u8, name: []const u8) ![]const u8 {
    const sep = if (dir.len > 0 and dir[dir.len - 1] == '/') "" else "/";
    return std.mem.concat(allocator, u8, &.{ dir, sep, name });
}

fn isFontFile(name: []const u8) bool {
    for ([_][]const u8{ ".ttf", ".otf", ".ttc", ".otc" }) |ext| {
        if (std.ascii.endsWithIgnoreCase(name, ext)) return true;
    }
    return false;
}

/// Trims the name and strips CSS quotes; a quoted name is never a generic
/// family (`"serif"` names a font called serif).
fn cleanName(raw: []const u8) struct { []const u8, bool } {
    const s = std.mem.trim(u8, raw, " \t\r\n\x0c");
    if (s.len >= 2 and (s[0] == '"' or s[0] == '\'') and s[s.len - 1] == s[0]) {
        return .{ std.mem.trim(u8, s[1 .. s.len - 1], " \t\r\n\x0c"), true };
    }
    return .{ s, false };
}

fn genericFor(name: []const u8) ?*const Generic {
    for (&generic_families) |*g| {
        if (std.ascii.eqlIgnoreCase(g.name, name)) return g;
    }
    return null;
}

fn metricClass(name: []const u8) ?[]const []const u8 {
    for (metric_classes) |class| {
        for (class) |member| {
            if (std.ascii.eqlIgnoreCase(member, name)) return class;
        }
    }
    return null;
}

fn alternateName(name: []const u8) ?[]const u8 {
    for (alternate_names) |pair| {
        if (std.ascii.eqlIgnoreCase(pair[0], name)) return pair[1];
        if (std.ascii.eqlIgnoreCase(pair[1], name)) return pair[0];
    }
    return null;
}

/// font-stretch: normal first, then narrower (descending), then wider.
fn widthKey(width: u16) u16 {
    if (width == 5) return 0;
    if (width < 5) return 5 - width;
    return 4 + (width - 5);
}

/// font-style: italic wants italic > oblique > normal; normal wants
/// normal > oblique > italic.
fn styleKey(style: Style, italic: bool) u16 {
    return switch (style) {
        .oblique => 1,
        .italic => if (italic) 0 else 2,
        .normal => if (italic) 2 else 0,
    };
}

/// font-weight matching order (CSS Fonts 4 §5.2), lower is better.
fn weightKey(desired: u16, w: u16) u16 {
    if (desired >= 400 and desired <= 500) {
        if (w >= desired and w <= 500) return w - desired;
        if (w < desired) return 1000 + (desired - w);
        return 2000 + (w - 500);
    }
    if (desired < 400) {
        if (w <= desired) return desired - w;
        return 1000 + (w - desired);
    }
    if (w >= desired) return w - desired;
    return 1000 + (desired - w);
}

// ---------------------------------------------------------------------------
// Tests (against the installed system fonts; skipped when they are missing)

const testing = std.testing;

/// Test details, printed when `verbose` is set.
const verbose = false;
fn note(comptime fmt: []const u8, args: anytype) void {
    if (verbose) std.debug.print(fmt, args);
}

fn expectFamily(index: *Index, families: []const []const u8, want: []const u8) !Match {
    const m = index.match(testing.io, .{ .families = families }) orelse return error.TestUnexpectedResult;
    if (!std.mem.eql(u8, m.family, want)) {
        note("match({s}) = '{s}', want '{s}'\n", .{ families[0], m.family, want });
        return error.TestUnexpectedResult;
    }
    return m;
}

/// A fresh index over the default directories, or SkipZigTest when the
/// fonts these tests rely on aren't installed.
fn systemIndex(required: []const []const u8) !Index {
    var index: Index = .init(testing.allocator, null);
    errdefer index.deinit();
    const st = index.stats(testing.io);
    if (st.faces == 0) return error.SkipZigTest;
    for (required) |family| {
        if (index.findFamily(family) == null) return error.SkipZigTest;
    }
    return index;
}

test "font_index: first match timing" {
    const io = testing.io;
    var index: Index = .init(testing.allocator, null);
    defer index.deinit();
    const start = Io.Timestamp.now(io, .awake);
    const m = index.match(io, .{ .families = &.{"sans-serif"} }) orelse return error.SkipZigTest;
    const total = start.untilNow(io, .awake);
    const st = index.stats(io);
    note("font_index: scan {d:.1}ms, first match (scan + load) {d:.1}ms: {d} files, {d} faces, {d} families -> '{s}' ({s})\n", .{
        @as(f64, @floatFromInt(st.scan_ns)) / 1e6,
        @as(f64, @floatFromInt(total.toNanoseconds())) / 1e6,
        st.files,
        st.faces,
        st.families,
        m.family,
        m.path,
    });
    try testing.expect(total.toMilliseconds() < 1000);
}

test "font_index: local() takes a face's full or PostScript name" {
    const io = testing.io;
    var index: Index = .init(testing.allocator, &.{"src/rust/render/fonts"});
    defer index.deinit();
    try testing.expect(index.hasLocalFace(io, "DejaVu Sans"));
    try testing.expect(index.hasLocalFace(io, "dejavu sans bold"));
    try testing.expect(index.hasLocalFace(io, "DejaVuSans-Bold"));
    try testing.expect(index.hasLocalFace(io, "DejaVuSansMono"));
    // a family or a substitute isn't a face's name
    try testing.expect(!index.hasLocalFace(io, "DejaVu"));
    try testing.expect(!index.hasLocalFace(io, "Arial"));
    try testing.expect(!index.hasLocalFace(io, ""));
}

test "font_index: generic and named families" {
    var index = try systemIndex(&.{ "liberation sans", "liberation serif", "liberation mono", "dejavu sans", "dejavu sans mono" });
    defer index.deinit();

    _ = try expectFamily(&index, &.{"sans-serif"}, "Liberation Sans");
    _ = try expectFamily(&index, &.{"serif"}, "Liberation Serif");
    _ = try expectFamily(&index, &.{"monospace"}, "DejaVu Sans Mono");
    _ = try expectFamily(&index, &.{"aanotafontaa"}, "Liberation Serif");
    _ = try expectFamily(&index, &.{}, "Liberation Serif");
    _ = try expectFamily(&index, &.{"Arial"}, "Liberation Sans");
    _ = try expectFamily(&index, &.{"Helvetica"}, "Liberation Sans");
    _ = try expectFamily(&index, &.{"Times New Roman"}, "Liberation Serif");
    _ = try expectFamily(&index, &.{"Times"}, "Liberation Serif");
    _ = try expectFamily(&index, &.{"Courier New"}, "Liberation Mono");
    _ = try expectFamily(&index, &.{"Courier"}, "Liberation Mono");
    _ = try expectFamily(&index, &.{"Arimo"}, "Liberation Sans");
    _ = try expectFamily(&index, &.{"DejaVu Sans"}, "DejaVu Sans");
    _ = try expectFamily(&index, &.{"dejavu SANS"}, "DejaVu Sans");
    _ = try expectFamily(&index, &.{"\"DejaVu Sans\""}, "DejaVu Sans");
    _ = try expectFamily(&index, &.{"Liberation Mono"}, "Liberation Mono");
    _ = try expectFamily(&index, &.{ "Nonexistent", "monospace" }, "DejaVu Sans Mono");
    _ = try expectFamily(&index, &.{ "Nonexistent", "Arial", "serif" }, "Liberation Sans");
    _ = try expectFamily(&index, &.{"SANS-SERIF"}, "Liberation Sans");
    // Quoted: a family called "monospace", not installed -> standard font.
    _ = try expectFamily(&index, &.{"\"monospace\""}, "Liberation Serif");

    // Installed families by their real names, when present.
    for ([_][]const u8{ "Noto Sans", "FreeSans", "Ubuntu", "Lato", "Noto Color Emoji" }) |family| {
        if (index.findFamily(family) == null) continue;
        _ = try expectFamily(&index, &.{family}, family);
    }
    if (index.findFamily("noto color emoji") != null) {
        _ = try expectFamily(&index, &.{"emoji"}, "Noto Color Emoji");
    }

    // Same answer (same pointer) every time.
    const a = index.match(testing.io, .{ .families = &.{"Arial"} }).?;
    const b = index.match(testing.io, .{ .families = &.{"Helvetica"} }).?;
    try testing.expectEqual(a.font, b.font);
    try testing.expectEqual(2048, a.font.units_per_em);
}

test "font_index: weight and style selection" {
    var index = try systemIndex(&.{ "liberation sans", "dejavu serif" });
    defer index.deinit();
    const io = testing.io;

    const regular = index.match(io, .{ .families = &.{"Arial"} }).?;
    try testing.expect(std.mem.endsWith(u8, regular.path, "LiberationSans-Regular.ttf"));
    try testing.expect(!regular.synthetic_bold and !regular.synthetic_italic);

    const bold = index.match(io, .{ .families = &.{"Arial"}, .weight = 700 }).?;
    try testing.expect(std.mem.endsWith(u8, bold.path, "LiberationSans-Bold.ttf"));
    try testing.expect(bold.font.bold and !bold.synthetic_bold);

    const semibold = index.match(io, .{ .families = &.{"Arial"}, .weight = 600 }).?;
    try testing.expectEqual(bold.font, semibold.font);

    const italic = index.match(io, .{ .families = &.{"Arial"}, .italic = true }).?;
    try testing.expect(std.mem.endsWith(u8, italic.path, "LiberationSans-Italic.ttf"));
    try testing.expect(italic.font.italic and !italic.synthetic_italic);

    const bold_italic = index.match(io, .{ .families = &.{"sans-serif"}, .weight = 800, .italic = true }).?;
    try testing.expect(std.mem.endsWith(u8, bold_italic.path, "LiberationSans-BoldItalic.ttf"));

    const light = index.match(io, .{ .families = &.{"Arial"}, .weight = 300 }).?;
    try testing.expectEqual(regular.font, light.font);

    // DejaVu Serif ships no italic face here: synthesize.
    const serif_italic = index.match(io, .{ .families = &.{"DejaVu Serif"}, .italic = true }).?;
    try testing.expectEqualStrings("DejaVu Serif", serif_italic.family);
    try testing.expect(!serif_italic.italic and serif_italic.synthetic_italic);

    if (index.findFamily("lato") != null) {
        const lato_light = index.match(io, .{ .families = &.{"Lato"}, .weight = 300 }).?;
        try testing.expectEqual(300, lato_light.weight);
        const lato_black = index.match(io, .{ .families = &.{"Lato"}, .weight = 900, .italic = true }).?;
        try testing.expectEqual(900, lato_black.weight);
        try testing.expect(lato_black.italic);
    }

    // 900 on a 700 face: within 200, no synthesis.
    const black = index.match(io, .{ .families = &.{"DejaVu Serif"}, .weight = 900 }).?;
    try testing.expect(black.weight == 700 and !black.synthetic_bold);
    // A family with only a regular face: bold is synthesized.
    if (index.findFamily("noto music") != null) {
        const music = index.match(io, .{ .families = &.{"Noto Music"}, .weight = 700 }).?;
        try testing.expect(music.weight == 400 and music.synthetic_bold);
    }
}

test "font_index: per-character fallback" {
    var index = try systemIndex(&.{"dejavu sans"});
    defer index.deinit();
    const io = testing.io;

    const latin = index.fallbackFor(io, 'A', 400, false).?;
    try testing.expectEqualStrings("DejaVu Sans", latin.family);

    const start = Io.Timestamp.now(io, .awake);
    const thai = index.fallbackFor(io, 0x0E20, 400, false) orelse return error.SkipZigTest;
    const first_ns = start.untilNow(io, .awake).toNanoseconds();
    try testing.expect(thai.font.glyphIndex(0x0E20) != 0);
    const again = Io.Timestamp.now(io, .awake);
    const thai2 = index.fallbackFor(io, 0x0E20, 400, false).?;
    const cached_ns = again.untilNow(io, .awake).toNanoseconds();
    try testing.expectEqual(thai.font, thai2.font);
    note("fallbackFor(U+0E20) = '{s}' ({s}) first {d:.2}ms, cached {d:.3}ms\n", .{
        thai.family, thai.path, @as(f64, @floatFromInt(first_ns)) / 1e6, @as(f64, @floatFromInt(cached_ns)) / 1e6,
    });

    const thai_bold = index.fallbackFor(io, 0x0E20, 700, false).?;
    note("fallbackFor(U+0E20, bold) = '{s}' weight={d} synthetic_bold={}\n", .{ thai_bold.family, thai_bold.weight, thai_bold.synthetic_bold });
    try testing.expect(thai_bold.font.glyphIndex(0x0E20) != 0);

    if (index.fallbackFor(io, 0x4E00, 400, false)) |cjk| {
        note("fallbackFor(U+4E00) = '{s}' glyf={}\n", .{ cjk.family, cjk.font.has_glyf });
        try testing.expect(cjk.font.glyphIndex(0x4E00) != 0);
    }

    if (index.findFamily("noto color emoji") != null) {
        const emoji = index.fallbackFor(io, 0x1F600, 400, false).?;
        note("fallbackFor(U+1F600) = '{s}'\n", .{emoji.family});
        try testing.expectEqualStrings("Noto Color Emoji", emoji.family);
        try testing.expect(emoji.font.glyphIndex(0x1F600) != 0);
    }

    const t = Io.Timestamp.now(io, .awake);
    try testing.expectEqual(null, index.fallbackFor(io, 0x10FFFD, 400, false));
    const miss_ns = t.untilNow(io, .awake).toNanoseconds();
    const t2 = Io.Timestamp.now(io, .awake);
    try testing.expectEqual(null, index.fallbackFor(io, 0x10FFFD, 400, false));
    const miss_cached_ns = t2.untilNow(io, .awake).toNanoseconds();
    note("fallbackFor(U+10FFFD) = null: first {d:.1}ms (reads every remaining cmap), cached {d:.3}ms\n", .{
        @as(f64, @floatFromInt(miss_ns)) / 1e6, @as(f64, @floatFromInt(miss_cached_ns)) / 1e6,
    });
}

test "font_index: families fontconfig prefers" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var names: std.ArrayList([]const u8) = .empty;
    try appendPreferred(arena.allocator(),
        \\<fontconfig>
        \\  <!-- <alias><family>sans-serif</family><prefer><family>No</family></prefer></alias> -->
        \\  <alias><family>serif</family><prefer><family>Kinnari</family></prefer></alias>
        \\  <alias binding="same">
        \\    <family>sans-serif</family>
        \\    <prefer>
        \\      <family>Loma</family> <!-- thai -->
        \\      <family> Noto Sans </family>
        \\    </prefer>
        \\  </alias>
        \\  <alias><family>Loma</family><default><family>sans-serif</family></default></alias>
        \\</fontconfig>
    , "sans-serif", &names);
    try testing.expectEqual(2, names.items.len);
    try testing.expectEqualStrings("Loma", names.items[0]);
    try testing.expectEqualStrings("Noto Sans", names.items[1]);
}

test "font_index: no fonts" {
    var index: Index = .init(testing.allocator, &.{"/nonexistent/fonts/dir"});
    defer index.deinit();
    try testing.expectEqual(null, index.match(testing.io, .{ .families = &.{"sans-serif"} }));
    try testing.expectEqual(null, index.fallbackFor(testing.io, 'A', 400, false));
    try testing.expectEqual(0, index.stats(testing.io).faces);
}

test "font_index: custom root" {
    var index: Index = .init(testing.allocator, &.{"/usr/share/fonts/truetype/dejavu"});
    defer index.deinit();
    const m = index.match(testing.io, .{ .families = &.{"sans-serif"} }) orelse return error.SkipZigTest;
    // No Liberation / Times New Roman here: falls to DejaVu Sans.
    try testing.expectEqualStrings("DejaVu Sans", m.family);
    const serif = index.match(testing.io, .{ .families = &.{"aanotafontaa"} }).?;
    try testing.expectEqualStrings("DejaVu Serif", serif.family);
}

test "font_index: concurrent use" {
    var index = try systemIndex(&.{"liberation sans"});
    defer index.deinit();
    const Worker = struct {
        fn run(idx: *Index, out: *?*const truetype.Font) void {
            var i: usize = 0;
            while (i < 50) : (i += 1) {
                const m = idx.match(testing.io, .{ .families = &.{ "Helvetica", "serif" }, .weight = 700 }) orelse return;
                _ = idx.fallbackFor(testing.io, @intCast(0x0E00 + i), 400, false);
                out.* = m.font;
            }
        }
    };
    var results: [4]?*const truetype.Font = @splat(null);
    var threads: [4]std.Thread = undefined;
    for (&threads, &results) |*t, *r| t.* = try std.Thread.spawn(.{}, Worker.run, .{ &index, r });
    for (threads) |t| t.join();
    for (results) |r| try testing.expectEqual(results[0].?, r.?);
}

test "font_index: process-wide index" {
    // Not reset here: other tests in the process may hold its fonts.
    const m = match(testing.io, .{ .families = &.{"monospace"} }) orelse return error.SkipZigTest;
    const again = match(testing.io, .{ .families = &.{"monospace"} }).?;
    try testing.expectEqual(m.font, again.font);
    try testing.expect(fallbackFor(testing.io, 'a', 400, false) != null);
}

test "font_index: all declarations compile" {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(Index);
}

test "font_index: system-ui is the desktop's interface font" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});

    try std.testing.expectEqual(null, desktopFontFamily(io, a, path, ""));
    try tmp.dir.writeFile(io, .{ .sub_path = "org.gnome.desktop.interface.gschema.xml", .data = "<schemalist><schema><key name=\"font-name\" type=\"s\">\n  <default>'Adwaita Sans 11'</default>\n</key></schema></schemalist>" });
    try std.testing.expectEqualStrings("Adwaita Sans", desktopFontFamily(io, a, path, "").?);

    // The override files win, the last to set it in name order.
    try tmp.dir.writeFile(io, .{ .sub_path = "10_a.gschema.override", .data = "[org.gnome.desktop.interface]\nfont-name = 'Cantarell 11'\nmonospace-font-name = 'Monospace 11'\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "10_ubuntu-settings.gschema.override", .data = "[org.gnome.desktop.wm.preferences]\nfont-name = 'Wrong 9'\n\n[org.gnome.desktop.interface]\n# comment\nfont-name = \"Noto Sans 10\"\n\n[org.gnome.desktop.interface:GNOME-Greeter]\nfont-name = \"Greeter Sans 11\"\n\n[org.gnome.desktop.interface:ubuntu]\nfont-name = \"Ubuntu Sans Bold 11\"\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "20_other.gschema.override", .data = "[org.gnome.shell]\nfont-name = 'Not This 10'\n" });
    try std.testing.expectEqualStrings("Noto Sans", desktopFontFamily(io, a, path, "").?);
    try std.testing.expectEqualStrings("Noto Sans", desktopFontFamily(io, a, path, "GNOME").?);
    // A desktop's own section wins, the first desktop listed first.
    try std.testing.expectEqualStrings("Ubuntu Sans", desktopFontFamily(io, a, path, "ubuntu:GNOME").?);
    try std.testing.expectEqualStrings("Greeter Sans", desktopFontFamily(io, a, path, "GNOME-Greeter:ubuntu").?);

    try std.testing.expectEqualStrings("Noto Sans", pangoFamily("Noto Sans, Sans Condensed 10").?);
    try std.testing.expectEqualStrings("Cantarell", pangoFamily("Cantarell Italic 11.5").?);
    try std.testing.expectEqualStrings("Sans", pangoFamily("Sans").?);
}
