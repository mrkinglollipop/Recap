/* Shared MCP Apps runtime. No external requests: this talks only to the host over postMessage. */
(function () {
  'use strict';
  var nextId = 1, pending = {}, root = document.getElementById('app');
  var Card = window.RecapCard = { onData: null, lastData: null };

  function send(message) { window.parent.postMessage(message, '*'); }
  function request(method, params) {
    return new Promise(function (resolve, reject) {
      var id = nextId++;
      pending[id] = { resolve: resolve, reject: reject };
      send({ jsonrpc: '2.0', id: id, method: method, params: params || {} });
    });
  }
  function notify(method, params) { send({ jsonrpc: '2.0', method: method, params: params || {} }); }
  Card.request = request;

  // DOM builder: text goes in as text nodes only, never as HTML.
  function h(tag, attrs) {
    var el = document.createElement(tag);
    for (var k in (attrs || {})) {
      if (k === 'text') el.textContent = attrs[k];
      else if (k === 'on') { for (var ev in attrs.on) el.addEventListener(ev, attrs.on[ev]); }
      else if (attrs[k] !== null && attrs[k] !== undefined && attrs[k] !== false) el.setAttribute(k, attrs[k]);
    }
    for (var i = 2; i < arguments.length; i++) {
      var child = arguments[i];
      if (child === null || child === undefined || child === false) continue;
      el.appendChild(typeof child === 'string' ? document.createTextNode(child) : child);
    }
    return el;
  }
  Card.h = h;

  function status(text) {
    var el = document.getElementById('status');
    if (el) el.textContent = text || '';
  }
  Card.status = status;

  // The phone link. The host opens it; if the host refuses a custom scheme, show the address instead.
  Card.openLink = function (url, label) {
    if (!url) return null;
    return h('a', { class: 'open', href: url, text: label || 'Open in Recap', on: { click: function (event) {
      event.preventDefault();
      request('ui/open-link', { url: url }).catch(function () {
        status('Could not open it from here. Open this on your iPhone: ' + url);
      });
    } } });
  };

  Card.time = function (iso) {
    if (!iso) return '';
    var d = new Date(iso);
    return isNaN(d) ? String(iso) : d.toLocaleTimeString([], { hour: 'numeric', minute: '2-digit', timeZone: 'UTC' });
  };
  Card.dateLabel = function (day) {
    var d = new Date(day + 'T00:00:00Z');
    return isNaN(d) ? String(day) : d.toLocaleDateString([], { weekday: 'long', month: 'long', day: 'numeric', year: 'numeric', timeZone: 'UTC' });
  };
  Card.offset = function (ms) {
    var s = Math.max(0, Math.floor((ms || 0) / 1000)), m = Math.floor(s / 60);
    return m + ':' + String(s % 60).padStart(2, '0');
  };

  // Summary sections are phone-supplied JSON: a list of {heading, body}, an object, or plain text.
  function value(v) {
    if (v === null || v === undefined) return h('p', { class: 'muted', text: '(none)' });
    if (Array.isArray(v)) {
      var ul = h('ul');
      v.forEach(function (item) { var li = h('li'); li.appendChild(value(item)); ul.appendChild(li); });
      return ul;
    }
    if (typeof v === 'object') {
      var dl = h('dl');
      Object.keys(v).forEach(function (k) { dl.appendChild(h('dt', { text: k })); var dd = h('dd'); dd.appendChild(value(v[k])); dl.appendChild(dd); });
      return dl;
    }
    return h('p', { text: String(v) });
  }
  Card.sections = function (sections) {
    var box = h('div');
    if (sections === null || sections === undefined || (Array.isArray(sections) && !sections.length)) {
      box.appendChild(h('p', { class: 'muted', text: 'No summary.' }));
      return box;
    }
    var list = Array.isArray(sections) ? sections : Object.keys(sections).map(function (k) { return { heading: k, body: sections[k] }; });
    list.forEach(function (s) {
      if (s && typeof s === 'object' && !Array.isArray(s) && (s.heading || s.title) !== undefined) {
        box.appendChild(h('h3', { text: String(s.heading || s.title) }));
        var body = s.body !== undefined ? s.body : (s.text !== undefined ? s.text : s.items);
        if (body !== undefined) box.appendChild(value(body));
      } else {
        box.appendChild(value(s));
      }
    });
    return box;
  };

  Card.statusBadge = function (s) { return h('span', { class: 'badge' + (s === 'done' ? ' done' : ''), text: s || 'open' }); };

  Card.setData = function (data) {
    Card.lastData = data;
    root.textContent = '';
    try { Card.onData(data, root); }
    catch (error) { root.appendChild(h('p', { class: 'muted', text: 'Could not show this result.' })); }
    root.appendChild(h('p', { class: 'status', id: 'status', text: '' }));
  };

  // A tool result: structuredContent is the structured read; text content carries the same JSON as a fallback.
  Card.fromResult = function (result) {
    if (!result) return null;
    if (result.structuredContent) return result.structuredContent;
    var text = (result.content || []).filter(function (c) { return c.type === 'text'; })[0];
    if (text) { try { return JSON.parse(text.text); } catch (e) { return null; } }
    return null;
  };

  function applyContext(context) {
    if (!context) return;
    if (context.theme) document.documentElement.setAttribute('data-theme', context.theme);
    var vars = context.styles && context.styles.variables;
    if (vars) Object.keys(vars).forEach(function (k) { if (vars[k]) document.documentElement.style.setProperty(k, vars[k]); });
    var fonts = context.styles && context.styles.css && context.styles.css.fonts;
    if (fonts) { var style = document.createElement('style'); style.textContent = fonts; document.head.appendChild(style); }
  }

  window.addEventListener('message', function (event) {
    if (event.source !== window.parent) return;
    var m = event.data;
    if (!m || m.jsonrpc !== '2.0') return;
    if (m.method === undefined && m.id !== undefined) {
      var p = pending[m.id];
      if (!p) return;
      delete pending[m.id];
      if (m.error) p.reject(new Error(m.error.message || 'Request failed')); else p.resolve(m.result);
    } else if (m.method === 'ui/notifications/tool-result') {
      var data = Card.fromResult(m.params);
      if (data) Card.setData(data); else root.textContent = 'Nothing to show.';
    } else if (m.method === 'ui/notifications/host-context-changed') {
      applyContext(m.params);
    } else if (m.method === 'ui/notifications/tool-cancelled') {
      root.textContent = 'This was cancelled.';
    } else if (m.id !== undefined && m.method) {
      send({ jsonrpc: '2.0', id: m.id, result: {} });  // ping, ui/resource-teardown
    }
  });

  if (window.ResizeObserver) {
    new ResizeObserver(function () {
      notify('ui/notifications/size-changed', { width: Math.ceil(document.documentElement.scrollWidth), height: Math.ceil(document.documentElement.scrollHeight) });
    }).observe(document.body);
  }

  root.textContent = 'Loading…';
  request('ui/initialize', {
    appInfo: { name: document.title || 'Recap', version: '1.0.0' },
    appCapabilities: { availableDisplayModes: ['inline'] },
    protocolVersion: '2026-01-26'
  }).then(function (result) {
    applyContext(result && result.hostContext);
    notify('ui/notifications/initialized');
  }).catch(function () { notify('ui/notifications/initialized'); });
})();
