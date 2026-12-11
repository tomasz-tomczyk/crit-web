import { test, beforeEach } from 'node:test'
import assert from 'node:assert/strict'
import { importModule } from './support/modules.mjs'

const handlers = await importModule('js/share_receiver/handlers.js')

let calls
function mockFetch(status, body) {
  calls = []
  globalThis.fetch = async (url, opts) => {
    calls.push({ url, opts })
    return {
      ok: status >= 200 && status < 300,
      status,
      text: async () => (typeof body === 'string' ? body : JSON.stringify(body)),
    }
  }
}

beforeEach(() => mockFetch(200, []))

test('fetchResponses gets the review responses from the same-origin endpoint', async () => {
  const responses = [{ id: 'r1', state: 'approved', review_round: 2 }]
  mockFetch(200, responses)
  const result = await handlers.fetchResponses({ token: 'abc/1' })
  assert.deepEqual(result, responses)
  assert.equal(calls[0].url, '/api/reviews/abc%2F1/responses')
  assert.equal(calls[0].opts.method, 'GET')
  assert.equal(calls[0].opts.credentials, 'same-origin')
})

test('fetchStatus gets the polling summary unchanged', async () => {
  const status = { review_round: 3, latest_response: null, responses_in_round: [] }
  mockFetch(200, status)
  assert.deepEqual(await handlers.fetchStatus({ token: 'tok' }), status)
  assert.equal(calls[0].url, '/api/reviews/tok/status')
})

test('fetchResponses and fetchStatus need a token', async () => {
  await assert.rejects(handlers.fetchResponses({}), /missing token/)
  await assert.rejects(handlers.fetchStatus({}), /missing token/)
})

test('a 404 from an older server rejects with the server error', async () => {
  mockFetch(404, { error: 'Not found' })
  await assert.rejects(handlers.fetchResponses({ token: 'tok' }), /Not found/)
})

test('share and upsert pass responses through unchanged', async () => {
  const payload = {
    files: [{ path: 'a.md', content: 'x' }],
    responses: [{ external_id: 'resp_1', state: 'approved', comment_external_ids: ['c_1'] }],
  }
  mockFetch(201, { url: 'u', delete_token: 'd' })
  await handlers.share({ payload })
  assert.deepEqual(JSON.parse(calls[0].opts.body), payload)

  mockFetch(200, { url: 'u' })
  await handlers.upsert({ token: 'tok', payload })
  assert.equal(calls[0].opts.method, 'PUT')
  assert.deepEqual(JSON.parse(calls[0].opts.body), payload)
})
