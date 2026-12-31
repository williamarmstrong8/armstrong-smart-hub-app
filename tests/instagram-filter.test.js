// node --test tests/instagram-filter.test.js
const test = require('node:test');
const assert = require('node:assert');
const { decide, css, reelID, place, merge, post, social } = require('../Armstrong-Smart-Hub-App/Features/Brick/InstagramFilter.js.txt');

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
  assert.doesNotMatch(css('/p/DAbc_12-x/', on), /article/);
  assert.match(css('/explore/', on), /main a\[href\*="\/p\/"\]/);
  assert.match(css('/', { ...off, feed: true }), /main article/);
  assert.ok(!css('/direct/t/1/', on).includes('overflow-y'));
});
test('a reel in the feed keeps a size, so the feed goes on loading', () => {
  assert.match(css('/', on), /article\[data-hub-reel\]\{height:1px/);
  assert.doesNotMatch(css('/', on), /article[^{}]*\{display:none/);
});
test('the search page says what it is for, and has no spinner', () => {
  assert.match(css('/explore/', on), /Search for people/);
  assert.match(css('/explore/', on), /progressbar[^{]*\{display:none/);
  assert.doesNotMatch(css('/explore/', { ...on, explore: false }), /Search for people/);
});
test('making a post uses the plain home page, without its feed', () => {
  assert.equal(decide('/', '', on, null, [], true, true).to, null);
  assert.match(css('/', on, true), /main article\{display:none/);
});
test('people you follow come first, best match first, nobody twice', () => {
  const mine = { users: [{ username: 'zed_mayan', full_name: 'Zed' }, { username: 'maya', full_name: 'Maya O' }] };
  const all = { users: [{ user: { username: 'mayafamous', is_verified: true } }, { user: { username: 'maya' } },
    { user: { username: 'mayapal', friendship_status: { following: true } } }] };
  assert.deepEqual(merge(mine, all, 'may').map((u) => u.username), ['maya', 'mayapal', 'zed_mayan', 'mayafamous']);
  assert.deepEqual(merge(null, all, 'may').map((u) => u.following), [true, false, false]);
  assert.deepEqual(merge(null, null, 'x'), []);
});
test('lines about who liked or reposted are found, and nothing else', () => {
  for (const x of ['Liked by ana.b and others', 'ana.b reposted', 'ana and 3 others reposted', 'Reposted by ana']) assert.ok(social.test(x), x);
  for (const x of ['1,204 likes', 'I reposted this because it is good', 'Repost', 'ana.b', 'View all 12 comments']) assert.ok(!social.test(x), x);
});
test('a post keeps its long number, and all its pictures', () => {
  const x = post({ id: '3141592653589793238_42', code: 'DAbc', user: { username: 'ana' }, like_count: 3, original_width: 4, original_height: 5,
    carousel_media: [{ image_versions2: { candidates: [{ url: 'a' }] } }, { video_versions: [{ url: 'v' }] }] });
  assert.equal(x.id, '3141592653589793238');
  assert.deepEqual(x.media.map((m) => m.image || m.video), ['a', 'v']);
  assert.equal(post({ like_and_view_counts_disabled: true, like_count: 3 }).likes, null);
});
test('Home makes room for the app header, and the inbox loses its back button', () => {
  assert.match(css('/', { ...on, header: 48 }), /padding-top:48px/);
  assert.doesNotMatch(css('/nasa/', { ...on, header: 48 }), /padding-top/);
  assert.match(css('/direct/inbox/', on), /data-hub-back/);
  assert.doesNotMatch(css('/direct/t/1/', on), /data-hub-back/);
});
test('each address lights the right tab', () => {
  const at = { '/': 'home', '/explore/': 'search', '/explore/search/': 'search', '/direct/inbox/': 'messages', '/me.1/': 'profile',
    '/me.1/saved/': 'profile', '/nasa/': '', '/p/DAbc_12-x/': '', '/direct/t/123/': 'full', '/stories/nasa/1/': 'full', '/accounts/login/': 'full', '/p/DAbc_12-x/comments/': 'full' };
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
