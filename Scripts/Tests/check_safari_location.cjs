'use strict';

// Run the shipped extension scripts in one local test document with a mock native lease.
const assert = require('node:assert/strict');
const vm = require('node:vm');
const fs = require('node:fs');
const path = require('node:path');
const permission = new EventTarget();
permission.state = 'granted';
let lease = { state: 'ready', revision: 'one', latitude: 37.5, longitude: 127, accuracy: 10,
    validUntil: Date.now() + 12000, timeZoneID: 'Asia/Seoul', languageTag: 'ko-KR' };
let acknowledgement, onRequest, onPort, onDisconnect;
const runtime = {
    id: 'test',
    onMessage: { addListener: listener => { onRequest = listener; } },
    connectNative: () => ({
        onMessage: { addListener: listener => { onPort = listener; } },
        onDisconnect: { addListener: listener => { onDisconnect = listener; } }
    }),
    sendNativeMessage: async (_, request) => {
        if (request.type === 'applied') acknowledgement = request.revision;
        return lease;
    },
    sendMessage: request => new Promise(resolve => onRequest(request, { id: 'test' }, resolve))
};
const resources = path.join(__dirname, '../../HopWorldSafariLocation/Resources');
vm.runInNewContext(fs.readFileSync(path.join(resources, 'background.js'), 'utf8'),
    { browser: { runtime }, setTimeout, clearTimeout });
const document = vm.createContext({
    isSecureContext: true, location: { origin: 'https://fixture.invalid' },
    setTimeout, clearTimeout, queueMicrotask, EventTarget, permission, crypto: require('node:crypto').webcrypto,
    browser: { runtime }
});
const run = source => vm.runInContext(source, document);
run('globalThis.window = globalThis');
run('globalThis.listeners = []; window.addEventListener = (_, f) => listeners.push(f);' +
    'window.postMessage = data => queueMicrotask(() => listeners.forEach(f => f({source:window,origin:location.origin,data})));' +
    'class Navigator {get language(){return "en-GB"} get languages(){return ["en-GB","en"]}}' +
    'globalThis.nativeReads=[];class Geolocation {getCurrentPosition(success, error, options) {' +
    ' nativeReads.push(options?.timeout);' +
    ' if(globalThis.holdNative){globalThis.finishNative={success,error};return}' +
    ' if (permission.state === "denied") error?.({code:1});' +
    ' else if (permission.state === "prompt" && globalThis.deferPrompt) globalThis.grant = () => {permission.state="granted"; success({native:true})};' +
    ' else {permission.state = "granted"; success({ native:true });}}' +
    ' watchPosition(success,error){globalThis.nativeWatch={success,error};return 9}' +
    ' clearWatch(id){globalThis.cleared=id}}' +
    'globalThis.navigator=new Navigator();navigator.permissions={query:async()=>permission};navigator.geolocation=new Geolocation();' +
    'globalThis.read=()=>new Promise((resolve,reject)=>navigator.geolocation.getCurrentPosition(resolve,reject));' +
    'globalThis.original=Intl.DateTimeFormat;globalThis.oldTime=Date.prototype.toLocaleTimeString;');
for (const name of ['bridge.js', 'location.js']) {
    run(fs.readFileSync(path.join(resources, name), 'utf8'));
}
const tick = () => new Promise(resolve => setTimeout(resolve, 10));
const change = state => {
    permission.state = state;
    permission.dispatchEvent(new Event('change'));
};
const startWatch = () => run('globalThis.log=[];globalThis.id=navigator.geolocation.watchPosition(' +
    'p=>log.push(p.native?"native":p.coords.latitude),e=>log.push("error "+e.code))');
const stopWatch = () => run('navigator.geolocation.clearWatch(id)');
const events = () => Array.from(run('log'));

async function checkEarlyPermission(ready) {
    // The first calls arrive before permissions.query resolves. GPS never answers.
    run('globalThis.holdNative=true');
    const singles = [];
    const read = () => run('read()').then(p => singles.push(p), e => singles.push(e));
    read();
    startWatch();
    try {
        await tick();
        assert.equal(singles[0]?.coords?.latitude, ready.latitude);
        assert.deepEqual(events(), [ready.latitude]);
        assert.equal(run('nativeReads.length'), 1);
    } finally { stopWatch(); }
    const previous = run('finishNative');

    // A permission change also resolves a shared prompt, even when the watch came first.
    change('prompt');
    acknowledgement = undefined;
    startWatch();
    try {
        read();
        previous.success({native:true});
        await tick();
        assert.equal(singles.length, 1);
        assert.deepEqual(events(), []);
        assert.equal(acknowledgement, undefined);
        lease = { ...ready, revision:'changed', latitude:35.68 };
        change('granted');
        await tick();
        assert.equal(singles[1]?.coords?.latitude, 35.68);
        assert.deepEqual(events(), [35.68]);
        assert.equal(acknowledgement, 'changed');
        assert.equal(run('nativeReads.length'), 2);
        run('finishNative.error({code:2})');
        await tick();
        assert.deepEqual(events(), [35.68]);
    } finally { stopWatch(); }

    // A denial can arrive without a native callback, too.
    change('prompt');
    acknowledgement = undefined;
    read();
    await tick();
    change('denied');
    await tick();
    assert.equal(singles[2]?.code, 1);
    assert.equal(acknowledgement, undefined);
    run('finishNative.success({native:true})');

    // A one-time grant may leave the status at prompt. Require native success in that case.
    change('prompt');
    lease = ready;
    singles.length = 0;
    read();
    startWatch();
    try {
        await tick();
        assert.equal(singles.length, 0);
        assert.deepEqual(events(), []);
        run('finishNative.success({native:true})');
        await tick();
        assert.equal(singles[0]?.coords?.latitude, ready.latitude);
        assert.deepEqual(events(), [ready.latitude]);
        change('denied');
        await tick();
        assert.deepEqual(events(), [ready.latitude, 'error 1']);
    } finally { stopWatch(); }

    // Native mode must reuse the pending read and check for a mode change before forwarding.
    for (const next of [{state:'inactive'}, ready]) {
        change('prompt');
        lease = {state:'inactive'};
        run('nativeReads.length=0');
        singles.length = 0;
        read();
        change('granted');
        await tick();
        assert.equal(singles.length, 0);
        assert.equal(run('nativeReads.length'), 1);
        lease = next;
        run('finishNative.success({native:true})');
        await tick();
        assert.equal(singles.length, 1);
        if (next.state === 'inactive') assert.equal(singles[0].native, true);
        else assert.equal(singles[0].coords.latitude, ready.latitude);
    }
    run('globalThis.holdNative=false');
}

async function checkPermissionChanges(ready) {
    run('globalThis.deferPrompt=true');
    change('prompt');
    lease = ready;
    acknowledgement = undefined;
    const first = run('read()');
    startWatch();
    await tick();
    lease = { ...ready, revision:'new', latitude:35.68 };
    run('grant()');
    assert.equal((await first).coords.latitude, 35.68);
    await tick();
    assert.deepEqual(events(), [35.68]);
    assert.equal(acknowledgement, 'new');
    change('denied');
    await tick();
    assert.deepEqual(events(), [35.68, 'error 1']);
    change('granted');
    await tick();
    assert.deepEqual(events(), [35.68, 'error 1', 35.68]);
    stopWatch();
    change('denied');
    startWatch();
    await tick();
    assert.deepEqual(events(), ['error 1']);
    change('granted');
    await tick();
    assert.deepEqual(events(), ['error 1', 35.68]);
    stopWatch();
    // A withdrawn or expired fix must not leak a cached position or a native fallback.
    for (const replacement of [{state:'pending'}, {...ready,validUntil:Date.now()-1}]) {
        change('prompt');
        lease = ready;
        acknowledgement = undefined;
        const single = run('read()');
        startWatch();
        await tick();
        stopWatch();
        lease = replacement;
        run('grant()');
        await assert.rejects(single, error => error.code === 2);
        await tick();
        assert.deepEqual(events(), []);
        assert.equal(acknowledgement, undefined);
    }
    // Only explicit inactive permits native reads. Late callbacks after clearWatch must be ignored.
    change('prompt');
    lease = ready;
    run('nativeReads.length=0');
    const fallback = run('new Promise((ok,fail)=>navigator.geolocation.getCurrentPosition(ok,fail,{timeout:2500}))');
    await tick();
    lease = {state:'inactive'};
    run('grant()');
    assert.equal((await fallback).native, true);
    assert.deepEqual(Array.from(run('nativeReads')), [2500]);
    startWatch();
    await tick();
    run('nativeWatch.success({native:true})');
    stopWatch();
    run('nativeWatch.error({code:2})');
    await tick();
    assert.equal(run('cleared'), 9);
    assert.deepEqual(events(), []);
    run('globalThis.deferPrompt=false');

    // The virtual session can start while the system is trying to get a fix.
    run('globalThis.holdNative=true');
    const lateFailure = run('read()');
    startWatch();
    await tick();
    lease = ready;
    run('finishNative.error({code:2});nativeWatch.error({code:2});globalThis.holdNative=false');
    assert.equal((await lateFailure).coords.latitude, ready.latitude);
    await tick();
    assert.deepEqual(events(), []);
    // The next poll must deliver the new fix after discarding that native error.
    const deadline = Date.now() + 3500;
    while (!events().length && Date.now() < deadline) await tick();
    stopWatch();
    assert.deepEqual(events(), [ready.latitude]);
}

async function checkStalledBridge(ready) {
    const original = runtime.sendMessage;
    let finish;
    lease = ready;
    runtime.sendMessage = request => request.type === 'position'
        ? new Promise(resolve => { finish = resolve; }) : original(request);
    const nativeCount = run('nativeReads.length');
    try {
        await assert.rejects(run('read()'), error => error.code === 2);
    } finally {
        runtime.sendMessage = original;
    }
    assert.equal(run('nativeReads.length'), nativeCount);
    lease = { ...ready, revision: 'fresh', latitude: 38.42, validUntil: Date.now() + 12000 };
    const next = run('read()');
    finish({state:'inactive'});
    assert.equal((await next).coords.latitude, 38.42);
    assert.equal(run('nativeReads.length'), nativeCount);
}
async function test() {
    assert.equal(run('navigator.language'), 'en-GB');
    await checkEarlyPermission(lease);
    const initial = await run('read()');
    assert.equal(initial.coords.latitude, 37.5);
    assert.equal(initial.coords.accuracy, 10);
    await new Promise(resolve => setImmediate(resolve));
    assert.equal(acknowledgement, 'one');
    assert.equal(run('navigator.language'), 'ko-KR');
    assert.equal(run('navigator.languages.join(",")'), 'ko-KR,ko');
    assert.equal(run('new Intl.NumberFormat().resolvedOptions().locale'), 'ko-KR');
    assert.equal(run('Intl.DateTimeFormat().resolvedOptions().timeZone'), 'Asia/Seoul');
    assert.equal(run('Intl.DateTimeFormat("fr-FR",{timeZone:"UTC"}).resolvedOptions().timeZone'), 'UTC');
    assert.equal(run('new Date(0).toLocaleTimeString()'), run('oldTime.call(new Date(0),"ko-KR",{timeZone:"Asia/Seoul"})'));
    lease = { ...lease, revision: 'two', languageTag: 'ja-JP', timeZoneID: 'Asia/Tokyo' };
    await run('read()');
    assert.equal(run('navigator.language'), 'ja-JP');
    assert.equal(run('new Intl.DateTimeFormat().resolvedOptions().timeZone'), 'Asia/Tokyo');
    permission.state = 'prompt';
    acknowledgement = undefined;
    assert.equal((await run('read()')).coords.latitude, 37.5);
    await new Promise(resolve => setImmediate(resolve));
    assert.equal(acknowledgement, 'two');
    permission.state = 'denied';
    permission.dispatchEvent(new Event('change'));
    await assert.rejects(run('read()'), error => error.code === 1);
    assert.equal(run('Intl.DateTimeFormat===original && Date.prototype.toLocaleTimeString===oldTime'), true);
    assert.equal(run('navigator.language'), 'en-GB');
    permission.state = 'granted';
    lease = { ...lease, validUntil: Date.now()+150 };
    await run('read()');
    await new Promise(resolve => setTimeout(resolve, 210));
    assert.equal(run('navigator.language'), 'en-GB');
    assert.equal(run('Intl.DateTimeFormat===original'), true);
    lease = { ...lease, validUntil: Date.now() + 12000 };
    await run('read()');
    assert.equal(run('navigator.language'), 'ja-JP');
    const ready = lease;
    await checkPermissionChanges(ready);
    await checkStalledBridge(ready);
    lease = {state:'pending'};
    await assert.rejects(run('read()'), error => error.code === 2);
    assert.equal(run('navigator.language'), 'en-GB');
    lease = ready;
    await run('read()');
    lease = {state:'inactive'};
    assert.equal((await run('read()')).native,true);
    assert.equal(run('Intl.DateTimeFormat===original'), true);
    // System-wide mode must not leak the previous app fix. Turning it off resumes the app lease.
    lease = { ...ready, revision: 'resumed', latitude: 35.68, validUntil: Date.now() + 12000 };
    assert.equal((await run('read()')).coords.latitude, 35.68);
    lease = {state:'inactive'};
    assert.equal((await run('read()')).native, true);
    assert.equal(onPort, undefined);
    lease = { state: 'direct' };
    const first = run('read()');
    await new Promise(resolve => setImmediate(resolve));
    const now = Date.now();
    const push = (fix, offset = 0) => onPort({ userInfo: {
        'hopworld.safari.location.v1': { ...fix, sentAt: now + offset }
    } });
    const fresh = { ...ready, validUntil: now + 11000 };
    assert.equal(onRequest({type:'position'}, {id:'other'}, () => assert.fail()), false);
    push(fresh);
    assert.equal((await first).coords.longitude, 127);
    assert.equal(run('navigator.language'), 'ja-JP');
    push({state:'pending'}, 1);
    push(fresh); // A delayed old fix must not undo withdrawal.
    await assert.rejects(run('read()'), error => error.code === 2);
    assert.equal(run('navigator.language'), 'en-GB');
    push({...fresh, validUntil:now-1}, 2);
    await assert.rejects(run('read()'), error => error.code === 2);
    push({...fresh, latitude:100}, 3);
    await assert.rejects(run('read()'), error => error.code === 2);
    push(fresh, 4);
    permission.state = 'denied';
    await assert.rejects(run('read()'), error => error.code === 1);
    permission.state = 'granted';
    assert.equal((await run('read()')).coords.latitude, 37.5);
    onDisconnect();
    const reconnected = run('read()');
    await new Promise(resolve => setImmediate(resolve));
    push({state:'inactive'}, 5);
    assert.equal((await reconnected).native, true);
    assert.equal(run('navigator.language'), 'en-GB');
    // The nonpersistent page can wake again with both switches off. The host
    // continues to send inactive every 3 s, even without a browser selected.
    onDisconnect();
    const inactiveAgain = run('read()');
    await new Promise(resolve => setTimeout(resolve, 3000));
    push({state:'inactive'}, 3005);
    assert.equal((await inactiveAgain).native, true);
    push({...fresh, revision:'resumed', latitude:35.68}, 3006);
    const resumed = await run('read()');
    assert.equal(resumed.coords.latitude, 35.68);
    assert.equal(resumed.coords.accuracy, 10);
    console.log('Safari shared and direct messages, regional defaults, permission, expiry, order and restoration passed');
}
test().catch(error => { console.error(error);process.exitCode=1; }).finally(() => {
    permission.state = 'denied'; permission.dispatchEvent(new Event('change'));
});
