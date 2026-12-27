'use strict';

// Exercise the shipped popup without changing any browser settings.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const dir = path.join(__dirname, '../../BrowserExtensions/HopWorld-WebRTC');
const read = name => fs.readFileSync(path.join(dir, name), 'utf8');
const manifest = JSON.parse(read('manifest.json'));
assert.deepEqual(manifest.permissions, ['privacy']);
assert.equal(manifest.host_permissions, undefined);
assert.equal(manifest.background, undefined);
assert.equal(manifest.content_scripts, undefined);
const html = read(manifest.action.default_popup);
const js = read(html.match(/<script src="([^"]+)"/)[1]);
const tick = () => new Promise(resolve => setImmediate(resolve));
const enabled = 'disable_non_proxied_udp';
const original = { levelOfControl: 'controllable_by_this_extension', value: 'default_public_interface_only' };
const active = { levelOfControl: 'controlled_by_this_extension', value: enabled };

async function open(setting) {
    const nodes = Object.fromEntries([...html.matchAll(/id="([^"]+)"/g)].map(([, id]) => [
        id, { dataset: {}, hidden: id === 'error', addEventListener(event, fn) { this[event] = fn; } }
    ]));
    vm.runInNewContext(js, {
        document: { querySelector(selector) { return nodes[selector.slice(1)]; } },
        chrome: { privacy: { network: { webRTCIPHandlingPolicy: setting } } }
    });
    await tick();
    return nodes;
}

async function check() {
    let current = original;
    let change;
    const writes = [];
    const api = {
        async get(opts) {
            assert.equal(opts.incognito, false);
            return current;
        },
        async set(opts) {
            writes.push({ set: { ...opts } });
            current = active;
            change();
        },
        async clear(opts) {
            writes.push({ clear: { ...opts } });
            current = original;
            change();
        },
        onChange: { addListener(listener) { change = listener; } }
    };
    const { action, policy, control, error } = await open(api);
    assert.deepEqual(writes, []);
    assert.equal(action.disabled, false);
    await Promise.all([action.click(), action.click()]);
    assert.deepEqual(writes, [{ set: { scope: 'regular', value: enabled } }]);
    assert.equal(policy.dataset.restricted, 'true');
    assert.match(control.textContent, /跃界扩展管理/);
    assert.equal(action.dataset.command, 'clear');
    await action.click();
    assert.deepEqual(writes[1], { clear: { scope: 'regular' } });
    assert.equal(action.dataset.command, 'set');
    assert.equal(policy.dataset.restricted, 'false');
    for (const [level, message] of [
        ['controlled_by_other_extensions', /其他扩展/],
        ['not_controllable', /策略/],
        ['controllable_by_this_extension', /原有设置/]
    ]) {
        current = { levelOfControl: level, value: enabled };
        await change();
        assert.equal(action.disabled, true);
        assert.match(control.textContent, message);
        assert.equal(policy.dataset.restricted, 'true');
        await action.click();
    }
    assert.equal(writes.length, 2);
    current = original;
    await change();
    api.set = async () => { throw new Error('denied'); };
    await action.click();
    assert.equal(error.hidden, false);
    assert.equal(policy.dataset.restricted, 'false');
    assert.equal(action.disabled, false);
    api.set = async () => {}; // A successful callback alone is insufficient.
    await action.click();
    assert.equal(policy.dataset.restricted, 'false');
    let finish;
    current = new Promise(resolve => { finish = resolve; });
    const stale = change();
    current = active;
    await change();
    finish(original);
    await stale;
    assert.equal(policy.dataset.restricted, 'true');
    api.get = async () => { throw new Error('unavailable'); };
    await change();
    assert.equal(action.disabled, true);
    assert.match(policy.textContent, /读取失败/);
    const unavailable = await open(undefined);
    assert.equal(unavailable.action.disabled, true);
    assert.match(unavailable.policy.textContent, /不支持/);
}

check().then(() => console.log('PASS WebRTC popup permissions, ownership, set/clear, readback and error handling'));
