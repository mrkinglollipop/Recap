/* Moment card: a player for play_moment's trimmed clip, with the transcript lines it covers. */
(function () {
  'use strict';
  var Card = window.RecapCard, h = Card.h;

  function clock(c, offset) {
    // Shown in the viewer's own time zone: the card runs on the owner's device.
    if (c.transcript_timing !== 'clock' || !c.started_at) return Card.offset(offset);
    var d = new Date(Date.parse(c.started_at) + offset);
    return isNaN(d) ? Card.offset(offset) : d.toLocaleTimeString([], { hour: 'numeric', minute: '2-digit' });
  }

  Card.onData = function (data, root) {
    var c = data.clip;
    if (!c) {
      root.appendChild(h('p', { class: 'empty', text: data.reason === 'no-audio'
        ? 'There is no audio for this moment.' : 'This audio cannot be played right now.' }));
      return;
    }
    root.appendChild(h('div', { class: 'head' },
      h('div', {}, h('h1', { text: c.title || 'Conversation' }),
        h('div', { class: 'sub', text: clock(c, c.start_ms) + ' · ' + Card.offset(c.duration_ms) })),
      Card.openLink(c.open_url, 'Open in Recap')));
    var player = h('audio', { class: 'player', controls: 'controls', preload: 'metadata' });
    var fallback = null;
    player.addEventListener('error', function () {
      Card.status('It would not play here.');
      if (fallback) return;
      fallback = Card.openLink(c.play_url, 'Play it in your browser');
      if (fallback) player.parentNode.insertBefore(fallback, player.nextSibling);
    });
    player.src = c.play_url;
    root.appendChild(player);
    var lines = c.lines || [];
    if (lines.length) {
      var list = h('div', { class: 'card' });
      lines.forEach(function (line) {
        list.appendChild(h('div', { class: 'line' }, h('span', { class: 't', text: clock(c, line.start_ms) }),
          h('span', {}, line.speaker ? h('span', { class: 'who', text: line.speaker }) : null, line.text || '')));
      });
      root.appendChild(list);
    }
    root.appendChild(h('p', { class: 'small muted', text: 'The link works for 24 hours.' }));
  };
})();
