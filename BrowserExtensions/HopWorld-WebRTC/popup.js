'use strict';

const setting = globalThis.chrome?.privacy?.network?.webRTCIPHandlingPolicy;
const restrictedPolicy = 'disable_non_proxied_udp';
const policy = document.querySelector('#policy');
const control = document.querySelector('#control');
const action = document.querySelector('#action');
const error = document.querySelector('#error');
let writing = false;
let readID = 0;

function display(text, owner, command = '', restricted = false) {
    policy.textContent = text;
    policy.dataset.restricted = String(restricted);
    control.textContent = owner;
    action.dataset.command = command;
    action.textContent = command === 'clear' ? '恢复原设置' : '限制非代理 UDP';
    action.disabled = !command;
}

async function refresh() {
    if (writing) return;
    const id = ++readID;
    action.disabled = true;
    try {
        const { value, levelOfControl } = await setting.get({ incognito: false });
        if (id !== readID) return;
        const restricted = value === restrictedPolicy;
        const text = restricted ? '已限制非代理 UDP' : '未限制非代理 UDP';
        switch (levelOfControl) {
        case 'controlled_by_this_extension':
            display(text, '由跃界扩展管理', 'clear', restricted);
            break;
        case 'controllable_by_this_extension':
            display(text, '使用浏览器原有设置', restricted ? '' : 'set', restricted);
            break;
        case 'controlled_by_other_extensions':
            display(text, '由其他扩展管理，跃界无法更改。', '', restricted);
            break;
        case 'not_controllable':
            display(text, '浏览器或管理策略不允许扩展更改。', '', restricted);
            break;
        default:
            display('无法确认控制权限', '请检查浏览器隐私设置。');
        }
    } catch {
        if (id === readID) display('读取失败', '请重新打开扩展再试。');
    }
}

action.addEventListener('click', async () => {
    if (action.disabled || writing) return;
    writing = true;
    ++readID;
    action.disabled = true;
    error.hidden = true;
    try {
        if (action.dataset.command === 'clear') {
            await setting.clear({ scope: 'regular' });
        } else if (action.dataset.command === 'set') {
            await setting.set({ scope: 'regular', value: restrictedPolicy });
        }
    } catch {
        error.textContent = '操作失败，请检查扩展权限和浏览器策略。';
        error.hidden = false;
    } finally {
        writing = false;
        await refresh();
    }
});

if (setting?.get && setting.set && setting.clear) {
    // Re-read the regular profile even when the change concerns an incognito override.
    setting.onChange?.addListener(refresh);
    refresh();
} else {
    display('当前浏览器不支持', '需要支持 WebRTC IP 处理策略的 Chrome 或 Chromium 浏览器。');
}
