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

// A preload scanner: a lightweight tokenizer-only pass over a document that
// reports fetchable scripts, stylesheets and images, so downloads can start
// before the tree builder (which stalls on every blocking <script src>)
// reaches them, and in document order, as Chrome's do. Purely
// a hint source — it builds no tree and a wrong guess only costs a fetch.
// Same idea as Servo's dom/servoparser/prefetch.rs.

use std::cell::Cell;
use std::os::raw::{c_uchar, c_void};

use encoding_rs::Encoding;
use html5ever::tendril::StrTendril;
use html5ever::tokenizer::states::RawKind;
use html5ever::tokenizer::{
    BufferQueue, Tag, TagKind, Token, TokenSink, TokenSinkResult, Tokenizer, TokenizerOpts,
};
use html5ever::{local_name, ns, Attribute, LocalName};

// Keep in sync with PrescanResource in src/browser/parser/html5ever.zig.
const KIND_SCRIPT: u32 = 0;
const KIND_MODULE: u32 = 1;
const KIND_BASE: u32 = 2;
// An async or defer classic script.
const KIND_DEFERRED_SCRIPT: u32 = 3;
const KIND_STYLESHEET: u32 = 4;
const KIND_IMAGE: u32 = 5;
const KIND_SMALL_IMAGE: u32 = 6;
// <link rel=preload>s, by their "as".
const KIND_PRELOAD_SCRIPT: u32 = 7;
const KIND_PRELOAD_STYLESHEET: u32 = 8;
const KIND_PRELOAD_IMAGE: u32 = 9;

// Keep in sync with PrescanCors in src/browser/parser/html5ever.zig.
const CORS_NONE: u32 = 0;
const CORS_ANONYMOUS: u32 = 1;
const CORS_USE_CREDENTIALS: u32 = 2;

// Keep in sync with PrescanPriority in src/browser/parser/html5ever.zig.
const PRIORITY_AUTO: u32 = 0;
const PRIORITY_HIGH: u32 = 1;
const PRIORITY_LOW: u32 = 2;

// A string attribute, empty when it isn't there.
#[repr(C)]
pub struct PrescanStr {
    ptr: *const c_uchar,
    len: usize,
}

// Keep in sync with PrescanFound in src/browser/parser/html5ever.zig.
#[repr(C)]
pub struct PrescanFound {
    kind: u32,
    cors: u32,
    priority: u32,
    url: PrescanStr,
    media: PrescanStr,
    srcset: PrescanStr,
}

pub type PrescanCallback = extern "C" fn(ctx: *mut c_void, found: *const PrescanFound);

struct PrescanSink {
    ctx: *mut c_void,
    callback: PrescanCallback,
    // Only the first <base href> counts, per spec.
    base_seen: Cell<bool>,
    // Resources inside <template> are inert until cloned; don't fetch them.
    template_depth: Cell<u32>,
    // A <picture>'s <source>s decide what its <img> loads.
    picture_depth: Cell<u32>,
}

impl PrescanSink {
    fn attr<'a>(tag: &'a Tag, name: &LocalName) -> Option<&'a Attribute> {
        tag.attrs
            .iter()
            .find(|a| a.name.ns == ns!() && a.name.local == *name)
    }

    fn string(tag: &Tag, name: &LocalName) -> PrescanStr {
        let value = Self::attr(tag, name).map_or("", |a| &*a.value);
        PrescanStr {
            ptr: value.as_ptr(),
            len: value.len(),
        }
    }

    // What the tag's attribute `name` points to.
    fn emit(&self, kind: u32, tag: &Tag, name: &LocalName) {
        let found = PrescanFound {
            kind,
            cors: Self::cors(tag),
            priority: match Self::attr(tag, &local_name!("fetchpriority")) {
                Some(a) if a.value.eq_ignore_ascii_case("high") => PRIORITY_HIGH,
                Some(a) if a.value.eq_ignore_ascii_case("low") => PRIORITY_LOW,
                _ => PRIORITY_AUTO,
            },
            url: Self::string(tag, name),
            media: Self::string(tag, &local_name!("media")),
            srcset: Self::string(tag, &local_name!("srcset")),
        };
        if found.url.len > 0 || found.srcset.len > 0 {
            (self.callback)(self.ctx, &found);
        }
    }

    fn cors(tag: &Tag) -> u32 {
        match Self::attr(tag, &local_name!("crossorigin")) {
            None => CORS_NONE,
            Some(a) if a.value.eq_ignore_ascii_case("use-credentials") => CORS_USE_CREDENTIALS,
            Some(_) => CORS_ANONYMOUS,
        }
    }

    // Mirrors Link.linkAddedCallback.
    fn scan_link(&self, tag: &Tag) {
        let Some(rel) = Self::attr(tag, &local_name!("rel")) else {
            return;
        };
        let as_ = Self::attr(tag, &local_name!("as")).map_or("", |a| &*a.value);
        let kind = match &*rel.value {
            "stylesheet" if Self::attr(tag, &local_name!("disabled")).is_none() => KIND_STYLESHEET,
            "preload" if as_.eq_ignore_ascii_case("script") => KIND_PRELOAD_SCRIPT,
            "preload" if as_.eq_ignore_ascii_case("style") => KIND_PRELOAD_STYLESHEET,
            "preload"
                if as_.eq_ignore_ascii_case("image")
                    && Self::attr(tag, &local_name!("crossorigin")).is_none()
                    && Self::attr(tag, &local_name!("imagesrcset")).is_none() =>
            {
                KIND_PRELOAD_IMAGE
            }
            "modulepreload" if as_.is_empty() || as_.eq_ignore_ascii_case("script") => KIND_MODULE,
            _ => return,
        };
        self.emit(kind, tag, &local_name!("href"));
    }

    fn scan_img(&self, tag: &Tag) {
        // Only when the tag alone decides, and the request is a plain one.
        if self.picture_depth.get() > 0 || Self::attr(tag, &local_name!("crossorigin")).is_some() {
            return;
        }
        if let Some(loading) = Self::attr(tag, &local_name!("loading")) {
            if loading.value.eq_ignore_ascii_case("lazy") {
                return;
            }
        }
        let size = |name| Self::attr(tag, name).and_then(|a| a.value.trim().parse::<u64>().ok());
        // Keep in sync with resource_load.isSmallImage.
        let small = match (size(&local_name!("width")), size(&local_name!("height"))) {
            (Some(w), Some(h)) => w.saturating_mul(h) <= 10_000,
            _ => false,
        };
        self.emit(
            if small { KIND_SMALL_IMAGE } else { KIND_IMAGE },
            tag,
            &local_name!("src"),
        );
    }

    fn scan_script(&self, tag: &Tag) {
        // Mirrors ScriptManager.addFromElement: nomodule scripts are skipped,
        // and only classic javascript and module types are fetched.
        if Self::attr(tag, &local_name!("nomodule")).is_some() {
            return;
        }
        let classic = if Self::attr(tag, &local_name!("async")).is_some()
            || Self::attr(tag, &local_name!("defer")).is_some()
        {
            KIND_DEFERRED_SCRIPT
        } else {
            KIND_SCRIPT
        };
        let kind = match Self::attr(tag, &local_name!("type")) {
            None => classic,
            Some(attr) => {
                let t: &str = &attr.value;
                if t.is_empty()
                    || t.eq_ignore_ascii_case("application/javascript")
                    || t.eq_ignore_ascii_case("text/javascript")
                {
                    classic
                } else if t.eq_ignore_ascii_case("module") {
                    KIND_MODULE
                } else {
                    return;
                }
            }
        };
        self.emit(kind, tag, &local_name!("src"));
    }
}

impl TokenSink for PrescanSink {
    type Handle = ();

    fn process_token(&self, token: Token, _line_number: u64) -> TokenSinkResult<()> {
        let Token::TagToken(tag) = token else {
            return TokenSinkResult::Continue;
        };

        if tag.kind == TagKind::EndTag {
            if tag.name == local_name!("template") {
                let depth = self.template_depth.get();
                self.template_depth.set(depth.saturating_sub(1));
            }
            if tag.name == local_name!("picture") {
                let depth = self.picture_depth.get();
                self.picture_depth.set(depth.saturating_sub(1));
            }
            return TokenSinkResult::Continue;
        }

        if tag.name == local_name!("script") {
            if self.template_depth.get() == 0 {
                self.scan_script(&tag);
            }
            // The tokenizer has no tree builder giving it state feedback, so
            // the sink must request the script-data state itself or the
            // script body would be tokenized as markup.
            return TokenSinkResult::RawData(RawKind::ScriptData);
        }
        if tag.name == local_name!("base") {
            if !self.base_seen.get() {
                if Self::attr(&tag, &local_name!("href")).is_some() {
                    self.base_seen.set(true);
                    self.emit(KIND_BASE, &tag, &local_name!("href"));
                }
            }
            return TokenSinkResult::Continue;
        }
        if tag.name == local_name!("template") {
            self.template_depth.set(self.template_depth.get() + 1);
            return TokenSinkResult::Continue;
        }
        if tag.name == local_name!("picture") {
            self.picture_depth.set(self.picture_depth.get() + 1);
            return TokenSinkResult::Continue;
        }
        if tag.name == local_name!("link") || tag.name == local_name!("img") {
            if self.template_depth.get() == 0 {
                if tag.name == local_name!("link") {
                    self.scan_link(&tag);
                } else {
                    self.scan_img(&tag);
                }
            }
            return TokenSinkResult::Continue;
        }
        // The remaining raw-text/rcdata elements: their content must not be
        // tokenized as markup, or text mentioning "<script src=…>" (a style
        // rule, a <noscript> fallback, an <iframe> srcdoc-ish body) would
        // produce phantom fetches. noscript is raw text because scripting is
        // enabled in this browser.
        if tag.name == local_name!("style")
            || tag.name == local_name!("noscript")
            || tag.name == local_name!("iframe")
            || tag.name == local_name!("xmp")
            || tag.name == local_name!("noembed")
            || tag.name == local_name!("noframes")
        {
            return TokenSinkResult::RawData(RawKind::Rawtext);
        }
        if tag.name == local_name!("title") || tag.name == local_name!("textarea") {
            return TokenSinkResult::RawData(RawKind::Rcdata);
        }
        if tag.name == local_name!("plaintext") {
            return TokenSinkResult::Plaintext;
        }
        TokenSinkResult::Continue
    }
}

/// Tokenize the (fully buffered) document and report each fetchable resource
/// through `callback`: raw (unresolved) URLs of scripts, stylesheets and
/// images, plus the first <base href> so the caller can resolve
/// subsequent URLs the way the real parse will.
#[no_mangle]
pub extern "C" fn html5ever_prescan(
    html: *const c_uchar,
    len: usize,
    charset: *const c_uchar,
    charset_len: usize,
    ctx: *mut c_void,
    callback: PrescanCallback,
) {
    if html.is_null() || len == 0 {
        return;
    }
    let input = unsafe { std::slice::from_raw_parts(html, len) };
    let charset_bytes: &[u8] = if charset.is_null() {
        &[]
    } else {
        unsafe { std::slice::from_raw_parts(charset, charset_len) }
    };

    // No allocation when the content is already valid UTF-8.
    let encoding = Encoding::for_label(charset_bytes).unwrap_or(encoding_rs::UTF_8);
    let (decoded, _, _) = encoding.decode(input);

    // A panic must not unwind across the FFI boundary; hints are best-effort,
    // so just stop scanning.
    let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let sink = PrescanSink {
            ctx,
            callback,
            base_seen: Cell::new(false),
            template_depth: Cell::new(0),
            picture_depth: Cell::new(0),
        };
        let tokenizer = Tokenizer::new(sink, TokenizerOpts::default());
        let queue = BufferQueue::default();
        queue.push_back(StrTendril::from(decoded.as_ref()));
        // The sink never returns TokenSinkResult::Script, so one feed
        // consumes the whole buffer.
        let _ = tokenizer.feed(&queue);
        tokenizer.end();
    }));
}
