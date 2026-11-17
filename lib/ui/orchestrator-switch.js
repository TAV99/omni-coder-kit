'use strict';

// SPEC-UI-MODELS §4 (M3, decision 1): an orchestrator model change waits for the
// current turn to end, then the pane restarts on the new model and resumes the
// same conversation. A stopped orchestrator just takes the new model at its
// next start. Without a session id to resume, nothing is restarted: the change
// waits and says so, because starting a new conversation is the user's call.

const { applyToBinding } = require('../squad/binding-changes');
const { transcriptTurnState } = require('../squad/runtimes/transcript');

function createOrchestratorSwitch({ projectRoot, host, store, transcript, turnState = transcriptTurnState,
    intervalMs = 2_000, log = () => {}, fsImpl } = {}) {
    const fsOpt = fsImpl ? { fsImpl } : {};
    let timer = null;
    let busy = false;

    async function tick() {
        if (busy) return null;
        busy = true;
        try {
            const change = store.pendingFor('orchestrator');
            if (!change) return null;
            const status = host.status();
            if (status.status !== 'running') {
                applyToBinding(projectRoot, change, fsOpt);
                await store.settle(change.change_id, { status: 'applied', applied_to: { next_start: true } });
                log('applied', change);
                return { status: 'applied', change };
            }
            const located = transcript && transcript.locate();
            if (!located) return { status: 'waiting', reason: 'no_transcript', change };
            if (turnState(located.runtime, located.file, fsOpt) !== 'idle') return { status: 'waiting', reason: 'turn_running', change };
            const sessionId = located.sessionId || host.sessionRef()?.session_id || null;
            if (!sessionId) return { status: 'waiting', reason: 'no_resume', change };
            host.recordSession(located.runtime, sessionId);
            applyToBinding(projectRoot, change, fsOpt);
            try {
                await host.restart({ resume: true });
            } catch (error) {
                // The new model could not start: go back to the old one so the pane is not left empty.
                applyToBinding(projectRoot, { ...change, to: change.from }, fsOpt);
                await store.settle(change.change_id, { status: 'failed', error: String(error.message || error).slice(0, 400) });
                try { await host.restart({ resume: true }); } catch { /* the pane shows the failure */ }
                return { status: 'failed', change };
            }
            await store.settle(change.change_id, { status: 'applied', applied_to: { resumed_session: sessionId } });
            log('applied', change);
            return { status: 'applied', change };
        } finally {
            busy = false;
        }
    }

    return {
        tick,
        start() {
            if (timer) return;
            timer = setInterval(() => { tick().catch((error) => log('error', error)); }, intervalMs);
            timer.unref?.();
        },
        stop() {
            if (timer) clearInterval(timer);
            timer = null;
        },
    };
}

module.exports = { createOrchestratorSwitch };
