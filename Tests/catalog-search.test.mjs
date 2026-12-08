import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import test from 'node:test';
import { runInNewContext } from 'node:vm';

const swift = readFileSync(new URL('../App/ContentView.swift', import.meta.url), 'utf8');
const script = () => swift.match(/static let script = #"""\r?\n([\s\S]*?)"""#/)[1];

function probe({ links = [], headings = [], pathname = '/search', readyState = 'complete',
                 status = 200, width = 820, height = 620, tabs = [],
                 window = { innerWidth: width, innerHeight: height } } = {}) {
    const location = new URL(pathname, 'https://music.yandex.ru');
    const document = {
        readyState,
        getElementById: id => ({ textContent: id }),
        querySelectorAll(selector) {
            if (selector.includes('href')) return links;
            if (selector === 'button[role="tab"]') return tabs;
            return headings.map(textContent => ({ textContent }));
        },
    };
    const performance = { getEntriesByType: () => [{ responseStatus: status }] };
    return JSON.parse(runInNewContext(script(), { window, document, location, performance, URL }));
}

// Mirrors the real hydrated Yandex Music search row (captured from the live
// page): a track link with a Meta_title__ span, an artist link with a
// Meta_artistCaption__ span, and a locale-specific aria-label prefix.
const result = (album, track, title, artists, {
    href = `/album/${album}/track/${track}`,
    label = `Трек ${title}`, hasRow = true, captions = true, schema = '', category = '',
} = {}) => ({
    getAttribute: (name) => name === 'href' ? href : label,
    querySelector: () => title ? { textContent: title } : null,
    closest: () => hasRow ? {
        closest: selector => selector === '[itemtype]'
            ? (schema ? { getAttribute: () => schema } : null)
            : (category ? { getAttribute: () => category } : null),
        querySelectorAll(selector) {
            if (selector.includes('Meta_artistCaption__')) {
                return captions ? artists.map(textContent => ({ textContent })) : [];
            }
            return artists.map(textContent => ({ textContent, getAttribute: () => `Artist ${textContent}` }));
        },
    } : null,
});

test('an explicit ancestor category can distinguish a speech container from a generic track row', () => {
    const { tracks } = probe({ links: [
        result(1, 1, 'Без номера', ['Автор'], { schema: 'https://schema.org/MusicRecording', category: 'Аудиокниги' }),
        result(2, 2, 'Разговор', ['Автор'], { category: 'Подкасты' }),
        result(3, 3, 'Лекция', ['Группа'], { category: 'Музыка' }),
        result(4, 4, 'Глава первая', ['Группа'], { category: 'Треки' }),
    ] });
    assert.deepEqual(tracks.map(track => track.catalogType),
        ['category:audiobook', 'category:podcast', 'category:music', undefined]);
});

test('recognised row types are optional and leave manual results intact', () => {
    const { tracks } = probe({ links: [
        result(1, 1, 'Глава 1', ['Narrator'], { schema: 'https://schema.org/Audiobook' }),
        result(2, 2, 'Episode 1', ['Host'], { schema: 'https://schema.org/PodcastEpisode' }),
        result(3, 3, 'Лекция', ['Band'], { schema: 'https://schema.org/MusicRecording' }),
        result(4, 4, 'Track', ['Band'], { schema: 'https://example.org/Audiobook' }),
    ] });
    assert.deepEqual(tracks.map(track => track.catalogType), ['audiobook', 'podcast', 'music', undefined]);
});

test('search page yields real title, artist and stable ids', () => {
    const { tracks } = probe({ links: [
        result(4846, 18860, 'Lose Yourself', ['Eminem']),
        result(6017186, 44856623, 'Cool Out', ['Imagine Dragons']),
    ] });
    assert.deepEqual(tracks, [
        { albumID: '4846', trackID: '18860', title: 'Lose Yourself', artist: 'Eminem' },
        { albumID: '6017186', trackID: '44856623', title: 'Cool Out', artist: 'Imagine Dragons' },
    ]);
});

test('a track entry is emitted once even if it appears twice', () => {
    const link = result(4846, 18860, 'Lose Yourself', ['Eminem']);
    const sample = probe({ links: [link, link] });
    assert.equal(sample.linkCount, 2);
    assert.equal(sample.tracks.length, 1);
});

test('a hydration gap has no empty-result marker', () => {
    const pending = probe({ readyState: 'interactive' });
    assert.equal(pending.readyState, 'interactive');
    assert.equal(pending.empty, false);
    assert.equal(pending.tracks.length, 0);
    assert.equal(probe({ headings: ['Ничего не нашли'] }).empty, true);
});

test('when Top has no tracks the public Tracks tab is activated once per page', () => {
    let clicks = 0;
    const tab = { textContent: 'Треки', getAttribute: () => 'false', click: () => clicks++ };
    const window = { innerWidth: 820, innerHeight: 620 };
    probe({ tabs: [tab], window });
    probe({ tabs: [tab], window });
    assert.equal(clicks, 1);
});

test('a dedication suffix in the label does not pollute the title', () => {
    const link = result(4846, 18860, 'Lose Yourself', ['Eminem'], { label: 'Трек Lose Yourself из фильма «8 миля»' });
    const { tracks } = probe({ links: [link] });
    assert.equal(tracks[0].title, 'Lose Yourself');
    assert.equal(tracks[0].artist, 'Eminem');
});

test('English labels and missing spans fall back to the aria-label', () => {
    const link = result(9, 15, '', ['Imagine Dragons'], { label: 'Track Cool Out ', captions: false });
    const { tracks } = probe({ links: [link] });
    assert.equal(tracks[0].title, 'Cool Out');
    assert.equal(tracks[0].artist, 'Imagine Dragons');
});

test('DOM text preserves punctuation and all row artists', () => {
    const link = result(1, 2, 'Rock & Roll', ['A "B"', 'C']);
    const { tracks } = probe({ links: [link] });
    assert.equal(tracks[0].title, 'Rock & Roll');
    assert.equal(tracks[0].artist, 'A "B", C');
});

test('adjacent rows cannot supply missing artists and offsite links are ignored', () => {
    const missing = result(1, 2, 'Missing artists', [], { hasRow: false });
    const unrelated = result(3, 4, 'Offsite', ['A'], { href: 'https://example.org/album/3/track/4' });
    const valid = result(5, 6, 'Valid', ['B']);
    const sample = probe({ links: [missing, unrelated, valid] });
    assert.equal(sample.linkCount, 2);
    assert.deepEqual(sample.tracks.map(row => row.trackID), ['6']);
});

test('reports viewport and HTTP status without sending page content', () => {
    const sample = probe({ status: 403, width: 700, height: 500 });
    assert.equal(sample.width, 700);
    assert.equal(sample.height, 500);
    assert.equal(sample.httpStatus, 403);
    assert.equal(sample.parserAvailable, true);
});
