(function (window, document, navigator) {
  "use strict";

  var MAX_MESSAGE_CHARS = 1024;
  var MAX_URL_CHARS = 2048;
  var MAX_STACK_LINES = 50;
  var MAX_STACK_LINE_CHARS = 512;
  var MAX_CONTEXT_KEYS = 50;
  var MAX_CONTEXT_LIST_ITEMS = 50;
  var MAX_CONTEXT_DEPTH = 4;
  var MAX_CONTEXT_VALUE_CHARS = 1024;
  var MAX_BODY_CHARS = 60000;
  var MAX_EVENTS_PER_PAGE = 25;
  var DEDUP_WINDOW_MS = 1000;
  var MAX_RECENT_SIGNATURES = 50;
  var KNOWN_PAYLOAD_KEYS = [
    "type",
    "name",
    "message",
    "stack",
    "source",
    "line",
    "col",
    "event_id",
    "url",
    "referrer",
    "viewport",
    "language",
    "timezone",
    "timestamp",
    "context",
    "user",
    "session",
    "release"
  ];

  var state = {
    endpoint: null,
    context: null,
    release: null,
    installed: false,
    sentCount: 0,
    recent: {}
  };

  function init(opts) {
    try {
      opts = opts || {};
      state.endpoint = opts.endpoint || state.endpoint;
      state.context = opts.context || state.context;
      state.release = opts.release || state.release;

      if (!state.installed && window && window.addEventListener) {
        window.addEventListener("error", handleError);
        window.addEventListener("unhandledrejection", handleRejection);
        state.installed = true;
      }
    } catch (_error) {
    }
  }

  function capture(errorOrPayload, extraContext) {
    try {
      send(buildPayload(errorOrPayload || {}, extraContext));
    } catch (_error) {
    }
  }

  function handleError(event) {
    try {
      capture({
        type: "error",
        name: event.error && event.error.name,
        message: event.message,
        stack: event.error && event.error.stack,
        source: event.filename,
        line: event.lineno,
        col: event.colno
      });
    } catch (_error) {
    }
  }

  function handleRejection(event) {
    try {
      var reason = event.reason || {};

      capture({
        type: "unhandledrejection",
        name: reason.name,
        message: reason.message || String(reason),
        stack: reason.stack
      });
    } catch (_error) {
    }
  }

  function isErrorObject(value) {
    if (!value || typeof value !== "object") {
      return false;
    }

    if (value instanceof Error) {
      return true;
    }

    return Boolean(value.name && value.message && value.stack);
  }

  function buildPayload(errorOrPayload, extraContext) {
    var payload = {};

    if (isErrorObject(errorOrPayload)) {
      payload.type = "error";
      payload.name = errorOrPayload.name;
      payload.message = errorOrPayload.message || errorOrPayload.name || "Error";
      payload.stack = errorOrPayload.stack;
    } else {
      copyKnownPayloadFields(errorOrPayload, payload);
      payload.type = payload.type || "manual";
      payload.message = payload.message || String(errorOrPayload);
    }

    payload.event_id = uuid();
    payload.url = stripUrl(window.location && window.location.href);
    payload.referrer = stripUrl(document && document.referrer);
    payload.viewport = browserViewport();
    payload.language = navigator && navigator.language;
    payload.timezone = browserTimezone();
    payload.timestamp = new Date().toISOString();

    if (!payload.release && state.release) {
      payload.release = state.release;
    }

    var mergedContext = {};
    var hasContext = false;
    var configuredContext = context();

    if (configuredContext && typeof configuredContext === "object") {
      Object.assign(mergedContext, configuredContext);
      hasContext = true;
    }

    if (payload.context && typeof payload.context === "object") {
      Object.assign(mergedContext, payload.context);
      hasContext = true;
    }

    if (extraContext && typeof extraContext === "object") {
      Object.assign(mergedContext, extraContext);
      hasContext = true;
    }

    if (hasContext) {
      payload.context = mergedContext;
    }

    return payload;
  }

  function browserViewport() {
    if (window && typeof window.innerWidth === "number" && typeof window.innerHeight === "number") {
      return window.innerWidth + "x" + window.innerHeight;
    }
    return undefined;
  }

  function browserTimezone() {
    try {
      return Intl && Intl.DateTimeFormat && Intl.DateTimeFormat().resolvedOptions().timeZone;
    } catch (_error) {
      return undefined;
    }
  }

  function shouldThrottle(payload) {
    if (state.sentCount >= MAX_EVENTS_PER_PAGE) {
      return true;
    }

    var now = Date.now();
    var signature = [
      payload.type || "",
      payload.message || "",
      payload.source || "",
      payload.line || "",
      payload.col || ""
    ].join("|");

    var previous = state.recent[signature];
    if (previous && now - previous < DEDUP_WINDOW_MS) {
      return true;
    }

    var keys = Object.keys(state.recent);
    if (keys.length >= MAX_RECENT_SIGNATURES) {
      state.recent = {};
    }

    state.recent[signature] = now;
    state.sentCount += 1;
    return false;
  }

  function send(payload) {
    try {
      if (!state.endpoint || shouldThrottle(payload)) {
        return;
      }

      var url = state.endpoint.replace(/\/$/, "") + "/report";
      var safePayload = truncatePayload(payload, 0, []);
      var body = stringifyPayload(safePayload);
      var blob = body && new Blob([body], { type: "application/json" });

      if (!blob) {
        return;
      }

      if (blob.size > MAX_BODY_CHARS) {
        safePayload.context = { truncated: true };
        body = stringifyPayload(truncatePayload(safePayload, 0, []));
        blob = body && new Blob([body], { type: "application/json" });
      }

      if (!blob) {
        return;
      }

      if (blob.size > MAX_BODY_CHARS) {
        safePayload = minimalPayload(safePayload);
        body = stringifyPayload(safePayload);
        blob = body && new Blob([body], { type: "application/json" });
      }

      if (!blob || blob.size > MAX_BODY_CHARS) {
        return;
      }

      if (navigator && navigator.sendBeacon && navigator.sendBeacon(url, blob)) {
        return;
      }

      if (window.fetch) {
        window.fetch(url, {
          method: "POST",
          body: blob,
          headers: { "content-type": "application/json" },
          keepalive: true,
          credentials: "same-origin"
        }).catch(function (_error) {});
      }
    } catch (_error) {
    }
  }

  function context() {
    if (typeof state.context === "function") {
      return state.context();
    }

    return state.context;
  }

  function truncatePayload(payload, depth, seen) {
    var output = {};
    copyKnownPayloadFields(payload, output);

    output.type = truncateText(output.type, MAX_CONTEXT_VALUE_CHARS);
    output.name = truncateText(output.name, MAX_CONTEXT_VALUE_CHARS);
    output.message = truncateText(output.message, MAX_MESSAGE_CHARS);
    output.event_id = truncateText(output.event_id, MAX_CONTEXT_VALUE_CHARS);
    output.url = truncateText(stripUrl(output.url), MAX_URL_CHARS);
    output.referrer = truncateText(stripUrl(output.referrer), MAX_URL_CHARS);
    output.viewport = truncateText(output.viewport, 64);
    output.language = truncateText(output.language, 64);
    output.timezone = truncateText(output.timezone, 128);
    output.source = truncateText(stripUrl(output.source), MAX_URL_CHARS);
    output.line = truncateScalar(output.line);
    output.col = truncateScalar(output.col);
    output.timestamp = truncateText(output.timestamp, MAX_CONTEXT_VALUE_CHARS);
    output.stack = truncateStack(output.stack);
    output.release = truncateValue(output.release, depth + 1, seen);

    if (output.context) {
      output.context = truncateValue(output.context, depth + 1, seen);
    }

    if (output.user) {
      output.user = truncateValue(output.user, depth + 1, seen);
    }

    if (output.session) {
      output.session = truncateValue(output.session, depth + 1, seen);
    }

    return output;
  }

  function truncateValue(value, depth, seen) {
    if (depth >= MAX_CONTEXT_DEPTH) {
      return "[TRUNCATED]";
    }

    if (typeof value === "string") {
      return truncateString(value, MAX_CONTEXT_VALUE_CHARS);
    }

    if (value && typeof value === "object") {
      if (seen.indexOf(value) !== -1) {
        return "[CIRCULAR]";
      }

      seen.push(value);
    }

    if (Array.isArray(value)) {
      var list = value.slice(0, MAX_CONTEXT_LIST_ITEMS).map(function (item) {
        return truncateValue(item, depth + 1, seen);
      });
      seen.pop();
      return list;
    }

    if (value && typeof value === "object") {
      var result = {};
      Object.keys(value).slice(0, MAX_CONTEXT_KEYS).forEach(function (key) {
        result[key] = truncateValue(value[key], depth + 1, seen);
      });
      seen.pop();
      return result;
    }

    return value;
  }

  function truncateScalar(value) {
    if (value === null || value === undefined) {
      return value;
    }

    if (typeof value === "number" || typeof value === "boolean") {
      return value;
    }

    return truncateString(String(value), MAX_CONTEXT_VALUE_CHARS);
  }

  function truncateStack(stack) {
    if (typeof stack !== "string") {
      return truncateText(stack, MAX_STACK_LINE_CHARS);
    }

    return stack.split(/\r\n|\n|\r/).slice(0, MAX_STACK_LINES).map(function (line) {
      return truncateString(line, MAX_STACK_LINE_CHARS);
    }).join("\n");
  }

  function truncateString(value, max) {
    if (typeof value !== "string") {
      return value;
    }

    return value.slice(0, max);
  }

  function truncateText(value, max) {
    if (value === null || value === undefined) {
      return value;
    }

    return truncateString(String(value), max);
  }

  function stripUrl(value) {
    if (typeof value !== "string") {
      return value;
    }

    return value.split("#")[0].split("?")[0];
  }

  function stringifyPayload(payload) {
    try {
      return JSON.stringify(payload);
    } catch (_error) {
      return null;
    }
  }

  function minimalPayload(payload) {
    return {
      type: payload.type,
      message: payload.message,
      event_id: payload.event_id,
      url: payload.url,
      timestamp: payload.timestamp,
      context: { truncated: true }
    };
  }

  function copyKnownPayloadFields(source, target) {
    if (!source || typeof source !== "object") {
      return;
    }

    KNOWN_PAYLOAD_KEYS.forEach(function (key) {
      if (Object.prototype.hasOwnProperty.call(source, key)) {
        target[key] = source[key];
      }
    });
  }

  function uuid() {
    if (window.crypto && window.crypto.randomUUID) {
      return window.crypto.randomUUID();
    }

    return "evt_" + Math.random().toString(16).slice(2) + Date.now().toString(16);
  }

  function autoInit() {
    try {
      var meta = document && document.querySelector('meta[name="goodissues-reporter"]');
      if (!meta) {
        return;
      }

      var raw = meta.getAttribute("content");
      if (!raw) {
        return;
      }

      var config = JSON.parse(raw);
      if (config && config.endpoint) {
        init(config);
      }
    } catch (_error) {
    }
  }

  window.GoodIssuesReporter = window.GoodIssuesReporter || {};
  window.GoodIssuesReporter.init = init;
  window.GoodIssuesReporter.capture = capture;
  window.GoodIssuesReporter._api = {
    init: init,
    capture: capture
  };

  autoInit();
})(window, document, navigator);
