'use strict';

(() => {
    if (!window.isSecureContext || !navigator.geolocation || location.origin === 'null') return;
    const prototype = Object.getPrototypeOf(navigator.geolocation);
    const originalGet = prototype.getCurrentPosition;
    const originalWatch = prototype.watchPosition;
    const originalClear = prototype.clearWatch;
    const pending = new Map();
    const watches = new Map();
    let nextWatch = -1;

    window.addEventListener('message', (event) => {
        if (event.source !== window || event.origin !== location.origin || event.data?.from !== 'hopworld-safari-location-native') return;
        pending.get(event.data.id)?.(event.data.result);
    });

    function requestFix() {
        return new Promise((resolve) => {
            const id = crypto.randomUUID();
            const complete = (result) => {
                clearTimeout(timer);
                pending.delete(id);
                resolve(result ?? { state: 'pending' });
            };
            const timer = setTimeout(() => complete({ state: 'pending' }), 4500);
            pending.set(id, complete);
            window.postMessage({ from: 'hopworld-safari-location', type: 'position', id }, location.origin);
        });
    }

    const deny = (error) => error?.({ code: 1, message: 'Safari website location permission required' });
    const unavailable = (error) => error?.({ code: 2, message: 'HopWorld virtual position unavailable' });
    let asking, knownStatus, permissionRevision = 0;
    const statusReady = navigator.permissions?.query?.({ name: 'geolocation' }).then((status) => {
        knownStatus = status;
        status.addEventListener?.('change', () => {
            permissionRevision++;
            if (status.state !== 'granted') clearRegion();
            for (const watch of watches.values()) watch.refresh?.();
        });
        return status;
    }).catch(() => null) ?? Promise.resolve(null);
    function ensureWebsitePermission(native, options) {
        if (knownStatus?.state === 'granted') return Promise.resolve(true);
        if (knownStatus?.state === 'denied') return Promise.resolve(false);
        if (!asking) {
            // Start before any await so Safari still sees the page's location request.
            const attempt = new Promise((resolve) => {
                originalGet.call(navigator.geolocation, (position) => {
                    if (native) native.position = position;
                    resolve(true);
                }, (failure) => {
                    if (native) native.failure = failure;
                    resolve(false);
                }, options);
            }).catch(() => false);
            if (native) native.pending = attempt;
            // Safari can confirm permission long before it obtains a system fix.
            // Only a one-time or unreported grant needs a successful native read.
            asking = statusReady.then(status => {
                if (!status) return attempt;
                if (status.state === 'granted' || status.state === 'denied') return status.state === 'granted';
                let changed;
                return new Promise(resolve => {
                    changed = () => {
                        if (status.state === 'granted' || status.state === 'denied') resolve(status.state === 'granted');
                    };
                    status.addEventListener?.('change', changed);
                    attempt.then(allowed => resolve(status.state === 'granted' || (allowed && status.state !== 'denied')));
                }).finally(() => status.removeEventListener?.('change', changed));
            }).finally(() => { asking = undefined; });
        }
        return asking;
    }

    // Safari can leave a one-time grant in the prompt state. A successful native
    // request is evidence only until the next permission change.
    function websiteAllowed(allowed, revision) {
        if (knownStatus?.state === 'granted') return true;
        if (knownStatus?.state === 'denied') return false;
        return allowed && permissionRevision === revision;
    }

    // Apply defaults only to a document that successfully requested an authorized position.
    // Explicit formatter options supplied by the page always win.
    let region, renewal, permissionStatus;
    const restore = [];
    function clearRegion() {
        clearTimeout(renewal);
        permissionStatus?.removeEventListener('change', permissionChanged);
        permissionStatus = region = undefined;
        for (const undo of restore.splice(0)) undo();
    }

    function permissionChanged() {
        if (permissionStatus?.state !== 'granted') clearRegion();
    }

    function replace(object, key, change) {
        const original = Object.getOwnPropertyDescriptor(object, key);
        if (!original?.configurable) return;
        Object.defineProperty(object, key, { ...original, ...change });
        restore.push(() => {
            const current = Object.getOwnPropertyDescriptor(object, key);
            if (current?.configurable && current.get === change.get && current.value === change.value) {
                Object.defineProperty(object, key, original);
            }
        });
    }

    function currentRegion() {
        return region?.validUntil > Date.now() && permissionStatus?.state === 'granted' ? region : null;
    }

    function defaults(args, dates) {
        const active = currentRegion();
        if (!active) return args;
        const [language = active.language, options] = args;
        if (!dates || options === null || options?.timeZone !== undefined) return [language, options];
        const regional = Object.create(Object(options), { timeZone: { value: active.zone } });
        return [language, regional];
    }

    function installDefaults() {
        const proto = Object.getPrototypeOf(navigator);
        for (const key of ['language', 'languages']) {
            const get = Object.getOwnPropertyDescriptor(proto, key)?.get;
            if (get) replace(proto, key, { get() {
                const active = currentRegion();
                return active && this === navigator ? active[key] : get.call(this);
            } });
        }
        for (const key of ['DateTimeFormat', 'NumberFormat', 'Collator', 'PluralRules', 'RelativeTimeFormat', 'ListFormat']) {
            const original = Intl[key];
            if (!original) continue;
            const dates = key === 'DateTimeFormat';
            replace(Intl, key, { value: new Proxy(original, {
                apply: (target, receiver, args) => Reflect.apply(target, receiver, defaults(args, dates)),
                construct: (target, args, ctor) => Reflect.construct(target, defaults(args, dates), ctor)
            }) });
        }
        for (const key of ['toLocaleString', 'toLocaleTimeString', 'toLocaleDateString']) {
            replace(Date.prototype, key, { value: new Proxy(Date.prototype[key], {
                apply: (target, receiver, args) => Reflect.apply(target, receiver, defaults(args, true))
            }) });
        }
    }

    function syncRegion(fix, permission) {
        if (permission?.state !== 'granted' || fix?.state !== 'ready' || !Number.isFinite(fix.validUntil) ||
            fix.validUntil <= Date.now() || !/^[a-z]{2,3}-[A-Z]{2}$/.test(fix.languageTag) ||
            typeof fix.timeZoneID !== 'string' || fix.timeZoneID.length > 64) return clearRegion();
        try {
            new Intl.DateTimeFormat(fix.languageTag, { timeZone: fix.timeZoneID });
            if (!region) installDefaults();
        } catch { return clearRegion(); }
        permissionStatus?.removeEventListener('change', permissionChanged);
        permissionStatus = permission;
        permissionStatus.addEventListener('change', permissionChanged);
        region = { language: fix.languageTag, zone: fix.timeZoneID, validUntil: fix.validUntil,
            languages: Object.freeze([fix.languageTag, fix.languageTag.split('-')[0]]) };
        clearTimeout(renewal);
        const expected = region;
        renewal = setTimeout(async () => {
            if (region !== expected) return;
            if (!currentRegion()) return clearRegion();
            const next = await requestFix();
            if (region === expected) syncRegion(next, permissionStatus);
        }, Math.min(4000, fix.validUntil - Date.now()));
    }

    function deliver(fix, success, error) {
        if (fix.state === 'denied') { clearRegion(); return deny(error); }
        if (fix.state !== 'ready' || !Number.isFinite(fix.validUntil) || fix.validUntil <= Date.now() ||
            !Number.isFinite(fix.latitude) || !Number.isFinite(fix.longitude) || !Number.isFinite(fix.accuracy) ||
            Math.abs(fix.latitude) > 90 || Math.abs(fix.longitude) > 180 || fix.accuracy < 0) {
            clearRegion();
            return unavailable(error);
        }
        const queried = knownStatus;
        if (queried?.state === 'denied') { clearRegion(); return deny(error); }
        const permission = queried?.state === 'granted' ? queried : Object.assign(new EventTarget(), { state: 'granted' });
        if (queried && permission !== queried) {
            const revoked = () => { if (queried.state === 'denied') clearRegion(); };
            queried.addEventListener?.('change', revoked);
            restore.push(() => queried.removeEventListener?.('change', revoked));
        }
        if (fix.validUntil <= Date.now()) { clearRegion(); return unavailable(error); }
        syncRegion(fix, permission);
        const coords = { latitude: fix.latitude, longitude: fix.longitude, accuracy: fix.accuracy,
            altitude: null, altitudeAccuracy: null, heading: null, speed: null };
        const timestamp = Date.now();
        window.postMessage({ from: 'hopworld-safari-location', type: 'applied', id: 'applied', revision: fix.revision }, location.origin);
        success({ coords, timestamp, toJSON: () => ({ coords, timestamp }) });
    }

    function requireCallback(success) {
        if (typeof success !== 'function') throw new TypeError('The success callback must be a function');
    }

    prototype.getCurrentPosition = function (success, error, options) {
        requireCallback(success);
        // Ask immediately to retain the user gesture, then fetch the current
        // lease. The old coordinates may have changed while the prompt was open.
        const native = {};
        ensureWebsitePermission(native, options).then(async (allowed) => {
            const revision = permissionRevision;
            if (!allowed) {
                clearRegion();
                if (knownStatus?.state !== 'denied' && native.failure) return error?.(native.failure);
                return deny(error);
            }
            const fix = await requestFix();
            if (!websiteAllowed(allowed, revision)) { clearRegion(); return deny(error); }
            if (fix.state !== 'inactive') return deliver(fix, success, error);
            clearRegion();
            // The permission request may itself have yielded a usable native
            // result. Only the original caller can reuse it and only in native mode.
            if (native.position) return success(native.position);
            if (native.failure) return error?.(native.failure);
            const finishNative = async (position, failure) => {
                const current = await requestFix();
                if (!websiteAllowed(allowed, revision)) return deny(error);
                if (current.state !== 'inactive') return deliver(current, success, error);
                if (failure) error?.(failure);
                else success(position);
            };
            if (native.pending) {
                await native.pending;
                if (!websiteAllowed(allowed, revision)) return deny(error);
                if (!native.position && !native.failure) return unavailable(error);
                return finishNative(native.position, native.failure);
            }
            originalGet.call(this, position => finishNative(position), failure => finishNative(null, failure), options);
        });
    };

    prototype.watchPosition = function (success, error, options) {
        requireCallback(success);
        const id = nextWatch--;
        const state = { timer: null, nativeID: null, last: null };
        watches.set(id, state);
        const stopNative = () => {
            const nativeID = state.nativeID;
            state.nativeID = null;
            if (nativeID !== null) originalClear.call(this, nativeID);
        };
        ensureWebsitePermission(null, options).then((allowed) => {
            if (!watches.has(id)) return;
            const initialRevision = permissionRevision;
            const permitted = () => websiteAllowed(allowed, initialRevision);
            const poll = async () => {
                const revision = permissionRevision;
                const active = () => watches.has(id) && permissionRevision === revision;
                const fix = permitted() ? await requestFix() : { state: 'denied' };
                if (!active()) return;
                if (fix.state === 'inactive' && permitted()) {
                    clearRegion();
                    if (state.nativeID === null) {
                        const ifNative = async (callback, value) => {
                            if (!active() || !permitted()) return;
                            const current = await requestFix();
                            if (current.state === 'inactive' && active() && permitted() && state.nativeID === nativeID) {
                                callback?.(value);
                            }
                        };
                        const nativeID = originalWatch.call(this, position => ifNative(success, position),
                            failure => ifNative(error, failure), options);
                        state.nativeID = nativeID;
                    }
                    state.last = null;
                } else {
                    stopNative();
                    const current = permitted() ? fix : { state: 'denied' };
                    const key = current.state === 'ready' ? current.revision : current.state;
                    if (key !== state.last) {
                        state.last = key;
                        deliver(current, success, error);
                    }
                }
                if (active()) state.timer = setTimeout(poll, 2000);
            };
            state.refresh = () => {
                clearTimeout(state.timer);
                stopNative();
                state.last = null;
                state.timer = setTimeout(poll, 0);
            };
            poll();
        });
        return id;
    };

    prototype.clearWatch = function (id) {
        const state = watches.get(Number(id));
        if (!state) return originalClear.call(this, id);
        watches.delete(Number(id));
        clearTimeout(state.timer);
        if (state.nativeID !== null) originalClear.call(this, state.nativeID);
    };
})();
