// node --test tests/instagram-filter.test.js
const test = require('node:test');
const assert = require('node:assert');
const { decide, css, reelID, place } = require('../Armstrong-Smart-Hub-App/Features/Brick/InstagramFilter.js.txt');

const on = { reels: true, explore: true, suggested: true, feed: false };
const off = { reels: false, explore: false, suggested: false, feed: false };
const go = (path, { o = on, from = null, tried = [], search = '', signedIn = true } = {}) => decide(path, search, o, from, tried, signedIn);

test('the Reels feed goes home', () => {
  for (const p of ['/reels/', '/reels', '/reels/audio/123456789/']) assert.equal(go(p).to, '/', p);
});
test('a profile loses its Reels tab, not the profile', () => {
  assert.equal(go('/nasa/reels/').to, '/nasa/');
  assert.equal(go('/nasa/').to, null);
});
test('one reel opens as a post, and stays locked if Instagram sends it back', () => {
  for (const p of ['/reel/DAbc_12-x/', '/reels/DAbc_12-x/', '/nasa/reel/DAbc_12-x/']) assert.equal(go(p).to, '/p/DAbc_12-x/', p);
  assert.deepEqual(go('/reel/DAbc_12-x/', { tried: ['DAbc_12-x'] }), { to: null, lock: true });
});
test('the next reel goes back to the first', () => {
  assert.equal(go('/reels/SECOND1/', { from: '/reels/FIRST11/', tried: ['FIRST11', 'SECOND1'] }).to, '/reels/FIRST11/');
});
test('home becomes the Following feed once, only when signed in', () => {
  assert.equal(go('/').to, '/?variant=following');
  assert.equal(go('/', { search: '?variant=following' }).to, null);
  assert.equal(go('/', { signedIn: false }).to, null);
  assert.equal(go('/', { o: { ...on, feed: true } }).to, null);
});
test('messages, stories, posts, login and search are left alone', () => {
  for (const p of ['/direct/inbox/', '/direct/t/123456/', '/stories/nasa/123456/', '/p/DAbc_12-x/', '/accounts/login/', '/explore/']) {
    assert.deepEqual(go(p), { to: null, lock: false }, p);
  }
  assert.ok(!css('/direct/t/1/', on).includes('/reel/'));
});
test('styles follow the page', () => {
  assert.match(css('/nasa/', on), /a:has\(svg\[aria-label="Video"\]\)/);
  assert.ok(!css('/direct/inbox/', on).includes('aria-label'));
  assert.match(css('/', on), /article:has/);
  assert.doesNotMatch(css('/p/DAbc_12-x/', on), /article/);
  assert.match(css('/explore/', on), /main a\[href\*="\/p\/"\]/);
  assert.match(css('/', { ...off, feed: true }), /main article/);
});
test('each address lights the right tab', () => {
  const at = { '/': 'home', '/explore/': 'search', '/explore/search/': 'search', '/direct/inbox/': 'messages', '/me.1/': 'profile',
    '/me.1/saved/': 'profile', '/nasa/': '', '/p/DAbc_12-x/': '', '/direct/t/123/': 'full', '/stories/nasa/1/': 'full', '/accounts/login/': 'full' };
  for (const [p, tab] of Object.entries(at)) assert.equal(place(p, 'me.1'), tab, p);
  assert.equal(place('/nasa/', null), '');
});
test('everything off changes nothing', () => {
  for (const p of ['/', '/reels/', '/reel/DAbc_12-x/', '/explore/']) {
    assert.equal(go(p, { o: off }).to, null);
    assert.equal(css(p, off), '');
  }
  assert.equal(reelID('/reels/'), null);
});
