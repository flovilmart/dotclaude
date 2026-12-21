// Regression tests for workflows/plan.js. Run: node --test ~/.claude/workflows/test/*.test.mjs
import test from 'node:test'
import assert from 'node:assert/strict'
import { run } from './harness.mjs'

const ARGS = { ticket: 'ENG-1', worktree: '/tmp/wt', spec: 'spec', profile: 'profile', baseBranch: 'eng-1' }
const plan = (extra = {}) => ({ status: 'OK', flag: '', slices: [{ n: 1 }], report: 'plan', ...extra })
const blocking = { verdict: 'REVISE', blocking: [{ finding: 'too big' }], should: [], report: 'revise' }

test('approved plan', async () => {
  const { result, labels } = await run('plan.js', ARGS, { 'slice-planner': [plan()] })
  assert.equal(result.status, 'APPROVED')
  assert.deepEqual(labels, ['plan', 'challenge r1'])
})

test('open questions stop the run before the challenge', async () => {
  const { result, labels } = await run('plan.js', ARGS, { 'slice-planner': [plan({ openQuestions: ['Which tenant?'] })] })
  assert.equal(result.status, 'NEEDS_HUMAN')
  assert.deepEqual(result.openQuestions, ['Which tenant?'])
  assert.deepEqual(labels, ['plan'])
})

test('a revision that raises questions stops too', async () => {
  const { result } = await run('plan.js', ARGS, {
    'slice-planner': [plan(), plan({ openQuestions: ['Keep v1?'] })],
    'design-challenger': [blocking],
  })
  assert.equal(result.status, 'NEEDS_HUMAN')
  assert.equal(result.stage, 'revise')
})

test('blocking findings after maxRounds escalate', async () => {
  const { result } = await run('plan.js', { ...ARGS, maxRounds: 1 }, {
    'slice-planner': () => plan(),
    'design-challenger': () => blocking,
  })
  assert.equal(result.status, 'NEEDS_HUMAN')
  assert.equal(result.open[0].finding, 'too big')
})

test('args given as a JSON string work like an object', async () => {
  const { result, calls } = await run('plan.js', JSON.stringify(ARGS), { 'slice-planner': [plan()] })
  assert.equal(result.status, 'APPROVED')
  assert.match(calls[0].prompt, /Ticket: ENG-1/)
})

test('the plan brief targets PR-sized slices and forbids transition layers by default', async () => {
  const { calls } = await run('plan.js', ARGS, { 'slice-planner': [plan()] })
  const brief = calls.find((c) => c.type === 'slice-planner').prompt
  assert.match(brief, /600 to 800 non-test source lines per slice, no hard limit/)
  assert.match(brief, /at most 3 slices/)
  assert.match(brief, /only when a real rollout risk needs it/)
  const challenge = calls.find((c) => c.type === 'design-challenger').prompt
  assert.match(challenge, /at most 3 SHOULD findings/)
})

test('one revision round by default', async () => {
  const { result, labels } = await run('plan.js', ARGS, {
    'slice-planner': [plan(), plan()],
    'design-challenger': [blocking, blocking],
  })
  assert.equal(result.status, 'NEEDS_HUMAN')
  assert.deepEqual(labels, ['plan', 'challenge r1', 'revise r1', 'challenge r2'])
})
