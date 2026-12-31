// Copyright (C) 2023-2026 Lightpanda (Selecy SAS)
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

// JPEG and WebP, through the libraries Chrome uses: libjpeg-turbo reports
// errors by longjmp, which has to stay in C.
//
// The encoders are set up as Skia's SkJpegEncoder and SkWebpEncoder are by
// Blink's ImageEncoder, so the same pixels give the same bytes.

#include <setjmp.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <jpeglib.h>
#include <webp/decode.h>
#include <webp/demux.h>
#include <webp/encode.h>

struct lp_jpeg_error {
    struct jpeg_error_mgr base;
    jmp_buf jump;
};

static void lp_jpeg_exit(j_common_ptr info) {
    longjmp(((struct lp_jpeg_error *)info->err)->jump, 1);
}

static void lp_jpeg_silent(j_common_ptr info) {
    (void)info;
}

void lp_codec_free(uint8_t *p) {
    free(p);
}

// `rgba` is premultiplied (transparent pixels end up black). `quality` is 0 to
// 100. Null when out of memory.
uint8_t *lp_jpeg_encode(const uint8_t *rgba, uint32_t width, uint32_t height, int quality,
                        const uint8_t *icc, uint32_t icc_len, size_t *len) {
    struct jpeg_compress_struct c;
    struct lp_jpeg_error err;
    unsigned char *out = NULL;
    unsigned long out_len = 0;
    c.err = jpeg_std_error(&err.base);
    err.base.error_exit = lp_jpeg_exit;
    err.base.output_message = lp_jpeg_silent;
    jpeg_create_compress(&c);
    if (setjmp(err.jump)) {
        jpeg_destroy_compress(&c);
        free(out);
        return NULL;
    }
    jpeg_mem_dest(&c, &out, &out_len);
    c.image_width = width;
    c.image_height = height;
    c.in_color_space = JCS_EXT_RGBX;
    c.input_components = 4;
    jpeg_set_defaults(&c);
    c.optimize_coding = TRUE;
    if (quality == 100) {
        // Blink keeps full chroma at the highest quality only.
        c.comp_info[0].h_samp_factor = 1;
        c.comp_info[0].v_samp_factor = 1;
    }
    jpeg_set_quality(&c, quality, TRUE);
    jpeg_start_compress(&c, TRUE);
    if (icc_len > 0) jpeg_write_icc_profile(&c, icc, icc_len);
    while (c.next_scanline < c.image_height) {
        JSAMPROW row = (JSAMPROW)(rgba + (size_t)c.next_scanline * width * 4);
        jpeg_write_scanlines(&c, &row, 1);
    }
    jpeg_finish_compress(&c);
    jpeg_destroy_compress(&c);
    *len = out_len;
    return out;
}

// `rgba` is unpremultiplied. `quality` is 0 to 100; `lossless` ignores it, as
// Blink does for the highest one. The bare WebP (no profile).
uint8_t *lp_webp_encode(const uint8_t *rgba, uint32_t width, uint32_t height, float quality,
                        int lossless, size_t *len) {
    WebPConfig config;
    WebPPicture pic;
    WebPMemoryWriter writer;
    if (!WebPPictureInit(&pic)) return NULL;
    if (!WebPConfigPreset(&config, WEBP_PRESET_DEFAULT, lossless ? 75.0f : quality)) return NULL;
    if (lossless) {
        config.lossless = 1;
        config.method = 0;
        pic.use_argb = 1;
    } else {
        config.lossless = 0;
        config.method = 3;
        pic.use_argb = 0;
    }
    pic.width = (int)width;
    pic.height = (int)height;
    WebPMemoryWriterInit(&writer);
    pic.writer = WebPMemoryWrite;
    pic.custom_ptr = &writer;
    const int stride = (int)width * 4;
    const int ok = WebPPictureImportRGBA(&pic, rgba, stride) && WebPEncode(&config, &pic);
    WebPPictureFree(&pic);
    if (!ok) {
        WebPMemoryWriterClear(&writer);
        return NULL;
    }
    *len = writer.size;
    return writer.mem;
}

// Out of data: libjpeg stops where it is, as in Blink, instead of making up
// the rest.
static boolean lp_jpeg_no_more(j_decompress_ptr d) {
    (void)d;
    return FALSE;
}

static void lp_jpeg_skip(j_decompress_ptr d, long n) {
    if (n <= 0) return;
    const size_t skipped = (size_t)n < d->src->bytes_in_buffer ? (size_t)n : d->src->bytes_in_buffer;
    d->src->next_input_byte += skipped;
    d->src->bytes_in_buffer -= skipped;
}

// The rows there is data for. Whether that is all of them.
static int lp_jpeg_rows(struct jpeg_decompress_struct *d, uint8_t *out, int cmyk) {
    const size_t stride = (size_t)d->output_width * 4;
    while (d->output_scanline < d->output_height) {
        JSAMPROW row = out + d->output_scanline * stride;
        if (jpeg_read_scanlines(d, &row, 1) == 0) return 0;
        if (cmyk) {
            // Adobe's files store the inks inverted.
            for (uint8_t *p = row; p < row + stride; p += 4) {
                const unsigned k = p[3];
                p[0] = (uint8_t)(p[0] * k / 255);
                p[1] = (uint8_t)(p[1] * k / 255);
                p[2] = (uint8_t)(p[2] * k / 255);
                p[3] = 255;
            }
        }
    }
    return 1;
}

// RGBA8 rows of a JPEG, decoded as Blink's JPEGImageDecoder does. A file cut
// short keeps the rows it has, the others are transparent; `complete` tells.
// Null for one that isn't a JPEG or is damaged from the start.
uint8_t *lp_jpeg_decode(const uint8_t *data, size_t data_len, uint32_t max_pixels, uint32_t *width, uint32_t *height, int *complete) {
    struct jpeg_decompress_struct d;
    struct lp_jpeg_error err;
    // Changed after setjmp and read after longjmp.
    uint8_t *volatile out = NULL;
    d.err = jpeg_std_error(&err.base);
    err.base.error_exit = lp_jpeg_exit;
    err.base.output_message = lp_jpeg_silent;
    jpeg_create_decompress(&d);
    if (setjmp(err.jump)) {
        jpeg_destroy_decompress(&d);
        return out;
    }
    *complete = 0;
    jpeg_mem_src(&d, data, data_len);
    d.src->fill_input_buffer = lp_jpeg_no_more;
    d.src->skip_input_data = lp_jpeg_skip;
    if (jpeg_read_header(&d, TRUE) != JPEG_HEADER_OK) longjmp(err.jump, 1);
    if ((uint64_t)d.image_width * d.image_height > max_pixels) longjmp(err.jump, 1);
    const int cmyk = d.jpeg_color_space == JCS_CMYK || d.jpeg_color_space == JCS_YCCK;
    d.out_color_space = cmyk ? JCS_CMYK : JCS_EXT_RGBA;
    d.dct_method = JDCT_ISLOW;
    d.do_fancy_upsampling = TRUE;
    // Its scans refine the whole picture: the last full one shows, and over it
    // as much of the next as there is.
    d.buffered_image = jpeg_has_multiple_scans(&d);
    jpeg_calc_output_dimensions(&d);
    *width = d.output_width;
    *height = d.output_height;
    out = calloc(d.output_height, (size_t)d.output_width * 4);
    if (!out) longjmp(err.jump, 1);
    if (!jpeg_start_decompress(&d)) {
        // Not one coefficient.
    } else if (d.buffered_image) {
        int status;
        do status = jpeg_consume_input(&d);
        while (status != JPEG_SUSPENDED && status != JPEG_REACHED_EOI);
        int scan = d.input_scan_number;
        if (scan > 1 && status != JPEG_REACHED_EOI) scan -= 1;
        for (;;) {
            if (!jpeg_start_output(&d, scan) || !lp_jpeg_rows(&d, out, cmyk) || !jpeg_finish_output(&d)) break;
            if (scan == d.input_scan_number) {
                *complete = jpeg_input_complete(&d);
                break;
            }
            scan = d.input_scan_number;
        }
    } else if (lp_jpeg_rows(&d, out, cmyk)) {
        *complete = jpeg_finish_decompress(&d);
    }
    jpeg_destroy_decompress(&d);
    return out;
}

// RGBA8 rows of a WebP's first frame, premultiplied by libwebp or not.
uint8_t *lp_webp_decode(const uint8_t *data, size_t data_len, uint32_t max_pixels, int premultiply, uint32_t *width, uint32_t *height) {
    const WebPData file = {data, data_len};
    WebPDemuxer *demux = WebPDemux(&file);
    if (!demux) return NULL;
    WebPIterator frame;
    uint8_t *out = NULL;
    const uint32_t w = WebPDemuxGetI(demux, WEBP_FF_CANVAS_WIDTH);
    const uint32_t h = WebPDemuxGetI(demux, WEBP_FF_CANVAS_HEIGHT);
    if ((uint64_t)w * h <= max_pixels && WebPDemuxGetFrame(demux, 1, &frame)) {
        WebPDecoderConfig config;
        out = calloc(h, (size_t)w * 4);
        if (out && WebPInitDecoderConfig(&config)) {
            config.output.colorspace = premultiply && frame.has_alpha ? MODE_rgbA : MODE_RGBA;
            config.output.is_external_memory = 1;
            config.output.u.RGBA.stride = (int)w * 4;
            config.output.u.RGBA.rgba = out + ((size_t)frame.y_offset * w + frame.x_offset) * 4;
            config.output.u.RGBA.size = ((size_t)w * h - ((size_t)frame.y_offset * w + frame.x_offset)) * 4;
            if (WebPDecode(frame.fragment.bytes, frame.fragment.size, &config) != VP8_STATUS_OK) {
                free(out);
                out = NULL;
            }
        }
        WebPDemuxReleaseIterator(&frame);
    }
    WebPDemuxDelete(demux);
    *width = w;
    *height = h;
    return out;
}
