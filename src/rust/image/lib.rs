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

//! PNG and GIF for the canvas, through the crates Chrome uses for PNG
//! (Skia's SkPngRustEncoder and SkPngRustDecoder over the `png` crate).

use std::io::{Cursor, Write};

use png::{BitDepth, ColorType, DeflateCompression, Encoder, Filter, Transformations};

/// Decoded images hold at most this many pixels (as a canvas does, see
/// Surface.zig).
const MAX_PIXELS: u64 = 32 * 1024 * 1024;

/// Unpremultiplied RGBA8 rows, or an encoded file. Freed with lp_image_free.
#[repr(C)]
pub struct Output {
    ptr: *mut u8,
    len: usize,
    width: u32,
    height: u32,
}

impl Output {
    fn new(bytes: Vec<u8>, width: u32, height: u32) -> Output {
        let mut bytes = bytes.into_boxed_slice();
        let out = Output { ptr: bytes.as_mut_ptr(), len: bytes.len(), width, height };
        std::mem::forget(bytes);
        out
    }
}

/// # Safety
/// `ptr` and `len` come from an Output, once.
#[no_mangle]
pub unsafe extern "C" fn lp_image_free(ptr: *mut u8, len: usize) {
    drop(Box::from_raw(std::ptr::slice_from_raw_parts_mut(ptr, len)));
}

/// What Blink asks Skia for: the Up filter on every row and deflate level 1,
/// in the 4096-byte IDATs of the crate's stream writer. RGB when `opaque`, 16 bits a
/// channel (big-endian) when `deep`.
fn encode(rgba: &[u8], width: u32, height: u32, opaque: bool, deep: bool, icc: &[u8]) -> Result<Vec<u8>, png::EncodingError> {
    let mut out = Vec::new();
    let mut info = png::Info::with_size(width, height);
    if !icc.is_empty() {
        info.icc_profile = Some(icc.into());
    }
    let mut encoder = Encoder::with_info(&mut out, info)?;
    encoder.set_color(if opaque { ColorType::Rgb } else { ColorType::Rgba });
    encoder.set_depth(if deep { BitDepth::Sixteen } else { BitDepth::Eight });
    encoder.set_deflate_compression(DeflateCompression::Level(1));
    encoder.set_filter(Filter::Up);
    let mut writer = encoder.write_header()?;
    let mut stream = writer.stream_writer()?;
    let mut rgb = Vec::new();
    let bytes = if deep { 2 } else { 1 };
    for row in rgba.chunks_exact(width as usize * 4 * bytes) {
        if opaque {
            rgb.clear();
            rgb.extend(row.chunks_exact(4 * bytes).flat_map(|p| &p[..3 * bytes]));
            stream.write_all(&rgb)?;
        } else {
            stream.write_all(row)?;
        }
    }
    stream.finish()?;
    drop(writer);
    Ok(out)
}

/// # Safety
/// `rgba` holds width * height * 4 bytes, twice that when `deep`, `icc` `icc_len`, and `out` is
/// writable.
#[no_mangle]
pub unsafe extern "C" fn lp_png_encode(
    rgba: *const u8,
    width: u32,
    height: u32,
    opaque: bool,
    deep: bool,
    icc: *const u8,
    icc_len: usize,
    out: *mut Output,
) -> bool {
    let rgba = std::slice::from_raw_parts(rgba, width as usize * height as usize * 4 * if deep { 2 } else { 1 });
    let icc = if icc_len == 0 { &[] } else { std::slice::from_raw_parts(icc, icc_len) };
    match encode(rgba, width, height, opaque, deep, icc) {
        Ok(bytes) => {
            *out = Output::new(bytes, width, height);
            true
        }
        Err(_) => false,
    }
}

/// The image, or an animated PNG's default one. A file cut short keeps the
/// rows it has, as in Chrome; one without any is an error.
fn decode_png(data: &[u8]) -> Option<(Vec<u8>, u32, u32)> {
    let mut decoder = png::Decoder::new(Cursor::new(data));
    decoder.set_transformations(Transformations::EXPAND | Transformations::STRIP_16);
    let mut reader = decoder.read_info().ok()?;
    let (width, height) = (reader.info().width, reader.info().height);
    if width as u64 * height as u64 > MAX_PIXELS {
        return None;
    }
    let mut buf = vec![0; reader.output_buffer_size()?];
    let (color, _) = reader.output_color_type();
    // How much of it there is: the rows after a cut stay transparent.
    let mut have = buf.len();
    if reader.info().interlaced {
        if reader.next_frame(&mut buf).is_err() && buf.iter().all(|b| *b == 0) {
            return None;
        }
    } else {
        have = 0;
        while let Ok(Some(row)) = reader.next_row() {
            let row = row.data();
            buf[have..have + row.len()].copy_from_slice(row);
            have += row.len();
        }
        if have == 0 {
            return None;
        }
    }
    let buf = buf[..have].to_vec();
    let mut rgba = Vec::with_capacity(width as usize * height as usize * 4);
    match color {
        ColorType::Rgba => rgba = buf,
        ColorType::Rgb => rgba.extend(buf.chunks_exact(3).flat_map(|p| [p[0], p[1], p[2], 255])),
        ColorType::GrayscaleAlpha => rgba.extend(buf.chunks_exact(2).flat_map(|p| [p[0], p[0], p[0], p[1]])),
        ColorType::Grayscale => rgba.extend(buf.iter().flat_map(|g| [*g, *g, *g, 255])),
        ColorType::Indexed => return None,
    }
    rgba.resize(width as usize * height as usize * 4, 0);
    Some((rgba, width, height))
}

/// A GIF's first frame, on its whole screen.
fn decode_gif(data: &[u8]) -> Option<(Vec<u8>, u32, u32)> {
    let mut options = gif::DecodeOptions::new();
    options.set_color_output(gif::ColorOutput::RGBA);
    let mut decoder = options.read_info(Cursor::new(data)).ok()?;
    let (width, height) = (decoder.width() as usize, decoder.height() as usize);
    if width as u64 * height as u64 > MAX_PIXELS {
        return None;
    }
    let frame = decoder.read_next_frame().ok()??;
    let mut rgba = vec![0; width * height * 4];
    let (left, top) = (frame.left as usize, frame.top as usize);
    for (y, row) in frame.buffer.chunks_exact((frame.width as usize * 4).max(1)).enumerate() {
        if top + y >= height || left >= width {
            break;
        }
        let n = (frame.width as usize).min(width - left) * 4;
        let at = ((top + y) * width + left) * 4;
        rgba[at..at + n].copy_from_slice(&row[..n]);
    }
    Some((rgba, width as u32, height as u32))
}

/// A PNG or a GIF. False when it isn't one that decodes.
///
/// # Safety
/// `data` holds `len` bytes and `out` is writable.
#[no_mangle]
pub unsafe extern "C" fn lp_image_decode(data: *const u8, len: usize, out: *mut Output) -> bool {
    let data = std::slice::from_raw_parts(data, len);
    let decoded = if data.starts_with(b"\x89PNG") {
        decode_png(data)
    } else if data.starts_with(b"GIF8") {
        decode_gif(data)
    } else {
        None
    };
    match decoded {
        Some((pixels, width, height)) => {
            *out = Output::new(pixels, width, height);
            true
        }
        None => false,
    }
}
