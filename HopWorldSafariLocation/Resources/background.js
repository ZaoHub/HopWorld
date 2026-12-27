'use strict';

// Only the containing app can publish through this port. Never accept a lease from a tab.
const channel = 'hopworld.safari.location.v1';
let port, lease, lastSent = 0;
const waiting = new Set();

function readLease() {
    if (lease?.state === 'inactive') return lease;
    if (lease?.state === 'ready' && lease.validUntil > Date.now()) return lease;
    return { state: 'pending' };
}

function connect() {
    if (port || !browser.runtime.connectNative) return;
    try {
        const native = browser.runtime.connectNative('com.hopworld');
        native.onMessage.addListener(message => {
            const payload = (message?.userInfo ?? message)?.[channel];
            if (native !== port || !payload || !Number.isFinite(payload.sentAt) ||
                payload.sentAt <= lastSent || Math.abs(payload.sentAt - Date.now()) > 12000) return;
            lastSent = payload.sentAt;
            lease = { state: 'pending' };
            if (payload.state === 'inactive') lease = { state: 'inactive' };
            if (payload.state === 'ready' && typeof payload.revision === 'string' &&
                Number.isFinite(payload.validUntil) && payload.validUntil <= payload.sentAt + 12000 &&
                Number.isFinite(payload.latitude) && Math.abs(payload.latitude) <= 90 &&
                Number.isFinite(payload.longitude) && Math.abs(payload.longitude) <= 180 &&
                Number.isFinite(payload.accuracy) && payload.accuracy >= 0) lease = payload;
            for (const finish of waiting) finish();
        });
        native.onDisconnect.addListener(() => {
            if (port !== native) return;
            port = lease = undefined;
            for (const finish of waiting) finish();
        });
        port = native;
    } catch { /* Safari may not have activated the extension yet. */ }
}

function readDirect(respond) {
    connect();
    if (!port || lease) return respond(readLease());
    // A nonpersistent extension can wake on the first request, just after a 3 s refresh.
    const finish = () => {
        clearTimeout(timer);
        waiting.delete(finish);
        respond(readLease());
    };
    const timer = setTimeout(finish, 3600);
    waiting.add(finish);
}

browser.runtime.onMessage.addListener((request, sender, respond) => {
    if (sender.id && sender.id !== browser.runtime.id) return false;
    if (request?.type !== 'position' && request?.type !== 'applied') return false;
    browser.runtime.sendNativeMessage('com.hopworld', {
        type: request.type,
        revision: request.type === 'applied' && typeof request.revision === 'string' ? request.revision : null
    }).then(reply => {
        if (reply?.state !== 'direct') return respond(reply);
        if (request.type === 'position') return readDirect(respond);
        respond({ state: 'pending' });
    }, () => respond({ state: 'pending' }));
    return true;
});
