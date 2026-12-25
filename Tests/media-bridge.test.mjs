import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import test from 'node:test';
import { runInNewContext } from 'node:vm';

const swift = readFileSync(new URL('../App/ContentView.swift', import.meta.url), 'utf8');
const bridge = swift.match(/private static let mediaProbe = #"""\r?\n([\s\S]*?)"""#/)[1];

test('Swift still owns a temporary WebKit ducking lease after removing app gain', () => {
    const webPlayer = swift.slice(swift.indexOf('final class OneMusicLoginTest:'), swift.indexOf('struct KaraokeDocument'));
    assert.match(webPlayer, /func reserveDuckingLease\(percent: Int\) -> Int/);
    assert.match(webPlayer, /func releaseDuckingLease\(_ lease: Int\)/);
    assert.match(webPlayer, /private var duckingSeed: String/);
    assert.match(webPlayer, /func ducking\(_ command: String, lease: Int\) async/);
    assert.doesNotMatch(webPlayer, /func setMusicGain\(/);
});

function player(pathname = '/iframe/album/123', playButtons = [], rowButtons = []) {
    let clock = 10000;
    let nextTimer = 0;
    const timers = new Map();
    const listeners = new Map();
    class MediaElement {
        listeners = new Map();
        addEventListener(name, callback) { this.listeners.set(name, callback); }
        play() { return Promise.resolve(); }
        emit(name) { this.listeners.get(name)?.({ target: this, isTrusted: true }); }
    }
    const media = {
        metadata: { title: 'Track A', artist: 'Test Artist', album: ' Test Album ' },
        playbackState: 'playing',
        setActionHandler() {},
        setPositionState() {},
    };
    const window = {};
    runInNewContext(bridge, {
        navigator: { mediaSession: media },
        document: {
            addEventListener: (name, callback) => listeners.set(name, callback),
            querySelector: () => null,
            querySelectorAll: selector => selector === 'button[class*="_iframe-play_"]' ? playButtons
                : selector === 'button[class*="_iframe-play-track_"]' ? rowButtons : [],
        },
        Date: { now: () => clock },
        setTimeout: (callback, ms) => {
            timers.set(++nextTimer, { callback, at: clock + ms });
            return nextTimer;
        },
        clearTimeout: id => timers.delete(id),
        HTMLMediaElement: MediaElement,
        getComputedStyle: () => ({ display: 'block', visibility: 'visible' }),
        location: { origin: 'https://music.yandex.ru', pathname },
        window,
    });
    return {
        media, run: window.__plusOneMediaProbe?.run, MediaElement,
        elapse: ms => {
            const end = clock + ms;
            while (timers.size) {
                const [id, timer] = [...timers].sort((a, b) => a[1].at - b[1].at)[0];
                if (timer.at > end) break;
                clock = timer.at;
                timers.delete(id);
                timer.callback();
            }
            clock = end;
        },
        send: (name, target, isTrusted = true) => listeners.get(name)({ target, isTrusted }),
    };
}

test('the old app gain cannot persist into a new page or bypass the ducking lease', () => {
    const { run, MediaElement, send, elapse } = player();
    const first = Object.assign(new MediaElement(), { volume: 1, paused: false });
    send('playing', first);
    run('music-gain', 35);
    assert.equal(first.volume, 1);
    assert.equal(run('duck-begin', [1, 15]).status, 'fading-down');
    elapse(350);
    assert.ok(Math.abs(first.volume - 0.15) < 1e-6);
    run('duck-end', 1);
    elapse(525);
    assert.equal(first.volume, 1);
});

for (const [base, percent, target] of [[1, 20, 0.2], [0.8, 20, 0.16], [1, 15, 0.15],
                                      [1, 10, 0.1], [1, 40, 0.4], [0.8, 40, 0.32], [0.5, 40, 0.2]]) {
    test(`ducking preserves baseline ${base} across repeated capture and restores it`, () => {
        const { run, MediaElement, send, elapse } = player();
        const element = Object.assign(new MediaElement(), { volume: base, paused: false, currentTime: 42 });
        send('playing', element);
        assert.equal(run('duck-begin', [1, percent]).status, 'fading-down');
        elapse(325);
        assert.ok(Math.abs(element.volume - target) < 1e-6);
        run('duck-begin', [1, 35]);
        elapse(1000);
        assert.ok(Math.abs(element.volume - target) < 1e-6);
        assert.equal(element.paused, false);
        assert.equal(element.currentTime, 42);
        assert.equal(run('duck-end', 1).status, 'fading-up');
        elapse(525);
        assert.ok(Math.abs(element.volume - base) < 1e-6);
        assert.equal(run('duck-report', 1).status, 'restored');
    });
}

test('a new turn owns the fade and a new playing element gets its own baseline', async () => {
    const { run, MediaElement, elapse } = player();
    const original = Object.assign(new MediaElement(), { volume: 0.5, paused: false });
    const replacement = Object.assign(new MediaElement(), { volume: 1, paused: false });
    await original.play();
    original.emit('playing');
    run('duck-begin', [1, 40]);
    elapse(350);
    run('duck-end', 1);
    elapse(150);
    run('duck-begin', [2, 40]);
    assert.equal(run('duck-end', 1).status, 'stale');
    elapse(350);
    assert.equal(original.volume, 0.2);
    await replacement.play();
    replacement.emit('playing');
    assert.equal(original.volume, 0.5);
    assert.equal(replacement.volume, 0.4);
    assert.equal(run('duck-report', 2).transfer, true);
    replacement.paused = true;
    run('duck-clear', 2);
    assert.equal(replacement.volume, 1);
    assert.equal(replacement.paused, true);
});

test('a source change becomes the baseline and survives cancellation', () => {
    const { run, MediaElement, send, elapse } = player();
    const element = Object.assign(new MediaElement(), { volume: 1, paused: false });
    send('playing', element);
    run('duck-begin', [1, 40]);
    elapse(400);
    element.volume = 0.5;
    elapse(450);
    assert.equal(element.volume, 0.2);
    assert.equal(run('duck-report', 1).sourceChanged, true);
    run('duck-clear', 1);
    assert.equal(element.volume, 0.5);
    assert.equal(element.paused, false);
});

test('an unsupported setter or a missing media element reports a safe fallback', () => {
    const { run, MediaElement, send, elapse } = player();
    assert.equal(run('duck-begin', [1, 40]).status, 'no-element');
    run('duck-clear', 1);
    const element = Object.assign(new MediaElement(), { paused: false });
    Object.defineProperty(element, 'volume', { get: () => 1, set: () => {} });
    send('playing', element);
    assert.equal(run('duck-begin', [2, 40]).status, 'unsupported');
    elapse(600);
    assert.equal(element.volume, 1);
    assert.equal(element.paused, false);
});

test('audio recovery requests Play only on the same paused element, not a running or ended track', () => {
    const { run, MediaElement, send, elapse } = player();
    const element = Object.assign(new MediaElement(), { volume: 1, paused: false, ended: false, currentTime: 18 });
    let starts = 0;
    element.play = () => { starts++; return Promise.resolve(); };
    send('playing', element);
    const active = run('voice-sample');
    assert.equal(run('voice-resume', [active.media, active.document, null]).requested, false);
    element.paused = true;
    elapse(350);
    send('pause', element);
    const paused = run('voice-sample');
    assert.equal(paused.pausedAt, active.at + 350);
    assert.equal(run('voice-resume', [active.media + 1, active.document, paused.pausedAt]).requested, false);
    assert.equal(run('voice-resume', [active.media, 'another-document', paused.pausedAt]).requested, false);
    assert.equal(run('voice-resume', [active.media, active.document, paused.pausedAt - 1]).requested, false);
    assert.equal(run('voice-resume', [active.media, active.document, paused.pausedAt]).requested, true);
    assert.equal(starts, 1);
    assert.equal(element.currentTime, 18);
    element.ended = true;
    assert.equal(run('voice-resume', [active.media, active.document, paused.pausedAt]).requested, false);
    assert.equal(starts, 1);
});

test('an invalid percentage never acquires the ducking lease', () => {
    const { run } = player();
    for (const percent of [0, 14, 42, 100]) assert.equal(run('duck-begin', [1, percent]).status, 'invalid-factor');
    assert.equal(run('duck-begin', [1, 20]).status, 'no-element');
});

test('P0: the voice ducking path never pauses, plays or seeks the music element', () => {
    const { run, MediaElement, send, elapse } = player();
    const element = Object.assign(new MediaElement(), { volume: 1, paused: false, currentTime: 12 });
    let plays = 0, pauses = 0;
    element.play = () => { plays += 1; return Promise.resolve(); };
    element.pause = () => { pauses += 1; };
    send('playing', element);
    assert.equal(run('duck-begin', [1, 5]).status, 'fading-down');
    elapse(400);
    assert.equal(element.paused, false);
    assert.equal(run('duck-end', 1).status, 'fading-up');
    elapse(600);
    assert.equal(element.paused, false);
    assert.equal(plays, 0, 'ducking must never request Play');
    assert.equal(pauses, 0, 'ducking must never request Pause');
    assert.equal(element.currentTime, 12, 'ducking must never seek');
});

test('P1: the 5% voice ducking factor is accepted and reaches 5% of the baseline', () => {
    const { run, MediaElement, send, elapse } = player();
    const element = Object.assign(new MediaElement(), { volume: 1, paused: false });
    send('playing', element);
    assert.equal(run('duck-begin', [1, 5]).status, 'fading-down');
    elapse(350);
    assert.ok(Math.abs(element.volume - 0.05) < 1e-6);
    assert.equal(run('duck-end', 1).status, 'fading-up');
    elapse(525);
    assert.ok(Math.abs(element.volume - 1) < 1e-6);
    assert.equal(run('duck-report', 1).status, 'restored');
});

test('P1: factors outside 5..40 step 5 are still rejected', () => {
    const { run } = player();
    for (const percent of [0, 4, 6, 14, 45, 100, 3.5]) {
        assert.equal(run('duck-begin', [1, percent]).status, 'invalid-factor');
    }
});

test('P0: a rejected volume source reports unsupported but never pauses the music', () => {
    const { run, MediaElement, send, elapse } = player();
    const element = Object.assign(new MediaElement(), { paused: false, currentTime: 7 });
    let pauses = 0;
    element.pause = () => { pauses += 1; };
    Object.defineProperty(element, 'volume', { get: () => 1, set: () => {} });
    send('playing', element);
    assert.equal(run('duck-begin', [1, 5]).status, 'unsupported');
    elapse(600);
    assert.equal(element.paused, false);
    assert.equal(pauses, 0);
    assert.equal(element.currentTime, 7);
});

test('completion requires a trusted natural end for the same media and track', () => {
    const { media, run, MediaElement, elapse, send } = player();
    const element = Object.assign(new MediaElement(), { duration: 120, currentTime: 120, ended: true });
    media.setPositionState({ duration: 120, position: 119 });
    send('playing', element);
    elapse(6000);
    send('ended', element, false);
    assert.equal(run('inspect').naturalEnd, null);
    send('seeking', element);
    send('ended', element);
    assert.equal(run('inspect').naturalEnd, null);

    send('playing', element);
    elapse(6000);
    send('ended', element);
    assert.equal(run('inspect').naturalEnd.serial, 1);
    assert.equal(run('inspect').naturalEnd.title, 'Track A');
    send('ended', element);
    assert.equal(run('inspect').naturalEnd.serial, 1);

    send('playing', element);
    elapse(6000);
    const replacement = Object.assign(new MediaElement(), { duration: 120, currentTime: 120, ended: true });
    send('playing', replacement);
    send('ended', element);
    assert.equal(run('inspect').naturalEnd.serial, 1);
    elapse(6000);
    media.metadata.title = 'Track B';
    send('ended', replacement);
    assert.equal(run('inspect').naturalEnd.serial, 1);
});

test('the canonical single-track widget starts through its public play button', () => {
    let clicks = 0;
    const button = {
        getBoundingClientRect: () => ({ width: 30, height: 30 }),
        getAttribute: () => null,
        click: () => { clicks++; },
    };
    const { media, run } = player('/iframe/album/9/track/15', [button]);
    media.playbackState = 'none';
    assert.equal(run('start').route, 'album-button');
    assert.equal(clicks, 1);
});

test('automatic start prefers the exact track row and does not toggle it twice', () => {
    const activations = [];
    const button = name => ({
        getBoundingClientRect: () => ({ width: 30, height: 30 }),
        getAttribute: () => null,
        click: () => activations.push(name),
    });
    const { media, run } = player('/iframe/album/9/track/15', [button('header')], [button('row')]);
    // A Media Session state alone does not prove that the selected widget is playing.
    media.playbackState = 'playing';
    assert.equal(run('start-track').route, 'track-button');
    assert.equal(run('start-track').startStatus, 'already-dispatched');
    assert.deepEqual(activations, ['row']);
});

test('a real ended event on detached audio uses the element position, even when Media Session is behind', async () => {
    const { media, run, MediaElement, elapse } = player();
    const element = Object.assign(new MediaElement(), { duration: 120, currentTime: 0, ended: false });
    await element.play();
    media.setPositionState({ duration: 120, position: 110 });
    element.emit('playing');
    elapse(6000);
    element.currentTime = 120;
    element.ended = true;
    element.emit('ended');
    assert.equal(run('inspect').endStatus, 'accepted');
    assert.equal(run('inspect').naturalEnd.position, 120);
});

test('bridge reports Media Session album when present and omits it otherwise', () => {
    const { media, run } = player();
    assert.equal(run('inspect').album, 'Test Album');
    media.metadata.album = '';
    assert.equal(run('inspect').album, null);
    delete media.metadata.album;
    assert.equal(run('inspect').album, null);
});

test('the probe installs on the full web player page, where Yandex can own the wave', () => {
    // The embedded widget keeps its own shape.
    assert.equal(player('/iframe/album/9/track/15').run('inspect').pageMode, 'iframe');
    assert.equal(player('/iframe').run('inspect').pageMode, 'iframe');
    // The full web player page is now observed read-only, and it is never
    // mistaken for the widget: it can never be a widget start target.
    const full = player('/album/9/track/15');
    assert.equal(full.run('inspect').pageMode, 'page');
    assert.equal(full.run('start-track', true).startStatus, 'wrong-widget');
    assert.equal(player('/home').run('inspect').pageMode, 'page');
});

test('music recovery can distinguish the actual media position and pause from stale Media Session', () => {
    const { media, run, MediaElement, send } = player();
    media.setPositionState({ duration: 120, position: 72 });
    assert.equal(run('inspect').mediaSeconds, null);
    const element = Object.assign(new MediaElement(), { duration: 120, currentTime: 12, paused: true });
    send('playing', element);
    let sample = run('inspect');
    assert.equal(sample.state, 'playing');
    assert.equal(sample.mediaPaused, true);
    assert.equal(sample.mediaSeconds, 12);
    assert.equal(sample.lastReportedPosition.position, 72);
    element.paused = false;
    element.currentTime = 13;
    sample = run('inspect');
    assert.equal(sample.mediaPaused, false);
    assert.equal(sample.mediaSeconds, 13);
    assert.equal(sample.lastReportedPosition.position, 72);
});

test('resume-current dispatches once to the matching paused element without using a stale site state', () => {
    const { media, run, MediaElement, send } = player();
    const element = Object.assign(new MediaElement(), { currentTime: 8.86, paused: true, readyState: 4 });
    let plays = 0;
    element.play = () => {
        plays += 1;
        element.paused = false;
        return Promise.resolve();
    };
    send('playing', element);
    assert.equal(run('inspect').mediaIdentity, 1);
    run('resume-current');
    run('resume-current');
    assert.equal(plays, 1);
    media.metadata.title = 'Other title';
    assert.equal(run('inspect').mediaIdentity, null);
});

test('an album element is reattached to new metadata only after matching live position', () => {
    const { media, run, MediaElement, send, elapse } = player();
    const element = Object.assign(new MediaElement(), { duration: 120, currentTime: 3, paused: false });
    send('playing', element);
    media.metadata.title = 'Track B';
    media.setPositionState({ duration: 120, position: 30 });
    assert.equal(run('inspect').mediaIdentity, null);
    media.setPositionState({ duration: 120, position: 3 });
    assert.equal(run('inspect').mediaIdentity, 1);
    element.currentTime = 120;
    element.ended = true;
    media.setPositionState({ duration: 120, position: 120 });
    elapse(6000);
    send('ended', element);
    assert.equal(run('inspect').naturalEnd?.title, 'Track B');
});

test('seek uses matching track position and a new serial for confirmed seek', () => {
    const { media, run } = player();
    media.setPositionState({ duration: 180, position: 15 });
    let dispatched = 0;
    media.setActionHandler('seekto', ({ seekTime, fastSeek }) => {
        assert.equal(fastSeek, false);
        dispatched++;
        media.setPositionState({ duration: 180, position: seekTime });
    });
    const seek = (id, track, time) => run('seekto', { id, track, artist: 'Test Artist', time });
    const forward = seek('forward', 'Track A', 90);
    assert.equal(forward.seekIssued, true);
    assert.equal(forward.beforeSerial, 1);
    assert.equal(forward.lastReportedPosition.serial, 2);
    assert.equal(forward.lastReportedPosition.position, 90);
    assert.equal(seek('back', 'Track A', 20).lastReportedPosition.position, 20);

    media.setActionHandler('nexttrack', () => { media.metadata.title = 'Track B'; });
    assert.equal(run('nexttrack').track, 'Track B');
    assert.equal(seek('stale', 'Track A', 50).seekIssued, undefined);
    assert.equal(seek('await-sample', 'Track B', 50).seekIssued, undefined);
    assert.equal(dispatched, 2);
    media.setPositionState({ duration: 180, position: 0 });
    assert.equal(seek('next', 'Track B', 190).lastReportedPosition.position, 179.9);
    assert.equal(dispatched, 3);
});

test('late async seek failure cannot overwrite a newer seek outcome', async () => {
    const { media, run } = player();
    media.setPositionState({ duration: 180, position: 0 });
    let rejectFirst;
    media.setActionHandler('seekto', ({ seekTime }) => {
        if (seekTime === 10) return new Promise((_, reject) => { rejectFirst = reject; });
        return Promise.resolve();
    });
    const seek = (id, time) => run('seekto', { id, track: 'Track A', artist: 'Test Artist', time });
    assert.equal(seek('first', 10).lastSeekOutcome.status, 'handler-invoked');
    assert.equal(seek('second', 40).lastSeekOutcome.id, 'second');
    rejectFirst(new Error('Synthetic failure'));
    await new Promise(resolve => setImmediate(resolve));
    assert.equal(run('inspect').lastSeekOutcome.id, 'second');
    assert.equal(run('inspect').lastSeekOutcome.status, 'resolved');
});

// Synthetic regressions. Append inside Tests/media-bridge.test.mjs after player().
test('a muted or zero-volume element must be distinguishable from audible-capable progress', () => {
    const { run, MediaElement, send } = player();
    const element = Object.assign(new MediaElement(), {
        paused: false, ended: false, seeking: false, currentTime: 2, readyState: 4,
        volume: 0.8, muted: false,
    });
    send('playing', element);
    const samples = [[false, 0.8], [true, 0.8], [false, 0]].map(([muted, volume]) => {
        element.muted = muted;
        element.volume = volume;
        element.currentTime += 0.5;
        const sample = run('inspect');
        return [sample.mediaSeconds, sample.mediaMuted, sample.mediaVolume];
    });
    assert.deepEqual(samples, [[2.5, false, 0.8], [3, true, 0.8], [3.5, false, 0]]);
});

test('a failed Media Session handler must not be reported as dispatched', () => {
    const { media, run } = player('/iframe/album/9/track/15');
    media.playbackState = 'none';
    let calls = 0;
    media.setActionHandler('play', () => { calls++; throw new Error('synthetic'); });
    const first = run('start-track', true);
    const second = run('start-track', true);
    assert.deepEqual([first.startStatus, first.route ?? null, second.startStatus, second.route ?? null],
        ['handler-error', null, 'handler-error', null]);
    assert.equal(calls, 1); // Same attempt. An explicit new attempt must have a new ID.
});

test('a new turn after a media switch during fade-up ducks the current element', () => {
    const { run, MediaElement, send, elapse } = player();
    const a = Object.assign(new MediaElement(), { volume: 1, paused: false });
    const b = Object.assign(new MediaElement(), { volume: 0.8, paused: false });
    send('playing', a);
    run('duck-begin', [1, 10]);
    elapse(350);
    run('duck-end', 1);
    elapse(100);
    a.paused = true;
    send('playing', b);
    run('duck-begin', [2, 10]);
    elapse(550);
    assert.deepEqual([a.volume, b.volume].map(x => +x.toFixed(4)), [1, 0.08]);
    assert.equal(run('duck-end', 1).status, 'stale');
    run('duck-end', 2);
    elapse(550);
    assert.ok(Math.abs(b.volume - 0.8) < 1e-5);
});

test('late rejection is terminal until explicit retry, stale callbacks cannot revoke new dispatch', async () => {
    const { media, run } = player('/iframe/album/9/track/15');
    let reject;
    let calls = 0;
    media.setActionHandler('play', () => { calls++; return new Promise((_, fail) => { reject = fail; }); });
    const start = id => run('start-track', { id, fallback: true });
    assert.equal(start(1).route, 'media-session');
    reject({name:'NotAllowedError'});
    await new Promise(setImmediate);
    assert.equal(run('inspect').dispatchFailure, 'access-denied');
    assert.equal(start(1).route, undefined);
    assert.equal(calls, 1);
    assert.equal(start(2).route, 'media-session');
    const old = reject;
    start(3);
    old({});
    await new Promise(setImmediate);
    assert.equal(start(2).startStatus, 'stale');
    assert.equal(start(3).startStatus, 'already-dispatched');
    assert.equal(calls, 3);
});

test('missing levels stay unknown, changing elements changes identity', () => {
    const { send, run, MediaElement } = player();
    const a = new MediaElement();
    send('playing', a);
    const first = run('inspect');
    assert.equal(first.mediaVolume, null);
    assert.equal(first.mediaMuted, null);
    send('playing', new MediaElement());
    assert.notEqual(first.mediaIdentity, run('inspect').mediaIdentity);
});
test('quiz leases switch absolute levels, including across tracks and interruption', () => {
    const { run, MediaElement, send, elapse } = player();
    const a = Object.assign(new MediaElement(), { volume: 1, paused: false });
    const b = Object.assign(new MediaElement(), { volume: 0.8, paused: false });
    send('playing', a);
    for (const [id, percent] of [[1,15],[2,10],[3,15],[4,10]]) {
        run('duck-begin', [id, percent]);
        elapse(350);
        assert.ok(Math.abs(a.volume - percent / 100) < 1e-5);
        assert.equal(run('duck-report', id).factor, percent / 100);
    }
    send('playing', b);
    assert.equal(a.volume, 1);
    assert.ok(Math.abs(b.volume - 0.08) < 1e-5);
    run('duck-begin', [5,15]);
    assert.equal(run('duck-end',4).status,'stale');
    elapse(350);
    assert.ok(Math.abs(b.volume - 0.12) < 1e-5);
    b.paused = true;
    run('duck-end',5);
    elapse(550);
    assert.ok(Math.abs(b.volume - 0.8) < 1e-5);
    assert.equal(b.paused,true);
});

for (const path of ['/','/iframe/album/1/track/2']) {
 test('live readback, document-bound repair and silent standby '+path, () => {
    const {run,send,MediaElement,elapse}=player(path);
    const make=volume=>Object.assign(new MediaElement(),{volume,paused:false,ended:false,muted:false,readyState:4,currentTime:1,seeking:false});
    const a=make(.72), b=make(0);
    send('playing',a); run('duck-begin',[1,10]); elapse(320);
    run('duck-end',1); elapse(550);
    a.volume=0;
    assert.equal(run('inspect').ducking.readback,0);
    const old=run('voice-sample');
    send('playing',b); b.currentTime++;
    const now=run('voice-sample');
    assert.equal(run('inspect').mediaCount,2);
    run('repair-level',[old.media,old.document]); run('repair-level',[now.media,'other']);
    assert.equal(b.volume,0);
    b.paused=true; run('repair-level',[now.media,now.document]); assert.equal(b.volume,0);
    b.paused=false; run('repair-level',[now.media,now.document]);
    assert.equal(b.volume,1); assert.equal(a.volume,0);
 });
 test('zero cannot become a voice baseline and old fade cannot write new source '+path,()=>{
    const {run,send,MediaElement,elapse}=player(path);
    const a=Object.assign(new MediaElement(),{volume:.8}), b=Object.assign(new MediaElement(),{volume:.64});
    send('playing',a); run('duck-begin',[1,10]); elapse(400); a.volume=0; elapse(200);
    run('duck-end',1); elapse(550); assert.ok(Math.abs(a.volume-.8)<1e-6);
    run('duck-begin',[2,10]); elapse(400); run('duck-end',2); elapse(50);
    send('playing',b); elapse(600); assert.equal(b.volume,.64); assert.equal(a.volume,.8);
 });
}

test('silent auxiliary playing event cannot steal an advancing main source',()=>{
    const {run,send,MediaElement,elapse}=player('/');
    const make=volume=>Object.assign(new MediaElement(),{currentTime:4,volume,paused:false,ended:false,readyState:4,muted:false});
    const a=make(.8), b=make(0);
    send('playing',a); const id=run('inspect').mediaIdentity;
    send('playing',b); a.currentTime++;
    assert.equal(run('inspect').mediaIdentity,id);
    run('duck-begin',[1,10]); elapse(350); assert.ok(Math.abs(a.volume-.08)<1e-6);
    run('duck-end',1); elapse(600);
    assert.equal(a.volume,.8); assert.equal(b.volume,0);
});

test('wave play only dispatches for a matching document, title and artist on the full player',()=>{
    for(const path of ['/', '/iframe/album/1/track/2']) {
        const {media,run}=player(path);
        let plays=0;
        media.playbackState='paused';
        media.setActionHandler('play',()=>{plays++});
        const doc=run('voice-sample').document;
        for(const args of [['old','Track A','Test Artist'],[doc,'Track B','Test Artist'],[doc,'Track A','other']])
            assert.equal(run('wave-play',args),'blocked');
        run('wave-play',[doc,'Track A','Test Artist']);
        assert.equal(plays,path==='/'?1:0);
    }
});
