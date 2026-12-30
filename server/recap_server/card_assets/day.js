/* Day card: the conversations and the commitments due on one UTC day, from get_day's structured output. */
(function () {
  'use strict';
  var Card = window.RecapCard, h = Card.h;

  Card.onData = function (data, root) {
    var conversations = data.conversations || [], followUps = data.follow_ups || [];
    root.appendChild(h('div', { class: 'head' },
      h('div', {}, h('h1', { text: Card.dateLabel(data.date) }),
        h('div', { class: 'sub', text: conversations.length + (conversations.length === 1 ? ' conversation' : ' conversations') +
          ' · ' + followUps.length + (followUps.length === 1 ? ' commitment due' : ' commitments due') })),
      Card.openLink(data.open_url, 'Open day')));
    if (!conversations.length && !followUps.length) {
      root.appendChild(h('p', { class: 'empty', text: 'Nothing recorded on this day.' }));
      return;
    }
    if (conversations.length) {
      root.appendChild(h('h2', { text: 'Conversations' }));
      conversations.forEach(function (c) { root.appendChild(conversation(c)); });
    }
    if (followUps.length) {
      // Key details: commitments are what someone said they would do, without an open or done state.
      root.appendChild(h('h2', { text: 'Commitments due' }));
      followUps.forEach(function (f) {
        root.appendChild(h('div', { class: 'card' },
          h('div', { class: 'row' }, h('span', { text: f.text })),
          h('div', { class: 'row small muted' }, h('span', { text: f.owner || '' }),
            Card.openLink(f.open_url, 'Open'))));
      });
    }
    root.appendChild(h('p', { class: 'small muted', text: 'Times are UTC.' }));
  };

  function conversation(c) {
    var body = h('div', { hidden: 'hidden' }), button;
    var range = Card.time(c.started_at) + (c.ended_at ? ' – ' + Card.time(c.ended_at) : '');
    button = h('button', { class: 'link', type: 'button', 'aria-expanded': 'false', text: 'Show summary', on: { click: function () {
      var open = body.hasAttribute('hidden');
      if (open) body.removeAttribute('hidden'); else body.setAttribute('hidden', 'hidden');
      button.setAttribute('aria-expanded', String(open));
      button.textContent = open ? 'Hide summary' : 'Show summary';
    } } });
    body.appendChild(Card.sections(c.summary_sections));
    return h('div', { class: 'card' },
      h('div', { class: 'row' }, h('h3', { text: c.title || 'Untitled' }), h('span', { class: 'small muted', text: range })),
      c.gist ? h('p', { text: c.gist }) : null,
      h('div', { class: 'row' }, button, Card.openLink(c.open_url, 'Open')),
      body);
  }
})();
