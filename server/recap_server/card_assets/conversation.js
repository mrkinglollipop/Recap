/* Conversation card: recap, commitments and (loaded on demand) transcript, from get_conversation's output. */
(function () {
  'use strict';
  var Card = window.RecapCard, h = Card.h, tab = 'summary', query = '', loading = false, failed = '';

  Card.onData = function (data, root) {
    var c = data.conversation;
    if (!c) { root.appendChild(h('p', { class: 'empty', text: 'That conversation is not in your Recap mirror.' })); return; }
    var minutes = c.ended_at && c.started_at ? Math.max(1, Math.round((Date.parse(c.ended_at) - Date.parse(c.started_at)) / 60000)) : null;
    var when = new Date(c.started_at);
    root.appendChild(h('div', { class: 'head' },
      h('div', {}, h('h1', { text: c.title || 'Untitled' }),
        h('div', { class: 'sub', text: (isNaN(when) ? '' : when.toLocaleDateString([], { month: 'short', day: 'numeric', year: 'numeric', timeZone: 'UTC' }) + ' · ') +
          Card.time(c.started_at) + (minutes ? ' · ' + minutes + ' min' : '') + ' UTC' })),
      Card.openLink(c.open_url, 'Open in Recap')));
    if (c.gist) root.appendChild(h('p', { text: c.gist }));
    var chips = h('div', { class: 'chips' });
    (c.people || []).forEach(function (p) { chips.appendChild(h('span', { class: 'chip', text: p.name })); });
    (c.topics || []).forEach(function (t) { chips.appendChild(h('span', { class: 'chip', text: '# ' + t.name })); });
    if (chips.children.length) root.appendChild(chips);

    var tabs = h('div', { class: 'tabs', role: 'tablist' }), panel = h('div');
    [['summary', 'Summary'], ['followups', 'Commitments' + ((c.follow_ups || []).length ? ' (' + c.follow_ups.length + ')' : '')], ['transcript', 'Transcript']]
      .forEach(function (t) {
        tabs.appendChild(h('button', { class: 'tab', type: 'button', role: 'tab', 'data-tab': t[0], 'aria-selected': String(t[0] === tab), text: t[1],
          on: { click: function () { tab = t[0]; mark(); draw(); } } }));
      });
    function mark() { Array.prototype.forEach.call(tabs.children, function (b) { b.setAttribute('aria-selected', String(b.getAttribute('data-tab') === tab)); }); }
    root.appendChild(tabs);
    root.appendChild(panel);

    function draw() {
      panel.textContent = '';
      if (tab === 'summary') panel.appendChild(Card.sections(c.summary_sections));
      else if (tab === 'followups') followUps(panel, c);
      else transcript(panel, c, draw);
    }
    draw();
    root.appendChild(h('p', { class: 'small muted', text: 'Times are UTC.' }));
  };

  function followUps(panel, c) {
    var items = c.follow_ups || [];
    if (!items.length) { panel.appendChild(h('p', { class: 'muted', text: 'No commitments.' })); return; }
    items.forEach(function (f) {
      panel.appendChild(h('div', { class: 'card' },
        // Key details: what someone said they would do, without an open or done state.
        h('div', { class: 'row' }, h('span', { text: f.text })),
        h('div', { class: 'row small muted' },
          h('span', { text: [f.owner, f.due ? 'due ' + f.due.slice(0, 10) : null].filter(Boolean).join(' · ') }),
          Card.openLink(f.open_url, 'Open'))));
    });
  }

  function transcript(panel, c, redraw) {
    if (!c.lines) {
      // get_conversation was called without the transcript; ask the host to call it again with it.
      panel.appendChild(h('button', { class: 'tab', type: 'button', text: loading ? 'Loading…' : 'Load transcript', on: { click: function () {
        if (loading) return;
        loading = true; failed = ''; redraw();
        Card.request('tools/call', { name: 'get_conversation', arguments: { id: c.id, include_transcript: true } }).then(function (result) {
          var data = Card.fromResult(result);
          if (data && data.conversation && data.conversation.lines) c.lines = data.conversation.lines; else failed = 'No transcript came back.';
        }).catch(function () { failed = 'Could not load the transcript.'; }).then(function () { loading = false; redraw(); });
      } } }));
      if (failed) panel.appendChild(h('p', { class: 'muted', text: failed }));
      return;
    }
    if (!c.lines.length) { panel.appendChild(h('p', { class: 'muted', text: 'No transcript.' })); return; }
    var list = h('div');
    panel.appendChild(h('input', { type: 'search', placeholder: 'Search this transcript', 'aria-label': 'Search this transcript', value: query,
      on: { input: function (event) { query = event.target.value; paint(); } } }));
    panel.appendChild(list);
    function paint() {
      list.textContent = '';
      var needle = query.trim().toLowerCase(), shown = 0;
      c.lines.forEach(function (line) {
        if (needle && (line.text || '').toLowerCase().indexOf(needle) < 0 && (line.speaker || '').toLowerCase().indexOf(needle) < 0) return;
        shown++;
        list.appendChild(h('div', { class: 'line' }, h('span', { class: 't', text: c.transcript_timing === 'none' ? '' : c.transcript_timing === 'clock' ? Card.time(new Date(Date.parse(c.started_at) + line.start_ms).toISOString()) : Card.offset(line.start_ms) }),
          h('span', {}, line.speaker ? h('span', { class: 'who', text: line.speaker }) : null, line.text || '')));
      });
      if (!shown) list.appendChild(h('p', { class: 'muted', text: 'No lines match.' }));
    }
    paint();
  }
})();
