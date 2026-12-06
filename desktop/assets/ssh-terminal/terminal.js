'use strict';

async function startTerminal() {
    const { init, Terminal, FitAddon } = window.GhosttyWeb;
    const send = (type, fields = {}) => {
        window.webkit.messageHandlers.terminal.postMessage({ type, ...fields });
    };

    await init();
    const container = document.querySelector('#terminal');
    const terminal = new Terminal({
        fontFamily: '"SF Mono", Menlo, monospace',
        fontSize: 14,
        // ghostty-web 0.4.0 sends this value to the WASM core as bytes.
        scrollback: 8 * 1024 * 1024,
        theme: { background: '#1e1e1e', foreground: '#e8e8e8', cursor: '#e8e8e8' },
    });
    const fit = new FitAddon();
    terminal.loadAddon(fit);
    terminal.open(container);
    fit.fit();

    const canvas = container.querySelector('canvas');
    const input = container.querySelector('textarea');
    const syncInputAnchor = () => {
        if (!terminal.cols || !terminal.rows) return;
        const { cursorX, cursorY } = terminal.buffer.active;
        const cellWidth = canvas.clientWidth / terminal.cols;
        const cellHeight = canvas.clientHeight / terminal.rows;
        if (!cellWidth || !cellHeight) return;
        const column = Math.min(cursorX, terminal.cols - 1);
        const row = Math.min(cursorY, terminal.rows - 1);
        input.style.setProperty('--terminal-input-x', `${canvas.offsetLeft + column * cellWidth}px`);
        input.style.setProperty('--terminal-input-y', `${canvas.offsetTop + row * cellHeight}px`);
        input.style.setProperty('--terminal-input-width', `${(terminal.cols - column) * cellWidth}px`);
        input.style.setProperty('--terminal-input-height', `${cellHeight}px`);
    };
    const focusTerminal = () => input.focus({ preventScroll: true });
    // Ghostty focuses its editable container by default. WebKit can insert marked
    // text before its canvas, so keep composition inside the textarea instead.
    container.removeAttribute('contenteditable');
    container.tabIndex = -1;
    container.addEventListener('focus', focusTerminal);
    input.addEventListener('beforeinput', event => event.stopPropagation());
    let composing = false;
    input.addEventListener('compositionstart', () => {
        composing = true;
        terminal.scrollToBottom();
        syncInputAnchor();
    });
    input.addEventListener('compositionend', () => {
        composing = false;
        requestAnimationFrame(() => { if (!composing) input.value = ''; });
    });
    input.addEventListener('input', event => {
        if (!composing && !event.isComposing) input.value = '';
    });
    syncInputAnchor();

    let wheelRemainder = 0;
    terminal.attachCustomWheelEventHandler(event => {
        if (terminal.buffer.active.type === 'alternate') {
            wheelRemainder = 0;
            return false;
        }
        // Draw complete rows, accumulating small trackpad deltas between events.
        const rowHeight = canvas.clientHeight / terminal.rows || 1;
        const lines = event.deltaMode === WheelEvent.DOM_DELTA_PAGE ? event.deltaY * terminal.rows
            : event.deltaMode === WheelEvent.DOM_DELTA_LINE ? event.deltaY : event.deltaY / rowHeight;
        wheelRemainder += lines;
        const wholeLines = Math.trunc(wheelRemainder);
        wheelRemainder -= wholeLines;
        if (wholeLines) terminal.scrollLines(wholeLines);
        return true;
    });

    terminal.onData(data => {
        terminal.scrollToBottom();
        send('input', { data });
    });
    terminal.onResize(({ cols, rows }) => send('resize', { cols, rows }));
    window.terminalOutput = base64 => {
        const bytes = Uint8Array.from(atob(base64), byte => byte.charCodeAt(0));
        const offset = Math.round(terminal.getViewportY());
        const previousLength = terminal.buffer.normal.length;
        terminal.write(bytes);
        if (offset && terminal.buffer.active.type === 'normal') {
            // Incoming output resets ghostty-web's viewport. Restore the same
            // history rows, accounting for new lines pushed into scrollback.
            const length = terminal.buffer.normal.length;
            const desired = Math.max(0, Math.min(length - terminal.rows, offset + length - previousLength));
            terminal.scrollLines(terminal.getViewportY() - desired);
        }
        syncInputAnchor();
    };
    window.terminalPaste = text => terminal.paste(text);
    window.terminalSelection = () => terminal.getSelection();
    window.focusTerminal = focusTerminal;
    const observer = new ResizeObserver(() => {
        fit.fit();
        syncInputAnchor();
    });
    observer.observe(container);
    focusTerminal();
    send('ready', { cols: terminal.cols, rows: terminal.rows });
}

startTerminal().catch(() => {
    window.webkit.messageHandlers.terminal.postMessage({ type: 'loadFailed' });
});
