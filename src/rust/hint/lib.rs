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

//! Glyph boxes the way Chrome on Linux measures them.
//!
//! Chrome draws system fonts through Skia's Fontations backend
//! (SkTypeface_fontations.cpp). With the desktop's slight hinting, Blink's
//! fonts ask for SkFontHinting::kSlight, and the scaler then autohints
//! TrueType outlines in skrifa's light mode (other outlines take their own
//! hinter, and fonts that can't be drawn without their instructions run them
//! in strong mode). A glyph's box is its hinted path's bounds, every point
//! counted, rounded out to whole pixels (SkScalerContext::
//! GenerateMetricsFromPath). Text bigger than 256px is measured as paths:
//! unhinted at 64px and scaled (SkStrikeSpec::MakeCanonicalized).

use std::sync::{Mutex, OnceLock};

use skrifa::{
    instance::{LocationRef, Size},
    outline::{
        DrawSettings, Engine, GlyphStyles, HintingInstance, HintingMode, HintingOptions,
        OutlineGlyphCollection, OutlineGlyphFormat, OutlinePen, SmoothMode, Target,
    },
    FontRef, GlyphId, MetadataProvider,
};

/// Past this size Skia measures glyphs as paths (its strike memory limit).
const MAX_STRIKE_SIZE: f32 = 256.0;
/// The size those paths are made at (SkFontPriv::kCanonicalTextSizeForPaths).
const PATH_SIZE: f32 = 64.0;
/// Hinting instances kept per font, one per size.
const MAX_INSTANCES: usize = 8;

pub struct HintFont {
    outlines: OutlineGlyphCollection<'static>,
    state: Mutex<State>,
    file: (&'static [u8], u32),
    shaper: OnceLock<Option<(harfrust::FontRef<'static>, harfrust::ShaperData)>>,
}

#[derive(Default)]
struct State {
    /// The autohinter's script analysis of the whole font, made once.
    styles: Option<GlyphStyles>,
    /// The most recent last.
    instances: Vec<(u32, Option<HintingInstance>)>,
}

impl HintFont {
    fn instance<'s>(&self, state: &'s mut State, size: f32) -> Option<&'s HintingInstance> {
        let key = size.to_bits();
        match state.instances.iter().position(|(k, _)| *k == key) {
            Some(at) => {
                let entry = state.instances.remove(at);
                state.instances.push(entry);
            }
            None => {
                let instance = self.make_instance(state, size);
                if state.instances.len() == MAX_INSTANCES {
                    state.instances.remove(0);
                }
                state.instances.push((key, instance));
            }
        }
        state
            .instances
            .last()
            .and_then(|(_, instance)| instance.as_ref())
    }

    /// SkFontationsScalerContext's choice for an anti-aliased kSlight strike.
    fn make_instance(&self, state: &mut State, size: f32) -> Option<HintingInstance> {
        let outlines = &self.outlines;
        if outlines.require_interpreter() {
            return HintingInstance::new(
                outlines,
                Size::new(size),
                LocationRef::default(),
                HintingMode::Strong,
            )
            .ok();
        }
        let engine = if outlines.format() == Some(OutlineGlyphFormat::Glyf) {
            let styles = state
                .styles
                .get_or_insert_with(|| GlyphStyles::new(outlines));
            Engine::Auto(Some(styles.clone()))
        } else {
            Engine::AutoFallback
        };
        let options = HintingOptions {
            engine,
            target: Target::Smooth {
                mode: SmoothMode::Light,
                symmetric_rendering: true,
                preserve_linear_metrics: false,
            },
        };
        HintingInstance::new(outlines, Size::new(size), LocationRef::default(), options).ok()
    }
}

/// The bounds of the points Skia's VerbsPointsPen would put in its path, in
/// y-down pixels, x skewed by `skew_x` per pixel down (the scaler's remaining
/// matrix): a degenerate segment adds none, and a move only counts once
/// something is drawn from it.
struct BoundsPen {
    skew_x: f32,
    started: bool,
    current: (f32, f32),
    bounds: Option<[f32; 4]>,
}

impl BoundsPen {
    fn new(skew_x: f32) -> Self {
        Self {
            skew_x,
            started: false,
            current: (0.0, 0.0),
            bounds: None,
        }
    }

    fn add(&mut self, p: (f32, f32)) {
        let p = (p.0 + self.skew_x * p.1, p.1);
        let b = self.bounds.get_or_insert([p.0, p.1, p.0, p.1]);
        b[0] = b[0].min(p.0);
        b[1] = b[1].min(p.1);
        b[2] = b[2].max(p.0);
        b[3] = b[3].max(p.1);
    }

    fn going_to(&mut self, end: (f32, f32)) {
        if !self.started {
            self.started = true;
            self.add(self.current);
        }
        self.current = end;
    }
}

impl OutlinePen for BoundsPen {
    fn move_to(&mut self, x: f32, y: f32) {
        self.started = false;
        self.current = (x, -y);
    }

    fn line_to(&mut self, x: f32, y: f32) {
        let p = (x, -y);
        if self.current != p {
            self.going_to(p);
            self.add(p);
        }
    }

    fn quad_to(&mut self, cx0: f32, cy0: f32, x: f32, y: f32) {
        let (c, p) = ((cx0, -cy0), (x, -y));
        if self.current != c || self.current != p {
            self.going_to(p);
            self.add(c);
            self.add(p);
        }
    }

    fn curve_to(&mut self, cx0: f32, cy0: f32, cx1: f32, cy1: f32, x: f32, y: f32) {
        let (c0, c1, p) = ((cx0, -cy0), (cx1, -cy1), (x, -y));
        if self.current != c0 || self.current != c1 || self.current != p {
            self.going_to(p);
            self.add(c0);
            self.add(c1);
            self.add(p);
        }
    }

    fn close(&mut self) {}
}

/// Skia's VerbsPointsPen (src/ports/fontations/src/verbs_points_pen.rs): the
/// path SkFontationsScalerContext makes from an outline, y down. A
/// degenerate segment adds nothing, a move is only written once something is
/// drawn from it, and a new contour closes the last one.
struct PathPen<'a> {
    verbs: &'a mut Vec<u8>,
    points: &'a mut Vec<[f32; 2]>,
    started: bool,
    current: [f32; 2],
}

/// SkPathVerb's values, which the path's verbs take.
const VERB_MOVE: u8 = 0;
const VERB_LINE: u8 = 1;
const VERB_QUAD: u8 = 2;
const VERB_CUBIC: u8 = 4;
const VERB_CLOSE: u8 = 5;

impl PathPen<'_> {
    fn going_to(&mut self, end: [f32; 2]) {
        if !self.started {
            self.started = true;
            self.verbs.push(VERB_MOVE);
            self.points.push(self.current);
        }
        self.current = end;
    }
}

impl OutlinePen for PathPen<'_> {
    fn move_to(&mut self, x: f32, y: f32) {
        if self.started {
            self.close();
            self.started = false;
        }
        self.current = [x, -y];
    }

    fn line_to(&mut self, x: f32, y: f32) {
        let p = [x, -y];
        if self.current != p {
            self.going_to(p);
            self.verbs.push(VERB_LINE);
            self.points.push(p);
        }
    }

    fn quad_to(&mut self, cx0: f32, cy0: f32, x: f32, y: f32) {
        let (c, p) = ([cx0, -cy0], [x, -y]);
        if self.current != c || self.current != p {
            self.going_to(p);
            self.verbs.push(VERB_QUAD);
            self.points.push(c);
            self.points.push(p);
        }
    }

    fn curve_to(&mut self, cx0: f32, cy0: f32, cx1: f32, cy1: f32, x: f32, y: f32) {
        let (c0, c1, p) = ([cx0, -cy0], [cx1, -cy1], [x, -y]);
        if self.current != c0 || self.current != c1 || self.current != p {
            self.going_to(p);
            self.verbs.push(VERB_CUBIC);
            self.points.push(c0);
            self.points.push(c1);
            self.points.push(p);
        }
    }

    fn close(&mut self) {
        if let Some(&verb) = self.verbs.last() {
            if verb != VERB_CLOSE {
                self.verbs.push(VERB_CLOSE);
            }
        }
    }
}

/// A handle on the face at `index` of the font file `data`, or null when it
/// has no outlines. `data` must outlive the handle.
///
/// # Safety
/// `data` points to `len` readable bytes that stay unchanged until
/// `lp_hint_font_free`.
#[no_mangle]
pub unsafe extern "C" fn lp_hint_font_new(
    data: *const u8,
    len: usize,
    index: u32,
) -> *mut HintFont {
    if data.is_null() {
        return std::ptr::null_mut();
    }
    let bytes: &'static [u8] = std::slice::from_raw_parts(data, len);
    let Ok(font) = FontRef::from_index(bytes, index) else {
        return std::ptr::null_mut();
    };
    let outlines = font.outline_glyphs();
    if outlines.format().is_none() {
        return std::ptr::null_mut();
    }
    Box::into_raw(Box::new(HintFont {
        outlines,
        state: Mutex::default(),
        file: (bytes, index),
        shaper: OnceLock::new(),
    }))
}

/// A glyph of shaped text, in 16.16 px, y up.
#[repr(C)]
pub struct ShapedGlyph {
    id: u32,
    /// The byte its cluster starts at.
    cluster: u32,
    advance: i32,
    x: i32,
    y: i32,
}

/// The advances Blink's HarfBuzz font functions give: FreeType's, at a 26.6
/// size (see freeTypeAdvance in text.zig).
struct Advances {
    scale: i64,
}

impl harfrust::font::FontFuncs for Advances {
    fn advance_width(&mut self, builtin: &harfrust::font::BuiltinFontFuncs, glyph: harfrust::GlyphId) -> i32 {
        ((i64::from(builtin.advance_width(glyph)) * self.scale + 32) / 64) as i32
    }
}

/// Shapes `text` (one direction, and script) at `size` px into `out`, in
/// visual order. How many glyphs there are, of which up to `cap` are
/// written; 0 when the font can't be read.
///
/// # Safety
/// `font` came from `lp_hint_font_new`, `text` holds `len` bytes of UTF-8 and
/// `out` has room for `cap`.
#[no_mangle]
pub unsafe extern "C" fn lp_hint_shape(
    font: *const HintFont,
    text: *const u8,
    len: usize,
    size: f32,
    rtl: bool,
    kerning: bool,
    ligatures: bool,
    out: *mut ShapedGlyph,
    cap: usize,
) -> usize {
    let font = &*font;
    let Ok(text) = std::str::from_utf8(std::slice::from_raw_parts(text, len)) else {
        return 0;
    };
    let Some((face, data)) = font.shaper.get_or_init(|| {
        let face = harfrust::FontRef::from_index(font.file.0, font.file.1).ok()?;
        let data = harfrust::ShaperData::new(&face);
        Some((face, data))
    }) else {
        return 0;
    };
    let shaper = data.shaper(face).build();
    let upem = i64::from(shaper.units_per_em()).max(1);
    let size26 = (f64::from(size) * 64.0).floor() as i64;
    let mut advances = Advances { scale: ((size26 << 16) + upem / 2) / upem };

    let mut buffer = harfrust::UnicodeBuffer::new();
    buffer.push_str(text);
    buffer.guess_segment_properties();
    buffer.set_direction(if rtl { harfrust::Direction::RightToLeft } else { harfrust::Direction::LeftToRight });
    let off = |tag: &[u8; 4]| harfrust::Feature::new(harfrust::Tag::new(tag), 0, ..);
    let mut features = Vec::new();
    if !kerning {
        features.push(off(b"kern"));
    }
    if !ligatures {
        features.extend([off(b"liga"), off(b"clig")]);
    }
    let shaped = shaper.shape(
        buffer,
        harfrust::ShapeOptions::new()
            .scale(Some((f64::from(size) * 65536.0).round() as i32))
            .features(&features)
            .font_funcs(Some(&mut advances)),
    );
    let infos = shaped.glyph_infos();
    for (i, (info, pos)) in infos.iter().zip(shaped.glyph_positions()).enumerate().take(cap) {
        out.add(i).write(ShapedGlyph {
            id: info.glyph_id,
            cluster: info.cluster,
            advance: pos.x_advance,
            x: pos.x_offset,
            y: pos.y_offset,
        });
    }
    infos.len()
}

/// Writes the bidi embedding level of every byte of `text`, a paragraph at
/// level 1 when `rtl`, else 0. False when it isn't UTF-8.
///
/// # Safety
/// `text` points to `len` bytes and `out` to as many writable ones.
#[no_mangle]
pub unsafe extern "C" fn lp_bidi_levels(text: *const u8, len: usize, rtl: bool, out: *mut u8) -> bool {
    let Ok(text) = std::str::from_utf8(std::slice::from_raw_parts(text, len)) else {
        return false;
    };
    let base = if rtl { unicode_bidi::Level::rtl() } else { unicode_bidi::Level::ltr() };
    let info = unicode_bidi::BidiInfo::new(text, Some(base));
    for (i, level) in info.levels.iter().enumerate() {
        out.add(i).write(level.number());
    }
    true
}

/// # Safety
/// `font` is null or came from `lp_hint_font_new`, and isn't used after.
#[no_mangle]
pub unsafe extern "C" fn lp_hint_font_free(font: *mut HintFont) {
    if !font.is_null() {
        drop(Box::from_raw(font));
    }
}

/// Writes glyph `glyph`'s box at `size` px, y down, as left, top, right,
/// bottom: whole pixels up to 256px, an empty glyph's all zero. `skew_x` is
/// Skia's fake italic (-1/4), which isn't hinted: a skewed strike isn't axis
/// aligned (SkTypeface_Fontations::onFilterRec); nor is one without
/// `hinted`. False when the font has no outline for it.
///
/// # Safety
/// `font` came from `lp_hint_font_new`; `out` points to four writable floats.
#[no_mangle]
pub unsafe extern "C" fn lp_hint_glyph_box(
    font: *const HintFont,
    size: f32,
    skew_x: f32,
    hinted: bool,
    glyph: u16,
    out: *mut f32,
) -> bool {
    let font = &*font;
    let Some(outline) = font.outlines.get(GlyphId::new(glyph as u32)) else {
        return false;
    };
    let mut pen = BoundsPen::new(skew_x);
    let (scale, drawn) = if size > MAX_STRIKE_SIZE || skew_x != 0.0 || !hinted {
        let path_size = if size > MAX_STRIKE_SIZE {
            PATH_SIZE
        } else {
            size
        };
        let settings = DrawSettings::unhinted(Size::new(path_size), LocationRef::default());
        (size / path_size, outline.draw(settings, &mut pen))
    } else {
        let mut state = font.state.lock().unwrap_or_else(|e| e.into_inner());
        let drawn = match font.instance(&mut state, size) {
            Some(instance) => outline.draw(DrawSettings::hinted(instance, false), &mut pen),
            None => outline.draw(
                DrawSettings::unhinted(Size::new(size), LocationRef::default()),
                &mut pen,
            ),
        };
        (1.0, drawn)
    };
    if drawn.is_err() {
        return false;
    }
    let mut r = [0.0f32; 4];
    if let Some(b) = pen.bounds {
        let (l, t, rt, bt) = (b[0].floor(), b[1].floor(), b[2].ceil(), b[3].ceil());
        // An empty box is no box (SkScalerContext::internalMakeGlyph).
        if rt > l && bt > t {
            r = [l * scale, t * scale, rt * scale, bt * scale];
        }
    }
    std::ptr::copy_nonoverlapping(r.as_ptr(), out, 4);
    true
}

/// Writes glyph `glyph`'s outline at `size` px as Skia's scaler makes it
/// (y down, SkPathVerb verbs, x/y point pairs): lightly hinted as the glyph
/// boxes are when `hinted`, as designed otherwise. `counts` gets the number
/// of verbs and of points; when they pass `verbs_cap` or `points_cap`
/// nothing is written, and the caller retries with room for them. False
/// when the font has no outline for it.
///
/// # Safety
/// `font` came from `lp_hint_font_new`; `verbs` has room for `verbs_cap`
/// bytes, `points` for `points_cap` pairs of floats, `counts` for two sizes.
#[no_mangle]
pub unsafe extern "C" fn lp_hint_glyph_path(
    font: *const HintFont,
    size: f32,
    hinted: bool,
    glyph: u16,
    verbs: *mut u8,
    verbs_cap: usize,
    points: *mut f32,
    points_cap: usize,
    counts: *mut usize,
) -> bool {
    let font = &*font;
    let Some(outline) = font.outlines.get(GlyphId::new(glyph as u32)) else {
        return false;
    };
    let mut verb_buf: Vec<u8> = Vec::new();
    let mut point_buf: Vec<[f32; 2]> = Vec::new();
    let mut pen = PathPen {
        verbs: &mut verb_buf,
        points: &mut point_buf,
        started: false,
        current: [0.0, 0.0],
    };
    let drawn = if hinted {
        let mut state = font.state.lock().unwrap_or_else(|e| e.into_inner());
        match font.instance(&mut state, size) {
            Some(instance) => outline.draw(DrawSettings::hinted(instance, false), &mut pen),
            None => outline.draw(
                DrawSettings::unhinted(Size::new(size), LocationRef::default()),
                &mut pen,
            ),
        }
    } else {
        outline.draw(
            DrawSettings::unhinted(Size::new(size), LocationRef::default()),
            &mut pen,
        )
    };
    if drawn.is_err() {
        return false;
    }
    *counts = verb_buf.len();
    *counts.add(1) = point_buf.len();
    if verb_buf.len() <= verbs_cap && point_buf.len() <= points_cap {
        std::ptr::copy_nonoverlapping(verb_buf.as_ptr(), verbs, verb_buf.len());
        std::ptr::copy_nonoverlapping(point_buf.as_ptr() as *const f32, points, point_buf.len() * 2);
    }
    true
}
