'use strict';

const { randomUUID } = require('node:crypto');
const telemetry = require('../../squad/acceptance-telemetry');
const { redactDiagnostic } = require('../validator-security');
const { CEILINGS, DiscussionError, isPlainObject, bindingRef } = require('./contracts');

const DISCUSSION_PHASES = Object.freeze(['scout', 'plan', 'review']);

class DiscussionPhaseError extends DiscussionError {
    constructor(code, message, details = {}) {
        super(code, message, details);
        this.name = 'DiscussionPhaseError';
    }
}

// A phase question waits in the daemon queue before it dispatches; with the
// 300 s default a review chunk expired one second before its reply landed and
// a scout question expired before it ever dispatched (omni-p8-test c3b7f3cb,
// 9d288f0b). Phase questions use the existing 900 s ceiling.
const PHASE_TTL_MS = CEILINGS.maxTtlMs;
const isExpiry = (error) => error?.code === 'LIMIT_EXCEEDED' && / has expired$/.test(error.message || '');

function recoveryCode(value, fallback) {
    return typeof value === 'string' && /^[A-Za-z][A-Za-z0-9_]{0,127}$/.test(value) ? value : fallback;
}

// The host supplies schema validation; the relay retains recovery proof checks.
async function runDiscussionPhase({ session, phase, promptBody, snapshotText, schemaText, validate,
    senderRef, recipientRef, messageId, telemetryContext, ttlMs = PHASE_TTL_MS, now = Date.now(), runtimeWait = null }) {
    if (!DISCUSSION_PHASES.includes(phase)) {
        throw new DiscussionPhaseError('PHASE_NOT_DISCUSSION', `Phase '${phase}' cannot use discussion`, { phase });
    }
    if (!session || session.enabled !== true) {
        throw new DiscussionPhaseError('SESSION_DISABLED', 'Discussion session is disabled', { phase });
    }

    const { relay } = session;
    // A rebuilt dirty relay must report its original refs before receiving a
    // new question. Recovery still requires the unchanged reconcile proof gate.
    const recovered = await relay.inspect();
    if (recovered.blocked) {
        throw new DiscussionPhaseError('OUTCOME_UNKNOWN', 'Discussion is blocked by an unresolved journal invocation', {
            phase, messageId: recovered.unknown?.message_id,
            invocationId: recovered.unknown?.invocation_id,
            bindingRef: recovered.unknown?.binding_ref, unknown: recovered.unknown,
            recoveryError: 'RECOVERY_PROOF_REQUIRED',
        });
    }
    const originalBody = snapshotText ? `${promptBody}\n\n${snapshotText}` : promptBody;
    const flags = {};
    let recoveryAttempted = false;
    let correctionAttempted = false;
    let expiryRetried = false;
    let malformedNudges = 0;
    let parseNudges = 0;
    let validationIssues;
    let lastDiagnostics = {};
    let retryFrom, retryPolicy;

    async function receive(id, body, recoveryReplyTo) {
        const before = await relay.inspect();
        const createdAt = before.messages.length === 0 ? now : Math.max(now, Date.now());
        await relay.receive({
            schema_version: 1, message_id: id,
            sender_ref: recoveryReplyTo ? recipientRef : senderRef,
            recipient_ref: recoveryReplyTo ? senderRef : recipientRef,
            sequence: before.messages.length + 1,
            kind: recoveryReplyTo ? 'reply' : 'question', body,
            ...(recoveryReplyTo ? { reply_to: recoveryReplyTo } : {}),
            created_at: createdAt, expires_at: createdAt + ttlMs,
        });
    }

    async function failedRetry(turn, id, body) {
        if (recoveryAttempted) return turn;
        recoveryAttempted = true;
        await receive(randomUUID(), 'The previous attempt settled as failed.', id);
        const retryId = randomUUID();
        await receive(retryId, body);
        const retryTurn = await dispatch(retryId, body, telemetry.turnFor(turn), 'discussion-failed-retry');
        flags.discussionRecovery = 'failed-retry';
        return retryTurn;
    }

    // An expired question is the harness's delay, not the model's reply: ask a
    // fresh copy once, then fail with a code the correction policy classifies.
    async function expired(id, body, turn) {
        if (expiryRetried) {
            throw new DiscussionPhaseError('DUAL_DISCUSSION_MESSAGE_EXPIRED',
                'Discussion question expired before its reply was accepted', { ...lastDiagnostics, phase, messageId: id });
        }
        expiryRetried = true;
        await receive(randomUUID(), 'The previous question expired before its reply was accepted; asking again.', id);
        const freshId = randomUUID();
        await receive(freshId, body);
        flags.discussionRecovery = 'expired-retry';
        return dispatch(freshId, body, telemetry.turnFor(turn), 'discussion-expired-retry');
    }

    async function dispatch(id, body, previousTurn, policy) {
        let turn;
        try {
            try {
                turn = await telemetry.withContext({ ...telemetryContext, phase, retryFrom: previousTurn, retryPolicy: policy }, () => relay.dispatch(id));
            } catch (err) {
                if (isExpiry(err)) return expired(id, body, null);
                throw err;
            }
            if (turn.discussion_result === 'stale') return expired(id, body, turn);
            // O1 / SPEC-SQUAD-P7 §6.1: a turn the runtime refused for its usage
            // limit waits (WAITING_RUNTIME) and is asked again; it does not spend
            // the one failed retry. runtimeWait bounds the wait and throws when spent.
            if (turn.provider === 'failed' && turn.runtime_verdict?.kind === 'rate_limited'
                && typeof runtimeWait === 'function') {
                const recipient = (session.bindings || []).find((binding) => {
                    try { return bindingRef(binding) === recipientRef; } catch { return false; }
                });
                const waited = await runtimeWait({ phase, provider: recipient?.provider ?? null,
                    kind: 'rate_limited', signal: turn.runtime_verdict.signal ?? null });
                // false: the host declined to wait (unknown runtime); retry as usual.
                if (waited === false) return failedRetry(turn, id, body);
                await receive(randomUUID(), 'The previous attempt hit the runtime usage limit; asking again after the wait.', id);
                const waitedId = randomUUID();
                await receive(waitedId, body);
                return dispatch(waitedId, body, telemetry.turnFor(turn), 'discussion-runtime-wait');
            }
            if (turn.provider === 'failed') return failedRetry(turn, id, body);
            if (turn.provider !== 'outcome_unknown') return turn;
            throw new DiscussionError('OUTCOME_UNKNOWN', 'Question invocation ended with unknown outcome');
        } catch (err) {
            if (err.code !== 'OUTCOME_UNKNOWN') throw err;
            const observed = telemetry.turnFor(turn) || telemetry.turnFor(err);
            const view = await relay.inspect();
            const originalError = err instanceof DiscussionPhaseError ? err
                : new DiscussionPhaseError('OUTCOME_UNKNOWN', err.message, {
                    ...lastDiagnostics, phase, messageId: id,
                    invocationId: view.unknown?.invocation_id ?? turn?.invocation_id,
                    bindingRef: view.unknown?.binding_ref,
                    unknown: view.unknown,
                });
            if (recoveryAttempted || typeof relay.reconcile !== 'function') throw originalError;
            recoveryAttempted = true;
            let reconciled;
            try {
                // reconcile asks the session's host verifyRecovery port for proof,
                // checks authority and invocation identity, then durably settles it.
                reconciled = await relay.reconcile(id, {});
            } catch (recoveryError) {
                originalError.details = { ...originalError.details,
                    recoveryError: recoveryCode(recoveryError?.code, 'RECOVERY_FAILED') };
                throw originalError;
            }
            if (reconciled?.reconciled !== true || reconciled.reconciled_outcome !== 'failed') {
                originalError.details = { ...originalError.details,
                    ...(reconciled?.reconciled === true && reconciled.reconciled_outcome === 'succeeded'
                        ? { recoveryOutcome: 'succeeded' }
                        : { recoveryError: recoveryCode(reconciled?.code, 'RECOVERY_UNSETTLED') }),
                };
                throw originalError;
            }
            observed?.contract({ status: 'failed', code: 'RECONCILED_FAILED', layer: 'recovery' });
            await receive(randomUUID(), 'The timed-out attempt was reconciled as failed.', id);
            const retryId = randomUUID();
            await receive(retryId, body);
            const retryTurn = await dispatch(retryId, body, observed, 'discussion-reconciled-retry');
            flags.discussionRecovery = 'reconciled-retry';
            return retryTurn;
        }
    }

    let currentId = messageId;
    let body = originalBody;
    for (;;) {
        let turn;
        try {
            await receive(currentId, body);
            turn = await dispatch(currentId, body, retryFrom, retryPolicy);
        } catch (err) {
            if (!(err instanceof DiscussionPhaseError)) {
                err.details = { ...lastDiagnostics, ...(err.details || {}) };
            }
            throw err;
        }
        const view = await relay.inspect();
        const response = view.messages.find((message) => message.message_id === turn.response_message_id);
        const rawBody = response?.body;
        const details = { ...lastDiagnostics, phase, messageId: turn.message_id ?? currentId, invocationId: turn.invocation_id,
            responseMessageId: turn.response_message_id,
            ...(validationIssues ? { validationIssues } : {}),
            ...(typeof rawBody === 'string' ? { rawReplyExcerpt: redactDiagnostic(rawBody, { maxLength: 4096 }) }
                : typeof turn.raw_reply_excerpt === 'string'
                    ? { rawReplyExcerpt: redactDiagnostic(turn.raw_reply_excerpt, { maxLength: 1024 }) } : {}),
            ...(turn.evidence_ref ? {
                repairKind: /;payload-repair=([a-z_+-]+)/i.exec(turn.evidence_ref)?.[1]?.replace(/\+nudge(?:\+nudge-denied)?$/, '') ?? null,
                nudged: /\+nudge(?:\+nudge-denied)?$/.test(turn.evidence_ref),
            } : {}),
        };
        if ((typeof rawBody !== 'string' || !details.rawReplyExcerpt) && lastDiagnostics.rawReplyExcerpt) {
            details.rawReplyExcerpt = lastDiagnostics.rawReplyExcerpt;
        }
        lastDiagnostics = {
            ...lastDiagnostics,
            ...(details.rawReplyExcerpt ? { rawReplyExcerpt: details.rawReplyExcerpt } : {}),
            ...(details.repairKind ? { repairKind: details.repairKind } : {}),
            ...(details.nudged !== undefined ? { nudged: details.nudged } : {}),
            ...(validationIssues ? { validationIssues } : {}),
        };
        let result;
        try {
            if (typeof rawBody !== 'string') throw new Error('No stored reply body');
            const trimmed = rawBody.trim();
            const fence = trimmed.match(/^```(?:json)?\s*([\s\S]*?)\s*```$/i);
            result = JSON.parse(fence ? fence[1] : trimmed);
            if (!isPlainObject(result)) throw new Error('Phase result must be a JSON object');
        } catch (cause) {
            telemetry.turnFor(turn)?.contract({ status: 'failed', code: 'RESULT_MALFORMED', layer: 'phase' });
            // P8 LANDING-4 (2026-11-21): an agy worker ended its turn with an empty reply after
            // a denied read outside its workspace. The relay rejects such a reply before it
            // becomes a message, so it has no body here; it gets the same bounded nudges.
            const rejectedReply = typeof rawBody !== 'string' && turn.discussion_result === 'rejected' && turn.schema === 'invalid';
            if ((typeof rawBody !== 'string' && !rejectedReply) || parseNudges >= 2 || malformedNudges >= 2) {
                const error = new DiscussionPhaseError('RESULT_MALFORMED', 'Reply body is not a phase JSON object', {
                    ...details, malformedNudges,
                });
                error.cause = cause;
                throw error;
            }
            const missingSchema = schemaText && !originalBody.includes(schemaText) ? `\n\n${schemaText}` : '';
            const prefix = `${originalBody}${missingSchema}\n\n--- PHASE FORMAT CORRECTION ---\n`;
            const suffix = '\nAnswer with ONLY a JSON object matching the schema above.';
            const budget = CEILINGS.maxBodyBytes - Buffer.byteLength(prefix + suffix);
            if (budget < 0) {
                throw new DiscussionPhaseError('LIMIT_EXCEEDED', 'Phase format correction overhead exceeds envelope ceiling', details);
            }
            const diagnostic = rejectedReply
                ? 'Your previous reply was empty or not a reply envelope, so no result arrived. If a tool call was denied, '
                    + 'work only inside this workspace. Answer now with the complete phase JSON object.\n'
                    + (typeof turn.raw_reply_excerpt === 'string' ? 'Previous reply:\n' + redactDiagnostic(turn.raw_reply_excerpt, { maxLength: 2048 }) : '')
                : 'Your previous reply was not a valid JSON object. Re-emit the SAME content as strict JSON only.\n'
                    + redactDiagnostic(String(cause.message), { maxLength: 4096 })
                    + '\nPrevious reply:\n' + redactDiagnostic(rawBody, { maxLength: 4096 });
            let clipped = '', used = 0;
            for (const character of diagnostic) {
                const size = Buffer.byteLength(character);
                if (used + size > budget) break;
                clipped += character; used += size;
            }
            retryFrom = telemetry.turnFor(turn); retryPolicy = 'discussion-format-nudge';
            body = prefix + clipped + suffix;
            // A rejected reply never became a message: close the open question with a
            // recorded reply first, since questions and replies must alternate.
            if (rejectedReply) await receive(randomUUID(), 'The previous reply was empty or not a reply envelope; asking again.', turn.message_id ?? currentId);
            currentId = randomUUID();
            parseNudges++;
            flags.malformedNudges = ++malformedNudges;
            continue;
        }
        const validation = validate ? await validate(result) : { ok: true };
        if (validation.ok === true) {
            telemetry.turnFor(turn)?.contract({ status: 'succeeded', layer: 'phase' });
            return { phase, result, rawBody, messageId: turn.message_id ?? currentId,
                responseMessageId: response.message_id, ...flags };
        }
        telemetry.turnFor(turn)?.contract({ status: 'failed', code: 'RESULT_MALFORMED', layer: 'phase' });
        const issues = redactDiagnostic(String(validation.issues), { maxLength: 4096 });
        validationIssues = issues;
        lastDiagnostics.validationIssues = issues;
        if (correctionAttempted || malformedNudges >= 2) {
            throw new DiscussionPhaseError('RESULT_MALFORMED', 'Reply body does not satisfy the phase schema', {
                ...details, validationIssues: issues, malformedNudges,
            });
        }
        retryFrom = telemetry.turnFor(turn); retryPolicy = 'discussion-schema-nudge';
        correctionAttempted = true;
        flags.malformedNudges = ++malformedNudges;
        flags.discussionCorrection = 'schema-nudge';
        currentId = randomUUID();
        // The orchestrator embeds schemaText verbatim in the original body.
        // Only add it for callers that supply a separate, not-yet-embedded schema.
        const missingSchema = schemaText && !originalBody.includes(schemaText) ? `\n\n${schemaText}` : '';
        body = `${originalBody}${missingSchema}\n\n--- PHASE SCHEMA CORRECTION ---\n${issues}\n`
            + 'Answer with ONLY a JSON object matching the schema above.';
        if (phase === 'review' && Buffer.byteLength(body) > CEILINGS.maxBodyBytes) {
            // Bound diagnostic text only. Never trim the original review input or
            // its diff. Small prompts retain the historical correction verbatim.
            const prefix = `${originalBody}${missingSchema}\n\n--- PHASE SCHEMA CORRECTION ---\n`;
            const suffix = '\nAnswer with ONLY a JSON object matching the schema above.';
            const budget = CEILINGS.maxBodyBytes - Buffer.byteLength(prefix + suffix);
            if (budget < 0) {
                throw new DiscussionPhaseError('LIMIT_EXCEEDED', 'Review schema correction overhead exceeds envelope ceiling', details);
            }
            let clipped = '', used = 0;
            for (const character of issues) {
                const size = Buffer.byteLength(character);
                if (used + size > budget) break;
                clipped += character; used += size;
            }
            body = prefix + clipped + suffix;
        }

    }
}

module.exports = { DISCUSSION_PHASES, DiscussionPhaseError, runDiscussionPhase };
