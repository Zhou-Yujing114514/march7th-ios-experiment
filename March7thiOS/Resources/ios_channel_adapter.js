/*
 * iOS WKWebView channel adapter for March7thAssistant bridge.js
 *
 * Android bridge.js calls `window.m7frameChannel.postMessage(payload)` where
 * payload is either a JSON string or an RGBA ArrayBuffer. WKWebView's
 * WKScriptMessageHandler only accepts JSON-compatible objects (no ArrayBuffer),
 * so this adapter:
 *   1. Maps window.m7frameChannel -> window.webkit.messageHandlers.m7frameChannel
 *   2. Parses JSON strings into objects before forwarding
 *   3. Drops ArrayBuffer frames; Swift always requests JPEG dataUrl frames
 *      via window.m7cloud.captureFrame(reqId, 'jpeg', quality, crop, false)
 *
 * Inject as a WKUserScript at .atDocumentStart, forMainFrameOnly = true,
 * BEFORE bridge.js.
 */
(function () {
  'use strict';

  var handlers = window.webkit && window.webkit.messageHandlers;
  var nativeChannel = handlers && handlers.m7frameChannel;
  if (!nativeChannel || typeof nativeChannel.postMessage !== 'function') {
    return;
  }

  window.m7frameChannel = {
    postMessage: function (payload) {
      if (typeof payload === 'string') {
        try {
          nativeChannel.postMessage(JSON.parse(payload));
        } catch (e) {
          // Ignore malformed JSON payloads.
        }
        return;
      }
      if (payload && typeof payload === 'object' &&
          typeof ArrayBuffer !== 'undefined' &&
          !(payload instanceof ArrayBuffer) &&
          !ArrayBuffer.isView(payload)) {
        try {
          nativeChannel.postMessage(payload);
        } catch (e) {
          // Ignore non-serializable payloads.
        }
      }
    }
  };
})();
