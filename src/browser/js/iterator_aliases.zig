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

//! Which function each interface's iterator is, from Chrome 155 (Web IDL
//! 3.7.10): an object with an indexed getter iterates with Array.prototype's
//! own values, a pair iterator's @@iterator is its `entries` and a setlike's
//! its `values`. Snapshot.iteratorScript makes them the same functions. V8's
//! own Array, Map and Set already are.

/// @@iterator is %Array.prototype.values%.
pub const array_values = [_][]const u8{
    "CSSKeyframesRule",     "CSSRuleList",           "CSSStyleDeclaration", "DOMRectList",      "DOMStringList",
    "DataTransferItemList", "FileList",              "HTMLAllCollection",   "HTMLCollection",   "HTMLFormControlsCollection",
    "HTMLFormElement",      "HTMLOptionsCollection", "HTMLSelectElement",   "ImageTrackList",   "MediaList",
    "MimeTypeArray",        "NamedNodeMap",          "Plugin",              "PluginArray",      "RadioNodeList",
    "SVGLengthList",        "SVGNumberList",         "SVGPointList",        "SVGStringList",    "SVGTransformList",
    "SourceBufferList",     "SpeechGrammarList",     "StyleSheetList",      "TextTrackCueList", "TextTrackList",
    "TouchList",
};

/// A value iterator: @@iterator, entries, keys, values and forEach are
/// Array.prototype's.
pub const array_all = [_][]const u8{
    "CSSNumericArray",          "CSSTransformValue",  "CSSUnparsedValue", "DOMTokenList", "NodeList",
    "TimelineTriggerRangeList", "XRInputSourceArray",
};

/// @@iterator is the prototype's `entries`.
pub const entries = [_][]const u8{
    "AudioParamMap", "EventCounts",   "FormData",          "Headers",        "HighlightRegistry",        "KeyboardLayoutMap",
    "MIDIInputMap",  "MIDIOutputMap", "MediaKeyStatusMap", "RTCStatsReport", "StylePropertyMapReadOnly", "URLSearchParams",
    "XRHand",
};

/// @@iterator is the prototype's `values`.
pub const values = [_][]const u8{
    "CustomStateSet",        "FontFaceSet",          "GPUSupportedFeatures", "Highlight",
    "ViewTransitionTypeSet", "WGSLLanguageFeatures", "XRAnchorSet",          "XRPlaneSet",
};

/// @@asyncIterator is the prototype's `values`.
pub const async_values = [_][]const u8{
    "ReadableStream",
};

/// @@asyncIterator is the prototype's `entries`.
pub const async_entries = [_][]const u8{
    "FileSystemDirectoryHandle",
};
