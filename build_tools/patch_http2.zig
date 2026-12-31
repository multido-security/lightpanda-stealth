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

//! Build-time patches of libcurl and nghttp2, so that what a connection puts on
//! the wire is what Chrome 155 puts there, frame for frame and TLS record for
//! record. tools/chrome-parity/tcp captures both browsers to compare them.
//!
//! lib/http2.c (`curl`), lib/http.c (`curl_http`) and nghttp2_submit.c
//! (`nghttp2`), the "Akamai" HTTP/2 fingerprint
//! `1:65536;2:0;4:6291456;6:262144|15663105|0|m,a,s,p`:
//! - SETTINGS: HEADER_TABLE_SIZE 65536, ENABLE_PUSH 0, INITIAL_WINDOW_SIZE
//!   6291456, MAX_HEADER_LIST_SIZE 262144 (libcurl sends
//!   MAX_CONCURRENT_STREAMS, a 64KiB window and ENABLE_PUSH);
//! - a connection window of 15MiB, i.e. a WINDOW_UPDATE of 15663105;
//! - pseudo-headers in Chrome's :method, :authority, :scheme, :path order;
//! - HEADERS carrying Chrome's priority: exclusive, with the weight Chrome maps
//!   the request's urgency to (256 for a document). nghttp2 ignores the
//!   priority it is given (RFC 9113 deprecates it), hence its own patch;
//! - a Priority header Chrome sends only over HTTP/2 and HTTP/3: Lightpanda
//!   asks for it as `Lp-H2-Priority`, which lib/http.c sends as `priority` on
//!   HTTP/2 and drops on HTTP/1.1.
//!
//! The rest of lib/http2.c, and nghttp2_hd.c (`nghttp2_hd`):
//! - one TLS record per frame, and SETTINGS sent as soon as the connection is
//!   up instead of with the first request;
//! - WINDOW_UPDATEs when and for how much Chrome sends them;
//! - bodies in DATA frames of 16375 bytes, END_STREAM on the HEADERS of a POST
//!   without one, CANCEL as the reason for giving up on a stream;
//! - a PING after the first HEADERS on a connection silent for 10 s;
//! - a cookie per header field, everything but the pseudo-headers indexed, and
//!   the server's SETTINGS_HEADER_TABLE_SIZE taken up;
//! - no GOAWAY before closing.
//!
//! The rest of lib/http.c: over HTTP/1.1, Connection right after Host, and
//! keep-alive spelled out.
//!
//! lib/request.c (`curl_request`): HTTP/1.1 headers written apart from a body.
//!
//! lib/conncache.c (`curl_conncache`):
//! - functions of our own that keep reading idle HTTP/2 connections, and tell
//!   whether a connection is the only one to its host (sys/libcurl.zig declares
//!   them);
//! - TLS session tickets don't make an idle HTTP/1.1 connection look dead, nor
//!   the server's SETTINGS a preconnect that negotiated HTTP/2;
//! - an HTTP/2 session is kept for as long as it works, and a socket nothing
//!   ever used for a minute.
//!
//! lib/multi.c (`curl_multi`), lib/url.c (`curl_url`), lib/cf-https-connect.c
//! (`curl_https_connect`): CONNECT_ONLY as a preconnect. It leaves an idle
//! connection behind that a later HTTP/1.1 request can use. On one that
//! negotiated HTTP/2 nothing is ever sent, as on Chrome's. Also in lib/url.c:
//! - of several idle HTTP/1.1 connections, the last used is taken, or the
//!   oldest when none was used; plain HTTP doesn't wait for an upgrade to h2c;
//! - a WebSocket's connection counts apart from its host's six, and offers
//!   http/1.1 by ALPN on wss:.
//!
//! lib/ws.c (`curl_ws`): a frame flag for permessage-deflate's RSV1 bit, which
//! libcurl refuses.
//!
//! Each replacement must match exactly once, so an upgrade that moves the
//! code fails the build here instead of silently dropping a change.
//!
//! Usage: patch_http2 <library> <in.c> <out.c>, with a name from above.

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
        \\  nva = lp_cookie_crumbs(nva, &nheader);
        \\  if(!nva) {
        \\    result = CURLE_OUT_OF_MEMORY;
        \\    goto out;
        \\  }
        \\
        \\  h2_pri_spec(data, &pri_spec);
        ,
    },
    .{
        .old =
        \\  BIT(nw_out_blocked);
        \\};
        ,
        .new =
        \\  BIT(nw_out_blocked);
        \\  /* lightpanda */
        \\  struct lp_h2_window lp_win;    /* the connection's receive window */
        \\  struct curltime lp_last_read;  /* when the server last sent anything */
        \\  uint32_t lp_ping_id;           /* the last PING's payload */
        \\  BIT(lp_ping_unacked);          /* waiting for that PING's ACK */
        \\};
        ,
    },
    .{
        .old =
        \\struct cf_h2_ctx {
        \\  nghttp2_session *h2;
        ,
        .new =
        \\/* lightpanda: what Chrome reads of a request body at once: with its 9 byte
        \\ * header, a DATA frame of that much fills a TLS record. */
        \\#define LP_H2_BODY_CHUNK 16375
        \\
        \\/* lightpanda: Chrome's receive window bookkeeping, see lp_h2_consumed() */
        \\struct lp_h2_window {
        \\  int32_t unacked;          /* consumed, not yet in a WINDOW_UPDATE */
        \\  struct curltime updated;  /* last WINDOW_UPDATE, or the start */
        \\};
        \\
        \\struct cf_h2_ctx {
        \\  nghttp2_session *h2;
        ,
    },
    .{
        .old =
        \\  BIT(write_paused);  /* stream write is paused */
        \\};
        ,
        .new =
        \\  BIT(write_paused);  /* stream write is paused */
        \\  /* lightpanda */
        \\  struct lp_h2_window lp_win; /* the stream's receive window */
        \\  size_t lp_chunk_sent; /* sent of the current LP_H2_BODY_CHUNK */
        \\};
        ,
    },
    .{
        .old =
        \\  stream->local_window_size = H2_STREAM_WINDOW_SIZE_INITIAL;
        ,
        .new =
        \\  stream->local_window_size = H2_STREAM_WINDOW_SIZE_INITIAL;
        \\  stream->lp_win.updated = *Curl_pgrs_now(data);
        ,
    },
    .{
        .old =
        \\  return H2_STREAM_WINDOW_SIZE_MAX;
        \\}
        ,
        .new =
        \\  /* lightpanda: Chrome's streams keep the window SETTINGS announced */
        \\  return H2_STREAM_WINDOW_SIZE_INITIAL;
        \\}
        ,
    },
    .{
        .old =
        \\      rv = nghttp2_submit_window_update(ctx->h2, NGHTTP2_FLAG_NONE,
        \\                                        stream->id, dwsize - wsize);
        \\      if(rv) {
        \\        failf(data, "[%d] nghttp2_submit_window_update() failed: "
        \\              "%s(%d)", stream->id, nghttp2_strerror(rv), rv);
        \\        return CURLE_HTTP2;
        \\      }
        ,
        .new =
        \\      /* lightpanda: that submitted the WINDOW_UPDATE, one is enough */
        ,
    },
    .{
        .old =
        \\      nghttp2_submit_rst_stream(ctx->h2, NGHTTP2_FLAG_NONE,
        \\                                stream->id, NGHTTP2_STREAM_CLOSED);
        \\      flush_egress = TRUE;
        ,
        .new =
        \\      /* lightpanda: Chrome's error code for a request it gives up on */
        \\      nghttp2_submit_rst_stream(ctx->h2, NGHTTP2_FLAG_NONE,
        \\                                stream->id, NGHTTP2_CANCEL);
        \\      flush_egress = TRUE;
        ,
    },
    .{
        .old =
        \\  nghttp2_option_set_no_auto_window_update(o, 1);
        ,
        .new =
        \\  nghttp2_option_set_no_auto_window_update(o, 1);
        \\  /* lightpanda: Chrome takes any SETTINGS_HEADER_TABLE_SIZE the server
        \\   * offers, nghttp2 by default no more than 4096 */
        \\  nghttp2_option_set_max_deflate_dynamic_table_size(o, UINT32_MAX);
        ,
    },
    .{
        .old =
        \\  while(Curl_bufq_peek(&ctx->inbufq, &buf, &blen)) {
        ,
        .new =
        \\  while(Curl_bufq_peek(&ctx->inbufq, &buf, &blen)) {
        \\    ctx->lp_last_read = *Curl_pgrs_now(data); /* lightpanda */
        ,
    },
    .{
        .old =
        \\    if(!result) {
        \\      result = h2_process_pending_input(cf, data);
        \\      if(result)
        \\        /* immediate error, considered dead */
        ,
        .new =
        \\    if(!result && !nread)
        \\      alive = FALSE; /* lightpanda: the server closed the connection */
        \\    else if(!result) {
        \\      result = h2_process_pending_input(cf, data);
        \\      if(result)
        \\        /* immediate error, considered dead */
        ,
    },
    .{
        .old =
        \\  if(!cf->connected)
        \\    result = Curl_bufq_write(&ctx->outbufq, buf, blen, &nwritten);
        \\  else
        \\    result = Curl_cf_send_bufq(cf->next, data, &ctx->outbufq, buf, blen,
        \\                               &nwritten);
        ,
        .new =
        \\  if(!cf->connected)
        \\    result = Curl_bufq_write(&ctx->outbufq, buf, blen, &nwritten);
        \\  else {
        \\    /* lightpanda: Chrome writes each frame by itself, so that each is a TLS
        \\     * record of its own. Only the preface, SETTINGS and WINDOW_UPDATE a
        \\     * connection starts with share one. */
        \\    result = nw_out_flush(cf, data);
        \\    if(!result)
        \\      result = Curl_bufq_write(&ctx->outbufq, buf, blen, &nwritten);
        \\    if(!result) {
        \\      result = nw_out_flush(cf, data);
        \\      if(result == CURLE_AGAIN)
        \\        result = CURLE_OK; /* buffered, goes out before the next frame */
        \\    }
        \\  }
        ,
    },
    .{
        .old =
        \\static int on_frame_recv(nghttp2_session *session, const nghttp2_frame *frame,
        \\                         void *userp)
        \\{
        ,
        .new =
        \\/* lightpanda: when Chrome sends a request on a connection the server has been
        \\ * silent on for 10 s, a PING follows the HEADERS (SpdySession's "preface
        \\ * ping"), numbered from 1. */
        \\static int lp_on_frame_send(nghttp2_session *session,
        \\                            const nghttp2_frame *frame, void *userp)
        \\{
        \\  struct Curl_cfilter *cf = userp;
        \\  struct cf_h2_ctx *ctx = cf->ctx;
        \\  struct Curl_easy *data = CF_DATA_CURRENT(cf);
        \\
        \\  if((frame->hd.type == NGHTTP2_HEADERS) &&
        \\     (frame->headers.cat == NGHTTP2_HCAT_REQUEST) &&
        \\     !ctx->lp_ping_unacked && data &&
        \\     (curlx_ptimediff_ms(Curl_pgrs_now(data), &ctx->lp_last_read) > 10000)) {
        \\    uint32_t id = ++ctx->lp_ping_id;
        \\    uint8_t payload[8] = { 0 };
        \\    payload[4] = (uint8_t)(id >> 24);
        \\    payload[5] = (uint8_t)(id >> 16);
        \\    payload[6] = (uint8_t)(id >> 8);
        \\    payload[7] = (uint8_t)id;
        \\    if(!nghttp2_submit_ping(session, NGHTTP2_FLAG_NONE, payload))
        \\      ctx->lp_ping_unacked = TRUE;
        \\  }
        \\#ifdef CURLVERBOSE
        \\  return on_frame_send(session, frame, userp);
        \\#else
        \\  return 0;
        \\#endif
        \\}
        \\
        \\static int on_frame_recv(nghttp2_session *session, const nghttp2_frame *frame,
        \\                         void *userp)
        \\{
        ,
    },
    .{
        .old =
        \\    case NGHTTP2_GOAWAY:
        \\      ctx->rcvd_goaway = TRUE;
        ,
        .new =
        \\    case NGHTTP2_PING: /* lightpanda */
        \\      if(frame->hd.flags & NGHTTP2_FLAG_ACK)
        \\        ctx->lp_ping_unacked = FALSE;
        \\      break;
        \\    case NGHTTP2_GOAWAY:
        \\      ctx->rcvd_goaway = TRUE;
        ,
    },
    .{
        .old =
        \\static int on_data_chunk_recv(nghttp2_session *session, uint8_t flags,
        \\                              int32_t stream_id,
        \\                              const uint8_t *mem, size_t len, void *userp)
        \\{
        ,
        .new =
        \\/* lightpanda: Chrome sends a WINDOW_UPDATE when more than half the window is
        \\ * consumed, and for any amount when the last one is 5 s old (SpdySession's and
        \\ * SpdyStream's IncreaseRecvWindowSize). nghttp2_session_consume() does only
        \\ * the former. `hold` leaves the update to a later call. */
        \\static void lp_h2_consumed(nghttp2_session *session, int32_t stream_id,
        \\                           struct lp_h2_window *win, int32_t size,
        \\                           size_t len, const struct curltime *pnow, bool hold)
        \\{
        \\  win->unacked += (int32_t)len;
        \\  if(hold || !win->unacked)
        \\    return;
        \\  if((win->unacked > size / 2) ||
        \\     (curlx_ptimediff_ms(pnow, &win->updated) >= 5000)) {
        \\    (void)nghttp2_submit_window_update(session, NGHTTP2_FLAG_NONE, stream_id,
        \\                                       win->unacked);
        \\    win->unacked = 0;
        \\    win->updated = *pnow;
        \\  }
        \\}
        \\
        \\static int on_data_chunk_recv(nghttp2_session *session, uint8_t flags,
        \\                              int32_t stream_id,
        \\                              const uint8_t *mem, size_t len, void *userp)
        \\{
        ,
    },
    .{
        .old =
        \\    /* consumed explicitly as no one will read it */
        \\    nghttp2_session_consume(session, stream_id, len);
        \\    return 0;
        ,
        .new =
        \\    /* consumed explicitly as no one will read it */
        \\    lp_h2_consumed(session, 0, &ctx->lp_win, HTTP2_HUGE_WINDOW_SIZE, len,
        \\                   Curl_pgrs_now(CF_DATA_CURRENT(cf)), FALSE);
        \\    return 0;
        ,
    },
    .{
        .old =
        \\  nghttp2_session_consume(ctx->h2, stream_id, len);
        \\  stream->nrcvd_data += (curl_off_t)len;
        ,
        .new =
        \\  /* lightpanda: the stream first, as in Chrome; none once the server is done
        \\   * with it */
        \\  lp_h2_consumed(session, stream_id, &stream->lp_win,
        \\                 H2_STREAM_WINDOW_SIZE_INITIAL, len, Curl_pgrs_now(data_s),
        \\                 stream->write_paused || (flags & NGHTTP2_FLAG_END_STREAM));
        \\  lp_h2_consumed(session, 0, &ctx->lp_win, HTTP2_HUGE_WINDOW_SIZE, len,
        \\                 Curl_pgrs_now(data_s), FALSE);
        \\  stream->nrcvd_data += (curl_off_t)len;
        ,
    },
    .{
        .old =
        \\  result = Curl_bufq_read(&stream->sendbuf, buf, length, &n);
        \\  if(result) {
        \\    if(result != CURLE_AGAIN)
        \\      return NGHTTP2_ERR_CALLBACK_FAILURE;
        \\    nread = 0;
        \\  }
        \\  else
        \\    nread = (ssize_t)n;
        ,
        .new =
        \\  /* lightpanda: Chrome reads a body LP_H2_BODY_CHUNK bytes at a time and
        \\   * finishes sending one read before the next, so a frame the flow control
        \\   * window cuts short is followed by one with the rest of that read. */
        \\  if(length > LP_H2_BODY_CHUNK - stream->lp_chunk_sent)
        \\    length = LP_H2_BODY_CHUNK - stream->lp_chunk_sent;
        \\  if(!stream->body_eos && (Curl_creader_total_length(data_s) > 0) &&
        \\     (Curl_bufq_len(&stream->sendbuf) < length))
        \\    return NGHTTP2_ERR_DEFERRED; /* resumed with more of the body */
        \\
        \\  result = Curl_bufq_read(&stream->sendbuf, buf, length, &n);
        \\  if(result) {
        \\    if(result != CURLE_AGAIN)
        \\      return NGHTTP2_ERR_CALLBACK_FAILURE;
        \\    nread = 0;
        \\  }
        \\  else {
        \\    nread = (ssize_t)n;
        \\    stream->lp_chunk_sent = (stream->lp_chunk_sent + n) % LP_H2_BODY_CHUNK;
        \\  }
        ,
    },
    .{
        .old =
        \\  /* Defer flushing during the connect phase so that the SETTINGS and
        \\   * other initial frames are sent together with the first request.
        \\   * Unless we are 'connect_only' where the request will never come. */
        \\  if(!cf->connected && !cf->conn->bits.connect_only)
        \\    return CURLE_OK;
        \\  return nw_out_flush(cf, data);
        ,
        .new =
        \\  /* lightpanda: Chrome sends the SETTINGS and WINDOW_UPDATE as soon as the
        \\   * connection is up, not together with the first request. */
        \\  return nw_out_flush(cf, data);
        ,
    },
    .{
        .old =
        \\static CURLcode h2_submit(struct h2_stream_ctx **pstream,
        \\                          struct Curl_cfilter *cf, struct Curl_easy *data,
        ,
        .new =
        \\/* lightpanda: Chrome sends each cookie as a header field of its own (quiche's
        \\ * HpackEncoder::CookieToCrumbs). Takes `nva`, NULL when out of memory. */
        \\static nghttp2_nv *lp_cookie_crumbs(nghttp2_nv *nva, size_t *pcount)
        \\{
        \\  nghttp2_nv *out;
        \\  size_t i, j, n = 0, crumbs = 0;
        \\
        \\  for(i = 0; i < *pcount; ++i) {
        \\    if((nva[i].namelen == 6) && !memcmp(nva[i].name, "cookie", 6)) {
        \\      for(j = 0; j < nva[i].valuelen; ++j)
        \\        crumbs += (nva[i].value[j] == ';');
        \\    }
        \\  }
        \\  if(!crumbs)
        \\    return nva;
        \\
        \\  out = curlx_calloc(*pcount + crumbs, sizeof(*out));
        \\  if(out) {
        \\    for(i = 0; i < *pcount; ++i) {
        \\      uint8_t *p = nva[i].value, *end = p + nva[i].valuelen;
        \\      if((nva[i].namelen == 6) && !memcmp(nva[i].name, "cookie", 6)) {
        \\        uint8_t *semi;
        \\        while((semi = memchr(p, ';', (size_t)(end - p))) != NULL) {
        \\          out[n] = nva[i];
        \\          out[n].value = p;
        \\          out[n++].valuelen = (size_t)(semi - p);
        \\          p = semi + 1;
        \\          if((p < end) && (*p == ' '))
        \\            ++p;
        \\        }
        \\      }
        \\      out[n] = nva[i];
        \\      out[n].value = p;
        \\      out[n++].valuelen = (size_t)(end - p);
        \\    }
        \\    *pcount = n;
        \\  }
        \\  curlx_free(nva);
        \\  return out;
        \\}
        \\
        \\static CURLcode h2_submit(struct h2_stream_ctx **pstream,
        \\                          struct Curl_cfilter *cf, struct Curl_easy *data,
        ,
    },
    .{
        .old =
        \\  switch(data->state.httpreq) {
        \\  case HTTPREQ_POST:
        \\  case HTTPREQ_POST_FORM:
        \\  case HTTPREQ_POST_MIME:
        \\  case HTTPREQ_PUT:
        \\    data_prd.read_callback = req_body_read_callback;
        ,
        .new =
        \\  /* lightpanda: without a body the HEADERS end the stream, also a POST's */
        \\  switch((eos && (len == *pnwritten)) ? HTTPREQ_GET : data->state.httpreq) {
        \\  case HTTPREQ_POST:
        \\  case HTTPREQ_POST_FORM:
        \\  case HTTPREQ_POST_MIME:
        \\  case HTTPREQ_PUT:
        \\    data_prd.read_callback = req_body_read_callback;
        ,
    },
    .{
        .old =
        \\#ifdef CURLVERBOSE
        \\  nghttp2_session_callbacks_set_on_frame_send_callback(cbs, on_frame_send);
        \\#endif
        ,
        .new =
        \\  nghttp2_session_callbacks_set_on_frame_send_callback(cbs, lp_on_frame_send);
        ,
    },
    .{
        .old =
        \\  rc = nghttp2_session_callbacks_new(&cbs);
        ,
        .new =
        \\  ctx->lp_last_read = ctx->lp_win.updated = *Curl_pgrs_now(data);
        \\  rc = nghttp2_session_callbacks_new(&cbs);
        ,
    },
    .{
        .old =
        \\  struct cf_h2_ctx *ctx = cf->ctx;
        \\  struct cf_call_data save;
        \\  CURLcode result;
        \\  int rv;
        \\
        \\  if(!cf->connected || !ctx->h2 || cf->shutdown || ctx->conn_closed) {
        \\    *done = TRUE;
        \\    return CURLE_OK;
        \\  }
        \\
        \\  CF_DATA_SAVE(save, cf, data);
        \\
        \\  if(!ctx->sent_goaway) {
        \\    ctx->sent_goaway = TRUE;
        \\    rv = nghttp2_submit_goaway(ctx->h2, NGHTTP2_FLAG_NONE,
        \\                               ctx->local_max_sid, 0,
        \\                               (const uint8_t *)"shutdown",
        \\                               sizeof("shutdown"));
        \\    if(rv) {
        \\      failf(data, "nghttp2_submit_goaway() failed: %s(%d)",
        \\            nghttp2_strerror(rv), rv);
        \\      result = CURLE_SEND_ERROR;
        \\      goto out;
        \\    }
        \\  }
        \\  /* GOAWAY submitted, process egress and ingress until nghttp2 is done. */
        \\  result = CURLE_OK;
        \\  if(nghttp2_session_want_write(ctx->h2) ||
        \\     !Curl_bufq_is_empty(&ctx->outbufq))
        \\    result = h2_progress_egress(cf, data);
        \\  if(!result && nghttp2_session_want_read(ctx->h2))
        \\    result = h2_progress_ingress(cf, data, 0);
        \\
        \\  if(result == CURLE_AGAIN)
        \\    result = CURLE_OK;
        \\
        \\  *done = (ctx->conn_closed ||
        \\           (!result && !nghttp2_session_want_write(ctx->h2) &&
        \\            !nghttp2_session_want_read(ctx->h2) &&
        \\            Curl_bufq_is_empty(&ctx->outbufq)));
        \\
        \\out:
        \\  CF_DATA_RESTORE(cf, save);
        \\  cf->shutdown = (result || *done);
        \\  return result;
        \\}
        ,
        .new =
        \\  /* lightpanda: Chrome closes the socket without a GOAWAY */
        \\  (void)data;
        \\  cf->shutdown = TRUE;
        \\  *done = TRUE;
        \\  return CURLE_OK;
        \\}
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
    .{
        .old =
        \\static CURLcode http_add_hd(struct Curl_easy *data,
        \\                            struct dynbuf *req,
        \\                            http_hd_t id,
        ,
        .new =
        \\/* lightpanda: whether to send Connection (or an HTTP proxy's Proxy-Connection)
        \\ * ourselves, where and how Chrome does: right after Host, saying keep-alive
        \\ * although that's HTTP/1.1's default. */
        \\static bool lp_chrome_connection_hd(struct Curl_easy *data,
        \\                                    unsigned char httpversion)
        \\{
        \\  return (httpversion < 20) &&
        \\         !Curl_checkheaders(data, STRCONST("Connection")) &&
        \\         !Curl_checkheaders(data, STRCONST("Proxy-Connection"));
        \\}
        \\
        \\static CURLcode http_add_hd(struct Curl_easy *data,
        \\                            struct dynbuf *req,
        \\                            http_hd_t id,
        ,
    },
    .{
        .old =
        \\      result = curlx_dyn_add(req, data->state.http_host);
        \\      if(!result)
        \\        result = curlx_dyn_addn(req, STRCONST("\r\n"));
        \\    }
        \\    break;
        ,
        .new =
        \\      result = curlx_dyn_add(req, data->state.http_host);
        \\      if(!result)
        \\        result = curlx_dyn_addn(req, STRCONST("\r\n"));
        \\    }
        \\    if(!result && lp_chrome_connection_hd(data, httpversion))
        \\      result = curlx_dyn_addf(req, "%sConnection: %s\r\n",
        \\        conn->bits.origin_is_proxy ? "Proxy-" : "",
        \\        (conn->scheme->protocol & (CURLPROTO_WS | CURLPROTO_WSS)) ?
        \\        "Upgrade" : "keep-alive");
        \\    break;
        ,
    },
    .{
        .old =
        \\    if(conn->bits.origin_is_proxy &&
        \\       !Curl_checkheaders(data, STRCONST("Proxy-Connection")) &&
        ,
        .new =
        \\    if(conn->bits.origin_is_proxy &&
        \\       !lp_chrome_connection_hd(data, httpversion) &&
        \\       !Curl_checkheaders(data, STRCONST("Proxy-Connection")) &&
        ,
    },
    .{
        .old =
        \\  case H1_HD_CONNECTION: {
        \\    result = http_add_connection_hd(data, req);
        ,
        .new =
        \\  case H1_HD_CONNECTION: {
        \\    if(!lp_chrome_connection_hd(data, httpversion))
        \\      result = http_add_connection_hd(data, req);
        ,
    },
};

const curl_request = [_]Replacement{
    .{
        .old =
        \\    result = req_send_buffer_add(data, buf, blen, blen);
        \\    if(result)
        \\      return result;
        \\
        \\    return Curl_req_send_more(data);
        ,
        .new =
        \\    /* lightpanda: over HTTP/1.1 Chrome writes the headers by themselves,
        \\     * unless they and the whole body fit in 1400 bytes
        \\     * (HttpStreamParser::ShouldMergeRequestHeadersAndBody). */
        \\    curl_off_t lp_body = Curl_creader_total_length(data);
        \\    bool lp_split = (httpversion < 20) && lp_body &&
        \\                    ((lp_body < 0) || ((curl_off_t)blen + lp_body > 1400));
        \\
        \\    result = req_send_buffer_add(data, buf, blen, blen);
        \\    if(result)
        \\      return result;
        \\
        \\    if(lp_split) {
        \\      result = req_flush(data);
        \\      if(result)
        \\        return (result == CURLE_AGAIN) ? CURLE_OK : result;
        \\    }
        \\    return Curl_req_send_more(data);
        ,
    },
};

const curl_multi = [_]Replacement{
    .{
        .old =
        \\  if(data->set.connect_only && !data->set.connect_only_ws) {
        \\    multistate(data, MSTATE_DONE);
        ,
        .new =
        \\  if(data->set.connect_only && !data->set.connect_only_ws) {
        \\    /* lightpanda: a preconnect. The connection is anyone's now. */
        \\    data->conn->bits.connect_only = FALSE;
        \\    multistate(data, MSTATE_DONE);
        ,
    },
    .{
        .old =
        \\  if(data->set.connect_only) {
        \\    if(data->multi_easy) {
        ,
        .new =
        \\  if(data->set.connect_only && data->set.connect_only_ws) {
        \\    if(data->multi_easy) {
        ,
    },
};

const curl_url = [_]Replacement{
    .{
        .old =
        \\  else
        \\    conn->destination = curl_maprintf("%s:%u", peer->hostname, peer->port);
        \\  if(!conn->destination)
        \\    return CURLE_OUT_OF_MEMORY;
        ,
        .new =
        \\  else
        \\    conn->destination = curl_maprintf("%s:%u", peer->hostname, peer->port);
        \\  if(!conn->destination)
        \\    return CURLE_OUT_OF_MEMORY;
        \\
        \\  /* lightpanda: a WebSocket's connection doesn't count toward the six
        \\   * a host gets for its requests: Chrome keeps them in another pool. */
        \\  if(conn->scheme->protocol & (CURLPROTO_WS | CURLPROTO_WSS)) {
        \\    char *plain = conn->destination;
        \\    conn->destination = curl_maprintf("ws %s", plain);
        \\    curlx_free(plain);
        \\    if(!conn->destination)
        \\      return CURLE_OUT_OF_MEMORY;
        \\  }
        ,
    },
    .{
        .old =
        \\                            data->multi->max_host_connections,
        ,
        .new =
        \\                            (needle->scheme->protocol &
        \\                             (CURLPROTO_WS | CURLPROTO_WSS)) ? 255 :
        \\                            data->multi->max_host_connections,
        ,
    },
    .{
        .old =
        \\  if(needle->scheme->flags & PROTOPT_ALPN) {
        ,
        .new =
        \\  /* lightpanda: Chrome offers http/1.1 for a wss: connection too */
        \\  if(needle->scheme->flags & PROTOPT_ALPN ||
        \\     needle->scheme->protocol == CURLPROTO_WSS) {
        ,
    },
    .{
        .old =
        \\  if(conn->bits.connect_only || conn->bits.close || conn->bits.no_reuse)
        \\    return FALSE;
        \\
        \\  /* ip_version must match */
        ,
        .new =
        \\  if(conn->bits.connect_only || conn->bits.close || conn->bits.no_reuse)
        \\    return FALSE;
        \\
        \\  /* lightpanda: a preconnect that negotiated HTTP/2 stays unused */
        \\  if(!Curl_conn_is_multiplex(conn, FIRSTSOCKET)) {
        \\    const char *alpn = Curl_conn_get_alpn_negotiated(m->data, conn);
        \\    if(alpn && !strcmp("h2", alpn))
        \\      return FALSE;
        \\  }
        \\
        \\  /* ip_version must match */
        ,
    },
    .{
        .old =
        \\  if(m->may_multiplex &&
        \\     (m->data->state.http_neg.allowed & (CURL_HTTP_V2x | CURL_HTTP_V3x)) &&
        ,
        .new =
        \\  /* lightpanda: only an upgrade to h2c is worth waiting for */
        \\  if(m->data->state.http_neg.h2_upgrade && m->may_multiplex &&
        \\     (m->data->state.http_neg.allowed & (CURL_HTTP_V2x | CURL_HTTP_V3x)) &&
        ,
    },
    .{
        .old =
        \\  /* conn matches our needs. */
        \\  m->found = conn;
        \\  return CPOOL_MATCH_FOUND;
        ,
        .new =
        \\  /* lightpanda: of the idle connections, Chrome takes the one that was
        \\   * used last, or the oldest when none was (a preconnect). */
        \\  if(!CONN_INUSE(conn) && !conn->bits.multiplex) {
        \\    struct connectdata *best = m->found;
        \\    if(!best ||
        \\       (conn->httpversion_seen &&
        \\        (!best->httpversion_seen ||
        \\         curlx_ptimediff_ms(&m->now, &conn->created) - conn->lastused_ms <=
        \\         curlx_ptimediff_ms(&m->now, &best->created) - best->lastused_ms)))
        \\      m->found = conn;
        \\    return CPOOL_MATCH_CONT;
        \\  }
        \\
        \\  /* conn matches our needs. */
        \\  m->found = conn;
        \\  return CPOOL_MATCH_FOUND;
        ,
    },
};

const curl_https_connect = [_]Replacement{
    .{
        .old =
        \\    if(alpn && !strcmp("h2", alpn)) {
        \\      CURLcode result = Curl_http2_switch_at(cf, data);
        ,
        .new =
        \\    /* lightpanda: nothing is sent on a preconnect */
        \\    if(alpn && !strcmp("h2", alpn) && !cf->conn->bits.connect_only) {
        \\      CURLcode result = Curl_http2_switch_at(cf, data);
        ,
    },
};

// LP_WS_DEFLATED is libcurl.zig's `ws_deflated`.
const curl_ws = [_]Replacement{
    .{
        .old =
        \\                                    uint8_t firstbyte, int cont_flags)
        \\{
        \\  switch(firstbyte) {
        ,
        .new =
        \\                                    uint8_t firstbyte, int cont_flags)
        \\{
        \\#define LP_WS_DEFLATED (1 << 7)
        \\  /* lightpanda: RSV1 starts a permessage-deflate message. Its other frames
        \\   * inherit the flag from cont_flags. */
        \\  if((firstbyte & ~WSBIT_FIN) == (WSBIT_RSV1 | WSBIT_OPCODE_TEXT) ||
        \\     (firstbyte & ~WSBIT_FIN) == (WSBIT_RSV1 | WSBIT_OPCODE_BIN)) {
        \\    int flags = ws_frame_firstbyte2flags(
        \\      data, (uint8_t)(firstbyte & ~WSBIT_RSV1), cont_flags);
        \\    return flags ? (flags | LP_WS_DEFLATED) : 0;
        \\  }
        \\  switch(firstbyte) {
        ,
    },
    .{
        .old =
        \\  result = ws_frame_flags2firstbyte(data, flags, (bool)enc->contfragment,
        \\                                    &firstb);
        \\  if(result)
        \\    return result;
        ,
        .new =
        \\  result = ws_frame_flags2firstbyte(data, flags & ~(unsigned)LP_WS_DEFLATED,
        \\                                    (bool)enc->contfragment, &firstb);
        \\  if(result)
        \\    return result;
        \\  if((flags & LP_WS_DEFLATED) && !enc->contfragment)
        \\    firstb |= WSBIT_RSV1;
        ,
    },
};

const curl_conncache = [_]Replacement{
    .{
        .old =
        \\CURLcode Curl_cpool_add(struct Curl_easy *data,
        ,
        .new =
        \\/* lightpanda: how long Chrome keeps a socket it never used */
        \\static bool lp_unused_too_long(struct connectdata *conn,
        \\                               const struct curltime *pnow)
        \\{
        \\  return !conn->httpversion_seen && !conn->bits.multiplex &&
        \\    (curlx_ptimediff_ms(pnow, &conn->created) - conn->lastused_ms > 60000);
        \\}
        \\
        \\static bool cpool_foreach(struct Curl_easy *data,
        \\                          struct cpool *cpool,
        \\                          void *param,
        \\                          int (*func)(struct cpool *cpool,
        \\                                      struct Curl_easy *data,
        \\                                      struct connectdata *conn,
        \\                                      void *param));
        \\
        \\static int lp_drop_unused(struct cpool *cpool, struct Curl_easy *admin,
        \\                          struct connectdata *conn, void *param)
        \\{
        \\  if(cpool_conn_can_be_closed(conn) && lp_unused_too_long(conn, param))
        \\    cpool_conn_close(cpool, admin, conn, FALSE);
        \\  return 0; /* continue iteration */
        \\}
        \\
        \\CURLcode Curl_cpool_add(struct Curl_easy *data,
        ,
    },
    .{
        .old =
        \\  /* Find the bundle, should it exist, and check the limits */
        ,
        .new =
        \\  cpool_foreach(Curl_get_admin(data), cpool, CURL_UNCONST(pnow),
        \\                lp_drop_unused);
        \\  /* Find the bundle, should it exist, and check the limits */
        ,
    },
    .{
        .old =
        \\  timediff_t age_ms;
        \\
        \\  if(data->set.conn_max_idle_ms) {
        ,
        .new =
        \\  timediff_t age_ms;
        \\
        \\  /* lightpanda: Chrome keeps an HTTP/2 session for as long as it works */
        \\  if(conn->bits.multiplex)
        \\    return FALSE;
        \\
        \\  /* lightpanda: and a socket it never used for a minute. One that turned
        \\   * out to speak HTTP/2 goes when another is opened: lp_drop_unused(). */
        \\  if(!conn->httpversion_seen) {
        \\    const char *alpn = Curl_conn_get_alpn_negotiated(data, conn);
        \\    if(alpn && !strcmp("h2", alpn))
        \\      return FALSE;
        \\    if(lp_unused_too_long(conn, pnow))
        \\      return TRUE;
        \\  }
        \\
        \\  if(data->set.conn_max_idle_ms) {
        ,
    },
    .{
        .old =
        \\    healthy = Curl_conn_is_alive(admin, conn, &input_pending);
        \\    Curl_detach_connection(admin);
        ,
        .new =
        \\    healthy = Curl_conn_is_alive(admin, conn, &input_pending);
        \\    if(healthy && input_pending && conn->attached_xfers == 1 &&
        \\       Curl_conn_is_ssl(conn, FIRSTSOCKET) &&
        \\       !Curl_conn_is_multiplex(conn, FIRSTSOCKET)) {
        \\      const char *alpn = Curl_conn_get_alpn_negotiated(admin, conn);
        \\      if(alpn && !strcmp("h2", alpn))
        \\        /* lightpanda: a preconnect's, never used: the server's SETTINGS */
        \\        input_pending = FALSE;
        \\      else {
        \\        /* lightpanda: TLS 1.3 session tickets, unless reading says
        \\         * otherwise */
        \\        char buf[1];
        \\        size_t nread = 0;
        \\        if(Curl_conn_recv(admin, FIRSTSOCKET, buf, sizeof(buf), &nread) ==
        \\           CURLE_AGAIN)
        \\          input_pending = FALSE;
        \\      }
        \\    }
        \\    Curl_detach_connection(admin);
        ,
    },
    .{
        .old =
        \\static int conn_upkeep(struct cpool *cpool,
        ,
        .new =
        \\/* lightpanda: an HTTP/2 connection no transfer uses. libcurl looks at one
        \\ * only to reuse it; Chrome keeps reading, so it answers the server's PINGs and
        \\ * SETTINGS, and closes its side as soon as the server closes or says GOAWAY.
        \\ * Chrome leaves other idle connections alone until it wants to reuse them. */
        \\static bool lp_conn_is_idle_h2(struct connectdata *conn)
        \\{
        \\  return cpool_conn_can_be_closed(conn) &&
        \\         Curl_conn_is_multiplex(conn, FIRSTSOCKET);
        \\}
        \\
        \\static int lp_conn_serve(struct cpool *cpool, struct Curl_easy *admin,
        \\                         struct connectdata *conn, void *param)
        \\{
        \\  (void)param;
        \\  if(lp_conn_is_idle_h2(conn)) {
        \\    bool alive, input_pending;
        \\
        \\    Curl_attach_connection(admin, conn, FALSE);
        \\    alive = Curl_conn_is_alive(admin, conn, &input_pending);
        \\    if(alive)
        \\      (void)Curl_conn_flush(admin, FIRSTSOCKET);
        \\    Curl_detach_connection(admin);
        \\
        \\    if(!alive || conn->bits.close)
        \\      cpool_conn_close(cpool, admin, conn, FALSE);
        \\  }
        \\  return 0; /* continue iteration */
        \\}
        \\
        \\/* Serves the idle HTTP/2 connections in the pool of `sh`. */
        \\void lp_share_serve_idle(CURLM *m, CURLSH *sh)
        \\{
        \\  struct Curl_multi *multi = m;
        \\  struct cpool *cpool = &((struct Curl_share *)sh)->cpool;
        \\
        \\  if(!cpool->initialized)
        \\    return;
        \\  CPOOL_LOCK(cpool, multi->admin);
        \\  cpool_foreach(multi->admin, cpool, NULL, lp_conn_serve);
        \\  CPOOL_UNLOCK(cpool, multi->admin);
        \\}
        \\
        \\struct lp_wait {
        \\  struct curl_waitfd *fds;
        \\  unsigned int len;
        \\  unsigned int cap;
        \\};
        \\
        \\static int lp_conn_wait(struct cpool *cpool, struct Curl_easy *admin,
        \\                        struct connectdata *conn, void *param)
        \\{
        \\  struct lp_wait *w = param;
        \\  (void)cpool;
        \\  (void)admin;
        \\  if(w->len == w->cap)
        \\    return 1;
        \\  if(lp_conn_is_idle_h2(conn) &&
        \\     (conn->sock[FIRSTSOCKET] != CURL_SOCKET_BAD)) {
        \\    w->fds[w->len].fd = conn->sock[FIRSTSOCKET];
        \\    w->fds[w->len].events = CURL_WAIT_POLLIN;
        \\    w->fds[w->len].revents = 0;
        \\    w->len++;
        \\  }
        \\  return 0;
        \\}
        \\
        \\/* The sockets lp_share_serve_idle() has to be called for once readable.
        \\ * Returns how many it wrote to `fds`. */
        \\unsigned int lp_share_idle_fds(CURLM *m, CURLSH *sh, struct curl_waitfd *fds,
        \\                               unsigned int cap)
        \\{
        \\  struct Curl_multi *multi = m;
        \\  struct cpool *cpool = &((struct Curl_share *)sh)->cpool;
        \\  struct lp_wait w;
        \\
        \\  if(!cpool->initialized)
        \\    return 0;
        \\  w.fds = fds;
        \\  w.len = 0;
        \\  w.cap = cap;
        \\  CPOOL_LOCK(cpool, multi->admin);
        \\  cpool_foreach(multi->admin, cpool, &w, lp_conn_wait);
        \\  CPOOL_UNLOCK(cpool, multi->admin);
        \\  return w.len;
        \\}
        \\
        \\/* Whether the connection this transfer has started on is the only one to
        \\ * its destination, and may not be shared. */
        \\int lp_easy_conn_is_lone(CURL *d)
        \\{
        \\  struct Curl_easy *data = d;
        \\  struct connectdata *conn = data->conn;
        \\  struct cpool *cpool;
        \\  struct cpool_bundle *bundle;
        \\  int lone = 0;
        \\
        \\  if(!conn || conn->bits.multiplex)
        \\    return 0;
        \\  cpool = cpool_get_instance(data);
        \\  if(!cpool || !cpool->initialized)
        \\    return 0;
        \\  CPOOL_LOCK(cpool, data);
        \\  bundle = cpool_get_bundle(cpool, conn->destination);
        \\  if(bundle) {
        \\    lone = Curl_uint32_spbset_count(&bundle->ids) == 1;
        \\    cpool_bundle_unlink(&bundle);
        \\  }
        \\  CPOOL_UNLOCK(cpool, data);
        \\  return lone;
        \\}
        \\
        \\static int conn_upkeep(struct cpool *cpool,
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

const nghttp2_hd = [_]Replacement{
    .{
        .old =
        \\static int hd_deflate_decide_indexing(nghttp2_hd_deflater *deflater,
        \\                                      const nghttp2_nv *nv, int32_t token) {
        \\  if (token == NGHTTP2_TOKEN__PATH || token == NGHTTP2_TOKEN_AGE ||
        \\      token == NGHTTP2_TOKEN_CONTENT_LENGTH || token == NGHTTP2_TOKEN_ETAG ||
        \\      token == NGHTTP2_TOKEN_IF_MODIFIED_SINCE ||
        \\      token == NGHTTP2_TOKEN_IF_NONE_MATCH || token == NGHTTP2_TOKEN_LOCATION ||
        \\      token == NGHTTP2_TOKEN_SET_COOKIE ||
        \\      entry_room(nv->namelen, nv->valuelen) >
        \\        deflater->ctx.hd_table_bufsize_max * 3 / 4) {
        \\    return NGHTTP2_HD_WITHOUT_INDEXING;
        \\  }
        ,
        .new =
        \\static int hd_deflate_decide_indexing(nghttp2_hd_deflater *deflater,
        \\                                      const nghttp2_nv *nv, int32_t token) {
        \\  /* lightpanda: Chrome indexes every header field but the pseudo-headers, and
        \\   * of those :authority (quiche's HpackEncoder, DefaultPolicy). */
        \\  (void)deflater;
        \\  if (token != NGHTTP2_TOKEN__AUTHORITY && nv->namelen > 0 &&
        \\      nv->name[0] == ':') {
        \\    return NGHTTP2_HD_WITHOUT_INDEXING;
        \\  }
        ,
    },
    .{
        .old =
        \\  /* Don't index authorization header field since it may contain low
        \\     entropy secret data (e.g., id/password).  Also cookie header
        \\     field with less than 20 bytes value is also never indexed.  This
        \\     is the same criteria used in Firefox codebase. */
        \\  indexing_mode = token == NGHTTP2_TOKEN_AUTHORIZATION ||
        \\                      (token == NGHTTP2_TOKEN_COOKIE && nv->valuelen < 20) ||
        \\                      (nv->flags & NGHTTP2_NV_FLAG_NO_INDEX)
        ,
        .new =
        \\  /* lightpanda: Chrome has no such exception for authorization or for a short
        \\     cookie. */
        \\  indexing_mode = (nv->flags & NGHTTP2_NV_FLAG_NO_INDEX)
        ,
    },
    .{
        .old =
        \\    settings_max_dynamic_table_size, deflater->deflate_hd_table_bufsize_max);
        \\
        \\  deflater->ctx.hd_table_bufsize_max = next_bufsize;
        ,
        .new =
        \\    settings_max_dynamic_table_size, deflater->deflate_hd_table_bufsize_max);
        \\
        \\  /* lightpanda: Chrome announces a table size only when it changes. */
        \\  if (next_bufsize == deflater->ctx.hd_table_bufsize_max) {
        \\    return 0;
        \\  }
        \\
        \\  deflater->ctx.hd_table_bufsize_max = next_bufsize;
        ,
    },
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    const io = init.io;

    var args = std.process.Args.Iterator.init(init.minimal.args);
    _ = args.next();
    const library = std.meta.stringToEnum(enum { curl, curl_http, curl_request, curl_conncache, curl_multi, curl_url, curl_https_connect, curl_ws, nghttp2, nghttp2_hd }, args.next() orelse return error.Usage) orelse return error.Usage;
    const in_path = args.next() orelse return error.Usage;
    const out_path = args.next() orelse return error.Usage;

    const cwd = std.Io.Dir.cwd();
    var source: []const u8 = try cwd.readFileAlloc(io, in_path, gpa, .unlimited);

    const replacements: []const Replacement = switch (library) {
        .curl => &curl,
        .curl_http => &curl_http,
        .curl_request => &curl_request,
        .curl_conncache => &curl_conncache,
        .curl_multi => &curl_multi,
        .curl_url => &curl_url,
        .curl_https_connect => &curl_https_connect,
        .curl_ws => &curl_ws,
        .nghttp2 => &nghttp2,
        .nghttp2_hd => &nghttp2_hd,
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
