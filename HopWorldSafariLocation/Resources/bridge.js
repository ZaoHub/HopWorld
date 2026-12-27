'use strict';

(() => {
    if (!window.isSecureContext || location.origin === 'null') return;
    let inFlight;
    function requestPosition() {
        // A suspended extension can leave sendMessage unsettled. Release the
        // shared request before the page's 4.5 s deadline so the next poll retries.
        let timer;
        const unavailable = () => ({ state: 'pending' });
        const timeout = new Promise(resolve => {
            timer = setTimeout(() => resolve(unavailable()), 4200);
        });
        const request = Promise.resolve().then(() => browser.runtime.sendMessage({ type: 'position' }));
        return Promise.race([request, timeout]).catch(unavailable).finally(() => {
            clearTimeout(timer);
            inFlight = null;
        });
    }
    window.addEventListener('message', async (event) => {
        if (event.source !== window || event.origin !== location.origin) return;
        const request = event.data;
        if (request?.from !== 'hopworld-safari-location' || typeof request.id !== 'string') return;
        if (request.type === 'applied') {
            const permission = await navigator.permissions?.query({ name: 'geolocation' }).catch(() => null);
            if (permission?.state === 'granted' && typeof request.revision === 'string') {
                browser.runtime.sendMessage({ type: 'applied', revision: request.revision }).catch(() => {});
            }
            return;
        }
        if (request.type !== 'position') return;
        // Several location watchers in the same document can share a native request.
        inFlight ??= requestPosition();
        let result = await inFlight;
        if (result?.state === 'ready') {
            const permission = await navigator.permissions?.query({ name: 'geolocation' }).catch(() => null);
            // A prompt still has to reach the page, so Safari can ask. Only a denial stops delivery.
            if (permission?.state === 'denied') result = { state: 'denied' };
        }
        window.postMessage({ from: 'hopworld-safari-location-native', id: request.id, result }, location.origin);
    });
})();
