// Regression tests for workflows/subtask.js. Run: node --test ~/.claude/workflows/test/*.test.mjs
import test from 'node:test'
import assert from 'node:assert/strict'
import { run } from './harness.mjs'

const ARGS = { ticket: 'ENG-1', branch: 'eng-1-s1', base: 'main', security: false, smoke: false }
const impl = (commits, extra = {}) => ({ status: 'DONE', commits, uncertain: [], report: 'impl', ...extra })
const review = (blocking = [], should = [], extra = {}) =>
  ({ verdict: blocking.length ? 'REQUEST_CHANGES' : 'APPROVE', blocking, should, nits: [], report: 'review', ...extra })
const finding = (issue) => ({ location: 'src/a.ts:1', issue })

test('happy path is READY with one pass of each stage', async () => {
  const { result, labels } = await run('subtask.js', ARGS, { implementer: [impl(['a1 feat'])] })
  assert.equal(result.status, 'READY')
  assert.deepEqual(labels, ['implement eng-1-s1', 'review r1', 'verify r1'])
})

test('commits made to fix the verifier are code-reviewed before READY', async () => {
  const { result, labels } = await run('subtask.js', ARGS, {
    implementer: [impl(['a1 feat']), impl(['b2 fix types'])],
    verifier: [{ result: 'FAIL', failures: 'TS2345', changedLines: 100, report: 'fail' }],
  })
  assert.equal(result.status, 'READY')
  assert.deepEqual(labels.slice(-3), ['fix verify r1', 'verify r2', 'review fixes r1'])
})

test('fix review scope names only the unreviewed commits', async () => {
  const { calls } = await run('subtask.js', ARGS, {
    implementer: [impl(['a1 feat']), impl(['b2 fix types'])],
    verifier: [{ result: 'FAIL', failures: 'TS2345', changedLines: 100, report: 'fail' }],
  })
  const final = calls.find((c) => c.label === 'review fixes r1').prompt
  assert.match(final, /b2 fix types/)
  assert.doesNotMatch(final, /a1 feat/)
})

test('commits made to fix a gate are code-reviewed before READY', async () => {
  const { result, labels } = await run('subtask.js', { ...ARGS, security: true }, {
    implementer: [impl(['a1 feat']), impl(['c3 escape input'])],
    'security-reviewer': [{ verdict: 'BLOCK', blocking: [finding('sql injection')], should: [], report: 'block' }],
  })
  assert.equal(result.status, 'READY')
  assert.ok(labels.indexOf('review fixes r1') > labels.indexOf('fix gates r1'))
})

test('a PARTIAL implementation is sent back once, then escalated', async () => {
  const partial = impl(['a1 half'], { status: 'PARTIAL', report: 'half done' })
  const once = await run('subtask.js', ARGS, { implementer: [partial, impl(['a2 rest'])] })
  assert.equal(once.result.status, 'READY')
  assert.ok(once.labels.includes('complete partial'))

  const twice = await run('subtask.js', ARGS, { implementer: [partial, partial] })
  assert.equal(twice.result.status, 'NEEDS_HUMAN')
  assert.equal(twice.result.stage, 'implement')
})

test('the fixer gets blocking findings only; the approving review\'s should findings are carried', async () => {
  const { result, calls } = await run('subtask.js', ARGS, {
    implementer: [impl(['a1 feat']), impl(['b2 fix'])],
    'code-challenger': [review([finding('B1')], [finding('S1')]), review([], [finding('S2'), finding('S2')])],
  })
  assert.equal(result.status, 'READY')
  const fix = calls.find((c) => c.label === 'fix review r1').prompt
  assert.match(fix, /B1/)
  assert.doesNotMatch(fix, /S1/)
  assert.deepEqual(result.carried.should.map((f) => f.issue), ['S2'])
})

test('mechanical stages use the fast model, judgement stages inherit', async () => {
  const { calls } = await run('subtask.js', { ...ARGS, smoke: true, maxRounds: 3 }, {
    implementer: [impl(['a1 feat']), impl(['b2 fmt']), impl(['c3 types'])],
    verifier: [
      { result: 'PASS', formatterChanged: ['src/a.ts'], changedLines: 100, report: 'fmt' },
      { result: 'FAIL', failures: 'TS2345', changedLines: 100, report: 'fail' },
    ],
  })
  const by = (label) => calls.find((c) => c.label === label)
  assert.equal(by('implement eng-1-s1').model, undefined)
  assert.equal(by('review r1').model, undefined)
  assert.equal(by('verify r1').model, 'haiku')
  assert.equal(by('verify r1').effort, 'low')
  assert.equal(by('fix verify r1').model, 'sonnet', 'formatter-only fix')
  assert.equal(by('fix verify r2').model, undefined, 'failing checks need the judgement model')
  assert.equal(by('smoke r1').model, 'sonnet')
  const custom = await run('subtask.js', { ...ARGS, smoke: true, fastModel: 'opus', verifyModel: 'sonnet' })
  assert.equal(custom.calls.find((c) => c.type === 'verifier').model, 'sonnet')
  assert.equal(custom.calls.find((c) => c.type === 'smoke-tester').model, 'opus')
})

test('verification is scoped to affected packages unless verifyScope is full', async () => {
  const scoped = await run('subtask.js', ARGS)
  assert.match(scoped.calls.find((c) => c.type === 'verifier').prompt, /affected since main/)
  const full = await run('subtask.js', { ...ARGS, verifyScope: 'full' })
  assert.match(full.calls.find((c) => c.type === 'verifier').prompt, /the full suite/)
})

test('an oversized slice ships with a size note instead of stopping', async () => {
  const { result, labels } = await run('subtask.js', { ...ARGS, targetLines: 700 }, {
    verifier: [{ result: 'PASS', changedLines: 950, report: 'pass' }],
  })
  assert.equal(result.status, 'READY')
  assert.equal(result.changedLines, 950)
  assert.equal(result.targetLines, 700)
  assert.ok(result.deviations.some((d) => d.includes('950') && d.includes('700')))
  assert.deepEqual(labels, ['implement eng-1-s1', 'review r1', 'verify r1'])
})

test('the target defaults to 800 and maxLines still works as its old name', async () => {
  const dflt = await run('subtask.js', ARGS, {})
  assert.equal(dflt.result.targetLines, 800)
  const old = await run('subtask.js', { ...ARGS, maxLines: 600 }, {})
  assert.equal(old.result.targetLines, 600)
})

test('the implementer brief asks for one commit, proportional tests and a size target', async () => {
  const { calls } = await run('subtask.js', ARGS, {})
  const brief = calls.find((c) => c.type === 'implementer').prompt
  assert.match(brief, /ONE commit/)
  assert.match(brief, /TARGET SIZE: about 800 source lines/)
  assert.match(brief, /proportional tests/)
  assert.doesNotMatch(brief, /red → green → refactor/)
})

test('a SHOULD finding never starts a fix round', async () => {
  const { result, labels } = await run('subtask.js', ARGS, {
    'code-challenger': [review([], [finding('rename this')])],
  })
  assert.equal(result.status, 'READY')
  assert.equal(result.rounds.review, 0)
  assert.deepEqual(labels, ['implement eng-1-s1', 'review r1', 'verify r1'])
  assert.equal(result.carried.should.length, 1)
})

test('by default one fix round is allowed, then a still-blocking review escalates', async () => {
  const { result, labels } = await run('subtask.js', ARGS, {
    implementer: [impl(['a1 feat']), impl(['b2 fix'])],
    'code-challenger': [review([finding('a')]), review([finding('b')])],
  })
  assert.equal(result.status, 'NEEDS_HUMAN')
  assert.deepEqual(labels, ['implement eng-1-s1', 'review r1', 'fix review r1', 'review r2'])
})

test('a failed re-verify after a gate fix gets a fix round instead of escalating', async () => {
  const { result, labels } = await run('subtask.js', { ...ARGS, smoke: true }, {
    implementer: [impl(['a1 feat']), impl(['c3 fix smoke']), impl(['d4 fix lint'])],
    'smoke-tester': [{ result: 'FAIL', report: '500 on POST /x' }],
    verifier: [
      { result: 'PASS', changedLines: 100, report: 'pass' },
      { result: 'FAIL', failures: 'lint', changedLines: 100, report: 'fail' },
    ],
  })
  assert.equal(result.status, 'READY')
  assert.ok(labels.includes('fix verify after gate fix r1'))
})

test('reports from repeated rounds are kept, not overwritten', async () => {
  const { result } = await run('subtask.js', { ...ARGS, smoke: true, security: true }, {
    implementer: [impl(['a1 feat']), impl(['c3 fix smoke'])],
    'smoke-tester': [{ result: 'FAIL', report: 'smoke one' }, { result: 'PASS', report: 'smoke two' }],
    'security-reviewer': [
      { verdict: 'PASS', blocking: [], should: [], report: 'security one' },
      { verdict: 'PASS', blocking: [], should: [], report: 'security two' },
    ],
  })
  assert.equal(result.reports.smoke2, 'smoke two')
  assert.equal(result.reports.security1, 'security one')
  assert.equal(result.reports.security2, 'security two')
})

test('READY carries what the validation packet needs', async () => {
  const { result } = await run('subtask.js', { ...ARGS, smoke: true }, {
    implementer: [impl(['a1 feat'], { uncertain: ['src/a.ts:10 — chose UTC'], deviations: ['merged steps 2 and 3'] })],
    'code-challenger': [review([], [], { coverage: [{ criterion: 'AC1', test: 'test/a.test.ts:4' }] })],
    'smoke-tester': [{ result: 'PASS', criteria: [{ criterion: 'AC1', how: 'curl', evidence: '201' }], report: 'pass' }],
  })
  assert.deepEqual(result.uncertain, ['src/a.ts:10 — chose UTC'])
  assert.deepEqual(result.deviations, ['merged steps 2 and 3'])
  assert.equal(result.coverage[0].test, 'test/a.test.ts:4')
  assert.equal(result.smokeCriteria[0].evidence, '201')
  assert.equal(result.changedLines, 100)
})

test('a blocked implementer returns its question', async () => {
  const { result } = await run('subtask.js', ARGS, {
    implementer: [impl([], { status: 'BLOCKED', question: 'Change the API?' })],
  })
  assert.equal(result.status, 'BLOCKED')
  assert.equal(result.question, 'Change the API?')
})

test('review blocking after maxRounds escalates with the open findings', async () => {
  const { result } = await run('subtask.js', { ...ARGS, maxRounds: 1 }, {
    'code-challenger': () => review([finding('B1')]),
  })
  assert.equal(result.status, 'NEEDS_HUMAN')
  assert.equal(result.open[0].issue, 'B1')
})

test('a gate that returns nothing halts for a human instead of looping', async () => {
  const sec = await run('subtask.js', { ...ARGS, security: true }, { 'security-reviewer': [null] })
  assert.equal(sec.result.status, 'NEEDS_HUMAN')
  assert.equal(sec.result.stage, 'gates')
  assert.match(sec.result.reason, /security-reviewer returned nothing/)
  assert.equal(sec.labels.filter((l) => l.startsWith('security')).length, 1)
  assert.ok(!sec.labels.includes('fix gates r1'))

  const smk = await run('subtask.js', { ...ARGS, smoke: true }, { 'smoke-tester': [null] })
  assert.equal(smk.result.status, 'NEEDS_HUMAN')
  assert.equal(smk.result.stage, 'gates')
  assert.match(smk.result.reason, /smoke-tester returned nothing/)
})

test('a security BLOCK without blocking findings halts for a human', async () => {
  const { result, labels } = await run('subtask.js', { ...ARGS, security: true }, {
    'security-reviewer': [{ verdict: 'BLOCK', blocking: [], should: [], report: 'block' }],
  })
  assert.equal(result.status, 'NEEDS_HUMAN')
  assert.equal(result.stage, 'gates')
  assert.ok(!labels.includes('fix gates r1'))
})

test('a gate fixer that makes no commit halts instead of re-running the gates', async () => {
  const { result, labels } = await run('subtask.js', { ...ARGS, security: true }, {
    implementer: [impl(['a1 feat']), impl([])],
    'security-reviewer': () => ({ verdict: 'BLOCK', blocking: [finding('sql injection')], should: [], report: 'block' }),
  })
  assert.equal(result.status, 'NEEDS_HUMAN')
  assert.equal(result.stage, 'gates')
  assert.match(result.reason, /gate fixer changed nothing/)
  assert.ok(!labels.includes('verify after gate fix r1'))
  assert.ok(!labels.includes('security r2'))
})

test('a tests, docs or infra only diff is verified without dependent packages', async () => {
  const scoped = await run('subtask.js', ARGS)
  const prompt = scoped.calls.find((c) => c.type === 'verifier').prompt
  assert.match(prompt, /git diff --name-only main\.\.\.HEAD/)
  assert.match(prompt, /only the changed test files/)
  const full = await run('subtask.js', { ...ARGS, verifyScope: 'full' })
  assert.doesNotMatch(full.calls.find((c) => c.type === 'verifier').prompt, /--name-only/)
})

test('args given as a JSON string work like an object', async () => {
  const obj = await run('subtask.js', ARGS, { implementer: [impl(['a1 feat'])] })
  const str = await run('subtask.js', JSON.stringify(ARGS), { implementer: [impl(['a1 feat'])] })
  assert.equal(str.result.status, 'READY')
  assert.equal(str.result.ticket, 'ENG-1')
  assert.deepEqual(str.labels, obj.labels)
})
