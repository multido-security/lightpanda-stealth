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

//! Build-time patch of libcurl's lib/http2.c and lib/http.c, and nghttp2's
//! nghttp2_submit.c, so the HTTP/2 connection looks like Chrome's (the "Akamai"
//! HTTP/2 fingerprint
//! `1:65536;2:0;4:6291456;6:262144|15663105|0|m,a,s,p`):
//! - SETTINGS: HEADER_TABLE_SIZE 65536, ENABLE_PUSH 0, INITIAL_WINDOW_SIZE
//!   6291456, MAX_HEADER_LIST_SIZE 262144 (libcurl sends
//!   MAX_CONCURRENT_STREAMS, a 64KiB window and ENABLE_PUSH);
//! - a connection window of 15MiB, i.e. a WINDOW_UPDATE of 15663105;
//! - pseudo-headers in Chrome's :method, :authority, :scheme, :path order;
//! - HEADERS carrying Chrome's priority: exclusive, with the weight Chrome maps
//!   the request's urgency to (256 for a document). nghttp2 ignores the
//!   priority it is given (RFC 9113 deprecates it), hence its own patch;
//! - a Priority header Chrome sends only over HTTP/2 and HTTP/3 (a
//!   subresource's, an iframe's): Lightpanda asks for it as `Lp-H2-Priority`,
//!   which lib/http.c sends as `priority` on HTTP/2 and drops on HTTP/1.1.
//!
//! Each replacement must match exactly once, so an upgrade that moves the
//! code fails the build here instead of silently dropping a change.
//!
//! Usage: patch_http2 curl|curl_http|nghttp2 <in.c> <out.c>

const std = @import("std");

const Replacement = struct { old: []const u8, new: []const u8 };

const curl = [_]Replacement{
    .{
        .old = "#define H2_STREAM_WINDOW_SIZE_INITIAL  (64 * 1024)",
        .new = "#define H2_STREAM_WINDOW_SIZE_INITIAL  (6 * 1024 * 1024) /* lightpanda: Chrome */",
    },
    .{
        .old = "#define HTTP2_HUGE_WINDOW_SIZE (100 * H2_STREAM_WINDOW_SIZE_MAX)",
        .new = "#define HTTP2_HUGE_WINDOW_SIZE (15 * 1024 * 1024) /* lightpanda: Chrome */",
    },
    .{
        .old = "#define H2_SETTINGS_IV_LEN 3",
        .new = "#define H2_SETTINGS_IV_LEN 4",
    },
    .{
        .old =
        \\  iv[0].settings_id = NGHTTP2_SETTINGS_MAX_CONCURRENT_STREAMS;
        \\  iv[0].value = Curl_multi_max_concurrent_streams(data->multi);
        \\
        \\  iv[1].settings_id = NGHTTP2_SETTINGS_INITIAL_WINDOW_SIZE;
        \\  iv[1].value = cf_h2_initial_win_size(data);
        \\  if(ctx)
        \\    ctx->initial_win_size = iv[1].value;
        \\  iv[2].settings_id = NGHTTP2_SETTINGS_ENABLE_PUSH;
        \\  iv[2].value = !!data->multi->push_cb;
        \\
        \\  return 3;
        ,
        .new =
        \\  /* lightpanda: Chrome's SETTINGS, in Chrome's order */
        \\  iv[0].settings_id = NGHTTP2_SETTINGS_HEADER_TABLE_SIZE;
        \\  iv[0].value = 65536;
        \\  iv[1].settings_id = NGHTTP2_SETTINGS_ENABLE_PUSH;
        \\  iv[1].value = 0;
        \\  iv[2].settings_id = NGHTTP2_SETTINGS_INITIAL_WINDOW_SIZE;
        \\  iv[2].value = cf_h2_initial_win_size(data);
        \\  if(ctx)
        \\    ctx->initial_win_size = iv[2].value;
        \\  iv[3].settings_id = NGHTTP2_SETTINGS_MAX_HEADER_LIST_SIZE;
        \\  iv[3].value = 262144;
        \\
        \\  return 4;
        ,
    },
    .{
        .old =
        \\  nva = Curl_dynhds_to_nva(&h2_headers, &nheader);
        \\  if(!nva) {
        \\    result = CURLE_OUT_OF_MEMORY;
        \\    goto out;
        \\  }
        \\
        \\  h2_pri_spec(data, &pri_spec);
        ,
        .new =
        \\  nva = Curl_dynhds_to_nva(&h2_headers, &nheader);
        \\  if(!nva) {
        \\    result = CURLE_OUT_OF_MEMORY;
        \\    goto out;
        \\  }
        \\
        \\  /* lightpanda: Chrome sends :method, :authority, :scheme, :path
        \\   * (libcurl: :method, :scheme, :authority, :path). */
        \\  if(nheader >= 3 &&
        \\     nva[1].namelen == 7 && !memcmp(nva[1].name, ":scheme", 7) &&
        \\     nva[2].namelen == 10 && !memcmp(nva[2].name, ":authority", 10)) {
        \\    nghttp2_nv tmp = nva[1];
        \\    nva[1] = nva[2];
        \\    nva[2] = tmp;
        \\  }
        \\
        \\  h2_pri_spec(data, &pri_spec);
        ,
    },
};

const curl_http = [_]Replacement{
    .{
        .old =
        \\      else if(curlx_str_casecompare(&name, "Connection"))
        \\        /* Connection headers are handled specially */
        \\        ;
        ,
        .new =
        \\      else if(curlx_str_casecompare(&name, "Connection"))
        \\        /* Connection headers are handled specially */
        \\        ;
        \\      else if(curlx_str_casecompare(&name, "Lp-H2-Priority")) {
        \\        /* lightpanda: Chrome's Priority for HTTP/2 and up only. */
        \\        if(httpversion >= 20)
        \\          result = curlx_dyn_addf(req, "priority%s\r\n",
        \\                                  origp + strlen("Lp-H2-Priority"));
        \\      }
        ,
    },
};

const nghttp2 = [_]Replacement{
    .{
        .old =
        \\  nghttp2_frame_headers_init(&frame->headers, flags_copy, stream_id, hcat, NULL,
        \\                             nva_copy, nvlen);
        ,
        .new =
        \\  /* lightpanda: Chrome's HEADERS priority, from the priority header's
        \\   * urgency (3 without one). */
        \\  nghttp2_priority_spec pri_spec;
        \\  if (hcat == NGHTTP2_HCAT_REQUEST) {
        \\    static const int32_t weights[] = {256, 220, 183, 147, 110, 74, 37, 1};
        \\    size_t urgency = 3;
        \\    size_t i;
        \\    for (i = 0; i < nvlen; ++i) {
        \\      const nghttp2_nv *nv = &nva_copy[i];
        \\      if (nv->namelen == 8 && memcmp(nv->name, "priority", 8) == 0 &&
        \\          nv->valuelen >= 3 && memcmp(nv->value, "u=", 2) == 0 &&
        \\          nv->value[2] >= '0' && nv->value[2] <= '7') {
        \\        urgency = (size_t)(nv->value[2] - '0');
        \\      }
        \\    }
        \\    nghttp2_priority_spec_init(&pri_spec, 0, weights[urgency], 1);
        \\    flags_copy |= NGHTTP2_FLAG_PRIORITY;
        \\  } else {
        \\    nghttp2_priority_spec_default_init(&pri_spec);
        \\  }
        \\
        \\  nghttp2_frame_headers_init(&frame->headers, flags_copy, stream_id, hcat,
        \\                             &pri_spec, nva_copy, nvlen);
        ,
    },
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    const io = init.io;

    var args = std.process.Args.Iterator.init(init.minimal.args);
    _ = args.next();
    const library = std.meta.stringToEnum(enum { curl, curl_http, nghttp2 }, args.next() orelse return error.Usage) orelse return error.Usage;
    const in_path = args.next() orelse return error.Usage;
    const out_path = args.next() orelse return error.Usage;

    const cwd = std.Io.Dir.cwd();
    var source: []const u8 = try cwd.readFileAlloc(io, in_path, gpa, .unlimited);

    const replacements: []const Replacement = switch (library) {
        .curl => &curl,
        .curl_http => &curl_http,
        .nghttp2 => &nghttp2,
    };
    for (replacements) |r| {
        const count = std.mem.count(u8, source, r.old);
        if (count != 1) {
            std.debug.print("patch_http2: {t}: expected 1 match, found {d}:\n{s}\n", .{ library, count, r.old });
            return error.PatchMismatch;
        }
        source = try std.mem.replaceOwned(u8, gpa, source, r.old, r.new);
    }

    try cwd.writeFile(io, .{ .sub_path = out_path, .data = source });
}
