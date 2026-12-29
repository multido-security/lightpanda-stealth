// Lays the Temporal polyfill out as V8's own Temporal: Chrome 155's member
// order, attributes, names and lengths (measured with a probe page), every
// function a native one from `native(impl, name, length, constructor)`, which
// calls impl(this, new.target, ...arguments). Runs once, in the snapshot.
(function (make, native) {
  'use strict';
  const order = ["Now","PlainDate","PlainTime","PlainDateTime","ZonedDateTime","Duration","Instant","PlainYearMonth","PlainMonthDay"];
  const now = [["instant",0],["timeZoneId",0],["plainDateTimeISO",0],["zonedDateTimeISO",0],["plainDateISO",0],["plainTimeISO",0]];
  // [name, length, statics, prototype members]; a member is [key, length] for
  // a method or [key, "get"] for a getter.
  const classes = [
    ["PlainDate",3,[["from",1],["compare",2]],[["constructor",3],["era","get"],["eraYear","get"],["calendarId","get"],["year","get"],["month","get"],["monthCode","get"],["day","get"],["dayOfWeek","get"],["dayOfYear","get"],["weekOfYear","get"],["yearOfWeek","get"],["daysInWeek","get"],["daysInMonth","get"],["daysInYear","get"],["monthsInYear","get"],["inLeapYear","get"],["toPlainYearMonth",0],["toPlainMonthDay",0],["add",1],["subtract",1],["with",1],["withCalendar",1],["until",1],["since",1],["equals",1],["toPlainDateTime",0],["toZonedDateTime",1],["toString",0],["toLocaleString",0],["toJSON",0],["valueOf",0]]],
    ["PlainTime",0,[["from",1],["compare",2]],[["constructor",0],["hour","get"],["minute","get"],["second","get"],["millisecond","get"],["microsecond","get"],["nanosecond","get"],["add",1],["subtract",1],["with",1],["until",1],["since",1],["round",1],["equals",1],["toLocaleString",0],["toString",0],["toJSON",0],["valueOf",0]]],
    ["PlainDateTime",3,[["from",1],["compare",2]],[["constructor",3],["calendarId","get"],["era","get"],["eraYear","get"],["year","get"],["month","get"],["monthCode","get"],["day","get"],["hour","get"],["minute","get"],["second","get"],["millisecond","get"],["microsecond","get"],["nanosecond","get"],["dayOfWeek","get"],["dayOfYear","get"],["weekOfYear","get"],["yearOfWeek","get"],["daysInWeek","get"],["daysInMonth","get"],["daysInYear","get"],["monthsInYear","get"],["inLeapYear","get"],["with",1],["withCalendar",1],["withPlainTime",0],["add",1],["subtract",1],["until",1],["since",1],["round",1],["equals",1],["toLocaleString",0],["toJSON",0],["toString",0],["valueOf",0],["toZonedDateTime",1],["toPlainDate",0],["toPlainTime",0]]],
    ["ZonedDateTime",2,[["from",1],["compare",2]],[["constructor",2],["timeZoneId","get"],["calendarId","get"],["era","get"],["eraYear","get"],["year","get"],["month","get"],["monthCode","get"],["day","get"],["hour","get"],["minute","get"],["second","get"],["millisecond","get"],["microsecond","get"],["nanosecond","get"],["epochMilliseconds","get"],["epochNanoseconds","get"],["dayOfWeek","get"],["dayOfYear","get"],["weekOfYear","get"],["yearOfWeek","get"],["hoursInDay","get"],["daysInWeek","get"],["daysInMonth","get"],["daysInYear","get"],["monthsInYear","get"],["inLeapYear","get"],["offsetNanoseconds","get"],["offset","get"],["with",1],["withCalendar",1],["withPlainTime",0],["withTimeZone",1],["add",1],["subtract",1],["until",1],["since",1],["round",1],["equals",1],["toLocaleString",0],["toString",0],["toJSON",0],["valueOf",0],["startOfDay",0],["getTimeZoneTransition",1],["toInstant",0],["toPlainDate",0],["toPlainTime",0],["toPlainDateTime",0]]],
    ["Duration",0,[["from",1],["compare",2]],[["constructor",0],["years","get"],["months","get"],["weeks","get"],["days","get"],["hours","get"],["minutes","get"],["seconds","get"],["milliseconds","get"],["microseconds","get"],["nanoseconds","get"],["sign","get"],["blank","get"],["with",1],["negated",0],["abs",0],["add",1],["subtract",1],["round",1],["total",1],["toLocaleString",0],["toString",0],["toJSON",0],["valueOf",0]]],
    ["Instant",1,[["from",1],["fromEpochMilliseconds",1],["fromEpochNanoseconds",1],["compare",2]],[["constructor",1],["epochMilliseconds","get"],["epochNanoseconds","get"],["add",1],["subtract",1],["until",1],["since",1],["round",1],["equals",1],["toLocaleString",0],["toString",0],["toJSON",0],["valueOf",0],["toZonedDateTimeISO",1]]],
    ["PlainYearMonth",2,[["from",1],["compare",2]],[["constructor",2],["calendarId","get"],["era","get"],["eraYear","get"],["year","get"],["month","get"],["monthCode","get"],["daysInYear","get"],["daysInMonth","get"],["monthsInYear","get"],["inLeapYear","get"],["with",1],["add",1],["subtract",1],["until",1],["since",1],["equals",1],["toLocaleString",0],["toString",0],["toJSON",0],["valueOf",0],["toPlainDate",1]]],
    ["PlainMonthDay",2,[["from",1]],[["constructor",2],["calendarId","get"],["monthCode","get"],["day","get"],["with",1],["equals",1],["toLocaleString",0],["toString",0],["toJSON",0],["valueOf",0],["toPlainDate",1]]]
  ];
  const g = globalThis;
  const { apply, construct, ownKeys } = Reflect;
  const { defineProperty, getOwnPropertyDescriptor } = Object;
  const impl = make();
  const P = impl.Temporal;
  const value = (o, k, v) => defineProperty(o, k, { value: v, writable: true, enumerable: false, configurable: true });
  const tag = (o, t) => defineProperty(o, Symbol.toStringTag, { value: t, writable: false, enumerable: false, configurable: true });
  const method = (fn, name, length) => native(function (self, nt, ...args) { return apply(fn, self, args); }, name, length, false);
  const getter = (fn, name) => native(function (self) { return apply(fn, self, []); }, 'get ' + name, 0, false);

  const Now = {};
  for (const [k, length] of now) value(Now, k, method(P.Now[k], k, length));
  tag(Now, 'Temporal.Now');

  const ctors = { Now };
  for (const [name, length, statics, members] of classes) {
    const C = P[name];
    const proto = C.prototype;
    const full = 'Temporal.' + name;
    const ctor = native(function (self, nt, ...args) {
      if (nt === undefined) throw new TypeError('Method invoked on an object that is not ' + full + '.');
      return construct(C, args, nt);
    }, name, length, true);
    // Instances the polyfill makes itself keep this prototype, so it is
    // shared: its members are replaced in place.
    defineProperty(ctor, 'prototype', { value: proto, writable: false, enumerable: false, configurable: false });
    for (const [k, len] of statics) value(ctor, k, method(C[k], k, len));
    const orig = new Map();
    for (const k of ownKeys(proto)) {
      orig.set(k, getOwnPropertyDescriptor(proto, k));
      delete proto[k];
    }
    for (const [k, kind] of members) {
      if (k === 'constructor') {
        value(proto, k, ctor);
        continue;
      }
      const d = orig.get(k);
      if (d === undefined || (kind === 'get' ? typeof d.get : typeof d.value) !== 'function') throw new Error(full + ' has no ' + k);
      if (kind === 'get') defineProperty(proto, k, { get: getter(d.get, k), set: undefined, enumerable: false, configurable: true });
      else if (k === 'valueOf') value(proto, k, native(function () { throw new TypeError('Do not use ' + full + '.prototype.valueOf; use ' + full + '.prototype.compare for comparison.'); }, k, kind, false));
      else value(proto, k, method(d.value, k, kind));
    }
    tag(proto, full);
    ctors[name] = ctor;
  }

  const Temporal = {};
  for (const k of order) value(Temporal, k, ctors[k]);
  tag(Temporal, 'Temporal');
  value(Date.prototype, 'toTemporalInstant', method(impl.toTemporalInstant, 'toTemporalInstant', 0));
  value(g, 'Temporal', Temporal);
})
